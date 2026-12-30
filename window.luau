local tern = require("tern")
local remote = require("./remote")
local attachments = require("./attachments")
local rpc = require("./rpc")
local target = require("./target")
local detect = require("./detect")
local routing = require("./routing")
local sshhosts = require("./sshhosts")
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

-- The model cannot choose an executable or supply additional flags here.
-- Compare the entire prepared script (no trimming or shell parsing), then
-- display and execute only a fixed, absolute command.
local queries = {
    pwd = "/bin/pwd", date = "/bin/date", whoami = "/usr/bin/whoami",
    id = "/usr/bin/id", uname = "/usr/bin/uname",
    ["uname -s"] = "/usr/bin/uname -s", ["uname -a"] = "/usr/bin/uname -a",
}

local function canRestrict(s)
    if s.production or s.checking or s.channelError or tern.runtime.os == "windows"
        or not s.destination or s.manualDest then return false end
    -- A typed alias, failed probe or foreground jump is not a verified
    -- background target, even if the user selected background explicitly.
    return s.mode == "local" or (s.mode == "ssh" and s.destination.identity ~= nil
        and s.detected.autoMode == "ssh" and s.probeHost ~= nil)
end

local function stop(s)
    s.auto, s.restricted, s.offer = false, false, nil
    if s.client then s.client:stop(); s.client = nil end
    if s.timeout then s.timeout:cancel(); s.timeout = nil end
    if s.call then
        if s.call.job then s.call.job:detach() end
        s.call.row.status = "cancelled"
        s.call = nil
    end
end

-- Route notification clicks to one live conversation. Never include user or
-- model text, the target, the command or any command output on the lock screen.
local function dismiss(s, cx)
    if s.noticeId and cx and cx.remove_notification then cx:remove_notification(s.noticeId) end
    s.noticeId = nil
end

local function notify(s, cx, message, level)
    dismiss(s, cx)
    local id = "ask-" .. s.token
    if cx.notify and cx:notify({id = id, title = "Ask", body = message, pane = s.source.pane}) then
        s.noticeId = id
    elseif cx.session:focused() ~= s.chat then
        cx:toast(level, "Ask · " .. message, t("chat_resume"))
    end
end

local function close(s, cx)
    if s.dead then return end
    s.dead = true
    dismiss(s, cx)
    chats[s.chat] = nil
    stop(s)
    if cx and cx.session:pane(s.chat) then cx.layout:close(s.chat) end
end

-- Zoom the existing split so Tern keeps its divider, terminal and chat alive.
-- A delayed click must never zoom whichever pane happened to take focus.
local function chatZoom(cx, id, request)
    local tab = cx.session:tab_of(id)
    local layout = tab and cx.session:layout(tab)
    if not layout or not layout.root.split then return nil end
    for _, float in ipairs(layout.floats) do
        if float.pane == id then return nil end
    end
    if layout.focus == id and cx.session:focused() == id
        and ((request == "full" and not layout.zoomed) or (request == "split" and layout.zoomed)) then
        cx:command("zoom")
        layout = cx.session:layout(tab)
    end
    return layout.zoomed and layout.focus == id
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

-- A terminal fill is a handoff to an idle local shell, never execution.
-- at_prompt alone is insufficient: it also covers a partially typed line.
local function canFill(s, cx)
    local call = s.call
    if s.phase ~= "approval" or not call or not s.destination or s.source.kind ~= "terminal"
        or (s.mode ~= "local" and not (s.mode == "terminal" and s.destination.via == "local"))
        or call.row.command:find("%c") or not current(s, cx) then return false end
    local now = snapshot(cx, s.source.pane)
    if not now or not now.promptReady or now.busy or now.line ~= "" or now.cwd ~= s.source.cwd
        or (call.context.dir and call.context.dir ~= now.cwd) or now.prompt ~= s.source.prompt then return false end
    -- Only unambiguous, unchanged, single-line prompts. Never erase input
    -- or send a control key. A custom/unknown prompt can use Copy instead.
    local prompt = remote.trim(now.prompt)
    local prefix = prompt:match("^(.-)[$#%%>]$") or prompt:match("^(.-)❯$")
    return prefix ~= nil and not prefix:find("[$#%%<>|;&`%c]") and not prefix:find("❯", 1, true)
end

