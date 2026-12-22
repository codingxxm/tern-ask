local tern = require("tern")
local remote = require("./remote")
local rpc = require("./rpc")
local target = require("./target")
local routing = require("./routing")
local localjob = require("./localjob")
local background = require("./background")
local context = require("./context")
local t = require("./i18n")
local chats = {}
local serial = 0

local function nonce()
    serial = serial + 1
    return tern.sha256(tostring(tern.now()) .. "/" .. serial .. "/" .. math.random()):sub(1, 16)
end

local function snapshot(cx, id)
    if not id then return nil end
    local pane = cx.session:pane(id)
    if not remote.terminal(pane) then return nil end
    local data = cx.session:read(id, {scrollback = false, lines = 60, max_chars = 8000})
    if not data or type(data.lines) ~= "table" then data = {lines = {}} end
    local running = type(pane.running) == "table" and pane.running or {}
    return {
        kind = pane.kind, program = pane.program, promptReady = pane.at_prompt == true, busy = pane.busy == true,
        pane = id, cwd = pane.cwd, line = remote.running(pane), ms = running.ms or 0,
        prompt = data.lines[#data.lines] or "", lines = data.lines,
    }
end

-- Never change the execution target under an existing approval.
local function current(s, cx)
    if s.dead or s.phase == "lost" or not cx then return false end
    local source = s.source
    local pane = cx.session:pane(source.pane)
    if not remote.terminal(pane) then return false end
    if s.mode == "chat" then return true end
    if not routing.owned(cx, source.pane) or pane.kind ~= source.kind or pane.program ~= source.program then return false end
    if s.mode == "local" and (pane.busy or not pane.at_prompt or pane.cwd ~= source.cwd) then return false end
    return remote.running(pane) == source.line
        and (type(pane.running) == "table" and pane.running.ms or 0) >= source.ms
end

local function stop(s)
    s.auto, s.offer = false, nil
    if s.client then s.client:stop(); s.client = nil end
    if s.timeout then s.timeout:cancel(); s.timeout = nil end
    if s.call then
        if s.call.job then s.call.job:detach() end
        s.call.row.status = "cancelled"
        s.call = nil
    end
end

local function close(s, cx)
    if s.dead then return end
    s.dead = true
    chats[s.chat] = nil
    stop(s)
    if cx and cx.session:pane(s.chat) then cx.layout:close(s.chat) end
end

local function contextView(s)
    if not s.destination then return nil end
    return {dir = s.context.dir, manual = s.overrides.dir ~= nil, localPane = s.mode == "local"}
end

local listen
local function paint(s, cx)
    if s.dead then return end
    if s.pending then s.pending:cancel(); s.pending = nil end
    -- Use one update in flight. During a large stream only the newest
    -- snapshot matters. Tern diffs the view into native append operations.
    if s.sending then s.dirty = true; return end
    s.sending, s.dirty = true, false
    -- Bind a pre-authorization click to this idle composer only.
    if s.phase == "idle" and not s.auto and s.destination then
        s.offer = s.offer or nonce()
    else
        s.offer = nil
    end
    cx.hosts:send("local", {
        op = "view", token = s.token, rows = s.rows, phase = s.phase,
        mode = s.mode, target = s.target, context = contextView(s), auto = s.auto, ticket = s.call and s.call.ticket or s.offer,
        elapsed = s.call and s.call.elapsed, canInterrupt = s.call and s.call.canInterrupt,
        interrupting = s.call and s.call.interrupting,
    }):next(function(reply, err, nextCx)
        if s.dead or not nextCx then return end
        s.sending = false
        if err or not reply or not reply.ok then
            if not s.started and tern.now() - s.start < 3000 then
                tern.timer(80, function(n) paint(s, n) end)
                return
            end
            if nextCx.session:pane(s.chat) then nextCx:toast("error",t("chat_disconnect")) end
            close(s, nextCx)
            return
        end
        if not s.started then
            s.started = true
            listen(s, nextCx)
        end
        if s.dirty then paint(s, nextCx) end
    end)
end

local function schedule(s)
    if s.pending then return end
    s.pending = tern.timer(40, function(cx)
        s.pending = nil
        paint(s, cx)
    end)
end

local function halt(s, cx, message, lost)
    if s.dead or s.phase == "lost" then return end
    stop(s)
    s.phase = lost and "lost" or "idle"
    table.insert(s.rows, {kind = "notice", text = message})
    paint(s, cx)
end

local function arm(s)
    if s.timeout then s.timeout:cancel() end
    s.timeout = tern.timer(120000, function(cx)
        if s.phase == "working" then halt(s, cx, t("chat_timeout")) end
    end)
end

local function finishTool(s, cx, status, message, code)
    local call = s.call
    s.phase, s.call = "working", nil
    if call.start then call.row.took = math.max(0, math.floor(tern.now() - call.start)) end
    call.row.status, call.row.output, call.row.exit = status, message, code
    arm(s)
    paint(s, cx)
    local report = code and ("exit "..code.."\n"..message) or message
    if s.interrupted then
        report = report .. t("chat_interrupted")
    end
    if s.client:result(call.id, report, status ~= "done") == false then
        halt(s, cx, t("chat_delivery"))
    end
end

-- Wall time belongs to this private channel. Output comes from the child
-- callbacks, not a timer polling screen contents.
local function tick(s, call)
    tern.timer(1000, function(cx)
        if s.dead or s.call ~= call then return end
        call.elapsed = math.max(0, math.floor((tern.now() - call.start) / 1000))
        paint(s, cx)
        tick(s, call)
    end)
end

local function interrupt(s, cx, event)
    local call = s.call
    if s.phase ~= "running" or not call or call.ticket ~= event.ticket
        or call.interrupting or not call.canInterrupt or not call.job then return end
    if cx.session:focused() ~= s.chat then
        cx:toast("warning", t("chat_select"))
    elseif call.job:interrupt() then
        call.interrupting, call.canInterrupt, s.interrupted = true, false, true
    else
        cx:toast("warning", t("chat_interrupt_failed"))
    end
    paint(s, cx)
end

local function execute(s, cx)
    local call = s.call
    if not s.destination or not current(s, cx) or (not s.auto and cx.session:focused() ~= s.chat) then
        halt(s, cx, t("ssh_changed"), true)
        return
    end
    call.start, call.elapsed, call.canInterrupt = tern.now(), 0, false
    call.row.status, s.phase = "running", "running"
    local function active()
        return not s.dead and s.call == call and s.phase == "running"
    end
    local function failed(message, n)
        if not active() then return end
        s.channelError, s.auto = true, false
        table.insert(s.rows, {kind = "notice", text = message})
        finishTool(s, n, "error", message .. t("chat_no_retry"))
    end
    local handlers = {
        valid = function(n) return active() and current(s, n) end,
        started = function(n)
            if not active() then return end
            call.canInterrupt = true
            paint(s, n)
        end,
        output = function(text)
            if active() then call.row.output = text; schedule(s) end
        end,
        done = function(text, code, n)
            if not active() then return end
            local status = code == 0 and "done" or "error"
            if code == 130 and call.interrupting then
                status = "cancelled"
                text = t("chat_interrupted_exit") .. text
            end
            finishTool(s, n, status, text, code)
        end,
        error = failed,
    }
    paint(s, cx)
    tick(s, call)
    routing.verify(s.source, s.destination, cx, function(verified, n)
        if not active() then return end
        if not verified or not current(s, n) or (not s.auto and n.session:focused() ~= s.chat) then
            halt(s, n, t("ssh_changed"), true)
            return
        end
        local marker = "ternask_" .. nonce()
        local ok, job
        if s.mode == "local" then
            ok, job = pcall(localjob.start, call.context.dir, call.row.command, marker, handlers)
        else
            ok, job = pcall(background.start, s.destination, s.source.cwd, call.row.command,
                marker, handlers, call.context)
        end
        if not ok then failed(t(s.mode == "local" and "local_start" or "ssh_start"), n); return end
        call.job = job
    end)
end

local function decide(s, cx, event)
    if event.op == "revoke_session" then
        if s.auto then
            s.auto = false
            paint(s, cx)
        end
        return
    end
    if event.op == "enable_session" then
        if s.phase ~= "idle" or not s.offer or event.ticket ~= s.offer then return end
        if cx.session:focused() ~= s.chat or not s.destination or not current(s, cx) then
            cx:toast("warning", t("chat_verify"))
            return
        end
        s.auto, s.offer = true, nil
        paint(s, cx)
        return
    end
    local call = s.call
    if s.phase ~= "approval" or not call or event.ticket ~= call.ticket then return end
    if event.op == "deny" then
        finishTool(s, cx, "cancelled", t("chat_denied"))
    elseif event.op == "approve" or event.op == "approve_session" then
        if cx.session:focused() ~= s.chat then
            halt(s, cx, t("chat_focus"), true)
            return
        end
        s.auto = event.op == "approve_session"
        execute(s, cx)
    end
end

local function callbacks(s)
    return {
        text = function(delta, cx)
            if s.dead or s.phase ~= "working" then return end
            local row = s.rows[#s.rows]
            if not row or row.kind ~= "text" then
                row = {kind = "text", text = ""}
                table.insert(s.rows, row)
            end
            if #row.text + #delta > 65536 then halt(s, cx, t("chat_long")); return end
            row.text = row.text .. delta
            schedule(s)
        end,
        tool = function(id, command, cx)
            if s.dead or s.phase ~= "working" then return end
            local script, reason = remote.prepare(command)
            if s.interrupted then script, reason = nil, t("chat_stop_tools") end
            if not s.destination or s.channelError then
                script, reason = nil, t("chat_explain")
            end
            if not script then
                -- Nothing has been sent to the PTY. Give the pending RPC call
                -- a tool error so the model can repair it in the same turn.
                s.invalid = s.invalid + 1
                if s.invalid > 3 then
                    halt(s, cx, t("chat_checks") .. reason)
                    return
                end
                local message = t("chat_skipped") .. reason
                table.insert(s.rows, {kind = "notice", text = message})
                arm(s)
                paint(s, cx)
                if s.invalid == 3 then
                    message = message .. t("chat_answer")
                end
                if s.client:result(id, message, true) == false then
                    halt(s, cx, t("chat_validation"))
                end
                return
            end
            if s.timeout then s.timeout:cancel(); s.timeout = nil end
            if not current(s, cx) then
                halt(s, cx, t("ssh_changed"), true)
                return
            end
            -- Row positions change when old messages roll out of the transcript.
            s.toolNumber = s.toolNumber + 1
            local row = {kind = "tool", key = "tool-" .. s.toolNumber,
                mode = s.mode, command = script, status = "pending"}
            table.insert(s.rows, row)
            s.call = {id = id, ticket = nonce(), row = row, context = s.context}
            if s.auto then
                execute(s, cx)
                return
            end
            s.phase = "approval"
            paint(s, cx)
        end,
        done = function(cx)
            if s.dead or s.phase == "lost" then return end
            if s.timeout then s.timeout:cancel(); s.timeout = nil end
            s.phase = "idle"
            paint(s, cx)
        end,
        error = function(reason, cx)
            halt(s, cx, reason .. t("chat_reset"), s.phase == "running")
        end,
        cancel = function(_, cx)
            halt(s, cx, t("chat_cancelled"), s.phase == "running")
        end,
    }
end

local function location(s, prompt)
    if s.mode == "local" then return {dir = s.overrides.dir or s.source.cwd} end
    return context.resolve(prompt, s.overrides)
end

local function selectTarget(s, dest)
    s.destination, s.mode = dest, dest and dest.kind or "chat"
    s.overrides, s.auto, s.offer = {}, false, nil
    s.context = location(s, s.source.prompt)
    if s.mode == "local" then
        s.target = ({macos="macOS", linux="Linux", windows="Windows"})[tern.runtime.os] or ""
    elseif s.mode == "ssh" then
        s.target = dest.host
        for i, arg in ipairs(dest.args) do
            if arg == "-p" then s.target = dest.host .. ":" .. dest.args[i+1]; break end
        end
    else
        s.target = ""
    end
end

-- These controls are local to the chat. The model cannot edit overrides.
local function refreshContext(s, prompt, q)
    local cmd, arg = q:match("^(/%a+)%s+(.+)$")
    cmd = cmd or q
    local msg
    if cmd == "/context" and arg == "auto" then
        s.overrides = {}
    elseif cmd == "/cwd" then
        local localPane = s.mode == "local"
        if arg == "-" then s.overrides.dir = false
        elseif (localPane and context.validLocal(arg, tern.runtime.os == "windows"))
            or (not localPane and context.validDir(arg)) then s.overrides.dir = arg
        else msg = arg and t("ctx_invalid") or t(localPane and "ctx_local_help" or "ctx_help") end
    elseif cmd == "/context" then
        msg = t(s.mode == "local" and "ctx_local_help" or "ctx_help")
    else
        cmd = nil
    end
    local ctx = location(s, prompt)
    if ctx.dir ~= s.context.dir then
        if s.auto then table.insert(s.rows, {kind = "notice", text = t("ctx_reset")}) end
        s.auto, s.offer = false, nil
    end
    s.context = ctx
    if cmd then
        table.insert(s.rows, {kind = "notice", text = msg or context.label(contextView(s), t)})
        while #s.rows > 48 do table.remove(s.rows, 1) end
        return true
    end
    return false
end

local function submit(s, text, cx)
    if s.phase ~= "idle" then return end
    local q = remote.trim(text)
    local private = q:sub(1, 1) == "!"
    if private then q = remote.trim(q:sub(2)) end
    if q == "" then paint(s, cx); return end
    local now = current(s, cx) and snapshot(cx, s.source.pane)
    if not now then halt(s, cx, t("chat_offline"), true); return end
    -- Explicit recovery for a wrapper whose target could not be established.
    -- Accept one literal SSH alias/host only. No flags, paths or shell text.
    if q == "/ssh" or q:match("^/ssh%s") then
        local name = q:match("^/ssh%s+(%S+)$")
        local dest = name and name:sub(1,1) ~= "-" and target.fromArgv({"ssh", name})
        if not s.destination and dest and routing.owned(cx, now.pane) then
            stop(s)
            s.source = now
            s.source.lines = nil
            selectTarget(s, dest)
            table.insert(s.rows, {kind="notice", text=t("manual_ssh", {host=dest.host})})
        else
            table.insert(s.rows, {kind="notice", text=t("manual_help")})
        end
        paint(s, cx)
        return
    end
    local data = {question = q, mode = s.mode,
        shell = s.mode == "local" and tern.runtime.os == "windows" and "powershell" or "sh"}
    if s.destination then
        if refreshContext(s, now.prompt, q) then paint(s, cx); return end
        local ctx = s.context
        data.context = {hasDirectory = ctx.dir ~= nil}
        if not private and ctx.dir and remote.context({ctx.dir}, "") == ctx.dir
            and remote.context({now.prompt}, "") == now.prompt then
            data.context.dir = ctx.dir
        end
    end
    if not s.client then
        if not private then data.screen = remote.context(now.lines, s.source.line) end
        local ok, client = pcall(rpc.start, callbacks(s), cx.settings:get("carly.model"), s.mode)
        if not ok then halt(s, cx, t("chat_start")); return end
        s.client = client
    end
    s.phase, s.offer, s.invalid, s.interrupted, s.channelError = "working", nil, 0, false, false
    table.insert(s.rows, {kind = "user", text = q})
    while #s.rows > 48 do table.remove(s.rows, 1) end
    arm(s)
    paint(s, cx)
    if not s.client:prompt("Terminal question (JSON)\n" .. tern.json.encode(data)) then
        halt(s, cx, t("chat_send"))
    end
end

listen = function(s, cx)
    if s.dead then return end
    cx.hosts:send("local", {token = s.token, op = "input"}, {timeout_ms = 60000})
        :next(function(event, err, n)
            if s.dead or not n then return end
            if err or not event or event.ok == false or event.op == "close" then
                close(s, n)
                return
            end
            if event.op == "ask" then
                submit(s, event.text, n)
            elseif event.op == "interrupt" then
                interrupt(s, n, event)
            elseif event.op == "approve" or event.op == "deny" or event.op == "approve_session"
                or event.op == "enable_session" or event.op == "revoke_session" then
                decide(s, n, event)
            elseif event.op == "cancel" then
                local running = s.phase == "running"
                local pending = running and not (s.call.canInterrupt or s.call.interrupting)
                halt(s, n, pending and t("chat_cancel_setup")
                    or running and t("chat_detach")
                    or t("chat_stopped"), running)
            end
            listen(s, n)
        end)
end

local function open(cx, source, call)
    source.lines = nil
    routing.resolve(source, cx, function(dest, n)
        if call and call.cancelled then return end
        local function finish(ok) if call then call:reply(ok) end end
        local pane = n.session:pane(source.pane)
        if n.session:focused() ~= source.pane or not remote.terminal(pane) or pane.kind ~= source.kind
            or remote.running(pane) ~= source.line then return finish(false) end
        local token = nonce()
        local id = n:new_block("tern-ask.chat", {token}, "over")
        if not id then n:toast("error", t("chat_not_ready")); return finish(false) end
        local s = {chat = id, token = token, source = source, rows = tern.json.array({}), toolNumber = 0,
            phase = "idle", start = tern.now()}
        selectTarget(s, dest)
        if not dest then table.insert(s.rows, {kind = "notice", text = t("chat_unavailable")}) end
        chats[id] = s
        paint(s, n)
        finish(true)
    end)
end

local function registerAsk()
    tern.carly.export("open", {
        sig = "() -> boolean", doc = t("carly_open"),
    }, function(cx, call)
        local id = cx.session:focused()
        if not id or not remote.terminal(cx.session:pane(id)) then return false end
        -- Export callbacks run with Carly's context. Only a fresh window
        -- callback can send messages to this plugin's host half.
        tern.timer(0, function(n)
            if call.cancelled then return end
            local source = n.session:focused() == id and snapshot(n, id)
            if source then open(n, source, call) else call:reply(false) end
        end)
        return call:wait(8000)
    end)
    tern.command({
        id = "ask", title = t("cmd_ask"), description = t("cmd_description"), icon = "sparkle",
        keys = tern.runtime.os == "macos" and {} or {"ctrl+alt+a"},
        available = function(cx)
            local id = cx.session:focused()
            return id ~= nil and remote.terminal(cx.session:pane(id))
        end,
        run = function(cx)
            local source = snapshot(cx, cx.session:focused())
            if source then open(cx, source) else cx:toast("info", t("cmd_select")) end
        end,
    })
end

-- The plugin keymap layer cannot reuse a chord occupied by built-in actions.
-- Add Ask after those actions in the user layer, unless the user already
-- customized this chord or bound Ask elsewhere.
local function setupMacShortcut(cx)
    if tern.runtime.os ~= "macos" then return end
    local chord, action = "cmd+enter", "plugin.tern-ask.ask"
    local function overlaps(key)
        key = key:lower():gsub("%s+", ""):gsub("super%+", "cmd+"):gsub("%+return", "+enter")
        return key == chord or key:sub(1, #chord + 1) == chord .. ">"
    end
    for key, binding in pairs(cx.settings:keybinds()) do
        if overlaps(key) or binding == action then return end
        if type(binding) == "table" then
            for _, id in ipairs(binding) do
                if id == action then return end
            end
        end
    end
    local effective = cx.actions:keys()
    for key in pairs(effective) do
        if key ~= chord and overlaps(key) then return end
    end
    local actions = {}
    for _, id in ipairs(effective[chord] or {}) do
        if id == action then return end
        table.insert(actions, id)
    end
    table.insert(actions, action)
    cx.settings:bind(chord, actions)
end

local locale
local function sync()
    local language = tern.i18n.locale()
    if locale ~= language then
        locale = language
        registerAsk()
    end
end
sync()
tern.on("window_start", function(cx)
    sync()
    setupMacShortcut(cx)
end)
for _, name in ipairs({"focus", "command_started", "command_finished", "pane_closed", "title"}) do
    tern.on(name, function(ev, cx)
        if name == "pane_closed" and chats[ev.pane] then close(chats[ev.pane]) end
        if name == "command_started" or name == "command_finished" or name == "pane_closed" then
            for _, s in pairs(chats) do
                if s.source.pane == ev.pane and (s.mode ~= "chat" or name == "pane_closed") then
                    halt(s, cx, t("chat_end"), true)
                end
            end
        end
        sync(cx)
    end)
end
tern.on("unload", function()
    for _, s in pairs(chats) do close(s) end
end)
tern.timer(0, setupMacShortcut)
