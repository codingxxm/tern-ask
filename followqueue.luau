-- Pending questions stay in this block. Only one can cross the controller
-- boundary at a time, after both sides verify the same completed turn.
return function(ui, t, panes, remote, deliver, units)
    local M = {}
    local function list(s)
        s.followups = s.followups or {}
        return s.followups
    end

    function M.composing(s)
        return (s.phase=="running" or s.phase=="working") and s.followToken
            and not (s.stopping or s.checking or s.dispatching)
    end

    function M.clear(s)
        s.followups,s.paused,s.showQueue,s.dispatching,s.pinNext=nil,nil,nil,nil,nil
    end

    local function changed(s)
        s.queueVersion=(s.queueVersion or 0)+1
        if #list(s)==0 then s.paused,s.showQueue=nil,nil end
    end

    -- A branch or a failed model launch may displace local input. Retain
    -- only the text, never tickets or frozen material from an older turn.
    function M.park(s,text)
        if not text or text=="" then return end
        s.followId=(s.followId or 0)+1
        table.insert(list(s),{text=text,id=tostring(s.followId),stale=true})
        s.paused=true
        changed(s)
    end

    function M.add(s,text)
        if remote.largeText(text) then return s.cx:toast("warning",t("ui_wait_file")) end
        if #text>32768 or not text:find("%S") then return false end
        if text:match("^%s*!?%s*/") or panes.mentions(text,{session={}}) then
            return s.cx:toast("warning",t("ui_follow_plain"))
        end
        local rows=list(s)
        if #rows>=5 then return s.cx:toast("warning",t("ui_queue_full")) end
        local pin=s.pinNext and not text:match("^%s*!") and not (s.privacy and s.privacy.off)
        s.followId=(s.followId or 0)+1
        local item={text=text,id=tostring(s.followId),token=s.followToken,rev=s.attachRev,
            mode=s.mode,target=s.target,pin=pin}
        table.insert(rows,item)
        if pin then deliver(s,{op="freeze",key=item.id,turn=item.token,rev=item.rev}) end
        s.draft,s.cursor,s.hasComposer,s.pinNext="",0,false,nil
        changed(s)
    end

    local function usable(s,item)
        return not item.stale and item.token and item.token==s.followToken and s.mode==item.mode
            and s.target==item.target and s.attachRev==item.rev and not (s.stopping or s.checking)
    end

    local function dispatch(s)
        local rows=list(s)
        local first=rows[1]
        if not first or s.dispatching or s.paused or s.phase~="idle" or not s.readyForFollow
            or not usable(s,first) then return end
        s.phase,s.dispatching,s.hasComposer="working",table.remove(rows,1),false
        changed(s)
        deliver(s,{op="ask",text=first.text,attachRev=first.rev,followToken=first.token,
            frozen=first.pin and first.id or nil})
    end

    function M.update(s,d)
        local rows=list(s)
        if s.pinTurn~=d.followToken or d.phase=="idle" or d.phase=="lost" then s.pinNext=nil end
        s.pinTurn=d.followToken
        s.readyForFollow=d.followReady
        local sent=s.dispatching
        if sent then
            if d.phase=="idle" or d.phase=="lost" then
                -- A stale ticket or missing frozen sample rejected dispatch.
                if s.draft~=sent.text then table.insert(rows,1,sent) end
                s.paused=true
                sent.stale=true
            elseif d.followToken and sent.token~=d.followToken and sent.mode==d.mode
                and sent.target==d.target and d.attachRev==sent.rev+1 then
                for _,row in ipairs(rows) do
                    if row.token==sent.token and row.rev==sent.rev and not row.stale then
                        row.token,row.rev=d.followToken,d.attachRev
                    end
                end
            else return end
            s.dispatching=nil
            changed(s)
        end
        if #rows==0 then return end
        local invalid=false
        for _,row in ipairs(rows) do
            if not usable(s,row) or d.phase=="lost" or (d.phase=="idle" and not d.followReady) then
                if not row.stale then invalid=true end
                row.stale=true
                s.paused=true
            end
        end
        if invalid then
            changed(s)
            s.cx:toast("warning",t("ui_follow_changed"))
        end
        dispatch(s)
    end

    local function drop(s,item)
        if item.pin then deliver(s,{op="unfreeze",key=item.id}) end
    end

    local function edit(s,index)
        if s.draft~="" then return s.cx:toast("warning",t("ui_watch_draft")) end
        local rows=list(s)
        local row=table.remove(rows,index)
        drop(s,row)
        s.draft,s.cursor,s.hasComposer=row.text,units(row.text),false
        if #rows>0 then s.paused=true end
        changed(s)
    end

    function M.action(s,ev)
        local a=ev.act
        if not a or (a~="unqueue" and not a:match("^fq_")) then return false end
        local rows=list(s)
        if s.dispatching or s.closing or s.phase=="approval" then return true end
        if a=="fq_drag" and s.showQueue then
            local id=type(ev.item)=="string" and ev.item:match("pending(%d+)$")
            local to=tonumber(ev.value)
            if id and to and to%1==0 and to>=0 and to<#rows then
                for i,v in ipairs(rows) do
                    if v.id==id then
                        local row=table.remove(rows,i)
                        table.insert(rows,to+1,row)
                        changed(s)
                        break
                    end
                end
            end
            return true
        end
        if ev.value~=tostring(s.queueVersion or 0) then return true end
        if a=="fq_pin" and M.composing(s) then s.pinNext=not s.pinNext; changed(s)
        elseif #rows>0 then
            if a=="unqueue" then edit(s,1)
            elseif a=="fq_toggle" then s.showQueue=not s.showQueue; changed(s)
            elseif a=="fq_pause" then
                if s.paused and not usable(s,rows[1]) then
                    s.cx:toast("warning",t("ui_follow_changed"))
                else s.paused=not s.paused; changed(s); dispatch(s) end
            elseif s.showQueue then
                local op,num=a:match("^fq_(%a+)(%d+)$")
                local index=tonumber(num)
                if not index or not rows[index] then return true end
                if op=="remove" then drop(s,table.remove(rows,index));changed(s)
                elseif op=="edit" then edit(s,index)
                else
                    local other=index+(op=="up" and -1 or 1)
                    if rows[other] then
                        rows[index],rows[other]=rows[other],rows[index]
                        changed(s)
                    end
                end
            end
        end
        return true
    end

    local function control(s,label,act,title)
        return ui.button(label,{key=act,size="sm",variant="quiet",title=title,
            actions={click=act.."="..tostring(s.queueVersion or 0)}})
    end
    local function preview(text)
        return (text:sub(1,(utf8.offset(text,36) or #text+1)-1):gsub("%s+"," "))
    end

    -- A single compact control in the dock. The expanded list scrolls
    -- with the conversation, never with the approval buttons.
    function M.controls(s,buttons)
        local rows=list(s)
        if #rows>0 then
            local count=t(s.paused and "ui_queue_paused" or "ui_queued").." "..#rows
            table.insert(buttons,control(s,count..(s.showQueue and " ▴" or " ▾"),"fq_toggle",preview(rows[1].text)))
            if #rows==1 and not s.showQueue then
                table.insert(buttons,control(s,t("ui_unqueue"),"unqueue"))
            end
        end
        if M.composing(s) and not (s.privacy and s.privacy.off) and not s.draft:match("^%s*!") then
            table.insert(buttons,control(s,t(s.pinNext and "ui_queue_pin" or "ui_queue_live"),"fq_pin",t("ui_queue_when")))
        end
    end

    function M.panel(s,items)
        if not s.showQueue or s.phase=="approval" then return end
        local rows=list(s)
        local controls={control(s,t(s.paused and "ui_queue_resume" or "ui_queue_pause"),"fq_pause")}
        if s.paused and rows[1] and rows[1].stale then
            controls={ui.badge(t("ui_queue_check"),"muted")}
        end
        table.insert(items,ui.node("row",{key="manage",gap="xs"},controls))
        local body={}
        for i,v in ipairs(rows) do
            local kind=v.pin and "ui_queue_pin" or v.text:match("^%s*!") and "ui_attach_none" or "ui_queue_live"
            local options={ui.node("text",{grow=1,wrap="char",spans={
                ui.span(i..". "..preview(v.text).."  "),ui.span(t(kind),"muted")}})}
            if i>1 then table.insert(options,control(s,"↑","fq_up"..i,t("ui_queue_up"))) end
            if i<#rows then table.insert(options,control(s,"↓","fq_down"..i,t("ui_queue_down"))) end
            table.insert(options,control(s,t("ui_queue_edit"),"fq_edit"..i))
            table.insert(options,control(s,"×","fq_remove"..i,t("ui_queue_remove")))
            table.insert(body,ui.node("row",{key="pending"..v.id,align="center",gap="xs",wrap=true,responsive=false},options))
        end
        table.insert(items,ui.node("col",{key="pending",gap="xs",drag="fq_drag"},body))
    end
    return M
end
