-- A watch has at most one one-shot rule. Matching runs locally against
-- new, sanitized rows only. Notifications carry no target or log details.
local makeWindows = require("./watchwindows")
return function(tern,remote,t,rpc,groups)
local windows=makeWindows(tern,remote,t,groups)
local R = {}
local preset = {error="ui_watch_error", ready="ui_watch_ready", done="ui_watch_done"}

-- Only explicit command syntax can grant model access. More flexible language
-- yields a proposal. It never silently enables automatic analysis.
local function condition(word)
    word=remote.trim(word)
    if word=="错误" or word=="报错" or word=="异常" or word:lower()=="error" then return "error" end
    if word~="" then return "text "..word end
end

function R.request(q)
    local text=q:gsub("。$",""):gsub("%.$",""):gsub("，",",")
    local lower=text:lower()
    -- Notification verbs also introduce ordinary questions. Only intercept
    -- a future condition coupled to an explicit request for notification.
    if text:find("?",1,true) or text:find("？",1,true) or text:find("为什么",1,true)
        or text:find("怎么",1,true) or text:find("什么意思",1,true) then return end
    if lower=="analyze errors and notify me" or lower=="analyse errors and notify me" then
        return "alert auto error",true
    end
    local advanced=windows.request(text)
    if advanced then
        -- A proposal always requires confirmation. "分析" alone never
        -- grants model access, even when the condition is unambiguous.
        return "alert "..(text:find("分析",1,true) and "auto " or "")..advanced,true
    end
    if text=="等这个服务启动完成后告诉我" or text=="服务启动后通知我"
        or lower=="notify me when the service is ready" then return "alert ready" end
    if text=="命令结束后通知我" or text=="命令执行完成后通知我"
        or lower=="notify me when the command finishes" then return "alert done" end
    local when=lower:match("^notify me when ") or lower:match("^alert me when ")
        or lower:match("^if .+notify me") or lower:match("^when .+alert me")
    local before=text:match("^(.+)通知我$") or text:match("^(.+)提醒我$") or text:match("^(.+)告诉我$")
    if not when and not (before and (before:find("如果",1,true) or before:find("盯",1,true)
        or before:find("一旦",1,true) or before:match("^出现") or before:match("后$")
        or before:match("就$") or before:match("时$"))) then return end
    if text:find("不要",1,true) or lower:find("do not",1,true) or lower:find("don't",1,true) then return end
    local short=text:gsub("^帮我盯着这个日志,",""):gsub("^帮我盯一下这个日志,","")
    local n,word=short:match("^如果连续出现%s*(%d+)%s*次%s*(.-),通知我$")
    if n and word~="" then return "alert streak "..n.." "..word end
    word=short:match("^出现(.-)就通知我$") or short:match("^出现(.-)时通知我$")
        or short:match("^出现(.-)通知我$") or short:match("^notify me when I see (.+)$")
    if word and not word:find("分析",1,true) and not word:find(",",1,true) then
        local value=condition(word)
        if value then return "alert "..value end
    end
    local auto=text:find("分析",1,true) or lower:find("analy[sz]e")
    local value
    n,word=text:match("连续出现%s*(%d+)%s*次%s*([^,%s]+)")
    if n then
        word=word:gsub("就.*$",""):gsub("时.*$",""):gsub("后.*$","")
        value="streak "..n.." "..word
    elseif text:find("服务就绪",1,true) or text:find("启动完成",1,true) or lower:find("service is ready",1,true) then
        value="ready"
    elseif text:find("命令结束",1,true) or text:find("命令完成",1,true) or lower:find("command finishes",1,true) then
        value="done"
    elseif text:find("出现",1,true) then
        word=text:match("出现(.+)")
        if word then
            word=word:gsub(",.*$",""):gsub("分析.*$",""):gsub("通知我.*$",""):gsub("提醒我.*$",""):gsub("告诉我.*$","")
            word=remote.trim(word):gsub("就$",""):gsub("时$",""):gsub("后$","")
            value=condition(word)
        end
    elseif text:find("异常",1,true) or text:find("报错",1,true) or lower:find("%f[%a]errors?%f[%A]") then
        value="error"
    end
    if not value then return end
    return "alert "..(auto and "auto " or "")..value,true
end

local function parse(arg)
    local auto = arg:sub(1,5) == "auto "
    local match = auto and arg:sub(6) or arg
    if preset[match] then return {kind=match, label=t(preset[match]), auto=auto} end
    local advanced=windows.parse(match,auto)
    if advanced then return advanced end
    local k = match:match("^text%s+(.+)$")
    local n,term = match:match("^streak%s+(%d+)%s+(.+)$")
    if n and tonumber(n)>=2 and tonumber(n)<=100 then k=term end
    if not k or #k>120 or not k:find("%S") or k:find("%c") or remote.context({k},"")~=k then return end
    return {kind="text", word=k:lower(), count=tonumber(n) or 1, hits=0, auto=auto,
        label=n and t("ui_watch_threshold",{count=tostring(tonumber(n)),word=k}) or k}
