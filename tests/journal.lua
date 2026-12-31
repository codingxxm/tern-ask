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
db="corrupt";action("open");assert(alerts==5 and db=="corrupt")
print("Local history opt-in, filtering, redaction, export, branching, deletion and expiry passed")
