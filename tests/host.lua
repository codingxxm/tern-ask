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
    runtime = {os = "macos"},
    i18n = {t = function(key, args)
        local pattern = assert(catalogs[locale][key], key)
        return (pattern:gsub("{(%w+)}", function(field) return assert(args[field]) end))
    end},
    on = function(name, fn) assert(name == "message"); message = fn end,
    block = {define = function(name, def) assert(name == "chat"); chat = def end},
    timer = function() return {cancel = function() end} end,
    ui = {
        node = function(kind, opts, children)
            return {kind = kind, props = opts, children = children or opts.spans, label = opts.label or opts.placeholder}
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
    local mode, rows = progress.mode or "ssh", progress.rows or {}
    local target = progress.target or (mode == "ssh" and "qa@host" or mode == "local" and "macOS" or "")
    if not progress.rows and (phase == "approval" or phase == "running") then
        rows[1] = {kind = "tool", key = "tool1", mode = progress.rowMode or mode,
            status = phase == "approval" and "pending" or "running", command = progress.command or "uname"}
    end
    assert(message({data = {op = "view", token = "fixture", phase = phase,
        mode = mode, target = target, auto = auto, ticket = ticket, rows = rows,
        elapsed = progress.elapsed, canInterrupt = progress.canInterrupt,
        interrupting = progress.interrupting, context = progress.context}}).ok)
    local actions, labels, nodes = {}, {}, {}
    local function visit(node)
        if node.kind then nodes[node.kind] = node.props end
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
    local rendered = chat.view(s)
    visit(rendered.main)
    visit(rendered.dock)
    if phase ~= "running" then assert(not actions.interrupt) end
    return actions, table.concat(labels, " "), nodes
end

assert(not view("idle", false).enable_session)
locale = "en"
local context = "Directory /tmp/项目 · /context"
local _, englishIdle, initial = view("idle", false, "en", {context = {dir = "/tmp/项目"}})
assert(initial.editor.placeholder == catalogs.en.ui_ask and not initial.editor.prompt)
assert(englishIdle:find(catalogs.en.ui_ssh, 1, true) and englishIdle:find(context, 1, true))
local _, englishApproval, pending = view("approval", false, "en2", {context = {dir = "/tmp/项目"}})
assert(englishApproval:find("Allow once", 1, true) and englishApproval:find(context, 1, true))
assert(pending.tool.title == catalogs.en.ui_ssh and pending.code.lang == "bash" and pending.code.text == "uname")
assert(englishApproval:find(catalogs.en.ui_ssh, 1, true) and englishApproval:find("qa@host", 1, true))
local _, englishTime, beforeOutput = view("running", false, "en2", {elapsed = 75, canInterrupt = true})
assert(beforeOutput.tool.collapsible and beforeOutput.tool.collapsed and not beforeOutput.code)
assert(englishTime:find("Elapsed 01:15", 1, true) and not englishTime:find(context, 1, true))
assert(englishTime:find("qa@host", 1, true))

-- Tern remembers a click while the key and initial fold stay unchanged.
-- The body must keep receiving the full stream even when hidden.
for _, mode in ipairs({"local", "ssh"}) do
    local call = {kind = "tool", key = "tool2", mode = mode, command = "pwd", status = "running", output = "start"}
    local rows = {{kind = "user", text = "check"}, call}
    local function checkFold()
        local running = call.status == "running"
        local _, _, nodes = view(running and "running" or "idle", false, running and "call" or nil,
            {mode = mode, rows = rows})
        local tool = nodes.tool
        assert(tool.collapsible and tool.collapsed and tool.preview == nil)
        assert(tool.status == call.status and nodes.code.text == call.output)
        return assert(tool.key)
    end
    local key = checkFold()
    call.output = "start\n" .. string.rep("more\n", 80)
    assert(checkFold() == key)
    call.status = "done"
    table.remove(rows, 1) -- trimming old history moves the tool to another index
    assert(checkFold() == key)
    call = {kind = "tool", key = "tool3", mode = mode, command = "pwd", status = "error", output = "failed"}
    table.insert(rows, call) -- same command and original index, distinct fold
    assert(checkFold() ~= key)
end

-- Local runs and chat must not suggest that SSH is involved. Previous tools
-- in the transcript keep their own mode independently of the active target.
for _, lang in ipairs({"zh", "en"}) do
    locale = lang
    local dict = catalogs[lang]
    local noRun, chatText = view("idle", false, "unused", {mode = "chat"})
    assert(noRun.submit and noRun.back and not noRun.enable_session)
    assert(chatText:find(dict.chat_only, 1, true) and not chatText:find("SSH", 1, true))
    local chatApproval = view("approval", false, "unused", {mode = "chat", rowMode = "local"})
    assert(not chatApproval.approve and not chatApproval.approve_session)
    chat.key(s, {name = "enter", ctrl = true})
    expect()
    local _, _, history = view("idle", false, nil, {mode = "chat", rows = {
        {kind = "tool", key = "tool4", mode = "local", command = "pwd", status = "done"},
        {kind = "reply", text = "ok"},
    }})
    assert(history.message.author == "Ask" and history.tool.title == dict.ui_local)
    local localActions, localIdle = view("idle", false, "mac", {mode = "local",
        context = {dir = "/tmp/mac", localPane = true}})
    assert(localActions.enable_session and localIdle:find("macOS", 1, true))
    assert(localIdle:find("/tmp/mac", 1, true) and localIdle:find("/context", 1, true))
    assert(localIdle:find(dict.ui_local, 1, true) and not localIdle:find("SSH", 1, true))
    local _, localTime = view("running", false, "mac", {mode = "local", elapsed = 4})
    assert(localTime:find("macOS", 1, true) and localTime:find(dict.ui_running, 1, true))
    assert(not localTime:find("SSH", 1, true))
    local active, activeText = view("running", false, "mac", {mode = "local", elapsed = 8, canInterrupt = true})
    assert(activeText:find(dict.ui_interrupt, 1, true) and not activeText:find("远端", 1, true))
    active.interrupt()
    expect("interrupt", "mac")
end
tern.runtime.os = "windows"
for _, cmd in ipairs({"Get-Location", "Get-Location\nGet-ChildItem"}) do
    local localButtons, approval, win = view("approval", false, "win", {
        mode = "local", target = "Windows", command = cmd})
    assert(win.tool.title == catalogs.en.ui_local and win.code.lang == "powershell" and win.code.text == cmd)
    assert(approval:find("Windows", 1, true) and approval:find(catalogs.en.ui_local, 1, true))
    assert(not approval:find("SSH", 1, true) and localButtons.approve and localButtons.approve_session)
    if cmd:find("\n") then assert(approval:find(catalogs.en.ui_run_script, 1, true)) end
    local remoteButtons, _, winRemote = view("approval", false, "win", {target = "qa@host"})
    assert(winRemote.code.lang == "bash")
    localButtons.approve()
    view("approval", false, "win", {target = "qa@other"})
    remoteButtons.approve_session()
    expect()
end
tern.runtime.os = "macos"
local mismatched = view("approval", false, "wrong", {mode = "ssh", rowMode = "local"})
assert(not mismatched.approve and not mismatched.approve_session)
chat.key(s, {name = "enter", ctrl = true})
expect()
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
assert(status:find(catalogs.zh.ui_interrupt, 1, true) and status:find("停止等待", 1, true))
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
print("Ask modes, targets, command previews, output folding, approvals, timers, interrupts and stale input checks passed")
