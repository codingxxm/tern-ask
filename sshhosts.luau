-- Read one local, credential-free launch hint. It never supplies SSH arguments
-- or establishes identity: the source pane's actual SSH process does that.
local tern = require("tern")
local M = {}

local function read(pane, base)
    local parent = tern.plugin.data:gsub("\\", "/"):match("^(.*)/tern%-ask/*$")
    if not parent then return nil end
    local dir = parent .. "/tern-ssh-hosts/"
    local config
    for i, arg in ipairs(base.args) do
        if arg == "-F" then
            if config or not base.args[i+1] then return nil end
            local path = base.args[i+1]:gsub("\\", "/")
            config = path:match("([^/]+)$")
            local hash = config and config:match("^ssh%-connect%-(%x+)%.config$")
            if not hash or #hash ~= 64 or path ~= dir .. config then return nil end
        end
    end
    if not config then return nil end
    local path = dir .. "ask-pane-" .. string.format("%.0f", pane) .. ".json"
    local h = tern.json.decode(tern.fs.read(path, 8192))
    if type(h) ~= "table" or h.version ~= 1 or h.pane ~= pane or h.alias ~= base.host
        or h.config ~= config or type(h.production) ~= "boolean"
        or (h.policy ~= "ask" and h.policy ~= "restricted" and h.policy ~= "chat")
        or type(h.route) ~= "table" or #h.route < 1 or #h.route > 16 then return nil end
    for _, name in ipairs(h.route) do
        if type(name) ~= "string" or not name:find("%S") or #name > 160 or not utf8.len(name) then return nil end
        for _, cp in utf8.codes(name) do
            if cp < 32 or (cp >= 127 and cp <= 160) or (cp >= 0x200B and cp <= 0x200F)
                or (cp >= 0x2028 and cp <= 0x202E) or (cp >= 0x2060 and cp <= 0x206F)
                or cp == 0xFEFF then return nil end
        end
    end
    return {
        name=h.route[#h.route], route=table.concat(h.route, " → "), jump=#h.route > 1,
        production=h.production, policy=h.production and h.policy=="restricted" and "ask" or h.policy,
    }
end

function M.discover(pane, base)
    if not base or base.kind ~= "ssh" or not base.identity or type(base.host) ~= "string"
        or not base.host:match("^tern%-ssh%-[a-z0-9][a-z0-9_-]*$") then return nil end
    local ok, hint = pcall(read, pane, base)
    return ok and hint or nil
end

return M
