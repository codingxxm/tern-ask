-- The hand-off is local, scoped to this exact pane and SSH launch.
local dir = "/tmp/test data/tern-ssh-hosts/"
local hint = {version=1, pane=42, alias="tern-ssh-app", production=false,
    policy="restricted", route={"Gateway","应用"}, config="ssh-connect-"..string.rep("a",64)..".config"}
local dest = {kind="ssh", host=hint.alias, identity="42/1", args={"-F",dir..hint.config}}
local reads = 0
local mock = {
    plugin={data="/tmp/test data/tern-ask"},
    fs={read=function(path, limit)
        reads = reads + 1
        assert(path==dir.."ask-pane-42.json" and limit==8192)
        return "fixture"
    end},
    json={decode=function(raw) assert(raw=="fixture");return hint end},
}
local env = setmetatable({require=function(m) assert(m=="tern");return mock end},{__index=_G})
local api = assert(loadfile("sshhosts.luau", "t", env))()
local function discover() return api.discover(42, dest) end
local result = assert(discover())
assert(result.name=="应用" and result.route=="Gateway → 应用" and result.jump)
assert(result.policy=="restricted" and not result.production and reads==1)
hint.production=true
assert(discover().policy=="ask")
hint.policy="chat"
assert(discover().policy=="chat" and discover().production)
for k, bad in pairs({version=2,pane=41,alias="tern-ssh-other",policy="always",
    production="true",config="ssh-connect-"..string.rep("0",64)..".config"}) do
    local old=hint[k]
    hint[k]=bad
    assert(not discover(), k)
    hint[k]=old
end
for _, bad in ipairs({"", "\n", "blink\27", "app"..utf8.char(0x202E), string.rep("a",161)}) do
    hint.route[2]=bad
    assert(not discover())
end
hint.route={"App"}
local previous=reads
for _, args in ipairs({{}, {"-F","/tmp/"..hint.config}, {"-F",dir.."../"..hint.config},
    {"-F",dir..hint.config,"-F",dir..hint.config}}) do
    dest.args=args
    assert(not discover())
end
dest.args={"-F",dir..hint.config}
dest.identity=nil
assert(not discover() and previous==reads)
dest.identity="42"
dir="C:/tmp/test data/tern-ssh-hosts/"
mock.plugin.data="C:\\tmp\\test data\\tern-ask"
dest.args[2]=(dir..hint.config):gsub("/", "\\")
assert(discover().route=="App")
mock.fs.read=function() error("missing") end
assert(not discover())
print("SSH Hosts local metadata tests passed")
