-- Explicitly selected snapshots from other terminals. Enumerating candidates
-- inspects pane metadata only. Reads happen solely on the local preview click.
local t = require("./i18n")
local remote = require("./remote")
local target = require("./target")
local M = {}
local maxSelected, perPage = 4, 5

-- Use safe, short tab aliases or SSH destinations. Never use a raw terminal
-- title (it may contain line input), the login command, or a directory.
local function name(value)
    if type(value) ~= "string" or #value > 42 or not value:find("%S") or not utf8.len(value)
        or value:find("[%c%s@/\\:;<>|&%[%]{}\"'=]") then return nil end
    if remote.context({value},"") ~= value then return nil end
    return value
end

function M.mentions(q)
    if not q:find("@",1,true) then return nil end
    local refs = {}
    for pos, ref in q:gmatch("()@([^%s@]+)") do
        -- Preserve user@host and e-mail addresses. Numeric mentions can
        -- abut Chinese prose, e.g. 对比@10和@12.
        if pos==1 or not q:sub(pos-1,pos-1):find("[%w_.%-]") then
            ref = ref:match("^(%d+)和") or ref:match("^(%d+)的") or ref:match("^(%d+)与")
                or ref:gsub("[,.:!?]+$",""):gsub("，$",""):gsub("。$",""):gsub("？$","")
            if name(ref) then table.insert(refs,ref:lower()) end
        end
    end
    if #refs > 0 then return refs end
end

function M.matches(proof,refs)
    if not proof or not proof.names then return false end
    for _, ref in ipairs(refs) do
        if not proof.names[ref] then return false end
    end
    return true
end

local function refresh(r)
    local first = r.offset+1
    local choices = {}
    for i=first,math.min(#r.list,r.offset+perPage) do
        local item = r.list[i]
        table.insert(choices,{action="srcpick"..i, label=(item.checked and "✓ " or "+ ")..item.label})
    end
    local count = #r.proof.panes
    r.view = {panes=true, choices=choices, back=r.offset>0, more=r.offset+perPage<#r.list,
        selected=count, title=t("ui_sources_count",{count=tostring(count), limit=tostring(maxSelected)})}
end

local function bind(r)
    local proof = r.proof
    proof.panes, proof.names = {}, {}
    for _, item in ipairs(r.list) do
        if item.checked then
            local data = item.meta
            table.insert(proof.panes,data)
            proof.names[tostring(data.id)] = true
            if item.alias then proof.names[item.alias:lower()] = true end
        end
    end
    refresh(r)
end

function M.open(s,cx,refs,observe)
    local r = {list={}, offset=0, proof={epoch=s.routeEpoch, ticket=s.modeTicket}}
    local tabs = {}
    for _, tab in ipairs(cx.session:tabs()) do tabs[tab.id]=name(tab.name) end
    local ids = {}
    for _, p in ipairs(cx.session:panes()) do
        if remote.terminal(p) and not p.parked and type(p.pane)=="number" then
            local meta = observe(cx,p.pane)
            if meta then
                local dest = target.parse(meta.line)
                local alias = tabs[p.tab] or (dest and name(dest.host:match("([^@]+)$")))
                local program = name((p.program or ""):match("[^/\\]+$"))
                local label = "@"..meta.id.." · "..(alias or program or t("ui_sources_terminal"))
                if p.pane == s.source.pane then label = label.." · "..t("ui_sources_current") end
                local item = {label=label, alias=alias, meta=meta}
                table.insert(r.list,item)
                ids[tostring(meta.id)]=item
                if alias and not alias:match("^%d+$") then
                    local ref = alias:lower()
                    if ids[ref] ~= nil then ids[ref] = false else ids[ref] = item end
                end
            end
        end
    end
    if #r.list==0 then return nil,"ui_sources_missing" end
    table.sort(r.list,function(a,b) return a.meta.id < b.meta.id end)
    local warning
    if refs then
        local n = 0
        for _,ref in ipairs(refs) do
            local item = ids[ref]
            if not item then
                warning="ui_sources_ambiguous"
            elseif not item.checked and n < maxSelected then
                item.checked, n = true, n+1
            elseif not item.checked then
                warning="ui_sources_limit"
            end
        end
    end
    bind(r)
    return r,warning
end

local function preview(r,cx,scoped)
    local n = #r.proof.panes
    if n==0 then return "ui_sources_pick" end
    local chunks, clipped = {}, false
    local cap = math.min(8000,math.floor(11500/n))
    for _,item in ipairs(r.list) do
        if item.checked then
            local p = item.meta
            local data = cx.session:read(p.id,{scrollback=false,lines=60,max_chars=8000})
            if not data or data.surface or type(data.lines)~="table" then return "ui_sources_missing" end
            local filtered, isolated = scoped(data.lines,p.line)
            local text, cut = remote.context(filtered,"",60,cap)
            clipped = clipped or isolated
            if not text:find("%S") then return "ui_sources_missing" end
            clipped = clipped or cut or (data.more or 0)>0
            table.insert(chunks,"["..item.label.."]\n"..text)
        end
    end
    local body = table.concat(chunks,"\n\n")
    local _, lines = body:gsub("\n","")
    r.view = {panes=true,title=t("ui_sources_compare",{count=tostring(n)}),
        preview={kind="panes",text=body,count=lines+1,clipped=clipped}}
end

function M.action(r,cx,action,scoped)
    local i = tonumber(action:match("^srcpick(%d+)$"))
    if i and r.list[i] and not r.view.preview and i>r.offset and i<=r.offset+perPage then
        local item = r.list[i]
        if not item.checked and #r.proof.panes>=maxSelected then return "ui_sources_limit" end
        item.checked = not item.checked
        bind(r)
    elseif action=="srcread" and not r.view.preview then
        return preview(r,cx,scoped)
    else
        if action=="srcback" and r.view.back then r.offset=r.offset-perPage end
        if action=="srcmore" and r.view.more then r.offset=r.offset+perPage end
        refresh(r)
    end
end

return M
