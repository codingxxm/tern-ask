-- Check the launch gate without any terminal, SSH connection or model.
dofile("tests/catalog.lua")
package.loaded["./target"] = dofile("target.luau")
package.loaded["./detect"] = dofile("detect.luau")
local state = dofile("terminalstate.luau")
local count = 0
local function check(want, pane, rows, via)
    local ok, reason = state.writable(pane, rows, via)
    local last = rows and rows[#rows] or ""
    assert(ok == want, ("expected writable=%s for %q, got %s"):format(tostring(want), last, reason))
    assert((ok and reason == "idle") or (not ok and (reason == "busy" or reason == "unknown")))
    count = count + 1
end

local localShell = {kind="terminal", program="/bin/zsh", at_prompt=true, busy=false}
for _, prompt in ipairs({"pp %", "tern-ssh-ask % ", "user@mac ~ %", "$", "(base) dev %", "❯ "}) do
    check(true, localShell, {prompt})
end
for _, prompt in ipairs({"", " ", "pp % draft", "pp % echo $", "pp % pwd #", "Press any key", "> ", "password:", "Opt>"}) do
    check(false, localShell, {"pp %", prompt})
end
for _, cmd in ipairs({"tail -f /tmp/a", "tail -F a", "top", "kubectl logs -f pod", "docker logs -f api",
    "docker exec -it web tail -f /var/log/api", "ssh web top", "watch date", "less file"}) do
    localShell.running = {line=cmd}
    check(false, localShell, {"dev %"})
end
localShell.running = nil
localShell.busy = true
check(false, localShell, {"pp %"})
localShell.busy, localShell.at_prompt = false, false
check(false, localShell, {"pp %"})
check(false, {kind="terminal", program="top", at_prompt=true, busy=false}, {"$"})
check(false, {kind="plugin", program="ssh"}, {"root@db:~#"})
check(false, {kind="agent", program="ssh", exited=0}, {"root@db:~#"})
check(false, {}, nil)

local ssh = {kind="terminal", program="zsh", running={line="ssh relay"}, at_prompt=false, busy=true}
local ps = "[ops@web01 logs]$ "
for _, prompt in ipairs({ps, "alice@VM-10-0-0-12:~$", "root@8f3a2c1b4d9e:/workspace#",
    "(venv) [alice@dev /srv]# ", "user@fixture$", "\27[32mdev@host:~$\27[0m ", "bash-5.2$", "/app #"}) do
    check(true, ssh, {"logged in", prompt})
end
for _, last in ipairs({"", "   ", "INFO Running the evict task", "2026-12-30 12:30 INFO rate 80%",
    "100%", "$", "#", "❯", "worker@node CPU 90%", "top - 17:22", "PID COMMAND", ps .. "tail -f a.log", ps .. "kubectl logs -f pod",
    ps .. "top", ps .. "echo $", ps .. "exit #", "alice@web:~$ echo ❯", "Password:", "Opt>", "mysql>"}) do
    check(false, ssh, {ps .. "tail -f config.log", "some output", last}, "ssh")
end
check(true, ssh, {ps .. "tail -f config.log", "some output", "^C", ps}, "ssh")
check(false, ssh, {ps}, "local")
check(false, ssh, {ps}, "container")
check(false, ssh, {ps, "sh -c '... ternask_a1b2 ...'", "INFO ..."}, "ssh")
local agent = {kind="agent", program="zsh", busy=true}
check(true, agent, {ps}, "ssh")
check(false, agent, {ps})
agent.running = {line="env 'SSH_ASKPASS=/tmp/path' 'SSH_ASKPASS_REQUIRE=force' 'TERN_SSH_HOP=1' 'tern' 'ssh' '-F' '/tmp/conf' 'host'"}
check(true, agent, {ps}, "ssh")
agent.running = {line="docker exec -it web bash"}
check(true, agent, {"root@web123:/app#"}, "container")
check(false, agent, {"root@web123:/app# tail -f log", "output"}, "container")
agent.running = true
check(false, agent, {ps})
print(count .. " terminal prompt checks passed")
