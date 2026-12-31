-- Foreground terminal execution for interactive bastions, nested SSH and
-- container shells. Always wraps scripts in a POSIX sh subshell with split
-- markers so echoed commands never trigger false completion and exit inside
-- the script never closes the user's shell.
local tern = require("tern")
local remote = require("./remote")
local t = require("./i18n")
local M = {}

local pollMs = 150
local startupTimeoutMs = 15000
local singleLineLimit = 880
local chunkBytes = 400

local function quote(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function stripAnsi(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("\27%[[0-?]*[ -/]*[@-~]", ""):gsub("\27%][^\7\27]*[\7\27]\\?", ""):gsub("\r", ""))
end

local function trimRight(s)
    return (s:gsub("%s+$", ""))
end

function M.splitMarker(marker)
    assert(type(marker) == "string" and marker:match("^ternask_[0-9a-f]+$") and #marker >= 12)
    return marker:sub(1, 12), marker:sub(13)
end

local function chunkPayload(encoded, limit)
    local chunks, i, len = {}, 1, #encoded
    while i <= len do
        local j = math.min(i + limit - 1, len)
        -- Avoid splitting inside a UTF-8 multibyte sequence.
        while j < len and j >= i do
            local nextByte = encoded:byte(j + 1)
            if nextByte >= 0x80 and nextByte < 0xC0 then
                j = j - 1
            else
                break
            end
        end
        if j < i then j = math.min(i + limit - 1, len) end
        -- Avoid ending a chunk with an odd run of backslashes if possible.
        if j < len then
            local slashes = 0
            local k = j
            while k >= i and encoded:byte(k) == 92 do
                slashes = slashes + 1
                k = k - 1
            end
            if slashes % 2 == 1 and j > i then
                j = j - 1
            end
        end
        table.insert(chunks, encoded:sub(i, j))
        i = j + 1
    end
    return chunks
end

function M.buildCommand(script, marker)
    local m1, m2 = M.splitMarker(marker)
    local packet = remote.payload(script)
    local encoded = packet:sub(1, -2) -- strip trailing newline
    local body = [[p=$(printf "%b." "$3"); printf "\n%s%s:B\n" "$1" "$2"; i=0; trap "i=1" INT; sh -c "${p%.}"; ec=$?; [ "$i" = 1 ] && [ "$ec" = 0 ] && ec=130; printf "\n%s%s:E:%d\n" "$1" "$2" "$ec"]]
    local single = " sh -c " .. quote(body) .. " -- " .. quote(m1) .. " " .. quote(m2) .. " " .. quote(encoded)
    if #single <= singleLineLimit then
        return {chunked = false, launch = single .. "\r", m1 = m1, m2 = m2}
    end
    local eof1, eof2 = m1 .. "_f", m2 .. "_x"
    local loader = [[printf "\n%s%s:R\n" "$1" "$2"; p=""; while IFS= read -r l; do l=${l%"$(printf "\r")"}; [ "$l" = "$3$4" ] && break; p="$p$l"; done; s=$(printf "%b." "$p"); printf "\n%s%s:B\n" "$1" "$2"; i=0; trap "i=1" INT; sh -c "${s%.}"; ec=$?; [ "$i" = 1 ] && [ "$ec" = 0 ] && ec=130; printf "\n%s%s:E:%d\n" "$1" "$2" "$ec"]]
    local launch = " sh -c " .. quote(loader) .. " -- "
        .. quote(m1) .. " " .. quote(m2) .. " " .. quote(eof1) .. " " .. quote(eof2) .. "\r"
    return {
        chunked = true,
        launch = launch,
        chunks = chunkPayload(encoded, chunkBytes),
        eof = eof1 .. eof2 .. "\r",
        m1 = m1,
        m2 = m2,
    }
end

local function matchExact(lines, idx, target)
    local cur = trimRight(stripAnsi(lines[idx] or ""))
    if cur == target then return true, idx end
    -- Support narrow terminal panes where a marker wraps across two lines.
    if idx < #lines and #cur > 0 and #cur < #target and target:sub(1, #cur) == cur then
        local joined = cur .. trimRight(stripAnsi(lines[idx + 1] or ""))
        if joined == target then return true, idx + 1 end
    end
    return false, idx
end

local function matchEnd(lines, idx, prefix)
    local cur = trimRight(stripAnsi(lines[idx] or ""))
    local code = cur:sub(1, #prefix) == prefix and cur:sub(#prefix + 1):match("^(%d+)$")
    if code then return tonumber(code), idx end
    if idx < #lines and #cur > 0 and #cur <= #prefix + 3
        and (prefix:sub(1, #cur) == cur or cur:sub(1, #prefix) == prefix) then
        local joined = cur .. trimRight(stripAnsi(lines[idx + 1] or ""))
        local wrapped = joined:sub(1, #prefix) == prefix and joined:sub(#prefix + 1):match("^(%d+)$")
        if wrapped then return tonumber(wrapped), idx + 1 end
    end
    return nil, idx
end

function M.parseLines(lines, marker)
    local readyTag = marker .. ":R"
    local beginTag = marker .. ":B"
    local endPrefix = marker .. ":E:"
    local readyIndex, beginIndex, beginLast, endIndex, exitCode
    local i = 1
    while i <= #lines do
        if not readyIndex then
            local ok, last = matchExact(lines, i, readyTag)
            if ok then readyIndex = last end
        end
        if not beginIndex then
            local ok, last = matchExact(lines, i, beginTag)
            if ok then
                beginIndex, beginLast = i, last
                i = last + 1
            else
                i = i + 1
            end
        else
            local code = matchEnd(lines, i, endPrefix)
            if code then
                endIndex, exitCode = i, code
                break
            end
            i = i + 1
        end
    end
    -- If BEGIN already scrolled out of scrollback, still detect END.
    if not beginIndex then
        for j = #lines, 1, -1 do
            local code = matchEnd(lines, j, endPrefix)
            if code then
                endIndex, exitCode = j, code
                break
            end
        end
    end
    local outputLines = {}
    if beginLast then
        local stopAt = endIndex and (endIndex - 1) or #lines
        for j = beginLast + 1, stopAt do
            table.insert(outputLines, lines[j])
        end
    elseif endIndex then
        for j = 1, endIndex - 1 do
            table.insert(outputLines, lines[j])
        end
    end
    return {
        readyIndex = readyIndex,
        beginIndex = beginIndex,
        endIndex = endIndex,
        exitCode = exitCode,
        outputLines = outputLines,
    }
end

function M.start(paneId, script, marker, handlers, cx)
    local plan = M.buildCommand(script, marker)
    local job = {m1 = plan.m1, terminal = true}
    local ended, started, chunksSent = false, false, false
    local pollTimer, watchdog
    local lastOutput, savedPrefix

    local function clearTimers()
        if pollTimer then pollTimer:cancel(); pollTimer = nil end
        if watchdog then watchdog:cancel(); watchdog = nil end
    end

    function job:detach()
        if ended then return end
        ended = true
        clearTimers()
        handlers = nil
    end

    local function fail(key, n)
        if ended then return end
        local h = handlers
        job:detach()
        if h then h.error(t(key), n) end
    end

    local function finish(output, code, n)
        if ended then return end
        local h = handlers
        job:detach()
        if h then h.done(output, code, n) end
    end

    local function readPane(n)
        local data = n.session:read(paneId, {scrollback = true, lines = 600, max_chars = 64000})
        if not data or type(data.lines) ~= "table" then return nil end
        return data.lines
    end

    local function computeOutput(parsed, lines)
        -- Reread the bounded snapshot on each poll, including after the
        -- display fills. Never count the same lines across multiple polls.
        local selected = parsed.outputLines
        local prefix
        if not parsed.beginIndex then
            prefix = savedPrefix or {}
            if not parsed.endIndex then selected = lines end
            -- BEGIN of a PEM block may have scrolled out before our first
            -- poll. Redact through a visible unmatched END in that case.
            for _, line in ipairs(selected) do
                local s = stripAnsi(line)
                if s:find("BEGIN .-PRIVATE KEY") then break end
                if s:find("END .-PRIVATE KEY") then prefix.hide = true; break end
            end
        end
        local append, output, snapshot = remote.collector(prefix)
        for _, line in ipairs(selected) do append(line) end
        savedPrefix = snapshot()
        return output()
    end

    local function inspect(n)
        if ended or not handlers then return end
        if not handlers.valid(n) then
            fail("terminal_changed", n)
            return
        end
        local lines = readPane(n)
        if not lines then
            fail("terminal_changed", n)
            return
        end
        local parsed = M.parseLines(lines, marker)
        if plan.chunked and not chunksSent and parsed.readyIndex then
            -- The user may switch panes while the loader waits for the PTY.
            -- Never resume by injecting a script into an unfocused shell.
            if handlers.canWrite and not handlers.canWrite(n) then
                fail("terminal_unfocused", n)
                return
            end
            chunksSent = true
            for _, chunk in ipairs(plan.chunks) do
                local ok = pcall(function() n:run(paneId, chunk .. "\r") end)
                if not ok then fail("terminal_start", n); return end
            end
            local ok = pcall(function() n:run(paneId, plan.eof) end)
            if not ok then fail("terminal_start", n); return end
            return
        end
        if not started and (parsed.beginIndex or parsed.endIndex) then
            started = true
            if watchdog then watchdog:cancel(); watchdog = nil end
            handlers.started(n)
            if ended or not handlers then return end
        end
        if not started then return end
        local text = computeOutput(parsed, lines)
        if parsed.endIndex then
            finish(text, parsed.exitCode, n)
            return
        end
        if text ~= lastOutput then
            lastOutput = text
            handlers.output(text, n)
        end
    end

    local function schedulePoll()
        if ended or not handlers then return end
        pollTimer = tern.timer(pollMs, function(n)
            pollTimer = nil
            inspect(n)
            schedulePoll()
        end)
    end

    function job:pollNow(n)
        if ended or not handlers then return end
        inspect(n)
    end

    -- Re-verify pane validity and confirm the command has NOT already ended
    -- before sending Ctrl+C to the foreground terminal.
    function job:interrupt(n)
        if ended or not handlers or not started or self.interrupted or not n then return false end
        if not handlers.valid(n) then return false end
        local lines = readPane(n)
        if not lines then return false end
        local parsed = M.parseLines(lines, marker)
        if parsed.endIndex then
            finish(computeOutput(parsed, lines), parsed.exitCode, n)
            return "finished"
        end
        local ok = pcall(function() n:run(paneId, "\3") end)
        if ok then self.interrupted = true end
        return ok
    end

    if not handlers.valid(cx) then
        fail("terminal_changed", cx)
        return job
    end
    local ok = pcall(function() cx:run(paneId, plan.launch) end)
    if not ok then
        fail("terminal_start", cx)
        return job
    end
    watchdog = tern.timer(startupTimeoutMs, function(n)
        watchdog = nil
        if ended or started or not handlers then return end
        -- A loader awaiting READY has not received the script. Detach it
        -- now, so a late READY can never cause a delayed terminal write.
        if plan.chunked and not chunksSent then return fail("terminal_timeout", n) end
        -- A burst can scroll BEGIN out before the first poll. Never submit
        -- twice, send Ctrl+C, or attach unrelated rows on mere suspicion.
        inspect(n)
        if not ended and not started and handlers and handlers.uncertain then
            handlers.uncertain(t("terminal_uncertain"), n)
        end
    end)
    schedulePoll()
    return job
end

return M
