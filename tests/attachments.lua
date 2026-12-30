-- Read only the bound source, never a neighboring tab or scrollback.
dofile("tests/catalog.lua")
package.loaded["./remote"] = dofile("remote.luau")
local attachments = dofile("attachments.luau")
local cx = {session={}}
local src = {pane=11, kind="terminal", line="", lines={"safe","Authorization: x","next"}}
local pane = {kind="terminal", program="zsh", at_prompt=true, busy=false, last={line="pwd", status=0}}
local s = {source=src, detected={background={kind="local"}}}
local selected
local lines = {"$ pwd", "/tmp/project", "$"}
function cx.session:selection(id, opts)
    assert(id == 11 and opts.max_chars == 12000)
    return selected
end
function cx.session:pane(id) assert(id == src.pane); return pane end
function cx.session:read(id, opts)
    assert(id == src.pane and opts.scrollback == false and opts.max_chars == 8000)
    return {lines=lines}
end
local function read(kind) return attachments.read(cx,s,kind) end
local a = attachments.initial(cx, src)
assert(a.kind == "screen" and a.text == "safe\n[已隐藏]\nnext")
selected = {pane=12, kind="terminal", text="other tab"}
assert(not read("selection"))
selected = {pane=11, kind="terminal", text="sample\r\n\27[1mAuthorization: x\27[0m\nnext"}
a = attachments.initial(cx,src)
assert(a.kind == "selection" and a.count == 3 and a.text == "sample\n[已隐藏]\nnext")
selected.text = string.rep("line\n", 150) .. "tail"
a = read("selection")
assert(a.count == 120 and a.clipped and a.text:sub(-4) == "tail")
selected.text = "-----BEGIN PRIVATE KEY-----\n" .. string.rep("hidden\n", 160) .. "-----END PRIVATE KEY-----\nvisible"
a = read("selection")
assert(a.text:find("visible",1,true) and not a.text:find("hidden",1,true))
selected.text = "ssh secret-alias\nexample"
assert(read("selection").text == "example")
assert(read("none").kind == "none" and not read("anything"))
assert(read("last").text == "$ pwd\nexit 0\n/tmp/project")
pane.last = {line="bad",status=23}
assert(read("last").text == "$ bad\nexit 23")
pane.last = {line="echo TOKEN=hidden",status=1}
assert(read("last").text == "$ [已隐藏]\nexit 1")
pane.last = {line="ssh example",status=0}
assert(not read("last"))
pane.last = {line="pwd",status=0}
pane.busy=true
assert(not read("last"))
pane.busy=false
s.manualDest = {kind="ssh"}
assert(not read("last"))
s.manualDest=nil
s.detected.background.kind="ssh"
assert(not read("last"))
lines={"visible"}
assert(read("screen").text == "visible")
print("Selection scoping, preview redaction, clipping and local command boundaries passed")
