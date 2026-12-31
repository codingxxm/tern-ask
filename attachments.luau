-- Live context refreshes at send time. Explicit selections, last commands
-- and screen snapshots stay pinned to the filtered text the user picked.
local remote = require("./remote")
local M = {}

local function snapshot(kind, text, clipped)
    if not text or not text:find("%S") then return nil end
    local _, n = text:gsub("\n", "")
    return {kind = kind, text = text, count = n + 1, clipped = clipped == true}
end

function M.selection(cx, id)
    -- Specifying a pane prevents falling back to another tab's selection.
    if not cx.session.selection then return nil end
    local sel = cx.session:selection(id, {max_chars = 12000})
    if not sel or sel.pane ~= id or (sel.kind ~= "terminal" and sel.kind ~= "agent")
        or type(sel.text) ~= "string" or not sel.text:find("%S") then return nil end
    local lines = {}
    for line in (sel.text:gsub("\r\n?", "\n") .. "\n"):gmatch("(.-)\n") do
        table.insert(lines, line)
    end
    local text, clipped = remote.context(lines, "", 120, 12000)
    return snapshot("selection", text, clipped or sel.chars_clipped)
end

function M.screen(source)
    if not source.lines then return nil end
    local rows = remote.outputRows(source.lines, source.kind ~= "agent" and source.promptReady, source.busy, source.line)
    local first = source.first or 1
    if first > #rows then return nil end
    local text, clipped = remote.context(rows, source.line, math.min(60, #rows-first+1), 8000)
    return snapshot("screen", text, clipped or (source.more or 0) > 0)
end

function M.view(s)
    if s.attachment then return s.attachment end
    return {kind = s.screenOff and "off" or "live"}
end

function M.forTurn(s, source)
    local a = s.attachment
    if a and a.kind ~= "live" then return a end
    if not s.screenOff then return M.screen(source) end
end

function M.canReadLast(s)
    local bg = s.detected and s.detected.background
    return not s.manualDest and bg ~= nil and bg.kind == "local" and s.source.kind == "terminal"
end

local function lastCommand(pane, lines)
    -- Only trust shell integration on an idle local prompt. On SSH the
    -- outer shell's last command and exit status do not describe the remote.
    local last = pane.last
    if not pane.at_prompt or pane.busy or remote.running(pane) ~= "" or type(last) ~= "table"
        or type(last.line) ~= "string" or type(last.status) ~= "number" then return nil end
    local line = remote.trim(last.line)
    if line == "" or line:find("[\r\n]") then return nil end
    local cmd = remote.context({line}, "")
    if cmd == "" then return nil end
    local text = "$ " .. cmd .. "\nexit " .. last.status
    -- Include only visible lines delimited by the echoed command and the
    -- next prompt. No guessing at arbitrary scrollback on a missing boundary.
    if cmd == line then
        for i = #lines - 1, 1, -1 do
            local row = remote.trim(lines[i])
            local prefix = row:sub(1, #row - #line)
            if row:sub(-#line) == line and (prefix:match("[$#%%>] *$") or prefix:match("❯ *$")) then
                local output = {}
                for j = i + 1, #lines - 1 do table.insert(output, lines[j]) end
                local tail, clipped = remote.context(output, "", 60, 8000)
                return snapshot("last", text .. (tail ~= "" and "\n" .. tail or ""), clipped)
            end
        end
    end
    return snapshot("last", text)
end

function M.read(cx, s, kind, detect)
    if kind == "none" then return {kind = "none"} end
    local id = s.source.pane
    local pane = cx.session:pane(id)
    if not remote.terminal(pane) then return nil end
    if kind == "selection" then return M.selection(cx, id) end
    if kind ~= "screen" and (kind ~= "last" or not M.canReadLast(s)) then return nil end
    local data = cx.session:read(id, {scrollback = false, lines = 60, max_chars = 8000})
    if type(data) ~= "table" or type(data.lines) ~= "table" then return nil end
    if kind == "last" then
        local rows=remote.outputRows(data.lines,pane.at_prompt,pane.busy,remote.running(pane))
        if rows~=data.lines then rows[#rows+1]="" end -- editor boundary
        return lastCommand(pane, rows)
    end
    local running = remote.running(pane)
    return M.screen({lines = data.lines, line = running, more = data.more,
        promptReady = pane.kind == "terminal" and pane.at_prompt, busy = pane.busy,
        first = detect and detect.scope(data.lines,running)})
end

return M
