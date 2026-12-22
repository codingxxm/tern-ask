dofile("tests/catalog.lua")
-- Run with Lua 5.4 from the package root. No network or real Tern session.
local remote = dofile("remote.luau")
local count = 0
local function eq(got, expected)
    count = count + 1
    assert(got == expected, ("expected %s, got %s"):format(tostring(expected), tostring(got)))
end

for _, line in ipairs({"ssh example", "ssh -J jump user@example", "command ssh host",
                       "/usr/bin/ssh foo", "tern ssh -p 22 host", "exec ssh name"}) do
    eq(remote.isSSH({kind = "terminal", running = {line = line}}), true)
end
for _, line in ipairs({"echo ssh test", "ssh-keygen", "ssh-add -l", "scp a b", "tern ask hello"}) do
    eq(remote.isSSH({kind = "terminal", running = {line = line}}), false)
end
eq(remote.isSSH({kind = "terminal", program = "ssh", exited = 0}), false)
eq(remote.isSSH({kind = "agent", program = "ssh"}), false)
for _, line in ipairs({"dev@vm:~$ ", "[root@vm etc]#", "❯", "%", "work ›", "➜  src git:(main)", "➜  ~", "λ"}) do
    eq(remote.prompt(line), true)
end
for _, line in ipairs({"", "Password:", "dev@vm:~$ curl https://a", "vm$ echo $", "vm$ echo >",
                      "dev@vm:~$ cat", "dev@vm:~$ cat foo", "vm$ sudo", "[sudo] password for dev:"}) do
    eq(remote.prompt(line), false)
end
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

local append, output = remote.collector()
append("hello");append("Authorization: test");append("-----BEGIN OPENSSH PRIVATE KEY-----")
append("partial");append("-----END OPENSSH PRIVATE KEY-----");append("\27[31mOK\27[0m")
eq(output(),"hello\n[已隐藏]\n[已隐藏]\n[已隐藏]\n[已隐藏]\nOK")
for i=1,250 do append("out") end
eq(output():find("[输出已截断]",1,true)~=nil,true)
eq(append("extra"),nil)