local listen
local function paint(s, cx)
    if s.dead then return end
    if s.pending then s.pending:cancel(); s.pending = nil end
    -- Use one update in flight. During a large stream only the newest
    -- snapshot matters. Tern diffs the view into native append operations.
    if s.sending then s.dirty = true; return end
    -- Build at most one log string per paint, not one per subprocess line.
    if s.call and s.call.readOutput then
        s.call.row.output = s.call.readOutput()
        s.call.readOutput = nil
    end
    s.sending, s.dirty = true, false
    -- Bind a pre-authorization click to this idle composer only.
    local allowIdleSession = not s.checking and not s.production and s.destination ~= nil
        and (s.mode ~= "terminal" or s.terminalApproved == true)
    if s.phase == "idle" and not (s.auto or s.restricted) and allowIdleSession then
        s.offer = s.offer or nonce()
    else
        s.offer = nil
    end
    if s.phase == "idle" and not s.checking then
        s.modeTicket = s.modeTicket or nonce()
    else
        s.modeTicket = nil
    end
    cx.hosts:send("local", {
        op = "view", token = s.token, rows = s.rows, phase = s.phase,
        zoomed = s.zoomed, checking = s.checking, reset = s.reset,
        attachment = s.phase == "idle" and s.attachment or nil, canReadLast = attachments.canReadLast(s),
        attachRev = s.attachRev or 0,
        mode = s.mode, target = s.target, reason = s.reason,
        route = s.profile and s.profile.route, production = s.production,
        inferred = s.mode == "terminal" and s.promptHost ~= nil,
        probed = s.mode == "ssh" and s.probeHost or nil,
        preference = s.preference, options = s.options, modeTicket = s.modeTicket,
        canFill = canFill(s, cx),
        allowIdleSession = allowIdleSession,
        allowRestricted = canRestrict(s), restricted = s.restricted == true,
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

local function setAttachment(s, cx, value)
    s.attachment, s.attachRev = value, (s.attachRev or 0) + 1
    paint(s, cx)
end

-- Call while the original terminal still has focus on a repeated shortcut.
local function stageSelection(s, cx)
    if s.phase ~= "idle" then return end
    local selected = attachments.selection(cx, s.source.pane)
    if selected then setAttachment(s, cx, selected) end
end

local function chooseAttachment(s, cx, event)
    if s.phase ~= "idle" then return end
    if not s.modeTicket or event.ticket ~= s.modeTicket or cx.session:focused() ~= s.chat then
        paint(s, cx)
        return
    end
    local value = attachments.read(cx, s, event.value)
    if not value then
        cx:toast("warning", t("ui_attachment_missing"))
        paint(s, cx)
        return
    end
    setAttachment(s, cx, value)
end

local function syncLayout(s, cx, request)
    local zoomed = chatZoom(cx, s.chat, request)
    if zoomed ~= s.zoomed then
        s.zoomed = zoomed
        paint(s, cx)
    end
end

local function schedule(s)
    if s.pending then return end
    s.pending = tern.timer(40, function(cx)
        s.pending = nil
        paint(s, cx)
    end)
end

local function halt(s, cx, message, lost, cancelled)
    if s.dead or s.phase == "lost" then return end
    if not cancelled and s.phase ~= "idle" then
        notify(s, cx, t("chat_failed"), "error")
    else
        dismiss(s, cx)
    end
    stop(s)
    s.phase = lost and "lost" or "idle"
    if lost then s.checking = nil end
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
    if status == "error" then s.failed = true end
    if status == "cancelled" then s.cancelled = true end
    arm(s)
    paint(s, cx)
    local report = code and ("exit " .. code .. "\n" .. message) or message
    if call.row.edited and status ~= "cancelled" then
        report = t("chat_edited") .. "\n" .. report
    end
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
    local function authorized(n)
        if call.limited then return s.restricted and canRestrict(s) end
        if n.session:focused() == s.chat then return true end
        if s.mode == "terminal" then return false end
        return (s.auto and not s.production) or call.hidden == true
    end
    if not s.destination or not current(s, cx) or not authorized(cx) then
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
        s.channelError, s.auto, s.restricted = true, false, false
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
        valid = function(n)
            return active() and current(s, n) and (not call.limited or authorized(n))
        end,
        canWrite = function(n) return n.session:focused() == s.chat end,
        started = function(n)
            if not active() then return end
            call.canInterrupt = true
            paint(s, n)
        end,
        stream = function(read)
            if active() then call.readOutput = read; schedule(s) end
        end,
        output = function(text)
            if active() then call.row.output = text; schedule(s) end
        end,
        done = function(text, code, n)
            if not active() then return end
            local status = code == 0 and "done" or "error"
            if code ~= 0 then s.restricted = false end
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
        if not verified or not current(s, n) or not authorized(n) then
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
    -- Switching back to the source terminal restores its production warning.
    s.profile = (mode == "terminal" or not s.manualDest) and s.launchProfile or nil
    s.production = s.profile and s.profile.production or false
    if mode == "local" then
        s.target = ({macos = "macOS", linux = "Linux", windows = "Windows"})[tern.runtime.os] or ""
    elseif mode == "ssh" then
        s.target = s.profile and (s.probeHost or s.profile.name) or formatSshTarget(dest)
    elseif mode == "terminal" then
        s.target = s.promptHost or (dest and (dest.host or dest.program)) or ""
    else
        s.target = ""
    end

    if resetAuth or mode ~= prevMode or s.target ~= prevTarget then
        s.auto, s.restricted, s.offer, s.terminalApproved = false, false, nil, false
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
    local wasAuto, prevMode = s.auto or s.restricted, s.mode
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

local function fillCommand(s, cx, call)
    local function refuse(n)
        call.filling, call.ticket = false, nonce()
        n:toast("warning", t("ui_fill_unavailable"))
        paint(s, n)
    end
    if cx.session:focused() ~= s.chat or not canFill(s, cx) then return refuse(cx) end
    call.filling = true
    routing.resolve(s.source, cx, function(live, n)
        if s.dead or s.call ~= call or s.phase ~= "approval" then return end
        if not live or live.kind ~= "local" or live.identity ~= s.destination.identity
            or n.session:focused() ~= s.chat or not canFill(s, n) then return refuse(n) end
        local script = remote.prepare(call.row.command)
        if not script or script ~= call.row.command then return refuse(n) end
        -- No CR, LF, tabs or escape sequences. Do not submit or retry it.
        n:run(s.source.pane, script)
        s.auto, s.restricted, s.channelError = false, false, true
        call.row.filled = true
        finishTool(s, n, "cancelled", t("chat_filled"))
        n.layout:focus(s.source.pane)
    end)
end

local function decide(s, cx, event)
    if event.op == "revoke_session" then
        if s.auto or s.restricted then
            s.auto, s.restricted = false, false
            paint(s, cx)
        end
        return
    end
    if event.op == "enable_session" or event.op == "enable_restricted" then
        if s.production or s.checking or s.phase ~= "idle" or not s.offer or event.ticket ~= s.offer then return end
        local limited = event.op == "enable_restricted"
        if limited and not canRestrict(s) then return end
        if s.mode == "terminal" and not s.terminalApproved then return end
        if cx.session:focused() ~= s.chat or not s.destination or not current(s, cx) then
            cx:toast("warning", t("chat_verify"))
            return
        end
        s.auto, s.restricted, s.offer = not limited, limited, nil
        paint(s, cx)
        return
    end
    local call = s.call
    if s.phase ~= "approval" or not call or event.ticket ~= call.ticket or call.filling then return end
    if event.op == "revise" then
        -- Never let an old Allow click approve different text.
        call.ticket = nonce()
        local script, reason = remote.prepare(event.text)
        if cx.session:focused() ~= s.chat or not current(s, cx) then
            cx:toast("warning", t("chat_verify"))
        elseif script then
            call.row.command, call.row.edited = script, true
        else
            cx:toast("warning", reason)
        end
        paint(s, cx)
    elseif event.op == "fill" then
        fillCommand(s, cx, call)
    elseif event.op == "deny" then
        finishTool(s, cx, "cancelled", t("chat_denied"))
    elseif event.op == "approve" or event.op == "approve_session" then
        if s.production and event.op == "approve_session" then return end
        if cx.session:focused() ~= s.chat then
            halt(s, cx, t("chat_focus"), true)
            return
        end
        if s.mode == "terminal" then s.terminalApproved = true end
        s.auto = event.op == "approve_session"
        if s.auto then s.restricted = false end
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
            if s.checking or not s.destination or s.channelError then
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
                mode = s.mode, target = s.target, dir = s.context.dir, command = script, status = "pending",
                production = s.production, route = s.profile and s.profile.route,
                inferred = s.mode == "terminal" and s.promptHost ~= nil}
            table.insert(s.rows, row)
            trimRows(s)
            s.call = {id = id, ticket = nonce(), row = row, context = s.context}
            if s.mode == "terminal" and cx.session:focused() ~= s.chat then s.auto = false end
            local limited = s.restricted and canRestrict(s) and queries[script]
            if limited then
                row.command, s.call.limited = limited, true
            end
            if (s.auto and not s.production) or limited then
                execute(s, cx)
                return
            end
            s.phase = "approval"
            paint(s, cx)
            notify(s, cx, t("chat_pending"), "warning")
        end,
        done = function(cx)
            if s.dead or s.phase ~= "working" then return end
            if s.interrupted or s.cancelled then
                dismiss(s, cx)
            elseif s.failed then
                notify(s, cx, t("chat_failed"), "error")
            else
                notify(s, cx, t("chat_complete"), "success")
            end
            if s.timeout then s.timeout:cancel(); s.timeout = nil end
            s.phase = "idle"
            paint(s, cx)
        end,
        error = function(reason, cx)
            halt(s, cx, reason .. t("chat_reset"), s.phase == "running")
        end,
        cancel = function(_, cx)
            halt(s, cx, t("chat_cancelled"), s.phase == "running", true)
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
        if s.auto or s.restricted then table.insert(s.rows, {kind = "notice", text = t("ctx_reset")}) end
        s.auto, s.restricted, s.offer = false, false, nil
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
            if s.client then s.client:stop(); s.client = nil end
            s.auto, s.restricted, s.offer, s.terminalApproved = false, false, nil, false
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

local function submit(s, text, cx, attachRev)
    if s.phase ~= "idle" then return end
    if s.checking then return paint(s, cx) end
    dismiss(s, cx)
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
            s.attachment = nil
            s.manualDest = dest
            s.probeHost, s.restricted = nil, false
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
    local oldMode, oldTarget = s.mode, s.target
    recheckAuto(s, now)
    if (oldMode ~= s.mode or oldTarget ~= s.target) and s.attachment and s.attachment.kind ~= "none" then
        s.attachment = nil
    end
    local attachment = s.attachment
    -- A late host event must not attach a newly staged, unseen selection.
    private = private or (attachment and attachment.kind == "none")
        or (attachRev ~= nil and attachRev ~= (s.attachRev or 0))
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
    if attachment and not private then
        data.screen, data.screenSource = attachment.text, attachment.kind
    end
    s.attachment = nil
    if not s.client then
        local ok, client = pcall(rpc.start, callbacks(s), cx.settings:get("carly.model"), s.mode)
        if not ok then halt(s, cx, t("chat_start")); return end
        s.client = client
    end
    s.failed, s.cancelled = false, false
    s.phase, s.offer, s.modeTicket, s.invalid, s.interrupted, s.channelError = "working", nil, nil, 0, false, false
    table.insert(s.rows, {kind = "user", text = q})
    trimRows(s)
    arm(s)
    paint(s, cx)
    if not s.client:prompt("Terminal question (JSON)\n" .. tern.json.encode(data)) then
        halt(s, cx, t("chat_send"))
    end
end

local function reveal(s, cx)
    local pane = cx.session:pane(s.chat)
    if not pane then return end
    if pane.parked and cx.session:tab_of(s.source.pane) then
        cx.layout:focus(s.source.pane)
        cx.layout:unpark(s.chat)
    end
    cx.layout:focus(s.chat)
    dismiss(s, cx)
    syncLayout(s, cx)
end

local function hide(s, cx)
    if cx.session:focused() ~= s.chat or not cx.session:tab_of(s.source.pane) then return end
    if not cx.layout:park(s.chat) then return cx:toast("warning", t("chat_park_failed")) end
    -- Hiding keeps an approved background launch alive. Never use that
    -- exception for a command sent to the visible terminal.
    if s.call and s.phase == "running" and not s.call.terminal then s.call.hidden = true end
    if s.mode == "terminal" and s.auto then
        s.auto = false
        paint(s, cx)
    end
    cx.layout:focus(s.source.pane)
end

local function resetChat(s, cx)
    dismiss(s, cx)
    stop(s)
    s.rows, s.reset, s.modeTicket = tern.json.array({}), nonce(), nil
    s.attachment, s.terminalApproved, s.channelError = nil, false, false
    paint(s, cx)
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
                submit(s, event.text, n, event.attachRev)
            elseif event.op == "attachment" then
                chooseAttachment(s, n, event)
            elseif event.op == "hide" and s.phase ~= "lost" then
                hide(s, n)
            elseif (event.op == "new_chat" or event.op == "end_chat") and s.phase == "idle"
                and s.modeTicket and event.ticket == s.modeTicket and n.session:focused() == s.chat then
                if event.op == "end_chat" then return close(s, n) end
                resetChat(s, n)
            elseif event.op == "layout" then
                syncLayout(s, n, event.value)
            elseif event.op == "mode" then
                switchMode(s, n, event)
            elseif event.op == "interrupt" then
                interrupt(s, n, event)
            elseif event.op == "revise" or event.op == "fill"
                or event.op == "approve" or event.op == "deny" or event.op == "approve_session"
                or event.op == "enable_session" or event.op == "enable_restricted" or event.op == "revoke_session" then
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
                halt(s, n, msg, running, true)
            end
            listen(s, n)
        end)
