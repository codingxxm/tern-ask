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
        w.droppedAt=w.arrivals[slot]
        w.bytes = w.bytes - #w.ring[slot] - 1
        w.first = w.first + 1
    end
    w.ring[slot],w.arrivals[slot] = line,w.lastSample
    w.bytes = w.bytes + #line + 1
    while w.bytes > byteLimit do
        local head = (w.first - 1) % limit + 1
        w.bytes = w.bytes - #w.ring[head] - 1
        w.droppedAt,w.ring[head],w.arrivals[head]=w.arrivals[head],nil,nil
        w.first = w.first + 1
    end
end

local function arrival(w,id)
    return w.arrivals[(id-1)%limit+1]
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

-- Retain historical omissions for the full sample. Limit the effect on
-- trends and alert permissions to their own observation periods.
local function recordGap(w,now)
    w.gap,w.gapAt=true,now
    if w.rule then
        w.rule.hits,w.rule.incomplete=0,true
        if w.rule.smart then w.rule.events={} end
    end
    if w.post then w.post.incomplete=true end
end

-- Start at the visible grid. The larger local sample exists only to bridge
-- successive reads; never import older scrollback on startup or after a gap.
function M.sample(w, cx, source, finished)
    local pane = cx.session:pane(source.pane)
    if not remote.terminal(pane) or pane.kind ~= source.kind then return false end
    local data = cx.session:read(source.pane, {scrollback = true, lines = 192, max_chars = 24000})
    if type(data) ~= "table" or data.surface or type(data.lines) ~= "table" then return false end
    local function retained(rows)
        local kept=remote.outputRows(rows,pane.at_prompt,pane.busy,remote.running(pane),true)
        local last=#kept
        while last>0 and not kept[last]:find("%S") do last=last-1 end
        return last
    end
    local lines, keys = data.lines, {}
    local now=tern.now()
    if w.lastSample and now-w.lastSample>5000 then
        w.delayedAt=now
        if w.post or (w.rule and w.rule.smart) then recordGap(w,now) end
    end
    w.lastSample=now
    local last=retained(lines)
    if last<#lines and remote.running(pane)~="" then
        local id=detect.promptIdentity(lines[last+1])
        if id and w.host and (w.host~=id.host or w.user~=id.user) then
            w.changed=true
            return false
        end
    end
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
        if not seed and w.total > 0 then recordGap(w,now) end
        local visible = cx.session:read(source.pane, {scrollback = false, lines = 60, max_chars = 8000})
        if type(visible) ~= "table" or visible.surface or type(visible.lines) ~= "table" then return false end
        lines, from, last = visible.lines, 0, #visible.lines
        if seed then
            local first, id, waiting = detect.scope(lines, remote.running(pane))
            local prior=source.identity
            if waiting or (prior and id and (prior.host~=id.host or prior.user~=id.user)) then
                w.changed=true
                return false
            end
            local initial=id or prior
            if initial then w.host,w.user=initial.host,initial.user end
            from = first - 1
        end
        last=retained(lines)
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
        if not seed and (login or (id and w.host and (w.host~=id.host or w.user~=id.user))) then
            w.changed = true
            return false
        end
        if login then w.host,w.user=nil,nil
        elseif id then w.host,w.user=id.host,id.user end
        -- A private-key block may span multiple samples. Stay fail-closed
        -- until its end even if scrollback has already dropped its start.
        if line:find("BEGIN .-PRIVATE KEY") then w.keyMaterial = true end
        local safe = w.keyMaterial and t("hidden") or line
        -- Keep only the severity of a filtered error. Never store the source,
        -- classify private-key material, or bypass a command boundary.
        if not w.keyMaterial and utf8.len(safe)
            and not remote.boundary(safe,finished or remote.running(pane))
            and groups.level(safe,w.decode)==1 and remote.context({safe},"")==t("hidden") then
            safe="ERROR "..t("hidden")
        end
        batch[#batch + 1] = safe
        if line:find("END .-PRIVATE KEY") then w.keyMaterial = false end
    end
    local text, clipped = remote.context(batch, finished or remote.running(pane), 192, 24000)
    if clipped then recordGap(w,now) end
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
    local gap=w.gap and (not w.gapAt or (w.stopped or tern.now())-w.gapAt<120000)
    if gap then note = note .. t("ui_watch_gap") end
    if w.first > 1 then note = note .. t("ui_watch_rolled", {count = tostring(w.first - 1)}) end
    local stats = groups.build(w,lineAt,t)
    local preview = w.summary and stats or w.expanded and excerpt(w, math.max(w.first,w.total-39),w.total,true)
    if w.trend then preview=groups.trend(w,stats,w.stopped or tern.now(),arrival,t) end
    local a = excerpt(w, math.max(w.first,w.total-39),w.total)
    local view=rules.decorate(w,{
        elapsed=string.format("%02d:%02d", math.floor(age/60), age%60),
        added=w.total-(w.seed or 0), rows=count, note=note:gsub("^ · ",""), gap=gap,
        errors=stats.levels[1], warnings=stats.levels[2], info=stats.levels[3], repeated=stats.repeated,
        stopped=w.stopped~=nil, expanded=w.expanded or w.summary, summary=w.summary, trend=w.trend,
        text=preview and preview.text or nil, previewCount=preview and preview.count or 0,
        attachCount=a and a.count or 0,
    })
    if w.proposal then
        local rule=w.proposal
        view.proposal=rule.value
        view.proposalAuto=rule.auto
        view.proposalText=t("ui_watch_proposal",{condition=rule.label,action=t(rule.auto and "ui_watch_auto" or "ui_watch_local")})
        view.expanded,view.summary,view.config=false,false,false
    end
    return view
end

local function stop(w)
    w.proposal=nil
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

-- The permission remains revocable while waiting for trailing rows and
-- while the separate tool-free model is processing the filtered excerpt.
function M.autoPending(s)
    local w=s.monitor
    return w and ((w.rule and w.rule.auto) or (w.post and w.post.auto) or w.client~=nil) or false
end

local function stopSampling(s,cx,w)
    stop(w)
    if not w.changed then recordGap(w,w.stopped); return end
    rules.dismiss(s,cx)
    w.ring,w.bytes,w.first,w.total,w.seed={},0,1,0,0
    w.trend,w.arrivals,w.groups,w.outcome=nil,{},nil,nil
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

local function start(s, cx, refresh, initial)
    local w = {started=tern.now(), first=1, total=0, bytes=0, ring={}, arrivals={}, decode=tern.json and tern.json.decode}
    -- Prepare a recurrence rule against one fresh sample before discarding a
    -- stopped watch or its pinned attachment. Reuse that exact baseline.
    if initial then
        if not M.sample(w,cx,s.source) then
            if w.changed then M.clear(s,cx) end
            cx:toast("warning",t("ui_watch_no_baseline"))
            return refresh(s,cx)
        end
        if not rules.arm(w,initial,cx,lineAt) then return refresh(s,cx) end
        w.rule=initial
    end
    M.clear(s,cx)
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
    if initial then
        w.timer=tern.timer(1000,tick)
        refresh(s,cx)
    else tick(cx) end
end

-- Returns true for every /watch subcommand, including invalid invocations.
-- A staged excerpt is immutable. No watch command goes to the model.
function M.handle(s,cx,cmd,refresh,private)
    local arg,propose = cmd:match("^/watch%s+(.+)$")
    if cmd == "/watch" then arg = "start"
    elseif not arg then arg,propose=rules.request(cmd) end
    if not arg and s.monitor and not s.monitor.previewOnly then
        local question=cmd:lower():gsub("？$",""):gsub("%?$","")
        if question=="日志趋势" or question=="最近一分钟比之前多了哪些异常" or question=="现在服务恢复正常了吗"
            or question=="刚才重启之后，错误有没有减少" or question=="这次发布引入了什么新问题"
            or question=="log trends" or question=="did errors decrease" or question=="has the service recovered" then
            arg="trend"
        end
    end
    if not arg then return false end
    local w = s.monitor
    if arg=="unknown" then
        cx:toast("warning",t("ui_watch_unmatched"))
        refresh(s,cx)
        return true
    end
    if w and w.proposal then
        local draft=w.proposal
        if arg=="dismiss" or ((arg=="confirm" or arg=="switch") and draft.target~=s.target) then
            if arg~="dismiss" then cx:toast("warning",t("ui_watch_manual")) end
            w.proposal=nil
            if w.previewOnly then M.clear(s,cx) end
            refresh(s,cx)
            return true
        elseif arg=="confirm" then arg="alert "..draft.value
        elseif arg=="switch" then
            local value=draft.auto and draft.value:sub(6) or "auto "..draft.value
            arg,propose="alert "..value,true
        end
    end
    -- Presets use the existing review/edit card, never arm on first click.
    local defaults={window="window 5m 3 same",timeout="timeout 2m",new="new 10m",
        recovery="recovery",["repeat"]="repeat"}
    if defaults[arg] then arg="propose "..defaults[arg] end
    local edit=arg:match("^propose%s+(.+)$")
    if edit then arg,propose="alert "..edit,true end
    local rule = arg:match("^alert%s+(.+)$")
    if private and (arg == "auto" or (rule and (rule == "auto" or rule:sub(1,5) == "auto "))) then
        cx:toast("warning", t("ui_watch_no_auto"))
        refresh(s,cx)
        return true
    end
    local presets = {error=true,ready=true,done=true,off=true,rules=true,more=true,auto=true}
    if rule or presets[arg] or arg == "alert" then
        if s.manualDest or s.checking then
            cx:toast("warning",t("ui_watch_manual"))
            refresh(s,cx)
            return true
        end
        local value=rules.validate(s,cx,rule or (arg=="alert" and "rules" or arg))
        if propose and type(value)=="string" then
            cx:toast("warning",t("ui_watch_rule_help"))
            refresh(s,cx)
            return true
        end
        if value and propose then
            if not w then
                local now=tern.now()
                w={started=now,stopped=now,first=1,total=0,bytes=0,ring={},previewOnly=true}
                s.monitor=w
            end
            value.value,value.target=rule,s.target
            w.proposal=value
            refresh(s,cx)
            return true
        end
        if type(value)=="table" and value.kind=="repeat" and (not w or w.stopped) then
            start(s,cx,refresh,value)
            return true
        end
        if value and w then w.proposal=nil end
        if value=="off" and w and w.previewOnly then M.clear(s,cx) end
        if value and value~="off" and (not w or w.stopped) then start(s,cx,refresh) end
        if value and s.monitor and not s.monitor.stopped then
            -- A row can arrive between timer ticks. Establish the authorization
            -- boundary now, including when upgrading an existing notification.
            rules.configure(s,cx,value,function()
                if s.monitor~=w or M.sample(w,cx,s.source) then return true end
                stopSampling(s,cx,w)
                return false
            end,lineAt)
        end
    elseif arg == "clear" then
        M.clear(s,cx)
    elseif arg == "start" and (not w or w.stopped) then
        if s.manualDest then cx:toast("warning",t("ui_watch_manual"))
        else start(s,cx,refresh); return true end
    elseif w and arg == "stop" then
        stop(w)
    elseif w and arg == "show" then
        w.expanded, w.summary, w.trend = not w.expanded, false, false
    elseif w and arg == "summary" then
        w.summary, w.expanded, w.trend = w.trend or not w.summary, false, false
    elseif w and arg=="trend" and not w.previewOnly then
        w.summary,w.expanded,w.trend=true,false,true
    elseif w and (arg=="issues" or arg=="report") and w.total > 0 then
        local stats = groups.build(w,lineAt,t)
        if arg=="report" then stats=groups.trend(w,stats,w.stopped or tern.now(),arrival,t) end
        w.summary, w.expanded, w.trend = false,false,false
        s.attachment = {kind="watch",text=stats.text,count=stats.count,clipped=stats.clipped}
        s.attachRev = (s.attachRev or 0)+1
    elseif w and (arg == "attach" or arg:match("^%d+%-%d+$")) then
        local first,last = arg:match("^(%d+)%-(%d+)$")
        local a = excerpt(w,tonumber(first) or math.max(w.first,w.total-39),tonumber(last) or w.total)
        if a then
            w.expanded, w.summary, w.trend = false, false, false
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
