-- Pure unit tests for auto-detection and routing classification.
dofile("tests/catalog.lua")
local target = dofile("target.luau")
package.loaded["./target"] = target
local detect = dofile("detect.luau")

local count = 0
local function check(ok, label)
    assert(ok, label)
    count = count + 1
end

-- 1. Host normalization and prompt identity extraction.
check(detect.normalizeHost("GPU-Node-01.prod.internal") == "gpu-node-01", "strip FQDN and lowercase")
check(detect.normalizeHost("198.51.100.19") == "198.51.100.19", "preserve IPv4")
check(detect.normalizeHost("2001:db8::1") == "2001:db8::1", "preserve IPv6")

local id1 = detect.promptIdentity("alice@VM-10-0-0-12: ~$")
check(id1 and id1.user == "alice" and id1.normalized == "vm-10-0-0-12", "Ubuntu prompt")
local id2 = detect.promptIdentity("(base) (py311) [work@gpu-node02 /data]# ")
check(id2 and id2.user == "work" and id2.normalized == "gpu-node02", "bracketed root prompt with venv")
check(detect.promptIdentity("➜ ~ $") == nil, "no host in minimal prompt")
check(detect.promptIdentity("bash-5.1$ ") == nil, "no host in generic bash prompt")

-- 2. JumpServer / interactive bastion detection (Chinese & English).
local jmsZh = {
    "user@laptop ~ % ssh relay-example",
    "user login success",
    "SSH资源(8)",
    "显示SSH资源列表",
    "请选择SSH资源登录方式",
    "资源已被管控，一切操作将被记录",
    "验证成功!",
    "alice@VM-10-0-0-12:~$ ",
}
local hZh = detect.inspectHistory(jmsZh, "ssh relay-example", "alice@VM-10-0-0-12:~$")
check(hZh.kind == "bastion" and hZh.bastion == true, "JumpServer Chinese menu detected")

local jmsEn = {
    "Welcome to JumpServer open source bastion host",
    "Opt> 1",
    "Connecting to ubuntu@10.0.0.12... 22",
    "ubuntu@gpu-01:~$ ",
}
local hEn = detect.inspectHistory(jmsEn, "ssh gateway", "ubuntu@gpu-01:~$")
check(hEn.kind == "bastion" and hEn.bastion == true, "JumpServer English menu detected")

local multiSignalBastion = {
    "请输入动态口令 / MFA verification code: ",
    "Select host from asset list:",
    "1) prod-api",
    "Connecting to ops@10.2.3.4",
    "ops@prod-api:~$ ",
}
check(detect.inspectHistory(multiSignalBastion, "", "ops@prod-api:~$").kind == "bastion",
    "Multi-signal bastion (menu + MFA + connect)")

-- 3. False-positive guards: ordinary SSH aliases named bastion/jump/relay, or grep/cat output.
local aliasOnly = {
    "apple@mac ~ % ssh bastion-relay-jump",
    "Welcome to Ubuntu 22.04.4 LTS (GNU/Linux 5.15.0 x86_64)",
    "Last login: Thu Dec 24 10:00:00 2026 from 10.0.0.1",
    "work@bastion-relay-jump:~$ ls",
    "bastion.md  jumpserver-notes.txt",
    "work@bastion-relay-jump:~$ grep JumpServer bastion.md",
    "work@bastion-relay-jump:~$ echo 'MFA verification'",
    "work@bastion-relay-jump:~$ ",
}
local hAlias = detect.inspectHistory(aliasOnly, "ssh bastion-relay-jump", "work@bastion-relay-jump:~$")
check(hAlias.kind == nil and not hAlias.bastion, "ordinary SSH alias named bastion/jump/relay must not false-positive")

