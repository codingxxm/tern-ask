-- Offline evidence preview tests. Read-only mocks have no command API.
dofile("tests/catalog.lua")
package.loaded["./target"] = dofile("target.luau")
package.loaded["./detect"] = dofile("detect.luau")
package.loaded["./remote"] = dofile("remote.luau")
package.loaded["./panes"] = dofile("panes.luau")
package.loaded["./watchgroups"] = dofile("watchgroups.luau")
package.loaded.tern = {}
local src = dofile("sources.luau")
local s = {source={pane=10,kind="terminal"}, modeTicket="A", chat=11, routeEpoch=1}
local p = {kind="terminal",program="zsh",running={line="ssh fixture",ms=90}}
local rows = {"out-of-scope","laptop % ssh fixture","[ops@node logs]$ tail -f test",
    "diagnostic-context","ERROR E105","password=redacted","Caused by: Timeout","  at example.Main.run()"}
for i=1,128 do table.insert(rows,"test-record-"..i) end
local reads = 0
local cx={session={}, toast=function(_,level) assert(level=="warning") end}
function cx.session:focused() return 11 end
function cx.session:pane(id) assert(id==10);return p end
function cx.session:read(id,opts)
    assert(id==10 and opts.scrollback and opts.lines==2000 and opts.max_chars==64000)
    reads=reads+1
    return {lines=rows}
end
local function preview() return assert(s.sourceReview.view.preview).text end
local function has(term) return preview():find(term,1,true) ~= nil end
assert(not src.request(s,cx,"normal",false) and reads==0)
assert(src.request(s,cx,"/scroll",false) and reads==1)
assert(not s.attachment and has("test-record-128") and not has("E105"))
assert(src.request(s,cx,"not confirmed",false) and s.sourceReview.view.draft=="not confirmed")
src.action(s,cx,"srcolder")
assert(has("E105") and not has("out-of-scope") and not has("redacted"))
src.action(s,cx,"srcnewer")
assert(has("test-record-128") and reads==1)
src.action(s,cx,"srcerrors")
assert(has("E105") and has("diagnostic-context") and has("example.Main") and not has("redacted"))
src.action(s,cx,"srccancel")
assert(not s.sourceReview and not s.attachment)
assert(src.request(s,cx,"/scroll find TEST-record-32",false))
assert(has("test-record-32") and not has("test-record-128"))
local original=rows[40]
rows[40]="test-record-32-NEW"
src.action(s,cx,"srcscroll")
assert(has("test-record-32-NEW") and not has("test-record-128"))
local originalRows=rows
rows={"all matches gone"}
src.action(s,cx,"srcscroll")
assert(s.sourceReview.view.empty and not s.sourceReview.view.preview)
rows=originalRows
rows[40]=original
src.action(s,cx,"srcscroll")
assert(has("test-record-32") and not has("test-record-128"))
assert(src.request(s,cx,"/scroll 2-5",false))
assert(has("E105") and not has("example.Main"))
local expected = preview()
src.action(s,cx,"srcconfirm")
assert(not s.sourceReview and src.restricted(s.attachment) and s.attachment.text==expected)
assert(not src.request(s,cx,"inspect",false,s.attachRev))
p.running.ms=1
assert(src.request(s,cx,"inspect",false,s.attachRev) and s.attachment.kind=="none")
s.screenOff=true
local prior=reads
assert(src.request(s,cx,"/scroll errors",false) and reads==prior)
s.screenOff=false
assert(src.request(s,cx,"/scroll errors",true) and reads==prior)
assert(src.request(s,cx,"/scroll nope",false) and not s.sourceReview)
assert(src.request(s,cx,"/scroll 7-2",false) and not s.sourceReview)
assert(src.request(s,cx,"/scroll find not-found",false) and not s.sourceReview)
rows={"old-user@node1:/tmp$ echo excluded","sensitive-old-output","ops@node2:~$ uptime","new-only"}
assert(src.request(s,cx,"/scroll 200",false))
assert(has("new-only") and not has("sensitive-old-output"))
rows={"old-user@node1:/tmp$ echo excluded","sensitive-old-output","ops@node2:~$ unfinished"}
assert(src.request(s,cx,"/scroll",false) and not s.sourceReview)
rows={"laptop % ssh bastion","JumpServer welcome","SSH资源(2)","1. internal-a","Opt> 1","alice@node:/tmp$ pwd","current"}
assert(src.request(s,cx,"/scroll",false) and has("current") and not has("internal-a"))
s.routeEpoch=2
src.action(s,cx,"srcconfirm")
assert(not s.sourceReview and s.attachment.kind=="none")
rows={}
for i=1,2000 do rows[i]="INFO request-id-"..i end
rows[1967]="ERROR Database timeout DB742"
assert(src.request(s,cx,"/scroll errors",false) and has("DB742"))
local snapshotReads=reads
for i=2001,2020 do table.remove(rows,1);table.insert(rows,"INFO request-id-"..i) end
assert(src.request(s,cx,"/scroll 1967-1967",false) and has("DB742") and reads==snapshotReads)
src.action(s,cx,"srcscroll")
assert(reads==snapshotReads+1 and has("1967  INFO request-id-1987"))
src.action(s,cx,"srccancel")
s.attachment=nil
rows={}
for i=1,800 do rows[i]=i%20==1 and ("ERROR Database "..i) or ("INFO row "..i) end
assert(src.request(s,cx,"最开始的报错是什么？",false))
assert(has("ERROR Database 1\n") and not has("INFO row 10\n"))
src.action(s,cx,"srcnewer")
assert(not has("INFO row 170\n") and has("ERROR Database"))
src.action(s,cx,"srclatest")
assert(has("ERROR Database 781") and not has("INFO row 790"))
src.action(s,cx,"srcolder")
assert(has("ERROR Database") and not has("INFO row 590\n"))
src.action(s,cx,"srcearliest")
assert(has("ERROR Database 1\n"))
src.action(s,cx,"srcscroll")
assert(has("ERROR Database 1\n") and not has("INFO row 10\n"))
src.action(s,cx,"srccancel")
print("Scrollback opt-in, local pagination, redaction, exceptions, literal search, range and stale review checks passed")
-- Cross-terminal evidence is never implicit. Enumerating labels does not read outputs.
local panes = package.loaded["./panes"]
local terminals = {
    {pane=10,tab=20,kind="terminal",program="zsh",running={line="ssh node-A",ms=100}},
    {pane=12,tab=21,kind="agent",program="ssh",title="secret-title",running={line="ssh node-B",ms=120}},
    {pane=13,tab=22,kind="terminal",program="zsh"},
    {pane=14,tab=22,kind="plugin",program="native"},
    {pane=15,tab=23,kind="terminal",program="zsh",parked=true},
    {pane=16,tab=24,kind="terminal",program="zsh",exited=0},
}
local tabs={{id=20,name="A"},{id=21,name="日志"},{id=22,name="token=secret"}}
local output={[10]={"instance-A","password=hidden-A"},[12]={"ops@old:/tmp$ pwd","other-host-output","ops@cur:/tmp$ echo hi","instance-B","password=hidden-B"}}
function cx.session:tabs() return tabs end
function cx.session:panes() return terminals end
function cx.session:pane(id)
    for _,pane in ipairs(terminals) do if pane.pane==id then return pane end end
