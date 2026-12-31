-- Only the UI lives here. The window owns command execution and the model.
local tern = require("tern")
local ui = tern.ui
local t = require("./i18n")
local context = require("./context")
local remote = require("./remote")
local journalUI = require("./journalui")
local watchUI = require("./watchui")
local blocks = {}
local sourceui = require("./sourceui")
local panes = require("./panes")
local completion = require("./completion")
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

local follow = require("./followqueue")(ui,t,panes,remote,deliver,units)
local composing = follow.composing

local function ask(s, text)
    if completion.localCommand(s,text,deliver) then return end
    if composing(s) then return follow.add(s,text) end
    if s.checking or s.closing or s.switching or s.phase ~= "idle" or not text:find("%S") then return false end
    s.followToken,s.pinNext=nil,nil
    s.picking, s.attaching, s.previewing, s.perms = false, false, false, nil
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
    deliver(s, {op = op, ticket = s.ticket, text = text, shareEdit = s.shareEdit == true})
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
        -- The hide button parks this block without unmounting it. Do not
        -- restore a permissions menu or accept an old grant after reopening.
        s.menu, s.picking, s.attaching, s.previewing, s.perms = false, false, false, false, nil
        s.serial = s.serial + 1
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

local function documentEvent(s,action,value)
    s.switching,s.attaching,s.perms=true,false,nil
    deliver(s,{op="document",ticket=s.modeTicket,rev=s.attachRev or 0,action=action,value=value})
end

-- Pasted terminal text must not become an executable slash command.
local function foldPaste(s,text,paste)
    if not text or s.journal then return false end
    local large=remote.largeText(text)
    local uri=paste and text:match("^file:///")
    local path=paste and not text:find("^/[%w_]+%s") and text:match("^/[^\n]+%.[%w_]+$")
    if not large and not (s.draft=="" and (uri or path)) then return false end
    if not s.modeTicket or s.phase~="idle" or s.switching or s.sourceReview then
        s.cx:toast("warning",t("ui_wait_file"))
    elseif #text>262144 then
        s.cx:toast("warning",t("ui_file_error"))
    elseif large then
        documentEvent(s,"paste",text)
    else
        if uri then
            text=text:sub(8):gsub("%%(%x%x)",function(hex) return string.char(tonumber(hex,16)) end)
        end
        if not utf8.len(text) or text:find("%c") then s.cx:toast("warning",t("ui_file_error"))
        else documentEvent(s,"file",text) end
    end
    return true
end

local function key(s, k)
    if completion.key(s,k,deliver,units) then return end
    if k.name=="f" and (k.meta or k.ctrl) and not (k.alt or k.shift or s.journal or s.switching)
        and s.phase=="idle" and s.modeTicket then
        return journalUI.action(s,"current",deliver)
    end
    if s.showQueue and k.name=="escape" then
        s.showQueue=false
        return
    end
    if s.targetOpen and k.name=="escape" then
        s.targetOpen,s.hasComposer=nil,false
        return
    end
    if s.journal then
        if s.switching then return end
        if k.name == "escape" then
            if s.journal.live and s.journalSearch.retry then s.journalSearch.retry=nil; return end
            local action = s.confirmHistory and "cancel" or s.journal.book and "templates" or s.journal.selected and "list" or "back"
            return journalUI.action(s, action, deliver)
        end
        if s.journal.returning or s.journal.handoff or s.confirmHistory or s.journal.selected or (s.journal.templates and not s.journal.editing) then return false end
        if k.name == "enter" and not (s.journal.editing and k.shift) then
            return journalUI.find(s, deliver, s.journalSearch.draft)
        end
    end
    if s.confirmWatch and k.name == "escape" then
        s.confirmWatch, s.hasComposer, s.serial = false, false, s.serial + 1
        return
    end
    if s.menu and k.name == "escape" then s.menu = false; s.hasComposer = false; return end
    if s.sourceReview and k.name == "escape" then
        deliver(s, {op="attachment", value="srccancel", ticket=s.modeTicket, rev=s.attachRev or 0})
        return
    end
    if (s.attaching or s.previewing) and k.name == "escape" then
        s.perms = nil
        s.attaching, s.previewing, s.hasComposer = false, false, false
        s.serial = s.serial + 1
        return
    end
    if k.name=="escape" and s.monitor and s.monitor.proposal and s.modeTicket and not s.switching and not s.picking then
        s.switching, s.hasComposer = true,false
        deliver(s,{op="watch",value="dismiss",ticket=s.modeTicket})
        return
    end
    if k.name == "escape" and s.monitor and s.monitor.config and not s.watchFolded
        and s.modeTicket and not s.switching and not s.picking then
        s.switching, s.hasComposer = true, false
        deliver(s, {op="watch", value="rules", ticket=s.modeTicket})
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
    if s.phase ~= "idle" and not s.revision and not composing(s) then return false end
    if k.name=="paste" and not s.revision and foldPaste(s,k.text,true) then return end
    s = s.journalSearch or s.revision or s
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
    completion.changed(s,deliver,units)
end

