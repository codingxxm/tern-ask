-- A watch has at most one one-shot rule. Matching runs locally against
-- new, sanitized rows only. Notifications carry no target or log details.
return function(tern,remote,t,rpc,groups)
local R = {}
local preset = {error="ui_watch_error", ready="ui_watch_ready", done="ui_watch_done"}

-- Accept only unambiguous monitoring requests. Free-form questions are
-- never treated as authorization to send background prompts to a model.
function R.request(q)
    local text = q:gsub("。$",""):gsub("%.$","")
    if text == "帮我盯一下这个服务，出现异常分析原因并通知我"
        or text == "帮我盯着这个日志，出现异常分析原因并通知我" then return "alert auto error" end
    text = text:gsub("^帮我盯着这个日志，",""):gsub("^帮我盯一下这个日志，","")
    if text == "等这个服务启动完成后告诉我" or text == "服务启动后通知我"
        or text:lower() == "notify me when the service is ready" then return "alert ready" end
    if text == "命令结束后通知我" or text == "命令执行完成后通知我"
        or text:lower() == "notify me when the command finishes" then return "alert done" end
    local n, word = text:match("^如果连续出现%s*(%d+)%s*次%s*(.-)，通知我$")
    if n and word ~= "" then return "alert streak "..n.." "..word end
    local keyword = text:match("^出现(.-)就通知我$") or text:match("^出现(.-)时通知我$")
        or text:match("^出现(.-)通知我$") or text:match("^notify me when I see (.+)$")
    if keyword and keyword ~= "" then
        keyword = remote.trim(keyword)
        if keyword == "错误" or keyword == "异常" or keyword:lower() == "error" then return "alert error" end
        return "alert text " .. keyword
    end
end

local function parse(arg)
    local auto = arg:sub(1,5) == "auto "
    local match = auto and arg:sub(6) or arg
    if preset[match] then return {kind=match, label=t(preset[match]), auto=auto} end
    local k = match:match("^text%s+(.+)$")
    local n,term = match:match("^streak%s+(%d+)%s+(.+)$")
    if n and tonumber(n)>=2 and tonumber(n)<=100 then k=term end
    if not k or #k>120 or not k:find("%S") or k:find("%c") or remote.context({k},"")~=k then return end
    return {kind="text", word=k:lower(), count=tonumber(n) or 1, hits=0, auto=auto,
        label=n and t("ui_watch_threshold",{count=tostring(tonumber(n)),word=k}) or k}
end

local function matches(rule,row)
    if rule.kind == "error" then return groups.level(row)==1 end
    local lower = row:lower()
    if rule.kind == "ready" then
        if groups.level(row)==1 or lower:find("not ready",1,true) or lower:find("failed",1,true) then return false end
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
    if w.deadline then w.deadline:cancel(); w.deadline=nil end
    if w.client then w.client:stop(); w.client=nil end
end

function R.stop(w)
    if w.client then w.result=t("ui_watch_cancelled") end
    cancel(w)
    w.rule, w.config=nil,false
end

function R.private(s)
    local w=s.monitor
    if not w then return end
    if w.rule then w.rule.auto=false end
    if w.client then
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

function R.configure(s,cx,value)
    local w=s.monitor
    if not w or w.stopped then return end
    if value == "rules" then w.config=not w.config; return end
    if value == "off" then
        R.dismiss(s,cx)
        R.stop(w)
        w.hit, w.result, w.matched=nil,nil,nil
        return
    end
    if value == "auto" and w.rule then
        if s.screenOff and not w.rule.auto then cx:toast("warning",t("ui_watch_private"));return end
        w.rule.auto=not w.rule.auto
        return
    end
    local rule=parse(value)
    if not rule then cx:toast("warning",t("ui_watch_rule_help"));return end
    if rule.auto and s.screenOff then cx:toast("warning",t("ui_watch_private"));return end
    if rule.kind=="done" and (s.mode=="ssh" or s.source.kind=="agent" or
        (s.destination and (s.destination.via=="ssh" or s.destination.via=="container"))) then
        cx:toast("warning",t("ui_watch_done_help"));return
    end
    R.dismiss(s,cx)
    cancel(w)
    rule.after=w.total
    w.config,w.rule,w.matched,w.hit,w.result=false,rule,nil,nil,nil
end

function R.decorate(w,view)
    view.config=w.config
    if w.rule then
        view.armed,view.auto=true,w.rule.auto
        view.rule=t("ui_watch_armed",{condition=w.rule.label}) .. " · "
            .. t(w.rule.auto and "ui_watch_auto" or "ui_watch_local")
    elseif w.matched then
        view.rule=t("ui_watch_fired",{condition=w.matched})
        view.matched,view.hit,view.result=true,w.hit and w.hit.text or nil,w.result
    end
    return view
end

function R.check(s,cx,w,first,done,refresh,lineAt,excerpt)
    local rule=w.rule
    if not rule or s.manualDest or w.stopped then return end
    local hit
    if rule.kind=="done" then
        if not done then return end
        hit=w.total
    else
        for i=math.max(first,w.first),w.total do
            if matches(rule,lineAt(w,i)) then hit=i;break end
        end
        if not hit then return end
    end
    w.rule, w.matched, w.config=nil,rule.label,false
    local lo,hi=math.max(w.first,rule.after+1,hit-3), math.min(w.total,hit+10)
    w.hit=excerpt(w,lo,hi)
    local id="ask-watch-"..s.token
    local body=t("ui_watch_notification")
    if cx.notify and cx:notify({id=id,title="Ask",body=body,pane=s.source.pane}) then w.noticeId=id
    elseif cx.session:focused()~=s.chat then cx:toast("warning",body,t("chat_resume")) end
    if rule.auto then
        if s.screenOff or not w.hit or w.gap then w.result=t("ui_watch_local_only")
        else analyze(s,cx,w,refresh) end
    end
end

return R
end
