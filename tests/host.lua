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
        button = function(text, opts) return {click = opts.actions.click, label = text, props = opts} end,
        span = label, badge = label,
        text = function(value) return type(value) == "string" and label(value) or {children = value} end,
    },
}
local env = setmetatable({}, {__index = _G})
function env.require(name)
    if name == "./panes" or name == "./target" then return assert(loadfile(name..".luau", "t", env))() end
    if name == "./followqueue" then return dofile("followqueue.luau") end
    if name == "./watchui" then return assert(loadfile("watchui.luau", "t", env))() end
    if name == "./completion" then return assert(loadfile("completion.luau", "t", env))() end
    if name == "./sourceui" then return assert(loadfile("sourceui.luau", "t", env))() end
    if name == "./journalui" then return assert(loadfile("journalui.luau", "t", env))() end
    if name == "./remote" then return assert(loadfile("remote.luau", "t", env))() end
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
    local item
    if op then
        item = assert(table.remove(sent, 1), "missing " .. op)
        assert(item.op == op and item.ticket == ticket, "unexpected " .. item.op)
    end
    assert(#sent == 0, "unexpected extra input")
    return item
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
        zoomed = progress.zoomed, canFill = progress.canFill,
        monitor = progress.monitor, attachment = progress.attachment, readOnly = progress.readOnly,
        sourceBusy = progress.sourceBusy, privacy = progress.privacy,
        route = progress.route, probed = progress.probed, separateSource = progress.separateSource,
        mode = mode, target = target, auto = auto, ticket = ticket, rows = rows,
        reason = progress.reason, preference = progress.preference,
        options = progress.options, modeTicket = progress.modeTicket,
        allowIdleSession = progress.allowIdleSession, production = progress.production,
        restricted = progress.restricted, allowRestricted = progress.allowRestricted,
        elapsed = progress.elapsed, canInterrupt = progress.canInterrupt,
        interrupting = progress.interrupting, context = progress.context}}).ok)
    local actions, labels, nodes = {}, {}, {}
    local function visit(node)
        if node.kind then nodes[node.kind] = node.props end
        if node.props and node.props.key then nodes["key:" .. node.props.key] = node.props end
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

-- Clickable evidence resolves against the exact immutable receipt. Bogus
-- and redacted citations never become clickable or read a live terminal.
do
    local r={at="10:11:12",source="node-b",kind="screen",mode="chat",count=4,hidden=1,
        text="before\nERROR E421\nafter\n[已隐藏]",evidence={lineCount=4,clues={2}}}
    local opts={rows={{kind="user",text="why?",key="q8",receipt=r},
        {kind="text",text="Need to retry [L2] [L99999] [L4]"}}}
    local buttons,label=view("idle",false,nil,opts)
    assert(buttons.evidence)
    buttons.evidence()
    local _,text,details=view("idle",false,nil,opts)
    assert(text:find("node-b",1,true) and text:find("10:11:12",1,true))
    assert(details.code.text:find("▸ L2  ERROR E421",1,true))
    assert(not details.code.text:find("L99999",1,true))
    buttons.evidence()
    r.evidence.clues=nil
    opts.rows[2].text="Unsupported [L99999] [L4]"
    assert(not view("idle",false,nil,opts).evidence)
    r.expired,r.text=true,nil
    assert(not view("idle",false,nil,opts).evidence)
end