end

local function inspectRoute(cx, source, done)
    local history = source.history
    source.lines, source.history = nil, nil
    routing.inspect(source, cx, function(base, meta, n)
        local owned = routing.owned(n, source.pane)
        local profile = owned and sshhosts.discover(source.pane, base) or nil
        local canTerminal = owned and not (tern.runtime.os == "windows" and base and base.kind == "local")
        local hist = (base and base.kind == "ssh")
            and detect.inspectHistory(history, source.line, source.prompt, base.host)
            or {promptHost = (detect.promptIdentity(source.prompt) or {}).normalized}
        history = nil

        local function finishOpen(freshCx, probe)
            local plan = detect.classify({
                owned = owned, base = base, containerFg = meta and meta.containerFg,
                canTerminal = canTerminal, history = hist, probe = probe, prompt = source.prompt,
            })
            if profile and profile.jump and plan.reason == "reason_ssh_direct" then
                plan.reason = "reason_ssh_managed_jump"
            end
            plan.profile = profile
            plan.probeHost = probe and probe.ok and probe.host or nil
            done(freshCx, plan)
        end

        if profile and profile.policy == "chat" then
            -- An unprobed route stays conservative if the user later selects Auto.
            finishOpen(n, {ok=false})
        elseif base and base.kind == "ssh" and base.identity and not hist.kind then
            routing.probe(base, source.cwd, "ternask_" .. nonce(), n, function(probe, freshCx)
                finishOpen(freshCx, probe)
            end)
        else
            finishOpen(n, nil)
        end
    end)
