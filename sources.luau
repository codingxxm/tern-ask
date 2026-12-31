-- Read-only, one-turn evidence. Only the filtered preview crosses to the UI.
-- Never share a directory or enable command tools when sending this material.
local t = require("./i18n")
local remote = require("./remote")
local detect = require("./detect")
local panes = require("./panes")
local M = {mentions=panes.mentions}
local pageSize, byteLimit = 80, 12000

-- These observations stay in the controller and never become model input.
local function observe(cx, id)
    local p = cx.session:pane(id)
    if not remote.terminal(p) or p.parked then return nil end
    local run = type(p.running) == "table" and p.running or {}
    local last = type(p.last) == "table" and p.last or {}
    return {id=id, kind=p.kind, program=p.program, line=run.line or "", ms=run.ms or 0,
        promptReady=p.kind=="terminal" and p.at_prompt, busy=p.busy,
        last=last.line, status=last.status, took=last.took_ms, cwd=p.cwd}
end

local function valid(s, cx, proof)
    if not proof or proof.epoch ~= s.routeEpoch or proof.ticket ~= s.modeTicket or s.screenOff then return false end
    for _, old in ipairs(proof.panes) do
        local p = observe(cx, old.id)
        if not p or old.program ~= p.program or old.kind ~= p.kind or old.line ~= p.line
            or p.ms < old.ms or old.cwd ~= p.cwd or old.last ~= p.last
            or old.status ~= p.status or old.took ~= p.took then return false end
        local part = proof.parts and proof.parts[p.id]
        if part and (part.identity or p.line~="" or p.kind=="agent") then
            -- The same SSH process may move to a different inner host.
            -- Recheck identity only, never replace the approved snapshot.
            local data=cx.session:read(p.id,{scrollback=false,lines=60,max_chars=8000})
            if not data or data.surface or type(data.lines)~="table" then return false end
            local _, id, waiting=detect.scope(data.lines,p.line)
            if waiting or (id and id.user.."@"..id.host)~=part.identity then return false end
        end
    end
    return true
end

-- Ignore the login line, closed sessions and traffic from previous hosts.
-- Fail conservatively on nested SSH, container launches and host changes.
local function scoped(lines, running, pane)
    local first, id = detect.scope(lines,running)
    -- The prompt may be the first sign of an account change. Establish
    -- the boundary before removing the shell editor from the preview.
    if pane then lines=remote.outputRows(lines,pane.promptReady,pane.busy,running) end
    local out = {}
    for i=first,#lines do table.insert(out,lines[i]) end
    local body, clipped = remote.context(out, "", 2000, 262144)
    local rows = {}
    for line in (body.."\n"):gmatch("(.-)\n") do table.insert(rows,line) end
    while #rows > 0 and not rows[#rows]:find("%S") do table.remove(rows) end
    return rows, first > 1 or clipped, id and id.user.."@"..id.host
end

local groups = require("./watchgroups")
local tern = require("tern")
local function isError(line)
    -- The frozen attachment can prefix a row with its original line number.
    return groups.level((line:gsub("^%d+  ", "")), tern.json and tern.json.decode) == 1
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