-- Minimal host, window and RPC doubles for the session/approval boundary.
local calls, hooks, events = {}, {}, {}
local focus, pane, chat, sent = 42, {kind="terminal",program="zsh"}, nil, {}
local prompt = "tester@fixture:~$"
local timers,clock,client,request,view,receive = {},0
local openFromCarly, preference, startedWith
local mock = {
    carly = {export=function(id, info, fn)
        eq(id, "open");eq(info.sig, "() -> boolean")
        openFromCarly = fn
    end},
    i18n={locale=function() return "zh" end},
    json={array=function(x)return x end, encode=function(x) request=x;return "json" end},
    sha256=function()clock=clock+1;return string.format("%016x",clock) end,
    now=function()return clock end,
    command=function(c) calls[c.id]=c end,
    on=function(k,f) hooks[k]=f end,
    timer=function(ms,f)
        local t={f=f,cancel=function(self) self.off=true end}
        timers[ms]=t
        return t
    end,
}
local rpc={start=function(cb, model)
    startedWith=model
    events=cb
    client={stop=function(self)self.stopped=true end,
        prompt=function(_,q) return q=="SSH question (JSON)\njson" end,
        result=function(self,id,text,err)self.out={id,text,err} end}
    return client
end}
-- Use the actual SSH transport against a process double. The foreground
-- window may only receive a literal '?' when the key is passed through.
local jobs, proc = {}, nil
mock.process = {spawn = function(argv, opts)
    eq(argv[1],"/usr/bin/ssh")
    eq(argv[#argv-2],"--")
    eq(argv[#argv-1],"fixture")
    eq(opts.split,"lines")
    eq(opts.env.SSH_ASKPASS_REQUIRE,"never")
    proc={opts=opts, writes={}, argv=argv, ready=assert(argv[#argv]:match("sshask_%x+:READY"))}
    function proc:write(line) assert(not self.killed); table.insert(self.writes,line) end
    function proc:kill() self.killed=true end
    jobs[#jobs+1]=proc
    return proc
end}
local transport=assert(loadfile("background.luau","t",setmetatable({require=function(m)
    return package.loaded[m] or assert(({tern=mock,["./remote"]=remote})[m])
end},{__index=_G})))()
local target=dofile('target.luau')
local cx={session={},hosts={},layout={},settings={}}
function cx.settings:get(key) eq(key,"carly.model");return preference end
function cx.session:focused() return focus end
function cx.session:pane(id) if id==42 then return pane else return chat end end
local buffer
function cx.session:read(id,opts)
    eq(id,42)
    return {lines=buffer or {"test$ ssh fixture","used 73%",prompt}}
end
function cx:new_block(kind,args,how)
    eq(how,"over");eq(kind,"ssh-ask.chat")
    chat={kind="plugin"};focus=90;return focus
end
function cx:run(id,text) eq(id,42); eq(text,"?");table.insert(sent,text) end
function cx:toast(level, text) eq(level, "warning") end
function cx.layout:close(id)eq(id,90);focus=42;chat=nil end
function cx.hosts:send(host,d)
    eq(host,"local")
    return {next=function(_,f)
        if d.op=="input" then receive=f
        else view=d;f({ok=true},nil,cx) end
    end}
end
local function event(op,text,ticket)
    receive({op=op,text=text,ticket=ticket},nil,cx)
end
local env = setmetatable({require=function(m)
    return package.loaded[m] or assert(({tern=mock,["./remote"]=remote,["./rpc"]=rpc,["./target"]=target,["./background"]=transport})[m])
end},{__index=_G})
assert(loadfile("window.luau","t",env))()
hooks.window_start(cx)
eq(openFromCarly(cx),false)
eq(#calls.question.keys,0)
pane={kind="terminal",program="ssh",running={line="ssh fixture",ms=1000}}
hooks.command_started({pane=42},cx)
eq(calls.question.keys[1],"?")
preference="provider/example"
local exportCall={wait=function(_,ms) eq(ms,3000);return "waiting" end,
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
calls.question.run(cx)
eq(table.remove(sent),"?")
local function question(q, ps1)
    prompt=ps1 or "dev@fixture$";pane.running.ms=1000
    calls.question.run(cx)
    eq(view.phase,"idle");eq(view.auto,false)
    event("ask",q or "uname")
    eq(view.phase,"working")
end
local function ready(script)
    eq(view.phase,"running");eq(#proc.writes,0)
    proc.opts.stdout("Login banner",cx)
    proc.opts.stdout("sshask_0000:READY",cx)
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
question()
eq(startedWith,nil)
eq(request.screen,"used 73%\ndev@fixture$")
eq(request.sshAvailable,true)
events.text("正在",cx);events.text("检查",cx);timers[40].f(cx)
eq(view.rows[#view.rows].text,"正在检查")
events.tool("t","uname -s",cx)
eq(view.phase,"approval");eq(#jobs,0)
event("approve",nil,"stale")
eq(#jobs,0)
event("deny",nil,view.ticket)
eq(client.out[3],true);eq(#jobs,0)
events.done(cx)
event("ask","再查一次")
events.tool("t2","uname -s",cx)
local ticket=view.ticket
event("approve",nil,ticket)
event("approve",nil,ticket)
eq(#jobs,1);eq(view.phase,"running")
event("interrupt",nil,ticket)
eq(#proc.writes,0)
ready("uname -s")
eq(timers[30000].off,true)
proc.opts.stdout("running",cx)
timers[40].f(cx)
eq(view.rows[#view.rows].output,"running")
clock=clock+46000;timers[1000].f(cx)
eq(view.elapsed,46);eq(client.stopped,nil)
clock=clock+7200000;timers[1000].f(cx)
eq(view.elapsed,7246);eq(client.stopped,nil)
eq(#proc.writes,1)
finish(0,"Linux")
eq(client.out[2],"exit 0\nrunning\nLinux");eq(client.out[3],false)
event("interrupt",nil,ticket);eq(#proc.writes,1)
events.done(cx);event("close")
eq(focus,42);eq(client.stopped,true)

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
    eq(#jobs,count);eq(view.phase,"lost")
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
        proc.opts.exit({status=255},cx)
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

pane.running.line="ssh fixture && echo test"
question()
eq(request.sshAvailable,false)
local n=#jobs
events.tool("t","pwd",cx)
eq(#jobs,n);eq(#sent,0);eq(client.out[3],true)
event("close")
pane={kind="terminal",program="zsh"}
hooks.command_finished({pane=42},cx)
eq(#calls.question.keys,0)
print(count.." checks passed")
