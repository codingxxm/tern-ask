dofile("tests/catalog.lua")
-- Lua 5.4 from the package root. No processes, keys or model requests.
local frames, messages, events = {}, {}, {}
local opts, killed, context, launched
local tern
tern = {
    plugin = {data = "/fixture"},
    json = {
        array = function(t) return t end,
        encode = function(t)
            frames[#frames + 1] = t
            return tostring(#frames)
        end,
        decode = function(s) return assert(frames[tonumber(s)]) end,
    },
    process = {
        spawn = function(argv, options)
            opts = options
            killed = false
            local args = table.concat(argv, " ")
            assert(args:find("--mode rpc", 1, true) and args:find("--no-tools", 1, true))
            launched = argv
            assert(not args:find("--thinking", 1, true))
            assert(args:find("同一次 terminal_exec", 1, true) and args:find("激活失败就停止", 1, true))
            assert(opts.cwd == "/fixture" and opts.split == "lines")
            return {
                write = function(_, line)
                    assert(line:sub(-1) == "\n")
                    messages[#messages + 1] = tern.json.decode(line)
                end,
                close_stdin = function() end,
                kill = function() killed = true end,
            }
        end,
    },
}
local env = setmetatable({require = function(name)
    if name == "./i18n" then return package.loaded[name] end
    assert(name == "tern")
    return tern
end}, {__index = _G})
local rpc = assert(loadfile("rpc.luau", "t", env))()
local handlers = {}
for _, name in ipairs({"text", "done", "tool", "cancel", "error"}) do
    handlers[name] = function(...)
        local args = {...}
        assert(context == table.remove(args))
        table.insert(events, name .. ":" .. table.concat(args, "|"))
    end
end
local function receive(f)
    context = {}
    opts.stdout(tern.json.encode(f), context)
end
local function last() return messages[#messages] end

local function selectedModel()
    for i, arg in ipairs(launched) do
        if arg == "--model" then return launched[i+1] end
    end
end
local c = rpc.start(handlers, "  provider/family/chat  ")
assert(selectedModel() == "provider/family/chat")
assert(last().type == "set_host_tools" and #last().tools == 1)
assert(last().tools[1].name == "terminal_exec" and last().tools[1].loadMode == "essential")
assert(last().tools[1].description:find("同一脚本",1,true))
assert(c:prompt("user: first"))
assert(not c:prompt("user: busy"))
receive({type = "ready"})
assert(#messages == 1)
receive({type = "response", id = "tools", success = true})
assert(last().type == "prompt" and last().id == "q1" and last().message == "user: first")
local function delta(kind, content)
    receive({type = "message_update", messageId = "a", assistantMessageEvent = {type = kind, delta = content}})
end
delta("thinking_delta", "private")
delta("text_delta", "hel")
delta("text_delta", "lo")
receive({type = "message_end", messageId = "a", message = {role = "assistant", usage={totalTokens=321}, content = {{type = "text", text = "hello"}}}})
assert(c.lastTokens==321)
assert(#events == 2 and events[1] == "text:hel" and events[2] == "text:lo")
local function tool(id, name)
    receive({type = "host_tool_call", id = id, toolName = name, arguments = {command = "uname"}})
end
tool("host1", "bash")
assert(last().isError and last().id == "host1" and #events == 2)
tool("host2", "terminal_exec")
assert(events[3] == "tool:host2|uname")
tool("host3", "terminal_exec")
assert(last().isError and last().id == "host3")
assert(not c:result("host3", "late"))
assert(c:result("host2", "FixtureOS", false))
assert(not last().isError and last().type == "host_tool_result" and last().id == "host2")
assert(last().result.content[1].text == "FixtureOS")
tool("host4", "terminal_exec")
receive({type = "host_tool_cancel", targetId = "host4"})
assert(events[5] == "cancel:host4" and not c:result("host4", "late"))
receive({type = "message_end", messageId = "b", message = {role = "assistant", content = {
    {type = "thinking", text = "private"}, {type = "text", text = "FixtureOS"},
}}})
assert(events[6] == "text:FixtureOS")
assert(c.lastTokens==nil)
receive({type = "prompt_result", id = "q1", status = "completed"})
assert(events[7] == "done:" and not killed)
assert(c:prompt("user: follow-up") and last().id == "q2")
receive({type = "prompt_result", id = "q1", status = "error"})
assert(#events == 7)
receive({type = "prompt_result", id = "q2", status = "error"})
assert(killed and events[8]:match("^error:"))
opts.exit({}, {})
assert(#events == 8 and not c:prompt("stopped"))
local second = rpc.start(handlers)
assert(not selectedModel())
second:stop()
receive({type = "response", id = "tools", success = false})
assert(killed and #events == 8)
local blank = rpc.start(handlers, "   ")
assert(not selectedModel())
blank:stop()
local preset = rpc.start(handlers, "@work")
assert(selectedModel() == "@work")
preset:stop()
local chat = rpc.start(handlers, nil, "chat")
assert(last().type=="set_host_tools" and #last().tools==0)
chat:stop()
local dynamic = rpc.start(handlers, nil, "terminal")
receive({type="response",id="tools",success=true})
assert(dynamic:prompt("view the log",true))
assert(last().type=="set_host_tools" and #last().tools==0)
local disabled=last().id
receive({type="response",id="tools",success=true})
assert(last().id==disabled)
receive({type="response",id=disabled,success=true})
assert(last().type=="prompt" and last().message=="view the log")
tool("unexpected","terminal_exec")
assert(last().isError and last().id=="unexpected")
receive({type="prompt_result",id="q1",status="completed"})
assert(dynamic:prompt("run a command",false))
assert(last().type=="set_host_tools" and #last().tools==1)
receive({type="response",id=last().id,success=true})
assert(last().type=="prompt" and last().id=="q2")
dynamic:stop()
print("RPC stream, tool routing, multi-turn and shutdown checks passed")
