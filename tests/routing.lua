-- Resolve fixtures through the real target parser. No calls to Tern, ps or SSH.
dofile("tests/catalog.lua")
local target = dofile("target.luau")
package.loaded["./target"] = target
local detect = dofile("detect.luau")
local count, pending, processInfo = 0, {}, nil
local tern = {
    runtime = {os="macos"},
    json = {decode=function(raw)
        assert(raw == "process-info")
        return processInfo
    end},
    process = {run=function(argv, opts, callback)
        -- Simulate asynchronous process completion outside the spawn pcall.
        table.insert(pending, {argv=argv, opts=opts, callback=callback})
    end},
}
local env = setmetatable({require=function(name)
    return assert(({tern=tern, ["./target"]=target, ["./detect"]=detect})[name])
end}, {__index=_G})
local routing = assert(loadfile("routing.luau", "t", env))()
local function context()
    return {hosts={list=function()
        return {{kind="remote", panes={33}}, {kind="local", panes={11,22}}}
    end}}
end

local function check(ok, label)
    assert(ok, label)
    count = count + 1
end
local function process(info)
    processInfo = info
    return {{"tern","process","22","--json"}, "process-info"}
end
local function group(pids)
    return {{"/usr/bin/pgrep","-g","501","-x","ssh"}, pids}
end
local function ps(id, line)
    return {{"/bin/ps","-ww","-p",id,"-o","pid=,ppid=,pgid=,comm=,args="}, line}
