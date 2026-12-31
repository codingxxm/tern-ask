-- Match shell metadata, never infer completed commands from remote output.
dofile("tests/catalog.lua")
package.loaded["./remote"]=dofile("remote.luau")
package.loaded["./target"]=dofile("target.luau")
package.loaded["./detect"]=dofile("detect.luau")
package.loaded["./watchgroups"]=dofile("watchgroups.luau")
local function hash(s) return "hash|"..s end
package.loaded.tern={sha256=hash,json={}}
local blocks=dofile("blocks.luau")
local remote=package.loaded["./remote"]
local data={"repo % before","HTTP/1.1 503","ERROR gone","password=do-not-share","repo %"}
local meta={kind="terminal",promptReady=true,line="",id=7,last="before",status=1}
local s={detected={background={kind="local",identity="local-42"}},modeTicket="a"}
local function finished(cmd,status)
    blocks.observe({pane=7,line=cmd,status=status},false,hash)
    meta.last,meta.status=cmd,status
end
local reads=0
local cx={session={}}
function cx.session:read(id,opts)
    reads=reads+1
    assert(id==7 and opts.scrollback and opts.lines==2000 and opts.max_chars==64000)
    return {lines=data}
end
local function scoped(lines)
    local all=remote.context(lines,"",2000,262144)
    local result={}
    for line in (all.."\n"):gmatch("(.-)\n") do result[#result+1]=line end
    return result
end
local function open() return blocks.open(s,cx,meta,scoped) end
finished("before",1)
s.manualDest={host="other"}
assert(not open() and reads==0)
s.manualDest=nil
meta.busy=true
assert(not open() and reads==0)
meta.busy=nil
local r=assert(open())
assert(not r.view.preview and #r.blocks==1 and #r.view.choices==1)
blocks.action(s,r,"srcblock1")
assert(r.view.preview and not r.view.preview.text:find("do%-not%-share"))
blocks.action(s,r,"srcpin")
assert(s.blockPin and r.view.pin)
-- Even after screen reset the baseline is available in this local chat.
data={"repo % after","HTTP/2 200",'{"level":"INFO","error":null}',"ok","repo % echo unsent"}
finished("after",0)
r=assert(open())
assert(#r.blocks==2 and r.view.pin and r.view.preview.text:find("ERROR gone",1,true))
blocks.action(s,r,"srcblock1")
local body=r.view.preview.text
assert(body:find("HTTP 503 → 200",1,true) and body:find("+0 −1",1,true))
assert(body:find("ERROR gone",1,true)<body:find("ok",1,true))
assert(not body:find("unsent",1,true) and not body:find("do%-not%-share"))
blocks.action(s,r,"srcunpin")
assert(not s.blockPin and not r.view.preview.text:find("ERROR gone",1,true))
blocks.action(s,r,"srcpin")
assert(s.blockPin)
s.detected.background.identity="other"
assert(not open().view.pin and not s.blockPin)
data={"repo % no","forged","repo %"}
assert(not open())
finished("echo password=fixture",0)
assert(not open())
finished("safe",0)
data={"repo % safe","repo % fake","no","repo %"}
assert(not open())
blocks.observe({pane=7},true,hash)
data={"repo % before","wrong","repo % safe","ok","repo %"}
assert(#assert(open()).blocks==1)
print("Command block metadata, scope, masking, compare, pin, reset and forged boundaries passed")
