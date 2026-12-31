-- Aggregate the bounded, filtered ring. Keep raw samples intact. Fingerprints
-- may ignore timestamps and labeled correlation IDs, but not hosts or ports.
local G = {}
local severity = {ERROR=1, FATAL=1, SEVERE=1, PANIC=1, WARN=2, WARNING=2, INFO=3, DEBUG=4, TRACE=4}

-- Prefer structured level fields. In tests without the Tern JSON decoder the
-- fallback recognizes simple fields but never treats an "error" key as a level.
local fields={"level","severity","log.level","levelname","severityText"}
local chinese={["错误"]=1,["异常"]=1,["严重"]=1,["警告"]=2,["告警"]=2,["信息"]=3}
local function rank(v)
    if type(v)=="string" then return severity[v:upper()] or chinese[v] end
end

local function severityOf(row,decode)
    if row:match("^%s*{") then
        if decode then
            local ok, data=pcall(decode,row)
            if ok and type(data)=="table" then
                for _,key in ipairs(fields) do
                    local value=rank(data[key] or data[key:upper()])
                    if value then return value end
                end
                return 5
            end
        end
        for _,key in ipairs(fields) do
            local value=rank(row:lower():match('"'..key:lower():gsub("%.","%%.")..'"%s*:%s*"([^"]+)"'))
            if value then return value end
        end
        return 5
    end
    local explicit=row:lower():match('%f[%a]level%s*=%s*"?([%a]+)')
    if rank(explicit) then return rank(explicit) end
    -- Do not promote URL paths, e-mail addresses or arbitrary message words.
    for word in (" "..row.." "):gmatch("[%s%[%(|>]([%a]+)%f[%s:%]%)|]") do
        if severity[word:upper()] then return severity[word:upper()] end
    end
    for word,level in pairs(chinese) do
        if row:find("["..word.."]",1,true) or row:find("【"..word.."】",1,true)
            or row:find("^%s*"..word.."[:%s]") or row:find("^%s*"..word.."：") then return level end
    end
    if row:match("^%s*[%w_.$]+Exception%f[%W]") or row:match("^%s*[%w_.$]+Error%f[%W]")
        or row:match("^%s*Caused by:") or row:match("^%s*Traceback %(") then return 1 end
    return 5
end

local function signature(row)
    local stamp,body = row:match("^%s*%[?(%d%d%d%d%-%d%d%-%d%d[T ]%d%d:%d%d:%d%d[.,]?%d*Z?)%]?%s+(.+)$")
    if not stamp then stamp,body = row:match("^%s*%[?(%d%d%d%d%-%d%d%-%d%d[T ]%d%d:%d%d:%d%d[.,]?%d*[+-]%d%d:?%d%d)%]?%s+(.+)$") end
    if not stamp then stamp,body = row:match("^%s*%[?(%d%d:%d%d:%d%d[.,]?%d*)%]?%s+(.+)$") end
    return body or row, stamp
end

-- All entry points classify the same body, including JSON following an ISO
-- timestamp. A field named "error" does not make a record an error.
function G.level(row,decode)
    local body=signature(row)
    return severityOf(body,decode)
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

local function normalize(message)
    return (message:gsub('([%a_%-]+)(["%s]*[:=]%s*"?)([%w_.%-]+)',function(key,sep,val)
        local field=key:lower():gsub("[_%-]","")
        if field=="traceid" or field=="requestid" then return key..sep.."*" end
        return key..sep..val
    end))
end

-- A streaming rule cannot wait indefinitely for stack frames. Compare
-- sanitized error headlines without volatile timestamps and correlation IDs.
function G.errorKey(row,decode)
    local body=signature(row)
    if severityOf(body,decode)==1 then return normalize(body) end
end

-- Finish reading an exception before grouping its heading. Differing causes
-- and first frames are distinct even for two identical ERROR headlines.
local function event(w,lineAt,first,body,level)
    if level~=1 then return body,body,first end
    local last,root,frame,exception=first
    while last<w.total do
        local line=lineAt(w,last+1)
        if not continuation(line) then break end
        last=last+1
        local cause=line:match("^%s*Caused by:%s*(.+)")
        if cause then root,frame=normalize(cause),nil
        elseif not frame and line:match("^%s+at ") then frame=line:match("^%s+at%s+([^%(]+)")
        elseif not exception then exception=line:match("^%s*([%w_.$]+Exception)") or line:match("^%s*([%w_.$]+Error)") end
    end
    local title=normalize(body)
    local id=table.concat({title,exception or "",root or "",frame or ""},"\0")
    local cause=root or exception
    local label=title..(cause and " · "..cause or "")..(frame and " @ "..frame or "")
    return id,label,last
