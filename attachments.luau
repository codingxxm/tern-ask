-- Only the window reads the source pane. The host previews the same filtered
-- snapshot the window will send later, never a second read of a moving screen.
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

function M.initial(cx, source)
    return M.selection(cx, source.pane) or snapshot("screen", remote.context(source.lines, source.line))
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

function M.read(cx, s, kind)
    if kind == "none" then return {kind = "none"} end
    local id = s.source.pane
    local pane = cx.session:pane(id)
    if not remote.terminal(pane) then return nil end
    if kind == "selection" then return M.selection(cx, id) end
    if kind ~= "screen" and (kind ~= "last" or not M.canReadLast(s)) then return nil end
    local data = cx.session:read(id, {scrollback = false, lines = 60, max_chars = 8000})
    if type(data) ~= "table" or type(data.lines) ~= "table" then return nil end
    if kind == "last" then return lastCommand(pane, data.lines) end
    return snapshot("screen", remote.context(data.lines, remote.running(pane), 60, 8000))
end

return M
