-- Bounded head/tail output shared by local, SSH and foreground execution.
dofile("tests/catalog.lua")
local remote = dofile("remote.luau")

local function inspect(text, expectedTotal)
    assert(utf8.len(text) and #text <= 12288, "invalid or oversized tool result")
    local rows, skipped = {}, nil
    for line in (text .. "\n"):gmatch("(.-)\n") do
        local count = line:match("^%[已省略 (%d+) 行%]$")
        if count then
            assert(not skipped, "multiple truncation markers")
            skipped = tonumber(count)
        else
            table.insert(rows, line)
        end
    end
    assert(#rows + (skipped or 0) == expectedTotal, "wrong omitted line count")
    assert(#rows + (skipped and 1 or 0) <= 180, "too many rendered lines")
    return rows, skipped
end

local append, output = remote.collector()
for i = 1, 180 do append("line-" .. i) end
local rows, skipped = inspect(output(), 180)
assert(not skipped and rows[180] == "line-180")
append("line-181")
rows, skipped = inspect(output(), 181)
assert(skipped == 2 and rows[1] == "line-1" and rows[#rows] == "line-181")

-- A burst should only notify the consumer; joining is deferred until paint.
local reader
local stream = {
    stream = function(read) reader = read end,
    output = function() error("eagerly rendered during burst") end,
}
for i = 182, 10000 do append("line-" .. i, stream) end
assert(reader == output)
rows, skipped = inspect(reader(), 10000)
assert(skipped == 9821 and rows[1] == "line-1" and rows[#rows] == "line-10000")
for i = 2, #rows do
    local offset = tonumber(rows[i]:match("(%d+)$")) - tonumber(rows[i-1]:match("(%d+)$"))
    assert(offset == 1 or offset == skipped + 1, "ring overwrote or reordered rows")
end

-- A key can span many entire rotations. Never retain a raw fragment.
append("-----BEGIN OPENSSH PRIVATE KEY-----")
for i = 1, 450 do append("fragment " .. i) end
append("-----END OPENSSH PRIVATE KEY-----")
append("Authorization: fake")
append("password=fake")
append("\255")
append(string.rep("x ", 501))
append("\27[31merror on last line\27[0m")
local final = output()
rows = inspect(final, 10457)
assert(not final:find("fragment") and not final:find("fake"))
assert(rows[#rows-1] == "[已隐藏]" and rows[#rows-2] == "[已隐藏]")
assert(rows[#rows] == "error on last line" and rows[1] == "line-1")

-- Byte-limited output still has the first and last complete UTF-8 rows.
append, output = remote.collector()
local function wide(i) return tostring(i) .. " " .. string.rep("表", 325) end
for i = 1, 90 do
    append(wide(i))
    rows, skipped = inspect(output(), i)
    assert(rows[1] == wide(1) and rows[#rows] == wide(i))
end
assert(skipped and skipped > 70 and #output() > 10000)
print("Command output bounds, deferred rendering and rolling redaction checks passed")