-- Old bastion session in scrollback before a new direct SSH login must be sliced off.
local oldSession = {
    "user@laptop ~ % ssh relay-example",
    "Welcome to JumpServer",
    "Opt> 1",
    "Connection to relay-example closed.",
    "user@laptop ~ % ssh direct-box",
    "Welcome to Ubuntu 22.04.4 LTS",
    "work@direct-box:~$ ",
}
local hSliced = detect.inspectHistory(oldSession, "ssh direct-box", "work@direct-box:~$")
check(hSliced.kind == nil and not hSliced.bastion, "old bastion in scrollback sliced away by new launchLine")

-- 4. Nested SSH detection: active vs exited vs one-shot command.
local nestedActive = {
    "work@jump:~$ ssh inner-gpu",
    "Last login: Thu Dec 24 11:00:00 2026",
    "work@inner-gpu:~$ ",
}
check(detect.inspectHistory(nestedActive, "ssh jump", "work@inner-gpu:~$").kind == "nested_ssh",
    "active nested SSH detected")

local nestedExited = {
    "work@jump:~$ ssh inner-gpu",
    "Last login: Thu Dec 24 11:00:00 2026",
    "work@inner-gpu:~$ exit",
    "logout",
    "Connection to inner-gpu closed.",
    "work@jump:~$ ",
}
check(detect.inspectHistory(nestedExited, "ssh jump", "work@jump:~$").kind == nil,
    "exited nested SSH cleared")

local oneShotSsh = {
    "work@jump:~$ ssh inner-gpu uptime",
    " 11:05:00 up 10 days,  1 user,  load average: 0.12, 0.08, 0.05",
    "work@jump:~$ ",
}
check(detect.inspectHistory(oneShotSsh, "ssh jump", "work@jump:~$").kind == nil,
    "one-shot remote ssh command must not false-positive")

local sshKeygen = {
    "work@jump:~$ ssh-keygen -t ed25519",
    "work@jump:~$ ssh -V",
    "OpenSSH_8.9p1",
    "work@jump:~$ ",
}
check(detect.inspectHistory(sshKeygen, "ssh jump", "work@jump:~$").kind == nil,
    "ssh-keygen and ssh -V must not trigger nested SSH")

-- 5. Container detection (inside SSH and local foreground process).
local dockerInsideSsh = {
    "work@gpu-box:~$ docker exec -it app-container bash",
    "root@8f3a2c1b4d9e:/workspace# ",
}
check(detect.inspectHistory(dockerInsideSsh, "ssh gpu-box", "root@8f3a2c1b4d9e:/workspace#").kind == "container",
    "docker exec -it inside SSH detected")

local dockerExited = {
    "work@gpu-box:~$ docker exec -it app-container bash",
    "root@8f3a2c1b4d9e:/workspace# exit",
    "exit",
    "work@gpu-box:~$ ",
}
check(detect.inspectHistory(dockerExited, "ssh gpu-box", "work@gpu-box:~$").kind == nil,
    "exited docker container cleared")

check(detect.isContainerArgv({"docker", "exec", "-it", "app", "bash"}), "docker exec -it")
check(detect.isContainerArgv({"podman", "run", "--rm", "-ti", "alpine", "sh"}), "podman run -ti")
check(detect.isContainerArgv({"kubectl", "exec", "-n", "prod", "-it", "pod-1", "--", "sh"}), "kubectl exec -it")
check(detect.isContainerArgv({"docker", "compose", "exec", "web", "sh"}), "docker compose exec")
check(detect.isContainerArgv({"apptainer", "shell", "img.sif"}), "apptainer shell")
check(not detect.isContainerArgv({"docker", "ps"}), "docker ps is not interactive shell")
check(not detect.isContainerArgv({"docker", "logs", "-f", "app"}), "docker logs is not interactive shell")
check(not detect.isContainerArgv({"docker", "run", "-d", "nginx"}), "docker run -d is detached")
check(not detect.isContainerArgv({"docker", "build", "."}), "docker build is not interactive shell")
check(not detect.isContainerArgv({"docker", "compose", "exec", "-T", "web", "ls"}), "docker compose exec -T is non-tty")