-- A range or paging action always uses row numbers in the reviewed
-- snapshot. Number new captures separately so a reference cannot silently
-- move when the terminal ring rolls over.
local function page(r, query)
    local rows, total = r.rows, #r.rows
    local first, last, forward, matches = 1, total, false, nil
    local countLimit = pageSize
    if query == "older" or query == "newer" or query == "earliest" or query == "latest" then
        matches = r.matches
        forward = query == "newer" or query == "earliest"
        if query == "older" and r.start then last = r.start-1 end
        if query == "newer" and r.stop then first = r.stop+1 end
    elseif query == "errors" or query == "earliest errors" or query == "latest errors" then
        matches = filter(rows)
        forward = query == "earliest errors"
    elseif query:match("^find%s+") then
        local term = query:sub(6):lower()
        if #term > 200 then return nil, "ui_sources_usage" end
        matches = filter(rows,term)
    elseif query:match("^%d+%s*%-%s*%d+$") then
        local a,b = query:match("^(%d+)%s*%-%s*(%d+)$")
        first, last = tonumber(a), tonumber(b)
        if first < 1 or last < first or first > total then return nil, "ui_sources_usage" end
        last, forward, countLimit = math.min(last,total), true, 200
    elseif query:match("^%d+$") and tonumber(query) >= 1 then
        first, countLimit = math.max(1,total-tonumber(query)+1), 200
    elseif query ~= "" then
        return nil, "ui_sources_usage"
    end
    local start, stop, bytes, text, clipped = nil, nil, 0, {}, r.clipped
    for i=forward and first or last,forward and last or first,forward and 1 or -1 do
        if not matches or matches[i] then
            local row = string.format("%d  %s",i,rows[i])
            if #text >= countLimit or bytes + #row + 1 > byteLimit then
                clipped = true
                break
            end
            bytes = bytes + #row + 1
            start, stop = math.min(start or i,i), math.max(stop or i,i)
            table.insert(text,forward and #text+1 or 1,row)
        end
    end
    if not start then return nil, "ui_sources_missing" end
    local function available(a,b)
        for i=a,b do if not matches or matches[i] then return true end end
        return false
    end
    -- Paging moves within a result. A fresh capture must re-run the
    -- original predicate, never widen a reviewed search to all output.
    if query~="older" and query~="newer" and query~="earliest" and query~="latest" then
        r.query=query
    elseif r.matches and r.query and r.query:match("errors$") and not r.query:match("^find ") then
        if query=="earliest" or query=="latest" then r.query=query.." errors" end
    end
    r.start, r.stop, r.matches = start, stop, matches
    local title = t("ui_sources_range",{first=tostring(start),last=tostring(stop),total=tostring(total)})
        .. " · " .. t("ui_sources_frozen",{number=tostring(r.number)})
    local value = {kind="scroll", count=#text, text=table.concat(text,"\n"), clipped=clipped}
    return {title=title, older=available(1,start-1), newer=available(stop+1,total), preview=value,
        filtered=matches~=nil}
end

local function history(s,cx,query)
    local pane = observe(cx,s.source.pane)
    if not pane or pane.kind ~= s.source.kind then return nil, "ui_sources_stale" end
    local data = cx.session:read(pane.id,{scrollback=true, lines=2000, max_chars=64000})
    if not data or data.surface or type(data.lines) ~= "table" then return nil, "ui_sources_missing" end
    local rows, clipped = scoped(data.lines,pane.line,pane)
    s.scrollNumber = (s.scrollNumber or 0)+1
    local r = {rows=rows, number=s.scrollNumber, clipped=clipped or (data.more or 0)>0,
        proof={panes={pane}, epoch=s.routeEpoch, ticket=s.modeTicket}}
    local view, err = page(r,query)
    if not view then return nil,err end
    r.view = view
    return r
end

-- Metadata only. Do not call read() for completion, even on the source.
function M.paneLabels(s,cx)
    local labels={}
    if not s.screenOff then
        local r=panes.open(s,cx,nil,observe)
        for _,item in ipairs(r and r.list or {}) do
            if #labels==128 then break end
            labels[#labels+1]={id=tostring(item.meta.id),label=item.label}
        end
    end
    return labels
end

function M.restricted(a)
    return a and (a.kind == "scroll" or a.kind == "panes" or a.kind=="blocks")
end

-- Review actions run under the normal idle/focus/mode ticket checks.
function M.action(s,cx,action,query,draft)
    local r = s.sourceReview
    local problem
    if action == "srccancel" then
        r = nil
    elseif s.screenOff then
        r,problem = nil,"ui_sources_link"
    elseif action:match("^srcdrop%d+$") and not r and s.sourceProof and s.sourceProof.parts then
        local id = tonumber(action:sub(8))
        local a = panes.remove(s.sourceProof,id)
        if a then
            s.attachment = a
            if a.kind=="none" then s.sourceProof=nil end
        end
    elseif action == "srcblocks" then
        r,problem=require("./blocks").open(s,cx,observe(cx,s.source.pane),scoped)
    elseif action == "srcpanes" then
        r,problem = panes.open(s,cx,query,observe)
    elseif action == "srcscroll" then
        if r and r.rows and query and (query:match("^%d") or query=="earliest" or query=="latest"
            or query=="older" or query=="newer") then
            if valid(s,cx,r.proof) then
                local nextPage, err = page(r,query)
                if nextPage then r.view=nextPage else problem=err end
            else
                r, problem = nil, "ui_sources_stale"
            end
        else
            local refresh = r and r.rows and not query and r.query
            r, problem = history(s,cx,query or refresh or "")
            if refresh and problem=="ui_sources_missing" then
                -- Do not expose the previous preview or allow Attach after
                -- the corresponding matches rolled out of the terminal.
                r={rows={},query=refresh,view={title=t(problem),empty=true}}
                problem=nil
            end
        end
    elseif not r or not valid(s,cx,r.proof) then
        r,problem = nil,"ui_sources_stale"
    elseif action == "srcconfirm" and r.view.preview then
        s.attachment, s.sourceProof, r = r.view.preview, r.proof, nil
    elseif r.blocks then
        problem=require("./blocks").action(s,r,action)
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
    local blockCommand = q == "/blocks"
    local historyCommand = q == "/scroll" or q:match("^/scroll%s")
    local paneCommand = q == "/panes" or q:match("^/panes%s") or q == "@"
    local a = s.attachment
    local earliest = q:find("最开始的报错",1,true) or q:find("最早的报错",1,true)
        or q:lower():find("earliest error",1,true)
    local hint = (not a or a.kind == "live") and not s.sourceReview and not s.screenOff and (q:find("更早的日志",1,true)
        or earliest or q:lower():find("earlier terminal output",1,true))
    if private then
        if historyCommand or paneCommand or blockCommand then cx:toast("warning",t("ui_sources_link")); return true end
        M.clear(s)
        return false
    end
    local refs = not historyCommand and (paneCommand or q:sub(1,1) ~= "/") and panes.mentions(q,cx,paneCommand,s.sourceProof and s.sourceProof.aliases)
    if paneCommand or (refs and not (a and a.kind == "panes" and panes.matches(s.sourceProof,refs))) then
        if cx.session:focused() == s.chat and s.modeTicket and (not rev or rev == (s.attachRev or 0)) then
            local question
            if not paneCommand then question=q end
            M.action(s,cx,"srcpanes",refs,question)
        end
        return true
    end
    if blockCommand then
        if cx.session:focused()==s.chat and s.modeTicket and (not rev or rev==(s.attachRev or 0)) then
            M.action(s,cx,"srcblocks")
        end
        return true
    end
    if historyCommand or hint then
        if cx.session:focused() == s.chat and s.modeTicket and (not rev or rev == (s.attachRev or 0)) then
            local query = historyCommand and remote.trim(q:sub(8)) or (earliest and "earliest errors" or "")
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

-- The only reference positions available to a model are indexes in
-- the same frozen filtered text that is kept in the local receipt. Never
-- fetch another pane, terminal row, or file to resolve a model reference.
function M.evidence(lines, tags)
    local clues, seen, order = {}, {}, {}
    for i,row in ipairs(lines) do
        if #clues<5 and isError(row) then table.insert(clues,i) end
        if tags and #tags>1 then
            local trace = row:match([[%f[%a][Tt][Rr][Aa][Cc][Ee][_%-]?[Ii][Dd]["']?%s*[:=]%s*["']?([%w_%.%-]+)]])
            if trace and #trace>=4 and #trace<=96 then
                for _,tag in ipairs(tags) do
                    if i>=tag.first and i<=tag.last then
                        local match=seen[trace]
                        if not match then
                            match={indices={},panes={}}
                            seen[trace]=match
                            table.insert(order,trace)
                        end
                        if not match.panes[tag.id] then
                            match.panes[tag.id]=true
                            table.insert(match.indices,i)
                        end
                    end
                end
            end
        end
    end
    local traces={}
    for _,trace in ipairs(order) do
        if #seen[trace].indices>=2 then
            table.insert(traces,{id=trace,lines=seen[trace].indices})
            if #traces>=3 then break end
        end
    end
    return {lineCount=#lines,clues=#clues>0 and clues or nil,traces=#traces>0 and traces or nil}
end

return M
