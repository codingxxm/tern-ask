"""Run offline checks, then exercise the real Tern UI, host, RPC and PTYs.
Supply a directory outside the checkout for screenshots and the test copy.
"""
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
os.chdir(root)
out = Path(sys.argv[1]).resolve() if len(sys.argv)>1 else Path(tempfile.mkdtemp())
assert root not in out.parents and root != out
out.mkdir(parents=True, exist_ok=True)
for check in sorted(Path("tests").glob("*.lua")):
    subprocess.run(["lua",str(check)],check=True)
for lang in ("en","zh"):
    json.loads(Path("locales",lang+".json").read_text())
with tempfile.TemporaryDirectory(dir=out) as tmp:
    work = Path(tmp)
    pkg = work/"plugin"
    pkg.mkdir()
    for file in [*root.glob("*.luau"),root/"plugin.toml"]:
        shutil.copy(file, pkg/file.name)
    shutil.copytree(root/"locales",pkg/"locales")
    def replace(name, old, new):
        file = pkg/name
        data = file.read_text()
        assert data.count(old)==1, old
        file.write_text(data.replace(old,new))
    # Redirect the RPC process and both SSH binaries in the disposable copy.
    replace("rpc.luau", '"omp", "--mode"', json.dumps(sys.executable)+', '+json.dumps(str(root/"tests"/"model.py"))+', "--mode"')
    for name in ("background.luau","routing.luau"):
        replace(name,'or "/usr/bin/ssh"','or '+json.dumps(str(work/"ssh")))
    (work/"ssh").write_text("""#!/bin/sh
while [ "$1" != "--" ] && [ "$#" -gt 1 ]; do shift; done
[ "$2" = "fixture" ] || exit 255
exec /usr/bin/script -q /dev/null /bin/sh -c "$3"
""")
    (work/"ssh").chmod(0o700)
    env = dict(os.environ,TERN_CONFIG_DIR=str(work/"config"),TERN_DAEMON_SOCKET=str(work/"test.sock"),STENCIL_LOG_DIR=str(out/"tern-logs"),
               ASK_E2E_STREAM=str(work/"stream.log"))
    cases = sorted(Path("tests").glob("*.txt"))+sorted(Path("tests/scenarios").glob("*.case"))
    if len(sys.argv)>2:
        cases = [p for p in cases if p.stem in sys.argv[2:]]
        assert cases
    print("Tern scenarios:",*[p.stem for p in cases],flush=True)
    replace("routing.luau", '{"tern", "process",', '{"/usr/bin/false", "process",')
    replace("window.luau", '"ask-" .. s.token', '"ask-test"')
    replace("watchrules.luau", '"ask-watch-"..s.token', '"ask-watch-test"')
    # Record any Ask write to the real tail process, even if the PTY does
    # not echo the payload. The harness itself still sends the final Ctrl+C.
    unexpected = work/"unexpected-write"
    if any(case.stem in {"remote_log", "composer"} for case in cases):
        # Keep the outer command stable, as it would be during a remote tail.
        # This is a local executable in the temporary test directory. The
        # mock SSH probe above fails for stream.invalid, selecting foreground.
        launcher = work/"ssh.exe"
        launcher.write_text("""#!/bin/sh
echo '[ops@api-worker-03 logs]$ tail -f stream.log'
exec /usr/bin/tail -f stream.log
""")
        launcher.chmod(0o700)
        replace("routing.luau", "if parsed then return done(parsed, {}, n) end",
                'if parsed and parsed.host == "stream.invalid" then parsed.identity = "42" end\n'
                '            if parsed then return done(parsed, {}, n) end')
    if any(case.stem in {"tail", "running", "remote_log", "composer", "branch_tail"} or case.stem.startswith("watch") for case in cases):
        guard = '''
local function testRun(cx, id, text)
    local pane = cx.session:pane(id)
    local line = pane and pane.running and pane.running.line
    if line == "tail -f stream.log" or line == "tail -n 26 -f stream.log" or line == "ssh.exe stream.invalid" then
        tern.fs.write(''' + json.dumps(str(unexpected)) + ''', "write while following log")
        return
    end
    return cx:run(id, text)
end
'''
        for name in ("window.luau", "terminaljob.luau"):
            file = pkg/name
            body, count = re.subn(r"\b(\w+):run\(", r"testRun(\1, ", file.read_text())
            assert count and 'local tern = require("tern")' in body
            file.write_text(body.replace('local tern = require("tern")', 'local tern = require("tern")\n' + guard, 1))
    # Settle the test host startup before interaction.
    (work/"one.yml").write_text("password: discarded-value\nport: 80\napi_key: fixture-private\n")
    (work/"two.yml").write_text("port: 81\napi_key: fixture-private\n")
    scenarios=[]
    for case in cases:
        dest=work/(case.stem+".txt")
        script = case.read_text().replace("@stream-directory@", json.dumps("cd " + shlex.quote(str(work)) + " && clear"))
        if "@fill-history@" in script:
            # Exceed the 48-row window with distinct local notices. Do not
            # launch processes, touch those paths or send anything to the model.
            lines = []
            for i in range(49):
                path = "/sample/history/" + str(i)
                lines.extend(['type "/cwd ' + path + '"', 'key Enter', 'plugins expect "Directory ' + path + '"'])
            script=script.replace("@fill-history@", "\n".join(lines))
        for which in ("one","two"):
            script=script.replace("@local-"+which+"@",json.dumps("/file "+str(work/(which+".yml"))))
        dest.write_text(script.replace("ready\n", 'ready\nrun "sleep 0.65; clear" done\n',1))
        scenarios.append(dest)
    cases=scenarios
    subprocess.run(["tern","plugin","test",str(pkg),*map(str,cases),"--out",str(out)],env=env,check=True,timeout=900)
    assert not unexpected.exists(), "Ask attempted to write into tail -f"
    if len(sys.argv) <= 2 and (root.parent/"tern-ssh-hosts"/"tests").is_dir():
        hosts = root.parent/"tern-ssh-hosts"
        for check in sorted((hosts/"tests").glob("*.lua")):
            subprocess.run(["lua", str(check)], cwd=hosts, check=True)
        subprocess.run([sys.executable, "tests/sshhosts_e2e.py", str(out/"hosts")], check=True)
        print("PASS SSH Hosts integration, both themes")
    print("PASS",len(cases),"scenarios",out)
