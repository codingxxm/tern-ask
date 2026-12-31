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

function M.largeText(s)
    if #s>=1200 then return true end
    local _,lines=s:gsub("\n","")
    return lines>=8
end

-- The screen includes the shell editor. Keep its text out of passive
-- snapshots, but leave explicit user selections untouched. Work on a copy:
-- the controller still needs the actual prompt to reject foreground writes.
function M.outputRows(lines, atPrompt, busy, running, sampling)
    local n = #lines
    while n>0 and not lines[n]:find("%S") do n=n-1 end
    if n==0 then return lines end
    local function clean(i)
        return M.trim((lines[i]:gsub("\27%[[%d;]*m", "")))
    end
    local function input(row)
        return row:match("^[^$#%%>]*[$#%%]%s+%S") or row:match("^.-❯%s+%S")
            or row:match("^➜%s") or row:match("^›%s")
    end
    local function continuation(row)
        return row:match("^[%a_%-]*>%s") or row:match("^[%a_%-]*>$")
    end
    local line=clean(n)
    local idle=atPrompt and not busy and (not running or running=="")
    local first=n
    if continuation(line) then
        while first>1 and continuation(clean(first)) do first=first-1 end
    elseif idle and not input(line) and not line:match("[$#%%]$") and not line:match("❯$") then
        -- Multi-line paste may have unlabeled rows after the first.
        for i=n-1,1,-1 do
            local row=clean(i)
            if input(row) then first=i; break end
            if continuation(row) then first=i end
            if row:match("[$#%%]$") or row:match("❯$") then break end
        end
    end
    if not idle then
        -- The outer process is busy on SSH. Do not drop the final log
        -- row unless the editor has an explicit remote prompt.
        local row=clean(first)
        if not row:match("^%[?[%w_.%-]+@[%w_.%-]+") or not input(row) then return lines end
    end
    -- An idle local shell always owns the last row, even with a custom
    -- prompt or a draft ending in a prompt character. The empty-screen
    -- preview may show just the shell sigil, never the rest of this row.
    if not sampling and n==1 and idle and not input(line) and line:match("[$#%%]$") then
        return {line:sub(-1)}
    end
    local kept = {}
    for i=1,first-1 do kept[i]=lines[i] end
    return kept
end

local function sensitive(s)
    -- Exclude only known diagnostic phrases. Other tokens on the same
    -- line, including credentials next to a status, must still be masked.
    local lower = s:lower():gsub("%f[%a]token +expired[.! ]*$", "")
        :gsub("%f[%a]invalid +token[.! ]*$", ""):gsub("%f[%a]expired +token[.! ]*$", "")
    return lower:find("password") or lower:find("passphrase") or lower:find("passwd")
        or lower:find("authorization") or lower:find("bearer%s") or lower:find("cookie")
        or lower:find("secret") or lower:find("token") or lower:find("api[_%-]?key")
        or lower:find("private[ _%-]?key") or lower:find("access[ _%-]?key") or lower:find("://[^%s/]+:[^%s/]+@")
        or lower:find("%f[%w]sk%-[%w_-]+") or lower:find("gh[pousr]_[%w_]+")
        or s:find("密码") or s:find("密钥") or s:find("令牌")
end

-- Restrict boundaries to launch lines, preserving ordinary SSH diagnostics.
function M.boundary(raw, command)
    local line = M.trim((raw:gsub("\27%[[0-?]*[ -/]*[@-~]", "")))
    if line:find("ternask_%x+") then return true end
    local cmd = line:match("^.-[$#%%>] +(.+)$") or line:match("^.-❯ +(.+)$") or line
    if command and command ~= "" and (line == command or cmd == command) then return true end
    cmd = cmd:gsub("^command +", ""):gsub("^exec +", ""):gsub("^tern +", "")
    return cmd:find("^ssh +") ~= nil or cmd:find("^ssh%.exe +") ~= nil
        or cmd:find("^/usr/bin/ssh +") ~= nil or cmd:find("^env .-SSH_ASKPASS=") ~= nil
end

