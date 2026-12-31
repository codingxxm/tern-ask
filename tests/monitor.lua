-- No model, shell or terminal input implementation exists in this test.
dofile("tests/catalog.lua")
package.loaded["./watchgroups"] = dofile("watchgroups.luau")
package.loaded["./watchwindows"] = dofile("watchwindows.luau")
package.loaded["./watchrules"] = dofile("watchrules.luau")
local t, remote = package.loaded["./i18n"], dofile("remote.luau")
package.loaded["./target"]=dofile("target.luau")
local detect=dofile("detect.luau")
local clock, timer = 0
local sent
local fakeRpc={start=function(_,_,mode,readonly)
    assert(mode=="chat" and readonly)
    return {prompt=function() return true end,stop=function() end}
end}
local M = dofile("monitor.luau")({
    json={encode=function(d) sent=d; return "{}" end},
    now=function() return clock end,
    timer=function(ms, fn)
        if ms==90000 then return {cancel=function() end} end
        assert(ms == 1000)
        timer={f=fn, cancel=function(self) self.cancelled = true end}
        return timer
    end,
    sha256=function(text) return "H"..text end,
},remote,t,fakeRpc,detect)
local s={source={pane=7,kind="terminal"},phase="idle"}
local pane={kind="terminal",busy=true,running={line="tail -f service.log"}}
local saved={"private history","$ tail -f service.log","start","password=fixture"}
local visible={"$ tail -f service.log","start","password=fixture"}
local cx={session={},settings={get=function() return "offline" end}}
function cx.session:pane(id) assert(id==7);return pane end
function cx.session:read(id,opts)
    assert(id==7)
    return {lines=opts.scrollback and saved or visible}
end
local paintCount=0
local function refresh() paintCount=paintCount+1 end
local function action(arg)
    assert(M.handle(s,cx,"/watch"..(arg and " "..arg or ""),refresh))
end
local function tick()
    clock=clock+1000
    timer.f(cx)
end
action()
assert(M.active(s) and M.view(s).rows==2 and paintCount==1)
action("show")
assert(not M.view(s).text:find("private") and not M.view(s).text:find("fixture"))
tick()
assert(M.view(s).rows==2)
table.insert(saved,"12:20:30 ERROR failed")
tick()
assert(M.view(s).rows==3 and M.view(s).text:find("ERROR failed"))
action("2-3")
local a=s.attachment
assert(a.text=="[已隐藏]\n12:20:30 ERROR failed" and not M.view(s).expanded)
table.insert(saved,"more")
tick()
assert(a.text==s.attachment.text)
assert(M.view(s).rows==4)
saved={"cleared","grid"}
visible={"grid"}
tick()
assert(M.view(s).gap and M.view(s).rows==5)
for j=1,12 do
    for i=1,60 do table.insert(saved,"seq"..j.."-"..i) end
    while #saved>192 do table.remove(saved,1) end
    tick()
end
assert(M.view(s).rows==600 and s.monitor.first==126)
assert(M.view(s).attachCount == 40)
-- Long rows hit the byte ceiling before the row count.
for i=1,40 do table.insert(saved, "INFO " .. string.rep("abc ",90) .. i) end
tick()
local announced = M.view(s).attachCount
assert(announced > 0 and announced < 40)
action("attach")
assert(s.attachment.count == announced)
action("stop")
assert(not M.active(s) and timer.cancelled)
local n=paintCount
tick()
assert(paintCount==n)
action("start")
assert(M.active(s))
action("clear")
assert(not M.view(s) and s.attachment.kind=="none")
print("Bounded read-only monitoring, range, redaction, reset and lifecycle passed")

saved={"[user@old logs]$ tail -f old","OLD-ERROR-A","Connection to A closed.","Opt> 2",
    "[user@new logs]$ tail -f new","NEW-INFO-B"}
