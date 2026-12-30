local t = require("./i18n")
local M = {}

function M.transcript(ui,items,r)
    table.insert(items,ui.node("text",{key="sources",spans={ui.span(r.title,"strong accent")}}))
    if r.choices then
        table.insert(items,ui.node("text",{key="sourceHelp",wrap="char",
            spans={ui.span(t("ui_sources_instructions"),"muted")}}))
    end
    if r.preview then
        local hint = t(r.panes and "ui_sources_verify" or "ui_sources_review")
        if r.preview.clipped then hint = hint.." · "..t("ui_attach_clipped") end
        table.insert(items,ui.node("text",{key="sourceHelp",wrap="char",spans={ui.span(hint,"muted")}}))
        table.insert(items,ui.node("code",{key="sourceText",text=r.preview.text,lang="text",wrap=true}))
    end
end

function M.options(add)
    add("srcscroll",t("ui_sources_scroll"),"srcscroll")
    add("srcpanes",t("ui_sources_panes"),"srcpanes")
end

function M.buttons(r,add)
    if r.panes then
        if r.choices then
            for _,item in ipairs(r.choices) do add(item.action,item.label,item.action) end
            if r.back then add("srcback",t("ui_sources_back"),"srcback") end
            if r.more then add("srcmore",t("ui_sources_more"),"srcmore") end
            if r.selected>0 then add("srcread",t("ui_sources_preview"),"srcread") end
        else
            add("srcedit",t("ui_sources_change"),"srcedit")
        end
    elseif r.preview then
        if r.older then add("srcolder",t("ui_sources_older"),"srcolder") end
        if r.newer then add("srcnewer",t("ui_sources_newer"),"srcnewer") end
        add("srcerrors",t("ui_sources_errors"),"srcerrors")
        add("srcscroll",t("ui_sources_latest"),"srcscroll")
    end
    if r.preview then add("srcconfirm",t("ui_sources_confirm"),"srcconfirm") end
    add("srccancel",t("ui_attach_cancel"),"srccancel")
end

return M
