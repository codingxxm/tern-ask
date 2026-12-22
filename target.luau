-- Read the local launch line as data. Never evaluate it or forward it to sh.
local t = require("./i18n")
local M = {}

-- A small subset of shell quoting for literal paths, including escaped spaces.
-- Reject expansions, redirects and pipelines rather than guessing the target.
local function words(line)
    if type(line) ~= "string" or #line > 8192 or not utf8.len(line)
        or line:find("[&|;<>$" .. string.char(96) .. "(){}*?!#]") then return end
    for _, c in utf8.codes(line) do
        if c < 32 or (c >= 127 and c <= 160) or (c >= 0x200B and c <= 0x200F)
            or (c >= 0x2028 and c <= 0x202E) or (c >= 0x2060 and c <= 0x206F)
            or c == 0xFEFF then return end
    end
    local result, word, quote, i = {}, nil, nil, 1
    while i <= #line do
        local ch = line:sub(i, i)
        if not quote and ch == " " then
            if word then table.insert(result, table.concat(word)); word = nil end
        else
            word = word or {}
            if ch == quote then quote = nil
            elseif not quote and (ch == '"' or ch == "'") then quote = ch
            elseif not quote and ch == "\\" and line:sub(i+1, i+1) == " " then
                i = i + 1
                table.insert(word, " ")
            elseif ch == "\\" or ch == '"' or ch == "'" then return
            else table.insert(word, ch) end
        end
        i = i + 1
    end
    if quote then return end
    if word then table.insert(result, table.concat(word)) end
    return result
end

local function port(s)
    return s:match("^%d+$") and tonumber(s) >= 1 and tonumber(s) <= 65535
end

local function user(s)
    return s:match("^[%w_][%w_.+%-]*$")
end

local function host(s)
    if s:match("^[%w_][%w_.%-]*$") then return true end
    local ip = s:match("^%[([%x:.]+)%]$") or s
    return ip:match("^[%x:.]+$") and ip:match(":.*:")
end

local function destination(s, jump)
    local name, addr = s:match("^([^@]+)@([^@]+)$")
    if name and not user(name) then return false end
    addr = addr or s
    if jump then
        local h, p = addr:match("^([^:]+):(%d+)$")
        if not h then h, p = addr:match("^(%[[%x:.]+%]):(%d+)$") end
        if h then return host(h) and port(p) end
    end
    return host(addr)
end

local function jumps(s)
    for hop in (s .. ","):gmatch("([^,]*),") do
        if not destination(hop, true) then return false end
    end
    return true
end

local function path(s)
    return s:find("%S") and not s:find("^[ %-]") and not s:find("[%[%]]")
end

local allowed = {
    controlpath = path, user = user, port = port, hostname = host,
    identityfile = path, proxyjump = jumps, hostkeyalias = host,
    identitiesonly = function(s) return s:lower() == "yes" or s:lower() == "no" end,
}
local function option(s)
    local key, value = s:match("^(%a+) *= *(.+)$")
    if not key then key, value = s:match("^(%a+) +(.+)$") end
    local check = key and allowed[key:lower()]
    return check and check(value)
end

local checks = {p = port, l = user, J = jumps, i = path, F = path, S = path, o = option}

function M.parse(line)
    local tokens = words(line)
    if not tokens then return nil, t("target_syntax") end
    local i, args, target = 1, {}, nil
    if tokens[i] == "command" or tokens[i] == "exec" then i = i + 1 end
    if tokens[i] == "tern" and tokens[i+1] == "ssh" then i = i + 1 end
    if tokens[i] ~= "ssh" and tokens[i] ~= "ssh.exe" and tokens[i] ~= "/usr/bin/ssh" then
        return nil, t("target_launcher")
    end
    i = i + 1
    while i <= #tokens do
        local arg = tokens[i]
        i = i + 1
        if arg == "--" and not target and i == #tokens then
            arg, i = tokens[i], i + 1
        end
        if arg:sub(1, 1) ~= "-" then
            if target or not destination(arg) then return nil, t("target_single") end
            target = arg
        else
            -- Permit combined flags such as -vvA and attached values such as -p22.
            if arg == "-" then return nil, t("target_incomplete") end
            for j = 2, #arg do
                local flag = arg:sub(j, j)
                if flag:find("[46]") then table.insert(args, "-" .. flag)
                elseif not flag:find("[aACqtTvxXY]") then
                    local check = checks[flag]
                    if not check and not flag:find("[DLR]") then return nil, t("target_unsupported") end
                    local value = arg:sub(j+1)
                    if value == "" then value, i = tokens[i], i + 1 end
                    if not value or value == "" or value:sub(1,1) == "-" or (check and not check(value)) then
                        return nil, t("target_value")
                    end
                    -- Never repeat the foreground session's port forwards.
                    if check then
                        table.insert(args, "-" .. flag)
                        table.insert(args, value)
                    end
                    break
                end
            end
        end
    end
    if not target then return nil, t("target_missing") end
    return {kind = "ssh", host = target, args = args}
end

-- Tern's ssh integration can insert its own mux flags and SendEnv.
-- Keep the existing socket, never replay settings that could create a master.
function M.fromArgv(argv)
    if type(argv) ~= "table" or #argv < 2 or type(argv[1]) ~= "string" then return nil end
    local program = argv[1]:lower():gsub("\\", "/")
    if program ~= "ssh" and program ~= "/usr/bin/ssh" and program ~= "ssh.exe"
        and not program:match("^%a:/windows/system32/openssh/ssh%.exe$") then return nil end
    local parts = {"ssh"}
    local i = 2
    while i <= #argv do
        local a, v = argv[i], argv[i+1]
        if type(a) ~= "string" or a == "" or a:find("['\"%c]") then return nil end
        local key = a == "-o" and type(v) == "string" and v:match("^(%a+)[ =]")
        if key and (key:lower() == "controlmaster" or key:lower() == "controlpersist"
            or key:lower() == "sendenv") then
            i = i + 2
        else
            table.insert(parts, "'" .. a .. "'")
            i = i + 1
        end
    end
    return M.parse(table.concat(parts, " "))
end

return M
