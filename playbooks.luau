-- Controller-owned troubleshooting plans. The host sees a preview and sends
-- an index. Stored text is always a checklist, never an executable or grant.
local tern = require("tern")
local remote = require("./remote")
local t = require("./i18n")
local M = {}
local KEY, LIMIT = "ask.playbooks.v1", 20

local function presets()
    return {
        {title=t("ui_plan_apollo"), steps={t("ui_plan_process"), t("ui_plan_profile"),
            t("ui_plan_source"), t("ui_plan_connect"), t("ui_plan_logs"), t("ui_plan_verify")}},
        {title=t("ui_plan_database"), steps={t("ui_plan_source"), t("ui_plan_connect"),
            t("ui_plan_pool"), t("ui_plan_logs"), t("ui_plan_verify")}},
        {title=t("ui_plan_service"), steps={t("ui_plan_process"), t("ui_plan_capacity"),
            t("ui_plan_connect"), t("ui_plan_logs"), t("ui_plan_verify")}},
    }
end

-- Only infer an intent from the command's known executable. Never copy a
-- command, argument, question, file, host, output or model reply to a template.
local intents = {
    pwd="ui_plan_where", ls="ui_plan_where", id="ui_plan_where", uname="ui_plan_where",
    date="ui_plan_where", whoami="ui_plan_where", ps="ui_plan_process", systemctl="ui_plan_process",
    docker="ui_plan_process", kubectl="ui_plan_process", pgrep="ui_plan_process",
    df="ui_plan_capacity", du="ui_plan_capacity", free="ui_plan_capacity", uptime="ui_plan_capacity",
    curl="ui_plan_connect", ping="ui_plan_connect", nc="ui_plan_connect", ss="ui_plan_connect",
    dig="ui_plan_connect", netstat="ui_plan_connect", nslookup="ui_plan_connect",
    mysql="ui_plan_pool", psql="ui_plan_pool", redis="ui_plan_pool",
    tail="ui_plan_logs", grep="ui_plan_logs", journalctl="ui_plan_logs", rg="ui_plan_logs",
}
local function derive(rows, visit)
    local steps, seen, target, eligible, verified = {}, {}
    -- Only the latest contiguous host segment belongs to the current incident.
    for i = #rows, 1, -1 do
        local row = rows[i]
        if row.kind == "user" and not row.journalSkip then
            if row.journalVisit ~= visit then return nil, t("ui_plan_no_visit") end
            target = row.journalHost
            break
        end
    end
    if not target or target == t("hidden") or target == t("ui_history_unknown") then return end
    for _, row in ipairs(rows) do
        if row.kind == "user" then
            eligible = not row.journalSkip and row.journalHost == target and row.journalVisit == visit
            if not row.journalSkip and not eligible then steps, seen, verified = {}, {}, false end
        elseif eligible and row.kind == "tool" and not row.filled and row.status ~= "cancelled" then
            verified = row.status == "done" and row.exit == 0
            if verified then
                local name = (row.command or ""):match("^%s*([^%s;|&]+)")
                local intent = name and intents[name:match("([^/]+)$")]
                intent = intent or "ui_plan_symptoms"
                if not seen[intent] then
                    seen[intent] = true
                    table.insert(steps, t(intent))
                end
            end
        end
    end
    if not verified then return end
    table.insert(steps, t("ui_plan_verify"))
    return {title=t("ui_plan_custom"), steps=steps}
end

local function format(book)
    return book.title .. "\n" .. table.concat(book.steps, "\n")
end

local function parse(text, clean)
    if type(text) ~= "string" or #text > 3000 or not remote.prepare(text) then return end
    local title, steps = nil, tern.json.array({})
    for value in text:gmatch("[^\r\n]+") do
        local line = remote.trim(value)
        if line ~= "" then
            if clean(line, title and 120 or 40) ~= line or line == t("hidden") or line:find("[`$;|&<>]")
                or line:find("%d+%.%d+%.%d+%.%d+") or line:find("…") then return end
            if not title then title=line else table.insert(steps, line) end
        end
    end
    if title and #steps > 0 and #steps <= 10 then return {title=title, steps=steps} end
end

local function catalog(clean)
    local saved = tern.kv.get(KEY) or tern.json.array({})
    assert(type(saved)=="table" and #saved<=LIMIT)
    local list = presets()
    for i, record in ipairs(saved) do
        assert(type(record.version)=="string")
        local book = assert(parse(format(record), clean))
        book.version, book.index = record.version, i
        table.insert(list,book)
    end
    return list, saved
end

function M.labels(clean)
    local rows={}
    for i,book in ipairs(catalog(clean)) do
        table.insert(rows,{index=i,title=book.title,version=book.version})
    end
    return rows
end

local function check(saved, book)
    if book.index then
        assert(saved[book.index] and saved[book.index].version == book.version)
    end
end

-- Return a prompt only for an explicit click on a reviewed plan. The window
-- uses its ordinary question pipeline, including target checks and approvals.
function M.action(s, e, clean, visit)
    local prev, op = s.journalView, e.action
    local list, saved = catalog(clean)
    local j = {templates=true, query="", visit=visit}
    if op == "templates" then
        j.plans = list
        j.suggested, j.message = derive(s.rows, visit)
    elseif op == "choose" and prev.plans then
        j.book = assert(prev.plans[e.index])
        check(saved, j.book)
    elseif op == "derive" and prev.suggested then
        if prev.visit ~= visit then
            prev.suggested, prev.message = nil, t("ui_plan_no_visit")
            return
        end
        j.book, j.editing = prev.suggested, true
    elseif op == "create" and prev.plans then
        j.book, j.editing = {title="",steps={}}, true
    elseif op == "edit" and prev.book then
        j.book, j.editing = prev.book, true
    elseif op == "store" and prev.editing then
        local book = parse(e.text, clean)
        check(saved, prev.book)
        local index = prev.book.index or (#saved+1)
        if not book or index > LIMIT then
            prev.message = t(not book and "ui_plan_invalid" or "ui_plan_full")
            return
        end
        book.version = tern.sha256(s.token .. tostring(tern.now()) .. tostring(math.random())):sub(1,16)
        saved[index] = book
        tern.kv.set(KEY, saved)
        j.book, j.message = {title=book.title, steps=book.steps, version=book.version, index=index}, t("ui_plan_saved")
    elseif op == "remove" and prev.book and prev.book.index then
        check(saved,prev.book)
        table.remove(saved, prev.book.index)
        tern.kv.set(KEY, saved)
        j.plans, j.suggested, j.message = catalog(clean), derive(s.rows, visit), t("ui_plan_deleted")
    elseif op == "use" and prev.book and not prev.editing then
        check(saved,prev.book)
        if prev.visit ~= visit or prev.target ~= s.target or prev.mode ~= s.mode or prev.epoch ~= s.routeEpoch
            or prev.attachRev ~= s.attachRev or s.sourceReview then
            prev.message = t("ui_plan_stale")
            return
        end
        local lines = {t("ui_plan_prompt"),prev.book.title}
        for i, step in ipairs(prev.book.steps) do table.insert(lines, i .. ". " .. step) end
        s.journalView = nil
        return nil, table.concat(lines, "\n"), {
            title=clean(prev.book.title,40), version=prev.book.version or "v1",
        }
    else
        return
    end
    if j.editing then j.query = remote.trim(format(j.book)) end
    if j.book then
        j.target, j.mode, j.epoch, j.attachRev = s.target, s.mode, s.routeEpoch, s.attachRev
    end
    s.journalView=j
end
return M
