dofile("tests/catalog.lua")
-- Run with Lua 5.4 from the plugin directory. Only local sh and fixed fixtures.
local remote = dofile("remote.luau")
local marker = "ternask_0123456789abcdef"
local passed = 0

local function quote(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function roundtrip(name, source, expected, status)
    local packet = remote.payload(source)
    assert(packet:sub(-1) == "\n" and not packet:sub(1,-2):find("[%z\1-\31\127]"), name .. ": extra PTY input")
    assert(#packet <= 4000, name .. ": packet too long")
    local bootstrap = remote.bootstrap(marker)
    assert(not bootstrap:find(source, 1, true))
    -- An offline pipe has no terminal driver. Stub only stty, leaving the
    -- exact decoder, script invocation and process status propagation intact.
    local shell, count = bootstrap:gsub('stty %-echo %-icanon min 1 time 0 isig intr "%^C"', "true", 1)
    assert(count == 1)
    local pipe = assert(io.popen("printf %s " .. quote(packet) .. " | env -i PATH=/usr/bin:/bin " .. shell))
    local text = assert(pipe:read("a"))
    local _, reason, code = pipe:close()
    assert(reason == "exit" and code == status, name .. ": unexpected exit code " .. tostring(code))
    assert(text == "\n" .. marker .. ":READY\n" .. expected, name .. ": unexpected output " .. string.format("%q", text))
    passed = passed + 1
end

roundtrip("quotes", [=[printf '%s\n' "中文 'one'" '"two"' 'a\b\\c\n\t\c\077'
exit 17]=], [=[中文 'one'
"two"
a\b\\c\n\t\c\077
]=], 17)
roundtrip("tabs", "if true; then\n\tprintf '%s' 'a\tb'\nfi\n", "a\tb", 0)
roundtrip("continuation", "printf '%s' left\\\nright\n", "leftright", 0)
roundtrip("heredoc", [=[cat <<'END'
'single' "double" $HOME $(printf literal)
下一行 \n %s
END
printf 'done'
]=], [=['single' "double" $HOME $(printf literal)
下一行 \n %s
done]=], 0)
roundtrip("CRLF", "cat <<'END'\r\nfirst\r\nsecond\r\nEND\r\nexit 9\r\n", "first\nsecond\n", 9)
roundtrip("long script", "printf start\n#" .. string.rep("x", 1500) .. "\nprintf end", "startend", 0)

local function reject(command)
    assert(not pcall(remote.payload, command), "unsafe input accepted")
    passed = passed + 1
end
for _, s in ipairs({"\0", "\3", "\8", "\13", "\27", "\127", "\u{009b}", "\u{200b}",
                    "\u{2028}", "\u{202e}", "\u{2066}", "\u{feff}", "\255"}) do
    reject("printf before" .. s .. "printf after")
end
reject("printf 'ok'\r")
reject(" \r\n\t ")
reject(string.rep("x", 5000))
assert(not pcall(remote.bootstrap, marker .. "\n"))
passed = passed + 1
-- Check both budgets at their exact byte boundaries. Escaping expands the
-- second fixture enough to reach the wire limit before the source limit.
local plain = "#" .. string.rep("x", 3583)
roundtrip("3584 byte script", plain, "", 0)
reject(plain .. "x")
local quoted = "printf ok\n#" .. string.rep("\\", 600)
local full = quoted .. string.rep("x", 4000 - #remote.payload(quoted))
assert(#full < 3584 and #remote.payload(full) == 4000)
roundtrip("4000 byte packet", full, "ok", 0)
reject(full .. "x")
print(passed .. " shell transport checks passed")
