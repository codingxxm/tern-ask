"""Run offline checks, then exercise the real Tern UI, host, RPC and PTYs.
Supply a directory outside the checkout for screenshots and the test copy.
"""
import json
import os
from pathlib import Path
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
    env = dict(os.environ,TERN_CONFIG_DIR=str(work/"config"),TERN_DAEMON_SOCKET=str(work/"test.sock"),STENCIL_LOG_DIR=str(out/"tern-logs"))
    cases = sorted(Path("tests").glob("*.txt"))+sorted(Path("tests/scenarios").glob("*.case"))
    if len(sys.argv)>2:
        cases = [p for p in cases if p.stem in sys.argv[2:]]
        assert cases
    print("Tern scenarios:",*[p.stem for p in cases],flush=True)
    replace("routing.luau", '{"tern", "process",', '{"/usr/bin/false", "process",')
    replace("window.luau", '"ask-" .. s.token', '"ask-test"')
    # Settle the test host startup before interaction.
    scenarios=[]
    for case in cases:
        dest=work/(case.stem+".txt")
        dest.write_text(case.read_text().replace("ready\n", 'ready\nrun "sleep 0.65; clear" done\n',1))
        scenarios.append(dest)
    cases=scenarios
    subprocess.run(["tern","plugin","test",str(pkg),*map(str,cases),"--out",str(out)],env=env,check=True,timeout=200)
    if len(sys.argv) <= 2 and (root.parent/"tern-ssh-hosts"/"tests").is_dir():
        hosts = root.parent/"tern-ssh-hosts"
        for check in sorted((hosts/"tests").glob("*.lua")):
            subprocess.run(["lua", str(check)], cwd=hosts, check=True)
        subprocess.run([sys.executable, "tests/sshhosts_e2e.py", str(out/"hosts")], check=True)
        print("PASS SSH Hosts integration, both themes")
    print("PASS",len(cases),"scenarios",out)