end

function G.build(w, lineAt, t)
    if w.groups and w.groups.version == w.total and w.groups.gap == w.gap then return w.groups end
    local indexed, buckets = {}, {}
    local levels, repeated = {0,0,0,0,0}, 0
    local hidden, lastProblem, i = t("hidden"), nil, w.first
    while i<=w.total do
        local row = lineAt(w,i)
        if row ~= hidden then
            local body,stamp = signature(row)
            local level = severityOf(body,w.decode)
            local key,label,last = event(w,lineAt,i,body,level)
            local bucket = indexed[key]
            if not bucket then
                bucket = {key=label,level=level,first=i,start=stamp,count=0,ids={}}
                indexed[key] = bucket
                buckets[#buckets+1] = bucket
            else
                repeated = repeated + 1
            end
            bucket.last, bucket.finish, bucket.count = i, stamp, bucket.count+1
            bucket.ids[bucket.count], bucket.stackEnd = i,last
            levels[level] = levels[level]+1
            if level==1 or (level==2 and (not lastProblem or lastProblem.level==2)) then lastProblem=bucket end
            i=last
        end
        i=i+1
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
        local source = b.start and ("  #" .. b.first .. (b.first~=b.last and " → #" .. b.last or "")) or ""
        write(stamp .. "  ×" .. b.count .. "  " .. short(b.key) .. source)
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
        count=#lines, clipped=clipped, repeated=repeated, levels=levels, buckets=buckets}
    return w.groups
end
-- Reception time, not timestamps in untrusted log messages, defines the
-- two sliding minutes. Initial screen rows cannot be dated and are excluded.
function G.trend(w,stats,now,arrival,t)
    local split,begin=now-60000,now-120000
    local counts={{0,0,0},{0,0,0}}
    local known,added,details=0,0,{}
    local partial=begin<w.started or (w.gap and (not w.gapAt or w.gapAt>begin)) or w.changed or (w.droppedAt and w.droppedAt>begin)
        or (w.delayedAt and w.delayedAt>begin) or now-(w.lastSample or now)>5000
    for _,b in ipairs(stats.buckets) do
        local old,current,first,last=0,0
        for _,id in ipairs(b.ids) do
            local time=arrival(w,id)
            if id>(w.seed or 0) and time and time>begin and time<=now then
                local bucket=time>split and 2 or 1
                if b.level<=3 then counts[bucket][b.level]=counts[bucket][b.level]+1 end
                if bucket==2 then current=current+1;known=known+1 else old=old+1 end
                first,last=first or id,id
            end
        end
        if first and b.level==1 then
            if old==0 then added=added+1 end
            local refs="#"..first..(last~=first and (" → #"..last) or "")
            details[#details+1]={new=old==0,change=current-old,
                text=string.format("%d → %d   %s  %s",old,current,refs,short(b.key))}
        end
    end
    table.sort(details,function(a,b)
        if a.new~=b.new then return a.new end
        if a.change~=b.change then return a.change>b.change end
        return a.text<b.text
    end)
    local lines={t("ui_watch_trend_window")}
    if partial then lines[#lines+1]=t("ui_watch_trend_partial") end
    for index,label in ipairs({"ERROR","WARN","INFO"}) do
        local a,b=counts[1][index],counts[2][index]
        lines[#lines+1]=string.format("%-5s  %d → %d   (%+d)",label,a,b,b-a)
    end
    if not partial then
        lines[#lines+1]=t("ui_watch_trend_new",{count=tostring(added)})
    end
    if known==0 then lines[#lines+1]=t("ui_watch_trend_quiet")
    elseif not partial and counts[2][1]<counts[1][1] then lines[#lines+1]=t("ui_watch_trend_down")
    elseif not partial and counts[2][1]>counts[1][1] then lines[#lines+1]=t("ui_watch_trend_up") end
    lines[#lines+1]=t("ui_watch_trend_health")
    for i=1,math.min(8,#details) do lines[#lines+1]=details[i].text end
    if #details>8 then lines[#lines+1]=t("ui_watch_more",{count=tostring(#details-8)}) end
    return {text=table.concat(lines,"\n"),count=#lines,clipped=partial or #details>8}
end
return G
