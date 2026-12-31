-- No real plugin data, filesystem, chat process or clock.
dofile("tests/catalog.lua")
local remote = dofile("remote.luau")
local time, writes, db, report, path, alerts, collision = 1770000000, 0, nil, nil, nil, 0, false
local function clone(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, value in pairs(v) do out[k] = clone(value) end
    return out
end
local function dump(v)
    if type(v) ~= "table" then return tostring(v) end
    local items = {}
    for key, value in pairs(v) do table.insert(items, tostring(key) .. " " .. dump(value)) end
    return table.concat(items, " ")
end
local nonce = 0
local tern = {
    sha256=function() nonce=nonce+1; return string.format("%016x", nonce) end,
    json={array=function(a) return a end},
    now=function() return 123 end,
    kv={
        get=function(k) assert(k=="ask.history.v1"); return clone(db) end,
        set=function(k,value)
            assert(k=="ask.history.v1")
            db=clone(value)
            writes=writes+1
        end,
    },
    fs={
        mkdir=function(p) assert(p=="/fixture/data/reports") end,
        exists=function(p) assert(p:match("^/fixture/data/reports/Ask%-%d+%-%d+%-%x+%.md$")); return collision end,
        write=function(p,text) path,report=p,text end,
    },
    timer=function(ms,fn) assert(ms>=60000 and type(fn)=="function") end,
    plugin={data="/fixture/data"},
}
local env = setmetatable({os={time=function()return time end,date=os.date},require=function(k)
    return assert(({tern=tern,["./remote"]=remote,["./i18n"]=package.loaded["./i18n"]})[k])
end},{__index=_G})
local journal = assert(loadfile("journal.luau", "t", env))()
local cx = {toast=function(_, level) assert(level=="warning"); alerts=alerts+1 end}
local s = {token="log", target="someone@fixture", mode="local", rows={}}
local function action(name,index,text)
    return journal.action(s, {action=name,index=index,text=text},cx)
end
local function ask(text,private)
    local row, data = {kind="user",text=text,receipt={text="FORBIDDEN receipt"}},{}
    table.insert(s.rows,row)
    journal.question(s,row,private,data)
    return data
end
local function answer(text) table.insert(s.rows,{kind="text",text=text}) end
local function command(text)
    table.insert(s.rows,{kind="tool",target="admin@fixture",command=text,dir="/FORBIDDEN",
        output="FORBIDDEN output",exit=1,status="error"})
end
journal.sweep()
ask("What failed?"); command("date"); answer("Root cause is timeout.\nFORBIDDEN")
ask("FORBIDDEN private prompt",true); command("FORBIDDEN"); answer("FORBIDDEN")
journal.completed(s,cx)
action("open")
assert(writes==0 and report==nil and s.journalView.total==0)
action("save")
assert(writes==1 and #db.chats==1 and #db.chats[1].turns==1)
assert(db.days==7 and db.chats[1].title=="What failed?" and db.chats[1].host=="fixture")
assert(not dump(db):find("FORBIDDEN",1,true))
assert(not dump(db):find("someone",1,true))
action("auto")
assert(s.journalAuto)
local savedWrites, savedAt = writes, db.chats[1].at
time=time+10
ask("FORBIDDEN",true); answer("FORBIDDEN")
journal.completed(s,cx)
assert(writes==savedWrites and db.chats[1].at==savedAt)
ask("Review"); command("/usr/bin/uname -s")
for _,secret in ipairs({"mysql -pFORBIDDEN", "curl -u u:FORBIDDEN", "sshpass -p FORBIDDEN",
    "redis-cli -a FORBIDDEN", "echo FORBIDDEN\necho hi", "cat ~/.ssh/FORBIDDEN",
    "C:\\Users\\FORBIDDEN", "cat .env.FORBIDDEN", "vault read FORBIDDEN",
    "Bearer FORBIDDEN", "token FORBIDDEN", "PIN: FORBIDDEN", "API_KEY=FORBIDDEN",
    "ghp_FORBIDDEN", "akIaFORBIDDEN","cookie FORBIDDEN","password FORBIDDEN",
    "https://example.invalid/FORBIDDEN","私钥 FORBIDDEN","密钥 FORBIDDEN"}) do
    local row={kind="tool", command=secret, exit=99, status="error"}
    table.insert(s.rows,row)
    answer(secret:find("\n") and "No result" or secret)
    journal.completed(s,cx)
    assert(not dump(db):find("FORBIDDEN",1,true), secret)
    table.remove(s.rows); table.remove(s.rows)
end
answer("## Diagnosis\nRoot cause is stale cache.\nVerification passed.\nResult OK.\n```\nCause FORBIDDEN\n```\nResult token=FORBIDDEN")
journal.completed(s,cx)
assert(#db.chats==1 and #db.chats[1].turns==2 and #db.chats[1].turns[2].checks==1)
action("find",nil,"unknown"); assert(#s.journalView.list==0)
action("find",nil,os.date("%Y-%m-%d",time).." FIXTURE timeout")
assert(#s.journalView.list==1)
action("show",1)
action("export")
assert(path==s.journalView.path and report:find("Root cause is timeout.",1,true))
assert(report:find("Root cause is stale cache.",1,true) and report:find("Verification passed.",1,true))
assert(report:find("Result OK.",1,true))
assert(not report:find("FORBIDDEN",1,true) and report:find("exit 1",1,true))
assert(report:find("命令与结果",1,true) and report:find("排查与验证过程",1,true))
assert(report:find("/usr/bin/uname -s",1,true))
db.chats[1].turns[1].authorization="FORBIDDEN"
local old = action("branch",1)
assert(#old==1 and old[1].question=="What failed?" and not old[1].authorization)
s.rows={}; s.mode="chat"
journal.reset(s,old)
assert(not s.journalAuto and not s.journalId and not s.journalView)
assert(not ask("Private",true).previousChat)
local data=ask("Continue")
assert(#data.previousChat==1 and not data.previousChat[1].authorization)
assert(ask("Retry after failed send").previousChat)
journal.completed(s,cx)
assert(not ask("Next").previousChat)
action("open");action("save")
assert(#db.chats==2)
action("show",1); action("delete")
assert(#db.chats==1 and not s.journalId)
time=time+3*86400
action("days");assert(db.days==30 and #db.chats==1)
action("days");assert(db.days==1 and #db.chats==0)
action("auto");assert(#db.chats==1)
time=time+86400
journal.sweep();assert(#db.chats==0)
journal.completed(s,cx);assert(not s.journalAuto and #db.chats==0)
for i=1,30 do
    journal.reset(s)
    ask("历史 "..i..string.rep("问题",36))
    action("open"); action("save")
end
assert(#db.chats==24 and #db.chats[1].turns==12)
assert(utf8.len(db.chats[1].title)==43)
assert(alerts==0)
action("show",1)
db.chats[1].version="stale"
assert(not action("branch",1) and alerts==1)
action("open");action("clear");assert(#db.chats==0)
collision=true
local prior=report
action("export");assert(alerts==2 and prior==report)
assert(s.journalView and s.journalView.message and not s.journalView.path)
collision=false
action("export");assert(s.journalView.path)
local put=tern.kv.set
tern.kv.set=function() error("disk full") end
action("save");assert(alerts==3 and s.journalView and #db.chats==0)
tern.kv.set=put
action("save");assert(#db.chats==1)
local priorVersion=db.chats[1].version
s.journalAuto=true
tern.kv.set=function() error("disk full") end
journal.completed(s,cx)
assert(alerts==4 and not s.journalAuto and db.chats[1].version==priorVersion)
tern.kv.set=put
-- Direct export and a legacy saved report must not transfer a diagnosis
-- between hosts, even when the user returns to the first target.
s.rows={}
journal.reset(s)
s.target="fixture-a"
ask("Database problem");answer("Root cause is pool exhaustion")
s.target="fixture-b"
ask("Cache status");answer("Cache healthy")
s.target="fixture-a"
ask("Check again");answer("Still checking")
local function expectScoped()
    assert(report:find("多个目标",1,true))
    assert(report:find("fixture-a · Root cause is pool exhaustion",1,true))
    assert(report:find("fixture-b · 暂无结论",1,true))
    assert(report:find("fixture-a · 暂无结论",1,true))
    assert(not report:find("fixture-b · Root cause",1,true))
end
action("export");expectScoped()
action("save")
assert(db.chats[1].host=="多个目标")
db.chats[1].host="fixture-a"
action("show",1)
assert(s.journalView.selected.host=="多个目标")
action("export");expectScoped()
for _,count in ipairs({6,7,16}) do
    journal.reset(s);s.rows={};s.target="fixture"
    ask("Check service before and after")
    for i=1,count do
        command("echo step"..i)
        if i==count or (count==16 and i<4) then
            s.rows[#s.rows].exit=0;s.rows[#s.rows].status="done"
        end
    end
    answer("Verification passed")
    local function checkReport()
        assert(report:find("echo step1 · ",1,true))
        assert(report:find(count==16 and "echo step4 · error" or "echo step1 · error",1,true))
        assert(report:find("echo step"..count.." · done · exit 0",1,true))
        if count>6 then assert(report:find("已省略 "..(count-6).." 条命令",1,true))
        else assert(not report:find("已省略",1,true)) end
    end
    action("export");checkReport()
    action("save")
    local turn=db.chats[1].turns[1]
    assert(#turn.checks==6 and (turn.omitted or 0)==count-6)
    action("show",1);action("export");checkReport()
    local branch=action("branch",1)
    assert(branch[1].omitted==turn.omitted)
    s.rows={};journal.reset(s,branch)
    action("export");checkReport()
end
-- Switching users on one host must not carry a diagnosis to the next
-- account, including saved branches and foreground nested logins.
s.rows={}
journal.reset(s)
s.mode,s.target="ssh","admin@fixture"
ask("First check");answer("Root cause is overload")
ask("Verify");answer("Confirmed")
s.target="app@fixture"
ask("Second check");answer("Checking")
action("export")
assert(report:find("fixture · 暂无结论",1,true) and report:find("fixture · Root cause is overload",1,true))
assert(not report:find("admin@") and not report:find("app@"))
action("save")
local visits=db.chats[1].turns
assert(visits[1].visit==visits[2].visit and visits[2].visit~=visits[3].visit)
assert(not dump(visits):find("admin") and not dump(visits):find("app@"))
action("show",1)
local accountBranch=action("branch",3)
assert(accountBranch[3].visit==visits[3].visit)
s.rows={}
journal.reset(s,accountBranch)
action("export")
assert(report:find("fixture · 暂无结论",1,true))
s.mode,s.target="terminal","fixture"
s.source={identity={user="operations",host="fixture"}}
ask("Foreground");answer("Root cause is locked")
s.source.identity.user="developer"
ask("Still healthy?");answer("Unknown")
assert(s.rows[#s.rows-1].journalVisit~=s.rows[#s.rows-3].journalVisit)
-- A 48-row UI does not affect the independent 12-turn archive. An active
-- turn spanning the boundary never duplicates commands on repeated saves.
local function trim()
    while #s.rows>48 do journal.evict(s,table.remove(s.rows,1)) end
end
s.rows={}
journal.reset(s)
s.journalAuto=true
for i=1,10 do
    ask("Question "..i)
    for n=1,4 do command("echo check"..n) end
    answer("Answer "..i)
    trim()
    journal.completed(s,cx)
end
assert(#db.chats[1].turns==10 and db.chats[1].turns[1].question=="Question 1")
ask("Massive")
for i=1,62 do command("echo item"..i); trim() end
answer("Final");trim()
journal.completed(s,cx)
action("open");action("save");action("save")
local all = db.chats[1].turns
assert(#all==11 and all[11].omitted==56 and #all[11].checks==6)
assert(all[11].answer=="Final" and all[11].checks[6]:find("item62",1,true))
assert(not dump(s.journalArchive):find("FORBIDDEN",1,true))
ask("FORBIDDEN",true)
for i=1,60 do command("FORBIDDEN");trim() end
ask("12");answer("OK");ask("13");answer("OK");trim()
action("save");action("export")
assert(#db.chats[1].turns==12 and db.chats[1].turns[1].question=="Question 2")
assert(not report:find("FORBIDDEN",1,true) and not dump(s.journalArchive):find("FORBIDDEN",1,true))
assert(report:find("item62",1,true))
journal.reset(s)
assert(not s.journalArchive)
-- Template title/version come from review, not from an untrusted second
-- line of a generic prompt. Names stay searchable across the branch boundary.
for i, title in ipairs({"Apollo startup failure","Database pool","Service health"}) do
    s.rows={}
    journal.reset(s)
    local row={kind="user",text="Generic instruction\nFORBIDDEN"}
    table.insert(s.rows,row)
    journal.question(s,row,false,{}, {title=title, version="v1"})
    answer("OK")
    action("open");action("save")
    assert(db.chats[1].title==title and db.chats[1].turns[1].planVersion=="v1")
end
action("find",nil,"Apollo")
assert(#s.journalView.list==1)
action("show",1)
local extracted=action("branch",1)
assert(extracted[1].question=="Apollo startup failure" and extracted[1].planVersion=="v1")
action("export")
assert(report:find("Apollo startup failure",1,true) and not report:find("FORBIDDEN",1,true))
-- Live search/branch never persists implicitly, revives expired text, or
-- projects a private question into another model conversation.
s.rows={}
journal.reset(s)
local before=writes
ask("First");answer("Root cause is a stale process")
ask("FORBIDDEN",true);answer("Private")
ask("Last");answer("Checking")
s.rows[5].receipt={expired=true}
action("current")
assert(not action("original",6))
assert(not action("reask",4) and not action("fork",4))
assert(not action("fork",99))
assert(not s.journalParents)
local part=action("reask",6)
assert(#part==1 and part[1].question=="First" and s.journalDraft=="Last")
s.rows={}
journal.reset(s,part)
assert(not s.attachment and not s.journalAuto)
action("return")
local rewind=action("restore")
s.rows={}
journal.reset(s,rewind)
assert(s.rows[5].text=="Last" and #s.journalCarry==2 and #s.journalParents==0)
assert(writes==before)
-- Handoffs remain visit-local, ignore private turns, omit files, scripts
-- and secrets, and count actual UTF-8 bytes independently of model tokens.
s.rows={};journal.reset(s)
s.screenOff=true
s.target="admin@fixture"
ask("缓存超时")
s.rows[1].receipt={text="文件",kind="files"}
answer("已确认缓存延迟\n已排除网络\n报错提示超时\n未确认主机状态\n建议增加采样\n已确认密码为 FORBIDDEN")
ask("FORBIDDEN",true);answer("已排除 FORBIDDEN")
s.target="app@fixture"
ask("Other account")
command("ls");answer("Unconfirmed dependency")
s.attachment={kind="selection",text="abc"}
journal.handoff(s,function() error("No silent screen read when detached") end)
local info=s.journalView
assert(info.usage.files==#"文件" and info.usage.pending==3 and not info.usage.tokens)
assert(info.usage.total==info.usage.files+info.usage.chat+info.usage.screen+info.usage.tools)
assert(#info.handoff==2 and not dump(info.handoff):find("FORBIDDEN",1,true))
assert(not dump(info.handoff):find("admin@",1,true))
local selected=action("digest",1)
assert(#selected==1 and selected[1].digest and selected[1].question=="缓存超时")
for _, marker in ipairs({"已确认缓存延迟","已排除网络","报错提示超时","未确认主机状态","建议增加采样"}) do
    assert(selected[1].answer:find(marker,1,true),marker)
end
assert(not dump(selected):find("dependency",1,true))
assert(writes==before)
journal.reset(s,selected)
db="corrupt";action("open");assert(alerts==6 and db=="corrupt")
print("Local history opt-in, filtering, redaction, export, branching, deletion and expiry passed")

-- A new chat cannot return to an abandoned branch.
journal.reset(s)
assert(not s.journalParents and not s.journalReturn and not s.journalPin and not s.journalDraft)
