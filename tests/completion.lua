dofile("tests/catalog.lua")
local completion=dofile("completion.luau")
local sent={}
local s={phase="idle",modeTicket="A",serial=0,attachRev=12,cx={render=function()end}}
local function deliver(_,data) sent[#sent+1]=data end
local function units(text)
    local n=0
    for _,cp in utf8.codes(text) do n=n+(cp>65535 and 2 or 1) end
    return n
end
local function draft(text)
    s.draft,s.cursor=text,units(text)
    completion.changed(s,deliver,units)
    return s.completion
end
local function key(k) return completion.key(s,{name=k},deliver,units) end
local function click(rev,index)
    return completion.click(s,{ev="action",act="complete",value=rev..":"..index},deliver,units)
end
for _,value in ipairs({"user@example.com","vite@5","pkg@1.2.3","! /watch","/file /Users/path@3","/ssh foo@remote","hello!"}) do
    assert(not draft(value))
end
assert(#sent==0)
s.privacy={off=true}
assert(not draft("查看@") and #sent==0)
s.privacy=nil
local menu=draft("🌐比较@")
assert(menu.kind=="@" and #sent==1 and not sent[1].text and not sent[1].draft)
local key1=sent[1].id
completion.receive(s,{id=key1,kind="@",labels={{id="2",label="@2 · Api"},{id="4",label="@4 · Nginx"}}})
local rev=s.completionRev
assert(#menu.list==2)
menu=draft("🌐比较@ng")
assert(#menu.list==1 and #sent==1)
assert(click(rev,1) and s.draft=="🌐比较@ng")
assert(key("tab") and s.draft=="🌐比较@4 " and s.cursor==units(s.draft))
menu=draft("/")
assert(menu.kind=="/" and menu.list[1].text=="/watch")
local count=#menu.list
completion.receive(s,{id=key1,kind="@",labels={}})
assert(#menu.list==count)
assert(key("down") and key("enter") and s.draft=="/scroll")
assert(draft("/权限").list[1].panel=="permissions")
assert(key("escape") and s.draft=="/权限")
local p=draft("/数据库")
completion.receive(s,{id=p.id,kind="/",labels={{index=2,title="数据库诊断",version="a2"}}})
assert(#p.list==1 and key("tab"))
local op=sent[#sent]
assert(op.op=="preview_template" and op.index==2 and op.version=="a2" and op.ticket=="A")
s.switching=false
draft("/权限")
local stale=s.completionRev
s.modeTicket="B"
assert(click(stale,1) and not s.perms)
assert(not key("tab"))
s.phase="working"
assert(not draft("/") and not draft("@"))
print("Draft completion privacy, UTF-16 caret, stale click, menu actions and template previews passed")