assert(not view("idle", false).enable_session)
-- An occupied shell has one low-noise status and never offers execution.
-- Keep the host in old tool details too, without leaking detection internals.
for _, lang in ipairs({"en", "zh"}) do
    locale = lang
    local dict = catalogs[lang]
    local opts = {mode = "terminal", modeTicket = "readonly", target = "api-worker-03",
        attachment = {kind = "live"}, readOnly = true, sourceBusy = true}
    local buttons, text, nodes = view("idle", false, nil, opts)
    assert(buttons.attach_preview and buttons.watch_start and not buttons.attach_off)
    assert(not buttons.mode_picker and not buttons.enable_session)
    assert(nodes["key:preview"].icon == "eye" and nodes["key:preview"].title == dict.ui_attach_preview)
    assert(nodes["key:context"].title == dict.ui_busy and not text:find(dict.ui_busy, 1, true))
    assert(text:find(opts.target, 1, true) and text:find(dict.ui_watch_readonly, 1, true))
    opts.sourceBusy = false
    opts.rows = {{kind = "tool", key = "tool9", command = "pwd", status = "done",
        mode = "terminal", inferred = true, target = "old-worker"}}
    local _, history, detail = view("idle", false, nil, opts)
    assert(detail["key:context"].title == dict.ui_readonly and history:find("old-worker", 1, true))
    assert(not history:find("根据提示符推测", 1, true) and not history:find("inferred from prompt", 1, true))
    opts.privacy = {noExecution = true}
    local _, disabled = view("idle", false, nil, opts)
    assert(disabled:find(dict.ui_perm_disabled, 1, true))
    opts.production, opts.route, opts.probed = true, "Gateway", "prod-east"
    local _, target = view("idle", false, nil, opts)
    assert(target:find(dict.ui_production, 1, true) and target:find("Gateway", 1, true)
        and target:find("prod-east", 1, true))
end
-- Folding and clear confirmation are local UI state. A stale confirmation
-- must never clear the monitor. A triggered alert opens the panel again.
do
    local w = {stopped=true, elapsed="00:12", rows=26, added=1, repeated=24, errors=0,
        info=26, warnings=0, attachCount=26, previewCount=26, expanded=true, text="INFO example"}
    local opts = {modeTicket="watch", monitor=w, readOnly=true, attachment={kind="live"}}
    local buttons, text, nodes = view("idle",false,nil,opts)
    assert(nodes.card and nodes.code and text:find("附加 26 行",1,true))
    assert(not buttons.watch_stop and not buttons.watch_clear)
    buttons.watch_fold()
    local folded, _, foldedNodes = view("idle",false,nil,opts)
    assert(folded.watch_fold and not folded.watch_attach and not foldedNodes.code)
    folded.watch_close()
    local confirmation = view("idle",false,nil,opts)
    assert(confirmation.watch_cancel and confirmation.watch_clear)
    chat.key(s,{name="escape"})
    confirmation.watch_clear()
    expect()
    opts.monitor = setmetatable({matched=true,stopped=false,rule="test",hit="error"}, {__index=w})
    local triggered = view("idle",false,nil,opts)
    assert(triggered.watch_attach and triggered.watch_stop)
    triggered.watch_close()
    view("idle",false,nil,opts).watch_clear()
    assert(expect("watch","watch").value == "clear")
    view("idle",false)
end
-- Exercise the rendered buttons, including a draft that outlives both changes.
for _, lang in ipairs({"zh", "en"}) do
    locale = lang
    local split, splitText = view("idle", false, nil, {zoomed = false})
    assert(splitText:find(catalogs[lang].ui_fullscreen, 1, true))
    chat.key(s, {text = "草稿 ✨"})
    split.ask_layout()
    assert(expect("layout").value == "full")
    local full, fullText, fullNodes = view("idle", false, nil, {zoomed = true})
    assert(fullText:find(catalogs[lang].ui_split, 1, true))
    assert(fullNodes.editor.text == "草稿 ✨")
    full.ask_layout()
    assert(expect("layout").value == "split")
    local restored = view("idle", false, nil, {zoomed = false})
    restored.submit()
    assert(expect("ask").text == "草稿 ✨")
end
assert(not view("idle", false).ask_layout)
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

local function openModes(ticket, opts)
    opts.modeTicket = "modes-" .. ticket
    local toolbar = view("idle", false, ticket, opts)
    assert(toolbar.mode_picker and not toolbar.enable_session and not toolbar.enable_restricted)
    toolbar.mode_picker()
    return view("idle", false, ticket, opts)
end

