local tern = require("tern")
local remote = require("./remote")
local rpc = require("./rpc")
local target = require("./target")
local detect = require("./detect")
local routing = require("./routing")
local localjob = require("./localjob")
local background = require("./background")
local terminaljob = require("./terminaljob")
local context = require("./context")
local t = require("./i18n")
local chats = {}
local serial = 0

local function nonce()
    serial = serial + 1
    return tern.sha256(tostring(tern.now()) .. "/" .. serial .. "/" .. math.random()):sub(1, 16)
end

local function snapshot(cx, id, withHistory)
    if not id then return nil end
    local pane = cx.session:pane(id)
    if not remote.terminal(pane) then return nil end
    local data = cx.session:read(id, {scrollback = false, lines = 60, max_chars = 8000})
    if not data or type(data.lines) ~= "table" then data = {lines = {}} end
    local history
    if withHistory then
        local hist = cx.session:read(id, {scrollback = true, lines = 160, max_chars = 24000})
        history = (hist and type(hist.lines) == "table") and hist.lines or data.lines
    end
    local running = type(pane.running) == "table" and pane.running or {}
    return {
        kind = pane.kind, program = pane.program, promptReady = pane.at_prompt == true, busy = pane.busy == true,
        pane = id, cwd = pane.cwd, line = remote.running(pane), ms = running.ms or 0,
        prompt = data.lines[#data.lines] or "", lines = data.lines, history = history,
    }
end

-- Never change the execution target under an existing approval.
local function current(s, cx)
    if s.dead or s.phase == "lost" or not cx then return false end
    local source = s.source
    local pane = cx.session:pane(source.pane)
    if not remote.terminal(pane) then return false end
    if s.mode == "chat" then return true end
    if not routing.owned(cx, source.pane) or pane.kind ~= source.kind then return false end
    if s.mode == "terminal" then
        if source.line ~= "" then
            return pane.program == source.program
                and remote.running(pane) == source.line
                and (type(pane.running) == "table" and pane.running.ms or 0) >= source.ms
        end
        -- While Ask's own foreground script runs in an idle local shell,
        -- pane.program naturally changes from zsh/bash to sh or child commands.
        if s.phase == "running" and s.call and s.call.terminal then return true end
        if pane.program ~= source.program then return false end
        if source.kind == "terminal" and pane.busy then return false end
        return true
    end
    if pane.program ~= source.program then return false end
    if s.mode == "local" then
        if pane.busy or not pane.at_prompt or pane.cwd ~= source.cwd then return false end
        return remote.running(pane) == source.line
            and (type(pane.running) == "table" and pane.running.ms or 0) >= source.ms
    end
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
    if not s.destination or (s.mode ~= "local" and s.mode ~= "ssh") then return nil end
    return {dir = s.context.dir, manual = s.overrides.dir ~= nil, localPane = s.mode == "local"}
end

local function modeLabel(mode)
    if mode == "local" then return t("ui_local") end
    if mode == "ssh" then return t("ui_ssh") end
    if mode == "terminal" then return t("ui_terminal") end
    return t("chat_only")
end

local function trimRows(s)
    while #s.rows > 48 do table.remove(s.rows, 1) end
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
    local allowIdleSession = s.destination ~= nil and (s.mode ~= "terminal" or s.terminalApproved == true)
    if s.phase == "idle" and not s.auto and allowIdleSession then
        s.offer = s.offer or nonce()
    else
        s.offer = nil
    end
    if s.phase == "idle" then
        s.modeTicket = s.modeTicket or nonce()
    else
        s.modeTicket = nil
    end
    cx.hosts:send("local", {
        op = "view", token = s.token, rows = s.rows, phase = s.phase,
        mode = s.mode, target = s.target, reason = s.reason,
        preference = s.preference, options = s.options, modeTicket = s.modeTicket,
        allowIdleSession = allowIdleSession,
        context = contextView(s), auto = s.auto, ticket = s.call and s.call.ticket or s.offer,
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
            if nextCx.session:pane(s.chat) then nextCx:toast("error", t("chat_disconnect")) end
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
    trimRows(s)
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
    local report = code and ("exit " .. code .. "\n" .. message) or message
    if s.interrupted then
        report = report .. t("chat_interrupted")
    end
    if s.client:result(call.id, report, status ~= "done") == false then
        halt(s, cx, t("chat_delivery"))
    end
end

-- Wall time belongs to this active command.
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
    else
        local result = call.job:interrupt(cx)
        if result == "finished" then
            -- Command already finished before Ctrl+C; done handler already updated the UI.
            return
        elseif result then
            call.interrupting, call.canInterrupt, s.interrupted = true, false, true
        else
            cx:toast("warning", t("chat_interrupt_failed"))
        end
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
    call.terminal = s.mode == "terminal"
    call.row.status, s.phase = "running", "running"
    local function active()
        return not s.dead and s.call == call and s.phase == "running"
    end
    local function failed(message, n)
        if not active() then return end
        s.channelError, s.auto = true, false
        local notice = message
        -- Never silently fall back from background SSH to the foreground terminal.
        if s.mode == "ssh" and s.options and s.options.terminal then
            notice = notice .. t("ssh_try_terminal")
        end
        table.insert(s.rows, {kind = "notice", text = notice})
        trimRows(s)
        finishTool(s, n, "error", notice .. t("chat_no_retry"))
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
                text = t(call.terminal and "terminal_interrupted_exit" or "chat_interrupted_exit") .. text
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
        elseif s.mode == "terminal" then
            ok, job = pcall(terminaljob.start, s.source.pane, call.row.command, marker, handlers, n)
            if ok and job and job.m1 then s.lastTerminalMarker = job.m1 end
        else
            ok, job = pcall(background.start, s.destination, s.source.cwd, call.row.command,
                marker, handlers, call.context)
        end
        if not ok then
            local key = s.mode == "local" and "local_start"
                or s.mode == "terminal" and "terminal_start"
                or "ssh_start"
            failed(t(key), n)
            return
        end
        call.job = job
    end)
end

local function location(s, prompt)
    if s.mode == "local" then return {dir = s.overrides.dir or s.source.cwd} end
    if s.mode == "ssh" then return context.resolve(prompt, s.overrides) end
    return {}
end

local function buildTerminalDest(s)
    local bg = s.detected and s.detected.background
    local fg = s.detected and s.detected.terminalTarget
    if fg and fg.kind == "container" then
        return {kind = "terminal", via = "container", program = fg.program, identity = fg.identity}
    end
    if bg and bg.kind == "ssh" then
        return {kind = "terminal", via = "ssh", host = bg.host, args = bg.args, identity = bg.identity}
    end
    if bg and bg.kind == "local" then
        return {kind = "terminal", via = "local", identity = bg.identity}
    end
    return {kind = "terminal", via = "manual"}
end

local function formatSshTarget(dest)
    local label = dest.host
    for i, arg in ipairs(dest.args or {}) do
        if arg == "-p" and dest.args[i + 1] then
            return dest.host .. ":" .. dest.args[i + 1]
        end
    end
    return label
end

local function applyRoute(s, resetAuth)
    local prevMode, prevTarget = s.mode, s.target
    local bg = s.manualDest or (s.detected and s.detected.background)
    local canTerminal = s.detected and s.detected.canTerminal == true
    s.options = {background = bg ~= nil, terminal = canTerminal}

    local mode, dest, reason
    if s.preference == "chat" then
        mode, dest, reason = "chat", nil, "reason_forced_chat"
    elseif s.preference == "background" then
        if bg then
            mode, dest = bg.kind, bg
            reason = s.manualDest and "reason_manual_ssh" or "reason_forced_background"
        else
            mode, dest, reason = "chat", nil, "reason_unverified"
        end
    elseif s.preference == "terminal" then
        if canTerminal then
            mode, dest, reason = "terminal", buildTerminalDest(s), "reason_forced_terminal"
        else
            mode, dest, reason = "chat", nil, "reason_unverified"
        end
    else
        -- Auto mode
        if s.manualDest then
            mode, dest, reason = "ssh", s.manualDest, "reason_manual_ssh"
        elseif s.detected and (s.detected.autoMode == "local" or s.detected.autoMode == "ssh") and bg then
            mode, dest, reason = s.detected.autoMode, bg, s.detected.reason
        elseif s.detected and s.detected.autoMode == "terminal" and canTerminal then
            mode, dest, reason = "terminal", buildTerminalDest(s), s.detected.reason
        else
            mode, dest, reason = "chat", nil, (s.detected and s.detected.reason) or "reason_unverified"
        end
    end

    s.destination, s.mode, s.reason = dest, mode, reason
    if mode == "local" then
        s.target = ({macos = "macOS", linux = "Linux", windows = "Windows"})[tern.runtime.os] or ""
    elseif mode == "ssh" then
        s.target = formatSshTarget(dest)
    elseif mode == "terminal" then
        s.target = s.promptHost or (dest and (dest.host or dest.program)) or ""
    else
        s.target = ""
    end

    if resetAuth or mode ~= prevMode or s.target ~= prevTarget then
        s.auto, s.offer, s.terminalApproved = false, nil, false
    end
    if mode ~= prevMode then
        s.overrides = {}
    end
    s.context = location(s, s.source.prompt)
end

local function switchMode(s, cx, event)
    local value = event.value
    if s.phase ~= "idle" or not s.modeTicket or event.ticket ~= s.modeTicket then return end
    if value ~= "auto" and value ~= "background" and value ~= "terminal" and value ~= "chat" then return end
    if cx.session:focused() ~= s.chat or not current(s, cx) then
        cx:toast("warning", t("chat_verify"))
        paint(s, cx)
        return
    end
    if (value == "background" and not s.options.background)
        or (value == "terminal" and not s.options.terminal) then
        paint(s, cx)
        return
    end
    s.modeTicket = nonce()
    if value == s.preference then
        paint(s, cx)
        return
    end
    local wasAuto, prevMode = s.auto, s.mode
    s.preference = value
    s.channelError = false
    applyRoute(s, true)
    if s.mode ~= prevMode and s.client then
        s.client:stop()
        s.client = nil
    end
    local key = wasAuto and "mode_switched_reset" or "mode_switched"
    table.insert(s.rows, {
        kind = "notice",
        text = t(key, {mode = modeLabel(s.mode), reason = t(s.reason)}),
    })
    trimRows(s)
    paint(s, cx)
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
        if s.mode == "terminal" and not s.terminalApproved then return end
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
        if s.mode == "terminal" then s.terminalApproved = true end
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
                trimRows(s)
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
            trimRows(s)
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
        trimRows(s)
        return true
    end
    return false
end

local function recheckAuto(s, now)
    local curId = detect.promptIdentity(now.prompt)
    local curHost = curId and curId.normalized or nil
    if s.preference == "auto" and s.mode == "ssh" and s.detected and s.detected.canTerminal then
        local baseHost = s.destination and s.destination.host
        local hist = detect.inspectHistory(now.history, s.source.line, now.prompt, baseHost)
        local shift = s.promptHost and curHost and curHost ~= s.promptHost
        if hist.kind or shift then
            local reason = hist.kind and ("reason_" .. hist.kind) or "reason_prompt_mismatch"
            s.detected.autoMode = "terminal"
            s.detected.reason = reason
            s.promptHost = curHost or s.promptHost
            if s.client then s.client:stop(); s.client = nil end
            applyRoute(s, true)
            table.insert(s.rows, {kind = "notice", text = t("mode_auto_terminal", {reason = t(reason)})})
            trimRows(s)
            return
        end
    end
    if s.mode == "terminal" and curHost then
        if s.promptHost and curHost ~= s.promptHost then
            local hadAuth = s.auto or s.terminalApproved
            s.promptHost = curHost
            s.target = curHost
            s.auto, s.offer, s.terminalApproved = false, nil, false
            if hadAuth then
                table.insert(s.rows, {kind = "notice", text = t("target_reset")})
                trimRows(s)
            end
        elseif not s.promptHost then
            s.promptHost = curHost
            s.target = curHost
        end
    end
end

local function submit(s, text, cx)
    if s.phase ~= "idle" then return end
    local q = remote.trim(text)
    local private = q:sub(1, 1) == "!"
    if private then q = remote.trim(q:sub(2)) end
    if q == "" then paint(s, cx); return end
    local now = current(s, cx) and snapshot(cx, s.source.pane, true)
    if not now then halt(s, cx, t("chat_offline"), true); return end
    -- Explicit manual SSH binding or rebinding. Accept one literal SSH alias/host only.
    if q == "/ssh" or q:match("^/ssh%s") then
        local name = q:match("^/ssh%s+(%S+)$")
        local dest = name and name:sub(1, 1) ~= "-" and target.fromArgv({"ssh", name})
        if dest and routing.owned(cx, now.pane) then
            stop(s)
            now.lines, now.history = nil, nil
            s.source = now
            s.manualDest = dest
            s.detected = s.detected or {canTerminal = true}
            s.detected.background = dest
            s.preference = "background"
            s.overrides = {}
            s.channelError = false
            applyRoute(s, true)
            table.insert(s.rows, {kind = "notice", text = t("manual_ssh", {host = dest.host})})
            trimRows(s)
        else
            table.insert(s.rows, {kind = "notice", text = t("manual_help")})
            trimRows(s)
        end
        paint(s, cx)
        return
    end
    recheckAuto(s, now)
    -- Discard scrollback history immediately; never send it to the model.
    now.history = nil
    local data = {question = q, mode = s.mode,
        shell = s.mode == "local" and tern.runtime.os == "windows" and "powershell" or "sh"}
    if s.mode == "local" or s.mode == "ssh" then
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
    s.phase, s.offer, s.modeTicket, s.invalid, s.interrupted, s.channelError = "working", nil, nil, 0, false, false
    table.insert(s.rows, {kind = "user", text = q})
    trimRows(s)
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
            elseif event.op == "mode" then
                switchMode(s, n, event)
            elseif event.op == "interrupt" then
                interrupt(s, n, event)
            elseif event.op == "approve" or event.op == "deny" or event.op == "approve_session"
                or event.op == "enable_session" or event.op == "revoke_session" then
                decide(s, n, event)
            elseif event.op == "cancel" then
                local running = s.phase == "running"
                local pending = running and not (s.call.canInterrupt or s.call.interrupting)
                local msg
                if running and s.call.terminal then
                    msg = pending and t("chat_stopped") or t("terminal_detach")
                else
                    msg = pending and t("chat_cancel_setup")
                        or running and t("chat_detach")
                        or t("chat_stopped")
                end
                halt(s, n, msg, running)
            end
            listen(s, n)
        end)
end

local function open(cx, source, call)
    local history = source.history
    source.lines, source.history = nil, nil
    routing.inspect(source, cx, function(base, meta, n)
        if call and call.cancelled then return end
        local owned = routing.owned(n, source.pane)
        local canTerminal = owned and not (tern.runtime.os == "windows" and base and base.kind == "local")
        local hist = (base and base.kind == "ssh")
            and detect.inspectHistory(history, source.line, source.prompt, base.host)
            or {promptHost = (detect.promptIdentity(source.prompt) or {}).normalized}
        history = nil

        local function finishOpen(freshCx, probe)
            if call and call.cancelled then return end
            local function finish(ok) if call then call:reply(ok) end end
            local pane = freshCx.session:pane(source.pane)
            if freshCx.session:focused() ~= source.pane or not remote.terminal(pane) or pane.kind ~= source.kind
                or remote.running(pane) ~= source.line then return finish(false) end
            local token = nonce()
            local id = freshCx:new_block("tern-ask.chat", {token}, "over")
            if not id then freshCx:toast("error", t("chat_not_ready")); return finish(false) end
            local plan = detect.classify({
                owned = owned, base = base, containerFg = meta and meta.containerFg,
                canTerminal = canTerminal, history = hist, probe = probe, prompt = source.prompt,
            })
            local s = {
                chat = id, token = token, source = source,
                rows = tern.json.array({}), toolNumber = 0,
                phase = "idle", start = tern.now(),
                preference = "auto", detected = plan, promptHost = plan.promptHost,
                overrides = {},
            }
            applyRoute(s, true)
            if s.mode == "chat" then
                table.insert(s.rows, {kind = "notice", text = t("chat_unavailable")})
            end
            chats[id] = s
            paint(s, freshCx)
            finish(true)
        end

        if base and base.kind == "ssh" and base.identity and not hist.kind then
            routing.probe(base, source.cwd, "ternask_" .. nonce(), n, function(probe, freshCx)
                finishOpen(freshCx, probe)
            end)
        else
            finishOpen(n, nil)
        end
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
            local source = n.session:focused() == id and snapshot(n, id, true)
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
            local source = snapshot(cx, cx.session:focused(), true)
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
                if s.source.pane == ev.pane then
                    local ownTerminal = s.mode == "terminal" and name ~= "pane_closed"
                        and type(ev.line) == "string" and s.lastTerminalMarker ~= nil
                        and ev.line:find(s.lastTerminalMarker, 1, true) ~= nil
                    if ownTerminal then
                        if name == "command_finished" and s.call and s.call.job and s.call.job.pollNow then
                            s.call.job:pollNow(cx)
                        end
                    elseif s.mode ~= "chat" or name == "pane_closed" then
                        halt(s, cx, t("chat_end"), true)
                    end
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
