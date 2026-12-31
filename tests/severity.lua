-- One parser for raw logs, scrollback, numbered evidence and watch samples.
dofile("tests/catalog.lua")
for _,mod in ipairs({"target","detect","remote","panes","watchgroups"}) do
    package.loaded["./"..mod]=dofile(mod..".luau")
end
package.loaded.tern={}
local src=dofile("sources.luau")
local G=package.loaded["./watchgroups"]
local t=package.loaded["./i18n"]
local s={source={pane=1,kind="terminal"},modeTicket="A",chat=2,routeEpoch=1}
local rows
local cx={session={},toast=function() end}
function cx.session:focused() return 2 end
function cx.session:pane() return {kind="terminal",program="zsh"} end
function cx.session:read() return {lines=rows} end
for _,prefix in ipairs({"", "2026-12-30T10:00:00.100Z ", "[12:00:00] ", "2026-12-30T10:00:00+08:00 "}) do
    for _,bad in ipairs({true,false}) do
        local line=prefix..(bad and '{"level":"ERROR","message":"Database timeout"}'
            or '{"level":"INFO","error":null,"status":200}')
        rows={line}
        local level=bad and 1 or 3
        assert(G.level(line)==level)
        local stats=G.build({first=1,total=1},function() return line end,t)
        assert(stats.levels[level]==1)
        assert(src.request(s,cx,"/scroll errors",false))
        assert((s.sourceReview~=nil)==bad)
        src.action(s,cx,"srccancel")
        assert((src.evidence({line}).clues~=nil)==bad)
        assert((src.evidence({"45  "..line}).clues~=nil)==bad)
    end
end
print("Shared classification of timestamped JSON, history and clues passed")