end
function cx.session:read(id,opts)
    assert((id==10 or id==12) and not opts.scrollback and opts.lines==60 and opts.max_chars==8000)
    reads=reads+1
    return {lines=output[id]}
end
s.attachment=nil
s.mode="ssh"
s.target="node-A"
local before=reads
local labels=src.paneLabels(s,cx)
assert(reads==before and #labels==3 and labels[1].id=="10")
assert(not labels[1].line and not labels[2].label:find("secret%-title"))
assert(not panes.mentions("user@host") and not src.request(s,cx,"normal",false))
assert(table.concat(panes.mentions("对比@10和@12"),",")=="10,12")
assert(table.concat(panes.mentions("Check @192.0.2.1 and @app-01."),",")=="192.0.2.1,app-01")
assert(not src.request(s,cx,"view @A",true) and not s.sourceReview)
s.screenOff=true
assert(src.request(s,cx,"/panes",false) and not s.sourceReview)
s.screenOff=false
local q="Compare @A and @日志"
assert(src.request(s,cx,q,false) and reads==before)
local view=s.sourceReview.view
assert(view.selected==2 and #view.choices==3 and view.draft==q)
assert(not view.choices[2].label:find("secret") and not view.choices[3].label:find("token"))
src.action(s,cx,"srcpick1")
assert(s.sourceReview.view.selected==1)
src.action(s,cx,"srcpick1")
assert(s.sourceReview.view.selected==2 and reads==before)
src.action(s,cx,"srcread")
assert(reads==before+2 and has("instance-A") and has("instance-B") and not has("hidden-"))
assert(has("[@10") and has("[@12") and not has("other-host-output"))
assert(not s.attachment and src.request(s,cx,"ask before confirming",false))
src.action(s,cx,"srcconfirm")
assert(not s.sourceReview and s.attachment.kind=="panes" and src.restricted(s.attachment))
assert(not src.request(s,cx,q,false,s.attachRev) and s.mode=="ssh" and s.target=="node-A")
assert(not src.changed(s,13) and src.changed(s,12) and s.attachment.kind=="none")
assert(src.request(s,cx,"/panes @10 @12",false))
src.action(s,cx,"srcread")
terminals[2].running.line="ssh different-host"
src.action(s,cx,"srcconfirm")
assert(not s.sourceReview and s.attachment.kind=="none")
assert(src.request(s,cx,"/panes @10 @12",false))
src.action(s,cx,"srcread")
src.action(s,cx,"srcconfirm")
terminals[2].exited=0
assert(src.request(s,cx,"inspect",false,s.attachRev) and s.attachment.kind=="none")
-- 6 snapshot reads plus 8 checks of live login identity for selected
-- panes. No extra snapshots from the tab list, chooser, or unused panes.
assert(reads==before+14 and s.mode=="ssh" and s.target=="node-A")
terminals[2].exited=nil
tabs[1].name="Apollo"
tabs[2].name="Nginx"
local joined="对比@Apollo和@Nginx的日志"
assert(not src.request(s,cx,"分析 @Override 是什么意思",false))
assert(src.request(s,cx,joined,false) and s.sourceReview.view.selected==2)
src.action(s,cx,"srcread")
src.action(s,cx,"srcconfirm")
assert(s.attachment.tags[1].label=="Apollo" and s.attachment.tags[2].label=="Nginx")
assert(not src.request(s,cx,joined,false,s.attachRev))
src.action(s,cx,"srcdrop10")
assert(#s.attachment.tags==1 and not s.attachment.text:find("instance-A"))
-- An old assertion allowed the original question through with only
-- Nginx attached. Require a new review for both name and ID references.
local priorReads=reads
assert(src.request(s,cx,joined,false,s.attachRev) and s.sourceReview.view.draft==joined)
assert(reads==priorReads and s.sourceReview.view.selected==2)
src.action(s,cx,"srccancel")
assert(src.request(s,cx,"只看@10的输出",false,s.attachRev) and s.sourceReview.view.selected==1)
assert(reads==priorReads)
src.action(s,cx,"srccancel")
tabs[1].name="renamed"
assert(src.request(s,cx,"只看@Apollo的输出",false,s.attachRev) and s.sourceReview.view.selected==0)
tabs[1].name="Apollo"
src.action(s,cx,"srccancel")
assert(not src.request(s,cx,"仅分析@Nginx",false,s.attachRev))
output[12]={"ops@another:/tmp$ date","other"}
assert(src.request(s,cx,"仅分析@Nginx",false,s.attachRev) and s.attachment.kind=="none")
tabs[2].name="Apollo"
assert(src.request(s,cx,"对比@Apollo的日志",false) and s.sourceReview.view.selected==0)
src.action(s,cx,"srcpick2")
src.action(s,cx,"srcread")
src.action(s,cx,"srcconfirm")
assert(not src.request(s,cx,"对比@Apollo的日志",false,s.attachRev))
src.action(s,cx,"srcdrop12")
assert(s.attachment.kind=="none" and not s.sourceProof)
assert(src.request(s,cx,"/panes @10 @12",false))
src.action(s,cx,"srcread")
src.action(s,cx,"srcconfirm")
src.action(s,cx,"srcdrop10")
assert(src.request(s,cx,"看@Apollo的日志",false,s.attachRev) and s.sourceReview.view.selected==0)
src.action(s,cx,"srccancel")
assert(not src.request(s,cx,"看@12的日志",false,s.attachRev))
print("Multi-pane explicit selection, @alias and @ID, preview, redaction, read-only and stale pane checks passed")

-- Shared traces must span two explicitly selected pane bodies. A repeated
-- trace in one pane or a forged [@id] label never creates another origin.
local rows2={"[@10]","ERROR traceId=req-1234","traceId=req-1234","[@12] trace_id=forged-22",
    "trace_id=forged-22","","[@12]","INFO ready",'{"traceId":"req-1234"}'}
local e=src.evidence(rows2,{{id="10",first=2,last=5},{id="12",first=8,last=9}})
assert(e.lineCount==9 and e.clues[1]==2 and #e.traces==1 and e.traces[1].id=="req-1234")
assert(table.concat(e.traces[1].lines,",")=="2,9")
assert(not src.evidence(rows2,nil).traces)
assert(not src.evidence(rows2,{{id="10",first=2,last=9}}).traces)
print("Cross-pane trace matching uses only selected frozen rows")
