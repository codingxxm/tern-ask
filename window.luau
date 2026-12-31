local tern = require("tern")
local remote = require("./remote")
local attachments = require("./attachments")
local terminalstate = require("./terminalstate")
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
local monitor = require("./monitor")(tern, remote, t, rpc, detect)
local journal = require("./journal")
local chats = {}
local serial = 0
local sources = require("./sources")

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
    local first, identity, waiting = detect.scope(data.lines, remote.running(pane))
    if pane.at_prompt and not pane.busy and remote.running(pane) == "" then waiting = false end
    if not identity and not waiting and history and (pane.kind == "agent" or remote.running(pane) ~= "") then
        local _, recent, unresolved = detect.scope(history, remote.running(pane))
        identity, waiting = recent, unresolved
    end
    return {
        kind = pane.kind, program = pane.program, promptReady = pane.at_prompt == true, busy = pane.busy == true,
        pane = id, cwd = pane.cwd, line = remote.running(pane), ms = running.ms or 0,
        surface = data.surface == true, more = data.more, first = first,
        identity = identity, waiting = waiting,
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

local function evidenceOnly(s)
    local a = s.attachment
    return s.sourceReview ~= nil or (a and (a.readOnly or a.kind == "watch" or sources.restricted(a))) or false
end

local function canRestrict(s)
    if evidenceOnly(s) or s.production or s.checking or s.readOnly or s.channelError or tern.runtime.os == "windows"
        or not s.destination or s.manualDest then return false end
    -- A typed alias, failed probe or foreground jump is not a verified
    -- background target, even if the user selected background explicitly.
    return s.mode == "local" or (s.mode == "ssh" and s.destination.identity ~= nil
        and s.detected.autoMode == "ssh" and s.probeHost ~= nil)
end

local function endProgress(s)
    s.progressNote=nil
    if s.progressClient then s.progressClient:stop(); s.progressClient=nil end
    if s.progressTimer then s.progressTimer:cancel(); s.progressTimer=nil end
end

local function stop(s, retry)
    if not retry or s.mode ~= "chat" then journal.discardCarry(s) end
    endProgress(s)
    s.followToken, s.unsent, s.frozen = nil, nil, nil
    s.journalPending, s.journalView = nil, nil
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
    monitor.clear(s,cx)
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

local function sourceLabel(s)
    local bg = s.detected and s.detected.background
    local name = s.promptHost or (bg and bg.kind == "ssh" and bg.host)
    local pane = t("ui_source_pane", {pane=tostring(s.source.pane)})
    return name and (name .. " · " .. pane) or pane
end

local function contextView(s)
    if s.readOnly or not s.destination or (s.mode ~= "local" and s.mode ~= "ssh") then return nil end
    return {dir = s.context.dir, manual = s.overrides.dir ~= nil, localPane = s.mode == "local"}
end

local function modeLabel(mode)
    if mode == "local" then return t("ui_local") end
    if mode == "ssh" then return t("ui_ssh") end
    if mode == "terminal" then return t("ui_terminal") end
    return t("chat_only")
end

local function trimRows(s)
    while #s.rows > 48 do journal.evict(s, table.remove(s.rows, 1)) end
    -- Only the newest 96 KiB of submitted, filtered text stay in memory.
    local total = 0
    for i = #s.rows, 1, -1 do
        local r = s.rows[i].receipt
        if r and r.text then
            total = total + #r.text
            if total > 98304 then r.text, r.evidence, r.tags, r.expired = nil, nil, nil, true end
        end
    end
end

-- Process identity alone cannot tell whether an interactive SSH session
-- is running a foreground program. Inspect only the current, unfiltered grid.
local function writable(s, cx, now)
    now = now or snapshot(cx, s.source.pane)
    if not now or now.surface or now.kind ~= s.source.kind then return false end
    local pane = cx.session:pane(s.source.pane)
    local via = s.mode == "ssh" and "ssh" or (s.destination and s.destination.via)
    return terminalstate.writable(pane, now.lines, via)
end

local function markReadOnly(s, value)
    s.readOnly = value == true
    if s.readOnly then
        s.auto, s.restricted, s.offer, s.terminalApproved = false, false, nil, false
    end
end

local function checkInput(s, cx, now)
    -- An outer SSH process can stay unchanged while an inner command runs.
    -- Auto should analyze that output first even if a separate SSH channel
    -- is available. A deliberately chosen background target stays independent.
    local autoSSH = s.mode == "ssh" and s.preference == "auto" and not s.manualDest
        and (s.source.kind == "agent" or s.source.line ~= "" or s.source.busy)
    markReadOnly(s, s.noExecution or s.awaitingHost or monitor.active(s) or s.sourceBusy or ((s.mode == "terminal" or autoSSH) and not writable(s, cx, now)))
end

-- A terminal fill is a handoff to an idle local shell, never execution.
-- at_prompt alone is insufficient: it also covers a partially typed line.
local function canFill(s, cx)
    local call = s.call
    if s.phase ~= "approval" or not call or not s.destination or s.source.kind ~= "terminal"
        or (s.mode ~= "local" and not (s.mode == "terminal" and s.destination.via == "local"))
        or call.row.command:find("%c") or not current(s, cx) then return false end
    local now = snapshot(cx, s.source.pane)
    if not now or not writable(s, cx, now) or not now.promptReady or now.busy or now.line ~= "" or now.cwd ~= s.source.cwd
        or (call.context.dir and call.context.dir ~= now.cwd) or now.prompt ~= s.source.prompt then return false end
    return true
end

-- Offer explanations for a real failed local command. Remote sessions
-- have no reliable exit code, so only label visible error text there.
local function failure(s, cx)
    if s.phase ~= "idle" or s.checking or s.readOnly or s.manualDest or s.screenOff
        or s.sourceReview or (s.attachment and s.attachment.kind ~= "live") or not current(s, cx) then return end
    local pane = cx.session:pane(s.source.pane)
    if attachments.canReadLast(s) then
        local last = pane.last
        if type(last) == "table" and type(last.status) == "number" and last.status ~= 0 and last.status ~= 130 then
            local a = attachments.read(cx, s, "last")
            if a then return a, t("ui_failed_last", {code=tostring(last.status)}) end
        end
    elseif s.mode == "terminal" or s.mode == "ssh" then
        local now = snapshot(cx, s.source.pane)
        if not now or not writable(s, cx, now) then return end
        local a = attachments.screen(now)
        if a then
            local recent = a.text:sub(-600):lower()
            if recent:find("%f[%a]error%f[%A]") or recent:find("permission denied",1,true)
                or recent:find("command not found",1,true) or recent:find("错误",1,true) then
                return a, t("ui_error_lines")
            end
        end
    end
end

local function offerFailure(s, cx)
    local a, label = failure(s, cx)
    if not a or s.ignoredFailure == a.text then s.failure = nil; return end
    if not s.failure or s.failure.text ~= a.text then
        s.failure = {text=a.text, id=nonce(), label=label}
    end
    return {id=s.failure.id, label=label}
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
    -- Opening a history / multi-pane review revokes existing grants, as
    -- well as any approval click already in flight from a previous view.
    if evidenceOnly(s) then
        s.offer, s.auto, s.restricted, s.terminalApproved = nil, false, false, false
    end
    local allowIdleSession = not evidenceOnly(s) and not s.readOnly and not s.checking and not s.production and s.destination ~= nil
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
        monitor = monitor.view(s),
        privacy = {off=s.screenOff==true, noSelection=s.noSelection, noDirectory=s.noDirectory,
            noExecution=s.noExecution, autoWatch=monitor.autoPending(s)},
        zoomed = s.zoomed, checking = s.checking, reset = s.reset,
        restoreDraft = s.restoreDraft,
        followToken=s.followToken, progressPending=s.progressClient~=nil,
        followReady=s.phase=="idle" and s.followReady or nil,
        journal = s.phase == "idle" and not s.checking and s.journalView or nil,
        journalAuto = s.journalAuto, journalDepth=s.journalParents and #s.journalParents,
        journalDraft=s.journalDraft,
        attachment = s.phase == "idle" and attachments.view(s) or nil,
        canReadLast = not s.readOnly and attachments.canReadLast(s), readOnly = s.readOnly, sourceBusy = s.sourceBusy,
        attachRev = s.attachRev or 0, failure = offerFailure(s, cx),
        sourceReview = s.sourceReview and s.sourceReview.view,
        mode = s.mode, target = s.target, reason = s.reason,
        separateSource = s.manualDest and s.mode == "ssh" and sourceLabel(s) or nil,
        origin = sourceLabel(s), manualBound = s.manualDest ~= nil,
        route = s.profile and s.profile.route, production = s.production,
        probed = s.mode == "ssh" and s.probeHost or nil,
        preference = s.preference, options = s.options, modeTicket = s.modeTicket,
        canFill = canFill(s, cx),
        editPreview = s.phase=="approval" and s.call and s.call.editPreview or nil,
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
        if not s.dirty then s.journalDraft=nil end
        if not s.started then
            s.started = true
            listen(s, nextCx)
        end
        if s.dirty then paint(s, nextCx) end
    end)
    s.restoreDraft = nil
