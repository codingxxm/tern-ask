dofile("tests/catalog.lua")
package.loaded["./watchgroups"] = dofile("watchgroups.luau")
package.loaded["./watchwindows"] = dofile("watchwindows.luau")
package.loaded["./watchrules"] = dofile("watchrules.luau")
-- Run with Lua 5.4 from the package root. No network or real Tern session.
local remote = dofile("remote.luau")
package.loaded["./monitor"] = dofile("monitor.luau")
package.loaded["./remote"] = remote
package.loaded["./attachments"] = dofile("attachments.luau")
local count = 0
local function eq(got, expected)
    count = count + 1
    assert(got == expected, ("expected %s, got %s"):format(tostring(expected), tostring(got)))
end

eq(remote.terminal({kind="terminal",program="zsh"}),true)
eq(remote.terminal({kind="terminal",program="ssh",exited=0}),false)
eq(remote.terminal({kind="agent",program="ssh"}),true)
eq(remote.terminal({kind="agent",program="ssh",exited=0}),false)
eq(remote.terminal({kind="agent",program="ssh",block="tern-ask.chat"}),false)
eq(remote.terminal(nil),false)
for _, cmd in ipairs({"", " ", "echo ok\r", "ls\0", "ls\27[A",
                      "a\226\128\174b", "a\226\128\168b", "ls\127", string.rep("z",3585)}) do
    eq(remote.prepare(cmd), nil)
end
for _, cmd in ipairs({"printf '中文'", "ls -al | head", "pwd\nid", "a\tb", string.rep("z",1025)}) do
    eq(remote.prepare(cmd), cmd)
end
local lines = {"local only", "$ ssh server", "result", "authorization: private",
               "api_key=abc", "-----BEGIN PRIVATE KEY-----", "abc", "-----END PRIVATE KEY-----", "$"}