end


local function open(cx, source, call)
    if not call then
        for _, existing in pairs(chats) do
            if existing.source.pane == source.pane and existing.phase ~= "lost" and cx.session:pane(existing.chat) then
                stageSelection(existing, cx)
                return reveal(existing, cx)
            end
        end
    end

    local initialAttachment = attachments.initial(cx, source)
    -- Register before probing SSH. The user may type while Ask checks the target.
    local token = nonce()
    local id = cx:new_block("tern-ask.chat", {token}, "beside")
    if not id then
        cx:toast("error", t("chat_not_ready"))
        if call then call:reply(false) end
        return
    end
    local s = {
        chat = id, token = token, source = source, attachment = initialAttachment,
        zoomed = chatZoom(cx, id, "split"),
        rows = tern.json.array({}), toolNumber = 0,
        phase = "idle", start = tern.now(), preference = "auto",
        mode = "chat", checking = true, detected = {}, overrides = {},
    }
    chats[id] = s
    paint(s, cx)
    if call then call:reply(true) end
    inspectRoute(cx, source, function(freshCx, plan)
        if s.dead or s.routeEpoch or s.phase == "lost" then return end
        local pane = freshCx.session:pane(source.pane)
        if not remote.terminal(pane) or pane.kind ~= source.kind or remote.running(pane) ~= source.line then
            return halt(s, freshCx, t("chat_end"), true)
        end
        s.checking, s.detected, s.promptHost = false, plan, plan.promptHost
        s.launchProfile, s.probeHost = plan.profile, plan.probeHost
        if plan.profile and plan.profile.policy == "chat" then s.preference = "chat" end
        applyRoute(s, true)
        if plan.profile and plan.profile.policy == "restricted" and canRestrict(s) then
            s.restricted = true
        end
        if s.mode == "chat" and s.preference ~= "chat" then
            table.insert(s.rows, {kind = "notice", text = t("chat_unavailable")})
        end
        paint(s, freshCx)
    end)
