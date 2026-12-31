-- Host-only, read-only browser. Search input never shares the chat draft or
-- enters the model pipeline, including Enter from the native editor.
local tern = require("tern")
local ui = tern.ui
local t = require("./i18n")
local M = {editor = "dock.history.filter"}

local function button(s, key, label, primary)
    return ui.button(label, {key=key, size="sm", variant=primary and "primary" or "quiet",
        actions={click="history_" .. key .. "=" .. s.serial}})
end

local function row(key, items)
    return ui.node("row", {key=key, gap="xs", wrap=true, responsive=false, align="center"}, items)
end

local function line(value, style)
    return ui.node("text", {wrap="char", spans={ui.span(value, style or "muted")}})
end

-- Search the transcript already delivered to this host. The filter never
-- reaches the model or the history store. Each hit is a distinct message.
local function results(s)
    local input = s.journalSearch
    local query = input.draft:lower()
    local matches, selected, user = {}, nil, nil
    for index, r in ipairs(s.rows) do
        if r.kind == "user" then user = r end
        if r.kind == "user" or r.kind == "text" or r.kind == "tool" or r.journalIndex then
            local text = r.kind == "tool" and (r.command or "") .. "\n" .. (r.output or "") or r.text or ""
            local at = query == "" and 1 or text:lower():find(query,1,true)
            if at then
                table.insert(matches,{r=r,text=text,index=index,at=at,user=user})
                if index == input.index then selected = #matches end
            end
        end
    end
    return matches, selected or #matches
end

local function step(s, delta)
    local matches, at = results(s)
    local input = s.journalSearch
    input.retry=nil
    if #matches > 0 then input.index = matches[(at-1+delta)%#matches+1].index end
end

