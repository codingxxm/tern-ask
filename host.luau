-- Only the UI lives here. The window owns command execution and the model.
local tern = require("tern")
local ui = tern.ui
local t = require("./i18n")
local context = require("./context")
local remote = require("./remote")
local blocks = {}
local editorId = "dock.composer.draft"
local revisionId = "dock.composer.revision"
local choices = {"auto", "background", "terminal", "chat"}
local titles = {
    auto = "ui_mode_auto",
    background = "ui_mode_background",
    terminal = "ui_mode_terminal",
    chat = "chat_only",
}

local function available(s, value)
    return value == "auto" or value == "chat"
        or ((value == "background" or value == "terminal") and s.options and s.options[value] == true)
end

-- Keep offsets in UTF-16, as Tern does. Lua substrings use byte positions.
local function units(text)
    local n = 0
    for _, cp in utf8.codes(text) do
        n = n + (cp > 65535 and 2 or 1)
    end
    return n
end

local function offset(text, column)
    local n = 0
    for byte, cp in utf8.codes(text) do
        n = n + (cp > 65535 and 2 or 1)
        if n > column then return byte end
    end
    return #text + 1
end

local function edit(s, first, last, insert, caret)
    local text = s.draft:sub(1, first - 1) .. insert .. s.draft:sub(last)
    if #text > 32768 then
        s.cx:toast("warning", t("ui_too_long"))
        return
    end
    s.draft = text
    s.cursor = caret or units(text:sub(1, first + #insert - 1))
end

-- A restored pane may have outlived its window controller. The controller
-- normally keeps one input request open, renewing it after every reply.
local function expectPoll(s)
    if s.closed or s.closing or s.watch then return end
    s.watch = tern.timer(5000, function()
        s.watch = nil
        if s.closed or s.closing or s.waiting then return end
        s.phase, s.ticket, s.queue, s.auto, s.restricted = "lost", nil, {}, false, false
        s.zoomed, s.revision = nil, nil
        s.picking, s.switching = false, false
        table.insert(s.rows, {kind = "notice", text = t("ui_disconnected")})
        s.cx:render()
    end)
end

local function deliver(s, data)
    local waiting = s.waiting
    if waiting then
        s.waiting = nil
        waiting.timer:cancel()
        expectPoll(s)
        waiting.event:reply(data)
    else
        table.insert(s.queue, data)
    end
end

local function ask(s, text)
    if s.checking or s.closing or s.switching or s.phase ~= "idle" or not text:find("%S") then return false end
    s.picking, s.attaching, s.previewing = false, false, false
    s.draft, s.cursor, s.phase = "", 0, "working"
    deliver(s, {op = "ask", text = text, attachRev = s.attachRev or 0})
end

local function pendingCommand(s)
    if s.mode == "chat" then return nil end
    for i = #s.rows, 1, -1 do
        local row = s.rows[i]
        if row.kind == "tool" and row.status == "pending" then
            if row.mode == s.mode then return row.command end
            return nil
        end
    end
end

local function decide(s, op, text)
    if s.revision or s.phase ~= "approval" or not s.ticket or s.decided == s.ticket then return false end
    if op == "approve_session" and not s.allowSession then return false end
    if op ~= "deny" and not pendingCommand(s) then return false end
    s.decided = s.ticket
    deliver(s, {op = op, ticket = s.ticket, text = text})
end

-- Keep the chat draft and proposed command separate. An edit never grants
-- approval: the controller checks it and issues a fresh ticket for review.
local function endEdit(s, review)
    local revision = s.revision
    if not revision then return end
    local script
    if review then
        local err
        script, err = remote.prepare(revision.draft)
        if not script then return s.cx:toast("warning", err) end
    end
    s.revision, s.serial = nil, s.serial + 1
    if review then decide(s, "revise", script) end
end

local function escape(s)
    if s.closing then return false end
    if s.revision then return endEdit(s, false) end
    if s.phase == "approval" then return decide(s, "deny") end
    if s.phase == "idle" then
        s.menu = false
        deliver(s, {op = "hide"})
    elseif s.phase == "lost" then
        s.closing = true
        deliver(s, {op = "close"})
        -- Let the window close the split. If it no longer exists, end the
        -- block locally so Escape never depends on a missing listener.
        s.fallback = tern.timer(750, function()
            if not s.closed then s.cx:exit(0) end
        end)
    elseif not s.stopping then
        s.stopping = true
        deliver(s, {op = "cancel"})
    end
end

local function key(s, k)
    if s.menu and k.name == "escape" then s.menu = false; s.hasComposer = false; return end
    if (s.attaching or s.previewing) and k.name == "escape" then
        s.attaching, s.previewing, s.hasComposer = false, false, false
        s.serial = s.serial + 1
        return
    end
    if s.revision and k.name == "enter" and not k.shift then
        if k.ctrl or k.alt or k.meta then return false end
        return endEdit(s, true)
    end
    if s.picking and k.name == "escape" then
        s.picking, s.hasComposer, s.serial = false, false, s.serial + 1
        return
    end
    if k.name == "escape" then return escape(s) end
    if k.name == "enter" and k.ctrl and not (k.alt or k.meta or k.shift) then
        return decide(s, "approve")
    end
    if s.phase ~= "idle" and not s.revision then return false end
    s = s.revision or s
    local pos = offset(s.draft, s.cursor)
    if k.name == "enter" then
        if k.shift then edit(s, pos, pos, "\n") else return ask(s, s.draft) end
    elseif k.name == "home" or (k.ctrl and k.name == "a") then
        s.cursor = 0
    elseif k.name == "end" or (k.ctrl and k.name == "e") then
        s.cursor = units(s.draft)
    elseif k.ctrl and k.name == "u" then
        edit(s, 1, pos, "")
    elseif k.name == "left" or k.name == "backspace" then
        if pos <= 1 then return false end
        local prev = utf8.offset(s.draft, -1, pos)
        if k.name == "left" then s.cursor = units(s.draft:sub(1, prev - 1))
        else edit(s, prev, pos, "") end
    elseif k.name == "right" or k.name == "delete" then
        if pos > #s.draft then return false end
        local after = utf8.offset(s.draft, 2, pos) or #s.draft + 1
        if k.name == "right" then s.cursor = units(s.draft:sub(1, after - 1))
        else edit(s, pos, after, "") end
    elseif k.text and not (k.ctrl or k.meta) then
        edit(s, pos, pos, k.text)
    else
        return false
    end
end

local function event(s, ev, cx)
    if ev.ev == "action" then
        if ev.act == "submit" then ask(s, s.draft)
        elseif ev.act == "back" then escape(s)
        elseif ev.act == "hide" and not s.closing and s.phase ~= "lost" then
            deliver(s, {op = "hide"})
        elseif ev.act == "conversations" and s.phase == "idle" then
            s.menu, s.picking, s.attaching, s.previewing = not s.menu, false, false, false
        elseif (ev.act == "new_chat" or ev.act == "end_chat") and s.menu and s.phase == "idle" then
            s.menu = false
            deliver(s, {op = ev.act, ticket = s.modeTicket})
        elseif ev.act == "ask_layout" and not s.closing and s.zoomed ~= nil
            and ev.value == (s.zoomed and "split" or "full") then
            deliver(s, {op = "layout", value = ev.value})
        elseif not s.closing and not s.switching and ev.value == tostring(s.serial) then
            local choice = ev.act and ev.act:match("^mode_(%w+)$")
            local action = ev.act and ev.act:match("^attach_(%w+)$")
            if s.phase == "idle" and s.modeTicket and action then
                s.picking, s.menu = false, false
                if action == "picker" then
                    s.attaching, s.previewing = not s.attaching, false
                elseif action == "preview" and s.attachment and s.attachment.text then
                    s.attaching, s.previewing = false, not s.previewing
                elseif action == "none" or s.attaching and (action == "screen" or action == "selection"
                    or action == "last" and s.canReadLast) then
                    s.attaching, s.previewing, s.switching = false, false, true
                    deliver(s, {op = "attachment", value = action, ticket = s.modeTicket})
                else
                    return
                end
                s.serial, s.hasComposer = s.serial + 1, false
            elseif s.phase == "idle" and s.modeTicket and choice then
                s.attaching, s.previewing, s.menu = false, false, false
                if choice == "picker" then
                    s.picking = not s.picking
                elseif s.picking and available(s, choice) then
                    s.picking = false
                    if choice ~= s.preference then
                        s.switching = true
                        deliver(s, {op = "mode", value = choice, ticket = s.modeTicket})
                    end
                else
                    return
                end
                s.serial = s.serial + 1
                if not s.picking then s.hasComposer = false end
            elseif s.revision then
                if ev.act == "review_script" then endEdit(s, true)
                elseif ev.act == "cancel_edit" then endEdit(s, false) end
            elseif s.phase == "approval" and s.ticket and s.decided ~= s.ticket and pendingCommand(s)
                and (ev.act == "edit_script" or ev.act == "copy_script" or ev.act == "fill_script") then
                local script = pendingCommand(s)
                if ev.act == "edit_script" then
                    s.serial = s.serial + 1
                    s.revision = {draft = script, cursor = units(script), cx = s.cx}
                elseif ev.act == "copy_script" then
                    cx:copy(script)
                    cx:toast("success", t("ui_copied"))
                elseif s.canFill then
                    decide(s, "fill")
                else
                    cx:toast("warning", t("ui_fill_unavailable"))
                end
            elseif ev.act == "approve" or ev.act == "deny" or ev.act == "approve_session" then
                decide(s, ev.act)
            elseif ev.act == "interrupt" and s.phase == "running" and s.canInterrupt and s.ticket
                and not (s.interrupting or s.interruptRequested or s.stopping) then
                s.interruptRequested = true
                deliver(s, {op = "interrupt", ticket = s.ticket})
            elseif (ev.act == "enable_session" or (ev.act == "enable_restricted" and s.allowRestricted))
                and s.phase == "idle" and not (s.auto or s.restricted) and s.allowIdleSession and s.ticket then
                deliver(s, {op = ev.act, ticket = s.ticket})
            elseif ev.act == "revoke_session" and (s.auto or s.restricted) then
                deliver(s, {op = ev.act})
            end
        end
    elseif (ev.id == editorId and s.phase == "idle") or (ev.id == revisionId and s.revision) then
        local field = s.revision or s
        if ev.ev == "focus" then cx:frame({{"focus", ev.id}})
        elseif ev.ev == "send" and not s.revision then ask(s, ev.text)
        elseif ev.ev == "edit" and ev.len == units(field.draft) then
            edit(field, offset(field.draft, ev.from), offset(field.draft, ev.to), ev.text, ev.cursor)
        end
    end
end

local function modeTitle(mode)
    if mode == "local" then return t("ui_local") end
    if mode == "ssh" then return t("ui_ssh") end
    if mode == "terminal" then return t("ui_terminal") end
    return t("chat_only")
end

local function reasonLabel(reason)
    if type(reason) ~= "string" or reason == "" then return nil end
    if reason:sub(1, 7) == "reason_" then return t(reason) end
    return reason
end

local function language(mode)
    return mode == "local" and tern.runtime.os == "windows" and "powershell" or "bash"
end

local function toolRow(row, id)
    local children = {}
    -- Keep the full destination inside the disclosure. Long paths in Tern's
    -- unwrapped title squeeze a command into a single column on split panes.
    local destination = row.target or ""
    if row.inferred then destination = t("ui_inferred_host", {host = destination}) end
    if row.route then destination = row.route .. " · " .. destination end
    if row.production then destination = t("ui_production") .. " · " .. destination end
    if row.dir then destination = destination .. " · " .. row.dir end
    if destination ~= "" then
        table.insert(children, ui.node("text", {wrap = "char", spans = {ui.span(destination, "muted")}}))
    end
    if row.output and row.output ~= "" then
        table.insert(children, ui.node("code", {text = row.output, lang = "text", wrap = true}))
    end
    local title = modeTitle(row.mode)
    if row.edited then title = title .. " · " .. t("ui_edited") end
    if row.filled then title = title .. " · " .. t("ui_filled") end
    return ui.node("tool", {
        key = id, name = "shell", title = title, target = row.command,
        targetKind = "command", command = row.command,
        meta = row.target and #row.target > 0 and #row.target <= 20 and {row.target} or nil, status = row.status,
        exit = type(row.exit) == "number" and row.exit or nil,
        note = row.status == "pending" and t("ui_pending") or nil,
        age = row.status == "running" and 0 or nil, took = row.took,
        -- Tern remembers clicks by key while this initial value stays constant.
        -- A preview would still show output on every update of a folded tool.
        collapsible = row.status == "running" or #children > 0, collapsed = true,
    }, children)
end

local function largeCommand(cmd)
    return #cmd > 200 or cmd:find("\n", 1, true) ~= nil
end

local function transcript(s)
    local items = {}
    for i, row in ipairs(s.rows) do
        local id = row.key or "r" .. i
        if row.kind == "tool" then
            table.insert(items, toolRow(row, id))
            -- Long scripts belong in the scrollable transcript. Keep the
            -- approval buttons visible even on a small split pane.
            if row.status == "pending" and largeCommand(row.command) then
                table.insert(items, ui.node("code", {key = id .. "-preview",
                    text = row.command, lang = language(row.mode), wrap = true}))
            end
        elseif row.kind == "notice" then
            table.insert(items, ui.node("text", {key = id, chatPart = "notice",
                spans = {ui.span(row.text, "muted")}}))
        else
            local user = row.kind == "user"
            local body = user and ui.text(row.text) or ui.node("md", {
                text = row.text, stream = i == #s.rows and s.phase == "working",
            })
            table.insert(items, ui.node("message", {
                key = id, chatPart = user and "prompt" or "reply",
                side = user and "end" or "start", author = user and t("ui_you") or "Ask",
                actions = {{act = "copy", title = t("ui_copy")}},
            }, {body}))
        end
    end
    -- A long preview scrolls with the transcript instead of pushing the
    -- editor offscreen. Never parse terminal output as Markdown.
    if s.phase == "idle" and s.previewing and s.attachment and s.attachment.text and not s.draft:find("^%s*!") then
        table.insert(items, ui.node("code", {key = "attachment", text = s.attachment.text, lang = "text", wrap = true}))
    end
    return ui.col(items)
end

local function button(label, action, primary, keys)
    return ui.button(label, {
        key = action:match("^[%w_]+"),
        size = "sm", keys = keys, variant = primary and "primary" or "quiet",
        actions = {click = action},
    })
end

local function duration(seconds)
    local minutes = math.floor(seconds / 60)
    if minutes >= 60 then
        return string.format("%d:%02d:%02d", math.floor(minutes / 60), minutes % 60, seconds % 60)
    end
    return string.format("%02d:%02d", minutes, seconds % 60)
end

local function picker(s)
    local buttons = {}
    for _, choice in ipairs(choices) do
        table.insert(buttons, ui.button(t(titles[choice]), {
            key = choice, size = "sm", variant = "quiet", on = s.preference == choice,
            disabled = not available(s, choice),
            actions = {click = "mode_" .. choice .. "=" .. s.serial},
        }))
    end
    return ui.node("row", {key = "modes", gap = "xs", wrap = true, responsive = false}, buttons)
end

local sourceLabels = {selection = "ui_attach_selection", screen = "ui_attach_screen",
    last = "ui_attach_last", none = "ui_attach_none"}

local function attachmentRow(s)
    local a = s.attachment
    local function buttonFor(key, label, action, icon)
        return ui.button(label, {key = key, size = "sm", variant = "quiet", icon = icon,
            actions = {click = "attach_" .. action .. "=" .. s.serial}})
    end
    local buttons = {}
    if s.draft:find("^%s*!") then
        table.insert(buttons, ui.badge(t("ui_attach_none"), "muted"))
    elseif s.attaching then
        for _, option in ipairs({"selection", "last", "screen", "none"}) do
            if option ~= "last" or s.canReadLast then
                table.insert(buttons, buttonFor(option, t(sourceLabels[option]), option))
            end
        end
        table.insert(buttons, buttonFor("cancel", t("ui_attach_cancel"), "picker"))

    else
        local label = a and t(sourceLabels[a.kind]) or t("ui_attach_add")
        if a and a.text then
            local count = a.count == 1 and t("ui_attach_line") or t("ui_attach_lines", {count = tostring(a.count)})
            label = label .. " · " .. count
            if a.clipped then label = label .. " · " .. t("ui_attach_clipped") end
        end
        table.insert(buttons, buttonFor("picker", label .. " ▾", "picker", "layers"))
        if a and a.text then
            table.insert(buttons, buttonFor("preview", t(s.previewing and "ui_attach_hide" or "ui_attach_preview"), "preview"))
            table.insert(buttons, buttonFor("remove", t("ui_attach_remove"), "none"))
        end
    end
    return ui.node("row", {key = "attachments", gap = "xs", wrap = true, responsive = false}, buttons)
end

local function dock(s)
    local children, bar = {}, {}
    local idle, lost, running = s.phase == "idle", s.phase == "lost", s.phase == "running"
    if s.phase == "approval" and s.decided ~= s.ticket and s.ticket then
        local cmd = pendingCommand(s)
        if cmd and s.revision then
            table.insert(children, ui.node("editor", {
                key = "revision", text = s.revision.draft, cursor = s.revision.cursor, maxLines = 5,
                placeholder = t("ui_edit_script"), sendable = false,
            }))
            table.insert(bar, ui.node("col", {grow = 1}))
            table.insert(bar, button(t("ui_cancel_edit"), "cancel_edit=" .. s.serial, false, {"esc"}))
            table.insert(bar, button(t("ui_review_script"), "review_script=" .. s.serial, true, {"enter"}))
        elseif cmd then
            if largeCommand(cmd) then
                table.insert(bar, ui.badge(t("ui_run_script"), "warning"))
            else
                table.insert(children, ui.node("code", {key = "pending", text = cmd, lang = language(s.mode), wrap = true}))
            end
            table.insert(children, ui.node("row", {key = "tools", gap = "xs", wrap = true, responsive = false}, {
                button(t("ui_copy"), "copy_script=" .. s.serial),
                button(t("ui_edit_script"), "edit_script=" .. s.serial),
                ui.button(t("ui_fill_script"), {
                    key = "fill_script", size = "sm", variant = "quiet",
                    title = t("ui_fill_help"),
                    disabled = not s.canFill and t("ui_fill_unavailable") or nil,
                    actions = {click = "fill_script=" .. s.serial},
                }),
            }))
            table.insert(bar, ui.node("col", {grow = 1}))
            table.insert(bar, button(t("ui_deny"), "deny=" .. s.serial, false, {"esc"}))
            if s.allowSession then
                table.insert(bar, button(t("ui_allow_session"), "approve_session=" .. s.serial))
            end
            table.insert(bar, button(t("ui_allow_once"), "approve=" .. s.serial, true, {"ctrl", "enter"}))
        end
    end
    if idle then
        if s.modeTicket then table.insert(children, attachmentRow(s)) end
        table.insert(children, ui.node("editor", {
            key = "draft", text = s.draft, cursor = s.cursor, maxLines = 5,
            placeholder = #s.rows == 0 and t("ui_ask") or t("ui_follow_up"),
            sendable = not s.checking and not s.switching,
        }))
    end
    if #bar == 0 then
        if s.checking and idle then
            table.insert(bar, ui.node("spinner", {label = t(s.checking == "busy" and "ui_busy" or "ui_checking")}))
        elseif idle and s.modeTicket then
            table.insert(bar, button(t(titles[s.preference]) .. (s.picking and " ▴" or " ▾"),
                "mode_picker=" .. s.serial))
        elseif lost then
            table.insert(bar, ui.badge(t("ui_stopped"), "warning"))
        elseif not idle then
            local label = t("ui_answering")
            if running then
                local connecting = s.mode == "ssh" and not s.canInterrupt
                local action = s.interrupting and t("ui_sent_interrupt")
                    or s.mode == "terminal" and t("ui_terminal_running")
                    or connecting and t("ui_connecting")
                    or t("ui_running")
                label = t("ui_elapsed", {action = action, duration = duration(s.elapsed or 0)})
            end
            if s.stopping then label = t("ui_stopping") end
            table.insert(bar, ui.node("spinner", {style = "starburst", label = label}))
        end
        if (s.auto or s.restricted) and not lost then
            table.insert(bar, ui.badge(t(s.restricted and "ui_limited_active" or "ui_auto"), "warning"))
        end
        table.insert(bar, ui.node("col", {grow = 1}))
        if (s.auto or s.restricted) and not lost then
            table.insert(bar, button(t("ui_revoke"), "revoke_session=" .. s.serial))
        elseif idle and s.ticket and s.allowIdleSession then
            if s.allowRestricted then
                table.insert(bar, ui.button(t("ui_limited"), {key = "enable_restricted", size = "sm",
                    variant = "quiet", title = t("ui_limited_hint"),
                    actions = {click = "enable_restricted=" .. s.serial}}))
            end
            table.insert(bar, button(t("ui_allow_session"), "enable_session=" .. s.serial))
        end
        if running and s.canInterrupt and s.ticket and not s.interrupting and not s.stopping then
            table.insert(bar, button(t("ui_interrupt"), "interrupt=" .. s.serial))
        end
        if idle and s.modeTicket then
            table.insert(bar, ui.button("", {key = "conversations", size = "sm", variant = "quiet",
                icon = "more", title = t("ui_conversations"), actions = {click = "conversations"}}))
        end
        local back = idle and t("ui_hide") or lost and t("ui_return") or (running and t("ui_stop_waiting") or t("ui_stop"))
        table.insert(bar, button(back, "back", false, {"esc"}))
        if idle and not s.checking then table.insert(bar, button(t("ui_send"), "submit", true, {"enter"})) end
    end
    if not lost and not (idle and s.checking) then
        -- Keep the destination and reason visible through approval and execution.
        -- Let long hostnames and paths wrap independently of the action buttons.
        local style = s.phase == "approval" and "strong warning" or "strong accent"
        local spans = {}
        if s.production then table.insert(spans, ui.span(t("ui_production") .. " · ", "strong warning")) end
        if s.route then table.insert(spans, ui.span(t("ui_profile_route") .. " → " .. s.route .. " · ", "strong")) end
        table.insert(spans, ui.span(modeTitle(s.mode), style))
        if s.target ~= "" then
            local host = s.inferred and t("ui_inferred_host", {host = s.target}) or s.target
            if s.probed then
                local label = t("ui_probed_host", {host = s.probed})
                host = s.target == s.probed and label or s.target .. " · " .. label
            end
            table.insert(spans, ui.span(" · " .. host, s.inferred and "strong warning" or "strong"))
        end
        local reasonText = reasonLabel(s.reason)
        if reasonText then table.insert(spans, ui.span(" · " .. reasonText, "muted")) end
        if s.context then table.insert(spans, ui.span(" · " .. context.label(s.context, t), "muted")) end
        table.insert(children, ui.node("text", {key = "context", wrap = "char", spans = spans}))
        if s.mode == "terminal" and (s.phase == "approval" or running) then
            local guidance = t(running and "ui_terminal_running_hint" or "ui_terminal_confirm")
            table.insert(children, ui.node("text", {key = "foreground", wrap = "char",
                spans = {ui.span(guidance, "strong warning")}}))
        end
        if idle and s.modeTicket and s.picking then table.insert(children, picker(s)) end
    end
    if idle and s.menu and s.modeTicket then
        table.insert(children, ui.node("row", {key = "chats", gap = "xs", wrap = true}, {
            button(t("ui_new_chat"), "new_chat"), button(t("ui_end_chat"), "end_chat"),
        }))
    end
    if not idle and not lost and not s.stopping
        and not (running and s.mode == "terminal" and not s.canInterrupt and not s.interrupting) then
        table.insert(bar, 1, button(t("ui_hide"), "hide"))
    end
    if s.zoomed ~= nil then
        table.insert(bar, 1, ui.button(t(s.zoomed and "ui_split" or "ui_fullscreen"), {
            key = "layout", size = "sm", variant = "quiet", icon = s.zoomed and "columns" or "expand",
            actions = {click = s.zoomed and "ask_layout=split" or "ask_layout=full"},
        }))
    end
    table.insert(children, ui.node("row", {key = "bar", gap = "sm", align = "center", wrap = true,
        composerPart = "bar", responsive = false, hostChips = {}}, bar))
    return ui.col({ui.node("col", {key = "composer", composerPart = "composer", gap = "xs",
        foldUnfocused = false, ask = s.phase == "approval"}, children)})
end

tern.block.define("chat", {
    mode = "inline", chat = true, font = "sans", features = {"edit","send"},
    init = function(cx, args)
        local s = {token = args[1], cx = cx, rows = {}, phase = "idle", mode = "chat", target = "",
            preference = "auto", options = {}, queue = {}, draft = "", cursor = 0, serial = 0, auto = false}
        if s.token then blocks[s.token] = s end
        expectPoll(s)
        return s
    end,
    view = function(s)
        -- Focus from view so the editor exists before the raw focus frame.
        if s.revision and not s.revision.focused then
            s.cx:frame({{"focus", revisionId}})
            s.revision.focused = true
        elseif s.phase == "idle" and not s.hasComposer then s.cx:frame({{"focus", editorId}}) end
        s.hasComposer = s.phase == "idle"
        return {main = transcript(s), dock = dock(s)}
    end,
    event = event,
    key = key,
    unmount = function(s)
        s.closed = true
        if s.watch then s.watch:cancel() end
        if s.fallback then s.fallback:cancel() end
        if s.token and blocks[s.token] == s then blocks[s.token] = nil end
        if s.waiting then deliver(s, {op = "close"}) end
    end,
})

tern.on("message", function(ev)
    local d = ev.data
    local s = blocks[d.token]
    if not s then return {ok = false} end
    if d.op == "view" then
        local mode = (d.mode == "local" or d.mode == "ssh" or d.mode == "terminal") and d.mode or "chat"
        local target = d.target or ""
        local preference = titles[d.preference] and d.preference or "auto"
        local allowSession = mode ~= "chat" and not d.production
        local allowRestricted = allowSession and mode ~= "terminal" and d.allowRestricted == true
        local allowIdleSession = allowSession and (mode ~= "terminal" or d.allowIdleSession == true)
        local options = d.options or {}
        local ticket = mode ~= "chat" and d.ticket or nil
        local auto = allowSession and d.auto == true
        local restricted = allowRestricted and not auto and d.restricted == true
        local canInterrupt = d.canInterrupt == true
        if ticket ~= s.ticket or auto ~= s.auto or canInterrupt ~= s.canInterrupt
            or d.interrupting ~= s.interrupting or mode ~= s.mode or target ~= s.target
            or d.phase ~= s.phase or d.modeTicket ~= s.modeTicket or preference ~= s.preference
            or d.reason ~= s.reason or allowSession ~= s.allowSession
            or allowIdleSession ~= s.allowIdleSession
            or allowRestricted ~= s.allowRestricted or restricted ~= s.restricted
            or not s.options or options.background ~= s.options.background
            or options.terminal ~= s.options.terminal then
            s.serial = s.serial + 1
            s.picking = false
        end
        s.preference, s.options, s.modeTicket, s.reason = preference, options, d.modeTicket, d.reason
        s.allowSession, s.allowIdleSession, s.switching = allowSession, allowIdleSession, false
        if s.reset ~= d.reset then
            s.draft, s.cursor, s.hasComposer, s.reset = "", 0, false, d.reset
        end
        if d.phase ~= "idle" or not d.modeTicket then s.menu = false end
        s.checking = d.checking
        if d.phase ~= "idle" or not d.modeTicket or d.attachRev ~= s.attachRev then
            s.attaching, s.previewing = false, false
            if d.attachRev ~= s.attachRev then s.serial = s.serial + 1 end
        end
        s.attachment, s.canReadLast, s.attachRev = d.attachment, d.canReadLast, d.attachRev
        if ticket ~= s.ticket or d.phase ~= "approval" or mode ~= s.mode or target ~= s.target then
            s.revision = nil
        end
        s.canFill = d.canFill == true
        s.zoomed = d.zoomed
        s.elapsed, s.canInterrupt, s.interrupting = d.elapsed, canInterrupt, d.interrupting
        s.interruptRequested = nil
        s.auto, s.restricted, s.allowRestricted = auto, restricted, allowRestricted
        s.context = d.context
        s.rows, s.phase, s.mode, s.target = d.rows, d.phase, mode, target
        s.route, s.production, s.probed, s.inferred = d.route, d.production, d.probed, d.inferred
        s.ticket = ticket
        if s.phase == "idle" or s.phase == "lost" then s.stopping = nil end
        s.cx:render()
        return {ok = true}
    end
    if d.op == "input" then
        if s.waiting then deliver(s, {op = "ping"}) end
        if s.watch then s.watch:cancel(); s.watch = nil end
        if #s.queue > 0 then
            expectPoll(s)
            return table.remove(s.queue, 1)
        end
        local waiting = {event = ev}
        s.waiting = waiting
        waiting.timer = tern.timer(20000, function()
            if s.waiting == waiting then deliver(s, {op = "ping"}) end
        end)
        return nil
    end
    return {ok = false}
end)
