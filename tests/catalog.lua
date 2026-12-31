-- Offline substitute for Tern's translation lookup plus strict bilingual
-- catalog audit against all plugin .luau source files.
local function read(language)
    local f = assert(io.open("locales/" .. language .. ".json", "r"))
    local messages = {}
    for k, v in f:read("a"):gmatch('"([%w_]+)"%s*:%s*"([^"]*)"') do
        assert(not messages[k], "duplicate key: " .. k)
        messages[k] = v:gsub("\\n", "\n")
    end
    f:close()
    return messages
end

local zh, en = read("zh"), read("en")
for k in pairs(en) do assert(zh[k], "missing in zh.json: " .. k) end
for k in pairs(zh) do assert(en[k], "missing in en.json: " .. k) end

-- Audit key usage across all .luau files so there are no undefined or dead keys.
local sources = {
    "completion.luau",
    "blocks.luau",
    "documents.luau", "followqueue.luau",
    "sources.luau", "sourceui.luau", "panes.luau",
    "journal.luau", "journalui.luau", "playbooks.luau",
    "attachments.luau", "background.luau", "context.luau", "detect.luau", "host.luau",
    "monitor.luau", "watchui.luau", "watchgroups.luau", "watchwindows.luau", "watchrules.luau", "i18n.luau", "localjob.luau", "remote.luau", "routing.luau",
    "rpc.luau", "sshhosts.luau", "target.luau", "terminaljob.luau", "terminalstate.luau", "window.luau",
}
local used = {}
local function mark(k)
    assert(en[k], "undefined translation key in code: " .. k)
    used[k] = true
end
for _, file in ipairs(sources) do
    local f = io.open(file, "r")
    if f then
        local src = f:read("a")
        f:close()
        for k in src:gmatch('%f[%w_]t%(%s*"([%w_]+)"') do mark(k) end
        for k in src:gmatch('"(reason_[%w_]+)"') do mark(k) end
        for k in src:gmatch('"(ui_[%w_]+)"') do if en[k] then used[k] = true end end
        for k in src:gmatch('"(ctx_[%w_]+)"') do if en[k] then used[k] = true end end
        for k in src:gmatch('"(local_[%w_]+)"') do if en[k] then used[k] = true end end
        for k in src:gmatch('"(ssh_[%w_]+)"') do if en[k] then used[k] = true end end
        for k in src:gmatch('"(terminal_[%w_]+)"') do if en[k] then used[k] = true end end
        for k in src:gmatch('"(mode_[%w_]+)"') do if en[k] then used[k] = true end end
        for k in src:gmatch('"(chat_[%w_]+)"') do if en[k] then used[k] = true end end
    end
end
-- Dynamic reason construction in window.luau ("reason_" .. hist.kind)
for _, k in ipairs({"reason_bastion", "reason_nested_ssh", "reason_container"}) do
    mark(k)
end
for k in pairs(en) do
    assert(used[k], "unused translation key in locales: " .. k)
end

package.loaded["./i18n"] = function(k, args)
    return (assert(zh[k], k):gsub("{(%w+)}", function(field) return assert(args[field]) end))
end
package.loaded["./context"] = dofile("context.luau")