local function live(s, b)
    local j, input, main, controls = s.journal, s.journalSearch, {}, {}
    if j.returning then
        table.insert(main,line(t("ui_history_leaving")))
        table.insert(controls,row("returning",{b("back",t("ui_history_cancel")),b("restore",t("ui_history_return"),true)}))
    else
        local matches, at = results(s)
        local hit = matches[at]
        local buttons = {b("back",t("ui_history_back"))}
        if hit then
            local kind = hit.r.kind
            local author = kind=="tool" and t("ui_history_command") or kind=="user" and t("ui_you") or "Ask"
            local label = t("ui_history_result",{i=tostring(at),n=tostring(#matches)})
            table.insert(main, line(t("ui_history_live") .. " · " .. label .. " · " .. author, "strong"))
            local text, found, n = hit.text, hit.at, #input.draft
            local f = utf8.offset(text,0,math.max(1,found-520))
            local l = utf8.offset(text,0,math.min(#text+1,found+n+1000))
            local spans = {ui.span((f>1 and "…" or "")..text:sub(f,found-1))}
            if n>0 then table.insert(spans,ui.span(text:sub(found,found+n-1),"strong accent")) end
            table.insert(spans,ui.span(text:sub(found+n,l-1)..(l<=#text and "…" or "")))
            table.insert(main,ui.node("text",{wrap="char",spans=spans}))
            local suffix = "_"..hit.index
            if hit.user and hit.user.journalSkip then
                table.insert(main,line(t("ui_history_private_turn")))
            elseif input.retry == hit.index and hit.user then
                local r = hit.user.receipt
                table.insert(main,line(t("ui_history_hint")))
                if r and r.text and not r.expired then
                    table.insert(main,line(r.at .. " · " .. r.source))
                    table.insert(main,ui.node("code",{lang="text",wrap=true,text=r.text}))
                    table.insert(buttons,b("original"..suffix,t("ui_history_useold"),true))
                elseif r and r.expired then
                    table.insert(main,line(t("ui_receipt_expired"),"warning"))
                end
                table.insert(buttons,b("fresh"..suffix,t("ui_history_fresh")))
                table.insert(buttons,b("reask"..suffix,t("ui_history_detach")))
            else
                if #matches>1 then
                    table.insert(buttons,b("prev",t("ui_history_prev")))
                    table.insert(buttons,b("next",t("ui_history_next")))
                end
                table.insert(main,line(t("ui_history_hint")))
                if hit.user then table.insert(buttons,b("retry",t("ui_history_reask"))) end
                table.insert(buttons,b("fork"..suffix,t("ui_history_fork"),true))
            end
        else
            table.insert(main,line(t(input.draft=="" and "ui_history_search_empty" or "ui_history_no_match")))
        end
        if not input.focused then
            s.cx:frame({{"focus",M.editor}})
            input.focused=true
        end
        table.insert(controls,ui.node("editor",{key="filter",text=input.draft,cursor=input.cursor,
            placeholder=t("ui_history_live_filter"),maxLines=1,sendable=true}))
        table.insert(controls,row("current",buttons))
    end
    return {main=ui.col(main),dock=ui.col({ui.node("col",{key="history",gap="xs"},controls)})}
end

local function handoff(s, b)
    local j, field = s.journal, s.journalSearch
    local u, total = j.usage, #j.handoff
    local main, buttons = {}, {b("back",t("ui_history_back"))}
    table.insert(main,line(t("ui_handoff_usage",{n=tostring(u.total)}),"strong"))
    table.insert(main,line(t("ui_handoff_sizes",{chat=tostring(u.chat),screen=tostring(u.screen),
        files=tostring(u.files),tools=tostring(u.tools)})))
    if u.pending>0 then table.insert(main,line(t("ui_handoff_now",{n=tostring(u.pending)}))) end
    table.insert(main,line(u.tokens and t("ui_handoff_tokens",{n=tostring(u.tokens)}) or t("ui_handoff_bytes")))
    local i = field.index or total
    local record = j.handoff[i]
    if not record then
        table.insert(main,line(t("ui_history_empty_chat")))
    else
        table.insert(main,line(t("ui_handoff_section",{i=tostring(i),n=tostring(total),host=record.host}),"strong accent"))
        table.insert(main,line(record.question,"strong"))
        for part in record.answer:gmatch("[^\n]+") do table.insert(main,line(part,"")) end
        for _, check in ipairs(record.checks) do table.insert(main,line(check)) end
        table.insert(main,line(t("ui_handoff_preview")))
        if i>1 then table.insert(buttons,b("prev",t("ui_history_prev"))) end
        if i<total then table.insert(buttons,b("next",t("ui_history_next"))) end
        table.insert(buttons,b("copy",t("ui_handoff_copy")))
        table.insert(buttons,b("digest_"..i,t("ui_handoff_start"),true))
    end
    return {main=ui.col(main),dock=ui.col({ui.node("col",{key="history"},{row("handoff",buttons)})})}
end

local function send(s, deliver, action, index, text)
    s.switching, s.menu, s.confirmHistory = true, false, nil
    deliver(s, {op="journal", ticket=s.modeTicket, revision=s.journal and s.journal.revision, action=action, index=index, text=text})
end

function M.find(s, deliver, text)
    if not s.switching and s.journal and not s.journal.selected then
        if s.journal.live then return step(s,1) end
        if s.journal.returning or s.journal.handoff then return end
        if s.journal.templates then
            -- Never persist on Enter. Only the explicit Save button writes.
            return
        end
        send(s, deliver, "find", nil, text)
    end
end

function M.action(s, name, deliver)
    if not s.journal then
        local current = name:match("^current_(%d+)$")
        if name=="current" or current then
            send(s,deliver,"current",tonumber(current))
        elseif s.menu and (name == "open" or name == "export" or name == "templates" or name == "summary" or name == "return") then
            send(s, deliver, name)
        end
        return
    end
    local j = s.journal
    if j.handoff then
        local field=s.journalSearch
        local i=field.index or #j.handoff
        local record=j.handoff[i]
        if name=="prev" and i>1 then field.index=i-1; return end
        if name=="next" and i<#j.handoff then field.index=i+1; return end
        if name=="copy" and record then
            local lines = {record.host.." · "..record.question,record.answer}
            for _,check in ipairs(record.checks) do table.insert(lines,check) end
            s.cx:copy(table.concat(lines,"\n"))
            s.cx:toast("success",t("ui_handoff_copied"))
            return
        end
    end
    if j.live then
        if name=="prev" then return step(s,-1) end
        if name=="next" then return step(s,1) end
        if name=="retry" then
            local matches, at = results(s)
            s.journalSearch.retry=matches[at] and matches[at].index
            return
        end
    end
    local action, index = name:match("^(%a+)_(%d+)$")
    action, index = action or name, tonumber(index)
    if name == "store" and j.editing then return send(s, deliver, "store", nil, s.journalSearch.draft) end
    if name == "continue" then action, index = "branch", #j.selected.turns end
    if name == "find" then return M.find(s, deliver, s.journalSearch.draft) end
    if name == "copy" and j.path then
        s.cx:copy(j.path)
        s.cx:toast("success", t("ui_history_copied"))
        return
    end
    if name == "cancel" then
        s.confirmHistory, s.serial = nil, s.serial + 1
        return
    end
    if action == "clear" or action == "delete" or action == "branch" or action == "remove"
        or (action == "days" and j.days == 30 and j.total > 0) then
        s.confirmHistory, s.serial = {action=action, index=index}, s.serial + 1
        return
    end
    if name == "confirm" and s.confirmHistory then
        action, index = s.confirmHistory.action, s.confirmHistory.index
    end
    send(s, deliver, action, index)
end

function M.update(s, j)
    if not j and not s.journal then return end
    if j and s.journal and j.revision == s.journal.revision then return end
    if not j then
        s.journalSearch, s.hasComposer = nil, false
    elseif not s.journalSearch or not s.journal or j.query ~= s.journal.query or j.editing ~= s.journal.editing then
        s.journalSearch = {draft=j.query, index=j.index, cursor=0, cx=s.cx}
        for _, cp in utf8.codes(j.query) do
            s.journalSearch.cursor = s.journalSearch.cursor + (cp > 65535 and 2 or 1)
        end
    end
    s.journal, s.confirmHistory, s.serial = j, nil, s.serial + 1
end

local function plans(s, b)
    local j, main, controls = s.journal, {}, {}
    local book = j.book
    if j.editing then
        table.insert(main, line(t("ui_plan_editor"), "strong"))
        table.insert(main, line(t("ui_plan_edit_help")))
        if not s.journalSearch.focused then
            s.cx:frame({{"focus", M.editor}})
            s.journalSearch.focused = true
        end
        table.insert(controls, ui.node("editor", {key="filter", text=s.journalSearch.draft,
            cursor=s.journalSearch.cursor, maxLines=10, placeholder=t("ui_plan_example"), sendable=false}))
        table.insert(controls, row("edit", {b("templates", t("ui_history_cancel")), b("store", t("ui_plan_store"), true)}))
    elseif book then
        table.insert(main, line(book.title, "strong"))
        local target = j.target and j.target ~= "" and j.target or t("chat_only")
        if s.context and s.context.dir then target = target .. " · " .. s.context.dir end
        table.insert(main, line(target, "strong accent"))
        for i, step in ipairs(book.steps) do table.insert(main, ui.text(i .. ". " .. step)) end
        table.insert(main, line(t("ui_plan_confirm")))
        if s.confirmHistory then
            table.insert(controls, line(t("ui_plan_remove"), "strong warning"))
            table.insert(controls, row("confirm", {b("cancel", t("ui_history_cancel")),
                b("confirm", t("ui_history_confirm"), true)}))
        else
            local buttons = {b("templates", t("ui_plan_all")),
                b("edit", t(book.index and "ui_plan_edit" or "ui_plan_copy"))}
            if book.index then table.insert(buttons,b("remove", t("ui_history_delete"))) end
            table.insert(buttons,b("use", t("ui_plan_use"),true))
            table.insert(controls, row("preview", buttons))
        end
    else
        table.insert(main, line(t("ui_plan_title"), "strong"))
        table.insert(main, line(t("ui_plan_privacy")))
        for i, plan in ipairs(j.plans) do
            table.insert(main, row("plan" .. i, {b("choose_" .. i, plan.title),
                line(t(plan.index and "ui_plan_local" or "ui_plan_builtin", {n=tostring(#plan.steps)}))}))
        end
        local buttons = {b("back", t("ui_history_back")), b("create", t("ui_plan_create"))}
        if j.suggested then table.insert(buttons, b("derive",t("ui_plan_derive"),true)) end
        table.insert(controls, row("plans", buttons))
    end
    if j.message then table.insert(main,line(j.message, "strong accent")) end
    return {main=ui.col(main), dock=ui.col({ui.node("col", {key="history", gap="xs"}, controls)})}
end

function M.view(s)
    local j = s.journal
    local function b(key, label, primary) return button(s, key, label, primary) end
    local main, controls = {}, {}
    if j.handoff then return handoff(s,b) end
    if j.live or j.returning then return live(s,b) end
    if j.templates then return plans(s, b) end
    local active = j.selected
    if active then
        table.insert(main, line(active.title, "strong"))
        table.insert(main, line(active.stamp .. " · " .. active.host))
        for i, turn in ipairs(active.turns) do
            table.insert(main, line(i .. " · " .. turn.host .. " · " .. turn.question, "strong"))
            if turn.omitted then
                table.insert(main, line(t("ui_history_omitted", {n=tostring(turn.omitted)})))
            end
            for _, check in ipairs(turn.checks) do
                table.insert(main, ui.node("code", {text=check, lang="text", wrap=true}))
            end
            if turn.answer ~= "" then table.insert(main, ui.text(turn.answer)) end
            table.insert(main, row("turn" .. i, {b("branch_" .. i, t("ui_history_branch"))}))
        end
    else
        table.insert(main, line(t("ui_history_title"), "strong"))
        table.insert(main, line(t("ui_history_limits")))
        if #j.list == 0 then
            table.insert(main, line(t(j.query == "" and "ui_history_empty" or "ui_history_no_match")))
        end
        for i, r in ipairs(j.list) do
            table.insert(main, row("record" .. i, {
                b("show_" .. i, t("ui_history_view")),
                line(r.stamp .. " · " .. r.host .. " · " .. t("ui_history_count", {n=tostring(r.count)})),
            }))
            table.insert(main, line(r.title, "strong"))
        end
    end
    if j.message then table.insert(main, line(j.message, "strong accent")) end
    if j.path then
        table.insert(main, line(t("ui_history_exported"), "strong accent"))
        table.insert(main, line(j.path))
        table.insert(main, row("file", {b("copy", t("ui_history_copy"))}))
    end
    local confirm = s.confirmHistory
    if confirm then
        local label = ({clear="ui_history_clear_check", delete="ui_history_delete_check",
            days="ui_history_days_check", branch="ui_history_branch_check"})[confirm.action]
        table.insert(controls, line(t(label, {n=tostring(confirm.index or "")}), "strong warning"))
        table.insert(controls, row("confirm", {b("cancel", t("ui_history_cancel")),
            b("confirm", t("ui_history_confirm"), true)}))
    elseif active then
        table.insert(controls, row("detail", {b("back", t("ui_history_back")), b("list", t("ui_history_list")),
            b("export", t("ui_history_export")), b("delete", t("ui_history_delete")),
            b("continue", t("ui_history_continue"), true)}))
    else
        if not s.journalSearch.focused then
            s.cx:frame({{"focus", M.editor}})
            s.journalSearch.focused = true
        end
        table.insert(controls, ui.node("editor", {key="filter", text=s.journalSearch.draft,
            cursor=s.journalSearch.cursor, maxLines=1, placeholder=t("ui_history_filter"), sendable=true}))
        table.insert(controls, row("actions", {b("back", t("ui_history_back")), b("find", t("ui_history_find")),
            b("save", t("ui_history_save"), true), b("export", t("ui_history_export"))}))
        table.insert(controls, row("settings", {
            b("auto", t(j.auto and "ui_history_auto_on" or "ui_history_auto_off")),
            b("days", t("ui_history_days", {n=tostring(j.days)})),
            b("clear", t("ui_history_clear")),
        }))
    end
    return {main=ui.col(main), dock=ui.col({ui.node("col", {key="history", gap="xs"}, controls)})}
end

return M