end

local function setAttachment(s, cx, value)
    sources.clear(s)
    if not value or value.kind~="files" then s.documents=nil end
    s.attachment, s.attachRev = value, (s.attachRev or 0) + 1
    paint(s, cx)
end

-- Never replace a hand-picked attachment with an unseen live screen when
-- a target changes. A live preview can simply be invalidated.
local function discardAttachment(s)
    if not s.attachment or s.attachment.kind~="live" then s.blockPin=nil end
    sources.clear(s)
    s.documents=nil
    local a = s.attachment
    if not a or a.kind == "none" then return end
    s.attachment = nil
    if a.kind ~= "live" then s.attachment = {kind = "none"} end
    s.attachRev = (s.attachRev or 0) + 1
end

-- Call while the original terminal still has focus on a repeated shortcut.
local function stageSelection(s, cx)
    -- Capture before focus moves, even while an idle-shell refresh is
    -- pending. Submission is blocked until inspection; rebinding discards it.
    if s.phase ~= "idle" or s.screenOff or s.noSelection or s.sourceReview
        or s.journalView or (s.attachment and s.attachment.kind~="live") then return end
    local selected = attachments.selection(cx, s.source.pane)
    if selected then setAttachment(s, cx, selected) end
end

local function documentChange(s,cx,op,value)
    if s.phase~="idle" or not s.modeTicket or s.checking or s.journalView or s.sourceReview
        or cx.session:focused()~=s.chat then return paint(s,cx) end
    local a,err=require("./documents").change(s,op,value or "",tern.fs)
    if not a then cx:toast("warning",t(err));return paint(s,cx) end
    setAttachment(s,cx,a)
end

-- Route only explicit local drops while the Ask pane has focus. The
-- window route has a short time budget, so read the file on the next tick.
if tern.route and tern.route.open then
    tern.route.open(function(req,cx)
        if req.origin~="drop" or req.host~="local" then return end
        local s=chats[cx.session:focused()]
        if not s or s.phase~="idle" or s.checking or s.journalView or s.sourceReview then return end
        local ticket=s.modeTicket
        tern.timer(0,function(n)
            if n and not s.dead and ticket and s.modeTicket==ticket then documentChange(s,n,"file",req.path) end
        end)
        return {handled=true}
    end)
end

local function chooseAttachment(s, cx, event)
    if s.phase ~= "idle" then return end
    if not s.modeTicket or event.ticket ~= s.modeTicket or cx.session:focused() ~= s.chat then
        paint(s, cx)
        return
    end
    if type(event.value) == "string" and event.value:sub(1,3) == "src" then
        if event.rev == (s.attachRev or 0) then sources.action(s,cx,event.value) end
        return paint(s,cx)
    end
    if type(event.value)=="string" and event.value:sub(1,4)=="perm" then
        if event.rev ~= (s.attachRev or 0) then return paint(s,cx) end
        if event.value=="permdir" and not s.screenOff then
            s.noDirectory=not s.noDirectory
        elseif event.value=="permsel" and not s.screenOff then
            s.noSelection=not s.noSelection
            if s.noSelection and s.attachment and s.attachment.kind=="selection" then
                s.attachment={kind="none"}
            end
        elseif event.value=="permexec" then
            s.noExecution=not s.noExecution
            checkInput(s,cx)
        elseif event.value=="permwatch" then
            monitor.private(s)
        else return paint(s,cx) end
        s.attachRev=(s.attachRev or 0)+1
        return paint(s,cx)
    end
    if event.value == "live" or event.value == "off" then
        s.screenOff = event.value == "off"
        if s.screenOff then s.blockPin=nil; monitor.private(s) end
        return setAttachment(s, cx, nil)
    end
    local preview = event.value == "preview"
    if preview and attachments.view(s).kind ~= "live" then return paint(s, cx) end
    local value = attachments.read(cx, s, preview and "screen" or event.value, detect)
    if not value then
        cx:toast("warning", t("ui_attachment_missing"))
        paint(s, cx)
        return
    end
    if preview then value.kind = "live" end
    setAttachment(s, cx, value)
