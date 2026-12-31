-- Additional one-shot conditions share the monitor timer, receipt clock and
-- sanitized ring. No terminal reads, model access or background timers here.
return function(tern,remote,t,groups)
local W = {}
local numerals={["一"]=1,["二"]=2,["两"]=2,["三"]=3,["四"]=4,["五"]=5,
    ["六"]=6,["七"]=7,["八"]=8,["九"]=9,["十"]=10}

-- Recognize complete requests. Keep ordinary questions in the conversation.
-- Every match is a proposal, including proposals for local-only rules.
function W.request(text)
    local q=text:gsub("%s+",""):gsub("^帮我盯着,",""):gsub("^帮我盯着这个日志,","")
    local en=text:lower()
    if q=="服务恢复以后通知我" or q=="服务恢复后通知我" or q=="服务恢复后提醒我"
        or en=="notify me when the service recovers" then return "recovery" end
    if q=="这个错误再出现时,把前后日志一起分析下" or q=="这个错误再出现时,把前后日志一起分析一下"
        or q=="这个错误再出现时通知我" or en=="notify me when this error recurs" then return "repeat" end
    local threshold,minutes=en:match("^notify me after (%d+) matching errors in (%d+) minutes$")
    if threshold then return "window "..minutes.."m "..threshold.." same" end
    local timeout=en:match("^notify me if the service is not ready in (%d+) minutes$")
    if timeout then return "timeout "..timeout.."m" end
    local fresh=en:match("^watch for new errors for (%d+) minutes$")
    if fresh then return "new "..fresh.."m" end
    local n,rest=q:match("^(.-)分钟(.+)$")
    local unit="m"
    if not n then n,rest=q:match("^(.-)秒(.+)$"); unit="s" end
    if not n then return end
    n=n:gsub("^接下来",""):gsub("^如果","")
    local count=numerals[n] or n:match("^%d+$")
    if not count then return end
    local duration=tostring(count)..unit
    if rest=="看看有没有新的异常类型" or rest=="内出现新异常就通知我"
        or rest=="内有新错误就通知我" then return "new "..duration end
    if rest=="还没启动成功就告诉我" or rest=="内还没看到ready就提醒我" or rest=="内还没看到ready就提醒"
        or rest=="还没启动成功就通知我" or rest=="内未就绪就通知我" then return "timeout "..duration end
    local repeated=rest:match("^内同类异常累计(%d+)次$") or rest:match("^内同类异常累计(%d+)次就通知我$")
    if repeated then return "window "..duration.." "..repeated.." same" end
    local times,term=rest:match("^内出现(%d+)次(.+)就通知我$")
    if not times then times,term=rest:match("^内出现(%d+)次(.+)就提醒我$") end
    if times then
        if term=="同类异常" or term=="相同错误" then term="same" end
        if term=="错误" or term=="异常" then term="error" end
        return "window "..duration.." "..times.." "..term
    end
end

function W.parse(value,auto)
    if value=="repeat" or value=="recovery" then
        return {kind=value,label=t(value=="repeat" and "ui_watch_repeat" or "ui_watch_recovery"),
            smart=true,auto=auto}
    end
    local kind,duration,tail=value:match("^(%a+)%s+(%d+[sm])(.*)$")
    if not kind then return end
    local seconds=tonumber(duration:sub(1,-2))*(duration:sub(-1)=="m" and 60 or 1)
    if seconds<1 or seconds>3600 then return end
    local r={kind=kind,ms=seconds*1000,smart=true,auto=auto}
    if kind=="window" then
        local count,word=tail:match("^%s+(%d+)%s+(.+)$")
        if not count or tonumber(count)<2 or tonumber(count)>100 or #word>120 or not word:find("%S")
            or word:find("%c") or remote.context({word},"")~=word then return end
        r.count,r.word=tonumber(count),word:lower()
        local name=r.word=="same" and t("ui_watch_same") or r.word=="error" and t("ui_watch_error") or word
        r.label=t("ui_watch_window_rule",{period=duration,count=tostring(r.count),word=name})
    elseif (kind=="timeout" or kind=="new") and tail=="" then
        r.label=t(kind=="timeout" and "ui_watch_timeout_rule" or "ui_watch_new_rule",{period=duration})
    else return end
    return r