local function event(s, ev, cx)
    if completion.click(s,ev,deliver,units) then return end
    local h = ev.ev == "action" and ev.act and ev.act:match("^history_([%w_]+)$")
    if h then
        if s.phase == "idle" and not s.switching and not s.closing and s.modeTicket
            and ev.value == tostring(s.serial) then journalUI.action(s, h, deliver) end
        return
    elseif s.journal then
        if ev.id == journalUI.editor and not s.journal.selected and not s.confirmHistory then
            local field = s.journalSearch
            if ev.ev == "focus" then cx:frame({{"focus", ev.id}})
            elseif ev.ev == "send" then journalUI.find(s, deliver, ev.text)
            elseif ev.ev == "edit" and ev.len == units(field.draft) then
                edit(field, offset(field.draft, ev.from), offset(field.draft, ev.to), ev.text, ev.cursor)
            end
        end
        return
    end
    if ev.ev == "action" then
        if follow.action(s,ev) then return end
        if ev.act and ev.act:match("^target_") then
            if s.phase~="idle" or s.switching or not s.modeTicket or ev.value~=tostring(s.serial) then return end
            local action=ev.act:sub(8)
            if action=="open" then
                s.targetOpen=not s.targetOpen
                s.menu,s.picking,s.attaching,s.previewing,s.perms=false,false,false,false,nil
            elseif s.targetOpen then
                s.targetOpen=nil
                if action=="share" then s.attaching,s.perms=true,true
                elseif action=="mode" then s.picking=true
                elseif action=="release" or action=="pause" then
                    s.switching=true
                    deliver(s,{op="target",action=action,ticket=s.modeTicket,rev=s.attachRev or 0})
                end
            end
            s.serial,s.hasComposer=s.serial+1,false
            return
        end
        s.targetOpen=nil
        if ev.act and ev.act:match("^failure_") and s.failure and s.failure.id == ev.value
            and s.phase == "idle" and not s.switching and not s.draft:find("^%s*!") then
            s.switching = true
            deliver(s, {op="diagnose", choice=ev.act:sub(9), id=ev.value, ticket=s.modeTicket})
        elseif ev.act=="retry_progress" and s.phase=="idle" and not s.switching and s.draft=="" then
            for _,row in ipairs(s.rows) do
                if row.key==ev.value and row.retryProgress then
                    s.draft,s.cursor,s.hasComposer=row.retryProgress,units(row.retryProgress),false
                    return
                end
            end
        elseif ev.act == "close_evidence" and s.openEvidence==ev.value then
            s.openEvidence, s.hasComposer = nil, false
        elseif ev.act == "evidence" then
            if s.openEvidence == ev.value then s.openEvidence=nil else s.openEvidence=ev.value end
        elseif ev.act == "receipt" then
            if s.openReceipt == ev.value then s.openReceipt = nil else s.openReceipt = ev.value end
        elseif ev.act and ev.act:match("^doc_") and ev.value==tostring(s.serial)
            and s.phase=="idle" and s.modeTicket and not s.switching then
            if ev.act=="doc_diff" then documentEvent(s,"diff")
            elseif ev.act:match("^doc_remove[12]$") then documentEvent(s,"drop",ev.act:sub(-1))
            elseif ev.act=="doc_range" then
                cx:toast("info",t("ui_file_range_help"))
                if s.draft=="" then s.draft,s.cursor,s.hasComposer="/range 1 ",9,false end
            end
        elseif ev.act=="progress" and composing(s) and s.ticket and s.ticket==ev.value and not s.progressPending then
            if remote.largeText(s.draft) then return cx:toast("warning",t("ui_wait_file")) end
            deliver(s,{op="progress",text=s.draft,ticket=s.ticket,turn=s.followToken})
            s.draft,s.cursor="",0
        elseif ev.act == "submit" then ask(s, s.draft)
        elseif ev.act == "back" then escape(s)
        elseif ev.act == "hide" and not s.closing and s.phase ~= "lost" then
            deliver(s, {op = "hide"})
        elseif ev.act == "conversations" and s.phase == "idle" then
            s.perms=nil
            s.confirmWatch = false
            s.menu, s.picking, s.attaching, s.previewing = not s.menu, false, false, false
        elseif (ev.act == "new_chat" or ev.act == "end_chat") and s.menu and s.phase == "idle" then
            s.menu = false
            deliver(s, {op = ev.act, ticket = s.modeTicket})
        elseif ev.act == "ask_layout" and not s.closing and s.zoomed ~= nil
            and ev.value == (s.zoomed and "split" or "full") then
            deliver(s, {op = "layout", value = ev.value})
        elseif not s.closing and not s.switching and ev.value == tostring(s.serial) then
            local actionWatch = ev.act and ev.act:match("^watch_(%w+)$")
            if actionWatch and s.phase == "idle" and s.modeTicket then
                if actionWatch ~= "start" and not s.monitor then return end
                if actionWatch == "close" or actionWatch == "cancel" or actionWatch == "fold" then
                    s.attaching, s.picking, s.menu = false, false, false
                    if actionWatch == "fold" then
                        s.watchFolded = not s.watchFolded
                        if not s.watchFolded then s.previewing = false end
                    end
                    s.confirmWatch, s.hasComposer, s.serial = actionWatch == "close", false, s.serial + 1
                    return
                end
                if actionWatch == "clear" and not s.confirmWatch then return end
                if s.previewing and s.monitor and ((actionWatch == "show" and s.monitor.expanded and not s.monitor.summary)
                    or (actionWatch == "summary" and s.monitor.summary)) then
                    s.previewing, s.hasComposer, s.serial = false, false, s.serial + 1
                    return
                end
                s.confirmWatch = false
                s.menu, s.picking, s.attaching, s.previewing = false,false,false,false
                if actionWatch=="rev" and s.monitor.proposal then
                    if s.draft~="" then return cx:toast("warning",t("ui_watch_draft")) end
                    s.draft="/watch propose "..s.monitor.proposal
                    s.cursor,s.hasComposer=units(s.draft),false
                    return
                end
                if actionWatch=="text" or actionWatch=="streak" then
                    if s.draft~="" then return cx:toast("warning",t("ui_watch_draft")) end
                    s.draft=actionWatch=="text" and "/watch alert text " or "/watch alert streak 5 "
                    s.cursor, s.hasComposer=units(s.draft),false
                    return
                end
                s.switching = true
                deliver(s, {op="watch", value=actionWatch, ticket=s.modeTicket})
                s.serial, s.hasComposer = s.serial + 1, false
                return
            end
            s.confirmWatch = false
            local choice = ev.act and ev.act:match("^mode_(%w+)$")
            local action = ev.act and ev.act:match("^attach_(%w+)$")
            if s.phase == "idle" and s.modeTicket and action then
                s.picking, s.menu = false, false
                if action=="file" and s.attaching then
                    s.attaching,s.previewing=false,false
                    cx:toast("info",t("ui_file_help"))
                    if s.draft=="" then s.draft,s.cursor="/file ",6 end
                elseif action=="permissions" and s.attaching then
                    s.perms = not s.perms
                elseif s.attaching and s.perms and action:sub(1,4)=="perm" then
                    s.switching = true
                    deliver(s,{op="attachment",value=action,ticket=s.modeTicket,rev=s.attachRev or 0})
                elseif action:sub(1,3) == "src" then
                    s.attaching, s.previewing, s.switching = false, false, true
                    deliver(s, {op="attachment",value=action,ticket=s.modeTicket,rev=s.attachRev or 0})
                elseif action == "picker" then
                    s.perms = nil
                    s.attaching, s.previewing = not s.attaching, false
                elseif action == "preview" and s.attachment and s.attachment.kind == "live" and not s.previewing then
                    s.switching = true
                    deliver(s, {op = "attachment", value = "preview", ticket = s.modeTicket})
                elseif action == "preview" and s.attachment and s.attachment.text then
                    s.attaching, s.previewing = false, not s.previewing
                elseif action == "none" or action == "off" or action == "live"
                    or s.attaching and (action == "screen" or action == "selection"
                    or action == "last" and s.canReadLast) then
                    if action=="none" then s.perms=nil end
                    s.attaching, s.previewing, s.switching = false, false, true
                    deliver(s, {op = "attachment", value = action, ticket = s.modeTicket})
                else
                    return
                end
                s.serial, s.hasComposer = s.serial + 1, false
            elseif s.phase == "idle" and s.modeTicket and choice then
                s.attaching, s.previewing, s.menu, s.perms = false, false, false, nil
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
            elseif ev.act=="share_edit" and s.editPreview and s.phase=="approval" and s.ticket then
                s.shareEdit, s.serial = not s.shareEdit, s.serial + 1
            elseif ev.act == "approve" or ev.act == "deny" or ev.act == "approve_session" then
                decide(s, ev.act)
            elseif ev.act == "interrupt" and s.phase == "running" and s.canInterrupt and s.ticket
                and not (s.interrupting or s.interruptRequested or s.stopping) then
                s.interruptRequested = true
                deliver(s, {op = "interrupt", ticket = s.ticket})
            elseif (ev.act == "enable_session" or (ev.act == "enable_restricted" and s.allowRestricted))
                and s.phase == "idle" and s.picking and s.modeTicket
                and not (s.auto or s.restricted) and s.allowIdleSession and s.ticket then
                s.picking, s.hasComposer, s.serial = false, false, s.serial + 1
                deliver(s, {op = ev.act, ticket = s.ticket})
            elseif ev.act == "revoke_session" and (s.auto or s.restricted) then
                deliver(s, {op = ev.act})
            end
        end
    elseif (ev.id == editorId and (s.phase == "idle" or composing(s))) or (ev.id == revisionId and s.revision) then
        local field = s.revision or s
        if ev.ev == "focus" then cx:frame({{"focus", ev.id}})
        elseif ev.ev == "send" and not s.revision then
            if ev.text~=s.draft and remote.largeText(ev.text) and foldPaste(s,ev.text,false) then return end
            ask(s, ev.text)
        elseif ev.ev == "edit" and ev.len == units(field.draft) then
            if field==s and foldPaste(s,ev.text,#ev.text>1) then return end
            edit(field, offset(field.draft, ev.from), offset(field.draft, ev.to), ev.text, ev.cursor)
            if field==s then completion.changed(s,deliver,units) end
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

local function receiptRow(s, items, id, r)
    local parts = {r.at}
    if r.private then table.insert(parts, t("ui_receipt_private"))
    elseif not r.count then table.insert(parts, t("ui_receipt_empty"))
    else
        local labels = {replay="ui_history_snapshot",blocks="ui_blocks",files="ui_files",selection="ui_attach_selection", screen="ui_attach_screen", last="ui_attach_last", scroll="ui_sources_scroll", watch="ui_watch_sample", panes="ui_sources_panes"}
        table.insert(parts, labels[r.kind] and t(labels[r.kind]) or t("ui_receipt_detail"))
        table.insert(parts, t("ui_attach_lines", {count=tostring(r.count)}))
        if r.hidden > 0 then table.insert(parts, t("ui_receipt_hidden", {count=tostring(r.hidden)})) end
        if r.clipped then table.insert(parts, t("ui_attach_clipped")) end
        if r.same then table.insert(parts, t("ui_receipt_same"))
        elseif r.added then table.insert(parts, t("ui_receipt_new", {count=tostring(r.added)})) end
        if r.expired then table.insert(parts, t("ui_receipt_expired")) end
    end
    if r.historyTurns then table.insert(parts, t("ui_history_attached", {n=tostring(r.historyTurns)})) end
    local full = s.openReceipt == id
    table.insert(items, ui.button((full and "▾ " or "▸ ") .. table.concat(parts, " · "), {
        key = "receipt" .. id, size="sm", variant="quiet", actions={click="receipt=" .. id},
    }))
    if full then
        local details = {r.source, modeTitle(r.mode)}
        if r.target and r.target ~= "" then table.insert(details, t("ui_receipt_target") .. " " .. r.target) end
        if r.dir then table.insert(details, t("ui_receipt_dir") .. " " .. r.dir) end
        table.insert(items, ui.node("text", {key=id .. "-info", wrap="char",
            spans={ui.span(t("ui_receipt_detail") .. " · " .. table.concat(details, " · "), "muted")}}))
        if r.text then table.insert(items, ui.node("code", {key=id .. "-snapshot", text=r.text, lang="text", wrap=true})) end
    end
end

local function transcript(s)
    local items, question = {}, nil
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
            if row.retryProgress then
                table.insert(items,ui.node("message",{key=id,chatPart="reply",side="start",author=t("ui_progress")}, {ui.text(row.text)}))
            else
                table.insert(items, ui.node("text", {key = id, chatPart = "notice",
                    spans = {ui.span(row.text, "muted")}}))
            end
            if row.retryProgress and s.phase=="idle" and s.draft=="" then
                table.insert(items,ui.button(t("ui_progress_retry"),{key="resume"..id,size="sm",variant="quiet",
                    actions={click="retry_progress="..id}}))
            end
        else
            local user = row.kind == "user"
            local body = user and ui.text(row.text) or ui.node("md", {
                text = row.text, stream = i == #s.rows and s.phase == "working",
            })
            local actions = {{act="copy",title=t("ui_copy")}}
            if s.modeTicket and s.phase=="idle" then
                table.insert(actions, {act="history_current_" .. i .. "=" .. s.serial,title=t("ui_history_fork")})
            end
            table.insert(items, ui.node("message", {
                key = id, chatPart = user and "prompt" or "reply",
                side = user and "end" or "start", author = user and t("ui_you") or "Ask",
                actions = actions,
            }, {body}))
            if user then
                question=row
                if row.receipt then receiptRow(s, items, id, row.receipt) end
            elseif question and row.kind=="text" and (i<#s.rows or s.phase=="idle")
                and (not s.rows[i+1] or s.rows[i+1].kind~="tool") then
                sourceui.citations(ui,items,s,question.key,question.receipt,row.text)
                question=nil
            end
        end
    end
    if s.phase == "idle" and s.sourceReview and not s.draft:find("^%s*!") then
        sourceui.transcript(ui, items, s.sourceReview)
    end
    follow.panel(s,items)
    -- A long preview scrolls with the transcript instead of pushing the
    -- editor offscreen. Never parse terminal output as Markdown.
    if s.phase == "idle" and s.previewing and s.attachment and s.attachment.text and not s.draft:find("^%s*!") then
        if s.attachment.kind=="files" then
            local docs=s.attachment.names
            local function op(key,label)
                return ui.button(label,{key=key,size="sm",variant="quiet",actions={click=key.."="..s.serial}})
            end
            for i,label in ipairs(docs) do
                table.insert(items,ui.node("row",{key="file"..i,gap="xs",wrap=true},{
                    ui.text(label),op("doc_remove"..i,t("ui_attach_remove")),
                }))
            end
            local actions={op("doc_range",t("ui_file_range"))}
            if #docs==2 then table.insert(actions,op("doc_diff",t(s.attachment.compare and "ui_file_both" or "ui_file_diff"))) end
            table.insert(items,ui.node("row",{key="documents",gap="xs",wrap=true},actions))
        end
        if s.attachment.kind == "live" then
            table.insert(items, ui.node("text", {key = "refresh", spans = {ui.span(t("ui_live_refresh"), "muted")}}))
        end
        table.insert(items, ui.node("code", {key = "attachment", text = s.attachment.text, lang = "text", wrap = true}))
    end
    watchUI.transcript(s, items)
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

local function grants(s)
    local actions = {ui.badge(t("ui_review_each"), "muted")}
    if s.allowRestricted then
        table.insert(actions, ui.button(t("ui_limited"), {key = "enable_restricted", size = "sm",
            variant = "quiet", title = t("ui_limited_hint"),
            actions = {click = "enable_restricted=" .. s.serial}}))
    end
    table.insert(actions, button(t("ui_allow_session"), "enable_session=" .. s.serial))
    return ui.node("row", {key = "grants", gap = "sm", align = "center", wrap = true, responsive = false}, actions)
end

local function localDirectory(s)
    if s.mode == "local" and s.reason == "reason_local" and s.context and not s.context.manual then
        return s.context.dir
    end
end

local function shortDirectory(dir)
    if not utf8.offset(dir, 25) then return dir end
    local separator, leaf = dir:match("([/\\])([^/\\]+)[/\\]*$")
    if not leaf then return dir end
    local tail = utf8.offset(leaf, -18)
    if tail and tail > 1 then leaf = "…" .. leaf:sub(tail) end
    return "…" .. separator .. leaf
end

-- Leave room for the question. Expanding the mode picker always restores
-- the full directory and routing details before offering automatic grants.
local function compactStatus(s, evidence)
    if s.phase ~= "idle" or not s.modeTicket or s.attaching or evidence or s.separateSource
        or s.production or s.route or s.probed or s.journalAuto or (s.privacy and s.privacy.noExecution) then return end
    local spans, title = {}, nil
    if s.readOnly then
        if s.target ~= "" then table.insert(spans, ui.span(s.target .. " · ", "muted")) end
        table.insert(spans, ui.span(t("ui_watch_readonly"), "accent"))
        title = t(s.sourceBusy and "ui_busy" or "ui_readonly")
    elseif localDirectory(s) and not (s.picking or s.auto or s.restricted) then
        local dir = shortDirectory(s.context.dir)
        table.insert(spans, ui.span(modeTitle(s.mode), "accent"))
        table.insert(spans, ui.span(" · " .. t("ui_short_dir", {dir = dir}), "muted"))
        title = s.target .. " · " .. context.label(s.context, t)
    else
        return
    end
    return ui.node("text", {key="context", wrap="char", spans=spans, title=title,
        actions={click="target_open="..s.serial}})
end

local sourceLabels = {replay="ui_history_snapshot",blocks="ui_blocks",files="ui_files",watch = "ui_watch_sample", live = "ui_live", off = "ui_live_off", selection = "ui_attach_selection", screen = "ui_attach_screen",
    last = "ui_attach_last", none = "ui_attach_none", scroll = "ui_sources_scroll", panes = "ui_sources_panes"}

local function attachmentRow(s, inlineStatus)
    local a = s.attachment
    local function buttonFor(key, label, action, icon, title, on)
        return ui.button(label, {key = key, size = "sm", variant = "quiet", icon = icon,
            title = title, on = on,
            actions = {click = "attach_" .. action .. "=" .. s.serial}})
    end
    local buttons = {}
    local function add(key,label,action)
        table.insert(buttons,buttonFor(key,label,action))
    end
    if s.draft:find("^%s*!") then
        table.insert(buttons, ui.badge(t("ui_attach_none"), "muted"))
    elseif s.sourceReview then
        sourceui.buttons(s.sourceReview,add)
    elseif s.attaching and s.perms then
        local p=s.privacy or {}
        local function toggle(id,key,on,action)
            add(id,t(key) .. " · " .. t(on and "ui_perm_on" or "ui_perm_off"),action or id)
        end
        toggle("perscreen","ui_perm_screen",not p.off,p.off and "live" or "off")
        if not p.off then
            toggle("permsel","ui_perm_selection",not p.noSelection)
            toggle("permdir","ui_perm_directory",not p.noDirectory)
        end
        toggle("permexec","ui_perm_exec",not p.noExecution)
        if p.autoWatch then add("permwatch",t("ui_perm_cancel"),"permwatch")
        else table.insert(buttons,ui.badge(t("ui_perm_watch"),"muted")) end
        add("none",t("ui_attach_none"),"none")
        table.insert(buttons,ui.node("text",{wrap="char",spans={ui.span(t("ui_perm_review"),"muted")}}))
        add("back",t("ui_attach_cancel"),"permissions")
    elseif s.attaching then
        -- One screen action per state. Less frequent controls stay inside
        -- the permissions view instead of competing with attachment sources.
        for _, option in ipairs({"selection", "last", "screen"}) do
            if option ~= "last" or s.canReadLast then
                local label = option == "screen" and t("ui_snapshot") or t(sourceLabels[option])
                table.insert(buttons, buttonFor(option, label, option))
            end
        end
        if a and a.kind ~= "off" then sourceui.options(add,s.canReadLast) end
        add("file",t("ui_file_add"),"file")
        table.insert(buttons,ui.node("col",{grow=1}))
        if s.privacy and s.privacy.off then add("live",t("ui_live_on"),"live")
        else add("off",t("ui_live_disable"),"off") end
        if a and a.kind~="live" and a.kind~="off" and not (s.privacy and s.privacy.off) then
            add("live",t("ui_live_on"),"live")
        end
        add("permissions",t("ui_perm_title"),"permissions")
        table.insert(buttons, buttonFor("cancel", t("ui_attach_cancel"), "picker"))

    else
        local label = a and t(sourceLabels[a.kind]) or t("ui_attach_add")
        if a and a.kind ~= "live" and a.text then
            local count = watchUI.lineCount(a.count)
            label = label .. " · " .. count
            if a.clipped then label = label .. " · " .. t("ui_attach_clipped") end
        end
        local live = a and a.kind == "live"
        table.insert(buttons, buttonFor("picker", label .. " ▾", "picker", "layers",
            live and t("ui_live_hint") or t("ui_attach_add"), live))
        if a and (a.kind == "live" or a.text) then
            local preview = t(s.previewing and "ui_attach_hide" or "ui_attach_preview")
            table.insert(buttons, buttonFor("preview", live and "" or preview, "preview", "eye", preview, s.previewing))
            if a.kind == "panes" and a.tags then
                for i,tag in ipairs(a.tags) do
                    add("pane"..i,"@"..tag.label.." ×","srcdrop"..tag.id)
                end
            elseif not live then
                table.insert(buttons, buttonFor("remove", t("ui_attach_remove"), "none"))
            end
        elseif a and a.kind == "off" then
            table.insert(buttons, buttonFor("enable", t("ui_live_on"), "live"))
        end
    end
    if not s.monitor and not s.attaching and not s.sourceReview and not s.separateSource
        and (not a or not a.text or a.kind == "live") then
        if not inlineStatus then table.insert(buttons, ui.node("col", {grow=1})) end
        table.insert(buttons, watchUI.start(s, inlineStatus and (s.cx.cols or 100) < 68))
    end
    if inlineStatus then
        table.insert(buttons, ui.node("col", {grow=1}))
        table.insert(buttons, inlineStatus)
    end
    return ui.node("row", {key = "attachments", gap = "sm", align = "center", wrap = true, responsive = false}, buttons)
end

local function targetPanel(s, evidence)
    local p, a = s.privacy or {}, s.attachment or {}
    local disabled=s.mode=="chat" or s.readOnly or p.noExecution or evidence
    local share=s.draft:find("^%s*!") and t("ui_attach_none") or t(sourceLabels[a.kind] or "ui_live_off")
    local grant=disabled and t("ui_watch_readonly") or s.auto and t("ui_auto")
        or s.restricted and t("ui_limited_active") or t("ui_review_each")
    local dest=s.target~="" and s.target or modeTitle(s.mode)
    local function field(label, detail)
        return ui.node("text",{wrap="char",spans={ui.span(t(label).."    ","muted"),ui.span(detail,"strong")}})
    end
    local actions={button(t("ui_perm_title"),"target_share="..s.serial)}
    if not s.sourceBusy then table.insert(actions,button(t("ui_target_mode"),"target_mode="..s.serial)) end
    if s.manualBound then table.insert(actions,button(t("ui_target_release"),"target_release="..s.serial)) end
    if not p.off or not p.noExecution or a.text then
        table.insert(actions,button(t("ui_target_pause"),"target_pause="..s.serial))
    end
    return ui.node("col",{key="target",gap="xs"},{
        field("ui_target_share",share..((a.kind=="live" or a.kind=="screen" or a.kind=="selection") and s.origin
            and not s.draft:find("^%s*!") and (" · "..s.origin) or "")),
        field("ui_receipt_target",disabled and t("ui_perm_disabled") or (dest.." · "..modeTitle(s.mode))),
        field("ui_target_grant",grant),
        ui.node("row",{key="options",gap="xs",wrap=true,responsive=false},actions)
    })
end

local function dock(s)
    local children, bar = {}, {}
    local evidence = s.sourceReview or (s.attachment and (s.attachment.kind == "scroll" or s.attachment.kind == "panes" or s.attachment.kind=="blocks"))
    evidence = evidence or (s.attachment and (s.attachment.kind == "watch" or s.attachment.kind=="files"))
    local inlineStatus = compactStatus(s, evidence)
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
            if s.editPreview then
                table.insert(children,ui.button(t(s.shareEdit and "ui_share_edit_on" or "ui_share_edit_off"),{
                    key="share_edit",size="sm",variant="quiet",on=s.shareEdit,
                    actions={click="share_edit="..s.serial}}))
                if s.shareEdit then
                    table.insert(children,ui.node("code",{key="filtered",text=s.editPreview,lang="text",wrap=true}))
                end
            end
            table.insert(bar, ui.node("col", {grow = 1}))
            table.insert(bar, button(t("ui_deny"), "deny=" .. s.serial, false, {"esc"}))
            if s.allowSession then
                table.insert(bar, button(t("ui_allow_session"), "approve_session=" .. s.serial))
            end
            table.insert(bar, button(t("ui_allow_once"), "approve=" .. s.serial, true, {"ctrl", "enter"}))
        end
    end
    local suggestions=idle and completion.view(s,ui)
    if idle then
        if not suggestions and s.failure and s.modeTicket and not s.attaching and not s.previewing and not s.draft:find("^%s*!") then
            local actions = {ui.badge(s.failure.label, "warning")}
            local labels = {diagnose="ui_diagnose", remedy="ui_remedy", investigate="ui_investigate", dismiss_failure="ui_dismiss_failure"}
            for _, choice in ipairs({"diagnose", "remedy", "investigate", "dismiss_failure"}) do
                table.insert(actions, ui.button(t(labels[choice]), {key=choice, size="sm", variant="quiet",
                    actions={click="failure_" .. choice .. "=" .. s.failure.id}}))
            end
            table.insert(children, ui.node("row", {key="failure", gap="xs", wrap=true, responsive=false}, actions))
        end
        if suggestions then table.insert(children,suggestions)
        elseif s.modeTicket then table.insert(children, attachmentRow(s,inlineStatus)) end
        table.insert(children, ui.node("editor", {
            key = "draft", text = s.draft, cursor = s.cursor, maxLines = 5,
            placeholder = s.attachment and s.attachment.kind=="files" and t("ui_file_prompt")
                or s.monitor and s.attachment and s.attachment.kind ~= "off" and t("ui_watch_prompt")
                or #s.rows == 0 and t("ui_ask") or t("ui_follow_up"),
            sendable = not s.checking and not s.switching,
        }))
    end
    local typing=composing(s)
    if typing then
        table.insert(children,ui.node("editor",{key="draft",text=s.draft,cursor=s.cursor,maxLines=3,
            placeholder=t("ui_queue_hint"),sendable=true}))
    end
    if typing or (idle and s.followups and #s.followups>0) then
        local actions={}
        follow.controls(s,actions)
        if typing then
            if not s.progressPending and s.ticket and running then
                table.insert(actions,button(t("ui_progress"),"progress="..s.ticket))
            elseif s.progressPending then table.insert(actions,ui.badge(t("ui_answering"),"muted")) end
            table.insert(actions,ui.node("col",{grow=1}))
            table.insert(actions,button(t("ui_queue"),"submit",true,{"enter"}))
        end
        table.insert(children,ui.node("row",{key="follow",gap="xs",align="center",wrap=true,responsive=false},actions))
    end
    if #bar == 0 then
        if s.checking and idle then
            table.insert(bar, ui.node("spinner", {label = t("ui_checking")}))
        elseif idle and s.modeTicket and not s.sourceBusy then
            table.insert(bar, ui.button(t(titles[s.preference]) .. (s.picking and " ▴" or " ▾"),
                {key="mode_picker", size="sm", variant="quiet", on=s.picking, title=t("ui_mode_hint"),
                    actions={click="mode_picker=" .. s.serial}}))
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
        end
        if running and s.canInterrupt and s.ticket and not s.interrupting and not s.stopping then
            table.insert(bar, button(t("ui_interrupt"), "interrupt=" .. s.serial))
        end
        if idle and s.modeTicket then
            table.insert(bar, ui.button("", {key = "conversations", size = "sm", variant = "quiet",
                icon = "more", title = t("ui_conversations"), actions = {click = "conversations"}}))
        end
        local back = idle and t("ui_hide") or lost and t("ui_return") or (running and t("ui_stop_waiting") or t("ui_stop"))
        if idle then
            table.insert(bar, ui.button("", {key = "back", size = "sm", variant = "quiet", icon = "arrow-down",
                title = back .. " (Esc)", actions = {click = "back"}}))
        else
            table.insert(bar, button(back, "back", false, {"esc"}))
        end
        if idle and not s.checking then table.insert(bar, button(t("ui_send"), "submit", true, {"enter"})) end
    end
    if not inlineStatus and not lost and not (idle and s.checking) then
        -- Keep the destination and reason visible through approval and execution.
        -- Let long hostnames and paths wrap independently of the action buttons.
        local style = s.phase == "approval" and "strong warning" or "strong accent"
        local spans = {}
        if s.journalAuto then table.insert(spans, ui.span(t("ui_history_saving") .. " · ", "muted")) end
        if s.production then table.insert(spans, ui.span(t("ui_production") .. " · ", "strong warning")) end
        if s.route then table.insert(spans, ui.span(t("ui_profile_route") .. " → " .. s.route .. " · ", "strong")) end
        if idle and evidence then
            table.insert(spans, ui.span(t("chat_only"), "strong accent"))
        elseif s.privacy and s.privacy.noExecution then
            table.insert(spans,ui.span(t("ui_perm_disabled"),"accent"))
        elseif s.readOnly then
            table.insert(spans, ui.span(t("ui_watch_readonly"), "accent"))
        else
            table.insert(spans, ui.span(modeTitle(s.mode), style))
        end
        if s.separateSource then
            table.insert(spans, ui.span(" · " .. t("ui_split_target", {source=s.separateSource, target=s.target}), "strong warning"))
        elseif s.target ~= "" then
            local host = s.target
            if s.probed then
                local label = t("ui_probed_host", {host = s.probed})
                host = s.target == s.probed and label or s.target .. " · " .. label
            end
            table.insert(spans, ui.span(" · " .. host, "strong"))
        end
        if not evidence and not s.attaching and not typing then
            local dir = idle and localDirectory(s)
            local reasonText = not s.readOnly and not s.separateSource and not dir and reasonLabel(s.reason)
            if reasonText then table.insert(spans, ui.span(" · " .. reasonText, "muted")) end
            if s.context and not s.menu then
                local label = s.separateSource and (s.context.dir and t("ui_short_dir",{dir=s.context.dir}) or t("ctx_login"))
                    or dir and t("ui_short_dir", {dir=dir}) or context.label(s.context, t)
                table.insert(spans, ui.span(" · " .. label, "muted"))
            end
        end
        table.insert(children, ui.node("text", {key = "context", wrap = "char", spans = spans,
            title=idle and t("ui_target_hint") or nil,
            actions=idle and s.modeTicket and {click="target_open="..s.serial} or nil}))
        if s.mode == "terminal" and (s.phase == "approval" or running) then
            local guidance = t(running and "ui_terminal_running_hint" or "ui_terminal_confirm")
            table.insert(children, ui.node("text", {key = "foreground", wrap = "char",
                spans = {ui.span(guidance, "strong warning")}}))
        end
    end
    if idle and s.modeTicket and s.targetOpen then
        table.insert(children,targetPanel(s,evidence))
    end
    if idle and s.modeTicket and s.picking then
        table.insert(children, picker(s))
        if s.ticket and s.allowIdleSession and not (evidence or s.auto or s.restricted) then
            table.insert(children, grants(s))
        end
    end
    if idle and s.menu and s.modeTicket then
        local chats = {
            button(t("ui_new_chat"), "new_chat"),
            button(t("ui_history_live"), "history_current=" .. s.serial),
            button(t("ui_handoff"), "history_summary=" .. s.serial),
            button(t("ui_history_title"), "history_open=" .. s.serial),
            button(t("ui_plan_title"), "history_templates=" .. s.serial),
            button(t("ui_history_export"), "history_export=" .. s.serial),
            button(t("ui_end_chat"), "end_chat"),
        }
        if (s.journalDepth or 0)>0 then table.insert(chats,1,button(t("ui_history_return"),"history_return="..s.serial)) end
        table.insert(children,ui.node("row",{key="chats",gap="xs",wrap=true},chats))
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
    local parts = {}
    if idle and not suggestions and s.monitor and s.modeTicket and not (s.sourceReview or s.attaching or s.menu or s.picking) then
        table.insert(parts,watchUI.panel(s))
    end
    table.insert(parts,ui.node("col", {key = "composer", composerPart = "composer", gap = "sm",
        foldUnfocused = false, ask = s.phase == "approval"}, children))
    return ui.node("col", {gap="sm"},parts)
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
        if s.journal then return journalUI.view(s) end
        -- Focus from view so the editor exists before the raw focus frame.
        if s.revision and not s.revision.focused then
            s.cx:frame({{"focus", revisionId}})
            s.revision.focused = true
        elseif (s.phase == "idle" or composing(s)) and not s.hasComposer then s.cx:frame({{"focus", editorId}}) end
        s.hasComposer = s.phase == "idle" or composing(s)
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
    if d.op=="suggestions" then
        completion.receive(s,d)
        return {ok=true}
    end
    if d.op == "view" then
        local mode = (d.mode == "local" or d.mode == "ssh" or d.mode == "terminal") and d.mode or "chat"
        local target = d.target or ""
        local preference = titles[d.preference] and d.preference or "auto"
        local allowSession = mode ~= "chat" and not d.production and not d.readOnly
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
            -- Original drafts stay in this host only, including unsent secrets.
            local depth = d.journalDepth or 0
            local prior = s.journalDepth or 0
            s.parentDrafts = s.parentDrafts or {}
            local pending
            local draft = d.journalDraft or ""
            local cursor = units(draft)
            if d.journalDepth == nil then
                -- A return to the root has an explicit depth of zero.
                s.parentDrafts = {}
            elseif depth > prior then
                local texts={}
                for _,v in ipairs(s.followups or {}) do table.insert(texts,v.text) end
                s.parentDrafts[depth]={draft=s.draft,cursor=s.cursor,pending=texts}
            elseif depth < prior and s.parentDrafts[prior] then
                local saved=s.parentDrafts[prior]
                draft,cursor,s.parentDrafts[prior]=saved.draft,saved.cursor,nil
                pending=saved.pending
            end
            s.journalDepth=depth
            s.openReceipt,s.openEvidence=nil,nil
            s.draft, s.cursor, s.hasComposer, s.reset = draft, cursor, false, d.reset
            s.perms=nil
            follow.clear(s)
            for _,text in ipairs(pending or {}) do follow.park(s,text) end
        end
        if d.restoreDraft and d.phase=="idle" then
            if s.draft~=d.restoreDraft then follow.park(s,s.draft) end
            s.draft,s.cursor,s.hasComposer=d.restoreDraft,units(d.restoreDraft),false
        end
        if d.phase ~= "idle" or not d.modeTicket then s.menu = false end
        watchUI.update(s, d)
        journalUI.update(s, d.journal)
        s.journalAuto = d.journalAuto
        s.checking, s.readOnly, s.sourceBusy = d.checking, d.readOnly, d.sourceBusy
        if d.phase ~= "idle" or not d.modeTicket or d.attachRev ~= s.attachRev then
            s.attaching, s.previewing = false, false
            if d.attachRev ~= s.attachRev then
                s.serial = s.serial + 1
                s.previewing = d.attachment and (d.attachment.kind == "live" or d.attachment.kind=="files") and d.attachment.text ~= nil
            end
        end
        s.privacy=d.privacy
        if s.perms and d.phase=="idle" and d.modeTicket and not d.sourceReview and s.reset==d.reset then
            s.attaching=true
        else s.perms=nil end
        s.sourceReview = d.sourceReview
        if d.sourceReview and d.sourceReview.draft and d.attachRev ~= s.attachRev then
            s.draft = d.sourceReview.draft
            s.cursor = units(s.draft)
        end
        s.attachment, s.canReadLast, s.attachRev = d.attachment, d.canReadLast, d.attachRev
        if ticket ~= s.ticket or d.phase ~= "approval" or mode ~= s.mode or target ~= s.target then
            s.revision = nil
        end
        if s.ticket~=ticket or s.editPreview~=d.editPreview then s.shareEdit=nil end
        s.editPreview = d.editPreview
        s.canFill = d.canFill == true
        s.zoomed = d.zoomed
        s.elapsed, s.canInterrupt, s.interrupting = d.elapsed, canInterrupt, d.interrupting
        s.interruptRequested = nil
        s.auto, s.restricted, s.allowRestricted = auto, restricted, allowRestricted
        if d.phase~="idle" or not d.modeTicket or d.target~=s.target or d.mode~=s.mode then s.targetOpen=nil end
        s.origin,s.manualBound=d.origin,d.manualBound
        s.context, s.separateSource, s.failure = d.context, d.separateSource, d.failure
        s.rows, s.phase, s.mode, s.target = d.rows, d.phase, mode, target
        s.route, s.production, s.probed = d.route, d.production, d.probed
        s.ticket = ticket
        s.followToken,s.progressPending=d.followToken,d.progressPending
        follow.update(s,d)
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
