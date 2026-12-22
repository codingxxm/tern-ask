dofile("tests/catalog.lua")
-- Local launch-line parser only. These strings never reach a shell or SSH.
local target = dofile("target.luau")
local count = 0
local function accept(line, host, ...)
    local t, err = target.parse(line)
    assert(t, line .. " — " .. tostring(err))
    assert(t.host == host and #t.args == select("#", ...), line)
    for i, expected in ipairs({...}) do assert(t.args[i] == expected, line .. " arg " .. i) end
    count = count + 1
end
local function reject(line)
    local t, err = target.parse(line)
    assert(not t and type(err) == "string" and err ~= "", tostring(line))
    count = count + 1
end
accept("ssh user@192.0.2.1 -p 2202", "user@192.0.2.1", "-p", "2202")
accept(" ssh   dev-box  ", "dev-box")
accept("ssh -p 2222 host", "host", "-p", "2222")
accept("command /usr/bin/ssh -p22 user@host", "user@host", "-p", "22")
accept("exec ssh -tt -vvA -4 -l sam -- host", "host", "-4", "-l", "sam")
accept("tern ssh -6v -i ~/.ssh/example user@2001:db8::1", "user@2001:db8::1", "-6", "-i", "~/.ssh/example")
accept("ssh -F '/tmp/fixture config' -S '/tmp/cm.sock' fixture", "fixture",
    "-F", "/tmp/fixture config", "-S", "/tmp/cm.sock")
accept([[ssh -i"/tmp/id test" -F /tmp/a\ b host]], "host", "-i", "/tmp/id test", "-F", "/tmp/a b")
accept("ssh -Jalice@gw:22,bob@jump -L 3001:localhost:3001 -D5555 -R9001:host:80 work",
    "work", "-J", "alice@gw:22,bob@jump")
accept("ssh -J 'user@[2001:db8::2]:22' dest", "dest", "-J", "user@[2001:db8::2]:22")
accept("ssh -o 'user admin' -oPort=22 -o HostName=server.example -o ControlPath=~/.ssh/%C alias",
    "alias", "-o", "user admin", "-o", "Port=22", "-o", "HostName=server.example", "-o", "ControlPath=~/.ssh/%C")
accept("ssh -oIdentityFile=~/.ssh/id -oIdentitiesOnly=yes -oProxyJump=gw -oHostKeyAlias=alias work",
    "work", "-o", "IdentityFile=~/.ssh/id", "-o", "IdentitiesOnly=yes", "-o", "ProxyJump=gw", "-o", "HostKeyAlias=alias")
reject(nil)
for _, line in ipairs({
    "", "ssh", "ssh   ", "ssh ''", "ssh -", "ssh --", "echo ssh host", "scp h", "/tmp/ssh host",
    "ssh host other", "ssh host whoami", "ssh host -- ls", "ssh -- host -p 22", "ssh root@-oX", "ssh u@a@b",
    "ssh -p", "ssh -p ' ' host", "ssh -p0 foo", "ssh host -p 65536", "ssh -o Port=22x x", "ssh -l -v host",
    "ssh -o ProxyCommand=anything host", "ssh -oLocalCommand=anything host", "ssh host -o 'RemoteCommand ls'",
    "ssh -oControlMaster=yes foo", "ssh -o 'Include /tmp/file' host", "ssh -J jump,-oOpt host", "ssh -J,foo bar",
    "ssh -o User=x@y host", "ssh -o ProxyJump=x,,y host", "ssh -o Port=22 host -o", "ssh -F - host",
    "ssh -oStrictHostKeyChecking=no host", "ssh -O exit host", "ssh -W localhost:22 host",
    "ssh -F '$HOME/a' h", "ssh $TARGET", "ssh $(host)", "ssh a;echo b", "ssh host && echo b",
    "ssh host | cat", "ssh host > out", "ssh host < in", "ssh host # x", "ssh host &", "ssh *",
    "ssh 'host", "ssh \"host", "ssh host\\", "ssh h\n", "ssh foo\rhost", "ssh h\t", "ssh h\0",
    "ssh h\27", "ssh h\127", "ssh h\255", "ssh -F '/tmp/x\226\128\174y' host", "ssh " .. string.rep("z",8192),
}) do reject(line) end
print(count .. " SSH target parser checks passed")
