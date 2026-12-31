-- Host-side draft completion. The window supplies safe labels only and
-- never sees the unfinished question, search text or caret position.
local t = require("./i18n")
local M = {}
local pageSize=4

-- Optional third column is a local panel action, never a shell command.
local commands={
    {"watch","ui_complete_watch"},
    {"scroll","ui_sources_scroll"},
    {"blocks","ui_blocks"},
    {"panes","ui_sources_panes"},
    {"templates","ui_plan_title","templates"},
    {"permissions","ui_perm_title","permissions"},
    {"find","ui_complete_find"},
    {"summarize","ui_complete_summary"},
    {"history","ui_history_title","open"},
    {"ssh","ui_complete_ssh",nil,true},
    {"cwd","ui_complete_cwd",nil,true},
    {"context","ui_complete_context"},
    {"file","ui_file_add",nil,true},
    {"range","ui_file_range",nil,true},
    {"diff","ui_file_diff"},
}

local function available(s)
    return s.modeTicket and s.phase=="idle" and not (s.checking or s.closing or s.switching or s.journal
        or s.revision or s.targetOpen or s.sourceReview or s.menu or s.picking or s.attaching or s.previewing)
end

local function trigger(draft)
    if #draft>2048 or draft:find("^%s*!") then return end
    local name=draft:match("^/([^%s/@]*)$")
    if name then return "/",name,"" end
    if draft:match("^/") then return end
    local prefix,filter=draft:match("^(.*)@([^%s@/]*)$")
    -- Never claim e-mail, scoped package versions or a URL.
    if prefix and not prefix:find("[%w_+.%%@/%-]$") then return "@",filter,prefix end
end

