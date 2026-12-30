"""Exercise the actual SSH Hosts → Ask hand-off with a simulated SSH process.

Run from the Ask checkout: python3 tests/sshhosts_e2e.py OUT [SSH_HOSTS_DIR].
Both plugins load in an isolated Tern instance. No network or model access.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
hosts = Path(sys.argv[2]).resolve() if len(sys.argv)>2 else root.parent / "tern-ssh-hosts"
out = Path(sys.argv[1]).resolve()
out.mkdir(parents=True, exist_ok=True)

def replace(file, old, new):
    text = file.read_text()
    assert text.count(old) == 1, old
    file.write_text(text.replace(old, new))

with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    plugins = work / "plugins"
    producer, consumer = plugins/"tern-ssh-hosts", plugins/"tern-ask"
    for src,dst in ((hosts,producer),(root,consumer)):
        shutil.copytree(src,dst,ignore=shutil.ignore_patterns(".git","tests","docs"))
    process = json.dumps(str(work/"process.json"))
    # Run the real connect handler. Replace only the launcher, preserving
    # the generated -F arguments as the fixture's observed process table.
    window = producer / "window.luau"
    replace(window, 'return cx.hosts:terminal("local", {command=launch.command})', '''
        local pane = cx.session:focused()
        tern.fs.write('''+process+''',tern.json.encode({pane=pane,child={pid=12},group=12,
            foreground={pid=12,name="ssh",argv={"ssh","-F",launch.path,launch.alias}}}))
        return pane
    ''')
    with window.open("a") as file:
        file.write('''
tern.command({id="seed", title="Seed", run=function(cx)
    local gateway=assert(profiles.save({name="Gateway",host="gate.invalid",bastion=true,multiplex=false}))
    local target=assert(profiles.save({name="App",host="app.invalid",jump=gateway.id,multiplex=false,
        production=true, askPolicy="ask"}))
    connect(cx,target.id)
end})
''')
    routing = consumer/"routing.luau"
    replace(routing, 'readStdout(cx, {"tern", "process", tostring(source.pane), "--json"}, function(raw, n)',
            'local function readFixture(cb) cb(tern.fs.read('+process+'), cx) end\n    readFixture(function(raw, n)')
    replace(routing,'local argv = M.probeArgv(dest, marker)',
            'local argv = {"/bin/sh","-c","sleep 1; printf %s:test-node $0",marker}')
    replace(consumer/"rpc.luau", '"omp", "--mode"', json.dumps(sys.executable)+', '+json.dumps(str(root/"tests"/"model.py"))+', "--mode"')
    replace(consumer/"background.luau", 'or "/usr/bin/ssh"', 'or "/usr/bin/false"')
    case = work/"ssh-hosts.txt"
    case.write_text(f'''size 1360 760 1
locale en
ready
plugins load "{plugins}"
plugins run plugin.tern-ssh-hosts.seed
plugins run plugin.tern-ssh-hosts.manage
wait 300
shot manager
key Escape
wait 200
plugins run plugin.tern-ask.ask
plugins expect "Full screen"
wait 120
type "execute"
plugins expect "execute"
key Enter
shot waiting
focus left
plugins run plugin.tern-ask.ask
plugins expect "execute"
plugins expect "Gateway → App"
plugins expect "execute"
plugins expect "PRODUCTION"
plugins expect "SSH reported test-node"
shot managed-ssh
key Enter
plugins expect "Allow once"
plugins expect "PRODUCTION"
plugins expect "printf test-ok"
shot production
key Escape
plugins expect "Result 1 failed"
''')
    env = dict(os.environ,TERN_CONFIG_DIR=str(work/"config"),
               TERN_DAEMON_SOCKET=str(work/"test.sock"),STENCIL_LOG_DIR=str(out/"logs"))
    subprocess.run(["tern","shot",str(case),"--out",str(out),"--theme","both"],env=env,check=True,timeout=60)
