-- Offline substitute for Tern's translation lookup. The catalogs are flat
-- JSON strings, with \n as the only escape in the messages used here.
local function read(language)
    local f = assert(io.open("locales/" .. language .. ".json", "r"))
    local messages = {}
    for k,v in f:read("a"):gmatch('"([%w_]+)"%s*:%s*"([^"]*)"') do
        assert(not messages[k], k)
        messages[k] = v:gsub("\\n", "\n")
    end
    f:close()
    return messages
end
local zh, en = read("zh"), read("en")
for k in pairs(en) do assert(zh[k], k) end
for k in pairs(zh) do assert(en[k], k) end
package.loaded["./i18n"] = function(k, args)
    return (assert(zh[k], k):gsub("{(%w+)}", function(field) return assert(args[field]) end))
end
package.loaded["./context"] = dofile("context.luau")
