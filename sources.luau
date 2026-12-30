-- Read-only, one-turn evidence. Only the filtered preview crosses to the UI.
-- Never share a directory or enable command tools when sending this material.
local t = require("./i18n")
local remote = require("./remote")
local detect = require("./detect")
local panes = require("./panes")
local M = {}
local pageSize, byteLimit = 80, 12000

-- These observations stay in the controller and never become model input.
local function observe(cx, id)
    local p = cx.session:pane(id)
    if not remote.terminal(p) or p.parked then return nil end
    local run = type(p.running) == "table" and p.running or {}
    local last = type(p.last) == "table" and p.last or {}
    return {id=id, kind=p.kind, program=p.program, line=run.line or "", ms=run.ms or 0,
        last=last.line, status=last.status, took=last.took_ms, cwd=p.cwd}
end

local function valid(s, cx, proof)
    if not proof or proof.epoch ~= s.routeEpoch or proof.ticket ~= s.modeTicket or s.screenOff then return false end
    for _, old in ipairs(proof.panes) do
        local p = observe(cx, old.id)
        if not p or old.program ~= p.program or old.kind ~= p.kind or old.line ~= p.line
            or p.ms < old.ms or old.cwd ~= p.cwd or old.last ~= p.last
            or old.status ~= p.status or old.took ~= p.took then return false end
    end
    return true
end

-- Ignore the login line, closed sessions and traffic from previous hosts.
-- Fail conservatively on nested SSH, container launches and host changes.
local function scoped(lines, running)
    local first, host, waiting = 1, nil, false
    for i, line in ipairs(lines) do
        local id = detect.promptIdentity(line)
        if id and (waiting or (host and id.host ~= host)) then first = i end
        if id then host, waiting = id.host, false end
        local entry = detect.extractPromptCommand(line)
        local cmd = entry and entry.cmd or remote.trim(line)
        if #cmd > 1024 then cmd = cmd:sub(1,1024) end
        if line:lower():find("jumpserver",1,true) or line:find("SSH资源",1,true)
            or line:match("^%s*Opt>") or cmd:find("^ssh%s") or cmd:find("^/usr/bin/ssh%s") or cmd:find("^tern%s+ssh%s")
            or cmd:find("^ssh%.exe%s") or cmd:find("^mosh%s") or line:match("^Last login:")
            or (entry and detect.isContainerCommand(cmd)) then
            first, host, waiting = i+1, nil, true
        elseif line:match("^Connection to .+ closed") or cmd == "exit" or cmd == "logout" then
            first, host, waiting = i+1, nil, false
        elseif waiting or (running ~= "" and cmd == running) then
            first = i+1
        end
    end
    local out = {}
    for i=first,#lines do table.insert(out,lines[i]) end
    local body, clipped = remote.context(out, "", 2000, 262144)
    local rows = {}
    for line in (body.."\n"):gmatch("(.-)\n") do table.insert(rows,line) end
    while #rows > 0 and not rows[#rows]:find("%S") do table.remove(rows) end
    return rows, first > 1 or clipped
end

local function isError(line)
    local value = line:lower()
    return value:find("%f[%a]error%f[%A]") or value:find("%f[%a]fatal%f[%A]")
        or value:find("exception",1,true) or value:find("caused by:",1,true)
        or value:find("traceback",1,true) or value:find("panic:",1,true)
        or value:find("错误",1,true) or value:find("异常",1,true)
end

local function filter(rows, term)
    local marks = {}
    for i, line in ipairs(rows) do
        if (term and line:lower():find(term,1,true)) or (not term and isError(line)) then
            local last = math.min(#rows, i+6)
            while last < #rows and last < i+64 and (rows[last+1]:match("^%s+at ")
                or rows[last+1]:match("^%s*Caused by:") or rows[last+1]:match("^%s*%.%.%. ")) do
                last = last+1
            end
            for j = math.max(1,i-4),last do marks[j]=true end
        end
    end
    return marks
end

