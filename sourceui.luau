local t = require("./i18n")
local M = {}

function M.transcript(ui,items,r)
    table.insert(items,ui.node("text",{key="sources",spans={ui.span(r.title,"strong accent")}}))
    if r.blocks then
        local lines={}
        for _,item in ipairs(r.choices) do lines[#lines+1]=item.label.."  "..item.detail end
        table.insert(items,ui.node("code",{key="blocks",text=table.concat(lines,"\n"),wrap=true,lang="text"}))
    elseif r.choices then
        table.insert(items,ui.node("text",{key="sourceHelp",wrap="char",
            spans={ui.span(t("ui_sources_instructions"),"muted")}}))
    end
    if r.preview then
        local hint = t(r.blocks and "ui_blocks_verify" or r.panes and "ui_sources_verify" or "ui_sources_review")
        if r.preview.clipped then hint = hint.." · "..t("ui_attach_clipped") end
        table.insert(items,ui.node("text",{key="sourceHelp",wrap="char",spans={ui.span(hint,"muted")}}))
        table.insert(items,ui.node("code",{key="sourceText",text=r.preview.text,lang="text",wrap=true}))
    end
end

function M.options(add,commands)
    if commands then add("srcblocks",t("ui_blocks"),"srcblocks") end
    add("srcscroll",t("ui_sources_scroll"),"srcscroll")
    add("srcpanes",t("ui_sources_panes"),"srcpanes")
end

function M.buttons(r,add)
    if r.panes or r.blocks then
        if r.choices then
            for _,item in ipairs(r.choices) do add(item.action,item.label,item.action) end
            if r.allowPin then add("srcpin",t("ui_blocks_pin"),"srcpin") end
            if r.pin then add("srcunpin",t("ui_blocks_clear"),"srcunpin") end
            if r.back then add("srcback",t("ui_sources_back"),"srcback") end
            if r.more then add("srcmore",t("ui_sources_more"),"srcmore") end
            if r.selected and r.selected>0 then add("srcread",t("ui_sources_preview"),"srcread") end
        else
            add("srcedit",t("ui_sources_change"),"srcedit")
        end
    elseif r.empty then
        add("srcscroll",t("ui_sources_refresh"),"srcscroll")
    elseif r.preview then
        if r.older then
            add("srcearliest",t("ui_sources_earliest"),"srcearliest")
            add("srcolder",t("ui_sources_older"),"srcolder")
        end
        if r.newer then add("srcnewer",t("ui_sources_newer"),"srcnewer") end
        if r.newer then add("srclatest",t("ui_sources_latest"),"srclatest") end
        if not r.filtered then add("srcerrors",t("ui_sources_errors"),"srcerrors") end
        add("srcscroll",t("ui_sources_refresh"),"srcscroll")
    end
    if r.preview then add("srcconfirm",t("ui_sources_confirm"),"srcconfirm") end
    add("srccancel",t("ui_attach_cancel"),"srccancel")
end

-- Resolve references only inside the retained request. Out-of-range,
-- hidden and blank lines never receive a citation badge. Local hints
-- and shared trace IDs stay distinct from lines cited by the model.
function M.citations(ui,items,s,id,r,answer)
    if not id or not r or not r.text or not r.evidence or r.expired then return end
    local e, lines, selected, used = r.evidence, {}, {}, {}
    if not e.clues and not e.traces and not answer:find("%[L%d+%]") then return end
    for line in (r.text.."\n"):gmatch("(.-)\n") do table.insert(lines,line) end
    local function choose(i,reason)
        if used[i] or not lines[i] or not lines[i]:find("%S") or lines[i]:find(t("hidden"),1,true) then return end
        local first, last, label = 1,#lines,r.source
        if r.kind=="panes" then
            label=nil
            for _,tag in ipairs(r.tags or {}) do
                if i>=tag.first and i<=tag.last then
                    first,last=tag.first,tag.last
                    label="@"..tag.id..(tag.id==tag.label and "" or " · "..tag.label)
                end
            end
            if not label then return end
        end
        local item={index=i,first=first,last=last,source=label,reason=reason}
        used[i]=item
        table.insert(selected,item)
    end
    for number in answer:gmatch("%[L(%d+)%]") do
        choose(tonumber(number),t("ui_evidence_cited"))
        if #selected==6 then break end
    end
    local cited=#selected
    if cited==0 then
        for _,i in ipairs(e.clues or {}) do
            choose(i,t("ui_evidence_possible"))
            if #selected==2 then break end
        end
    end
    for _,trace in ipairs(e.traces or {}) do
        for _,i in ipairs(trace.lines) do
            choose(i,t("ui_evidence_match"))
            if used[i] then used[i].trace=trace.id end
        end
    end
    if #selected==0 then return end
    local opened = s.openEvidence==id
    local title = t(cited>0 and "ui_evidence_cited" or "ui_evidence_possible")
    if e.traces then title=title.." · "..t("ui_evidence_match") end
    table.insert(items,ui.button((opened and "▾ " or "▸ ")..title,{
        key="evidence"..id, size="sm",variant="quiet",actions={click="evidence="..id}}))
    if not opened then return end
    for _,item in ipairs(selected) do
        local i=item.index
        local label=item.source.." · "..r.at.." · L"..i
        if item.reason~=t("ui_evidence_cited") then label=item.reason.." · "..label end
        if item.trace then label=label.." · traceId="..item.trace end
        table.insert(items,ui.node("text",{key=id.."-anchor"..i,wrap="char",
            spans={ui.span(label,"muted")}}))
        local context={}
        for n=math.max(item.first,i-2),math.min(item.last,i+2) do
            table.insert(context,(n==i and "▸ " or "  ").."L"..n.."  "..lines[n])
        end
        table.insert(items,ui.node("code",{key=id.."-context"..i,lang="text",wrap=true,
            text=table.concat(context,"\n")}))
    end
    if #selected>1 then
        table.insert(items,ui.button(t("ui_evidence_close"), {
            key="collapse"..id,size="sm",variant="quiet",actions={click="close_evidence="..id}}))
    end
end

return M