visible=saved
action("start")
action("show")
assert(not M.view(s).text:find("OLD-ERROR-A",1,true) and M.view(s).text:find("NEW-INFO-B",1,true))
action("clear")
local G=package.loaded["./watchgroups"]
local function summarize(rows)
    return G.build({first=1,total=#rows},function(_,id) return rows[id] end,t)
end
local rows={"2026-02-01 12:00:00.101 INFO checking service","2026-02-01 12:00:01.002 INFO checking service",
    "2026-02-01 12:00:02.300 WARN retrying","[已隐藏]","[已隐藏]","12:00:03 ERROR client 502",
    "12:00:04 ERROR client 503","java.lang.RuntimeException: stopped"}
for i=1,90 do rows[#rows+1] = "    at service.Foo.call(Foo.java:"..i..")" end
rows[#rows+1]="Caused by: java.lang.IllegalStateException: refused"
rows[#rows+1]="    at core.Engine.start(Engine.java:123)"
rows[#rows+1]="12:00:05 INFO retrying again"
local stats=summarize(rows)
assert(stats.repeated==1 and stats.levels[1]==2 and stats.levels[2]==1 and stats.levels[3]==3)
assert(stats.clipped and #stats.text <= 8000)
for _,part in ipairs({"12:00:00.101","12:00:01.002","ERROR client 502","ERROR client 503",
    "Caused by: java.lang.IllegalStateException: refused","at core.Engine.start","INFO retrying again"}) do
    assert(stats.text:find(part,1,true),part)
end
assert(G.level("[FATAL] problem")==1 and G.level("WARNING: x")==2 and G.level("info: summary")==3)
local big={}
for i=1,600 do big[i]=("12:00:01 ERROR %d "):format(i)..string.rep("你",150) end
local many=summarize(big)
assert(utf8.len(many.text) and #many.text<8000 and many.levels[1]==600)
print("Watch levels, deduplication, timestamps, multiline Java stacks and UTF-8 bounds passed")

-- Each rule is one-shot and skips the seed rows. No network/RPC methods
-- are provided here; all checks below must work without a model process.
local posted, cleared, warnings = {},{},{}
s.token,s.chat,s.mode="fixture",6,"local"
function cx:notify(note)
    posted[#posted+1]=note
    assert(note.id=="ask-watch-fixture" and note.pane==7 and note.title=="Ask")
    assert(note.body==t("ui_watch_notification") or note.body==t("ui_watch_insufficient"))
    return true
end
function cx:remove_notification(id) cleared[#cleared+1]=id end
function cx:toast(level,message) assert(level=="warning");warnings[#warnings+1]=message end
local function append(line)
    saved[#saved+1]=line
    tick()
end
saved={"INFO Idle","ERROR old"}
visible=saved
action("alert error")
tick()
assert(#posted==0 and M.view(s).armed and not M.view(s).auto)
append("INFO normal")
append("WARN later")
assert(#posted==0)
append("ERROR active")
assert(#posted==1 and M.view(s).matched and not M.view(s).armed)
assert(not M.view(s).hit:find("ERROR old",1,true))
append("ERROR repeated")
assert(#posted==1)
action("alert off")
assert(#cleared==1 and not M.view(s).matched)
assert(M.handle(s,cx,"如果连续出现 3 次 503，通知我",refresh))
append("503")
append("503")
append("200")
append("503")
append("503")
assert(#posted==1)
append("503")
assert(#posted==2)
assert(M.handle(s,cx,"等这个服务启动完成后告诉我",refresh))
append("ERROR server ready failed")
assert(#posted==2)
append("Started ConfigServiceApplication in 7.33 seconds")
assert(#posted==3)
assert(M.handle(s,cx,"帮我盯着这个日志，出现数据库连接异常就通知我。",refresh))
append("数据库连接异常")
assert(#posted==4)
action("alert text [a-z]*")
append("abc")
assert(#posted==4)
append("literal [a-z]*")
assert(#posted==5)
action("alert done")
append("INFO hello")
assert(#posted==5)
M.finished(s,cx,refresh,"tail -f service.log")
assert(#posted==6)
action("alert streak 101 429")
assert(#warnings==1)
s.screenOff=true
action("alert auto error")
assert(#warnings==2)
s.screenOff=false
action("alert auto error")
assert(M.view(s).auto)
M.private(s)
assert(not M.view(s).auto)
append("ERROR after disabling")
assert(#posted==7 and not M.view(s).result)
action("clear")
assert(#cleared==7)
local phrase="帮我盯一下这个服务，出现异常分析原因并通知我"
assert(M.handle(s,cx,phrase,refresh,true))
assert(not M.active(s) and warnings[#warnings]==t("ui_watch_no_auto"))
for _,q in ipairs({phrase,phrase:gsub("异常分析","异常就分析",1).."。","帮我盯着 Apollo，如果连续出现 3 次 503，就分析一下原因并通知我。"}) do
    assert(M.handle(s,cx,q,refresh))
    assert(not M.active(s) and M.view(s).proposal and not M.view(s).auto)
    if q:find("503",1,true) then assert(s.monitor.proposal.count==3 and s.monitor.proposal.word=="503") end
    action("confirm")
    assert(M.active(s) and M.view(s).auto)
    action("clear")
end
action("clear")
assert(not M.handle(s,cx,"explain errors",refresh))
for _,line in ipairs({"[other@old logs]$ tail -f other","[user@new logs]$ tail -f other", "[user@old logs]$ ssh new", "Connection to old closed."}) do
    saved={"[user@old logs]$ tail -f log","INFO initial"}
    visible=saved
    action("alert auto error")
    action("attach")
    assert(s.attachment.kind=="watch")
    table.insert(saved,line)
    append("ERROR other-host")
    assert(not M.active(s) and M.view(s).rows==0 and not M.view(s).armed)
    assert(s.attachment.kind=="none" and #posted==7)
    action("clear")
end
print("One-shot new-row conditions, streaks, notification privacy and opt-out passed")

-- Rows visible before authorization must never trigger or enter the isolated prompt.
for _,arm in ipairs({"alert auto error","alert auto"}) do
    saved={"INFO seed"}
    visible=saved
    action(arm=="alert auto" and "alert error" or "start")
    local n=#posted
    sent=nil
    saved[#saved+1]="ERROR before authorization"
    action(arm)
    tick()
    assert(not sent and #posted==n and M.view(s).armed)
    append("ERROR new only")
    assert(sent and sent.screen=="ERROR new only" and #posted==n+1)
    append("ERROR ignored")
    assert(#posted==n+1)
    action("clear")
end
action("alert streak 2 503")
append("503")
action("auto")
append("503")
assert(M.view(s).armed)
append("503")
assert(M.view(s).matched and sent.screen=="503\n503")
action("clear")
print("New-only rule and auto-analysis authorization boundary passed")

-- Invalid configuration is atomic, even for a stopped watch with a staged excerpt.
action("alert streak 1 503")
assert(not s.monitor)
action("alert streak 100 503")
local armed=s.monitor.rule
action("alert streak 101 503")
assert(s.monitor.rule==armed and armed.count==100)
action("stop")
action("attach")
local stopped, staged=s.monitor, s.attachment
for _,cmd in ipairs({"alert streak 1 503","alert streak 101 503","alert auto","alert text password=example"}) do
    action(cmd)
    assert(s.monitor==stopped and not M.active(s) and s.attachment==staged)
end
s.screenOff=true
action("alert auto error")
assert(s.monitor==stopped and s.attachment==staged)
s.screenOff=false
s.mode="ssh"
action("alert done")
assert(s.monitor==stopped and s.attachment==staged)
s.mode="local"
action("clear")
print("Atomic rejection of invalid alert rules passed")

for _,row in ipairs({'{"error":null,"level":"info","status":200}','{"level":"info","error":null}',
    'log.level=info error=null'}) do assert(G.level(row)==3,row) end
assert(G.level('{"severity":"ERROR"}')==1)
assert(G.level('GET /error HTTP/1.1 200')~=1)
assert(G.level('[错误] 数据库连接异常')==1)
assert(G.level('【警告】重试')==2)
assert(G.level('ERROR: password authentication failed for user "demo"')==1)
saved={"INFO regular"}
visible=saved
action("alert ready")
for _,line in ipairs({"INFO server ready: false","WARN still waiting for server ready signal",
    "INFO no longer listening on port 8080","INFO waiting until service ready","INFO server ready=0",
    "INFO service ready if all checks pass","INFO 等待服务已就绪"}) do
    append(line)
    assert(M.view(s).armed,line)
end
append("INFO server ready: true")
assert(M.view(s).matched)
action("alert auto error")
sent=nil
append('ERROR: password authentication failed for user "demo"')
assert(M.view(s).matched and not sent and M.view(s).hit=="ERROR "..t("hidden"))
action("clear")
print("Structured severity, redacted errors and readiness negatives passed")

local stacks=summarize({
    "01:00:01 ERROR request failed traceId=abc","Caused by: java.net.UnknownHostException: db","    at A.start(A.java:45)",
    "01:00:02 ERROR request failed traceId=xyz","Caused by: java.net.SocketTimeoutException: timeout","    at B.start(B.java:25)",
    "01:00:03 ERROR request failed traceId=def","Caused by: java.net.UnknownHostException: db","    at A.start(A.java:49)"})
assert(stacks.levels[1]==3 and stacks.repeated==1 and #stacks.buckets==2)
assert(stacks.text:find("UnknownHostException",1,true) and stacks.text:find("SocketTimeoutException",1,true))
assert(stacks.text:find("#1 → #7",1,true))
assert(summarize({"ERROR job","    at A.start(X:1)","ERROR job","    at B.start(X:1)"}).repeated==0)
assert(summarize({"2026-12-30T10:01:01.123+08:00 INFO Heartbeat","2026-12-30T10:01:02.123+08:00 INFO Heartbeat"}).repeated==1)
print("Distinct causes, first frames, IDs and timestamps passed")

local request="帮我盯着 Apollo，如果连续出现 3 次 503，就分析一下原因并通知我。"
saved={"INFO seed"}
visible=saved
assert(M.handle(s,cx,request,refresh))
assert(M.view(s).proposal=="auto streak 3 503" and not M.active(s))
action("switch")
assert(M.view(s).proposal=="streak 3 503" and not M.active(s))
action("propose streak 1 503")
assert(M.view(s).proposal=="streak 3 503" and not M.active(s))
action("propose text DB-42")
action("confirm")
assert(s.monitor.rule.word=="db-42" and not M.view(s).auto)
assert(M.handle(s,cx,request,refresh))
M.private(s)
assert(not M.view(s).proposalAuto)
action("dismiss")
assert(s.monitor.rule.word=="db-42")
action("clear")
assert(M.handle(s,cx,request,refresh))
s.target="new"
action("confirm")
assert(not s.monitor)
assert(M.handle(s,cx,request,refresh))
action("dismiss")
assert(not s.monitor)
print("Watch proposal, consent revocation, edit and cancellation passed")

-- Two adjacent minute windows, frozen on stop. Initial visible errors have
-- no reliable arrival time and must not inflate the baseline.
saved={"ERROR seed out of range"}
visible=saved
action()
action("trend")
assert(M.view(s).text:find("样本不足",1,true))
for n=1,120 do
    if n<=3 then append("ERROR failure")
    elseif n==119 then append("ERROR new type")
    else tick() end
end
local trend=M.view(s).text
assert(trend:find("3 → 1",1,true) and trend:find("错误减少",1,true))
assert(trend:find("新增 1 类错误",1,true) and trend:find("ERROR new type",1,true))
assert(trend:find("#2 → #4",1,true) and not trend:find("seed",1,true))
assert(not trend:find("样本不足",1,true))
action("report")
assert(s.attachment.text==trend and not M.view(s).expanded)
assert(M.handle(s,cx,"现在服务恢复正常了吗？",refresh))
assert(M.view(s).trend and M.view(s).text:find("无法确认服务已恢复",1,true))
for n=1,61 do tick() end
assert(M.view(s).text:find("没有可用新样本",1,true))
assert(s.attachment.text==trend)
s.monitor.gap=true
assert(M.view(s).text:find("样本不足",1,true) and not M.view(s).text:find("错误减少",1,true))
action("stop")
local frozen=M.view(s).text
clock=clock+60000
assert(M.view(s).text==frozen)
action("clear")
print("Rolling two-minute comparison, omissions, silence and frozen report passed")

-- A normal question must reach the model, preserving any active rule.
action("alert error")
local existing=s.monitor.rule
for _,q in ipairs({"请告诉我这段日志是什么意思","请告诉我为什么出现了异常","告诉我上次报错",
    "如果出现错误就告诉我是什么意思？","why did this error alert me", "请提醒我刚才的异常是什么"}) do
    assert(not M.handle(s,cx,q,refresh),q)
    assert(s.monitor.rule==existing and not M.view(s).proposal)
end
action("clear")
assert(M.handle(s,cx,"如果出现异常就告诉我",refresh) and M.view(s).proposal=="error")
action("clear")

-- The body remains filtered at the exact byte limit. Its severity can still
-- trigger a single local alert and count without authorizing a disclosure.
for _,bytes in ipairs({499,500,501,1000}) do
    saved={"INFO normal"}
    visible=saved
    sent=nil
    action("alert auto error")
    local body='{"level":"ERROR","message":"数据库超时'
    body=body..string.rep("x",bytes-#body-2)..'"}'
    assert(#body==bytes)
    append(body)
    assert(M.view(s).matched and M.view(s).errors==1)
    if bytes>500 then
        assert(not sent and M.view(s).hit=="ERROR "..t("hidden"))
        assert(not s.monitor.ring[2]:find("数据库",1,true))
    else assert(sent and sent.screen==body) end
    action("clear")
end
saved={"INFO normal"}
visible=saved
action("alert error")
append("-----BEGIN PRIVATE KEY-----")
append('{"level":"ERROR","message":"'..string.rep("s",800)..'"}')
append("-----END PRIVATE KEY-----")
assert(M.view(s).armed and M.view(s).errors==0)
action("clear")

saved={"INFO normal"}
visible=saved
action("alert ready")
for _,row in ipairs({'{"message":"service ready","ready":false}',
    '{"ready" : 0, "message":"server ready"}', '{"probe":{"ready":"false"},"message":"service ready"}',
    '{"ready":true,"node":{"ready":false},"message":"service ready"}',
    '2026-12-30T10:00:00.100Z {"level":"INFO","message":"service ready", "ready":false}'}) do
    append(row)
    assert(M.view(s).armed,row)
end
local posts=#posted
append('{"ready":true,"level":"INFO"}')
append('{"ready":true,"message":"server ready"}')
assert(M.view(s).matched and #posted==posts+1)
action("clear")

-- A gap only downgrades a rule whose authorization interval spans it.
saved={"INFO seed"}
visible=saved
sent=nil
action("alert auto error")
saved={"INFO reset"}
visible=saved
tick()
assert(M.view(s).gap and s.monitor.rule.incomplete)
append("ERROR old gap")
assert(M.view(s).matched and not sent)
action("trend")
assert(M.view(s).text:find("样本不足",1,true))
for n=1,140 do append("INFO seq-"..n) end
assert(not M.view(s).text:find("样本不足",1,true) and not M.view(s).gap)
action("alert auto error")
append("ERROR fresh")
assert(sent and sent.screen=="ERROR fresh")
action("clear")

-- Timed policies use the existing confirmation boundary. Recovery needs
-- evidence, and the automatic analysis of a recurrence includes new rows only.
for question,value in pairs({
    ["帮我盯着，5 分钟内出现 3 次数据库超时就通知我"]="window 5m 3 数据库超时",
    ["两分钟还没启动成功就告诉我"]="timeout 2m",
    ["2 分钟内还没看到 ready 就提醒"]="timeout 2m",
    ["5 分钟内同类异常累计 3 次"]="window 5m 3 same",
    ["Analyze errors and notify me"]="auto error",
    ["Notify me after 3 matching errors in 5 minutes"]="window 5m 3 same",
    ["Notify me if the service is not ready in 2 minutes"]="timeout 2m",
    ["Watch for new errors for 10 minutes"]="new 10m",
    ["接下来 10 分钟看看有没有新的异常类型"]="new 10m",
    ["服务恢复以后通知我"]="recovery",
    ["这个错误再出现时，把前后日志一起分析下"]="auto repeat",
}) do
    assert(M.handle(s,cx,question,refresh),question)
    assert(M.view(s).proposal==value and not M.active(s),question)
    action("dismiss")
end
saved={"INFO start"}
visible=saved
action("alert window 5s 3 数据库超时")
local original=s.monitor.rule
for _,cmd in ipairs({"alert window 0s 2 abc","alert window 61m 2 same","alert window 5m 500 x",
    "alert new 30","alert timeout -2s","alert repeat","alert window 2s 3 password=test"}) do
    action(cmd)
    assert(s.monitor.rule==original,cmd)
end
append("ERROR 数据库超时")
append("INFO ok")
append("ERROR 数据库超时")
append("INFO ok")
append("INFO ok")
append("ERROR 数据库超时")
assert(M.view(s).armed)
append("ERROR 数据库超时")
assert(M.view(s).matched and not M.view(s).auto)
action("alert window 5m 2 same")
append("10:00:00 ERROR DB traceId=A")
append("10:00:01 ERROR DNS traceId=A")
assert(M.view(s).armed)
append("10:00:02 ERROR DB traceId=B")
assert(M.view(s).matched)
action("alert new 5s")
append("10:00:03 ERROR DB traceId=C")
assert(M.view(s).armed)
append("10:00:04 ERROR HTTP traceId=C")
assert(M.view(s).matched)
action("alert new 2s")
append("INFO idle")
tick()
assert(M.view(s).rule==t("ui_watch_no_new") and not M.view(s).armed)
action("alert timeout 3s")
append("INFO starting")
append('{"level":"INFO","ready":false,"message":"service ready"}')
assert(M.view(s).armed)
tick()
assert(M.view(s).matched)
action("alert timeout 2s")
append("INFO server ready")
assert(not M.view(s).armed and not M.view(s).matched and M.view(s).rule==t("ui_watch_timeout_ok"))
sent=nil
action("alert auto timeout 2s")
tick()
tick()
assert(M.view(s).rule==t("ui_watch_insufficient") and not sent)
action("alert auto timeout 3s")
append("INFO startup")
clock=clock+7000
tick()
assert(M.view(s).rule==t("ui_watch_insufficient") and not sent)
action("alert recovery")
for _,line in ipairs({"INFO server started","INFO service ready","INFO waiting for health check passed",
    "ERROR health check passed",'{"healthy":false,"message":"health check passed"}',
    '{"healthy":true,"ready":false}'}) do
    append(line)
    assert(M.view(s).armed,line)
end
append('{"healthy":true,"level":"INFO"}')
assert(M.view(s).matched)
append("ERROR alert-sample traceId=old")
action("alert auto repeat")
append("INFO before")
append("ERROR alert-sample traceId=new")
assert(M.view(s).matched and not sent)
append("INFO after")
append("password=must-not-send")
append("INFO last")
assert(sent and sent.watchAlert and sent.screen:find("INFO before",1,true) and sent.screen:find("INFO after",1,true))
assert(not sent.screen:find("traceId=old",1,true) and not sent.screen:find("must-not-send",1,true))
sent=nil
action("alert auto repeat")
append("ERROR alert-sample traceId=again")
M.private(s)
append("INFO after")
tick()
tick()
assert(not sent)
action("alert auto repeat")
append("ERROR alert-sample traceId=again")
action("alert off")
tick()
tick()
tick()
assert(not sent and not M.view(s).armed)
action("clear")
print("Watch windows, timeouts, new errors, health checks and bounded follow-up samples passed")

do
    pane={kind="terminal",at_prompt=true,busy=false}
    visible={"seen","repo % echo 'OMIT","quote> OMIT"}
    saved=visible
    local w={ring={},arrivals={},total=0,first=1,bytes=0}
    assert(M.sample(w,cx,s.source))
    assert(w.total==1 and w.ring[1]=="seen")
end

-- Reject a recurrence without a baseline atomically. Starting an unrelated
-- watch would both drop the approved sample and change the execution mode.
do
    pane={kind="terminal",busy=true,running={line="tail -f service.log"}}
    visible={"INFO retained"}
    saved=visible
    action("alert repeat")
    assert(not s.monitor and warnings[#warnings]==t("ui_watch_no_baseline"))
    action("start")
    action("stop")
    action("attach")
    local old,pin,rev=s.monitor,s.attachment,s.attachRev
    for _,cmd in ipairs({"alert repeat","alert auto repeat"}) do
        action(cmd)
        assert(s.monitor==old and not M.active(s) and s.attachment==pin and s.attachRev==rev)
    end
    visible={"ERROR first traceId=A"}
    saved=visible
    sent=nil
    action("alert auto repeat")
    assert(M.active(s) and M.autoPending(s) and not sent)
    append("ERROR first traceId=B")
    assert(s.monitor.post and M.autoPending(s) and not sent)
    M.private(s)
    tick();tick();tick()
    assert(not M.autoPending(s) and not sent)
    action("alert auto repeat")
    append("ERROR first traceId=C")
    tick();tick();tick()
    assert(s.monitor.client and M.autoPending(s) and sent and not sent.screen:find("traceId=B",1,true))
    action("clear")
    assert(not M.autoPending(s))
end
