-- Exercise the directory handshake in a local shell with no SSH or real pane.
package.loaded["./i18n"] = function(k) return k end
local remote = dofile("remote.luau")
local context = dofile("context.luau")
local marker = "ternask_0123456789abcdef"
local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local function frame(name) return "\n" .. marker .. ":" .. name .. "\n" end

local shell, n = remote.bootstrap(marker, true):gsub('stty %-echo %-icanon min 1 time 0 isig intr "%^C"', "true", 1)
assert(n == 1)
local tmp = assert(io.popen('d=$(mktemp -d /tmp/sshask-context.XXXXXXXX) && cd "$d" && pwd -P'))
local root = assert(tmp:read("l"))
assert(tmp:close() and root:match("/tmp/sshask%-context%.%w+$"))
local home = root .. "/home"
local dir = home .. "/中文 路径"
local literal = home .. [[/quotes ' " \ $(printf WRONG); $HOME]]
local passed = 0

local function run(label, input, expected, code)
    local command = "cd " .. quote(root) .. " && printf %s " .. quote(input)
        .. " | PATH=/usr/bin:/bin HOME=" .. quote(home) .. " " .. shell
    local pipe = assert(io.popen(command))
    local out = assert(pipe:read("a"))
    local _, why, status = pipe:close()
    assert(why == "exit" and status == code, label .. ": exit " .. tostring(status))
    assert(out == frame("CONTEXT") .. expected, label .. ": unexpected output " .. string.format("%q", out))
    passed = passed + 1
end

local function tests()
    for _, path in ipairs({home, dir, literal}) do
        assert(os.execute("mkdir " .. quote(path)))
    end
    local pwd = remote.payload([[printf '%s' "$PWD"; exit 17]])
    local function directory(path, expected)
        local line = context.wire({dir = path})
        run("directory " .. (path or "(default)"), line .. pwd, frame("READY") .. expected, 17)
    end
    directory(nil, root)
    directory("~", home)
    directory("~/中文 路径", dir)
    directory(dir, dir)
    -- Bypass local validation to check that the shell treats the input as data.
    run("literal path", literal .. "\n" .. pwd, frame("READY") .. literal, 17)

    -- Even a script queued before a failed directory change must never run.
    local blocked = remote.payload("printf UNEXPECTED")
    run("missing directory", "~/missing; printf WRONG\n" .. blocked, frame("DIR_ERROR"), 123)
    run("incomplete context", "~", "", 125)
    run("missing script", "~\n", frame("READY"), 125)
end

local ok, err = pcall(tests)
for _, path in ipairs({literal, dir, home, root}) do os.remove(path) end
assert(ok, err)
print(passed .. " context transport checks passed")
