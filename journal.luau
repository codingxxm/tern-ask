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

-- Record the host at submission, not whichever host is selected when saving.
function M.question(s, row, private, data)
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
        if turn.host ~= first then return t("ui_history_multiple") end
    end
    return first
end

local function project(s)
    local turns = {}
    for _, each in ipairs(s.journalBase or {}) do table.insert(turns, each) end
    local turn, firstFailure
    for _, row in ipairs(s.rows) do
        if row.kind == "user" then
            turn, firstFailure = nil, nil
            if not row.journalSkip then
                turn = {host=row.journalHost or t("ui_history_unknown"), question=clean(row.text, 128),
                    answer="", checks=tern.json.array({})}
                table.insert(turns, turn)
            end
        elseif turn and row.kind == "text" then
            turn.answer = summary(row.text)
        elseif turn and row.kind == "tool" then
            local outcome = row.filled and t("ui_filled") or (row.status or "?")
            if type(row.exit) == "number" then outcome = outcome .. " · exit " .. row.exit end
            local host = row.target and clean(row.target:gsub("^[^@]+@", ""), 64) or turn.host
            local checks = turn.checks
            table.insert(checks, host .. " · " .. clean(row.command, 160, true) .. " · " .. outcome)
            if not firstFailure and (row.status == "error" or (row.exit and row.exit ~= 0)) then
                firstFailure = #checks
            end
            -- Preserve the very first check, first failure and latest results.
            -- The original six-item storage bound still holds for every turn.
            if #checks > 6 then
                local drop = firstFailure == 2 and 3 or 2
                table.remove(checks, drop)
                if firstFailure and firstFailure > drop then firstFailure = firstFailure - 1 end
                turn.omitted = (turn.omitted or 0) + 1
            end
        end
    end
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
            while turns[last+1] and turns[last+1].host == host do last = last + 1 end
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

-- Only the controller reads storage. The UI supplies an index into the
-- displayed result set, never a path, transcript, script or execution target.
local function handle(s, e, cx)
    local op, prev = e.action, s.journalView
    if op == "back" then s.journalView = nil; return end
    if op == "templates" or (prev and prev.templates) then
        return require("./playbooks").action(s, e, clean)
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
                table.insert(turns, {host=item.host, question=item.question, answer=item.answer,
                    checks=checks, omitted=item.omitted})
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

function M.action(s, e, cx)
    local ok, branch, prompt = pcall(handle, s, e, cx)
    if ok then return branch, prompt end
    if s.journalView and (e.action == "save" or e.action == "export") then
        -- Keep the selected summary and search text for an explicit retry.
        s.journalView.message, s.journalView.path = t("ui_history_retry"), nil
    else
        s.journalView = nil
    end
    cx:toast("warning", t("ui_history_error"))
end

function M.reset(s, branch)
    s.journalId, s.journalAuto, s.journalView = nil, false, nil
    s.journalPrivate, s.journalPending = nil, nil
    s.journalBase, s.journalCarry = branch, branch
    if not branch then return end
    table.insert(s.rows, {kind="notice", journalIntro=true, text=t("ui_history_restored")})
    for i, turn in ipairs(branch) do
        local lines = {i .. " · " .. turn.host .. " · " .. turn.question}
        if turn.omitted then table.insert(lines, t("ui_history_omitted", {n=tostring(turn.omitted)})) end
        for _, cmd in ipairs(turn.checks) do table.insert(lines, cmd) end
        if turn.answer ~= "" then table.insert(lines, "Ask · " .. turn.answer) end
        table.insert(s.rows, {kind="notice", text=table.concat(lines, "\n")})
    end
end

return M
