-- Lua 5.4, from the plugin directory. No shell, network or real pane.
local context = dofile("context.luau")
local count = 0
local function check(ok, label, input)
    assert(ok, label .. " " .. string.format("%q", input))
    count = count + 1
end

local function prompt(text, dir)
    local state = context.detect(text)
    check(state.dir == dir, "unexpected prompt directory", text)
    for key in pairs(state) do
        check(key == "dir", "unexpected prompt field " .. key, text)
    end
end

prompt("root@dev:~/some path# ", "~/some path")
prompt("(work) root@host:/tmp$ ", "/tmp")
prompt("(测试 01) user@node:~$ ", "~")
prompt("(tag) [dev@vm ~/work]$ ", "~/work")
prompt("(/opt/tools) dev@vm:~/src$ ", "~/src")
prompt("dev@work-node:/项目/测试 01$ ", "/项目/测试 01")
prompt("root@vm:/#", "/")
prompt("dev@vm:~/.cache/tools$ ", "~/.cache/tools")
prompt("[dev@vm:/src]% ", "/src")
prompt("dev@vm ~/src> ", "~/src")
prompt("~/docs ❯ ", "~/docs")
for _, text in ipairs({
    "", "$", "❯", "Password:", "[dev@vm work]$", "dev@vm:work$", "(tag) [dev@vm work]$ ",
    "dev@vm:/tmp$ echo hello", "dev@vm:/tmp$ cd /other", "dev@vm:~/src git:(main)$",
    "dev@vm:~/.../partial$", "dev@vm:/home/…/partial#",
    "dev@vm:/tmp;id$", "dev@vm:/tmp/$(id)$", "dev@vm:/a`id`$",
    "dev@vm:/tmp\n/other$", "dev@vm:/tmp\27[0m$", "dev@vm:/tmp\0x$",
}) do prompt(text) end

for _, value in ipairs({"/", "~", "~/work", "/tmp/中文 目录", "~/.config/dir-1"}) do
    check(context.validDir(value) == true, "valid directory rejected", value)
end

-- An override must pass the same checks before entering the channel.
for _, value in ipairs({
    "relative", "./dir", "~other/dir", "..", "-", "", "~/../etc", "/tmp/..", "/tmp/ ",
    "/tmp;echo injected", "/tmp/$(id)", "/tmp/a|cat", "/tmp/a&&whoami",
    "/tmp\nsecond", "/tmp\rsecond", "/tmp\0x", "/tmp\tbad", "/tmp\27[1m", "/tmp\127", "/tmp\255",
    "/tmp/\u{200b}", "/tmp/\u{202e}", "/tmp/\u{2066}", "/tmp/" .. string.rep("a", 768),
}) do
    check(not context.validDir(value), "invalid directory accepted", value)
    check(not pcall(context.wire, {dir = value}), "unvalidated wire directory", value)
end

local function wire(state, expected)
    check(context.wire(state) == expected, "incorrect directory framing", expected)
end
wire({}, "\n")
wire({dir = "~/中文 目录"}, "~/中文 目录\n")
wire(context.detect("(tag) [dev@vm ~/work]$ "), "~/work\n")
local p = "(work) dev@vm:/src$ "
wire(context.resolve(p, {}), "/src\n")
wire(context.resolve(p, {dir = "/tmp/中文 01"}), "/tmp/中文 01\n")
wire(context.resolve(p, {dir = false}), "\n")
wire(context.resolve("$ ", {dir = "~"}), "~\n")
print(count .. " SSH context checks passed")