local function match(s,menu)
    local q=menu.query:lower()
    local list={}
    local function matches(label)
        return label:lower():find(q,1,true)
    end
    if menu.kind=="/" then
        for _,cmd in ipairs(commands) do
            local label="/"..cmd[1].."  ·  "..t(cmd[2])
            if matches(label) then
                local item={label=label,text="/"..cmd[1]..(cmd[4] and " " or ""),panel=cmd[3]}
                if cmd[1]==q then table.insert(list,1,item) else list[#list+1]=item end
            end
        end
        for _,plan in ipairs(menu.meta or {}) do
            local label=t("ui_complete_template").."  ·  "..plan.title
            if matches(label) then list[#list+1]={label=label,plan=plan} end
        end
    else
        for _,pane in ipairs(menu.meta or {}) do
            if matches(pane.label) then
                list[#list+1]={label=pane.label,text=menu.prefix.."@"..pane.id.." "}
            end
        end
    end
    menu.list=list
    s.completionRev=(s.completionRev or 0)+1
end

function M.changed(s,deliver,units)
    local old=s.completion
    s.completion=nil
    if not available(s) or #s.draft>2048 or s.cursor~=units(s.draft) then return end
    local kind,query,prefix=trigger(s.draft)
    if not kind or #query>128 or (kind=="@" and s.privacy and s.privacy.off) then return end
    local menu={kind=kind,query=query,prefix=prefix,draft=s.draft,cursor=s.cursor,
        ticket=s.modeTicket,rev=s.attachRev or 0,index=1}
    s.completion=menu
    if old and old.kind==kind and old.ticket==menu.ticket and old.rev==menu.rev then
        menu.id,menu.meta=old.id,old.meta
    else
        s.completionId=(s.completionId or 0)+1
        menu.id=s.completionId
        deliver(s,{op="suggest",kind=kind,id=menu.id,ticket=menu.ticket,rev=menu.rev})
    end
    match(s,menu)
end

local function current(s)
    local menu=s.completion
    if menu and available(s) and menu.ticket==s.modeTicket and menu.rev==(s.attachRev or 0)
        and menu.draft==s.draft and menu.cursor==s.cursor then return menu end
end

function M.receive(s,d)
    local menu=current(s)
    if menu and menu.id==d.id and menu.kind==d.kind then
        local rev=s.completionRev
        menu.meta=d.labels
        match(s,menu)
        -- Appending template titles must not invalidate an in-flight
        -- click on a command from the instant, local list.
        if menu.kind=="/" then s.completionRev=rev end
        s.cx:render()
    end
end

local function panel(s,action,plan,deliver)
    s.completion,s.hasComposer,s.draft,s.cursor=nil,false,"",0
    if action=="permissions" then
        s.attaching,s.perms,s.serial=true,true,s.serial+1
    elseif plan then
        s.switching=true
        deliver(s,{op="preview_template",ticket=s.modeTicket,rev=s.attachRev or 0,
            index=plan.index,title=plan.title,version=plan.version})
    else
        s.switching=true
        deliver(s,{op="journal",ticket=s.modeTicket,action=action})
    end
end

function M.localCommand(s,text,deliver)
    s.completion=nil
    if available(s) then
        for _,cmd in ipairs(commands) do
            if cmd[3] and text=="/"..cmd[1] then
                panel(s,cmd[3],nil,deliver)
                return true
            end
        end
    end
end

local function choose(s,menu,i,deliver,units)
    local item=menu.list[i]
    if not item then return end
    if item.panel or item.plan then return panel(s,item.panel,item.plan,deliver) end
    s.completion,s.hasComposer=nil,false
    s.draft,s.cursor=item.text,units(item.text)
end

function M.key(s,k,deliver,units)
    local menu=current(s)
    if not menu or #menu.list==0 or k.meta or k.ctrl or k.alt or k.shift then return false end
    if k.name=="escape" then s.completion=nil
    elseif k.name=="up" or k.name=="down" then
        menu.index=(menu.index-1+(k.name=="up" and -1 or 1))%#menu.list+1
        menu.moved=true
        s.completionRev=s.completionRev+1
    elseif k.name=="tab" or (k.name=="enter" and (menu.moved or
        (menu.kind=="/" and menu.list[1].text~=menu.draft and menu.list[1].text~=menu.draft.." "))) then
        choose(s,menu,menu.index,deliver,units)
    else return false end
    return true
end

function M.click(s,ev,deliver,units)
    if ev.ev~="action" or ev.act~="complete" then return false end
    local menu=current(s)
    local rev,i=tostring(ev.value):match("^(%d+):(%d+)$")
    if menu and tonumber(rev)==s.completionRev then
        if i=="0" then
            local first=math.floor((menu.index-1)/pageSize)*pageSize+1
            menu.index=first+pageSize>#menu.list and 1 or first+pageSize
            s.completionRev=s.completionRev+1
        else choose(s,menu,tonumber(i),deliver,units) end
    end
    return true
end

function M.view(s,ui)
    local menu=current(s)
    if not menu or #menu.list==0 then return end
    local first=math.floor((menu.index-1)/pageSize)*pageSize+1
    local rows={}
    local function action(i) return {click="complete="..s.completionRev..":"..i} end
    for i=first,math.min(first+pageSize-1,#menu.list) do
        local item=menu.list[i]
        rows[#rows+1]=ui.node("row",{key="row"..i,gap="xs",align="center",responsive=false},{
            ui.button(item.label,{key="choose",size="sm",variant="quiet",on=i==menu.index,
                title=item.label,actions=action(i)}),
        })
    end
    local help={ui.node("text",{grow=1,spans={ui.span(t(menu.kind=="/" and "ui_complete_keys" or "ui_complete_panes"),"muted")}})}
    if #menu.list>pageSize then
        help[#help+1]=ui.button(math.ceil(first/pageSize).." / "..math.ceil(#menu.list/pageSize).."  ›",
            {key="more",size="sm",variant="quiet",actions=action(0)})
    end
    rows[#rows+1]=ui.node("row",{key="help",gap="xs",align="center",responsive=false},help)
    return ui.node("col",{key="suggest",gap="xs"},rows)
end
return M