end

local function matches(rule,row,decode)
    if rule.kind == "error" then return groups.level(row,decode)==1 end
    local lower = row:lower()
    if rule.kind == "ready" then
        if groups.level(row,decode)<=2 then return false end
        for _,bad in ipairs({"not ready","not listening","failed","waiting","no longer","not yet",
            "not started","unable to","stopped","shutting down","未就绪","尚未","等待","失败","已停止"}) do
            if lower:find(bad,1,true) then return false end
        end
        -- Preserve an explicit negative anywhere in the record, including
        -- nested JSON or a quoted scalar, before consulting status prose.
        local positive=false
        for value in lower:gmatch([[%f[%a]ready["']?%s*[:=]%s*["']?([%w_]+)]]) do
            if value~="true" and value~="1" then return false end
            positive=true
        end
        if lower:match("ready%s+false") or lower:match("ready%s+0%f[%D]")
            or lower:match("%f[%a]if%f[%A]") then return false end
        if positive then return true end
        return lower:find("started .- in %d[%d.]* seconds") or lower:find("ready to accept")
            or lower:find("listening on") or lower:find("listening at") or lower:find("server started")
            or lower:find("service ready") or lower:find("server ready") or lower:find("started successfully")
            or row:find("启动成功",1,true) or row:find("服务已就绪",1,true)
    end
    if rule.kind == "text" then
        if row ~= t("hidden") and lower:find(rule.word,1,true) then rule.hits=rule.hits+1
        else rule.hits=0 end
        return rule.hits>=rule.count
    end
    return false
end

function R.dismiss(s,cx)
    local w=s.monitor
    if not w or not w.noticeId then return end
    if cx and cx.remove_notification then cx:remove_notification(w.noticeId) end
    w.noticeId=nil
end

local function cancel(w)
    w.post=nil
    if w.deadline then w.deadline:cancel(); w.deadline=nil end
    if w.client then w.client:stop(); w.client=nil end
end

function R.stop(w)
    if w.client or (w.post and w.post.auto) then w.result=t("ui_watch_cancelled")
    elseif w.post then w.result=nil end
    cancel(w)
    w.rule, w.config=nil,false
end

function R.private(s)
    local w=s.monitor
    if not w then return end
    if w.rule then w.rule.auto=false end
    if w.proposal and w.proposal.auto then
        w.proposal.auto=false
        w.proposal.value=w.proposal.value:sub(6)
    end
    if w.client or (w.post and w.post.auto) then
        cancel(w)
        w.result=t("ui_watch_cancelled")
    end
end

-- Use an independent, tool-free RPC client to keep the user's chat and
-- editor intact. Only the frozen excerpt goes out, never the rule or history.
local function analyze(s,cx,w,refresh)
    local response=""
    local client
    local function finish(message,n)
        if s.dead or s.monitor~=w or not client or w.client~=client then return end
        cancel(w)
        w.result=message and message~="" and message or t("ui_watch_failed")
        if n then refresh(s,n) end
    end
    local handlers={
        text=function(delta)
            if #response+#delta<=12000 then response=response..delta end
        end,
        done=function(n) finish(response,n) end,
        error=function(_,n) finish(nil,n) end,
        cancel=function(_,n) finish(nil,n) end,
        tool=function(_,_,n) finish(nil,n) end,
    }
    local ok
    ok,client=pcall(rpc.start,handlers,cx.settings:get("carly.model"),"chat",true)
    if not ok or not client then w.result=t("ui_watch_failed");return end
    w.client=client
    w.result=t("ui_watch_working")
    w.deadline=tern.timer(90000,function(n) finish(nil,n) end)
    local data={mode="chat",terminalBusy=true,question=t("ui_watch_analyze"),
        screen=w.hit.text,screenSource="watch",watchAlert=true}
    if not client:prompt("Terminal question (JSON)\n"..tern.json.encode(data),true) then finish(nil,cx) end
end

-- Validation must precede monitor startup, which discards a stopped sample.
function R.validate(s,cx,value)
    if value=="rules" or value=="more" or value=="off" then return value end
    if value=="auto" and s.monitor and s.monitor.rule then
        if s.screenOff and not s.monitor.rule.auto then cx:toast("warning",t("ui_watch_private"));return end
        return value
    end
    local rule=parse(value)
    if not rule then cx:toast("warning",t("ui_watch_rule_help"));return end
    if rule.auto and s.screenOff then cx:toast("warning",t("ui_watch_private"));return end
    if rule.kind=="done" and (s.mode=="ssh" or s.source.kind=="agent" or
        (s.destination and (s.destination.via=="ssh" or s.destination.via=="container"))) then
        cx:toast("warning",t("ui_watch_done_help"));return
    end
    return rule
end

function R.arm(w,rule,cx,lineAt)
    if rule.smart and not windows.arm(w,rule,lineAt) then
        cx:toast("warning",t("ui_watch_no_baseline"))
        return
    end
    rule.after,rule.hits,rule.incomplete=w.total,0,false
    return true
end

function R.configure(s,cx,value,synchronize,lineAt)
    local w=s.monitor
    if not w or w.stopped then return end
    if value == "rules" then w.config=not w.config; return end
    if value == "more" then w.config=w.config=="more" and true or "more"; return end
    if value == "off" then
        R.dismiss(s,cx)
        R.stop(w)
        w.hit, w.result, w.matched,w.outcome=nil,nil,nil,nil
        return
    end
    local function arm(rule)
        return synchronize() and R.arm(w,rule,cx,lineAt)
    end
    if value == "auto" and w.rule then
        if not w.rule.auto and not arm(w.rule) then return end
        w.rule.auto=not w.rule.auto
        return
    end
    local rule=value
    if not arm(rule) then return end
    R.dismiss(s,cx)
    cancel(w)
    w.outcome=nil
    w.config,w.rule,w.matched,w.hit,w.result=false,rule,nil,nil,nil
end

function R.decorate(w,view)
    view.config=w.config
    if w.rule then
        view.armed,view.auto=true,w.rule.auto
        view.rule=t("ui_watch_armed",{condition=w.rule.label}) .. " · "
            .. t(w.rule.incomplete and w.rule.auto and "ui_watch_local_only" or w.rule.auto and "ui_watch_auto" or "ui_watch_local")
    elseif w.outcome then
        view.rule=w.outcome
    elseif w.matched then
        view.rule=t("ui_watch_fired",{condition=w.matched})
        view.matched,view.hit,view.result=true,w.hit and w.hit.text or nil,w.result
    end
    return view
end

local function notify(s,cx,w,body)
    local id="ask-watch-"..s.token
    if cx.notify and cx:notify({id=id,title="Ask",body=body,pane=s.source.pane}) then w.noticeId=id
    elseif cx.session:focused()~=s.chat then cx:toast("warning",body,t("chat_resume")) end
end

-- Smart alerts notify immediately. Delay optional analysis for up to three
-- more rows or three seconds, capturing only the authorized filtered range.
local function complete(s,cx,w,p,done,refresh,lineAt,excerpt)
    if p.lo<w.first or p.incomplete or (p.auto and s.screenOff) then
        w.post=nil
        w.result=p.auto and t("ui_watch_local_only") or nil
        return
    end
    local hi=math.min(w.total,p.hit+3)
    w.hit=excerpt(w,p.lo,hi)
    if not done and tern.now()<p.expires and hi<p.hit+3 then
        w.post=p
        w.result=t("ui_watch_following")
        return
    end
    w.post,w.result=nil,nil
    if p.auto and w.hit then analyze(s,cx,w,refresh) end
end

function R.check(s,cx,w,first,done,refresh,lineAt,excerpt)
    if s.manualDest or w.stopped then return end
    if w.post then return complete(s,cx,w,w.post,done,refresh,lineAt,excerpt) end
    local rule=w.rule
    if not rule then return end
    first=math.max(first,w.first,rule.after+1)
    local hit
    if rule.smart then
        local outcome,inform
        hit,outcome,inform=windows.check(w,rule,first,lineAt,matches)
        if outcome then
            w.rule,w.outcome,w.config=nil,outcome,false
            if inform then notify(s,cx,w,t("ui_watch_insufficient")) end
            return
        end
    elseif rule.kind=="done" then
        if not done then return end
        hit=w.total
    else
        for i=first,w.total do
            if matches(rule,lineAt(w,i),w.decode) then hit=i;break end
        end
    end
    if not hit then return end
    w.rule,w.matched,w.config,w.proposal=nil,rule.label,false,nil
    local lo=math.max(w.first,rule.after+1,hit-3)
    local hi=rule.kind=="timeout" and hit or math.min(w.total,hit+10)
    w.hit=excerpt(w,lo,hi)
    notify(s,cx,w,t("ui_watch_notification"))
    if rule.auto and (s.screenOff or not w.hit or rule.incomplete or lineAt(w,hit)=="ERROR "..t("hidden")) then
        w.result=t("ui_watch_local_only")
    elseif rule.smart and rule.kind~="timeout" and not rule.incomplete then
        complete(s,cx,w,{lo=lo,hit=hit,expires=tern.now()+3000,auto=rule.auto},done,refresh,lineAt,excerpt)
    elseif rule.auto then analyze(s,cx,w,refresh) end
end

return R
end
