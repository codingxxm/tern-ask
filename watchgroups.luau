-- Aggregate only the bounded, already-filtered watch ring. A repeated line
-- with a different timestamp is one group. Never normalize away a port,
-- request ID, host, exit code or any other part of the message.
local G = {}
local severity = {ERROR=1, FATAL=1, SEVERE=1, PANIC=1, WARN=2, WARNING=2, INFO=3, DEBUG=4, TRACE=4}

function G.level(row)
    local level = 5
    for word in row:upper():gmatch("%f[%a]%a+%f[%A]") do
        if severity[word] then level = severity[word]; break end
    end
    if level == 5 and (row:match("^%s*[%w_.$]+Exception%f[%W]") or row:match("^Traceback %(")) then return 1 end
    return level
end

local function signature(row)
    local stamp,body = row:match("^%s*%[?(%d%d%d%d%-%d%d%-%d%d[T ]%d%d:%d%d:%d%d[.,]?%d*Z?)%]?%s+(.+)$")
    if not stamp then stamp,body = row:match("^%s*%[?(%d%d:%d%d:%d%d[.,]?%d*)%]?%s+(.+)$") end
    return body or row, stamp
end

local function continuation(row)
    return row and (row:match("^%s+at ") or row:match("^%s*Caused by:")
        or row:match("^%s*Suppressed:") or row:match("^%s*%.%.%. %d+ more")
        or row:match("^%s*[%w_.$]+Exception%f[%W]") or row:match("^%s*[%w_.$]+Error%f[%W]"))
end

-- UTF-8 safe display limit for long signatures.
local function short(text)
    if #text <= 180 then return text end
    local pos = utf8.offset(text,0,178)
    return text:sub(1,pos-1) .. "…"
end

function G.build(w, lineAt, t)
    if w.groups and w.groups.version == w.total and w.groups.gap == w.gap then return w.groups end
    local indexed, buckets = {}, {}
    local levels, repeated = {0,0,0,0,0}, 0
    local hidden, lastProblem, previous = t("hidden"), nil, nil
    for i = w.first,w.total do
        local row = lineAt(w,i)
        if previous and previous.level == 1 and continuation(row) then
            previous.stackEnd = i
        elseif row ~= hidden then
            local key,stamp = signature(row)
            local bucket = indexed[key]
            if not bucket then
                bucket = {key=key,level=G.level(key),first=i,start=stamp,count=0}
                indexed[key] = bucket
                buckets[#buckets+1] = bucket
            else
                repeated = repeated + 1
            end
            bucket.last, bucket.finish, bucket.count = i, stamp, bucket.count+1
            bucket.stackEnd = nil
            levels[bucket.level] = levels[bucket.level]+1
            if bucket.level == 1 or (bucket.level == 2 and (not lastProblem or lastProblem.level == 2)) then
                lastProblem = bucket
            end
            previous = bucket
        end
    end
    table.sort(buckets,function(a,b)
        if a.level ~= b.level then return a.level < b.level end
        if a.count ~= b.count then return a.count > b.count end
        return a.last > b.last
    end)
    local status = string.format("ERROR %d  ·  WARN %d  ·  INFO %d",levels[1], levels[2], levels[3])
        .. t("ui_watch_repeated",{count=tostring(repeated)})
    local lines, bytes, clipped = {status}, #status+1, false
    local function write(str)
        if bytes + #str + 1 > 7900 then clipped = true; return end
        lines[#lines+1] = str
        bytes = bytes + #str + 1
    end
    if w.gap or w.first > 1 then write(t("ui_watch_partial")) end
    for j=1,math.min(8,#buckets) do
        local b=buckets[j]
        local stamp = b.start or ("#" .. b.first)
        if b.last ~= b.first then stamp = stamp .. " → " .. (b.finish or ("#" .. b.last)) end
        write(stamp .. "  ×" .. b.count .. "  " .. short(b.key))
    end
    if #buckets > 8 then write(t("ui_watch_more",{count=tostring(#buckets-8)})) end
    if lastProblem then
        local id = lastProblem.last
        local endAt = lastProblem.stackEnd or id
        write(t("ui_watch_nearby",{id=tostring(id)}))
        -- Keep root cause frames and the first frames when a stack is long.
        -- Reserve space for a late Caused by chain instead of truncating it.
        local budget = 7600 - bytes
        local selected = {}
        local function include(i)
            if i < w.first or i > w.total or selected[i] then return end
            local item = i .. "  " .. lineAt(w,i)
            if #item + 1 <= budget then
                budget = budget - #item - 1
                selected[i] = item
            else clipped = true end
        end
        include(id)
        for i=endAt,id+1,-1 do
            if lineAt(w,i):match("^%s*Caused by:") then include(i);include(i+1) end
        end
        include(id-1);include(id-2);include(endAt+1);include(endAt+2)
        for i=id+1,endAt do
            if i <= id+16 or i > endAt-6 then include(i) else clipped = true end
        end
        local gap = false
        for i=math.max(w.first,id-2),math.min(w.total,endAt+2) do
            if selected[i] then
                if gap then write("…") end
                write(selected[i])
                gap = false
            else gap = true end
        end
    end
    w.groups = {version=w.total, gap=w.gap, status=status, text=table.concat(lines,"\n"),
        count=#lines, clipped=clipped, repeated=repeated, levels=levels}
    return w.groups
end
return G
