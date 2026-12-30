-- Per-chat, opt-in terminal sampling. Never issue terminal input or store the
-- raw pane in a chat. Only sanitized rows and a short alignment cursor survive.
local groups = require("./watchgroups")
local createRules = require("./watchrules")
return function(tern, remote, t, rpc, detect)
local rules = createRules(tern,remote,t,rpc,groups)
local M = {dismiss=rules.dismiss, private=rules.private}
local limit, byteLimit = 600, 96000

local function append(w, line)
    w.total = w.total + 1
    local slot = (w.total - 1) % limit + 1
    if w.ring[slot] then
        w.bytes = w.bytes - #w.ring[slot] - 1
        w.first = w.first + 1
    end
    w.ring[slot] = line
    w.bytes = w.bytes + #line + 1
    while w.bytes > byteLimit do
        local head = (w.first - 1) % limit + 1
        w.bytes = w.bytes - #w.ring[head] - 1
        w.ring[head] = nil
        w.first = w.first + 1
    end
end

local function lineAt(w, id)
    return w.ring[(id - 1) % limit + 1]
end

-- Match the end of the previous read against the new buffer. A would-be
-- match on a single repeated row is ambiguous. When more has advanced use
-- it to disambiguate otherwise identical bursts of log messages.
local function boundary(old, new, delta)
    if #old == 0 then
        if #new == 0 then return 0 end
        return nil
    end
    local expected = #new - delta
    for n = math.min(#old, #new), 1, -1 do
        if (delta <= 0 or n <= expected) and new[n] == old[#old] then
            local match = true
            for j = 1, n - 1 do
                if old[#old - n + j] ~= new[j] then match = false; break end
            end
            if match then return n end
        end
    end
end

-- Start at the visible grid. The larger local sample exists only to bridge
-- successive reads; never import older scrollback on startup or after a gap.
function M.sample(w, cx, source, finished)
    local pane = cx.session:pane(source.pane)
    if not remote.terminal(pane) or pane.kind ~= source.kind then return false end
    local data = cx.session:read(source.pane, {scrollback = true, lines = 192, max_chars = 24000})
    if type(data) ~= "table" or data.surface or type(data.lines) ~= "table" then return false end
    local lines, keys = data.lines, {}
    local last = #lines
    while last > 0 and not lines[last]:find("%S") do last = last - 1 end
    -- The local shell can have a half-typed prompt; never collect it.
    if pane.at_prompt and not pane.busy and last > 0 then last = last - 1 end
    local endAt = last + (data.more or 0)
    local fingerprint = tern.sha256(table.concat(lines, "\n", 1, last))
    if w.fingerprint == fingerprint and w.endAt == endAt then return true end
    w.fingerprint = fingerprint
    for i = 1, last do keys[i] = tern.sha256(lines[i]) end
    local from = w.keys and boundary(w.keys, keys, endAt - w.endAt)
    local seed = w.keys == nil
    w.keys, w.endAt = keys, endAt
    if from == last then return true end
    if not from then
        if w.rule then w.rule.hits=0 end
        if not seed and w.total > 0 then w.gap = true end
        local visible = cx.session:read(source.pane, {scrollback = false, lines = 60, max_chars = 8000})
        if type(visible) ~= "table" or visible.surface or type(visible.lines) ~= "table" then return false end
        lines, from, last = visible.lines, 0, #visible.lines
        while last > 0 and not lines[last]:find("%S") do last = last - 1 end
        if pane.at_prompt and not pane.busy and last > 0 then last = last - 1 end
    end
    local batch = {}
    for i = from + 1, last do
        local line = lines[i]
        -- A jump host can switch sessions inside an unchanged outer process.
        -- Do not carry an armed rule or excerpts across a visible transition.
        local id = detect.promptIdentity(line)
        local entry = detect.extractPromptCommand(line)
        local login = remote.boundary(line, "") or line:match("^Connection to .+ closed")
            or line:match("^Last login:") or line:match("^%s*Opt>")
            or (entry and (entry.cmd == "logout" or entry.cmd == "exit"
                or detect.isContainerCommand(entry.cmd)))
        if not seed and (login or (id and w.host and w.host ~= id.host)) then
            w.changed = true
            return false
        end
        if login then w.host = nil
        elseif id then w.host = id.host end
        -- A private-key block may span multiple samples. Stay fail-closed
        -- until its end even if scrollback has already dropped its start.
        if line:find("BEGIN .-PRIVATE KEY") then w.keyMaterial = true end
        batch[#batch + 1] = w.keyMaterial and t("hidden") or line
        if line:find("END .-PRIVATE KEY") then w.keyMaterial = false end
    end
    local text, clipped = remote.context(batch, finished or remote.running(pane), 192, 24000)
    if clipped then w.gap = true end
    for row in text:gmatch("[^\n]+") do
        if row:find("%S") then append(w, row) end
    end
    if seed then w.seed = w.total end
    return true
end

local function excerpt(w, first, last, numbered)
    if not first or not last or first < w.first or last > w.total or first > last then return end
    local buf, bytes, cutoff = {}, 0, false
    for i = last, first, -1 do
        local row = (numbered and (i .. "  ") or "") .. lineAt(w,i)
        if bytes + #row + 1 > 8000 or #buf >= 120 then cutoff = true; break end
        table.insert(buf, 1, row)
        bytes = bytes + #row + 1
    end
    return {kind="watch",text=table.concat(buf, "\n"),count=#buf,clipped=cutoff}
end

function M.view(s)
    local w = s.monitor
    if not w then return end
    local age = math.floor(((w.stopped or tern.now()) - w.started)/1000)
    local count = w.total - w.first + 1
    local note = ""
    if w.changed then note = note .. t("ui_watch_changed") end
    if w.gap then note = note .. t("ui_watch_gap") end
    if w.first > 1 then note = note .. t("ui_watch_rolled", {count = tostring(w.first - 1)}) end
    local stats = groups.build(w,lineAt,t)
    local preview = w.summary and stats or w.expanded and excerpt(w, math.max(w.first,w.total-39),w.total,true)
    local a = excerpt(w, math.max(w.first,w.total-39),w.total)
    return rules.decorate(w,{
        elapsed=string.format("%02d:%02d", math.floor(age/60), age%60),
        added=w.total-(w.seed or 0), rows=count, note=note:gsub("^ · ",""), gap=w.gap,
        errors=stats.levels[1], warnings=stats.levels[2], info=stats.levels[3], repeated=stats.repeated,
        stopped=w.stopped~=nil, expanded=w.expanded or w.summary, summary=w.summary,
        text=preview and preview.text or nil, previewCount=preview and preview.count or 0,
        attachCount=a and a.count or 0,
    })
end

local function stop(w)
    rules.stop(w)
    if w.timer then w.timer:cancel(); w.timer = nil end
    w.stopped = w.stopped or tern.now()
    w.keys = nil
end

function M.clear(s,cx)
    rules.dismiss(s,cx)
    if s.monitor then stop(s.monitor) end
    s.monitor = nil
    if s.attachment and s.attachment.kind == "watch" then
        s.attachment, s.attachRev = {kind="none"}, (s.attachRev or 0) + 1
    end
end

function M.active(s)
    return s.monitor and not s.monitor.stopped
end

local function stopSampling(s,cx,w)
    stop(w)
    if not w.changed then w.gap=true; return end
    rules.dismiss(s,cx)
    w.ring,w.bytes,w.first,w.total,w.seed={},0,1,0,0
    w.hit,w.result,w.matched,w.summary,w.expanded=nil,nil,nil,false,false
    if s.attachment and s.attachment.kind=="watch" then
        s.attachment,s.attachRev={kind="none",readOnly=true},(s.attachRev or 0)+1
    end
end

-- Only actual Tern completion events may trigger a "command done" watch.
-- A change of visual prompt is not proof of success.
function M.finished(s,cx,refresh,line)
    local w = s.monitor
    if not w or w.stopped then return end
    local before=w.total
    if M.sample(w,cx,s.source,line) then
        rules.check(s,cx,w,before+1,true,refresh,lineAt,excerpt)
    else
        stopSampling(s,cx,w)
    end
end

local function start(s, cx, refresh)
    M.clear(s,cx)
    local w = {started=tern.now(), first=1, total=0, bytes=0, ring={}}
    s.monitor = w
    local function tick(n)
        if s.dead or s.monitor ~= w or w.stopped or s.phase == "lost" then return end
        if n and s.checking then
            -- Wait for route inspection before sampling a new process.
            w.timer = tern.timer(1000,tick)
            return
        end
        local before=w.total
        if not n or not M.sample(w,n,s.source) then
            stopSampling(s,n,w)
        else
            rules.check(s,n,w,before+1,false,refresh,lineAt,excerpt)
            w.timer = tern.timer(1000,tick)
        end
        if n and s.phase == "idle" then refresh(s,n) end
    end
    tick(cx)
end

-- Returns true for every /watch subcommand, including invalid invocations.
-- A staged excerpt is immutable. No watch command goes to the model.
function M.handle(s,cx,cmd,refresh,private)
    local arg = cmd:match("^/watch%s+(.+)$") or rules.request(cmd)
    if cmd == "/watch" then arg = "start" end
    if not arg then return false end
    local w = s.monitor
    local rule = arg:match("^alert%s+(.+)$")
    if private and (arg == "auto" or (rule and (rule == "auto" or rule:sub(1,5) == "auto "))) then
        cx:toast("warning", t("ui_watch_no_auto"))
        refresh(s,cx)
        return true
    end
    local presets = {error=true,ready=true,done=true,off=true,rules=true,auto=true}
    if rule or presets[arg] or arg == "alert" then
        if s.manualDest then cx:toast("warning",t("ui_watch_manual"))
        elseif arg ~= "off" and rule ~= "off" and (not w or w.stopped) then
            start(s,cx,refresh)
        end
        if s.monitor and not s.monitor.stopped then
            rules.configure(s,cx,rule or (arg=="alert" and "rules" or arg))
        end
    elseif arg == "clear" then
        M.clear(s,cx)
    elseif arg == "start" and (not w or w.stopped) then
        if s.manualDest then cx:toast("warning",t("ui_watch_manual"))
        else start(s,cx,refresh); return true end
    elseif w and arg == "stop" then
        stop(w)
    elseif w and arg == "show" then
        w.expanded, w.summary = not w.expanded, false
    elseif w and arg == "summary" then
        w.summary, w.expanded = not w.summary, false
    elseif w and arg == "issues" and w.total > 0 then
        local stats = groups.build(w,lineAt,t)
        w.summary, w.expanded = false,false
        s.attachment = {kind="watch",text=stats.text,count=stats.count,clipped=stats.clipped}
        s.attachRev = (s.attachRev or 0)+1
    elseif w and (arg == "attach" or arg:match("^%d+%-%d+$")) then
        local first,last = arg:match("^(%d+)%-(%d+)$")
        local a = excerpt(w,tonumber(first) or math.max(w.first,w.total-39),tonumber(last) or w.total)
        if a then
            w.expanded, w.summary = false, false
            s.attachment, s.attachRev = a, (s.attachRev or 0) + 1
        else cx:toast("warning",t("ui_watch_empty")) end
    else
        cx:toast("warning",t("ui_watch_help"))
    end
    refresh(s,cx)
    return true
end
return M
end
