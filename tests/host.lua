-- Offline tests for the actual dock buttons and input messages. Run from the plugin root.
local chat, message
local function label(text) return {label = text} end
-- The UI catalogs use flat, unescaped strings. Exercise the actual messages
-- in both languages without loading Tern or an external JSON module.
local locale, catalogs = "zh", {}
for _, language in ipairs({"zh", "en"}) do
    local f = assert(io.open("locales/" .. language .. ".json", "r"))
    local messages = {}
    for key, value in f:read("a"):gmatch('"([%w_]+)"%s*:%s*"([^"]*)"') do messages[key] = value end
    f:close()
    catalogs[language] = messages
end
for key in pairs(catalogs.en) do assert(catalogs.zh[key], key) end
for key in pairs(catalogs.zh) do assert(catalogs.en[key], key) end
local tern = {
    i18n = {t = function(key, args)
        local pattern = assert(catalogs[locale][key], key)
        return (pattern:gsub("{(%w+)}", function(field) return assert(args[field]) end))
    end},
    on = function(name, fn) assert(name == "message"); message = fn end,
    block = {define = function(name, def) assert(name == "chat"); chat = def end},
    timer = function() return {cancel = function() end} end,
    ui = {
        node = function(_, opts, children)
            return {children = children or opts.spans, label = opts.label or opts.placeholder}
        end,
        col = function(children) return {children = children} end,
        button = function(text, opts) return {click = opts.actions.click, label = text} end,
        span = label, badge = label,
        text = function(value) return type(value) == "string" and label(value) or {children = value} end,
    },
}
local env = setmetatable({}, {__index = _G})
function env.require(name)
    if name == "./context" then return dofile("context.luau") end
    if name == "./i18n" then return assert(loadfile("i18n.luau", "t", env))() end
    assert(name == "tern")
    return tern
end
assert(loadfile("host.luau", "t", env))()

local cx = {render = function() end, frame = function() end}
local s = chat.init(cx, {"fixture"})
local sent = {}
local function listen()
    local request = {data = {op = "input", token = "fixture"}}
    function request:reply(data)
        table.insert(sent, data)
        if data.op ~= "close" then listen() end
    end
    assert(message(request) == nil)
