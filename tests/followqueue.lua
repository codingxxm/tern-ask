-- Cover the queue independently of the model process. The simulated host
-- receives exact view generations, including stale and reordered replies.
local warnings, events=0,{}
local function send(_,ev) table.insert(events,ev) end
local function tx(k) return k end
local factory=dofile("followqueue.luau")
local Q=factory({},tx,{mentions=function(text) return text:find("@2",1,true) end},
    {largeText=function()return false end},send,string.len)
local function initial()
    return {cx={toast=function() warnings=warnings+1 end},draft="",phase="running",
        mode="local",target="machine",followToken="T",attachRev=3}
end
local function view(s,phase,token,rev,ready)
    s.phase,s.followToken,s.attachRev=phase,token,rev
    Q.update(s,{phase=phase,followToken=token,attachRev=rev,followReady=ready,
        mode=s.mode,target=s.target})
end
local function action(s,act)
    return Q.action(s,{act=act,value=tostring(s.queueVersion or 0)})
end
local s=initial()
Q.add(s,"@2");Q.add(s,"/ssh fixture")
assert(warnings==2)
for i=1,6 do Q.add(s,"Q"..i) end
assert(warnings==3 and #s.followups==5)
action(s,"fq_toggle")
Q.action(s,{act="fq_drag",item="main.pending.pending4",value="0"})
assert(s.followups[1].text=="Q4")
action(s,"fq_edit2")
assert(s.draft=="Q1" and s.paused)
action(s,"fq_edit2")
assert(warnings==4 and #s.followups==4)
s.draft=""
view(s,"idle","T",3,true)
assert(#events==0)
action(s,"fq_pause")
assert(#events==1 and events[1].text=="Q4" and s.dispatching)
view(s,"working","U",4,false)
assert(not s.dispatching and s.followups[1].token=="U")
view(s,"idle","U",4,true)
assert(#events==2 and events[2].text=="Q2")
-- Refused by the controller after a last-second login change.
view(s,"idle",nil,5,false)
assert(s.paused and s.followups[1].text=="Q2" and s.followups[1].stale)
action(s,"fq_pause")
assert(#events==2)
Q.clear(s)
assert(not s.followups)
for _,why in ipairs({"target","interrupted","rev","canceled","checking","stop","mode"}) do
    s=initial()
    Q.add(s,"must stay local")
    if why=="target" then s.target="other" end
    if why=="mode" then s.mode="ssh" end
    if why=="stop" then s.stopping=true end
    if why=="checking" then s.checking=true end
    view(s,"idle",why=="canceled" and "Z" or "T",why=="rev" and 8 or 3,why~="interrupted")
    assert(s.paused and #events==2,why)
end
s=initial()
s.pinNext=true
Q.add(s,"!private")
assert(not s.followups[1].pin and #events==2)
s.pinNext=true
Q.add(s,"freeze me")
assert(events[3].op=="freeze")
action(s,"fq_toggle")
action(s,"fq_remove2")
assert(events[4].op=="unfreeze" and events[4].key==events[3].key)
print("Queue limits, pause, drag, edit, ordering, frozen frames and stale turns passed")
