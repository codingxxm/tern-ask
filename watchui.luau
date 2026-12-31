-- Host-side layout and disclosure state only. The controller owns samples,
-- conditions and alert delivery, including while this panel is folded.
local ui = require("tern").ui
local t = require("./i18n")
local M = {}

local function lineCount(n)
    return n == 1 and t("ui_attach_line") or t("ui_attach_lines",{count=tostring(n)})
end

M.lineCount = lineCount

function M.update(s, d)
    local old=s.monitor and s.monitor.proposal
    local current=d.monitor and d.monitor.proposal
    if old~=current then
        s.serial,s.watchFolded,s.confirmWatch=s.serial+1,false,false
    end
    if not d.monitor or not s.monitor or (d.monitor.matched and not s.monitor.matched)
        or (d.monitor.expanded and not s.monitor.expanded) or (d.monitor.summary ~= s.monitor.summary) or d.monitor.trend~=s.monitor.trend
        or (s.monitor.stopped and not d.monitor.stopped)
        or (d.monitor.config and not s.monitor.config) or (d.monitor.armed and not s.monitor.armed) then
        s.watchFolded, s.confirmWatch = false, false
    end
    if d.phase ~= "idle" or d.sourceReview then s.confirmWatch = false end
    if d.monitor and d.monitor.matched and not (s.monitor and s.monitor.matched) then
        s.previewing = false
    end
    s.monitor = d.monitor
end

function M.transcript(s, items)
    local showWatch = s.phase == "idle" and s.monitor and not s.watchFolded
        and not s.sourceReview and not s.previewing
    if showWatch and s.monitor.matched then
        local w=s.monitor
        if w.hit then
            table.insert(items,ui.node("text",{key="hitTitle",spans={ui.span(t("ui_watch_hit"),"strong warning")}}))
            table.insert(items,ui.node("code",{key="hit",text=w.hit,lang="text",wrap=true}))
        end
        if w.result then
            table.insert(items,ui.node("text",{key="watchResult",wrap="char",spans={ui.span(w.result,"strong")}}))
        end
    end
    if showWatch and s.monitor.expanded then
        local hint = s.monitor.trend and t("ui_watch_trend_hint") or s.monitor.summary and t("ui_watch_group_hint")
            or t("ui_watch_hint",{lines=lineCount(s.monitor.previewCount)})
        table.insert(items,ui.node("text",{key="watchHint",spans={ui.span(hint,"muted")}}))
        table.insert(items,ui.node("code",{key="watchLog",text=s.monitor.text or t("ui_watch_empty"),lang="text",wrap=true}))
    end
end

-- Watch controls live outside the chat composer. Folding the panel hides
-- its preview without interrupting sampling, notifications or the draft.
local function watchButton(s, action, key, opts)
    opts = opts or {}
    return ui.button(opts.iconOnly and "" or t(key, opts.args), {
        key = action, size = "sm", icon = opts.icon,
        variant = opts.variant or "quiet", on = opts.on,
        title = opts.title or (opts.iconOnly and t(key) or nil),
        actions = {click = "watch_" .. action .. "=" .. s.serial},
    })
end

local function watchRow(key, children)
    return ui.node("row", {key=key, gap="sm", align="center", wrap=true, responsive=false}, children)
end

