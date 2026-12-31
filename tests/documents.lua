dofile("tests/catalog.lua")
package.loaded["./remote"]=dofile("remote.luau")
local M=dofile("documents.luau")
local fs={read=function(path,cap)
    assert(cap==262144)
    if path=="/logs/one" then return "first\n-----BEGIN PRIVATE KEY-----\nprivate-value\n-----END PRIVATE KEY-----\nserver v1\nlast" end
    if path=="/logs/two" then return "server v2\nlast" end
    error("not regular")
end}
local s={}
local function change(op,val)
    local a=M.change(s,op,val,fs)
    if a then s.attachment=a end
    return a
end
assert(not change("file","../secret"))
assert(not change("file","/fifo"))
assert(not change("paste","text\0binary"))
assert(not change("paste",string.rep("a",262145)))
assert(change("file","/logs/one").readOnly)
assert(not change("range","1 0-2"))
assert(not change("range","1 2-999999"))
assert(not change("range","malformed"))
assert(not change("range","1 3-4").text:find("private%-value"))
assert(change("range","1 5-6"))
assert(change("file","/logs/two"))
assert(not change("paste","third"))
local diff=change("diff","")
assert(diff.compare and diff.text:find("- 5  server v1",1,true) and diff.text:find("+ 1  server v2",1,true))
assert(not diff.text:find("last") and not diff.text:find("/logs/"))
assert(change("drop","1").text:find("server v2"))
assert(change("drop","1").kind=="none")
local large=change("paste",string.rep("safe\n",130).."password: abc123")
assert(large.clipped and not large.text:find("abc123"))
assert(not change("range","1 1-121"))
print("Bounded document reads, redaction before slicing, range selection, diff and removal passed")

change("drop","1")
local config=change("paste","password: |\n  hidden-1\n  hidden-2\nprivate_key: hidden-3\naccess_key: hidden-4\nport: 8080")
assert(config.text:find("port: 8080") and not config.text:find("hidden%-"))
assert(not change("range","1 2-3").text:find("hidden%-"))