-- 6. ProxyJump detection.
check(detect.isProxyJump({kind = "ssh", host = "target", args = {"-J", "jump"}}), "-J ProxyJump")
check(detect.isProxyJump({kind = "ssh", host = "target", args = {"-o", "ProxyJump=jump"}}), "-o ProxyJump=")
check(not detect.isProxyJump({kind = "ssh", host = "jump-box", args = {"-p", "2222"}}), "plain alias not ProxyJump")

-- 7. Full classify() matrix.
local cLocal = detect.classify({owned = true, base = {kind = "local", identity = "10"}, prompt = "apple@mac ~ %"})
check(cLocal.autoMode == "local" and cLocal.reason == "reason_local", "classify local shell")

local cLocalContainer = detect.classify({
    owned = true, base = nil,
    containerFg = {kind = "container", program = "docker", identity = "510"},
    prompt = "root@abc123:/app#",
})
check(cLocalContainer.autoMode == "terminal" and cLocalContainer.reason == "reason_container" and cLocalContainer.background == nil,
    "classify local container")

local cDirectAlias = detect.classify({
    owned = true,
    base = {kind = "ssh", host = "gpu-box", args = {}, identity = "20"},
    history = {kind = nil},
    probe = {ok = true, host = "gpu-node-01"},
    prompt = "work@gpu-node-01:~$",
})
check(cDirectAlias.autoMode == "ssh" and cDirectAlias.reason == "reason_ssh_direct",
    "SSH alias != hostname but probe matches prompt -> Background SSH")

local cProxyJump = detect.classify({
    owned = true,
    base = {kind = "ssh", host = "target", args = {"-J", "jump"}, identity = "21"},
    history = {kind = nil},
    probe = {ok = true, host = "target.internal"},
    prompt = "work@target:~$",
})
check(cProxyJump.autoMode == "ssh" and cProxyJump.reason == "reason_ssh_proxyjump",
    "ProxyJump with matching probe -> Background SSH")

local cPromptMismatch = detect.classify({
    owned = true,
    base = {kind = "ssh", host = "jump-box", args = {}, identity = "22"},
    history = {kind = nil},
    probe = {ok = true, host = "jump-box"},
    prompt = "alice@VM-10-0-0-12:~$",
})
check(cPromptMismatch.autoMode == "terminal" and cPromptMismatch.reason == "reason_prompt_mismatch",
    "Probe host != prompt host (e.g. cleared screen after nested ssh) -> Current terminal")

local cProbeBastion = detect.classify({
    owned = true,
    base = {kind = "ssh", host = "relay-example", args = {}, identity = "23"},
    history = {kind = nil},
    probe = {ok = false, bastion = true},
    prompt = "alice@VM-10-0-0-12:~$",
})
check(cProbeBastion.autoMode == "terminal" and cProbeBastion.reason == "reason_bastion",
    "Probe saw bastion banner -> Current terminal (bastion)")

local cProbeFail = detect.classify({
    owned = true,
    base = {kind = "ssh", host = "relay-example", args = {}, identity = "24"},
    history = {kind = nil},
    probe = {ok = false},
    prompt = "alice@VM-10-0-0-12:~$",
})
check(cProbeFail.autoMode == "terminal" and cProbeFail.reason == "reason_background_unavailable",
    "Probe failed -> Current terminal (background unavailable)")

local cUnknown = detect.classify({owned = true, base = nil, prompt = ""})
check(cUnknown.autoMode == "chat" and cUnknown.reason == "reason_unverified",
    "Unknown foreground -> Chat only")

local cRemote = detect.classify({owned = false, base = {kind = "local"}, prompt = "$"})
check(cRemote.autoMode == "chat" and not cRemote.canTerminal,
    "Unowned remote pane -> Chat only, no terminal")

print(count .. " auto-detection checks passed")
