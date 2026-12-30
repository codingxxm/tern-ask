-- No model, shell or terminal input implementation exists in this test.
dofile("tests/catalog.lua")
package.loaded["./watchgroups"] = dofile("watchgroups.luau")
package.loaded["./watchrules"] = dofile("watchrules.luau")
local t, remote = package.loaded["./i18n"], dofile("remote.luau")
package.loaded["./target"]=dofile("target.luau")
local detect=dofile("detect.luau")
local clock, timer = 0
local M = dofile("monitor.luau")({
    now=function() return clock end,
    timer=function(ms, fn)
        assert(ms == 1000)
        timer={f=fn, cancel=function(self) self.cancelled = true end}
        return timer
    end,
    sha256=function(text) return "H"..text end,
},remote,t,nil,detect)
local s={source={pane=7,kind="terminal"},phase="idle"}
local pane={kind="terminal",busy=true,running={line="tail -f service.log"}}
local saved={"private history","$ tail -f service.log","start","password=fixture"}
local visible={"$ tail -f service.log","start","password=fixture"}
local cx={session={}}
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
    assert(note.body==t("ui_watch_notification"))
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
assert(M.handle(s,cx,phrase,refresh))
assert(M.active(s) and M.view(s).auto)
action("clear")
assert(not M.handle(s,cx,"explain errors",refresh))
for _,line in ipairs({"[user@new logs]$ tail -f other", "[user@old logs]$ ssh new", "Connection to old closed."}) do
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
