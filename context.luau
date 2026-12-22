-- Read only the current prompt. A local pane.cwd, $PWD at login, and an
-- old "cd" in scrollback are not evidence of the remote shell's directory.
local M = {}

local function safe(s)
    if type(s) ~= "string" or s == "" or #s > 768 or not utf8.len(s) then return false end
    if s:find("[`$;|&<>]") or s:find("...", 1, true) or s:find("…", 1, true) then return false end
    for _, c in utf8.codes(s) do
        if c < 32 or (c >= 127 and c <= 160) or (c >= 0x200B and c <= 0x200F)
            or (c >= 0x2028 and c <= 0x202E) or (c >= 0x2060 and c <= 0x206F)
            or c == 0xFEFF then return false end
    end
    return true
end

function M.validDir(s)
    if not safe(s) or s:match("%s$") or (s .. "/"):find("/../", 1, true) then return false end
    return s == "~" or s:sub(1, 2) == "~/" or s:sub(1, 1) == "/"
end

function M.validLocal(s, windows)
    if not safe(s) then return false end
    if windows then
        return s:match("^%a:[/\\]") ~= nil and not (s:gsub("\\", "/") .. "/"):find("/../", 1, true)
    end
    return s:sub(1, 1) == "/" and M.validDir(s)
end

function M.detect(prompt)
    local ctx = {}
    if type(prompt) ~= "string" or prompt:find("%c") or not safe(prompt:gsub("[$#%%>] *$", "")) then return ctx end
    local line = prompt:match("^%s*(.-)%s*$")
    -- A prompt decoration can precede the path. Its text selects nothing.
    line = line:gsub("^%([^()]+%)%s+", "")
    local core = line:match("^(.-)[$#%%>]%s*$") or line:match("^(.-)❯%s*$")
    if not core then return ctx end
    core = core:gsub("%s+$", "")
    local dir = core:match("^[%w_.%-]+@[%w_.%-]+:(.+)$")
        or core:match("^%[[%w_.%-]+@[%w_.%-]+%s+(.+)%]$")
        or core:match("^%[[%w_.%-]+@[%w_.%-]+:(.+)%]$")
        or core:match("^[%w_.%-]+@[%w_.%-]+%s+(.+)$")
        or core:match("^([~/].*)$")
    if M.validDir(dir) and not dir:find(" git:", 1, true) then ctx.dir = dir end
    return ctx
end

function M.resolve(prompt, overrides)
    local ctx = M.detect(prompt)
    if overrides.dir ~= nil then ctx.dir = overrides.dir or nil end
    return ctx
end

-- A single literal directory line, read with IFS= read -r on the private PTY.
function M.wire(ctx)
    assert(ctx.dir == nil or M.validDir(ctx.dir))
    return (ctx.dir or "") .. "\n"
end

-- Format in the host VM so an open dock follows language changes.
function M.label(ctx, t)
    local mode = ctx.manual and "ctx_manual" or ctx.localPane and "ctx_local" or ctx.dir and "ctx_guess" or "ctx_unknown"
    return t("ctx_label", {
        mode = t(mode), dir = ctx.dir or t("ctx_login"),
    })
end

return M