function M.panel(s)
    local w, folded = s.monitor, s.watchFolded
    -- Use the existing card in place. Hide unrelated controls until this
    -- proposal is resolved. An already armed rule remains visible below it.
    if w.proposal then
        local target=s.target~="" and s.target or t("ui_watch_current")
        local rows={
            ui.node("text",{key="condition",wrap="char",spans={ui.span(w.proposalText,"strong")}}),
        }
        if w.armed then
            table.insert(rows,ui.node("text",{key="previous",wrap="char",spans={ui.span(w.rule,"warning")}}))
        end
        table.insert(rows,watchRow("proposal",{
            watchButton(s,"switch",w.proposalAuto and "ui_watch_disable_auto" or "ui_watch_enable_auto"),
            watchButton(s,"rev","ui_watch_edit"),
            ui.node("col",{grow=1}),
            watchButton(s,"dismiss","ui_attach_cancel"),
            watchButton(s,"confirm","ui_watch_apply",{variant="primary"}),
        }))
        return ui.node("card",{key="watch",head={ui.span(t("ui_watch_pending"),"strong"),
            ui.span(" · "..target,"muted")}},rows)
    end
    local narrow = (s.cx.cols or 100) < 76
    local head = {
        ui.span(w.stopped and "▪ " or "● ", w.stopped and "muted" or "accent"),
        ui.span(t(w.stopped and "ui_watch_stopped" or "ui_watch_active"), "strong"),
        ui.span(" " .. w.elapsed, "muted"),
    }
    local function metric(label, style)
        table.insert(head,ui.span(" · ","muted"))
        table.insert(head,ui.span(label,style or "muted"))
    end
    metric(lineCount(w.rows))
    if w.added > 0 then table.insert(head,ui.span(" +" .. w.added,"accent")) end
    if w.errors > 0 then metric("ERROR " .. w.errors,"strong error") end
    if w.warnings > 0 then metric("WARN " .. w.warnings,"strong warning") end
    -- On a narrow split, keep the serious counts visible. The summary
    -- always includes every level and the full duplicate count.
    if not narrow and not folded and w.info > 0 and w.info < w.rows then
        metric("INFO " .. w.info)
    end
    if not (narrow or folded) or (w.errors == 0 and w.warnings == 0) then
        if w.repeated == 1 then metric(t("ui_watch_duplicate"))
        elseif w.repeated > 1 then metric(t("ui_watch_duplicates",{count=tostring(w.repeated)})) end
    end
    local controls = {}
    if not w.stopped then
        table.insert(controls,watchButton(s,"stop","ui_watch_stop",{icon="stop"}))
    end
    table.insert(controls,watchButton(s,"fold",folded and "ui_watch_expand" or "ui_watch_fold",
        {icon=folded and "arrow-up" or "arrow-down",iconOnly=narrow}))
    table.insert(controls,watchButton(s,"close","ui_watch_clear",{icon="x",iconOnly=true}))
    local children = {watchRow("controls",controls)}
    if w.note and w.note ~= "" then
        table.insert(children, ui.node("text",{key="note",wrap="char",spans={ui.span(w.note,"warning")}}))
    end
    if s.confirmWatch then
        table.insert(children, watchRow("confirm",{
            ui.text({ui.span(t("ui_watch_confirm"),"strong")}),
            ui.node("col",{grow=1}),
            watchButton(s,"cancel","ui_attach_cancel"),
            watchButton(s,"clear","ui_watch_clear",{variant="danger"}),
        }))
    elseif not folded and w.config=="more" then
        table.insert(children,watchRow("advanced",{
            watchButton(s,"more","ui_watch_back"),
            watchButton(s,"window","ui_watch_window"),
            watchButton(s,"timeout","ui_watch_timeout"),
            watchButton(s,"new","ui_watch_new"),
            watchButton(s,"recovery","ui_watch_recovery"),
            watchButton(s,"repeat","ui_watch_repeat"),
        }))
    elseif not folded and w.config then
        table.insert(children,watchRow("ruleActions",{
            watchButton(s,"rules","ui_watch_back",{title=t("ui_watch_hide_rules")}),
            watchButton(s,"error","ui_watch_error"),watchButton(s,"ready","ui_watch_ready"),
            watchButton(s,"done","ui_watch_done"),watchButton(s,"text","ui_watch_text"),
            watchButton(s,"streak","ui_watch_streak"),watchButton(s,"more","ui_watch_advanced"),
        }))
    elseif not folded then
        local samples = w.expanded and not w.summary and not s.previewing
        local buttons = {
            watchButton(s,"show","ui_watch_show",{icon="list",on=samples,variant="default",title=samples and t("ui_watch_collapse")}),
            watchButton(s,"summary","ui_watch_groups",{icon="chart",on=w.summary and not w.trend and not s.previewing,variant="default",title=w.summary and not w.trend and t("ui_watch_collapse_groups")}),
        }
        if w.summary then
            table.insert(buttons,watchButton(s,"trend","ui_watch_trend",{on=w.trend,variant="default"}))
        end
        if not w.stopped then
            table.insert(buttons,watchButton(s,"rules","ui_watch_rules",
                {icon="bell",title=t("ui_watch_rules")}))
        end
        if w.rows > 0 and not s.draft:find("^%s*!") then
            table.insert(buttons,ui.node("col",{grow=1}))
            if w.trend then
                table.insert(buttons,watchButton(s,"report","ui_watch_trend_attach",{icon="plus"}))
            elseif w.summary then
                table.insert(buttons,watchButton(s,"issues","ui_watch_attach_groups",{icon="plus"}))
            else
                table.insert(buttons,watchButton(s,"attach","ui_watch_attach",
                    {icon="plus",args={lines=lineCount(w.attachCount)}}))
            end
        end
        table.insert(children,watchRow("observe",buttons))
    end
    if w.rule and not s.confirmWatch then
        local info={ui.node("text",{key="tag",wrap="char",spans={ui.span(w.rule,w.matched and "strong warning" or "muted")}})}
        if not folded then
            table.insert(info,ui.node("col",{grow=1}))
            if w.armed then
                table.insert(info,watchButton(s,"auto",w.auto and "ui_watch_disable_auto" or "ui_watch_enable_auto"))
            end
            if not w.stopped then table.insert(info,watchButton(s,"off","ui_watch_off")) end
        end
        table.insert(children,watchRow("alert",info))
    end
    return ui.node("card",{key="watch",head=head,["end"]="dock.watch.controls"},children)
end

function M.start(s, iconOnly)
    return watchButton(s,"start","ui_watch_start",{icon="activity", iconOnly=iconOnly})
end

return M