end

local function errorKey(w,line)
    if line~=t("hidden") and line~="ERROR "..t("hidden") then
        return groups.errorKey(line,w.decode)
    end
end

-- Baselines remain local. Retain only fingerprints of sanitized errors and
-- never include old samples in automatic analysis, even on reauthorization.
function W.arm(w,r,lineAt)
    local now=tern.now()
    if r.kind=="new" or r.kind=="repeat" then
        local baseline,last={}
        for i=w.first,w.total do
            local key=errorKey(w,lineAt(w,i))
            if key then
                last=tern.sha256(key)
                baseline[last]=true
            end
        end
        if r.kind=="repeat" and not last then return false end
        r.baseline,r.last=baseline,last
    end
    r.untilTime=r.ms and now+r.ms
    r.events,r.samples={},0
    return true
end

local function healthy(line,decode)
    if groups.level(line,decode)<=2 then return false end
    local text=line:lower()
    for _,bad in ipairs({"not healthy","unhealthy","down","fail","unavailable","waiting",
        "not ready","not yet","degraded","未通过","不健康","失败","等待","未恢复"}) do
        if text:find(bad,1,true) then return false end
    end
    if text:match("%f[%a]if%f[%A]") then return false end
    for value in text:gmatch([[%f[%a]ready["']?%s*[:=]%s*["']?([%w_]+)]]) do
        if value~="true" and value~="1" then return false end
    end
    local explicit=false
    for value in text:gmatch([[%f[%a]healthy["']?%s*[:=]%s*["']?([%w_]+)]]) do
        if value~="true" and value~="1" then return false end
        explicit=true
    end
    return explicit or text:match([=[%f[%a]health["']?%s*[:=]%s*["']?up%f[%A]]=])
        or text:find("health check passed",1,true) or text:find("health check succeeded",1,true)
        or text:find("健康检查通过",1,true) or text:find("健康检查成功",1,true)
end

-- A sliding window counts nonconsecutive observations by receive time.
-- The event buffer is bounded independently from the retained log text.
local function accumulate(w,r,line,now)
    local key=true
    if r.word=="same" then
        local name=errorKey(w,line)
        if not name then return end
        key=tern.sha256(name)
    elseif r.word=="error" then
        if groups.level(line,w.decode)~=1 then return end
    elseif not line:lower():find(r.word,1,true) then return end
    local rows=r.events
    while rows[1] and rows[1].time<=now-r.ms do table.remove(rows,1) end
    if #rows==600 then
        table.remove(rows,1)
        r.incomplete=true
    end
    rows[#rows+1]={time=now,key=key}
    local n=0
    for _,event in ipairs(rows) do
        if event.key==key then n=n+1 end
        if n>=r.count then return true end
    end
end

-- Return the hit index or a local disposition. No samples, redaction, or
-- lost continuity cannot prove that a service failed to start or recovered.
function W.check(w,r,first,lineAt,ready)
    local now=tern.now()
    local deadline=r.kind=="timeout" or r.kind=="new"
    if not deadline or now<=r.untilTime then
        for i=first,w.total do
            local line=lineAt(w,i)
            if line==t("hidden") or line=="ERROR "..t("hidden") then
                if deadline then r.incomplete=true end
            else
                r.samples=r.samples+1
                if r.kind=="timeout" then
                    if ready({kind="ready"},line,w.decode) then return nil,t("ui_watch_timeout_ok") end
                elseif r.kind=="window" then
                    if accumulate(w,r,line,now) then return i end
                elseif r.kind=="recovery" then
                    if healthy(line,w.decode) then return i end
                else
                    local key=errorKey(w,line)
                    if key then
                        local hash=tern.sha256(key)
                        if (r.kind=="new" and not r.baseline[hash]) or (r.kind=="repeat" and r.last==hash) then
                            return i
                        end
                    end
                end
            end
        end
    end
    if deadline and now>=r.untilTime then
        if r.incomplete or r.samples==0 then return nil,t("ui_watch_insufficient"),true end
        if r.kind=="new" then return nil,t("ui_watch_no_new") end
        return now>r.untilTime and first-1 or w.total
    end
end

return W
end