local context = remote.context(lines, "ssh server")
eq(context:find("local only",1,true), nil)
eq(context:find("server",1,true), nil)
eq(context:find("abc",1,true), nil)
eq(context:find("private",1,true), nil)
eq(context:find("result",1,true), 1)
local many = {}
for i=1,40 do table.insert(many, "line"..i) end
eq(remote.context(many,""):match("^line%d+"), "line25")
for i=1,40 do many[i]=string.rep("x ",210) end
eq(#remote.context(many, "") <= 4096, true)

eq(remote.context({"/work/task-one"},""),"/work/task-one")
eq(remote.context({"key=sk-test"},""),"[已隐藏]")
local append, output = remote.collector()
append("hello");append("Authorization: test");append("-----BEGIN OPENSSH PRIVATE KEY-----")
append("partial");append("-----END OPENSSH PRIVATE KEY-----");append("\27[31mOK\27[0m")
eq(output(),"hello\n[已隐藏]\n[已隐藏]\n[已隐藏]\n[已隐藏]\nOK")
for i=1,250 do append("out") end
eq(output():find("[已省略 77 行]",1,true)~=nil,true)
append("extra")
eq(output():sub(-5),"extra")

-- Minimal host, window and RPC doubles for the session/approval boundary.
local calls, hooks, events = {}, {}, {}
local focus, pane, chat, sent = 42, {kind="terminal",program="zsh"}, nil, {}
local prompt = "tester@fixture:~$"
local timers,clock,client,request,view,receive = {},0
local openFromCarly, preference, startedWith, startedMode
local mock = {
    runtime={os="macos"},
    carly = {export=function(id, info, fn)
        eq(id, "open");eq(info.sig, "() -> boolean")
        openFromCarly = fn
    end},
    i18n={locale=function() return "zh" end},
    json={array=function(x)return x end, encode=function(x) request=x;return "json" end},
    sha256=function()clock=clock+1;return string.format("%016x",clock) end,
    now=function()return clock end,
    command=function(c) calls[c.id]=c end,
    route={open=function(f) hooks.openFile=f end},
    on=function(k,f) hooks[k]=f end,
    timer=function(ms,f)
        local t={f=f,cancel=function(self) self.off=true end}
        timers[ms]=t
        return t
    end,
}
local rpc={start=function(cb, model, mode)
    startedWith=model
    startedMode=mode
    events=cb
    client={stop=function(self)self.stopped=true end,
        prompt=function(_,q) if cb.submitted then cb.submitted() end; return q=="Terminal question (JSON)\njson" end,
        result=function(self,id,text,err)self.out={id,text,err} end}
    return client
end}
-- Use the real SSH transport against a process double. No foreground writes.
local jobs, proc = {}, nil
mock.process = {spawn = function(argv, opts)
    eq(argv[1],"/usr/bin/ssh")
    eq(argv[#argv-2],"--")
    eq(argv[#argv-1],"fixture")
    eq(opts.split,"lines")
    eq(opts.env.SSH_ASKPASS_REQUIRE,"never")
    proc={opts=opts, writes={}, argv=argv, ready=assert(argv[#argv]:match("ternask_%x+:READY"))}
    function proc:write(line) assert(not self.killed); table.insert(self.writes,line) end
    function proc:kill() self.killed=true end
    jobs[#jobs+1]=proc
    return proc
end}
local transport=assert(loadfile("background.luau","t",setmetatable({require=function(m)
    return package.loaded[m] or assert(({tern=mock,["./remote"]=remote})[m])
end},{__index=_G})))()
local target=dofile('target.luau')
package.loaded["./target"]=target
local detect=dofile('detect.luau')
local terminaljob=assert(loadfile("terminaljob.luau","t",setmetatable({require=function(m)
    return package.loaded[m] or assert(({tern=mock,["./remote"]=remote})[m])
end},{__index=_G})))()
local cx={session={},hosts={},layout={},settings={},actions={}}
local overrides, bindings, installedBinding = {}, {["cmd+enter"]={"keep_quick","editor.newline_below"}}, nil
function cx.settings:keybinds() return overrides end
function cx.actions:keys() return bindings end
function cx.settings:bind(chord, actions)
    if chord=="cmd+f" then
        eq(table.concat(actions,","),"plugin.tern-ask.find,find")
        overrides[chord] = actions
        return
    end
    eq(chord,"cmd+enter")
    installedBinding = table.concat(actions,",")
    overrides[chord] = actions
end
function cx.hosts:list() return {{kind="local",panes={42}}} end
local localLaunch
local localjob={start=function(cwd,script,_,handlers)
    localLaunch={cwd=cwd,script=script,handlers=handlers}
    assert(handlers.valid(cx))
    return {detach=function() end}
end}
mock.process.run=function(_,_,cb) cb({status=1},cx) end
local routing=assert(loadfile("routing.luau","t",setmetatable({require=function(m)
    return assert(({tern=mock,["./target"]=target,["./detect"]=detect})[m])
end},{__index=_G})))()
function cx.settings:get(key) eq(key,"carly.model");return preference end
function cx.session:focused() return focus end
function cx.session:pane(id) if id==42 then return pane else return chat end end
local zoomed = false
function cx.session:tab_of(id)
    if id==42 or (id==90 and chat) then return 8 end
end
function cx.session:layout(tab)
    if tab==8 then
        return {tab=tab, focus=focus, zoomed=zoomed, floats={},
            root=chat and {split="right", {pane=42}, {pane=90}} or {pane=42}}
    end
end
function cx:command(id)
    eq(id,"zoom")
    zoomed = not zoomed
    hooks.zoom_changed({tab=8,zoomed=zoomed},cx)
end
local buffer, scrollbackBuffer
function cx.session:read(id,opts)
    eq(id,42)
    if opts and opts.scrollback and scrollbackBuffer then
        return {lines=scrollbackBuffer}
    end
    return {lines=buffer or {"test$ ssh fixture","used 73%",prompt}}
end
function cx:new_block(kind,args,how)
    eq(how,"beside");eq(kind,"tern-ask.chat")
    chat={kind="plugin"};focus=90;return focus
end
function cx:run(id,text) table.insert(sent,{id,text}) end
local inactive, posted, toast
function cx:notify(opts)
    if not inactive then return false end
    posted = opts
    return true
end
function cx:remove_notification(id)
    eq(id, posted.id)
    posted = nil
end
function cx:toast(level, text, sub)
    if sub then toast = {level, text, sub} else eq(level, "warning") end
end
function cx.layout:focus(id) focus=id end
function cx.layout:park(id) eq(id,90);chat.parked=true;return true end
function cx.layout:unpark(id) eq(id,90);chat.parked=false;return true end
function cx.layout:close(id)eq(id,90);focus=42;chat=nil;zoomed=false end
function cx.hosts:send(host,d)
    eq(host,"local")
    return {next=function(_,f)
        if d.op=="input" then receive=f
        else view=d;f({ok=true},nil,cx) end
    end}
end
local function event(op,text,ticket,value)
    receive({op=op,text=text,ticket=ticket,value=value},nil,cx)
end
local env = setmetatable({require=function(m)
    return package.loaded[m] or assert(({tern=mock,["./remote"]=remote,["./rpc"]=rpc,["./target"]=target,["./detect"]=detect,["./background"]=transport,["./routing"]=routing,["./localjob"]=localjob,["./terminaljob"]=terminaljob})[m])
end},{__index=_G})
package.loaded["./blocks"] = assert(loadfile("blocks.luau", "t", env))()
package.loaded["./panes"] = assert(loadfile("panes.luau", "t", env))()
package.loaded["./documents"] = dofile("documents.luau")
package.loaded["./sources"] = assert(loadfile("sources.luau", "t", env))()
package.loaded["./journal"] = assert(loadfile("journal.luau","t",env))()
package.loaded["./terminalstate"] = assert(loadfile("terminalstate.luau", "t", env))()
package.loaded["./sshhosts"] = assert(loadfile("sshhosts.luau", "t", env))()
assert(loadfile("window.luau","t",env))()
hooks.window_start(cx)
eq(calls.question,nil)
eq(#calls.ask.keys,0)
timers[0].f(cx)
eq(installedBinding,"keep_quick,editor.newline_below,plugin.tern-ask.ask")
installedBinding=nil
timers[0].f(cx)
eq(installedBinding,nil)
for _, custom in ipairs({
    {["Super+Return"]={"new_tab"}},
    {["cmd+enter"]={}},
    {["cmd+enter>x"]={"new_tab"}},
    {["cmd+shift+a"]="plugin.tern-ask.ask"},
    {["cmd+shift+a"]={"plugin.tern-ask.ask","new_tab"}},
}) do
    overrides=custom
    timers[0].f(cx)
    eq(installedBinding,nil)
end
overrides={}
bindings["cmd+enter>x"]={"new_tab"}
timers[0].f(cx)
eq(installedBinding,nil)
bindings["cmd+enter>x"]=nil
bindings["cmd+f"]={"find"}
overrides={["cmd+f"]="custom_find"}
timers[0].f(cx)
eq(overrides["cmd+f"],"custom_find")
overrides={}
timers[0].f(cx)
eq(overrides["cmd+f"][1],"plugin.tern-ask.find")
eq(calls.find.available(cx),false)
bindings["cmd+f"],overrides,installedBinding=nil,{},nil
eq(calls.ask.available(cx),true)
pane.kind="plugin";eq(openFromCarly(cx),false);pane.kind="terminal"
pane={kind="terminal",program="ssh",running={line="ssh fixture",ms=1000}}
hooks.command_started({pane=42},cx)
eq(calls.question,nil)
preference="provider/example"
local exportCall={wait=function(_,ms) eq(ms,8000);return "waiting" end,
    reply=function(self,value) self.result=value end}
eq(openFromCarly(cx,exportCall),"waiting")
focus=43
timers[0].f(cx)
eq(exportCall.result,false);eq(chat,nil)
focus=42
eq(openFromCarly(cx,exportCall),"waiting")
timers[0].f(cx)
eq(exportCall.result,true)
eq(view.phase,"idle");eq(view.auto,false);eq(client,nil);eq(#jobs,0)
event("ask","!question from the chat")
eq(startedWith,preference);eq(request.screen,nil);eq(#jobs,0)
event("close")
preference=nil
prompt="test$ curl https://example.com"
zoomed=true -- simulate a tab retaining its zoom when a split opens
calls.ask.run(cx)
eq(view.mode,"ssh");eq(#sent,0)
-- A layout request names the desired state. Late clicks cannot zoom the
-- terminal or undo a previous click, and native zoom updates the same view.
eq(zoomed,false);eq(view.zoomed,false)
focus=42
event("layout",nil,nil,"full")
eq(zoomed,false);eq(focus,42)
focus=90
event("layout",nil,nil,"full")
eq(zoomed,true);eq(view.zoomed,true)
event("layout",nil,nil,"full")
eq(zoomed,true)
event("layout",nil,nil,"split")
eq(zoomed,false);eq(view.zoomed,false)
cx:command("zoom")
eq(view.zoomed,true)
event("close")
eq(focus,42)
local function question(q, ps1)
    prompt=ps1 or "dev@fixture$";pane.running.ms=1000
    calls.ask.run(cx)
    eq(view.phase,"idle");eq(view.auto,false)
    event("ask",q or "uname")
    eq(view.phase,"working")
end
local function ready(script)
    eq(view.phase,"running");eq(#proc.writes,0)
    proc.opts.stdout("Login banner",cx)
    proc.opts.stdout("ternask_0000:READY",cx)
    eq(#proc.writes,0)
    proc.opts.stdout(proc.ready,cx)
    eq(#proc.writes,1);eq(proc.writes[1],remote.payload(script))
    eq(table.concat(proc.argv,"\0"):find(script,1,true),nil)
    eq(view.canInterrupt,true)
end
local function finish(code, text)
    if text then proc.opts.stdout(text,cx) end
    proc.opts.exit({status=code},cx)
    eq(view.phase,"working")
    eq(#sent,0)
end
do
    local oldKV, oldJobs, oldProc = mock.kv, jobs, proc
    jobs = {}
    mock.kv={get=function() return nil end,set=function() end}
    package.loaded["./playbooks"]=assert(loadfile("playbooks.luau","t",env))()
    local function click(action)
        receive({op="journal",ticket=view.modeTicket,revision=view.journal and view.journal.revision,
            action=action},nil,cx)
    end
    for _,between in ipairs({false,true}) do
        question("Logs","admin@fixture$")
        events.tool("a","tail -n 2 app.log",cx)
        event("approve",nil,view.ticket)
        ready("tail -n 2 app.log")
        finish(0,"logs here")
        events.done(cx)
        if between then
            click("templates")
            eq(view.journal.suggested~=nil,true)
        end
        prompt="app@fixture$"
        click(between and "derive" or "templates")
        eq(view.journal.suggested,nil)
        eq(view.journal.editing,nil)
        click("back")
        event("close")
    end
    mock.kv, jobs, proc = oldKV, oldJobs, oldProc
end
do
    question()
    local first = timers[120000]
    clock=clock+119900
    events.text("still streaming",cx)
    clock=clock+100
    first.f(cx)
    eq(view.phase,"working")
    clock=clock+119900
    timers[119900].f(cx)
    eq(view.phase,"idle")
    eq(view.rows[#view.rows-1].text,"still streaming")
    event("close")
end
question()
eq(startedWith,nil)
eq(request.screen,"used 73%\ndev@fixture$")
eq(request.mode,"ssh");eq(request.shell,"sh")
events.text("正在",cx);events.text("检查",cx);timers[40].f(cx)
eq(view.rows[#view.rows].text,"正在检查")
events.tool("t","uname -s",cx)
eq(view.phase,"approval");eq(#jobs,0)
local deniedKey = assert(view.rows[#view.rows].key)
event("approve",nil,"stale")
eq(#jobs,0)
event("deny",nil,view.ticket)
eq(client.out[3],true);eq(#jobs,0)
events.done(cx)
event("ask","再查一次")
events.tool("t2","uname -s",cx)
local runningKey = assert(view.rows[#view.rows].key)
eq(runningKey == deniedKey, false)
local ticket=view.ticket
-- Resizing never grants, drops or replaces pending approval.
eq(view.zoomed,false)
event("layout",nil,nil,"full")
eq(view.zoomed,true);eq(view.phase,"approval");eq(view.ticket,ticket);eq(#jobs,0)
event("approve",nil,ticket)
event("approve",nil,ticket)
eq(#jobs,1);eq(view.phase,"running")
event("layout",nil,nil,"split")
eq(view.zoomed,false);eq(view.phase,"running");eq(view.ticket,ticket)
event("interrupt",nil,ticket)
eq(#proc.writes,0)
ready("uname -s")
eq(timers[30000].off,true)
proc.opts.stdout("running",cx)
timers[40].f(cx)
eq(view.rows[#view.rows].output,"running")
eq(view.rows[#view.rows].key,runningKey)
clock=clock+46000;timers[1000].f(cx)
eq(view.elapsed,46);eq(client.stopped,nil)
clock=clock+7200000;timers[1000].f(cx)
eq(view.elapsed,7246);eq(client.stopped,nil)
eq(#proc.writes,1)
finish(0,"Linux")
eq(view.rows[#view.rows].key,runningKey)
eq(client.out[2],"exit 0\nrunning\nLinux");eq(client.out[3],false)
event("interrupt",nil,ticket);eq(#proc.writes,1)
events.done(cx);event("close")
eq(focus,42);eq(client.stopped,true)

-- Fallback parsing of the typed SSH command never qualifies for limited auto.
calls.ask.run(cx)
eq(view.allowRestricted,false)
event("enable_restricted",nil,view.ticket)
eq(view.restricted,false)
event("close")

-- One session grant can cover many separate private channels.
question("! private")
eq(request.screen,nil);eq(request.question,"private")
events.tool("a","pwd",cx)
local first=view.ticket
event("approve_session",nil,"stale")
eq(view.auto,false)
event("approve_session",nil,first)
event("approve_session",nil,first)
eq(view.auto,true);ready("pwd");finish(0,"/home")
events.tool("b","uname",cx)
ready("uname");finish(0,"Linux")
events.done(cx)
eq(view.auto,true);event("ask","再查")
events.tool("c","whoami",cx)
event("revoke_session")
eq(view.auto,false);ready("whoami");finish(0,"test")
events.tool("d","pwd",cx)
eq(view.phase,"approval")
event("approve_session",nil,first)
eq(view.auto,false)
event("deny",nil,view.ticket);events.done(cx)
local offer=view.ticket
event("enable_session",nil,offer)
eq(view.auto,true)
event("revoke_session")
event("enable_session",nil,offer)
eq(view.auto,false)
event("enable_session",nil,view.ticket)
eq(view.auto,true)
event("ask","继续")
events.tool("e","pwd",cx)
ready("pwd");finish(0,"/home")
events.done(cx);event("close")

-- No pasted text, Ctrl+C or tool output ever goes through the source pane.
question()
events.tool("a","sleep 60",cx)
local t=view.ticket
event("approve_session",nil,t)
ready("sleep 60")
event("interrupt",nil,first)
eq(#proc.writes,1)
event("interrupt",nil,t);event("interrupt",nil,t)
eq(#proc.writes,2);eq(proc.writes[2],"\3");eq(view.interrupting,true)
clock=clock+60000;timers[1000].f(cx);eq(view.phase,"running")
finish(130,"^C")
eq(client.out[2]:sub(1,8),"exit 130");eq(client.out[3],true)
local total=#jobs
events.tool("retry","sleep 60",cx)
eq(#jobs,total)
events.done(cx);event("ask","continue")
events.tool("fresh","pwd",cx)
ready("pwd");finish(0,"/home")
event("close")

-- Stop waiting leaves an already submitted job alone; a pending connection
-- is cancelled before the script can be read.
for _,started in ipairs({true,false}) do
    question()
    events.tool("t","pwd",cx)
    event("approve",nil,view.ticket)
    if started then ready("pwd") end
    event("cancel")
    eq(client.stopped,true)
    eq(not not proc.killed, not started)
    proc.opts.stdout(proc.ready,cx)
    proc.opts.exit({status=0},cx)
    eq(#proc.writes,started and 1 or 0)
    eq(#sent,0);event("close")
end

for _,change in ipairs({"focus","reconnect","exit","different"}) do
    question()
    events.tool("t3","uname",cx)
    local old=view.ticket
    local count=#jobs
    if change=="focus" then focus=22
    elseif change=="reconnect" then pane.running.ms=0
    elseif change=="different" then pane.running.line="ssh other"
    else hooks.command_finished({pane=42},cx) end
    event("approve",nil,old)
    eq(#jobs,count)
    if change=="exit" then
        eq(view.checking,true);eq(view.phase,"idle");eq(view.ticket,nil)
    else eq(view.phase,"lost") end
    pane.running.line="ssh fixture"
    event("close")
end

-- Foreground input changes do not affect a background tool, or get read as
-- the tool's output. Replacing the underlying login still blocks submission.
question()
events.tool("t","pwd",cx)
buffer={"this is a foreground command"}
event("approve",nil,view.ticket)
ready("pwd");finish(0,"/home")
eq(client.out[2],"exit 0\n/home")
buffer=nil
events.tool("x","pwd",cx)
event("approve",nil,view.ticket)
pane.running.ms=0
proc.opts.stdout(proc.ready,cx)
eq(#proc.writes,0);eq(proc.killed,true)
event("close")

for _,err in ipairs({"login","handshake timeout","transport lost"}) do
    question()
    events.tool("a","pwd",cx)
    event("approve_session",nil,view.ticket)
    if err=="login" then
        proc.opts.stderr("Permission denied (publickey)",cx)
        proc.opts.exit({status=255},cx)
        eq(client.out[2]:find("免交互",1,true)~=nil,true)
    elseif err=="handshake timeout" then
        timers[30000].f(cx);eq(proc.killed,true)
        proc.opts.stdout(proc.ready,cx)
    else
        ready("pwd")
        proc.opts.stdout("step 1",cx)
        proc.opts.stdout("password=private-test",cx)
        proc.opts.exit({status=255},cx)
        assert(client.out[2]:find("step 1",1,true) and not client.out[2]:find("private-test",1,true))
        assert(view.rows[#view.rows-1].output:find("step 1",1,true))
    end
    eq(#proc.writes,err=="transport lost" and 1 or 0)
    eq(client.out[3],true);eq(view.auto,false)
    local n=#jobs
    events.tool("retry","pwd",cx)
    eq(n,#jobs);eq(#sent,0);event("close")
end

question()
events.tool("bad","echo nope\27[1m",cx)
eq(client.stopped,nil);eq(client.out[3],true);eq(client.out[1],"bad")
eq(client.out[2]:find("U+001B",1,true)~=nil,true)
events.tool("long",string.rep("x",4097),cx)
eq(client.out[2]:find("4097",1,true)~=nil,true)
events.tool("retry","printf one\r\n\tprintf two",cx)
eq(view.phase,"approval");eq(view.rows[#view.rows].command,"printf one\n\tprintf two")
event("approve",nil,view.ticket)
ready("printf one\n\tprintf two");finish(0,"onetwo")
events.done(cx)
event("ask","follow up");eq(view.phase,"working")
for i=1,4 do events.tool("bad-"..i,"a\rb",cx) end
eq(client.stopped,true);eq(view.phase,"idle")
event("close")

-- Binding is per question. The approval, context handshake and execution
-- must use the same snapshot, even if the prompt changes during review.
question("pwd","(bio) dev@fixture:~/work folder$")
eq(request.context.dir,"~/work folder");eq(request.context.hasDirectory,true)
for k in pairs(request.context) do eq(k=="dir" or k=="hasDirectory",true) end
eq(view.context.dir,"~/work folder");eq(view.context.manual,false)
local codeScript = ". .venv/bin/activate && python run.py"
events.tool("ctx",codeScript,cx)
eq(view.rows[#view.rows].command,codeScript)
prompt="(alt) dev@fixture:/updated$"
event("approve_session",nil,view.ticket)
local function metadata()
    eq(#proc.writes,0)
    proc.opts.stdout(proc.ready,cx)
    eq(#proc.writes,0)
    proc.opts.stdout(proc.ready:gsub(":READY",":CONTEXT"),cx)
    eq(#proc.writes,1)
end
metadata()
eq(proc.writes[1],"~/work folder\n")
eq(table.concat(proc.argv,"\0"):find("work folder",1,true),nil)
proc.opts.stdout(proc.ready,cx)
eq(#proc.writes,2);eq(proc.writes[2],remote.payload(codeScript))
finish(0,"ok");events.done(cx);eq(view.auto,true)
event("ask","!check")
eq(request.screen,nil);eq(request.context.dir,nil)
eq(request.context.hasDirectory,true)
for k in pairs(request.context) do eq(k,"hasDirectory") end
eq(view.auto,false)
events.tool("next","pwd",cx);eq(view.phase,"approval")
event("approve",nil,view.ticket)
metadata();eq(proc.writes[1],"/updated\n")
proc.opts.stdout(proc.ready:gsub(":READY",":DIR_ERROR"),cx)
proc.opts.exit({status=123},cx)
eq(#proc.writes,1);eq(client.out[3],true)
eq(client.out[2]:find("/cwd",1,true)~=nil,true)
events.done(cx)
local before=request
event("ask","/cwd /manual path")
event("ask","/cwd relative")
eq(request,before);eq(view.phase,"idle")
event("ask","check")
eq(request.context.dir,"/manual path")
events.done(cx)
event("ask","/cwd -");event("ask","check")
eq(request.context.hasDirectory,false)
events.done(cx)
event("ask","/context auto");event("ask","check")
eq(request.context.dir,"/updated")
events.done(cx)
eq(#sent,0);event("close")

-- Notifications use only localized fixed text. The click must find the
-- original parked conversation without authorizing or repeating the job.
do
    inactive = true
    question("PRIVATE QUESTION")
    event("hide")
    eq(chat.parked,true);eq(focus,42)
    local before = #jobs
    events.tool("private","printf PRIVATE",cx)
    eq(view.phase,"approval");eq(#jobs,before)
    eq(posted.pane,42);eq(posted.title,"Ask");eq(posted.body,"有命令等待审批。")
    local id = posted.id
    hooks.notification_action({id="wrong"},cx)
    eq(focus,42);eq(chat.parked,true)
    hooks.notification_action({id=id},cx)
    eq(focus,90);eq(chat.parked,false);eq(posted,nil);eq(#jobs,before)
    event("approve",nil,view.ticket)
    ready("printf PRIVATE")
    event("hide")
    eq(view.phase,"running");eq(chat.parked,true);eq(focus,42)
    finish(0,"PRIVATE OUTPUT")
    events.done(cx)
    eq(posted.id,id);eq(posted.body,"回复已就绪。")
    hooks.notification_action({id=id},cx)
    eq(view.phase,"idle");eq(focus,90);eq(#jobs,before+1)
    inactive = false
    event("ask","next")
    events.tool("private2","false",cx);event("approve",nil,view.ticket)
    ready("false")
    event("hide");finish(1,"PRIVATE");events.done(cx)
    eq(posted,nil);eq(toast[1],"error");eq(toast[2],"Ask · 请求或命令执行失败。")
    calls.ask.run(cx)
    eq(focus,90);eq(chat.parked,false)
    inactive = true
    event("ask","cancel")
    event("cancel");eq(posted,nil)
    event("ask","error")
    events.error("PRIVATE FAILURE",cx)
    eq(posted.body,"请求或命令执行失败。")
    event("close");eq(posted,nil)
    hooks.notification_action({id=id},cx)
    eq(focus,42);eq(chat,nil)
    inactive = false
end

pane.running.line="ssh fixture && echo test"
question()
eq(request.mode,"chat");eq(view.ticket,nil);eq(view.target,"")
local n=#jobs
events.tool("t","pwd",cx)
eq(#jobs,n);eq(#sent,0);eq(client.out[3],true)
event("close")
pane={kind="terminal",program="zsh"}
hooks.command_finished({pane=42},cx)
eq(calls.question,nil)
-- An ambiguous launcher is never a reason to run a command locally.
pane.running={line="unknown helper",ms=1000}
calls.ask.run(cx);eq(view.mode,"chat")
event("ask","/ssh -F");eq(view.mode,"chat")
event("ask","/ssh fixture");eq(view.mode,"ssh");eq(view.auto,false)
eq(view.allowRestricted,false)
event("enable_restricted",nil,view.ticket)
eq(view.restricted,false)
event("ask","!pwd");eq(request.mode,"ssh");eq(request.screen,nil)
events.tool("manual","pwd",cx);eq(view.phase,"approval")
event("deny",nil,view.ticket);event("close")
pane={kind="terminal",program="/bin/zsh",at_prompt=true,busy=false,cwd="/tmp/work space"}
-- A viewer that was running before the chat opened may finish. Verify
-- actual model continuity, including after its log has scrolled away.
do
    local idle=pane
    for _,command in ipairs({"tail -f sample", "unknown-wrapper"}) do
        pane={kind="terminal",program="zsh",busy=true,at_prompt=false,cwd=idle.cwd,running={line=command,ms=20}}
        buffer={"ERROR KEEP-547"}
        calls.ask.run(cx)
        local priorRequest = request
        for _,control in ipairs({"/cwd /private/test", "!/context", "/context auto", "/ssh elsewhere"}) do
            event("ask",control)
            eq(request,priorRequest);eq(view.phase,"idle")
        end
        event("ask","analyze")
        eq(request.mode,"chat");eq(request.terminalBusy,true)
        local prior=client
        events.done(cx)
        pane,buffer=idle,{"shell %"}
        hooks.command_finished({pane=42,line=command,status=130},cx)
        timers[60].f(cx)
        event("ask","which error code?")
        eq(request.mode,"local")
        eq(client==prior,command=="tail -f sample")
        events.done(cx)
        event("close")
    end
    buffer=nil
end

-- Only a local drop on the active chat can introduce an attachment.
do
    calls.ask.run(cx)
    local old=mock.fs
    mock.fs={read=function(path,limit)
        eq(path,"/logs/a.yml");eq(limit,262144)
        return "password: |\n   must-hide\nport: 1234"
    end}
    local drop={origin="drop",path="/logs/a.yml",host="remote"}
    eq(hooks.openFile(drop,cx),nil)
    drop.host="local";drop.origin="cli"
    eq(hooks.openFile(drop,cx),nil)
    drop.origin="drop"
    eq(hooks.openFile(drop,cx).handled,true)
    timers[0].f(cx)
    eq(view.attachment.kind,"files")
    local text=view.attachment.text
    eq(text:find("must%-hide"),nil)
    cx.session.selection=function() return {pane=42,kind="terminal",text="should not replace"} end
    focus=42
    calls.ask.run(cx)
    eq(view.attachment.text,text)
    event("ask","read the file")
    eq(request.screen,text);eq(request.mode,"chat");eq(request.context,nil)
    events.done(cx)
    cx.session.selection=nil
    mock.fs=old
    event("close")
end

-- Failed process creation must not consume a pinned snapshot or question.
do
    local starter=rpc.start
    calls.ask.run(cx)
    buffer={"frozen-A","dev %"}
    event("attachment",nil,view.modeTicket,"screen")
    rpc.start=function() error("spawn failed") end
    event("ask","restore me")
    eq(view.restoreDraft,"restore me")
    eq(view.phase,"idle")
    eq(view.attachment.kind,"screen")
    buffer={"unseen-B","dev %"}
    rpc.start=starter
    event("ask","restore me")
    assert(request.screen:find("frozen-A",1,true) and not request.screen:find("unseen-B",1,true))
    events.done(cx);event("close");buffer=nil
end
-- Preview, remove, refresh and send use one snapshot per question. A stale
-- reply must never disclose newly selected terminal content.
do
    local selected = {pane=42,kind="terminal",text="sample\npassword: hidden"}
    function cx.session:selection(id) eq(id,42); return selected end
    local before = request
    calls.ask.run(cx)
    eq(request,before)
    eq(view.attachment.kind,"selection")
    eq(view.attachment.text,"sample\n[已隐藏]")
    selected.text="changed later"
    event("ask","question")
    eq(request.screen,"sample\n[已隐藏]");eq(request.screenSource,"selection")
    events.done(cx)
    eq(view.attachment.kind,"live")
    event("attachment",nil,view.modeTicket,"selection")
    eq(view.attachment.text,"changed later")
    event("attachment",nil,view.modeTicket,"none")
    event("ask","omit")
    eq(request.screen,nil);eq(request.context.dir,nil)
    events.done(cx)
    buffer={"latest","Authorization: hidden","dev %"}
    event("attachment",nil,view.modeTicket,"screen")
    eq(view.attachment.text,"latest\n[已隐藏]")
    buffer={"not requested"}
    event("ask","follow up")
    eq(request.screen,"latest\n[已隐藏]")
    events.done(cx)
    event("attachment",nil,view.modeTicket,"selection")
    event("ask","!private")
    eq(request.screen,nil);eq(request.context.dir,nil)
    events.done(cx)
    local staleRev=view.attachRev
    event("attachment",nil,view.modeTicket,"selection")
    receive({op="ask",text="stale",attachRev=staleRev},nil,cx)
    eq(request.mode,"chat");eq(request.screen,nil);eq(request.context,nil)
    events.done(cx)
    event("close")
    cx.session.selection=nil
    buffer={"before preview","dev %"}
    calls.ask.run(cx)
    eq(view.attachment.kind,"live")
    event("attachment",nil,view.modeTicket,"preview")
    eq(view.attachment.text,"before preview")
    buffer={"newer than preview","token=example","dev %"}
    event("ask","latest")
    eq(request.screen,"newer than preview\n[已隐藏]");eq(request.screenSource,"screen")
    local rec = view.rows[#view.rows].receipt
    eq(rec.text,request.screen);eq(rec.hidden,1);eq(rec.count,2)
    eq(rec.dir,request.context.dir);eq(rec.target,view.target)
    events.done(cx)
    buffer={"next output","dev %"}
    event("ask","follow up")
    eq(request.screen,"next output")
    events.done(cx)
    event("attachment",nil,view.modeTicket,"off")
    for _=1,2 do
        eq(view.attachment.kind,"off")
        event("ask","private chat")
        eq(request.screen,nil);eq(request.context.dir,nil)
        events.done(cx)
    end
    cx.session.selection=function() return {pane=42,kind="terminal",text="only this"} end
    event("attachment",nil,view.modeTicket,"selection")
    event("ask","manual selection")
    eq(request.screen,"only this");eq(request.context.dir,nil)
    events.done(cx)
    eq(view.attachment.kind,"off")
    cx.session.selection=nil
    event("attachment",nil,view.modeTicket,"live")
    event("ask","!private again")
    eq(request.screen,nil);eq(request.context.dir,nil)
    events.done(cx)
    event("ask","share")
    eq(request.screen,"next output")
    events.done(cx)
    event("close")
    buffer=nil
end
prompt="(venv) user@host:/remote$ unfinished command"
calls.ask.run(cx)
eq(view.mode,"local");eq(view.context.dir,pane.cwd);eq(view.target,"macOS")
event("ask","!private");eq(request.mode,"local");eq(request.screen,nil);eq(request.context.dir,nil)
events.tool("t","pwd",cx);eq(view.phase,"approval");eq(view.rows[#view.rows].mode,"local")
eq(localLaunch,nil);event("approve",nil,view.ticket)
eq(localLaunch.cwd,pane.cwd);eq(localLaunch.script,"pwd");eq(#jobs,n)
event("close");localLaunch=nil
calls.ask.run(cx)
event("ask","/cwd /tmp/example")
event("ask","pwd");eq(request.context.dir,"/tmp/example")
events.tool("t","pwd",cx)
pane.busy=true
event("approve",nil,view.ticket);eq(view.phase,"lost");eq(localLaunch,nil)
event("close")
calls.ask.run(cx);eq(view.mode,"chat");eq(view.ticket,nil)
event("close");eq(#sent,0)

-- A proposed edit replaces the command only after validation. Its new
-- approval ticket must never accept stale decisions or run when saved.
do
    pane.busy=false
    prompt="dev %"
    function cx.layout:focus(id) focus=id end
    local function pending(cmd)
        calls.ask.run(cx)
        event("ask","test")
        events.tool("local-approval",cmd,cx)
        eq(view.phase,"approval")
        return view.ticket
    end
    local old = pending("pwd")
    eq(view.rows[#view.rows].target,"macOS")
    eq(view.rows[#view.rows].dir,pane.cwd)
    eq(view.canFill,true)
    event("revise","bad\27",old)
    eq(view.rows[#view.rows].command,"pwd")
    eq(view.ticket==old,false)
    old=view.ticket
    event("revise","printf ok\r\npwd",old)
    eq(view.canFill,false)
    eq(view.rows[#view.rows].edited,true)
    eq(view.rows[#view.rows].command,"printf ok\npwd")
    event("approve_session",nil,old)
    eq(view.auto,false);eq(localLaunch,nil)
    event("approve",nil,view.ticket)
    eq(localLaunch.script,"printf ok\npwd")
    event("close");localLaunch=nil

    for _,cmd in ipairs({"pwd\n", "echo\tx"}) do
        local ticket = pending(cmd)
        eq(view.canFill,false)
        event("fill",nil,ticket)
        eq(#sent,0)
        event("close")
    end
    prompt="dev % unfinished"
    pending("pwd");eq(view.canFill,false)
    event("close")
    prompt="dev %"
    local ticket=pending("pwd")
    prompt="dev % partial"
    event("fill",nil,ticket)
    eq(#sent,0);eq(view.ticket==ticket,false)
    event("close")
    prompt="dev %"
    ticket=pending("pwd")
    event("fill",nil,ticket)
    eq(#sent,1);eq(sent[1][1],42);eq(sent[1][2],"pwd")
    eq(focus,42);eq(view.phase,"working");eq(localLaunch,nil)
    eq(view.rows[#view.rows].filled,true);eq(client.out[3],true)
    events.tool("blocked","pwd",cx)
    eq(#sent,1);eq(localLaunch,nil)
    events.done(cx);event("close")
    sent={}
end

-- Automatic diagnostics use a fixed executable and arguments. Neither a
-- script prefix nor whitespace, extra arguments or a pipe may match.
do
    pane.busy=false
    calls.ask.run(cx)
    eq(view.allowRestricted,true)
    event("enable_restricted",nil,"stale")
    eq(view.restricted,false)
    local grant = view.ticket
    event("enable_restricted",nil,grant)
    eq(view.restricted,true);eq(view.auto,false)
    event("enable_session",nil,grant)
    eq(view.auto,false)
    event("ask","diagnose")
    for input, fixed in pairs({pwd="/bin/pwd", date="/bin/date", id="/usr/bin/id",
        whoami="/usr/bin/whoami", uname="/usr/bin/uname",
        ["uname -a"]="/usr/bin/uname -a", ["uname -s"]="/usr/bin/uname -s"}) do
        events.tool("limited", input, cx)
        eq(view.phase,"running");eq(view.rows[#view.rows].command,fixed)
        eq(localLaunch.script,fixed)
        localLaunch.handlers.done("ok",0,cx)
        localLaunch=nil
    end
    for _, text in ipairs({"pwd; id", "pwd\n", "pwd\nid", "pwd ", "pwd\t", "pwd >file",
            " pwd", "uname -x", "uname -a && id", "pwd | cat", "id $(uname)", "date -s now",
            "id #pwd", "PWD", "/bin/pwd", "id -u", "ls"}) do
        events.tool("check",text,cx)
        eq(view.phase,"approval");eq(localLaunch,nil)
        event("deny",nil,view.ticket)
        eq(view.restricted,true)
    end
    events.tool("check","printf ok",cx)
    event("approve",nil,view.ticket)
    eq(localLaunch.script,"printf ok");eq(view.restricted,true)
    localLaunch.handlers.done("ok",0,cx);localLaunch=nil
    events.tool("fail","id",cx)
    localLaunch.handlers.done("failed",1,cx);localLaunch=nil
    eq(view.restricted,false)
    events.done(cx)
    event("enable_restricted",nil,view.ticket)
    eq(view.restricted,true)
    event("ask","/cwd /tmp")
    eq(view.restricted,false)
    event("enable_restricted",nil,view.ticket)
    event("mode",nil,view.modeTicket,"terminal")
    eq(view.restricted,false);eq(view.allowRestricted,false)
    event("mode",nil,view.modeTicket,"background")
    eq(view.allowRestricted,true);eq(view.restricted,false)
    event("enable_restricted",nil,view.ticket)
    hooks.command_started({pane=42},cx)
    eq(view.restricted,false)
    event("close")
    mock.runtime.os = "windows"
    calls.ask.run(cx)
    eq(view.allowRestricted,false)
    event("enable_restricted",nil,view.ticket)
    eq(view.restricted,false)
    event("close")
    mock.runtime.os = "macos"
end

-- A new tab from cx.hosts:terminal carries kind=agent even for ordinary
-- OpenSSH. Verify the real foreground and keep the generated SSH config.
local previousRun = mock.process.run
local profilePath = "/fixture Application Support/ssh-connect.config"
mock.json.decode = function()
    return {pane=42,child={pid=273},group=273,foreground={
        pid=273,name="ssh",argv={"ssh","-o","SendEnv=TERM_PROGRAM","-F",profilePath,"fixture"}
    }}
end
mock.process.run = function(argv, _, cb)
    if argv[1] == "tern" then
        eq(argv[2],"process")
        cb({status=0,stdout="fixture-process"},cx)
    else
        eq(argv[1],"/usr/bin/ssh")
        local marker = assert(argv[#argv]:match("(ternask_%x+)"))
        cb({status=0,stdout="\n" .. marker .. ":fixture\n"},cx)
    end
end
pane={kind="agent",program="/bin/zsh",at_prompt=true,busy=false,cwd="/fixture"}
prompt="user@fixture:~$"
eq(calls.ask.available(cx),true)
calls.ask.run(cx)
eq(view.mode,"ssh");eq(view.target,"fixture");eq(view.reason,"reason_ssh_direct")
event("ask","check")
events.tool("manager","pwd",cx)
eq(view.phase,"approval")
event("approve",nil,view.ticket)
eq(view.phase,"running")
eq(table.concat(proc.argv,"\0"):find("-F\0"..profilePath.."\0",1,true)~=nil,true)
event("close")

-- Even with the separate SSH channel available, a running log follower in
-- Auto mode should be answered from the screen. No tool or grants survive.
do
    local count = #jobs
    buffer={prompt .. " tail -f service.log", "WARN retrying now"}
    calls.ask.run(cx)
    eq(view.mode,"ssh");eq(view.readOnly,true);eq(view.allowRestricted,false)
    event("ask","analyze the log")
    eq(request.mode,"chat");eq(request.terminalBusy,true)
    eq(request.screen:find("WARN retrying now",1,true)~=nil,true)
    events.tool("blocked","ls logs",cx)
    eq(client.out[3],true);eq(#jobs,count);eq(#sent,0)
    events.done(cx)
    buffer={prompt}
    event("ask","check")
    eq(request.mode,"ssh");eq(view.readOnly,false)
    events.done(cx)
    event("attachment",nil,view.modeTicket,"screen")
    buffer={"unseen content",prompt}
    event("ask","/ssh elsewhere")
    eq(view.attachment.kind,"none")
    event("ask","after target change")
    eq(request.screen,nil);eq(request.context.dir,nil)
    event("close")
    buffer=nil
end

-- Only a verified SSH background destination receives automatic diagnostics.
prompt="user@fixture$"
calls.ask.run(cx)
eq(view.allowRestricted,true)
event("enable_restricted",nil,view.ticket)
eq(view.restricted,true)
event("ask","diagnose")
events.tool("remote-limited","uname -s",cx)
ready("/usr/bin/uname -s");finish(0,"Linux")
events.tool("remote-review","uname -s | cat",cx)
eq(view.phase,"approval")
event("deny",nil,view.ticket)
events.tool("remote-cancel","pwd",cx)
eq(view.phase,"running")
event("revoke_session")
proc.opts.stdout(proc.ready,cx)
eq(#proc.writes,0);eq(view.restricted,false)
event("close")

-- Per-pane preferences never confer a blanket grant. Manual SSH switches
-- targets, while returning to the original pane restores its warning.
do
    local dir="/tmp/fixture/tern-ssh-hosts/"
    local h={version=1,pane=42,alias="tern-ssh-srv",route={"Gateway","App"},
        config="ssh-connect-"..string.rep("a",64)..".config",policy="ask",production=true}
    local plugin,fs,decode,run=mock.plugin,mock.fs,mock.json.decode,mock.process.run
    mock.plugin={data="/tmp/fixture/tern-ask"}
    mock.fs={read=function() return "hint" end}
    mock.json.decode=function(raw)
        if raw=="hint" then return h end
        return {pane=42,child={pid=273},group=273,foreground={
            pid=273,name="ssh",argv={"ssh","-F",dir..h.config,h.alias}}}
    end
    buffer={prompt}
    calls.ask.run(cx)
    eq(view.route,"Gateway → App");eq(view.production,true);eq(view.probed,"fixture")
    eq(view.mode,"ssh");eq(view.reason,"reason_ssh_managed_jump");eq(view.auto,false)
    eq(view.ticket,nil);eq(view.allowIdleSession,false);eq(view.allowRestricted,false)
    event("ask","production")
    events.tool("prod","pwd",cx)
    eq(view.phase,"approval")
    event("approve_session",nil,view.ticket)
    eq(view.phase,"approval");eq(view.auto,false)
    event("deny",nil,view.ticket)
    events.done(cx)
    event("ask","/ssh elsewhere")
    eq(view.route,nil);eq(view.production,false);eq(view.probed,nil)
    event("mode",nil,view.modeTicket,"terminal")
    eq(view.production,true);eq(view.mode,"terminal");eq(view.target,"fixture");eq(view.route,"Gateway → App")
    event("close")
    h.production,h.policy=false,"restricted"
    calls.ask.run(cx)
    eq(view.mode,"ssh");eq(view.auto,false);eq(view.production,false);eq(view.restricted,true)
    event("close")
    h.policy="chat"
    mock.process.run=function(argv,opts,cb)
        eq(argv[1],"tern") -- no automatic SSH probe in chat-only mode
        run(argv,opts,cb)
    end
    calls.ask.run(cx)
    eq(view.mode,"chat");eq(view.preference,"chat");eq(view.auto,false);eq(view.probed,nil)
    event("close")
    mock.plugin,mock.fs,mock.json.decode,mock.process.run=plugin,fs,decode,run
    buffer=nil
end

-- Interactive bastion (JumpServer) auto-routes to Current terminal, never leaks
-- scrollback history to the model, requires explicit first approval, runs with
-- markers, ignores own command_started/command_finished, and guards Ctrl+C.
do
    local bastionInfo = {pane=42,child={pid=100},group=300,foreground={
        pid=300,name="ssh",argv={"/usr/bin/ssh","relay-example"}
    }}
    mock.json.decode = function() return bastionInfo end
    mock.process.run = function(argv, _, cb)
        eq(argv[1],"tern")
        cb({status=0,stdout="bastion-proc"},cx)
    end
    pane={kind="terminal",program="zsh",running={line="ssh relay-example",ms=5000},cwd="/fixture"}
    prompt="alice@VM-10-0-0-12:~$"
    buffer={"ready on target", prompt}
    scrollbackBuffer={
        "user@laptop ~ % ssh relay-example",
        "SECRET_BASTION_HISTORY_TOKEN=should_never_reach_model",
        "user login success",
        "SSH资源(8)",
        "显示SSH资源列表",
        "请选择SSH资源登录方式",
        "资源已被管控，一切操作将被记录",
        "验证成功!",
        "ready on target",
        prompt,
    }
    sent = {}
    calls.ask.run(cx)
    eq(view.mode,"terminal");eq(view.reason,"reason_bastion")
    eq(view.preference,"auto");eq(view.target,"vm-10-0-0-12")
    eq(view.allowIdleSession,false);eq(view.auto,false)
    eq(view.options.background,true);eq(view.options.terminal,true)

    -- Ask a question: scrollback history must NOT leak into request.screen.
    event("ask","check uname")
    eq(startedMode,"terminal")
    eq(request.mode,"terminal")
    eq(request.screen:find("SECRET_BASTION_HISTORY_TOKEN",1,true),nil)
    eq(request.screen:find("ready on target",1,true)~=nil,true)

    -- While the outer SSH PID and line never change, an inner tail can
    -- start between the question and the model's proposed tool.
    buffer={prompt.." tail -f service.log","ERROR fresh-1"}
    events.tool("busy-tool","ls logs",cx)
    eq(view.phase,"working");eq(client.out[3],true);eq(#sent,0);eq(view.readOnly,true)
    events.done(cx)
    local session=client
    for _, command in ipairs({"tail -f service.log", "top", "kubectl logs -f deploy/api"}) do
        buffer={prompt.." "..command,"INFO fresh-2","password=redacted","WARN retry"}
        event("ask","analyze the output")
        eq(request.mode,"chat");eq(request.terminalBusy,true)
        eq(request.screen:find("INFO fresh-2",1,true)~=nil,true)
        eq(request.screen:find("redacted",1,true),nil)
        eq(client,session)
        events.tool("forbidden","whoami",cx)
        eq(view.phase,"working");eq(#sent,0);eq(client.out[3],true)
        events.done(cx)
    end
    -- A previously approved command never crosses a foreground change.
    buffer={prompt}
    event("ask","first review")
    events.tool("first-review","date",cx)
    eq(view.phase,"approval")
    buffer={"[ops@node logs]$ tail -f service.log","INFO in progress"}
    event("approve_session",nil,view.ticket)
    eq(#sent,0);eq(view.auto,false);eq(view.readOnly,true);eq(client.out[3],true)
    events.done(cx)
    -- The SSH process check is asynchronous. Re-read the prompt afterwards.
    buffer={prompt}
    event("ask","second review")
    events.tool("late","date",cx)
    local run=mock.process.run
    local finishVerify
    mock.process.run=function(_,_,cb) finishVerify=cb end
    event("approve",nil,view.ticket)
    eq(view.phase,"running");eq(#sent,0)
    buffer={prompt.." top","PID CPU COMMAND"}
    finishVerify({status=0,stdout="bastion-proc"},cx)
    eq(view.phase,"working");eq(#sent,0);eq(client.out[3],true)
    mock.process.run=run
    events.done(cx)
    buffer={prompt}
    event("ask","back at the prompt")
    eq(client,session);eq(request.mode,"terminal");eq(view.readOnly,false)
    -- First command MUST require explicit approval.
    events.tool("jm1","uname -s",cx)
    eq(view.phase,"approval");eq(#sent,0)
    event("approve",nil,view.ticket)
    eq(view.phase,"running");eq(#sent,1)
    local cmdSent = sent[1][2]
    local m1, m2 = cmdSent:match("'(ternask_[0-9a-f]+)' '([0-9a-f]+)'")
    assert(m1 and m2, "split markers present in foreground launch")
    local fullMarker = m1 .. m2

    -- Own command_started / command_finished events must NOT halt the chat.
    hooks.command_started({pane=42, line=cmdSent}, cx)
    eq(view.phase,"running")

    -- Simulate BEGIN and streaming output, then active interrupt -> sends Ctrl+C.
    scrollbackBuffer = {prompt .. " " .. cmdSent:sub(1,-2), fullMarker .. ":B", "Linux"}
    timers[150].f(cx)
    eq(view.canInterrupt,true)
    event("interrupt",nil,view.ticket)
    eq(#sent,2);eq(sent[2][2],"\3");eq(view.interrupting,true)
    table.insert(scrollbackBuffer, fullMarker .. ":E:130")
    hooks.command_finished({pane=42, line=cmdSent, status=130}, cx)
    eq(view.phase,"working")
    eq(client.out[2]:find("当前终端命令已中止",1,true)~=nil,true)
    events.done(cx)
    eq(view.phase,"idle");eq(view.allowIdleSession,true)

    -- After a visible bastion transition, isolate the new host even when
    -- the last line is output rather than a prompt.
    buffer={prompt.." exit","Connection to A closed.","Opt> 2","bob@node-b:~$ tail -f app.log","NEW-INFO-B"}
    scrollbackBuffer=buffer
    event("ask","new host?")
    eq(view.target,"node-b");eq(view.auto,false);eq(request.mode,"chat");eq(session.stopped,true)
    eq(request.screen,"bob@node-b:~$ tail -f app.log\nNEW-INFO-B")
    eq(view.rows[#view.rows].receipt.source,"node-b · 窗格 #42")
    events.done(cx)
    buffer={"bob@node-b:~$ exit","Connection to B closed.","Opt> 1","sensitive menu text"}
    scrollbackBuffer=buffer
    event("ask","where?")
    eq(request.screen,nil);eq(request.mode,"chat")
    events.done(cx)
    buffer={prompt};scrollbackBuffer=buffer
    event("ask","returned")
    eq(view.target,"vm-10-0-0-12")
    events.done(cx)

    -- Forced background mode on failing SSH NEVER falls back to foreground terminal.
    local sentBefore = #sent
    event("mode",nil,view.modeTicket,"background")
    eq(view.preference,"background");eq(view.mode,"ssh");eq(view.auto,false)
    eq(client.stopped,true)
    event("ask","try bg")
    eq(startedMode,"ssh")
    events.tool("bgfail","uname",cx)
    eq(view.phase,"approval")
    event("approve",nil,view.ticket)
    proc.opts.stderr("Permission denied (publickey)",cx)
    proc.opts.exit({status=255},cx)
    eq(#sent,sentBefore)
    eq(client.out[3],true)
    eq(client.out[2]:find("当前终端执行",1,true)~=nil,true)
    events.done(cx)

    -- Switching to chat-only resets client and passes mode="chat" (zero tools).
    event("mode",nil,view.modeTicket,"chat")
    eq(view.mode,"chat");eq(view.preference,"chat");eq(view.auto,false)
    event("ask","just explain")
    eq(startedMode,"chat")
    events.done(cx)

    -- /ssh rebinding works even from an already recognized session and resets auth.
    event("mode",nil,view.modeTicket,"terminal")
    eq(view.mode,"terminal")
    event("ask","/ssh fixture")
    eq(view.mode,"ssh");eq(view.target,"fixture");eq(view.auto,false)
    eq(view.reason,"reason_manual_ssh")
    event("close")
    scrollbackBuffer, buffer = nil, nil
    sent = {}
end

-- Dynamic Auto switch mid-session: SSH with session auto-approval -> user enters
-- container -> Auto switches to Current terminal and MUST revoke s.auto!
do
    local sshInfo = {pane=42,child={pid=100},group=301,foreground={
        pid=301,name="ssh",argv={"/usr/bin/ssh","fixture"}
    }}
    mock.json.decode = function() return sshInfo end
    mock.process.run = function(argv, _, cb)
        if argv[1] == "tern" then
            cb({status=0,stdout="ssh-proc"},cx)
        else
            local marker = assert(argv[#argv]:match("(ternask_%x+)"))
            cb({status=0,stdout="\n" .. marker .. ":fixture\n"},cx)
        end
    end
    pane={kind="terminal",program="zsh",running={line="ssh fixture",ms=5000},cwd="/fixture"}
    prompt="work@fixture:~$"
    buffer={"Welcome", prompt}
    scrollbackBuffer={"apple@mac ~ % ssh fixture", "Welcome", prompt}
    calls.ask.run(cx)
    eq(view.mode,"ssh");eq(view.reason,"reason_ssh_direct")
    event("enable_session",nil,view.ticket)
    eq(view.auto,true)

    -- Now user enters a Docker container inside the SSH pane!
    prompt="root@8f3a2c1b4d9e:/workspace#"
    buffer={"root@8f3a2c1b4d9e:/workspace#"}
    scrollbackBuffer={
        "apple@mac ~ % ssh fixture",
        "work@fixture:~$ docker exec -it triton bash",
        "root@8f3a2c1b4d9e:/workspace#",
    }
    event("ask","check gpu inside container")
    eq(view.mode,"terminal");eq(view.reason,"reason_container")
    eq(view.auto,false);eq(view.allowIdleSession,false)
    events.tool("cont1","nvidia-smi",cx)
    eq(view.phase,"approval");eq(#sent,0)
    -- Approve for session, then verify target prompt change revokes s.auto!
    event("approve_session",nil,view.ticket)
    eq(view.auto,true);eq(#sent,1)
    local m1, m2 = sent[1][2]:match("'(ternask_[0-9a-f]+)' '([0-9a-f]+)'")
    local fm = m1 .. m2
    scrollbackBuffer = {fm .. ":B", "GPU 0", fm .. ":E:0"}
    timers[150].f(cx)
    events.done(cx)
    eq(view.auto,true)
    -- Prompt host changes to another server -> s.auto MUST be revoked!
    prompt="work@other-node:~$"
    buffer={prompt}
    scrollbackBuffer={prompt}
    event("ask","check again")
    eq(view.auto,false);eq(view.target,"other-node")
    events.tool("cont2","hostname",cx)
    eq(view.phase,"approval")
    event("deny",nil,view.ticket);events.done(cx)
    event("close")
    scrollbackBuffer, buffer = nil, nil
    sent = {}
end

-- Auto SSH probe failure routes cleanly to Current terminal (background unavailable).
do
    local sshInfo = {pane=42,child={pid=100},group=302,foreground={
        pid=302,name="ssh",argv={"/usr/bin/ssh","relay-cleared"}
    }}
    mock.json.decode = function() return sshInfo end
    mock.process.run = function(argv, _, cb)
        if argv[1] == "tern" then
            cb({status=0,stdout="ssh-proc"},cx)
        else
            cb({status=255,stdout="",stderr="Permission denied"},cx)
        end
    end
    pane={kind="terminal",program="zsh",running={line="ssh relay-cleared",ms=5000},cwd="/fixture"}
    prompt="alice@VM-10-0-0-12:~$"
    buffer={prompt}
    scrollbackBuffer={prompt}
    calls.ask.run(cx)
    eq(view.mode,"terminal");eq(view.reason,"reason_background_unavailable")
    eq(view.auto,false);eq(view.allowIdleSession,false)
    event("close")
    scrollbackBuffer, buffer = nil, nil
end

-- Local interactive Docker container auto-routes to Current terminal.
do
    local dockerInfo = {pane=42,child={pid=100},group=400,foreground={
        pid=400,name="docker",argv={"docker","exec","-it","web","bash"}
    }}
    mock.json.decode = function() return dockerInfo end
    mock.process.run = function(argv, _, cb)
        eq(argv[1],"tern")
        cb({status=0,stdout="docker-proc"},cx)
    end
    pane={kind="terminal",program="zsh",running={line="docker exec -it web bash",ms=2000},cwd="/fixture"}
    prompt="root@web123:/app#"
    buffer={prompt}
    scrollbackBuffer={prompt}
    calls.ask.run(cx)
    eq(view.mode,"terminal");eq(view.reason,"reason_container")
    eq(view.options.background,false);eq(view.options.terminal,true)
    event("close")
    scrollbackBuffer, buffer = nil, nil
end

-- Local idle zsh switched to Current terminal tolerates pane.program changing
-- to "sh" while Ask's own foreground script runs.
do
    mock.process.run = function(_, _, cb) cb({status=1,stdout=""},cx) end
    mock.json.decode = nil
    pane={kind="terminal",program="zsh",at_prompt=true,busy=false,cwd="/fixture"}
    prompt="pp %"
    buffer={prompt}
    scrollbackBuffer={prompt}
    calls.ask.run(cx)
    eq(view.mode,"local")
    event("mode",nil,view.modeTicket,"terminal")
    eq(view.mode,"terminal")
    event("ask","run fg on local zsh")
    events.tool("loc-fg-1","printf OK",cx)
    eq(view.phase,"approval")
    local sentBefore = #sent
    event("approve",nil,view.ticket)
    eq(view.phase,"running");eq(#sent,sentBefore+1)
    local cmdSent = sent[#sent][2]
    local m1, m2 = cmdSent:match("'(ternask_[0-9a-f]+)' '([0-9a-f]+)'")
    assert(m1 and m2)
    -- Simulate Tern updating pane.program to "sh" and pane.busy=true while running.
    pane.program = "sh"
    pane.busy = true
    scrollbackBuffer = {prompt, m1 .. m2 .. ":B", "OK", m1 .. m2 .. ":E:0"}
    timers[150].f(cx)
    eq(view.phase,"working")
    eq(client.out[3],false)
    assert(client.out[2]:find("OK",1,true)~=nil)
    pane.program = "zsh"
    pane.busy = false
    events.done(cx)
    event("enable_session",nil,view.ticket);eq(view.auto,true)
    event("ask","next")
    event("hide");eq(view.auto,false)
    events.tool("hidden","echo HIDDEN",cx)
    eq(view.phase,"approval");eq(#sent,sentBefore+1)
    calls.ask.run(cx);eq(focus,90)
    event("deny",nil,view.ticket)
    events.done(cx)
    event("close")
    sent = {}
    scrollbackBuffer, buffer = nil, nil
end

mock.process.run = previousRun
mock.json.decode=nil
pane={kind="agent",program="/bin/zsh",at_prompt=true,busy=false,cwd="/fixture"}
calls.ask.run(cx)
eq(view.mode,"chat");eq(view.ticket,nil);event("close")
eq(#sent,0)
-- A read-only reference can neither inherit nor restore old approval tickets.
do
    local savedPane, savedRead = cx.session.pane, cx.session.read
    local savedList, savedTabs = cx.session.panes, cx.session.tabs
    local original, originalBuffer = pane, buffer
    pane = {pane=42, tab=8, kind="terminal", program="zsh", at_prompt=true, busy=false, cwd="/fixture"}
    buffer = {"LOCAL-OUTPUT", "local %"}
    local peer = {pane=44, tab=9, kind="terminal", program="zsh", cwd="/fixture",
        running={line="ssh bastion",ms=5000}, busy=true}
    local peerRows = {"alice@previous:/tmp$ date", "OLD-SERVICE-ONLY",
        "bob@new:/tmp$ date", "NEW-SERVICE-ONLY", "password=DO-NOT-SHARE", "bob@new:/tmp$"}
    function cx.session:panes() return {pane,peer} end
    function cx.session:tabs() return {{id=8,name="apps"},{id=9,name="logs"}} end
    function cx.session:pane(id)
        if id==44 then return peer end
        return savedPane(self,id)
    end
    function cx.session:read(id,opts)
        if id==44 then
            eq(opts.scrollback,false)
            return {lines=peerRows}
        end
        return savedRead(self,id,opts)
    end
    local function attach(value)
        receive({op="attachment",value=value,ticket=view.modeTicket,rev=view.attachRev}, nil, cx)
    end
    local function ask(text,rev)
        receive({op="ask",text=text,attachRev=rev or view.attachRev},nil,cx)
    end
    local function blocked()
        eq(request.mode,"chat")
        eq(request.context and request.context.dir,nil)
        local writes, launches = #sent,#jobs
        events.tool("unexpected","pwd",cx)
        eq(client.out[3],true);eq(view.phase,"working")
        eq(localLaunch,nil);eq(#sent,writes);eq(#jobs,launches)
        events.done(cx)
    end
    calls.ask.run(cx)
    eq(view.mode,"local")
    local oldTicket = assert(view.ticket)
    ask("/scroll")
    attach("srcconfirm")
    eq(view.attachment.kind,"scroll")
    event("enable_session",nil,oldTicket)
    eq(view.auto,false)
    ask("!analyze without the excerpt")
    eq(request.screen,nil)
    blocked()
    event("close")

    -- The selected peer has moved between hosts in the same terminal grid.
    -- Check the exact preview as well as what crossed the model boundary.
    calls.ask.run(cx)
    event("enable_restricted",nil,view.ticket)
    eq(view.restricted,true)
    ask("/panes @44")
    attach("srcread")
    local preview = view.sourceReview.preview.text
    eq(preview:find("NEW-SERVICE-ONLY",1,true)~=nil,true)
    eq(preview:find("OLD-SERVICE-ONLY",1,true),nil)
    eq(preview:find("DO-NOT-SHARE",1,true),nil)
    attach("srcconfirm")
    eq(view.restricted,false)
    ask("compare the selected output")
    eq(request.screen,preview);eq(request.screenSource,"panes")
    blocked()
    event("close")

    -- A submit queued before the selected pane disappeared must not turn
    -- the question into a normal local command request with auto-approval.
    calls.ask.run(cx)
    event("enable_session",nil,view.ticket)
    eq(view.auto,true)
    ask("/panes @44")
    attach("srcread")
    attach("srcconfirm")
    eq(view.attachment.kind,"panes");eq(view.auto,false)
    local oldRev, previous = view.attachRev, request
    peer.exited = 0
    hooks.pane_closed({pane=44},cx)
    ask("analyze the problem",oldRev)
    if view.phase=="working" then
        eq(request.screen,nil)
        blocked()
    else
        eq(view.phase,"idle");eq(request,previous)
    end
    eq(localLaunch,nil)
    event("close")
    cx.session.pane,cx.session.read = savedPane,savedRead
    cx.session.panes,cx.session.tabs = savedList,savedTabs
    pane,buffer = original,originalBuffer
end

-- Journal navigation must preserve approved sources, while a branch drops old routing and grants.
do
    local oldKV, oldPane, oldBuffer, oldPrompt = mock.kv, pane, buffer, prompt
    local db
    mock.kv = {get=function() return db end, set=function(_,v) db=v end}
    local function journal(action,index)
        receive({op="journal",ticket=view.modeTicket,revision=view.journal and view.journal.revision,
            action=action,index=index},nil,cx)
    end
    local function branch()
        journal("open"); journal("show",1); journal("branch",1)
        eq(view.mode,"chat"); eq(view.auto,false); eq(view.attachment.kind,"off")
    end
    local function idle()
        pane={kind="terminal",program="zsh",at_prompt=true,busy=false,cwd="/fixture"}
        prompt="fixture %"
        buffer={"SOURCE-A",prompt}
    end
    idle()
    calls.ask.run(cx)
    event("ask","saved")
    events.text("summary",cx)
    events.done(cx)
    journal("open"); journal("save"); journal("back")

    event("ask","/scroll")
    receive({op="attachment",value="srcconfirm",ticket=view.modeTicket,rev=view.attachRev},nil,cx)
    eq(view.attachment.kind,"scroll")
    journal("open"); journal("back")
    receive({op="ask",text="send approved",attachRev=view.attachRev},nil,cx)
    eq(view.phase,"working"); eq(request.question,"send approved")
    eq(request.mode,"chat"); eq(request.screenSource,"scroll")
    assert(request.screen:find("SOURCE-A",1,true))
    events.done(cx)
    event("close")

    calls.ask.run(cx)
    event("ask","/ssh fixture")
    eq(view.mode,"ssh"); eq(view.target,"fixture")
    event("enable_session",nil,view.ticket); eq(view.auto,true)
    branch()
    event("ask","check")
    eq(request.mode,"chat"); eq(request.screen,nil); assert(request.previousChat)
    events.done(cx)
    event("mode",nil,view.modeTicket,"auto")
    eq(view.mode,"local"); eq(view.auto,false)
    event("close")

    calls.ask.run(cx)
    branch()
    event("ask","/ssh fixture-b")
    event("ask","check after changing destination")
    eq(request.previousChat,nil)
    events.done(cx)
    event("close")

    -- The temporary local viewer must not re-enable tools in a chat-only branch.
    pane={kind="terminal",program="zsh",at_prompt=false,busy=true,cwd="/fixture",
        running={line="tail -f stream.log",ms=4000}}
    buffer={"ERROR"}
    calls.ask.run(cx)
    branch()
    idle()
    hooks.command_finished({pane=42,line="tail -f stream.log",status=130},cx)
    timers[60].f(cx)
    event("ask","check after finishing tail")
    eq(request.mode,"chat"); eq(#request.previousChat,1)
    eq(view.rows[#view.rows].receipt.historyTurns,1)
    events.done(cx)
    event("close")

    pane={kind="terminal",program="zsh",at_prompt=false,busy=true,cwd="/fixture",
        running={line="tail -f stream.log",ms=4000}}
    buffer={"ERROR"}
    calls.ask.run(cx)
    branch()
    event("ask","check")
    events.done(cx)
    local was, disabled = client
    client.prompt=function(_,_,disable) disabled=disable; return true end
    idle()
    hooks.command_finished({pane=42,line="tail -f stream.log",status=130},cx)
    timers[60].f(cx)
    event("ask","still chat")
    eq(view.mode,"chat"); eq(request.mode,"chat")
    eq(startedMode=="chat" or (client==was and disabled==true),true)
    events.done(cx)
    event("close")
    mock.kv, pane, buffer, prompt = oldKV, oldPane, oldBuffer, oldPrompt
end


focus=nil
eq(calls.ask.available(cx),false)
for _,platform in ipairs({"windows","linux"}) do
    mock.runtime.os=platform
    assert(loadfile("window.luau","t",env))()
    hooks.window_start(cx)
    eq(calls.ask.keys[1],"ctrl+alt+a")
    eq(#calls.ask.keys,1)
    eq(calls.question,nil)
    timers[0].f(cx)
    eq(installedBinding,nil)
end
print(count.." checks passed")
