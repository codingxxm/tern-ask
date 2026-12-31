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

-- Prefer a complete known alias, including non-ASCII names, before
-- stripping adjacent Chinese prose. Unknown @annotations stay in chat.
function M.mentions(q, cx, explicit, known)
    if not q:find("@",1,true) then return nil end
    local aliases = {}
    local function add(value)
        local key = name(value)
        if key then aliases[key:lower()]=true end
    end
    -- Recognize aliases from the preview even if a tab was renamed or
    -- closed between approval and submission. Never downgrade a stale
    -- reference into an ordinary question with unrelated evidence.
    for alias in pairs(known or {}) do aliases[alias] = true end
    if cx and cx.session.tabs and cx.session.panes then
        for _,tab in ipairs(cx.session:tabs()) do add(tab.name) end
        for _,p in ipairs(cx.session:panes()) do
            if remote.terminal(p) and not p.parked then
                local dest = target.parse(remote.running(p))
                if dest then add(dest.host:match("([^@]+)$")) end
            end
        end
    end
    local refs = {}
    for pos, raw in q:gmatch("()@([^%s@]+)") do
        if pos==1 or not q:sub(pos-1,pos-1):find("[%w_.%-]") then
            local word, ref = raw:lower(), nil
            for key in pairs(aliases) do
                if word:sub(1,#key)==key and not word:sub(#key+1,#key+1):find("[%w_%.%-]")
                    and (not ref or #key>#ref) then ref=key end
            end
            local token = word:match("^([%w_%.%-]+)")
            if token then token=token:gsub("%.+$","") end
            if not ref and token and (token:match("^%d+$") or aliases[token]) then ref=token end
            if not ref and (not cx or explicit) then ref=token or word end
            if name(ref) then table.insert(refs,ref) end
        end
    end
    if #refs > 0 then return refs end
end

function M.matches(proof,refs)
    if not proof or not proof.names then return false end
    -- Match the current frozen parts only. Even the original question
    -- must be checked again after a preview edit or a removal.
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

local function index(proof, id, alias)
    proof.names[tostring(id)] = true
    if alias and not alias:match("^%d+$") then proof.names[alias:lower()] = true end
end

local function bind(r)
    local proof = r.proof
    proof.panes, proof.names = {}, {}
    for _, item in ipairs(r.list) do
        if item.checked then
            local data = item.meta
            table.insert(proof.panes,data)
            index(proof, data.id, item.alias)
        end
    end
    refresh(r)
end

function M.open(s,cx,refs,observe)
    local r = {list={}, offset=0, proof={epoch=s.routeEpoch, ticket=s.modeTicket}}
    r.proof.aliases = {}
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
                    r.proof.aliases[ref] = true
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

-- Only this filtered text and the removable IDs are shared with the UI.
-- Keep captured parts in the controller so removing one never re-reads
-- or changes another pane that has since scrolled.
local function combine(proof)
    local tags, chunks, clipped, start = {}, {}, false, 1
    for _,p in ipairs(proof.panes) do
        local part=proof.parts[p.id]
        table.insert(chunks,part.text)
        local _,breaks=part.text:gsub("\n","")
        table.insert(tags,{id=tostring(p.id),label=part.alias or tostring(p.id),
            first=start+1,last=start+breaks})
        start=start+breaks+2
        clipped = clipped or part.clipped
    end
    local body=table.concat(chunks,"\n\n")
    local _, lines = body:gsub("\n","")
    return {kind="panes",text=body,count=lines+1,clipped=clipped,tags=tags}
end

function M.remove(proof,id)
    for i,p in ipairs(proof.panes) do
        if p.id==id then
            local alias=proof.parts[id].alias
            if alias and not alias:match("^%d+$") then
                proof.removed=proof.removed or {}
                proof.removed[alias:lower()]=true
            end
            table.remove(proof.panes,i)
            proof.parts[id]=nil
            proof.names={}
            for _,kept in ipairs(proof.panes) do index(proof,kept.id,proof.parts[kept.id].alias) end
            -- A removed name can also belong to a different pane.
            -- Request a fresh review before resolving it to a survivor.
            for label in pairs(proof.removed or {}) do proof.names[label]=nil end
            if #proof.panes==0 then return {kind="none",readOnly=true} end
            return combine(proof)
        end
    end
end

local function preview(r,cx,scoped)
    local n = #r.proof.panes
    if n==0 then return "ui_sources_pick" end
    local parts = {}
    local cap = math.min(8000,math.floor(11500/n))
    for _,item in ipairs(r.list) do
        if item.checked then
            local p = item.meta
            local data = cx.session:read(p.id,{scrollback=false,lines=60,max_chars=8000})
            if not data or data.surface or type(data.lines)~="table" then return "ui_sources_missing" end
            local filtered, isolated, identity = scoped(data.lines,p.line,p)
            local text, cut = remote.context(filtered,"",60,cap)
            if not text:find("%S") then return "ui_sources_missing" end
            parts[p.id]={text="["..item.label.."]\n"..text,alias=item.alias,identity=identity,
                clipped=isolated or cut or (data.more or 0)>0}
        end
    end
    r.proof.parts=parts
    r.view = {panes=true,title=t("ui_sources_compare",{count=tostring(n)}),preview=combine(r.proof)}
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
        r.proof.parts=nil
        refresh(r)
    end
end

return M