-- Compact directory names expand in the mode menu before any session grant.
do
    local dir = "/opt/application/services/服务日志"
    local opts = {mode="local", modeTicket="dir", reason="reason_local",
        context={localPane=true, dir=dir}, attachment={kind="live"}, allowRestricted=true}
    local toolbar, brief = view("idle", false, "dir", opts)
    assert(brief:find("…/服务日志", 1, true) and not brief:find(dir, 1, true))
    toolbar.mode_picker()
    local opened, details = view("idle", false, "dir", opts)
    assert(details:find(dir, 1, true) and opened.enable_session and opened.enable_restricted)
    chat.key(s, {name="escape"})
    opened.enable_session()
    opened.enable_restricted()
    expect()
    toolbar = view("idle", false, "dir", opts)
    toolbar.mode_picker()
    local beforeHide = view("idle", false, "dir", opts)
    beforeHide.back()
    expect("hide")
    assert(not view("idle", false, "dir", opts).enable_session)
    beforeHide.enable_session()
    expect()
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
    local localActions, localIdle = openModes("mac", {mode = "local",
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
local idle, translated = openModes("first", {context = {manual = false}})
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

-- Editing is a local draft, not approval. Native edit events use UTF-16.
do
    local copied, toast
    function cx:copy(text) copied = text end
    function cx:toast(level, text) toast = {level, text} end
    local script = "echo 🌱"
    local function pending()
        return view("approval", false, "edit", {command = script})
    end
    local actions = pending()
    actions.copy_script()
    assert(copied == script and toast[1] == "success")
    actions.fill_script()
    assert(toast[1] == "warning")
    actions.edit_script()
    actions.approve() -- stale click before edit
    chat.key(s, {name="enter", ctrl=true})
    local editing, _, editNodes = pending()
    assert(not editing.approve and not editing.approve_session and editing.review_script)
    assert(editNodes.editor.text == script and not editNodes.editor.sendable)
    chat.event(s, {ev="edit", id="dock.composer.revision", from=5, to=7, len=7, text="OK", cursor=7}, cx)
    chat.key(s, {name="enter", shift=true})
    chat.key(s, {text="pwd"})
    local review, _, edited = pending()
    assert(edited.editor.text == "echo OK\npwd")
    expect()
    review.review_script()
    review.review_script()
    assert(expect("revise", "edit").text == "echo OK\npwd")
    local revised = view("approval", false, "revised", {command="echo OK\npwd"})
    revised.edit_script()
    chat.key(s, {text="\27"})
    chat.key(s, {name="enter"})
    assert(toast[1]=="warning" and s.revision)
    chat.key(s, {name="escape"})
    assert(not s.revision)
    expect()
    local fill = view("approval", false, "fill", {canFill=true,mode="local"})
    fill.fill_script()
    fill.approve()
    expect("fill", "fill")
end

do
    local limited = openModes("limited", {allowRestricted=true})
    assert(limited.enable_restricted and limited.enable_session)
    limited.enable_restricted()
    expect("enable_restricted","limited")
    local active = view("idle", false, nil, {allowRestricted=true,restricted=true})
    assert(active.revoke_session and not active.enable_session and not active.enable_restricted)
    active.revoke_session()
    expect("revoke_session")
    local prod = openModes("prod",{production=true,allowRestricted=true})
    assert(not prod.enable_session and not prod.enable_restricted)
    limited.enable_restricted()
    expect()
    local approve = view("approval",false,"prod-call",{production=true,allowRestricted=true})
    assert(not approve.approve_session and approve.approve and approve.deny)
    assert(not openModes("terminal",{mode="terminal",allowRestricted=true}).enable_restricted)
end

local one = view("approval", false, "a", {zoomed = false})
assert(one.approve_session and one.approve and one.deny and not one.enable_session)
one.ask_layout()
assert(expect("layout").value == "full")
one = view("approval", false, "a", {zoomed = true})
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
local running = view("running", true, "b", {zoomed = true})
running.ask_layout()
assert(expect("layout").value == "split")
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

-- Mode picker, bilingual detection reasons, foreground warnings and terminal interrupt.
local s2 = chat.init(cx, {"picker-fixture"})
local function listen2()
    local request = {data = {op = "input", token = "picker-fixture"}}
    function request:reply(data)
        table.insert(sent, data)
        if data.op ~= "close" then listen2() end
    end
    assert(message(request) == nil)
end
listen2()
local function view2(phase, auto, ticket, progress)
    progress = progress or {}
    local mode, rows = progress.mode or "terminal", progress.rows or {}
    if not progress.rows and (phase == "approval" or phase == "running") then
        rows[1] = {kind = "tool", key = "t1", mode = mode,
            status = phase == "approval" and "pending" or "running", command = progress.command or "uname -a"}
    end
    assert(message({data = {op = "view", token = "picker-fixture", phase = phase,
        mode = mode, target = progress.target or "vm-10-186-ubuntu",
        reason = progress.reason, preference = progress.preference or "auto",
        options = progress.options or {background = true, terminal = true},
        modeTicket = progress.modeTicket, allowIdleSession = progress.allowIdleSession,
        auto = auto, ticket = ticket, rows = rows,
        elapsed = progress.elapsed, canInterrupt = progress.canInterrupt,
        interrupting = progress.interrupting, context = progress.context}}).ok)
    local actions, labels = {}, {}
    local function visit(node)
        if node.label then table.insert(labels, node.label) end
        if node.click then
            local act, value = node.click:match("^([%w_]+)=(.+)$")
            act = act or node.click
            actions[act] = function()
                chat.event(s2, {ev = "action", act = act, value = value}, cx)
            end
        end
        for _, child in ipairs(node.children or {}) do visit(child) end
    end
    local rendered = chat.view(s2)
    visit(rendered.main)
    visit(rendered.dock)
    return actions, table.concat(labels, " ")
end

-- Check live bilingual rendering for Auto + Bastion detected, and idle pre-auth gate.
locale = "zh"
local pActions, pZh = view2("idle", false, "tk1", {reason = "reason_bastion", modeTicket = "mt1", allowIdleSession = false})
assert(pZh:find(catalogs.zh.ui_terminal, 1, true) and pZh:find(catalogs.zh.reason_bastion, 1, true))
assert(not pActions.enable_session, "idle enable_session must stay hidden before first terminal approval")
assert(pActions.mode_picker, "mode picker toggle visible while idle")

locale = "en"
local _, pEn = view2("idle", false, "tk1", {reason = "reason_bastion", modeTicket = "mt1", allowIdleSession = true})
assert(pEn:find(catalogs.en.ui_terminal, 1, true) and pEn:find(catalogs.en.reason_bastion, 1, true))

-- Opening mode picker, closing with Escape without closing chat, then selecting a mode.
locale = "zh"
local closedActs = view2("idle", false, "tk1", {reason = "reason_bastion", modeTicket = "mt2", allowIdleSession = false})
closedActs.mode_picker()
-- Escape closes the open picker without sending op=close.
chat.key(s2, {name = "escape"})
expect()
-- Reopen picker and click Forced Background.
local reopened = view2("idle", false, "tk1", {reason = "reason_bastion", modeTicket = "mt3", allowIdleSession = false})
reopened.mode_picker()
local openActs, openText = {}, {}
local function collectPicker(node)
    if node.label then table.insert(openText, node.label) end
    if node.click then
        local act, value = node.click:match("^([%w_]+)=(.+)$")
        act = act or node.click
        openActs[act] = function() chat.event(s2, {ev = "action", act = act, value = value}, cx) end
    end
    for _, child in ipairs(node.children or {}) do collectPicker(child) end
end
collectPicker(chat.view(s2).dock)
assert(openActs.mode_auto and openActs.mode_background and openActs.mode_terminal and openActs.mode_chat)
openActs.mode_background()
local modeEvt = assert(table.remove(sent, 1))
assert(modeEvt.op == "mode" and modeEvt.value == "background" and modeEvt.ticket == "mt3")
expect()

-- Terminal approval shows foreground warning; running shows hint and active Interrupt button.
local termApp, termAppText = view2("approval", false, "t-app", {mode = "terminal", reason = "reason_bastion"})
assert(termAppText:find(catalogs.zh.ui_terminal_confirm, 1, true))
assert(termApp.approve and termApp.approve_session and termApp.deny)
local termRun, termRunText = view2("running", false, "t-run", {
    mode = "terminal", reason = "reason_bastion", elapsed = 5, canInterrupt = true,
})
assert(termRunText:find(catalogs.zh.ui_terminal_running, 1, true))
assert(termRunText:find(catalogs.zh.ui_terminal_running_hint, 1, true))
assert(termRun.interrupt, "terminal mode must expose Interrupt command button when canInterrupt=true")
termRun.interrupt()
expect("interrupt", "t-run")
chat.unmount(s2)

print("Ask layout, modes, targets, command previews, output folding, approvals, timers, interrupts and stale input checks passed")

do
    local state=chat.init(cx,{"paste-test"})
    state.phase,state.modeTicket,state.attachRev="idle","doc",3
    local txt=string.rep("INFO line\n",20)
    chat.key(state,{name="paste",text=txt})
    assert(state.draft=="" and #state.queue==1 and state.queue[1].op=="document")
    assert(state.queue[1].action=="paste" and state.queue[1].value==txt)
    state.switching=false
    chat.event(state,{id="dock.composer.draft",ev="edit",text=txt,from=0,to=0,len=0,cursor=0},cx)
    assert(#state.queue==2 and state.queue[2].action=="paste")
    state.switching=false
    chat.key(state,{name="paste",text="file:///tmp/Example%20Name.log"})
    assert(state.queue[3].action=="file" and state.queue[3].value=="/tmp/Example Name.log")
end

do
    local warnings=0
    local c={render=function()end,frame=function()end,toast=function()warnings=warnings+1 end}
    local state=chat.init(c,{"busy-paste"})
    state.phase,state.followToken,state.ticket="running","turn","busy"
    local text=string.rep("ERROR password=fixture\n",10)
    chat.key(state,{name="paste",text=text})
    chat.event(state,{id="dock.composer.draft",ev="send",text=text},c)
    assert(state.draft=="" and not (state.followups and #state.followups>0) and #state.queue==0 and warnings==2)
    state.phase,state.modeTicket="idle","test"
    chat.key(state,{name="paste",text="/file /logs/a.yml"})
    assert(#state.queue==0 and state.draft=="/file /logs/a.yml")
    state.draft,state.cursor="",0
    chat.key(state,{name="paste",text="/logs/a%23b.yml"})
    assert(state.queue[1].value=="/logs/a%23b.yml")
    state.switching=false
    chat.key(state,{name="paste",text="file:///logs/file%00a.log"})
    assert(#state.queue==1 and warnings==3)
end

-- A failed registration must never bind an older snapshot to the text
-- just typed while waiting, or discard the parent queue on a branch.
do
    local c={render=function()end,frame=function()end,toast=function()end}
    local st=chat.init(c,{"retry-collision"})
    local function frame(d)
        d.op,d.token,d.rows,d.mode,d.target,d.attachRev="view","retry-collision",{},"local","macOS",1
        assert(message({data=d}).ok)
    end
    frame({phase="working",followToken="active"})
    chat.key(st,{name="q",text="new draft"})
    st.pinNext=true
    frame({phase="idle",restoreDraft="original",attachment={kind="screen",text="sample A",count=1}})
    assert(st.draft=="original" and st.attachment.text=="sample A" and not st.pinNext)
    assert(st.paused and #st.followups==1 and st.followups[1].text=="new draft")
    frame({phase="idle",reset="fork",journalDepth=1})
    assert(st.draft=="" and #st.followups==0)
    frame({phase="idle",reset="parent",journalDepth=0})
    assert(st.draft=="original" and st.followups[1].text=="new draft" and st.paused)
    assert(st.followups[1].stale and not st.followups[1].token and not st.followups[1].pin)
    frame({phase="idle",reset="fork2",journalDepth=1})
    frame({phase="idle",reset="new"})
    assert(st.draft=="" and #st.followups==0 and next(st.parentDrafts)==nil)
end
