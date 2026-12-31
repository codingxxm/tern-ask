-- Window-local transcript projection. Never serialize controller state, model
-- sessions, raw panes, tool output, attachments, working directories or grants.
local tern = require("tern")
local t = require("./i18n")
local remote = require("./remote")
local M = {}
local KEY = "ask.history.v1"
local MAX_CHATS, MAX_TURNS = 24, 12
local days = {[1]=7, [7]=30, [30]=1}

local function short(value, limit)
    if #value <= limit then return value end
    local i = utf8.offset(value, limit + 1)
    return i and value:sub(1, i - 1) .. "…" or value
end

-- Summaries are plain single lines. Prefer losing context to writing a
-- credential, a partial multiline script, or a pasted log to persistent storage.
local function clean(value, limit, script)
    if type(value) ~= "string" or #value > 65536 or not utf8.len(value) then return t("hidden") end
    if script and value:find("[\r\n]") then return t("hidden") end
    local line = remote.trim(value):match("^[^\r\n]*") or ""
    if #line > 500 then return t("hidden") end
    -- Only fixed, non-parametric system queries keep an absolute path.
    if script and (line == "/bin/pwd" or line == "/bin/date" or line == "/usr/bin/id"
        or line == "/usr/bin/whoami" or line == "/usr/bin/uname" or line == "/usr/bin/uname -s"
        or line == "/usr/bin/uname -a") then return line end
    local lower = line:lower()
    if lower:find("password") or lower:find("passwd") or lower:find("token")
        or lower:find("secret") or lower:find("key%s*[:=]") or lower:find("cookie")
        or lower:find("authorization") or lower:find("credential") or lower:find("private key")
        or lower:find("bearer") or lower:find("://") or lower:find("api[_%-]?key")
        or lower:find("passphrase") or lower:find("sshpass") or lower:find("access[_%-]?key")
        or lower:find("vault") or lower:find("kubeconfig") or lower:find("private[_%-]?key")
        or lower:find("%.env") or lower:find("%.pem") or lower:find("%.pfx")
        or lower:find("%s%-[aup]") or lower:find("%-%-user") or lower:find("%-%-auth")
        or lower:find("%-%-header") or lower:find("%s%-h%s")
        or lower:find("%f[%a]pwd%s*:") or lower:find("%f[%a]pin%s*:") or lower:find("%f[%a]basic%s")
        or lower:find("gh[pousr]_") or lower:find("sk%-") or lower:find("xox[abprs]%-")
        or lower:find("%f[%a]akia%w+") or lower:find("%f[%a]asia%w+")
        or line:find("/", 1, true) or line:find("\\", 1, true) or line:find("@", 1, true)
        or line:find("密钥") or line:find("令牌") or line:find("密码")
        or line:find("=") or line:find("口令") or line:find("凭据") or line:find("私钥")
        or line:find("^`%s*") or line:find("^~~~") or line:find("^%d%d%d%d%-%d%d%-%d%d")
        or line:find("%c") or line == "" or remote.context({line}, "") ~= line then
        return t("hidden")
    end
    for word in line:gmatch("[a-zA-Z0-9_+/%.%-]+") do
        if #word > 30 then return t("hidden") end
    end
    return short(line, limit)
end

-- Keep the opening line as a fallback. Prefer explicit findings, verification
-- and resolution sentences even when an answer starts with a heading.
local function diagnosis(line)
    local a = line:lower()
    return a:find("根因") or a:find("原因") or a:find("导致") or a:find("cause") or a:find("because")
end

local function summary(text)
    local first = clean(text, 260)
    if type(text) ~= "string" or not text:find("[\n\r]") then return first end
    if text:find("BEGIN .-PRIVATE KEY") then return t("hidden") end
    local found, fence, count = {}, false, 0
    for line in text:gmatch("[^\r\n]+") do
        count = count + 1
        if count > 100 then break end
        line = remote.trim(line)
        if line:match("^```") or line:match("^~~~") then
            fence = not fence
        elseif not fence and #line < 500 and not line:find("^#") and not line:find("^>") then
            local a = line:lower()
            local kind
            if diagnosis(a) then kind = 1
            elseif a:find("验证") or a:find("核实") or a:find("verif") or a:find("confirm") then kind = 2
            elseif a:find("结果") or a:find("修复") or a:find("结论") or a:find("result")
                or a:find("resolv") or a:find("fix") then kind = 3 end
            if kind then
                local safe = clean(line, 120)
                if safe ~= t("hidden") then found[kind] = safe end
            end
        end
    end
    local lines = {}
    for i=1,3 do if found[i] then table.insert(lines, found[i]) end end
    return #lines > 0 and table.concat(lines, " · ") or first
