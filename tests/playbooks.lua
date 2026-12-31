-- Isolated template store. A command, host, answer or an unapproved turn
-- cannot become an executable, or be serialized into an extracted checklist.
dofile("tests/catalog.lua")
local remote = dofile("remote.luau")
local t = package.loaded["./i18n"]
local db, writes, alerts, counter = nil, 0, 0, 0
local tern = {
    json={array=function(a) return a end},
    sha256=function() counter=counter+1; return string.format("%016x",counter) end,
    now=function() return 700 end,
    kv={
        get=function(key) assert(key=="ask.playbooks.v1"); return db end,
        set=function(key,v)
            assert(key=="ask.playbooks.v1")
            db,writes=v,writes+1
        end,
    },
}
local packages={tern=tern, ["./i18n"]=t, ["./remote"]=remote}
local env=setmetatable({require=function(k) return assert(packages[k]) end},{__index=_G})
packages["./playbooks"]=assert(loadfile("playbooks.luau","t",env))()
local journal=assert(loadfile("journal.luau","t",env))()
local s={token="plan", target="fixture", mode="local", rows={}}
local cx={toast=function() alerts=alerts+1 end}
local function act(action,index,text)
    return journal.action(s,{action=action,index=index,text=text},cx)
end
act("templates")
assert(#s.journalView.plans>=3 and not s.journalView.suggested and not db)
act("choose",1)
s.routeEpoch=1
local _,prompt=act("use")
assert(not prompt and s.journalView.message and not db)
act("templates");act("choose",1)
s.attachRev=2
_,prompt=act("use")
assert(not prompt and s.journalView.message)
act("templates");act("choose",1)
local _,prompt,metadata=act("use")
assert(metadata.title==t("ui_plan_apollo") and metadata.version=="v1")
assert(prompt:find("Apollo",1,true) and not prompt:find("fixture",1,true))
assert(not db and not s.journalView)
s.rows={
    {kind="user",text="FORBIDDEN",journalHost="FORBIDDEN"},
    {kind="tool",command="mysql secret",status="done",exit=0},
    {kind="user",text="FORBIDDEN",journalHost="fixture", journalVisit=s.journalVisit},
    {kind="tool",command="tail -f /FORBIDDEN",status="done",exit=0},
    {kind="tool",command="tail -n 2 /FORBIDDEN",status="done",exit=0},
    {kind="tool",command="curl -H FORBIDDEN",status="error",exit=1},
}
act("templates")
assert(not s.journalView.suggested)
table.insert(s.rows,{kind="tool",command="dig FORBIDDEN",status="done",exit=0})
table.insert(s.rows,{kind="text",text="FORBIDDEN"})
table.insert(s.rows,{kind="user",journalSkip=true,journalHost="fixture"})
table.insert(s.rows,{kind="tool",command="ls FORBIDDEN",status="done",exit=0})
act("templates");act("derive")
local draft=s.journalView.query
assert(not draft:find("FORBIDDEN",1,true) and not draft:find("fixture",1,true))
assert(#s.journalView.book.steps==3)
assert(draft:find(t("ui_plan_logs"),1,true) and draft:find(t("ui_plan_connect"),1,true))
assert(not draft:find(t("ui_plan_where"),1,true) and writes==0)
for _,line in ipairs({"password secret", "api_key=abc", "cat /tmp/pwd", "whoami; echo", "ping 192.0.2.1", "密钥"}) do
    act("store",nil,"错误\n"..line)
    assert(s.journalView.editing and s.journalView.message and writes==0)
end
act("store",nil,draft)
assert(writes==1 and #db==1 and s.journalView.book.index==1)
act("edit");act("store",nil,"Updated title\nReview process")
assert(writes==2 and #db==1 and db[1].title=="Updated title")
db[1].version="changed-by-other-window"
act("remove")
assert(writes==2 and #db==1 and alerts==1)
act("templates");act("choose",4);act("remove")
assert(writes==3 and #db==0)
act("templates");act("choose",2);act("edit")
act("store",nil,s.journalView.query)
assert(writes==4 and #db==1 and db[1].title==t("ui_plan_database"))
-- No prompt has been sent since login changed. The old extraction must
-- disappear, and clicking a stale extract button cannot reopen it.
act("templates");assert(s.journalView.suggested)
s.mode,s.target="ssh","app@fixture"
act("derive")
assert(not s.journalView.suggested and not s.journalView.editing and s.journalView.message)
act("templates")
assert(not s.journalView.suggested and s.journalView.message==t("ui_plan_no_visit"))
local row={kind="user",text="Check current login"}
table.insert(s.rows,row)
journal.question(s,row,false,{})
table.insert(s.rows,{kind="tool",command="pwd",status="done",exit=0})
act("templates");act("derive")
assert(#s.journalView.book.steps==2 and s.journalView.query:find(t("ui_plan_where"),1,true))
s.target="other@fixture"
act("templates");assert(not s.journalView.suggested)
print("Local checklists, successful intent extraction, redaction, target binding, version and deletion passed")