end
local function route(src, previous, ...)
    local result, calls, latest = nil, 0, context()
    local function done(value, cx)
        calls = calls + 1
        assert(cx == latest, "route returned a stale window context")
        result = value
    end
    if previous then routing.verify(src, previous, latest, done)
    else routing.resolve(src, latest, done) end
    for _, step in ipairs({...}) do
        assert(#pending == 1 and calls == 0, "unexpected process order")
        local job = table.remove(pending, 1)
        assert(table.concat(job.argv,"\0") == table.concat(step[1],"\0"), "unexpected process query")
        assert(job.opts.timeout_ms > 0)
        latest = context()
        job.callback({status=step[2] and 0 or 1,stdout=step[2]}, latest)
    end
    assert(#pending == 0 and calls == 1, "route must complete once")
    if previous then assert(type(result) == "boolean", "missing verification result") end
    return result
end

-- Without the process API a literal launch line can identify a direct login.
local src = {kind="terminal", pane=22, line="ssh user@direct -p 2201", busy=true, program="zsh",
    prompt="user@other:~$", promptReady=false, cwd="/fixture"}
local direct = route(src,nil,{{"tern","process","22","--json"},nil})
check(direct.kind == "ssh" and direct.host == "user@direct", "direct SSH")
check(table.concat(direct.args," ") == "-p 2201", "direct port")
for _, id in ipairs({33,44}) do
    src.pane = id
    check(route(src) == nil, "remote or unknown pane must not launch local SSH")
end
src.pane, src.line = 22, "connect-work"

-- A foreground SSH argv can contain Tern's transport-only flags.
local fg = {pid=601,name="ssh",argv={"/usr/bin/ssh",
    "-o","ControlMaster=auto","-o","ControlPersist=30",
    "-o","ControlPath=/tmp/test mux.sock","-o","SendEnv=TERM_PROGRAM","-p","2222","example"}}
local info = {pane=22,child={pid=401},foreground=fg,group=601}
src.line = "ssh example"
local expanded = route(src,nil,process(info))
check(expanded.identity == "601" and expanded.args[4] == "2222", "actual SSH options override the typed line")
check(not route(src,expanded,{{"tern","process","22","--json"},nil}), "lost process identity")
check(route(src,nil,process({pane=22,child={pid=401},foreground={pid=601,name="ssh",
    argv={"ssh","-o","ProxyCommand=unknown","example"}}})) == nil, "do not replay a conflicting launch line")
src.line = "connect-work"
local ssh = route(src,nil,process(info))
check(ssh.kind == "ssh" and ssh.host == "example" and ssh.identity == "601", "foreground SSH")
check(table.concat(ssh.args,"|") == "-o|ControlPath=/tmp/test mux.sock|-p|2222", "reuse socket only")
check(route(src,ssh,process(info)), "unchanged foreground SSH")
fg.argv[#fg.argv] = "changed"
check(not route(src,ssh,process(info)), "replaced SSH target")
fg.argv[#fg.argv], fg.argv[#fg.argv-1] = "example", "2022"
check(not route(src,ssh,process(info)), "changed connection options")
fg.argv[#fg.argv-1], fg.pid = "2222", 602
check(not route(src,ssh,process(info)), "replaced foreground process")
fg.argv = {"ssh","-o","ProxyCommand=unknown","example"}
check(route(src,nil,process(info)) == nil, "unsupported argv")
info.pane = 11
check(route(src,nil,process(info)) == nil, "different tab")
check(route(src,nil,{{"tern","process","22","--json"},"invalid-json"}) == nil, "bad process data")
check(route(src,nil,{{"tern","process","22","--json"},nil}) == nil, "unknown command when CLI unavailable")
check(route(src,nil,process({pane=22})) == nil, "no child process metadata")

-- A second tab runs a helper shell as foreground process group leader.
-- macOS ps can return an absolute path in comm and a bare name in argv[0].
info = {pane=22,child={pid=401},foreground={pid=501,name="zsh"},group=501}
local child = ps("502","  502  501  501  /usr/bin/ssh ssh workspace\n")
local nested = route(src,nil,process(info),group("502\n"),child)
check(nested.kind == "ssh" and nested.host == "workspace" and nested.identity == "501/502", "helper SSH")
check(route(src,nested,process(info),group("502\n"),child), "same child")
check(not route(src,nested,process(info),group("503\n"),
    ps("503","503 501 501 /usr/bin/ssh ssh workspace")), "different child, same alias")
check(not route(src,nested,process(info),group("502\n"),
    ps("502","502 501 501 ssh ssh elsewhere")), "changed alias")
for _, line in ipairs({
    "503 501 501 ssh ssh workspace", "502 999 501 ssh ssh workspace",
    "502 501 999 ssh ssh workspace", "502 501 501 /tmp/ssh ssh workspace",
    "502 501 501 ssh /tmp/ssh workspace", "502 501 501 ssh ssh workspace whoami",
    "502 501 501 ssh ssh -p 2200 workspace", "502 501 501 ssh ssh unsafe;cmd",
}) do
    check(route(src,nil,process(info),group("502"),ps("502",line)) == nil, "unsafe ps row: "..line)
end
check(route(src,nil,process(info),group("502\n503\n")) == nil, "ambiguous SSH children")
check(not route(src,nested,process(info),group(nil)), "SSH child ended")
check(not route(src,nested,process(info),group("502"),ps("502",nil)), "child exited during lookup")
info.group = 500
check(route(src,nil,process(info)) == nil, "helper not group leader")
info.group, info.child.pid = 501, 501
check(route(src,nil,process(info)) == nil, "login shell is not a helper")
info.child.pid, tern.runtime.os = 401, "windows"
check(route(src,nil,process(info)) == nil, "no Unix process queries on Windows")
info.foreground = {pid=501, name="ssh.exe", argv={[[C:\Windows\System32\OpenSSH\ssh.exe]],"work"}}
local windows = route(src,nil,process(info))
check(windows.kind == "ssh" and windows.host == "work", "Windows foreground SSH")
tern.runtime.os = "macos"

-- Only a prompt-ready local shell may run local commands.
local idle = {kind="terminal",pane=22,line="",program="/bin/zsh",promptReady=true,busy=false,cwd="/fixture"}
local localInfo = {pane=22,child={pid=401},foreground={pid=401,name="-zsh"},group=401}
local dest = route(idle,nil,process(localInfo))
check(dest.kind=="local" and dest.identity=="401", "local shell")
check(route(idle,dest,process(localInfo)), "same local shell")
localInfo.child.pid, localInfo.foreground.pid = 402, 402
check(not route(idle,dest,process(localInfo)), "local process changed")
localInfo.foreground = nil
check(route(idle,nil,process(localInfo)).kind == "local", "idle shell without foreground job")
check(route(idle,nil,process({pane=22,child={}})) == nil, "missing child PID")
check(route(idle,nil,process({pane=22,child={pid=402},foreground=false})) == nil, "invalid foreground")
-- Command launchers may be labelled agent even when the actual program
-- running in their terminal is OpenSSH.
local launched = {kind="agent",pane=22,line="",program="/bin/zsh",promptReady=true,busy=false,cwd="/fixture"}
local profilePath = "/fixture Application Support/ssh-connect.config"
local launchInfo = {pane=22,child={pid=781},group=781,foreground={
    pid=781,name="ssh",argv={"ssh","-o","SendEnv=TERM_PROGRAM","-F",profilePath,"tern-ssh-h0123"}
}}
local viaManager = route(launched,nil,process(launchInfo))
check(viaManager.kind=="ssh" and viaManager.host=="tern-ssh-h0123"
    and table.concat(viaManager.args,"|")=="-F|"..profilePath, "command-launched SSH with profile config")
check(route(launched,viaManager,process(launchInfo)), "verified command-launched SSH")
check(route(launched,nil,process({pane=22,child={pid=781},foreground={pid=781,name="zsh"}})) == nil,
    "agent terminal must not become local execution")
check(route(launched,nil,{{"tern","process","22","--json"},nil}) == nil,
    "agent terminal without live process metadata must stay chat only")
launched.line="ssh fixture"
check(route(launched,nil,{{"tern","process","22","--json"},nil}) == nil,
    "agent command line alone must not enable execution")
for key, value in pairs({promptReady=false,busy=true,line="custom-wrapper",program="ssh",cwd=""}) do
    local before = idle[key]
    idle[key] = value
    check(route(idle,nil,process(localInfo)) == nil, "untrusted local shell: "..key)
    idle[key] = before
end
idle.pane = 33
check(route(idle) == nil, "nonlocal shell")
check(not route(idle,dest), "moved to a different host")

-- Local container foreground inspection and terminal verification.
local containerSrc = {kind="terminal", pane=22, line="docker exec -it app bash", busy=true, program="/bin/zsh", promptReady=false, cwd="/fixture"}
local containerInfo = {pane=22, child={pid=401}, group=510, foreground={pid=510, name="docker", argv={"docker","exec","-it","app","bash"}}}
do
    local gotBase, gotMeta
    processInfo = containerInfo
    routing.inspect(containerSrc, context(), function(b, m) gotBase, gotMeta = b, m end)
    local job = table.remove(pending, 1)
    job.callback({status=0, stdout="process-info"}, context())
    check(gotBase == nil and gotMeta.containerFg and gotMeta.containerFg.program == "docker"
        and gotMeta.containerFg.identity == "510", "inspect detects local interactive container")
    local termDest = {kind="terminal", via="container", program="docker", identity="510"}
    check(route(containerSrc, termDest, process(containerInfo)), "verify terminal container target")
    containerInfo.foreground.pid = 511
    check(not route(containerSrc, termDest, process(containerInfo)), "verify rejects replaced container pid")
end

-- Terminal target backed by SSH verifies the underlying SSH process identity.
do
    local sshTerm = {kind="terminal", via="ssh", host="example", args={"-p","2222"}, identity="601"}
    local sshInfo = {pane=22, child={pid=401}, group=601, foreground={pid=601, name="ssh", argv={"/usr/bin/ssh","-p","2222","example"}}}
    check(route(src, sshTerm, process(sshInfo)), "verify terminal SSH target")
    sshInfo.foreground.pid = 602
    check(not route(src, sshTerm, process(sshInfo)), "verify rejects replaced terminal SSH pid")
    check(route(src, {kind="terminal", via="manual"}), "manual terminal target verified on owned pane")
end

-- Background SSH probe parsing: host match, bastion text, failure/timeout.
do
    local probeDest = {kind="ssh", host="relay-box", args={"-p","2222"}}
    local marker = "ternask_0123456789abcdef"
    local gotProbe
    routing.probe(probeDest, "/fixture", marker, context(), function(res) gotProbe = res end)
    local job = table.remove(pending, 1)
    check(job.argv[1] == "/usr/bin/ssh" and job.argv[2] == "-T", "probe uses non-interactive ssh -T")
    check(table.concat(job.argv, " "):find("BatchMode=yes", 1, true) ~= nil, "probe enforces BatchMode=yes")
    check(table.concat(job.argv, " "):find("StdinNull=yes", 1, true) ~= nil, "probe sets StdinNull=yes")
    job.callback({status=0, stdout="\n" .. marker .. ":gpu-node-01\n"}, context())
    check(gotProbe.ok == true and gotProbe.host == "gpu-node-01", "probe extracts remote hostname")

    routing.probe(probeDest, "/fixture", marker, context(), function(res) gotProbe = res end)
    job = table.remove(pending, 1)
    job.callback({status=1, stdout="Welcome to JumpServer\nOpt> ", stderr=""}, context())
    check(gotProbe.ok == false and gotProbe.bastion == true, "probe flags bastion banner")

    routing.probe(probeDest, "/fixture", marker, context(), function(res) gotProbe = res end)
    job = table.remove(pending, 1)
    job.callback({status=255, stdout="", stderr="Permission denied", timed_out=false}, context())
    check(gotProbe.ok == false and not gotProbe.bastion, "probe reports unavailable background channel")
end

print(count.." terminal routing checks passed")
