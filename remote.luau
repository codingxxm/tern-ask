local t = require("./i18n")
local M = {}

function M.trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.running(p)
    return type(p.running) == "table" and p.running.line or ""
end

function M.terminal(p)
    -- Tern also labels command-launched terminal tabs as agent panes.
    return p ~= nil and (p.kind == "terminal" or p.kind == "agent")
        and type(p.block) ~= "string" and type(p.exited) ~= "number"
end

local function sensitive(s)
    local lower = s:lower()
    return lower:find("password") or lower:find("passphrase") or lower:find("passwd")
        or lower:find("authorization") or lower:find("bearer%s") or lower:find("cookie")
        or lower:find("secret") or lower:find("token") or lower:find("api[_%-]?key")
        or lower:find("private key") or lower:find("://[^%s/]+:[^%s/]+@")
        or lower:find("%f[%w]sk%-[%w_-]+") or lower:find("gh[pousr]_[%w_]+")
        or s:find("密码") or s:find("密钥") or s:find("令牌")
end

-- Only the end of the visible grid is eligible. Skip the local ssh command and
-- everything before it. Do not read scrollback or attach the SSH arguments.
function M.context(lines, command)
    local first = math.max(1, #lines - 15)
    for i = #lines, first, -1 do
        local line = lines[i]
        if (command ~= "" and line:find(command, 1, true))
            or line:find("%f[%a]ssh%s+") or line:find("ternask_%x+") then
            first = i + 1
            break
        end
    end
    local out, bytes = {}, 0
    local keyMaterial = false
    for i = 1, #lines do
        local s = lines[i]
        if s:find("BEGIN .-PRIVATE KEY") then keyMaterial = true end
        if i >= first then
            if keyMaterial or sensitive(s) or #s > 500 or (#s > 48 and s:match("^[%w+/=]+$")) then
                s = t("hidden")
            end
            table.insert(out, s)
            bytes = bytes + #s + 1
            while bytes > 4096 do bytes = bytes - #table.remove(out, 1) - 1 end
        end
        if s:find("END .-PRIVATE KEY") then keyMaterial = false end
    end
    return table.concat(out, "\n")
end

-- The script travels on the private channel's stdin, never in ssh argv.
-- Preserve backslashes when encoding newlines for one shell read.
local function encode(s)
    return s:gsub("\\", "\\\\"):gsub("\n", "\\n"):gsub("\t", "\\t") .. "\n"
end

local limit, wireLimit = 3584, 4000

-- The exact normalized script shown in the approval UI is the one executed.
function M.prepare(s)
    if type(s) ~= "string" then return nil, t("script_text") end
    s = s:gsub("\r\n", "\n")
    if #s > limit then
        return nil, (t("script_size")):format(#s, limit)
    end
    if not utf8.len(s) then return nil, t("script_utf8") end
    for _, cp in utf8.codes(s) do
        if (cp < 32 and cp ~= 9 and cp ~= 10) or (cp >= 127 and cp <= 160)
            or (cp >= 0x200B and cp <= 0x200F) or (cp >= 0x2028 and cp <= 0x202E)
            or (cp >= 0x2060 and cp <= 0x206F) or cp == 0xFEFF then
            return nil, (t("script_char")):format(cp)
        end
    end
    if M.trim(s) == "" then return nil, t("script_empty") end
    local bytes = #encode(s)
    if bytes > wireLimit then
        return nil, (t("script_wire")):format(bytes, wireLimit)
    end
    return s
end

function M.payload(cmd)
    return encode(assert(M.prepare(cmd)))
end

local function quote(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

-- Read the directory as data. READY means the requested cd succeeded.
function M.bootstrap(marker, withContext)
    assert(marker:match("^ternask_[0-9a-f]+$"))
    -- A canonical PTY on macOS drops long lines, including their newline.
    -- Let read -r handle framing and keep terminal Ctrl+C delivery enabled.
    local setup = [=[stty -echo -icanon min 1 time 0 isig intr "^C" || exit 126; ]=]
    local run = [=[printf "\n@TAG@:READY\n"; IFS= read -r payload || exit 125; p=$(printf "%b." "$payload") || exit 125; trap "exit 130" INT; sh -c "${p%.}" </dev/null]=]
    if withContext then
        local read = [=[printf "\n@TAG@:CONTEXT\n"; IFS= read -r d || exit 125; ]=]
        local move = [=[case "$d" in "~") d=$HOME;; "~/"*) d="$HOME/${d#??}";; esac; if [ -n "$d" ]; then CDPATH= cd "$d" 2>/dev/null || { printf "\n@TAG@:DIR_ERROR\n"; exit 123; }; fi; ]=]
        run = read .. move .. run
    end
    return "sh -c " .. quote((setup .. run):gsub("@TAG@", marker))
end

-- Each channel owns its own redaction state. Keep draining output after the
-- display budget is exhausted so a chatty remote program can finish.
function M.collector()
    local out, bytes, hide, full = {}, 0, false, false
    local function append(line)
        if full then return end
        local s = line:gsub("\27%[[0-?]*[ -/]*[@-~]", ""):gsub("[%z\1-\8\11-\31\127]", "")
        if s:find("BEGIN .-PRIVATE KEY") then hide = true end
        local text = s
        if hide or sensitive(s) or #s > 1000 or not utf8.len(s) or (#s > 48 and s:match("^[%w+/=]+$")) then
            text = t("hidden")
        end
        if s:find("END .-PRIVATE KEY") then hide = false end
        bytes = bytes + #text + 1
        if bytes > 12288 or #out >= 180 then
            text, full = t("truncated"), true
        end
        table.insert(out, text)
        return true
    end
    return append, function() return M.trim(table.concat(out, "\n")) end
end

return M