end

local function date(at)
    return os.date("%Y-%m-%d %H:%M", at)
end

-- Keep account names and process identifiers in the controller only. The
-- persistent record contains a random visit id, never a hash of a login.
local function visit(s)
    local prompt = s.source and s.source.identity or {}
    local dest = s.destination or {}
    local signature = table.concat({s.mode or "", s.target or "", s.promptHost or "",
        prompt.user or "", prompt.host or "", dest.host or "", tostring(dest.identity or ""),
        tostring(s.manualDest or ""), tostring(s.awaitingHost or false)}, "\0")
    if s.journalLogin ~= signature then
        s.journalLogin = signature
        s.journalVisit = tern.sha256(s.token .. "/visit/" .. tostring(tern.now()) .. "/" .. math.random()):sub(1, 16)
    end
    return s.journalVisit
end

local function planVersion(v)
    if v == "v1" or (type(v) == "string" and #v == 16 and v:match("^%x+$")) then return v end
end

-- Record the host at submission, not whichever host is selected when saving.
function M.question(s, row, private, data, plan)
    if plan and not private then
        row.journalPlan, row.planVersion = clean(plan.title, 40), planVersion(plan.version)
    end
    row.journalVisit = visit(s)
    row.journalSkip, s.journalPrivate = private, private
    local host = s.target and s.target ~= "" and s.target or s.promptHost
    row.journalHost = host and clean(host:gsub("^[^@]+@", ""), 64) or t("ui_history_unknown")
    if s.journalCarry and not private and s.mode == "chat" then
        data.previousChat = s.journalCarry
        if row.receipt then row.receipt.historyTurns = #s.journalCarry end
        s.journalPending = true
    end
end

-- A conversation can include several execution targets. Even legacy records
-- with a last-host-only header carry an individual host on each saved turn.
local function scope(turns)
    local first = turns[1] and turns[1].host or t("ui_history_unknown")
    for _, turn in ipairs(turns) do
        if turn.host ~= first or turn.visit ~= turns[1].visit then return t("ui_history_multiple") end
    end
    return first
end

-- Explicit findings only. A successful shell exit is not proof of recovery.
-- Notes are collected only for the requested in-memory preview, never as an
-- unfiltered transcript or as an additional persistent log.
local function findings(notes, text)
    if type(text) ~= "string" or text:find("BEGIN .-PRIVATE KEY") then return end
    local fence, count = false, 0
    for raw in text:gmatch("[^\r\n]+") do
        count = count+1
        if count>100 then break end
        local line = remote.trim(raw)
        if line:match("^~~~") or line:match("^```") then
            fence = not fence
        elseif not fence and #line<500 and not line:match("^[#>]") then
            local lower = line:lower()
            local kind
            if lower:find("未确认") or lower:find("待确认") or lower:find("未验证") or lower:find("暂不能")
                or lower:find("不能排除") or lower:find("不确定") or lower:find("无法") or lower:find("可能")
                or lower:find("unknown") or lower:find("uncertain") or lower:find("unconfirmed")
                or lower:find("not ") or lower:find("cannot") or lower:find("pending") or lower:find("unverified")
                or lower:find("possible") or lower:find("open question") or lower:find("？") or lower:find("?",1,true) then
                kind = "pending"
            elseif lower:find("下一步") or lower:find("建议") or lower:find("next step") or lower:find("recommend") then
                kind = "next"
            elseif lower:find("已排除") or lower:find("ruled out") or lower:find("excluded") then
                kind = "excluded"
            elseif lower:find("已核实") or lower:find("已确认") or lower:find("已验证") or lower:find("confirmed")
                or lower:find("verified") then
                kind = "facts"
            elseif diagnosis(lower) or lower:find("error") or lower:find("证据") or lower:find("报错")
                or lower:find("failed") or lower:find("evidence") or lower:find("异常") then
                kind = "evidence"
            end
            if kind then
                local value = clean(line,120)
                if value~=t("hidden") then notes[kind]=value end
            end
        end
    end
end

-- Fold each evicted row once. Only the redacted projection survives, never
-- the row itself. An unfinished turn can span many UI windows.
local function append(state, row)
    local turn = state.active
    if row.kind == "user" then
        state.active, state.firstFailure = nil, nil
        if not row.journalSkip then
            turn = {visit=row.journalVisit, host=row.journalHost or t("ui_history_unknown"),
                question=row.journalPlan or clean(row.text, 128), planVersion=row.planVersion,
                answer="", checks=tern.json.array({})}
            if state.inspect then
                local clues = row.receipt and row.receipt.evidence and row.receipt.evidence.clues
                turn.notes={}
                if clues and #clues>0 then
                    turn.notes.lines=(row.receipt.at or "").." [L"..table.concat(clues,"] [L").."]"
                end
            end
            state.active = turn
            table.insert(state.turns, turn)
            while #state.turns > MAX_TURNS do table.remove(state.turns, 1) end
        end
    elseif turn and row.kind == "text" then
        turn.answer = summary(row.text)
        if turn.notes then findings(turn.notes, row.text) end
    elseif turn and row.kind == "tool" then
        local outcome = row.filled and t("ui_filled") or (row.status or "?")
        if type(row.exit) == "number" then outcome = outcome .. " · exit " .. row.exit end
        local host = row.target and clean(row.target:gsub("^[^@]+@", ""), 64) or turn.host
        local checks = turn.checks
        table.insert(checks, host .. " · " .. clean(row.command, 160, true) .. " · " .. outcome)
        if not state.firstFailure and (row.status == "error" or (row.exit and row.exit ~= 0)) then
            state.firstFailure = #checks
        end
        -- Preserve the first check, first failure and latest results.
        if #checks > 6 then
            local drop = state.firstFailure == 2 and 3 or 2
            table.remove(checks, drop)
            if state.firstFailure and state.firstFailure > drop then state.firstFailure = state.firstFailure - 1 end
            turn.omitted = (turn.omitted or 0) + 1
        end
    end
end

function M.evict(s, row)
    if not s.journalArchive then s.journalArchive = {turns={}} end
    append(s.journalArchive, row)
end

local function project(s, last, inspect)
    local turns = {}
    local state = {turns=turns,inspect=inspect}
    local throughBase = last and s.rows[last] and s.rows[last].journalIndex
    for i, each in ipairs(s.journalBase or {}) do
        if not throughBase or i<=throughBase then table.insert(turns, each) end
    end
    local archive = s.journalArchive
    if archive then
        for _, each in ipairs(archive.turns) do
            if each == archive.active then
                -- Copy the partial summary. Repeated saves must never mutate
                -- the archive or count a still-visible tool call twice.
                local partial = {}
                for key, value in pairs(each) do partial[key] = value end
                partial.checks = tern.json.array({})
                for _, cmd in ipairs(each.checks) do table.insert(partial.checks, cmd) end
                each, state.active, state.firstFailure = partial, partial, archive.firstFailure
            end
            table.insert(turns, each)
        end
    end
    for i=1,last or #s.rows do append(state,s.rows[i]) end
    while #turns > MAX_TURNS do table.remove(turns, 1) end
    if #turns == 0 then return nil end
    local now = os.time()
    local title = short(turns[1].question, 42)
    for _, item in ipairs(turns) do
        if item.question ~= t("hidden") then title=short(item.question, 42); break end
    end
    return {title=title, at=now, stamp=date(now), host=scope(turns), turns=turns}
end

local function read()
    local db = tern.kv.get(KEY) or {days=7, chats=tern.json.array({})}
    -- A missing or expired entry is never used to recreate a deleted chat.
    assert(type(db) == "table" and days[db.days] and type(db.chats) == "table")
    assert(#db.chats <= MAX_CHATS)
    local limit = os.time() - db.days * 86400
    local changed = false
    for i = #db.chats, 1, -1 do
        local r = db.chats[i]
        if r.at <= limit then
            table.remove(db.chats, i)
            changed = true
        else
            assert(type(r.id) == "string" and type(r.version) == "string" and #r.turns <= MAX_TURNS)
            r.host = scope(r.turns)
        end
    end
    if changed then tern.kv.set(KEY, db) end
    return db
end

function M.templateLabels()
    local ok,labels=pcall(require("./playbooks").labels,clean)
    return ok and labels or {}
end

function M.sweep()
    if not tern.kv then return end
    pcall(read)
    tern.timer(3600000, M.sweep)
end

local function lookup(db, id)
    for i, r in ipairs(db.chats) do if r.id == id then return r, i end end
end

local function save(db, s, value)
    local _, i = lookup(db, s.journalId)
    if i then table.remove(db.chats, i) end
    value.version = tern.sha256(s.token .. "/" .. tostring(tern.now()) .. "/" .. math.random()):sub(1, 16)
    value.id = s.journalId or value.version
    table.insert(db.chats, 1, value)
    while #db.chats > MAX_CHATS do table.remove(db.chats) end
    tern.kv.set(KEY, db)
    s.journalId = value.id
end

function M.discardCarry(s)
    if s.journalCarry then
        for _, row in ipairs(s.rows) do
            if row.journalIntro then row.text = t("ui_history_detached") end
        end
    end
    s.journalPending, s.journalCarry = nil, nil
end

function M.completed(s, cx)
    if s.journalPending then s.journalCarry, s.journalPending = nil, nil end
    if not s.journalAuto or s.journalPrivate then return end
    local ok = pcall(function()
        local db = read()
        if s.journalId and not lookup(db, s.journalId) then
            s.journalId, s.journalAuto = nil, false
            return
        end
        local value = project(s)
        if value then save(db, s, value) end
    end)
    if not ok then
        s.journalAuto = false
        cx:toast("warning", t("ui_history_error"))
    end
end

-- Render answers and commands as literal text. A missing diagnosis stays
-- explicitly unresolved; neither a prompt nor a tool status proves a cause.
local function report(r)
    local turns = r.turns
    local items = {"# Ask · " .. t("ui_history_report"), "", "    " .. r.title,
        "    " .. r.stamp .. " · " .. scope(turns), ""}
    -- Keep consecutive visits separate, including A → B → A. An earlier
    -- diagnosis is not evidence for a later, unrelated visit to the same host.
    local first = 1
    while first <= #turns do
        local host, last = turns[first].host, first
        if host ~= t("hidden") and host ~= t("ui_history_unknown") then
            -- Legacy summaries cannot establish that two logins match.
            while turns[first].visit and turns[last+1] and turns[last+1].host == host
                and turns[last+1].visit == turns[first].visit do last = last + 1 end
        end
        table.insert(items, "## " .. t("ui_history_segment", {n=tostring(first)}) .. "\n")
        table.insert(items, "    " .. host .. " · " .. turns[first].question)
        table.insert(items, "\n### " .. t("ui_history_cause") .. "\n")
        local cause = t("ui_history_unresolved")
        for i = first, last do
            if diagnosis(turns[i].answer) then cause = turns[i].answer end
        end
        table.insert(items, "    " .. host .. " · " .. cause)
        table.insert(items, "\n### " .. t("ui_history_verify") .. "\n")
        for i = first, last do
            local turn = turns[i]
            table.insert(items, "    " .. i .. " · " .. host .. " · " .. turn.question)
            if turn.planVersion then
                table.insert(items, "    " .. t("ui_plan_title") .. " · " .. turn.planVersion)
            end
            if turn.answer ~= "" then table.insert(items, "    Ask · " .. turn.answer) end
            table.insert(items, "")
        end
        table.insert(items, "### " .. t("ui_history_results") .. "\n")
        local any = false
        for i = first, last do
            if turns[i].omitted then
                table.insert(items, "    " .. i .. " · " .. t("ui_history_omitted", {n=tostring(turns[i].omitted)}))
            end
            for _, cmd in ipairs(turns[i].checks) do
                table.insert(items, "    " .. i .. " · " .. cmd)
                any = true
            end
        end
        if not any then table.insert(items, t("ui_history_no_checks")) end
        table.insert(items, "")
        first = last + 1
    end
    table.insert(items, t("ui_history_limits") .. "\n")
    return table.concat(items, "\n")
end

local function export(r)
    local dir = tern.plugin.data .. "/reports"
    tern.fs.mkdir(dir)
    local suffix = tern.sha256(tostring(tern.now()) .. "/" .. math.random()):sub(1, 10)
    local path = dir .. "/Ask-" .. os.date("%Y%m%d-%H%M%S") .. "-" .. suffix .. ".md"
    assert(not tern.fs.exists(path))
    tern.fs.write(path, report(r))
    return path
end

local function matches(r, query)
    if query == "" then return true end
    local terms = {r.stamp, r.host, r.title}
    for _, turn in ipairs(r.turns) do
        table.insert(terms, turn.host)
        table.insert(terms, turn.question)
        table.insert(terms, turn.answer)
        for _, cmd in ipairs(turn.checks) do table.insert(terms, cmd) end
    end
    local text = table.concat(terms, "\n"):lower()
    for part in query:lower():gmatch("%S+") do
        if not text:find(part, 1, true) then return false end
    end
    return true
end

local sections = {
    {"facts","ui_handoff_facts"}, {"evidence","ui_handoff_evidence"},
    {"excluded","ui_handoff_excluded"}, {"pending","ui_handoff_pending"},
    {"next","ui_handoff_next"},
}

local function digest(group)
    local notes, failed, recent, answer = {}, nil, nil, nil
    for _, turn in ipairs(group.turns) do
        if turn.notes then
            for key, value in pairs(turn.notes) do notes[key]=value end
        elseif not turn.digest then
            findings(notes,turn.answer)
        end
        if not turn.digest and turn.answer~="" and turn.answer~=t("hidden") then answer=turn.answer end
        for _, check in ipairs(turn.checks) do
            if not failed and check:find(" · error") then failed=check end
            recent=check
        end
    end
    local first = group.turns[1]
    -- A handoff can be reopened without summarizing its headings recursively.
    if #group.turns==1 and first.digest then return first end
    local checks = tern.json.array({})
    if failed and failed~=recent then table.insert(checks,failed) end
    if recent then table.insert(checks,recent) end
    if not next(notes) then notes.pending=answer end
    notes.next=notes.next or t("ui_handoff_default")
    local lines={}
    for _, field in ipairs(sections) do
        table.insert(lines,t(field[2]).." · "..(notes[field[1]] or t("ui_handoff_unknown")))
    end
    if notes.lines then table.insert(lines,t("ui_handoff_lines",{lines=notes.lines})) end
    return {host=first.host,visit=first.visit,question=first.question,digest=true,
        answer=table.concat(lines,"\n"),checks=checks}
end

function M.handoff(s, capture)
    local usage={chat=0,screen=0,files=0,tools=0}
    for _, row in ipairs(s.rows) do
        if row.kind=="user" or row.kind=="text" or row.journalIndex then
            usage.chat=usage.chat+#(row.text or "")
            local r=row.receipt
            if r and r.text then
                local field=r.kind=="files" and "files" or "screen"
                usage[field]=usage[field]+#r.text
            end
        elseif row.kind=="tool" then
            usage.tools=usage.tools+#(row.command or "")+#(row.output or "")
        end
    end
    usage.total=usage.chat+usage.screen+usage.files+usage.tools
    local chosen=s.attachment
    if (not chosen or chosen.kind=="live") and not s.screenOff and not s.awaitingHost and capture then
        chosen=capture()
    end
    usage.pending=chosen and chosen.text and #chosen.text or 0
    usage.tokens=s.client and s.client.lastTokens
    local record = project(s,nil,true)
    local groups = {}
    for _, turn in ipairs(record and record.turns or {}) do
        local last=groups[#groups]
        if not last or not turn.visit or turn.visit~=last.visit or turn.host~=last.host then
            last={visit=turn.visit,host=turn.host,turns={}}
            table.insert(groups,last)
        end
        table.insert(last.turns,turn)
    end
    local previews=tern.json.array({})
    for _, group in ipairs(groups) do table.insert(previews,digest(group)) end
    s.journalView={handoff=previews,usage=usage,query="",index=#previews}
end

-- Search remains local to the host. The controller accepts a row index only
-- while the same view revision is active and resolves all content itself.
function M.search(s, query, index)
    s.journalView = {live=true, query=short(remote.trim(query or ""),160), index=index}
end

local function transcript(s, last)
    local record = project(s, last)
    return record and record.turns or tern.json.array({})
end

-- Keep a bounded stack of transcripts in this controller. No model, live
-- attachment, monitoring task, queue or command permission follows a branch.
local function liveAction(s, e, cx, capture)
    local parents = s.journalParents or {}
    if e.action == "return" and #parents > 0 then
        s.journalView = {returning=true,query=""}
        return
    elseif e.action == "restore" and s.journalView and s.journalView.returning and #parents > 0 then
        local old = table.remove(parents)
        s.journalReturn = old
        return tern.json.array({})
    end
    local index, action = e.index, e.action
    if type(index) ~= "number" or index%1 ~= 0 then return end
    if #parents >= 3 then cx:toast("warning", t("ui_history_branch_limit")); return end
    if s.journalView and s.journalView.handoff and action=="digest" then
        local chosen=s.journalView.handoff[index]
        if not chosen then return end
        table.insert(parents,{rows=s.rows,base=s.journalBase,archive=s.journalArchive,id=s.journalId})
        s.journalParents=parents
        return tern.json.array({chosen})
    end
    if not (s.journalView and s.journalView.live and s.rows[index]) then return end
    local start = index
    while start > 0 and s.rows[start].kind ~= "user" do start = start - 1 end
    local question = s.rows[start]
    if question and question.journalSkip then return end
    local untilRow, draft, pin = index
    if action == "original" or action == "fresh" or action == "reask" then
        if not question then return end
        draft, untilRow = question.text, start-1
        if action == "original" then
            local r = question.receipt
            if not r or r.expired or not r.text or r.private then
                cx:toast("warning",t("ui_receipt_expired"))
                return
            end
            pin = {kind="replay",text=r.text,count=r.count,clipped=r.clipped,readOnly=true,origin=r.source}
        elseif action == "fresh" then
            pin = capture and capture()
            if not pin then cx:toast("warning",t("ui_attachment_missing")); return end
            pin.readOnly=true
        end
    elseif action ~= "fork" then
        return
    end
    local turns = transcript(s,untilRow)
    if action == "fork" and #turns == 0 then return end
    table.insert(parents,{rows=s.rows,base=s.journalBase,archive=s.journalArchive,id=s.journalId})
    s.journalParents, s.journalDraft, s.journalPin = parents, draft, pin
    return turns
end

-- Only the controller reads storage. The UI supplies an index into the
-- displayed result set, never a path, transcript, script or execution target.
local function handle(s, e, cx, capture)
    local op, prev = e.action, s.journalView
    if op == "back" then s.journalView = nil; return end
    if op == "current" then M.search(s, nil, e.index); return end
    if op == "summary" then M.handoff(s, capture); return end
    if op == "return" or (prev and (prev.live or prev.returning or prev.handoff)) then
        return liveAction(s,e,cx,capture)
    end
    if op == "templates" or (prev and prev.templates) then
        return require("./playbooks").action(s, e, clean, visit(s))
    end
    if not prev and op ~= "open" and op ~= "export" then return end
    local db = read()
    local query = prev and prev.query or ""
    local msg, path, selected
    if prev and prev.selected and (op == "branch" or op == "delete" or op == "export") then
        local current = lookup(db, prev.selected.id)
        assert(current and current.version == prev.selected.version)
    end
    if op == "show" then
        local row = prev.list[e.index]
        if row then selected = lookup(db, row.id) end
    elseif op == "find" then
        query = short(remote.trim(e.text or ""), 160)
    elseif op == "save" then
        local value = project(s)
        if value then
            save(db, s, value)
            msg, query = t("ui_history_saved"), ""
        else msg = t("ui_history_empty_chat") end
    elseif op == "auto" then
        s.journalAuto = not s.journalAuto
        if s.journalAuto then M.completed(s, cx); db=read() end
    elseif op == "days" then
        assert(prev.days == db.days)
        db.days = days[db.days]
        tern.kv.set(KEY, db)
        db = read()
    elseif op == "export" then
        if prev and prev.selected then selected = lookup(db, prev.selected.id) end
        local value = selected or (not (prev and prev.selected) and project(s))
        if value then path = export(value) else msg = t("ui_history_empty_chat") end
    elseif op == "delete" and prev.selected then
        local _, i = lookup(db, prev.selected.id)
        if i then
            table.remove(db.chats, i)
            tern.kv.set(KEY, db)
            if s.journalId == prev.selected.id then s.journalId, s.journalAuto = nil, false end
        end
        msg = t("ui_history_deleted")
    elseif op == "clear" then
        db.chats = tern.json.array({})
        tern.kv.set(KEY, db)
        s.journalId, s.journalAuto, query = nil, false, ""
        msg = t("ui_history_cleared")
    elseif op == "branch" and prev.selected then
        local r = lookup(db, prev.selected.id)
        if r and r.turns[e.index] then
            local turns = tern.json.array({})
            for i = 1, e.index do
                local item, checks = r.turns[i], tern.json.array({})
                for n, cmd in ipairs(item.checks) do
                    assert(type(cmd) == "string" and #cmd <= 1250 and n <= 6)
                    table.insert(checks, cmd)
                end
                assert(type(item.host) == "string" and type(item.question) == "string"
                    and type(item.answer) == "string")
                assert(not item.omitted or (type(item.omitted) == "number" and item.omitted > 0))
                assert(not item.visit or (type(item.visit) == "string" and #item.visit == 16 and item.visit:match("^%x+$")))
                table.insert(turns, {host=item.host, visit=item.visit, question=item.question, answer=item.answer,
                    checks=checks, omitted=item.omitted, planVersion=planVersion(item.planVersion), digest=item.digest==true or nil})
            end
            return turns
        end
    end
    local list = tern.json.array({})
    for _, r in ipairs(db.chats) do
        if matches(r, query) then
            table.insert(list, {id=r.id, stamp=r.stamp, host=r.host, title=r.title, count=#r.turns})
        end
    end
    s.journalView = {list=list, query=query, selected=selected, message=msg, path=path,
        days=db.days, auto=s.journalAuto == true, total=#db.chats}
end

function M.action(s, e, cx, capture)
    local ok, branch, prompt, plan = pcall(handle, s, e, cx, capture)
    if ok then return branch, prompt, plan end
    if s.journalView and (e.action == "save" or e.action == "export") then
        -- Keep the selected summary and search text for an explicit retry.
        s.journalView.message, s.journalView.path = t("ui_history_retry"), nil
    else
        s.journalView = nil
    end
    cx:toast("warning", t("ui_history_error"))
end

function M.reset(s, branch)
    s.journalArchive = nil
    s.journalLogin, s.journalVisit = nil, nil
    s.journalId, s.journalAuto, s.journalView = nil, false, nil
    s.journalPrivate, s.journalPending = nil, nil
    s.journalBase, s.journalCarry = branch, branch
    if not branch then
        -- A fresh chat drops the entire branch stack, including old drafts.
        s.journalParents, s.journalReturn, s.journalPin, s.journalDraft = nil, nil, nil, nil
        return
    end
    if s.journalReturn then
        local old = s.journalReturn
        s.rows, s.journalBase, s.journalArchive, s.journalId = old.rows, old.base, old.archive, old.id
        s.journalReturn = nil
        local turns = transcript(s)
        s.journalCarry = #turns>0 and turns or nil
        table.insert(s.rows, {kind="notice",journalIntro=true,text=t("ui_history_returned")})
        return
    end
    s.attachment, s.journalPin = s.journalPin, nil
    if #branch == 0 then
        s.journalCarry = nil
        table.insert(s.rows, {kind="notice", text=t("ui_history_empty_branch")})
        return
    end
    table.insert(s.rows, {kind="notice", journalIntro=true, text=t("ui_history_restored")})
    for i, turn in ipairs(branch) do
        local lines = {i .. " · " .. turn.host .. " · " .. turn.question}
        if turn.omitted then table.insert(lines, t("ui_history_omitted", {n=tostring(turn.omitted)})) end
        for _, cmd in ipairs(turn.checks) do table.insert(lines, cmd) end
        if turn.answer ~= "" then table.insert(lines, "Ask · " .. turn.answer) end
        table.insert(s.rows, {kind="notice", journalIndex=i, text=table.concat(lines, "\n")})
    end
end

return M