end

local function syncLayout(s, cx, request)
    local zoomed = chatZoom(cx, s.chat, request)
    local prior = s.readOnly
    if s.phase == "idle" and not s.checking then checkInput(s, cx) end
    if zoomed ~= s.zoomed or prior ~= s.readOnly then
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
    -- Registration is asynchronous. Restore only material which never
    -- crossed the RPC pipe, with a fresh UI ticket and no execution grant.
    local retry = s.unsent
    if retry and not lost and not cancelled then
        if retry.row and s.rows[#s.rows]==retry.row then table.remove(s.rows) end
        s.restoreDraft = retry.text
        if retry.epoch==s.routeEpoch and retry.mode==s.mode and retry.target==s.target
            and retry.rev==(s.attachRev or 0) then
            s.modeTicket=nonce()
            s.attachment,s.documents,s.sourceProof=retry.attachment,retry.documents,retry.proof
            if s.sourceProof then s.sourceProof.ticket=s.modeTicket end
        else
            discardAttachment(s)
            s.attachment={kind="none",readOnly=true}
        end
        s.attachRev=(s.attachRev or 0)+1
    end
    stop(s, not lost and not cancelled)
    s.phase = lost and "lost" or "idle"
    if lost then s.checking = nil; monitor.clear(s,cx) end
    table.insert(s.rows, {kind = "notice", text = message})
    trimRows(s)
    paint(s, cx)
end

local function arm(s)
    if s.timeout then s.timeout:cancel() end
    -- Reset the inactivity deadline on real progress. Avoid allocating a
    -- native timer per token, and ignore late callbacks from earlier turns.
    s.lastProgress = tern.now()
    local timer
    local function check(cx)
        if s.timeout ~= timer or s.phase ~= "working" then return end
        local remaining = 120000 - (tern.now() - s.lastProgress)
        if remaining <= 0 then return halt(s, cx, t("chat_timeout")) end
        timer = tern.timer(math.ceil(remaining), check)
        s.timeout = timer
    end
    timer = tern.timer(120000, check)
    s.timeout = timer
end

local function finishTool(s, cx, status, message, code)
    local call = s.call
    if s.progressNote then s.progressNote(t("ui_progress_ended")) end
    endProgress(s)
    s.phase, s.call = "working", nil
    if call.start then call.row.took = math.max(0, math.floor(tern.now() - call.start)) end
    call.row.status, call.row.output, call.row.exit = status, message, code
    if status == "error" then s.failed = true end
    if status == "cancelled" then s.cancelled = true end
    arm(s)
    paint(s, cx)
    local report = code and ("exit " .. code .. "\n" .. message) or message
    if call.row.edited and status ~= "cancelled" then
        -- A revised script is local by default. Only include the exact
        -- filtered preview approved for this revision and this call.
        local note = call.shareEdit and t("chat_edit_shared",{preview=call.editPreview}) or t("chat_edited")
        report = note .. "\n" .. report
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
    -- The shell can become occupied during review, or while checking
    -- the process identity. Never launch the first byte in either case.
    local function refuseBusy(n)
        if s.mode ~= "terminal" then return false end
        local now = snapshot(n, s.source.pane)
        if now and writable(s, n, now) and now.prompt == call.prompt then return false end
        markReadOnly(s, true)
        s.turnReadOnly = true
        finishTool(s, n, "error", t("terminal_busy"))
        return true
    end
    if refuseBusy(cx) then return end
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
    local function failed(message, n, partial)
        if not active() then return end
        s.channelError, s.auto, s.restricted = true, false, false
        local notice = message
        -- Never silently fall back from background SSH to the foreground terminal.
        if s.mode == "ssh" and s.options and s.options.terminal then
            notice = notice .. t("ssh_try_terminal")
        end
        table.insert(s.rows, {kind = "notice", text = notice})
        trimRows(s)
        -- The collector already bounded and redacted these lines. A lost
        -- channel says nothing about the command's final exit status.
        if partial and partial ~= "" then notice = partial .. "\n" .. notice end
        finishTool(s, n, "error", notice .. t("chat_no_retry"))
    end
    local handlers = {
        valid = function(n)
            return active() and current(s, n) and (not call.limited or authorized(n))
        end,
        canWrite = function(n) return n.session:focused() == s.chat end,
        uncertain = function(message, n)
            if not active() then return end
            s.auto, s.restricted, s.terminalApproved = false, false, false
            table.insert(s.rows, {kind="notice", text=message})
            trimRows(s)
            paint(s, n)
        end,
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
        if refuseBusy(n) then return end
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
    if s.mode == "ssh" then
        -- A hand-bound destination has no relationship to the visible prompt.
        if s.manualDest then return context.resolve(nil, s.overrides) end
        return context.resolve(prompt, s.overrides)
    end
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
    if s.sourceBusy or cx.session:focused() ~= s.chat or not current(s, cx) then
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
    journal.discardCarry(s)
    s.channelError = false
    applyRoute(s, true)
    checkInput(s, cx)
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
        if evidenceOnly(s) or s.production or s.checking or s.readOnly or s.phase ~= "idle" or not s.offer or event.ticket ~= s.offer then return end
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
            local lines = {}
            for line in (script .. "\n"):gmatch("(.-)\n") do table.insert(lines, line) end
            local preview, clipped = remote.context(lines, "", 6, 640, true)
            call.shareEdit = nil
            call.editPreview = not s.turnPrivate and not clipped and preview:find("%S") and preview or nil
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
        call.shareEdit = event.shareEdit == true and call.editPreview ~= nil and call.row.edited == true
        s.auto = event.op == "approve_session"
        if s.auto then s.restricted = false end
        execute(s, cx)
    end
end

local function callbacks(s)
    return {
        submitted = function() s.unsent=nil end,
        text = function(delta, cx)
            if s.dead or s.phase ~= "working" then return end
            local row = s.rows[#s.rows]
            if not row or row.kind ~= "text" then
                row = {kind = "text", text = ""}
                table.insert(s.rows, row)
                trimRows(s)
            end
            if #row.text + #delta > 65536 then halt(s, cx, t("chat_long")); return end
            row.text = row.text .. delta
            if delta ~= "" then s.lastProgress = tern.now() end
            schedule(s)
        end,
        tool = function(id, command, cx)
            if s.dead or s.phase ~= "working" then return end
            local script, reason = remote.prepare(command)
            if s.interrupted then script, reason = nil, t("chat_stop_tools") end
            local prompt
            if s.mode == "terminal" and not s.turnReadOnly then
                local live = snapshot(cx, s.source.pane)
                if live and writable(s, cx, live) and live.prompt == s.turnPrompt then
                    prompt = live.prompt
                else
                    markReadOnly(s, true)
                    s.turnReadOnly = true
                end
            end
            if s.turnReadOnly then
                script, reason = nil, t("terminal_busy")
            elseif s.checking or not s.destination or s.channelError then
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
                production = s.production, route = s.profile and s.profile.route}
            table.insert(s.rows, row)
            trimRows(s)
            s.call = {id = id, ticket = nonce(), row = row, context = s.context, prompt = prompt}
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
            s.followReady=not (s.interrupted or s.cancelled or s.checking or s.failed or s.channelError)
            journal.completed(s, cx)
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
    local curId = now.identity
    local curHost = curId and curId.normalized or nil
    local prior = s.source.identity
    local changed = curId and prior and (prior.host ~= curId.host or prior.user ~= curId.user)
    if now.waiting or (s.awaitingHost and not curId) then
        if not s.awaitingHost then
            if s.client then s.client:stop(); s.client = nil end
            journal.discardCarry(s)
            table.insert(s.rows, {kind="notice", text=t("ui_sources_waiting")})
            trimRows(s)
        end
        s.awaitingHost, s.promptHost = true, nil
        return true
    end
    if curId then s.source.identity = curId end
    if s.awaitingHost or changed then
        if s.client then s.client:stop(); s.client = nil end
        s.awaitingHost=nil
        journal.discardCarry(s)
        s.auto, s.restricted, s.offer, s.terminalApproved = false, false, nil, false
        s.overrides = {}
        if s.mode ~= "ssh" or s.preference ~= "auto" then
            s.promptHost = curHost
            if s.mode == "terminal" then s.target = curHost end
            table.insert(s.rows, {kind="notice", text=t("target_reset")})
            trimRows(s)
            return true
        end
    end
    if s.preference == "auto" and s.mode == "ssh" and s.detected and s.detected.canTerminal then
        local baseHost = s.destination and s.destination.host
        local hist = detect.inspectHistory(now.history, s.source.line, now.prompt, baseHost)
        local shift = s.promptHost and curHost and curHost ~= s.promptHost
        if hist.kind or shift or changed then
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

local function monitorRefresh(s, cx)
    if s.phase == "idle" and not s.checking then checkInput(s,cx) end
    paint(s,cx)
end

-- Record exactly the payload selected at submit time, never re-read the
-- terminal on expansion. Only count a delta when the two grids overlap.
local function receipt(s, data, chosen, private)
    local text = data.screen
    local r = {at=os.date("%H:%M:%S"), source=data.screenSource=="files" and t("ui_files") or data.screenSource == "panes" and t("ui_sources_panes") or (chosen and chosen.origin) or sourceLabel(s), kind=data.screenSource,
        target=data.mode ~= "chat" and s.target or nil, mode=data.mode,
        dir=data.context and data.context.dir, text=text, private=private == true,
        clipped=chosen and chosen.clipped}
    if not text then return r end
    local lines, hidden = {}, 0
    for line in (text .. "\n"):gmatch("(.-)\n") do
        table.insert(lines, line)
        if line:find(t("hidden"), 1, true) then hidden = hidden + 1 end
    end
    r.count, r.hidden = #lines, hidden
    r.tags = chosen and chosen.tags
    r.evidence = sources.evidence(lines,r.kind=="panes" and r.tags or nil)
    data.evidence = r.evidence
    if r.kind == "screen" then
        for i = #s.rows, 1, -1 do
            local last = s.rows[i].receipt
            if last then
                if last.text and last.kind == "screen" and last.source == r.source and last.target == r.target then
                    if text == last.text then r.same = true
                    else
                        local before = "\n" .. last.text
                        for n = #lines - 1, 1, -1 do
                            local prefix = "\n" .. table.concat(lines, "\n", 1, n)
                            if before:sub(-#prefix) == prefix then r.added = #lines - n; break end
                        end
                    end
                end
                break
            end
        end
    end
    return r
end

-- A second, tool-free model request can inspect the current command's
-- bounded, redacted output. It cannot mutate the active turn or its journal.
local function progress(s,ev,cx)
    local call=s.call
    if s.phase~="running" or not call or call.ticket~=ev.ticket or s.checking
        or not current(s,cx) or s.progressClient or cx.session:focused()~=s.chat then
        if ev.turn and ev.turn==s.followToken and ev.text and ev.text:find("%S") then
            table.insert(s.rows,{kind="notice",key=nonce(),retryProgress=ev.text,
                text=t("ui_progress").." · "..ev.text.."\n"..t("ui_progress_ended")})
            trimRows(s)
            paint(s,cx)
        end
        return
    end
    local q=remote.trim(ev.text or "")
    if remote.largeText(q) then return cx:toast("warning",t("ui_wait_file")) end
    local omit=s.screenOff or s.turnPrivate or q:sub(1,1)=="!"
    if q:sub(1,1)=="!" then q=remote.trim(q:sub(2)) end
    if q=="" then q=t("ui_progress_question") end
    local data={mode="chat",terminalBusy=true,question=q,elapsedSeconds=call.elapsed or 0,progressCheck=true}
    if not omit then
        local lines={}
        for line in ((call.row.output or "").."\n"):gmatch("(.-)\n") do table.insert(lines,line) end
        data.screen=remote.context(lines,"",32,4096)
        data.screenSource="command"
    end
    local answer,client=""
    local function note(reason)
        local retry=ev.text and ev.text:find("%S") and ev.text or q
        table.insert(s.rows,{kind="notice", key=nonce(), retryProgress=retry,
            text=t("ui_progress").." · "..q.."\n"..answer..(answer~="" and "\n" or "")..reason})
        trimRows(s)
    end
    local function finish(msg,n)
        if s.dead or s.call~=call or not client or s.progressClient~=client then return end
        endProgress(s)
        if not n then return end
        if msg then
            table.insert(s.rows,{kind="notice",text=t("ui_progress").." · "..q.."\n"..msg})
        else note(t("ui_watch_failed")) end
        trimRows(s)
        paint(s,n)
    end
    local ok
    ok,client=pcall(rpc.start,{
        text=function(delta) if #answer+#delta<=4096 then answer=answer..delta end end,
        done=function(n) finish(answer~="" and answer or nil,n) end,
        error=function(_,n) finish(nil,n) end, cancel=function(_,n) finish(nil,n) end,
        tool=function(_,_,n) finish(nil,n) end,
    },cx.settings:get("carly.model"),"chat",true)
    if not ok or not client then note(t("ui_watch_failed")); return paint(s,cx) end
    s.progressClient,s.progressNote=client,note
    s.progressTimer=tern.timer(30000,function(n) finish(nil,n) end)
    if not client:prompt("Terminal question (JSON)\n"..tern.json.encode(data),true) then finish(nil,cx) end
    paint(s,cx)
end

local sourceChanged
local function releaseTarget(s,cx)
    if not s.manualDest then
        cx:toast("warning",t("ui_no_binding"))
        return paint(s,cx)
    end
    -- Resolve the source anew. Never reuse a stale route or silently
    -- resume sharing, even if this used to be a trusted local session.
    stop(s)
    discardAttachment(s)
    monitor.clear(s,cx)
    s.manualDest,s.overrides,s.preference,s.screenOff=nil,{},"auto",true
    s.attachment,s.attachRev=nil,(s.attachRev or 0)+1
    s.detected,s.probeHost,s.profile,s.launchProfile={},nil,nil,nil
    s.mode,s.destination,s.target,s.context="chat",nil,"",{}
    sourceChanged(s,cx,false)
end

local function freeze(s,ev,cx)
    if ev.turn~=s.followToken or ev.rev~=(s.attachRev or 0) or not ev.key or not s.followToken
        or s.checking or s.awaitingHost or s.screenOff or not current(s,cx)
        or cx.session:focused()~=s.chat then return end
    local count=0
    for _ in pairs(s.frozen or {}) do count=count+1 end
    if count>=5 then return end
    local now=snapshot(cx,s.source.pane,true)
    if not now or now.surface or now.waiting then return end
    local a=attachments.screen(now)
    if not a then return end
    a.readOnly=true
    s.frozen=s.frozen or {}
    local id=now.identity
    s.frozen[ev.key]={snapshot=a,mode=s.mode,target=s.target,epoch=s.routeEpoch,
        host=id and id.host,user=id and id.user}
end

local function submit(s, text, cx, attachRev, explainOnly, followToken, plan, frozen)
    if s.phase ~= "idle" then
        if followToken then paint(s,cx) end
        return
    end
    if s.checking then return paint(s, cx) end
    dismiss(s, cx)
    local q = remote.trim(text)
    local private = q:sub(1, 1) == "!"
    local skipHistory = private
    if private then q = remote.trim(q:sub(2)) end
    if q == "" then paint(s, cx); return end
    local command,value=q:match("^/([^%s]+)%s*(.*)$")
    if command=="summarize" and not followToken then
        journal.handoff(s, not private and function() return attachments.read(cx,s,"screen",detect) end)
        s.journalView.revision=nonce()
        return paint(s,cx)
    end
    if command=="find" and not followToken then
        journal.search(s,value)
        s.journalView.revision=nonce()
        return paint(s,cx)
    end
    if command=="file" or command=="range" or command=="diff" then
        if private or followToken or attachRev~=(s.attachRev or 0) then
            cx:toast("warning",t("ui_file_help"))
            return paint(s,cx)
        end
        return documentChange(s,cx,command,value)
    end
    if followToken then
        -- Never carry a queued request over a login change, a changed source
        -- or an interrupt. Queued text never runs local slash commands.
        if followToken~=s.followToken or not s.followReady or q:sub(1,1)=="/" or remote.largeText(q)
            or sources.mentions(q,cx)
            or attachRev~=(s.attachRev or 0) or not current(s,cx) then
            cx:toast("warning",t("ui_follow_changed"))
            return paint(s,cx)
        end
    end
    local guard = evidenceOnly(s) or (attachRev ~= nil and attachRev ~= (s.attachRev or 0))
    if not followToken and monitor.handle(s,cx,q,monitorRefresh,private) then return end
    if not followToken and sources.request(s,cx,q,private,attachRev) then return paint(s,cx) end
    local now = snapshot(cx, s.source.pane, true)
    if now and (now.kind ~= s.source.kind or (not s.sourceBusy and not current(s, cx))) then now = nil end
    if not now then halt(s, cx, t("chat_offline"), true); return end
    -- Explicit manual SSH binding or rebinding. Accept one literal SSH alias/host only.
    if q == "/ssh" or q:match("^/ssh%s") then
        local name = q:match("^/ssh%s+(%S+)$")
        if name=="-" then return releaseTarget(s,cx) end
        local dest = name and name:sub(1, 1) ~= "-" and target.fromArgv({"ssh", name})
        if s.sourceBusy then
            table.insert(s.rows, {kind = "notice", text = t("ui_readonly")})
            trimRows(s)
        elseif dest and routing.owned(cx, now.pane) then
            stop(s)
            now.lines, now.history = nil, nil
            s.source = now
            discardAttachment(s)
            monitor.clear(s,cx)
            -- A manual override changes only the execution destination.
            -- Keep the original route intact for foreground verification.
            s.manualDest, s.screenOff, s.localViewer = dest, true, false
            s.attachRev = (s.attachRev or 0) + 1
            s.probeHost, s.restricted = nil, false
            s.detected = s.detected or {canTerminal = true}
            s.preference = "background"
            s.overrides = {}
            s.channelError = false
            applyRoute(s, true)
            checkInput(s, cx)
            table.insert(s.rows, {kind = "notice", text = t("manual_ssh", {host = dest.host}) .. " " .. t("ui_split_notice")})
            trimRows(s)
        else
            table.insert(s.rows, {kind = "notice", text = t("manual_help")})
            trimRows(s)
        end
        paint(s, cx)
        return
    end
    -- Reserve control messages regardless of execution mode (including
    -- private, chat-only and temporarily read-only turns).
    local control = q:match("^(%S+)")
    local isDirectory = control == "/cwd" or control == "/context"
    local approvedEvidence = not private and sources.restricted(s.attachment)
    local oldMode, oldTarget = s.mode, s.target
    local changed = recheckAuto(s, now)
    checkInput(s, cx, now)
    if changed or oldMode ~= s.mode or oldTarget ~= s.target then
        discardAttachment(s)
        monitor.clear(s,cx)
        checkInput(s, cx, now)
    end
    if followToken and (changed or s.followToken~=followToken or oldMode~=s.mode or oldTarget~=s.target
        or s.awaitingHost or s.checking or attachRev~=(s.attachRev or 0)) then
        cx:toast("warning",t("ui_follow_changed"))
        return paint(s,cx)
    end
    if isDirectory then
        if s.readOnly or (s.mode ~= "local" and s.mode ~= "ssh") then
            table.insert(s.rows, {kind="notice", text=t("ctx_unavailable")})
            trimRows(s)
        else
            refreshContext(s, now.prompt, q)
        end
        return paint(s, cx)
    end
    if followToken and frozen then
        local entry=s.frozen and s.frozen[frozen]
        local id=now.identity
        if not entry or s.screenOff or s.attachment or private or entry.epoch~=s.routeEpoch
            or entry.mode~=s.mode or entry.target~=s.target or (id and id.host)~=entry.host
            or (id and id.user)~=entry.user then
            cx:toast("warning",t("ui_queue_missing"))
            return paint(s,cx)
        end
        s.frozen[frozen]=nil
        s.attachment=entry.snapshot
        s.auto,s.restricted,s.terminalApproved=false,false,false
    elseif not followToken then s.frozen=nil end
    local attachment = attachments.view(s)
    if approvedEvidence and not sources.restricted(attachment) then
        cx:toast("warning",t("ui_sources_stale"))
        return paint(s,cx)
    end
    -- A late host event must not attach a newly staged, unseen selection.
    private = private or s.awaitingHost or attachment.kind == "none" or attachment.kind == "off"
        or (attachRev ~= nil and attachRev ~= (s.attachRev or 0))
    -- Discard scrollback history immediately; never send it to the model.
    now.history = nil
    s.turnReadOnly = s.mode == "chat" or s.readOnly or guard or explainOnly == true or evidenceOnly(s)
    s.turnPrompt = s.mode == "terminal" and not s.turnReadOnly and now.prompt or nil
    local data = {question = q, mode = s.turnReadOnly and "chat" or s.mode,
        terminalBusy = s.readOnly or nil,
        shell = s.mode == "local" and tern.runtime.os == "windows" and "powershell" or "sh"}
    if not s.turnReadOnly and (s.mode == "local" or s.mode == "ssh") then
        refreshContext(s, now.prompt, "")
        local ctx = s.context
        data.context = {hasDirectory = ctx.dir ~= nil}
        if not private and not s.screenOff and not s.noDirectory and ctx.dir and remote.context({ctx.dir}, "") == ctx.dir
            and remote.context({now.prompt}, "") == now.prompt then
            data.context.dir = ctx.dir
        end
    end
    local chosen
    if not private then
        chosen = attachments.forTurn(s, now)
        if chosen then
            data.screen, data.screenSource = chosen.text, chosen.kind
            if s.manualDest and data.mode == "ssh" then
                data.screenOrigin, data.executionTarget = sourceLabel(s), s.target
            end
        end
    end
    s.unsent={text=text, attachment=chosen or s.attachment, proof=s.sourceProof,
        documents=s.documents, epoch=s.routeEpoch, rev=(s.attachRev or 0)+1, mode=s.mode, target=s.target}
    sources.clear(s)
    s.documents=nil
    s.attachment, s.attachRev = nil, (s.attachRev or 0) + 1
    if not s.client then
        -- A local viewer opened mid-command is temporarily read-only. Keep
        -- omp in the same process with zero tools until the next idle turn.
        local clientMode = s.localViewer and s.preference ~= "chat" and "local" or s.mode
        local ok, client = pcall(rpc.start, callbacks(s), cx.settings:get("carly.model"), clientMode, s.turnReadOnly)
        if not ok then halt(s, cx, t("chat_start")); return end
        s.client = client
    end
    s.followToken, s.followReady, s.turnPrivate=nonce(),false,private
    s.failed, s.cancelled = false, false
    s.phase, s.offer, s.modeTicket, s.invalid, s.interrupted, s.channelError = "working", nil, nil, 0, false, false
    s.turnNumber = (s.turnNumber or 0) + 1
    table.insert(s.rows, {kind="user", text=q, key="q" .. s.turnNumber, receipt=receipt(s, data, chosen, private)})
    s.unsent.row=s.rows[#s.rows]
    journal.question(s, s.rows[#s.rows], skipHistory, data, plan)
    trimRows(s)
    arm(s)
    paint(s, cx)
    if not s.client:prompt("Terminal question (JSON)\n" .. tern.json.encode(data), s.turnReadOnly) then
        halt(s, cx, t("chat_send"))
    end
end

local function diagnose(s, cx, ev)
    local a = failure(s, cx)
    if not a or not s.failure or s.failure.id ~= ev.id or s.failure.text ~= a.text
        or not s.modeTicket or ev.ticket ~= s.modeTicket or cx.session:focused() ~= s.chat then
        return paint(s, cx)
    end
    s.ignoredFailure = a.text
    local prompts = {diagnose="ui_diagnose_q", remedy="ui_remedy_q", investigate="ui_investigate_q"}
    if prompts[ev.choice] then
        s.attachment = a
        return submit(s, t(prompts[ev.choice]), cx, s.attachRev, true)
    end
    paint(s, cx)
end

local function reveal(s, cx)
    monitor.dismiss(s,cx)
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

local function resetChat(s, cx, branch)
    s.blockPin=nil
    sources.clear(s)
    monitor.clear(s,cx)
    dismiss(s, cx)
    stop(s)
    s.rows, s.reset, s.modeTicket = tern.json.array({}), nonce(), nil
    s.documents=nil
    s.attachment, s.terminalApproved, s.channelError = nil, false, false
    journal.reset(s, branch)
    trimRows(s)
    if branch then
        s.manualDest, s.overrides = nil, {}
        s.preference, s.screenOff = "chat", true
        s.attachRev = (s.attachRev or 0) + 1
        applyRoute(s, true)
        checkInput(s, cx)
    end
    paint(s, cx)
end

-- A nested login can change without ending the outer SSH process. Revalidate
-- before showing an inferred template and again when accepting the suggestion.
local function refreshPlanVisit(s, cx)
    local now = snapshot(cx, s.source.pane, true)
    if not now or now.kind ~= s.source.kind or not current(s,cx)
        or (s.source.identity and not now.identity and not now.waiting and now.line ~= "") then
        s.journalLogin = nil
        return
    end
    local oldMode, oldTarget = s.mode, s.target
    if recheckAuto(s, now) or oldMode ~= s.mode or oldTarget ~= s.target then
        discardAttachment(s)
        monitor.clear(s,cx)
        checkInput(s,cx,now)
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
                submit(s, event.text, n, event.attachRev, nil, event.followToken, nil, event.frozen)
            elseif event.op=="freeze" then
                freeze(s,event,n)
            elseif event.op=="unfreeze" then
                if s.frozen and event.key then s.frozen[event.key]=nil end
            elseif event.op=="target" then
                if s.phase=="idle" and not s.checking and s.modeTicket and s.modeTicket==event.ticket
                    and event.rev==(s.attachRev or 0) and n.session:focused()==s.chat then
                    if event.action=="release" then releaseTarget(s,n)
                    elseif event.action=="pause" then
                        stop(s)
                        s.noExecution,s.screenOff,s.terminalApproved=true,true,false
                        monitor.private(s)
                        checkInput(s,n)
                        setAttachment(s,n,nil)
                    else paint(s,n) end
                else paint(s,n) end
            elseif event.op=="suggest" or event.op=="preview_template" then
                local ready=s.phase=="idle" and s.modeTicket and event.ticket==s.modeTicket
                    and event.rev==(s.attachRev or 0) and not s.sourceReview and not s.journalView
                    and n.session:focused()==s.chat
                if event.op=="suggest" then
                    if ready and (event.kind=="@" or event.kind=="/") then
                        local labels=event.kind=="@" and sources.paneLabels(s,n) or journal.templateLabels()
                        n.hosts:send("local",{op="suggestions",token=s.token,id=event.id,
                            kind=event.kind,labels=labels})
                    end
                else
                    if ready then
                        refreshPlanVisit(s,n)
                        journal.action(s,{action="templates"},n)
                        local book=s.journalView and s.journalView.plans and s.journalView.plans[event.index]
                        if book and book.title==event.title and book.version==event.version then
                            journal.action(s,{action="choose",index=event.index},n)
                        else n:toast("warning",t("ui_plan_stale")) end
                        if s.journalView then s.journalView.revision=nonce() end
                    end
                    paint(s,n)
                end
            elseif event.op=="document" then
                if event.ticket==s.modeTicket and event.rev==(s.attachRev or 0)
                    and (event.action=="drop" or event.action=="diff" or event.action=="paste" or event.action=="file") then
                    documentChange(s,n,event.action,event.value)
                else paint(s,n) end
            elseif event.op=="progress" then
                progress(s,event,n)
            elseif event.op == "diagnose" then
                diagnose(s, n, event)
            elseif event.op == "watch" then
                if s.phase == "idle" and s.modeTicket and event.ticket == s.modeTicket
                    and n.session:focused() == s.chat and type(event.value) == "string" then
                    monitor.handle(s,n,"/watch " .. event.value,monitorRefresh)
                else
                    paint(s,n)
                end
            elseif event.op == "attachment" then
                chooseAttachment(s, n, event)
            elseif event.op == "hide" and s.phase ~= "lost" then
                hide(s, n)
            elseif (event.op == "new_chat" or event.op == "end_chat") and s.phase == "idle"
                and s.modeTicket and event.ticket == s.modeTicket and n.session:focused() == s.chat then
                if event.op == "end_chat" then return close(s, n) end
                resetChat(s, n)
            elseif event.op == "journal" then
                local branch, planPrompt, plan
                if s.phase == "idle" and s.modeTicket and event.ticket == s.modeTicket
                    and n.session:focused() == s.chat then
                    -- History navigation must not invalidate a staged /scroll or
                    -- @pane snapshot. Scope stale clicks to the history view.
                    if event.revision == (s.journalView and s.journalView.revision) then
                        if event.action == "templates" or event.action == "derive" or event.action == "remove" then
                            refreshPlanVisit(s,n)
                        end
                        branch, planPrompt, plan = journal.action(s, event, n, function()
                            return attachments.read(n,s,"screen",detect)
                        end)
                        if s.journalView then s.journalView.revision = nonce() end
                    end
                end
                if planPrompt then
                    -- Templates carry instructions only. Never inherit a grant
                    -- from an earlier unrelated command, even in this chat.
                    s.auto, s.restricted, s.offer, s.terminalApproved = false, false, nil, false
                    local now = snapshot(n, s.source.pane, true)
                    local oldMode, oldTarget = s.mode, s.target
                    if not now or recheckAuto(s, now)
                        or oldMode ~= s.mode or oldTarget ~= s.target then
                        discardAttachment(s)
                        monitor.clear(s,n)
                        n:toast("warning",t("ui_plan_stale"))
                        paint(s,n)
                    else
                        submit(s, planPrompt, n, s.attachRev, nil, nil, plan)
                    end
                elseif branch then resetChat(s, n, branch) else paint(s, n) end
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
            if source.identity and not source.waiting then plan.promptHost = source.identity.normalized end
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


-- Only resume a foreground viewer in the same local pane. Never carry a
-- chat from an unknown wrapper, interactive login or container into a shell.
local function localViewer(cx, src)
    if src.kind ~= "terminal" or not src.busy or src.line == "" or not routing.owned(cx, src.pane)
        or src.line:find("[;&|<>]") then return false end
    local program = (src.line:match("^%s*(%S+)") or ""):gsub("^.*/", "")
    return program == "tail" or program == "top" or program == "htop" or program == "less"
        or program == "journalctl" or program == "watch"
        or ((program == "kubectl" or program == "docker") and src.line:match("%slogs%s") ~= nil)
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

    local initialAttachment = attachments.selection(cx, source.pane)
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
        s.sourceBusy = plan.autoMode == "chat" and source.busy
        s.localViewer = s.sourceBusy and localViewer(freshCx, source)
        checkInput(s, freshCx)
        if plan.profile and plan.profile.policy == "restricted" and canRestrict(s) then
            s.restricted = true
        end
        if s.mode == "chat" and s.preference ~= "chat" and not s.sourceBusy then
            table.insert(s.rows, {kind = "notice", text = t("chat_unavailable")})
        end
        paint(s, freshCx)
    end)
end

-- Shell hooks can arrive in pairs or in rapid succession. Revoke permission
-- immediately, but wait for the final prompt before classifying the new target.
sourceChanged = function(s, cx, started, finishedLine)
    if s.dead or s.phase == "lost" then return end
    -- Keep pending history until inspection below proves a target change.
    -- stop() clears it when rebinding, while same-shell commands keep it.
    endProgress(s)
    s.followToken,s.frozen=nil,nil
    dismiss(s, cx)
    s.ignoredFailure, s.failure = nil, nil
    sources.clear(s)
    local epoch = (s.routeEpoch or 0) + 1
    s.routeEpoch, s.checking = epoch, true
    if s.phase == "working" then s.turnReadOnly = true end
    s.auto, s.restricted, s.offer, s.terminalApproved, s.modeTicket = false, false, nil, false, nil
    if s.attachment and s.attachment.kind == "live" then discardAttachment(s) end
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
            if s.monitor and ((after and after.kind ~= "local") or plan.autoMode == "terminal"
                or (before and before.kind ~= "local")) then
                monitor.clear(s,fresh)
            end
            -- An ordinary foreground process may run for minutes. Leave the
            -- conversation and draft alone until its command_finished hook.
            if started and before and before.kind == "local" and plan.autoMode == "chat" then
                s.checking, s.sourceBusy = false, true
                markReadOnly(s, true)
                return paint(s, fresh)
            end
            local same = not s.manualDest and before and after and before.kind == "local"
                and after.kind == "local" and before.identity == after.identity and s.source.program == src.program
            if s.localViewer and not started and finishedLine == s.source.line and after and after.kind == "local"
                and src.kind == "terminal" and src.promptReady and not src.busy and src.line == ""
                and s.source.cwd == src.cwd and routing.owned(fresh, src.pane) then
                same = true
            end
            s.localViewer = plan.autoMode == "chat" and localViewer(fresh, src)
            if not same then
                s.blockPin=nil
                discardAttachment(s)
                stop(s)
                s.overrides, s.manualDest, s.phase = {}, nil, "idle"
                if s.preference ~= "chat" then s.preference = "auto" end
                table.insert(s.rows, {kind = "notice", text = t("chat_rebound")})
                trimRows(s)
            elseif s.source.cwd ~= src.cwd then
                s.overrides = {}
            end
            s.awaitingHost = nil
            s.source, s.detected, s.promptHost = src, plan, plan.promptHost
            s.launchProfile, s.probeHost = plan.profile, plan.probeHost
            if plan.profile and plan.profile.policy == "chat" then s.preference = "chat" end
            s.checking, s.channelError = false, false
            s.sourceBusy = plan.autoMode == "chat" and src.busy
            applyRoute(s, true)
            checkInput(s, fresh)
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
    local function searchable(cx)
        local s = chats[cx.session:focused()]
        if s and s.modeTicket and s.phase=="idle" and not s.journalView and not s.checking then return s end
    end
    tern.command({
        id="find", title=t("ui_history_live"), description=t("ui_history_live_filter"),
        keys={}, available=function(cx) return searchable(cx)~=nil end,
        run=function(cx)
            local s=searchable(cx)
            if s then
                journal.search(s)
                s.journalView.revision=nonce()
                paint(s,cx)
            end
        end,
    })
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
local function bindDefault(cx, chord, action, first)
    if first and not cx.actions:keys()[chord] then return end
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
    table.insert(actions, first and 1 or #actions+1, action)
    cx.settings:bind(chord, actions)
end

local function setupMacShortcut(cx)
    if tern.runtime.os ~= "macos" then return end
    bindDefault(cx,"cmd+enter","plugin.tern-ask.ask")
    -- Tern's Find otherwise consumes ⌘F before the block sees it. This
    -- command is only available inside an idle Ask pane. Keep all defaults
    -- as fallbacks and never override the user's custom shortcut or chord.
    bindDefault(cx,"cmd+f","plugin.tern-ask.find",true)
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
        if (s.noticeId and ev.id == s.noticeId)
            or (s.monitor and s.monitor.noticeId and ev.id == s.monitor.noticeId) then
            reveal(s, cx)
            return
        end
    end
end)
for _, name in ipairs({"focus", "command_started", "command_finished", "pane_closed", "title"}) do
    tern.on(name, function(ev, cx)
        if name == "focus" and chats[ev.pane] then
            monitor.dismiss(chats[ev.pane],cx)
            dismiss(chats[ev.pane], cx)
            syncLayout(chats[ev.pane], cx)
        end
        if name == "command_finished" or name == "pane_closed" then
            require("./blocks").observe(ev,name=="pane_closed",tern.sha256)
        end
        if name == "pane_closed" and chats[ev.pane] then close(chats[ev.pane], cx) end
        if name == "command_started" or name == "command_finished" or name == "pane_closed" then
            for _, s in pairs(chats) do
                if name == "pane_closed" then syncLayout(s, cx) end
                if s.source.pane ~= ev.pane and sources.changed(s,ev.pane) then
                    cx:toast("warning",t("ui_sources_stale"))
                    paint(s,cx)
                end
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
                        if name == "command_finished" then monitor.finished(s,cx,monitorRefresh,ev.line) end
                        sourceChanged(s, cx, name == "command_started", ev.line)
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
journal.sweep()