-- Only the end of the visible grid is eligible. Skip the local ssh command and
-- everything before it. Do not read scrollback or attach the SSH arguments.
function M.context(lines, command, maxLines, maxBytes, document)
    local first = math.max(1, #lines - (maxLines or 16) + 1)
    local clipped = first > 1
    for i = #lines, first, -1 do
        local line = lines[i]
        if not document and M.boundary(line, command) then
            first = i + 1
            break
        end
    end
    local out, bytes = {}, 0
    local keyMaterial, indent = false, nil
    for i = 1, #lines do
        local s = lines[i]:gsub("\27%[[0-?]*[ -/]*[@-~]", ""):gsub("[%z\1-\8\11-\31\127]", "")
        if s:find("BEGIN .-PRIVATE KEY") then keyMaterial = true end
        local endKey = s:find("END .-PRIVATE KEY")
        -- A YAML key may introduce a folded scalar or an entire subtree.
        -- Track indentation before applying even a very narrow line range.
        if document and s:find("%S") then
            local padding=#s:match("^%s*")
            if indent and padding<=indent then indent=nil end
            local field=s:match("^%s*([^:]+):")
            if not indent and field and sensitive(field) then indent=padding end
        end
        if i >= first then
            if keyMaterial or indent or not utf8.len(s) or sensitive(s) or #s > 500 or (#s > 48 and s:match("^[%w+/=]+$")) then
                s = t("hidden")
            end
            table.insert(out, s)
            bytes = bytes + #s + 1
            while bytes > (maxBytes or 4096) do
                bytes, clipped = bytes - #table.remove(out, 1) - 1, true
            end
        end
        if endKey then keyMaterial = false end
    end
    return table.concat(out, "\n"), clipped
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

-- Redact every line before retention. Keep a small fixed head and a rolling
-- tail so even late failures reach both the view and the final tool result.
-- A clipped terminal snapshot can reuse the last sanitized head, but its
-- missing scrollback has unknown length and is marked separately.
local maxLines, maxBytes, markerBytes = 180, 12288, 96
function M.collector(prefix)
    local head = prefix and prefix.head or {}
    local hide = prefix and prefix.hide or false
    local tail, first, count, skipped = {}, 1, 0, 0
    local bytes = 0
    for _, line in ipairs(head) do bytes = bytes + #line + 1 end

    local function output()
        local out = {}
        for _, line in ipairs(head) do table.insert(out, line) end
        if prefix or skipped > 0 then
            local gap = prefix and t("truncated") or ""
            if skipped > 0 then
                gap = gap .. (prefix and " " or "") .. t("omitted_lines", {count = tostring(skipped)})
            end
            table.insert(out, gap)
        end
        for i = 0, count - 1 do
            table.insert(out, tail[(first + i - 1) % maxLines + 1])
        end
        return M.trim(table.concat(out, "\n"))
    end

    local function append(line, handlers, cx)
        local s = line:gsub("\27%[[0-?]*[ -/]*[@-~]", ""):gsub("[%z\1-\8\11-\31\127]", "")
        if s:find("BEGIN .-PRIVATE KEY") then hide = true end
        local text = s
        if hide or #s > 1000 or not utf8.len(s) or sensitive(s) or (#s > 48 and s:match("^[%w+/=]+$")) then
            text = t("hidden")
        end
        if s:find("END .-PRIVATE KEY") then hide = false end
        -- Charge a newline per entry; the final one is never rendered.
        bytes = bytes + #text + 1
        if not prefix and count == 0 and #head < 24 and bytes <= 2048 then
            table.insert(head, text)
        else
            tail[(first + count - 1) % maxLines + 1] = text
            count = count + 1
            if prefix or skipped > 0 or bytes > maxBytes + 1 or #head + count > maxLines then
                -- Reserve one line (including the translated omission count)
                -- only after something is actually missing.
                while bytes + markerBytes > maxBytes + 1 or #head + count + 1 > maxLines do
                    bytes = bytes - #tail[first] - 1
                    tail[first] = nil
                    first = first % maxLines + 1
                    count, skipped = count - 1, skipped + 1
                end
            end
        end
        if handlers then
            if handlers.stream then handlers.stream(output, cx)
            else handlers.output(output(), cx) end
        end
        return true
    end
    return append, output, function() return {head = head, hide = hide} end
end

return M