local function page(r, query)
    local rows = r.rows
    local total = #rows
    local first, last, matches
    if query == "older" and r.start then
        last = r.start-1
    elseif query == "newer" and r.stop then
        first, last = r.stop+1, math.min(total,r.stop+pageSize)
    elseif query == "errors" then
        matches = filter(rows)
    elseif query:match("^find%s+") then
        local term = query:sub(6):lower()
        if #term > 200 then return nil, "ui_sources_usage" end
        matches = filter(rows,term)
    elseif query:match("^%d+%s*%-%s*%d+$") then
        local a,b = query:match("^(%d+)%s*%-%s*(%d+)$")
        first, last = tonumber(a), tonumber(b)
        if first < 1 or last < first or first > total then return nil, "ui_sources_usage" end
        last = math.min(last,total)
    elseif query:match("^%d+$") and tonumber(query) >= 1 then
        first = math.max(1, total-tonumber(query)+1)
    elseif query ~= "" then
        return nil, "ui_sources_usage"
    end
    last = last or total
    first = first or (matches and 1 or math.max(1,last-pageSize+1))
    local index, text, bytes = {}, {}, 0
    local clipped = r.clipped
    for i=last,first,-1 do
        if not matches or matches[i] then
            local row = string.format("%d  %s",i,rows[i])
            if #text >= 200 or bytes + #row + 1 > byteLimit then
                clipped = true
                break
            end
            bytes = bytes + #row + 1
            table.insert(index,1,i)
            table.insert(text,1,row)
        end
    end
    if #text == 0 then return nil, "ui_sources_missing" end
    r.start, r.stop = index[1], index[#index]
    local title = t("ui_sources_range",{first=tostring(r.start), last=tostring(r.stop), total=tostring(total)})
    local value = {kind="scroll", count=#text, text=table.concat(text,"\n"), clipped=clipped}
    return {title=title, older=r.start>1, newer=r.stop<total, preview=value}
end

local function history(s,cx,query)
    local pane = observe(cx,s.source.pane)
    if not pane or pane.kind ~= s.source.kind then return nil, "ui_sources_stale" end
    local data = cx.session:read(pane.id,{scrollback=true, lines=2000, max_chars=64000})
    if not data or data.surface or type(data.lines) ~= "table" then return nil, "ui_sources_missing" end
    local rows, clipped = scoped(data.lines,pane.line)
    local r = {rows=rows, clipped=clipped or (data.more or 0)>0,
        proof={panes={pane}, epoch=s.routeEpoch, ticket=s.modeTicket}}
    local view, err = page(r,query)
    if not view then return nil,err end
    r.view = view
    return r
end

function M.restricted(a)
    return a and (a.kind == "scroll" or a.kind == "panes")
end

-- Review actions run under the normal idle/focus/mode ticket checks.
function M.action(s,cx,action,query,draft)
    local r = s.sourceReview
    local problem
    if action == "srccancel" then
        r = nil
    elseif s.screenOff then
        r,problem = nil,"ui_sources_link"
    elseif action == "srcpanes" then
        r,problem = panes.open(s,cx,query,observe)
    elseif action == "srcscroll" then
        r, problem = history(s,cx,query or "")
    elseif not r or not valid(s,cx,r.proof) then
        r,problem = nil,"ui_sources_stale"
    elseif action == "srcconfirm" and r.view.preview then
        s.attachment, s.sourceProof, r = r.view.preview, r.proof, nil
    elseif r.list then
        problem = panes.action(r,cx,action,scoped)
    elseif r.rows then
        local nextPage, err = page(r,action:sub(4))
        if nextPage then r.view=nextPage else problem=err end
    end
    if problem then
        cx:toast("warning",t(problem))
        if draft and not r then r = {view={title=t(problem)}} end
    end
    s.sourceReview = r
    if r then r.view.draft = draft end
    s.attachRev = (s.attachRev or 0)+1
end

function M.clear(s)
    s.sourceReview, s.sourceProof = nil, nil
end

-- Drop reviewed material if an external terminal closes or starts another command.
function M.changed(s,id)
    local function matches(proof)
        if not proof then return false end
        for _,pane in ipairs(proof.panes) do
            if pane.id==id then return true end
        end
        return false
    end
    if matches(s.sourceProof) or matches(s.sourceReview and s.sourceReview.proof) then
        M.clear(s)
        s.attachment, s.attachRev = {kind="none",readOnly=true}, (s.attachRev or 0)+1
        return true
    end
    return false
end

-- Slash commands, search terms, and pre-confirmation questions stay local.
function M.request(s,cx,q,private,rev)
    local historyCommand = q == "/scroll" or q:match("^/scroll%s")
    local paneCommand = q == "/panes" or q:match("^/panes%s") or q == "@"
    local a = s.attachment
    local hint = (not a or a.kind == "live") and not s.sourceReview and not s.screenOff and (q:find("更早的日志",1,true)
        or q:find("最开始的报错",1,true) or q:lower():find("earlier terminal output",1,true))
    if private then
        if historyCommand or paneCommand then cx:toast("warning",t("ui_sources_link")); return true end
        M.clear(s)
        return false
    end
    local refs = not historyCommand and (paneCommand or q:sub(1,1) ~= "/") and panes.mentions(q)
    if paneCommand or (refs and not (a and a.kind == "panes" and panes.matches(s.sourceProof,refs))) then
        if cx.session:focused() == s.chat and s.modeTicket and (not rev or rev == (s.attachRev or 0)) then
            local question
            if not paneCommand then question=q end
            M.action(s,cx,"srcpanes",refs,question)
        end
        return true
    end
    if historyCommand or hint then
        if cx.session:focused() == s.chat and s.modeTicket and (not rev or rev == (s.attachRev or 0)) then
            local query = historyCommand and remote.trim(q:sub(8)) or (q:find("报错",1,true) and "errors" or "")
            M.action(s,cx,"srcscroll",query,not historyCommand and q or nil)
        end
        return true
    end
    if s.sourceReview then
        cx:toast("warning",t("ui_sources_confirm_first"))
        s.sourceReview.view.draft = q
        s.attachRev = (s.attachRev or 0)+1
        return true
    end
    if M.restricted(a) then
        if (rev and rev ~= (s.attachRev or 0)) or not valid(s,cx,s.sourceProof) then
            M.clear(s)
            s.attachment, s.attachRev = {kind="none",readOnly=true}, (s.attachRev or 0)+1
            cx:toast("warning",t("ui_sources_stale"))
            return true
        end
    end
    return false
end

return M