end

-- Shell hooks can arrive in pairs or in rapid succession. Revoke permission
-- immediately, but wait for the final prompt before classifying the new target.
local function sourceChanged(s, cx, started)
    if s.dead or s.phase == "lost" then return end
    dismiss(s, cx)
    local epoch = (s.routeEpoch or 0) + 1
    s.routeEpoch, s.checking = epoch, true
    s.auto, s.restricted, s.offer, s.terminalApproved, s.modeTicket = false, false, nil, false, nil
    if s.attachment and s.attachment.kind ~= "none" then s.attachment = nil end
    if s.phase == "approval" or (s.call and (s.call.terminal or not s.call.canInterrupt)) then
        stop(s)
        s.phase = "idle"
        table.insert(s.rows, {kind = "notice", text = t("chat_review_reset")})
    end
    paint(s, cx)
    local function check(n, retries)
        if s.dead or s.routeEpoch ~= epoch or s.phase == "lost" then return end
        local src = snapshot(n, s.source.pane, true)
        if not src then return halt(s, n, t("chat_end"), true) end
        if not started and retries > 0 and (not src.promptReady or src.busy
            or (s.mode == "local" and src.program ~= s.source.program)) then
            tern.timer(100, function(c) check(c, retries - 1) end)
            return
        end
        inspectRoute(n, src, function(fresh, plan)
            if s.dead or s.routeEpoch ~= epoch or s.phase == "lost" then return end
            local before, after = s.detected.background, plan.background
            -- An ordinary foreground process may run for minutes. Leave the
            -- conversation and draft alone until its command_finished hook.
            if started and before and before.kind == "local" and plan.autoMode == "chat" then
                s.checking = "busy"
                return paint(s, fresh)
            end
            local same = not s.manualDest and before and after and before.kind == "local"
                and after.kind == "local" and before.identity == after.identity and s.source.program == src.program
            if not same then
                stop(s)
                s.overrides, s.manualDest, s.phase = {}, nil, "idle"
                if s.preference ~= "chat" then s.preference = "auto" end
                table.insert(s.rows, {kind = "notice", text = t("chat_rebound")})
                trimRows(s)
            elseif s.source.cwd ~= src.cwd then
                s.overrides = {}
            end
            s.source, s.detected, s.promptHost = src, plan, plan.promptHost
            s.launchProfile, s.probeHost = plan.profile, plan.probeHost
            if plan.profile and plan.profile.policy == "chat" then s.preference = "chat" end
            s.checking, s.channelError = false, false
            applyRoute(s, true)
            paint(s, fresh)
        end)
    end
    tern.timer(started and 300 or 60, function(n) check(n, 5) end)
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
-- Follow native shortcuts and header double-clicks on builds with zoom events.
-- Older builds reject unknown event names, but the button can still read layout.
pcall(tern.on, "zoom_changed", function(ev, cx)
    for id, s in pairs(chats) do
        if cx.session:tab_of(id) == ev.tab then syncLayout(s, cx) end
    end
end)
pcall(tern.on, "notification_action", function(ev, cx)
    for _, s in pairs(chats) do
        if s.noticeId and ev.id == s.noticeId then
            reveal(s, cx)
            return
        end
    end
end)
for _, name in ipairs({"focus", "command_started", "command_finished", "pane_closed", "title"}) do
    tern.on(name, function(ev, cx)
        if name == "focus" and chats[ev.pane] then
            dismiss(chats[ev.pane], cx)
            syncLayout(chats[ev.pane], cx)
        end
        if name == "pane_closed" and chats[ev.pane] then close(chats[ev.pane], cx) end
        if name == "command_started" or name == "command_finished" or name == "pane_closed" then
            for _, s in pairs(chats) do
                if name == "pane_closed" then syncLayout(s, cx) end
                if s.source.pane == ev.pane then
                    local ownTerminal = s.mode == "terminal" and name ~= "pane_closed"
                        and type(ev.line) == "string" and s.lastTerminalMarker ~= nil
                        and ev.line:find(s.lastTerminalMarker, 1, true) ~= nil
                    if ownTerminal then
                        if name == "command_finished" and s.call and s.call.job and s.call.job.pollNow then
                            s.call.job:pollNow(cx)
                        end
                    elseif name == "pane_closed" then
                        local pane = cx.session:pane(s.chat)
                        if pane and pane.parked then close(s, cx)
                        else halt(s, cx, t("chat_end"), true) end
                    else
                        sourceChanged(s, cx, name == "command_started")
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
