-- Local command history from OSC 133. Remember only bounded fingerprints and
-- exit metadata. Read output only when the user opens this pane's picker.
local t = require("./i18n")
local detect = require("./detect")
local remote = require("./remote")
local groups = require("./watchgroups")
local tern = require("tern")
local M = {}
local recent, limit, perPage, serial = {}, 32, 4, 0

local function eligible(cmd)
    return cmd ~= "" and #cmd<=460 and not cmd:find("[%c]")
        and not detect.isContainerCommand(cmd) and not remote.boundary(cmd,"")
        and remote.context({cmd},"")==cmd
end

function M.observe(ev,closed,hash)
    local pane=ev.pane
    if not pane then return end
    local cmd=type(ev.line)=="string" and remote.trim(ev.line) or ""
    if closed or type(ev.status)~="number" or not eligible(cmd) then
        recent[pane]=nil
        return
    end
    local log=recent[pane] or {}
    serial=serial+1
    table.insert(log,{digest=hash(cmd),status=ev.status,at=os.date("%H:%M:%S"),seq=serial})
    if #log>limit then table.remove(log,1) end
    recent[pane]=log
end

-- Walk backwards from a verified local prompt, pairing command events with
-- their printed echoes in order. A missing boundary ends the usable suffix.
local function collect(meta,lines,hash)
    local log=recent[meta.id] or {}
    local cmd=remote.trim(meta.last or "")
    if type(meta.status)~="number" or not eligible(cmd) then return {} end
    local event=log[#log]
    if not event or event.digest~=hash(cmd) or event.status~=meta.status then
        log={{digest=hash(cmd),status=meta.status}}
    end
    local list, last, index={},#lines,#log
    while last>0 and not lines[last]:find("%S") do last=last-1 end
    if last==0 or not (lines[last]:match("[$#%%]%s*$") or lines[last]:match("❯%s*$"))
        or detect.extractPromptCommand(lines[last]) then return list end
    for i=last-1,1,-1 do
        local item=detect.extractPromptCommand(lines[i])
        if item then
            local record=log[index]
            if not record or not eligible(item.cmd) or record.digest~=hash(item.cmd) then break end
            local output={}
            for j=i+1,last-1 do output[#output+1]=lines[j] end
            local body, clipped=remote.context(output,"",96,4400)
            table.insert(list,{time=record.at, command=item.cmd, status=record.status,
                body=body, clipped=clipped, order=record.seq or index, seq=record.seq})
            last,index=i,index-1
        elseif lines[i]:match("^%s*[%a_]*>%s") or lines[i]:match("[$#%%]%s*$")
            or lines[i]:match("❯%s*$") then break end
    end
    return list
end

local function stats(body)
    local codes,errors,seen={}, {}, {}
    for line in body:gmatch("[^\n]+") do
        if not line:find(t("hidden"),1,true) then
            local code=line:match("HTTP/[%d.]+%s+([1-5]%d%d)%f[%D]")
                or line:lower():match('%f[%a]status["%s:=]+([1-5]%d%d)%f[%D]')
            if code and not seen[code] then
                seen[code]=true
                if #codes<6 then table.insert(codes,code) end
            end
            if groups.level(line,tern.json.decode)==1 then
                errors[line]=true
            end
        end
    end
    return #codes>0 and table.concat(codes,", ") or "—",errors
end

local function compare(a,b)
    local before, old=stats(a.body)
    local after, new=stats(b.body)
    local added, gone=0,0
    for value in pairs(new) do if not old[value] then added=added+1 end end
    for value in pairs(old) do if not new[value] then gone=gone+1 end end
    return t("ui_blocks_diff",{a=tostring(a.status),b=tostring(b.status),before=before,after=after,
        added=tostring(added),gone=tostring(gone)})
end

local function display(b)
    return (b.time and b.time.."  " or "").."exit "..b.status.."  $ "..b.command
end

local function update(r)
    local choices={}
    for i=r.offset+1,math.min(#r.blocks,r.offset+perPage) do
        local picked=r.first==i or r.second==i
        local row=display(r.blocks[i])
        if #row>90 then row=row:sub(1,(utf8.offset(row,0,90) or 91)-1).."…" end
        table.insert(choices,{action="srcblock"..i,label=(picked and "✓ " or "").."#"..i,detail=row})
    end
    local view={blocks=true,choices=choices,title=t("ui_blocks_title"),back=r.offset>0,more=r.offset+perPage<#r.blocks}
    local a,b=r.blocks[r.first],r.blocks[r.second]
    view.pin=r.pin~=nil
    view.allowPin=a and not b and a.seq~=nil and not r.pin
    if a then
        if b and a.order>b.order then a,b=b,a end
        local text=display(a).."\n"..a.body
        if b then text=compare(a,b).."\n\n"..text.."\n\n"..display(b).."\n"..b.body end
        local _,count=text:gsub("\n","")
        view.preview={kind="blocks",text=text,count=count+1,clipped=a.clipped or (b and b.clipped) or false}
    end
    r.view=view
end

function M.open(s,cx,meta,scoped)
    local bg=s.detected and s.detected.background
    if not meta or s.manualDest or not bg or bg.kind~="local" or meta.kind~="terminal"
        or not meta.promptReady or meta.busy or meta.line~="" then return nil,"ui_blocks_missing" end
    local data=cx.session:read(meta.id,{scrollback=true,lines=2000,max_chars=64000})
    if not data or data.surface or type(data.lines)~="table" then return nil,"ui_blocks_missing" end
    local rows=remote.outputRows(data.lines,true,false,"")
    if rows~=data.lines then rows[#rows+1]="$" end -- editor removed above
    local lines=scoped(rows,"")
    local blocks=collect(meta,lines,tern.sha256)
    if #blocks==0 then return nil,"ui_blocks_missing" end
    local r={blocks=blocks,offset=0,proof={panes={meta},epoch=s.routeEpoch,ticket=s.modeTicket}}
    -- A baseline is held only in the current chat. Never follow it
    -- across a login, unknown command boundary, cwd or shell change.
    local pin=s.blockPin
    if pin and pin.history==recent[meta.id] and pin.identity==bg.identity and pin.cwd==meta.cwd
        and pin.reset==s.reset and blocks[1].seq then
        for i,b in ipairs(blocks) do
            if b.seq==pin.block.seq then r.pin=i; break end
        end
        if not r.pin then
            table.insert(blocks,pin.block)
            r.pin=#blocks
        else blocks[r.pin]=pin.block end
        r.first=r.pin
    else s.blockPin=nil end
    update(r)
    return r
end

function M.action(s,r,action)
    local i=tonumber(action:match("^srcblock(%d+)$"))
    if action=="srcpin" and r.view.allowPin then
        local meta=r.proof.panes[1]
        s.blockPin={block=r.blocks[r.first],history=recent[meta.id],cwd=meta.cwd,
            identity=s.detected.background.identity,reset=s.reset}
        r.pin=r.first
    elseif action=="srcunpin" and r.pin then
        if r.first==r.pin then r.first,r.second=r.second,nil end
        r.pin,s.blockPin=nil,nil
    elseif i and r.blocks[i] and i>r.offset and i<=r.offset+perPage then
        if r.pin==i then return end
        if r.first==i then r.first,r.second=r.second,nil
        elseif r.second==i then r.second=nil
        elseif not r.first then r.first=i
        elseif not r.second then r.second=i
        else return "ui_blocks_max" end
    elseif action=="srcback" and r.view.back then r.offset=r.offset-perPage
    elseif action=="srcmore" and r.view.more then r.offset=r.offset+perPage
    else return end
    update(r)
end

return M