end
listen()
local function expect(op, ticket)
    if op then
        local item = assert(table.remove(sent, 1), "missing " .. op)
        assert(item.op == op and item.ticket == ticket, "unexpected " .. item.op)
    end
    assert(#sent == 0, "unexpected extra input")
end

-- Extract actions from the rendered dock, so changing a button's serial or
-- accidentally binding a different operation is visible to these tests.
local function view(phase, auto, ticket, progress)
    progress = progress or {}
    local rows = {}
    if phase == "approval" or phase == "running" then
        rows[1] = {kind = "tool", status = phase == "approval" and "pending" or "running", command = "uname"}
    end
    assert(message({data = {op = "view", token = "fixture", phase = phase,
        target = "qa@host:~$", auto = auto, ticket = ticket, rows = rows,
        elapsed = progress.elapsed, canInterrupt = progress.canInterrupt,
        interrupting = progress.interrupting, context = progress.context}}).ok)
    local actions, labels = {}, {}
    local function visit(node)
        if node.label then table.insert(labels, node.label) end
        if node.click then
            local act, value = node.click:match("^([%w_]+)=(.+)$")
            act = act or node.click
            assert(not actions[act], "duplicate " .. act)
            actions[act] = function()
                chat.event(s, {ev = "action", act = act, value = value}, cx)
            end
        end
        for _, child in ipairs(node.children or {}) do visit(child) end
    end
    visit(chat.view(s).dock)
    if phase ~= "running" then assert(not actions.interrupt) end
    return actions, table.concat(labels, " ")
end

assert(not view("idle", false).enable_session)
locale = "en"
local context = "Directory /tmp/项目 · /context"
local _, englishIdle = view("idle", false, "en", {context = {dir = "/tmp/项目"}})
assert(englishIdle:find("Ask about this SSH session", 1, true) and englishIdle:find(context, 1, true))
local _, englishApproval = view("approval", false, "en2", {context = {dir = "/tmp/项目"}})
assert(englishApproval:find("Allow once", 1, true) and englishApproval:find(context, 1, true))
local _, englishTime = view("running", false, "en2", {elapsed = 75, canInterrupt = true})
assert(englishTime:find("Elapsed 01:15", 1, true) and not englishTime:find(context, 1, true))
locale = "zh"
local idle, translated = view("idle", false, "first", {context = {manual = false}})
assert(translated:find("未识别 · 目录 登录目录 · /context", 1, true))
assert(idle.enable_session and not idle.revoke_session and not idle.approve_session)
idle.enable_session()
expect("enable_session", "first")
local enabled = view("idle", true)
assert(enabled.revoke_session and not enabled.enable_session)
idle.enable_session()
expect()
assert(view("working", true).revoke_session)
assert(view("running", true, "auto1").revoke_session)
view("idle", true).revoke_session()
expect("revoke_session")
view("idle", false, "second")
idle.enable_session()
expect()

local one = view("approval", false, "a")
assert(one.approve_session and one.approve and one.deny and not one.enable_session)
chat.key(s, {name = "enter"})
expect()
one.approve()
one.approve_session()
expect("approve", "a")
view("working", false)
local two = view("approval", false, "b")
one.approve_session()
one.approve()
expect()
two.approve_session()
two.approve_session()
expect("approve_session", "b")
local running = view("running", true, "b")
enabled.revoke_session()
expect()
running.revoke_session()
expect("revoke_session")
assert(not view("running", false, "b").approve_session)
view("working", false)
local three = view("approval", false, "c")
chat.key(s, {name = "escape"})
three.approve_session()
expect("deny", "c")
view("approval", false, "d")
chat.key(s, {name = "enter", ctrl = true})
expect("approve", "d")

-- The clock runs before and after 45 seconds. An interrupt is only available
-- for a verified active call. An old button cannot affect the next command.
local waiting, text = view("running", false, "d", {elapsed = 2, canInterrupt = false})
assert(not waiting.interrupt and text:find("00:02", 1, true))
local active, status = view("running", false, "d", {elapsed = 46, canInterrupt = true})
assert(status:find("已等待", 1, true) and status:find("00:46", 1, true))
assert(status:find("中止远端命令", 1, true) and status:find("停止等待", 1, true))
local continued, later = view("running", false, "d", {elapsed = 3723, canInterrupt = true})
assert(later:find("1:02:03", 1, true))
chat.key(s, {name = "enter"})
chat.key(s, {name = "enter", ctrl = true})
expect()
active.interrupt()
continued.interrupt()
continued.interrupt()
expect("interrupt", "d")
local sentSignal = view("running", false, "d", {elapsed = 3724, interrupting = true, canInterrupt = true})
assert(not sentSignal.interrupt)
active.interrupt()
expect()
view("working", true)
local nextCall = view("running", true, "e", {elapsed = 1, canInterrupt = true})
assert(nextCall.interrupt and nextCall.revoke_session)
active.interrupt()
expect()
local unverified = view("running", true, "e", {elapsed = 2, canInterrupt = false})
assert(not unverified.interrupt)
nextCall.interrupt()
expect()

-- Esc and the ordinary stop button end local waiting without sending Ctrl+C.
local stop = view("running", true, "f", {elapsed = 10, canInterrupt = true})
stop.back()
expect("cancel")
view("idle", false)
view("running", false, "g", {elapsed = 10, canInterrupt = true})
chat.key(s, {name = "escape"})
expect("cancel")
local lost = view("lost", false)
assert(not lost.enable_session and not lost.approve_session and not lost.revoke_session)
nextCall.interrupt()
three.approve_session()
idle.enable_session()
expect()
chat.key(s, {name = "escape"})
expect("close")
chat.unmount(s)
expect()
print("Chat buttons, approvals, elapsed time, interrupt and stale input checks passed")
