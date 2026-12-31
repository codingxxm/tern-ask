-- Unit tests for foreground terminal execution, marker isolation, chunking,
-- output redaction/truncation, and pre-checked Ctrl+C interruption.
dofile("tests/catalog.lua")
local remote = dofile("remote.luau")

local timers = {}
local mockTern = {
    timer = function(ms, fn)
        local handle = {ms = ms, fn = fn, cancelled = false}
        function handle:cancel() self.cancelled = true end
        table.insert(timers, handle)
        return handle
    end,
}
local env = setmetatable({require = function(name)
    if name == "tern" then return mockTern end
    if name == "./remote" then return remote end
    if name == "./i18n" then return package.loaded["./i18n"] end
    error("unexpected require: " .. name)
end}, {__index = _G})
local terminaljob = assert(loadfile("terminaljob.luau", "t", env))()

local count = 0
local function check(ok, label)
    assert(ok, label)
    count = count + 1
end

local marker = "ternask_0123456789abcdef"

-- 1. Marker splitting prevents echoed commands from matching BEGIN or END.
local shortPlan = terminaljob.buildCommand("printf 'hi\\n'\nexit 7", marker)
check(not shortPlan.chunked, "short command uses single-line launch")
check(shortPlan.launch:sub(-1) == "\r", "launch ends with CR")
check(not shortPlan.launch:find(marker, 1, true), "full marker never appears verbatim in launch line")
check(shortPlan.m1 .. shortPlan.m2 == marker, "marker halves reconstruct exact marker")
check(shortPlan.launch:find(shortPlan.m1, 1, true) ~= nil, "m1 present in launch line")
check(shortPlan.launch:find(shortPlan.m1, 1, true) < 250, "m1 appears near start for OSC 133 matching")

-- 2. Long script (> 880 bytes wrapped) switches to chunked READY handshake with <= 400B chunks.
local longScript = "printf start\n#" .. string.rep("中", 350) .. "\nprintf end\n"
local longPlan = terminaljob.buildCommand(longScript, marker)
check(longPlan.chunked, "long script uses chunked mode")
check(#longPlan.launch < 500, "loader line stays compact")
check(not longPlan.launch:find(marker, 1, true), "full marker never appears in loader")
check(not longPlan.launch:find(longPlan.eof:sub(1, -2), 1, true), "full EOF sentinel never appears in loader")
local reassembled = table.concat(longPlan.chunks, "")
check(reassembled == remote.payload(longScript):sub(1, -2), "chunks reassemble exact encoded payload")
for idx, chunk in ipairs(longPlan.chunks) do
    check(#chunk <= 400, "chunk " .. idx .. " within 400 byte limit")
    check(utf8.len(chunk) ~= nil, "chunk " .. idx .. " is valid UTF-8")
end

-- 3. Real POSIX sh execution test for both single-line and chunked scripts.
local function runSh(cmdLine)
    local p = assert(io.popen("env -i PATH=/usr/bin:/bin /bin/sh -c " .. "'" .. cmdLine:gsub("'", "'\\''") .. "'"))
    local out = p:read("a")
    p:close()
    return out
end
local execOut = runSh(shortPlan.launch:sub(1, -2))
local execLines = {}
for line in (execOut .. "\n"):gmatch("(.-)\n") do table.insert(execLines, line) end
local parsedExec = terminaljob.parseLines(execLines, marker)
check(parsedExec.beginIndex ~= nil and parsedExec.endIndex ~= nil, "real sh emits BEGIN and END")
check(parsedExec.exitCode == 7, "real sh preserves non-zero exit code 7")
check(table.concat(parsedExec.outputLines, "\n"):find("hi", 1, true) ~= nil, "real sh captured stdout")

-- 4. parseLines handles wrapped markers across narrow terminal columns and scrolled BEGIN.
local wrapped = {
    "$ sh -c '...' -- 'ternask_0123' '456789abcdef' 'echo ok'",
    "ternask_012345",
    "6789abcdef:B",
    "hello line 1",
    "hello line 2",
    "ternask_01234567",
    "89abcdef:E:42",
    "user@host:~$",
}
local pw = terminaljob.parseLines(wrapped, marker)
check(pw.beginIndex == 2 and pw.endIndex == 6 and pw.exitCode == 42, "soft-wrapped BEGIN and END parsed")
check(#pw.outputLines == 2 and pw.outputLines[1] == "hello line 1" and pw.outputLines[2] == "hello line 2",
    "output sliced strictly between wrapped BEGIN and END")

local scrolled = {"tail line 1", "tail line 2", marker .. ":E:0", "$"}
local ps = terminaljob.parseLines(scrolled, marker)
check(ps.beginIndex == nil and ps.endIndex == 3 and ps.exitCode == 0, "END detected even if BEGIN scrolled away")

-- 5. Full job lifecycle: streaming, redaction, truncation, safe Ctrl+C, already-finished guard, detach, timeout.
local function makeCx(initialLines)
    local state = {lines = initialLines or {}, writes = {}}
    local cx = {session = {}}
    function cx:run(pane, text)
        check(pane == 77, "writes only to bound pane")
        table.insert(state.writes, text)
    end
    function cx.session:read(pane, opts)
        check(pane == 77 and opts.scrollback == true, "reads scrollback of bound pane")
        return {lines = state.lines}
    end
    return cx, state
end

local function lastTimer(ms)
    for i = #timers, 1, -1 do
        if timers[i].ms == ms and not timers[i].cancelled then return timers[i] end
    end
end

-- 5a. Streaming + secret redaction + safe interrupt while running.
timers = {}
local cx, st = makeCx({"user@host:~$"})
local evs = {started = 0, outputs = {}, done = nil, err = nil}
local valid = true
local handlers = {
    valid = function() return valid end,
    started = function() evs.started = evs.started + 1 end,
    output = function(txt) table.insert(evs.outputs, txt) end,
    done = function(txt, code) evs.done = {txt = txt, code = code} end,
    error = function(msg) evs.err = msg end,
}
local job = terminaljob.start(77, "sleep 30", marker, handlers, cx)
check(#st.writes == 1, "launch line written once")
check(job:interrupt(cx) == false, "cannot interrupt before BEGIN observed")
check(#st.writes == 1, "no Ctrl+C sent before BEGIN")

st.lines = {
    "user@host:~$ " .. st.writes[1]:sub(1, -2),
    marker .. ":B",
    "step 1",
    "Authorization: Bearer secret-token-xyz",
}
lastTimer(150).fn(cx)
check(evs.started == 1, "started fires once on BEGIN")
check(#evs.outputs == 1 and evs.outputs[1] == "step 1\n[已隐藏]", "live output streams and redacts secrets")

-- Interrupt while still running (no END marker on screen): sends Ctrl+C once.
check(job:interrupt(cx) == true, "interrupt succeeds while running")
check(#st.writes == 2 and st.writes[2] == "\3", "Ctrl+C sent to pane")
check(job:interrupt(cx) == false, "duplicate interrupt ignored")
check(#st.writes == 2, "no second Ctrl+C sent")

-- Shell trap emits END:130 after Ctrl+C.
table.insert(st.lines, "^C")
table.insert(st.lines, marker .. ":E:130")
lastTimer(150).fn(cx)
check(evs.done and evs.done.code == 130, "exit 130 reported after interrupt")

-- 5b. Pre-interrupt safety: if END ALREADY appeared before user clicks Interrupt, NEVER send Ctrl+C!
timers = {}
cx, st = makeCx({"user@host:~$"})
evs = {started = 0, outputs = {}, done = nil, err = nil}
job = terminaljob.start(77, "echo fast", marker, handlers, cx)
st.lines = {marker .. ":B", "fast output"}
lastTimer(150).fn(cx)
check(evs.started == 1 and #st.writes == 1, "command started")
-- Command completes right before interrupt click arrives.
table.insert(st.lines, marker .. ":E:0")
local intRes = job:interrupt(cx)
check(intRes == "finished", "interrupt detects already-finished command")
check(#st.writes == 1, "NEVER sends Ctrl+C when command already finished")
check(evs.done and evs.done.code == 0 and evs.done.txt == "fast output", "completes cleanly with exit 0")

-- 5c. Chunked long script waits for READY before sending chunks.
timers = {}
cx, st = makeCx({"user@host:~$"})
evs = {started = 0, outputs = {}, done = nil, err = nil}
job = terminaljob.start(77, longScript, marker, handlers, cx)
check(#st.writes == 1, "only loader written initially")
lastTimer(150).fn(cx)
check(#st.writes == 1, "chunks wait until READY marker appears")
st.lines = {marker .. ":R"}
lastTimer(150).fn(cx)
check(#st.writes == 1 + #longPlan.chunks + 1, "chunks and EOF written after READY")
st.lines = {marker .. ":R", marker .. ":B", "start", "end", marker .. ":E:0"}
lastTimer(150).fn(cx)
check(evs.done and evs.done.code == 0 and evs.done.txt == "start\nend", "chunked job finishes cleanly")

-- A user leaving the chat before READY must never receive delayed PTY writes.
timers = {}
cx, st = makeCx({})
evs = {started = 0, outputs = {}, done = nil, err = nil}
handlers.canWrite = function() return false end
job = terminaljob.start(77, longScript, marker, handlers, cx)
st.lines = {marker .. ":R"}
lastTimer(150).fn(cx)
check(#st.writes == 1 and evs.err ~= nil, "unfocused chat never adds delayed chunks to a terminal")
handlers.canWrite = nil

-- 5d. Detach stops polling without sending Ctrl+C.
timers = {}
cx, st = makeCx({marker .. ":B", "working"})
evs = {started = 0, outputs = {}, done = nil, err = nil}
job = terminaljob.start(77, "sleep 60", marker, handlers, cx)
lastTimer(150).fn(cx)
job:detach()
check(#st.writes == 1, "detach never sends Ctrl+C")
check(job:interrupt(cx) == false, "detached job cannot interrupt")

-- A delayed loader never sends the script. A submitted command, however,
-- stays under read-only observation when a flood evicts its BEGIN.
timers = {}
cx, st = makeCx({})
for i=1,600 do st.lines[i]="burst "..i end
evs = {started = 0, outputs = {}}
handlers.uncertain = function(msg) evs.uncertain=msg end
job=terminaljob.start(77,"seq 1 1000",marker,handlers,cx)
lastTimer(150).fn(cx)
lastTimer(15000).fn(cx)
check(evs.uncertain and not evs.err and not evs.done and #evs.outputs==0,"no fabricated failure or output")
check(not job:interrupt(cx) and #st.writes==1,"uncertain startup stays read-only")
st.lines={"last output",marker..":E:0"}
lastTimer(150).fn(cx)
check(evs.done and evs.done.code==0 and evs.done.txt:find("last output",1,true) and #st.writes==1,"late END completes")
handlers.uncertain=nil
-- The loader timed out before it could safely receive the script.
timers = {}
cx, st = makeCx({"Opt> "})
evs = {started = 0, outputs = {}, done = nil, err = nil}
job = terminaljob.start(77, longScript, marker, handlers, cx)
lastTimer(15000).fn(cx)
check(evs.err and evs.err:find("空闲 Shell", 1, true) ~= nil, "startup timeout reports clear guidance")

-- 5f. Preserve the captured head but keep tracking live and final errors.
timers = {}
cx, st = makeCx({})
evs = {started = 0, outputs = {}, done = nil, err = nil}
job = terminaljob.start(77, "seq 1 300", marker, handlers, cx)
local big = {marker .. ":B"}
for i = 1, 250 do table.insert(big, "row-" .. i) end
st.lines = big
lastTimer(150).fn(cx)
check(evs.outputs[1]:find("[已省略 71 行]", 1, true) and evs.outputs[1]:match("row%-250$"),
    "omission count and tail while BEGIN remains")
table.insert(big, "row-251")
lastTimer(150).fn(cx)
check(evs.outputs[2]:find("[已省略 72 行]", 1, true) and evs.outputs[2]:match("row%-251$"),
    "head and tail updated without double-counting previous polls")
table.insert(big, "-----BEGIN PRIVATE KEY-----")
lastTimer(150).fn(cx)
-- Terminal's BEGIN and the start of the PEM both scroll offscreen.
st.lines = {"piece of key", "more key material"}
lastTimer(150).fn(cx)
check(not evs.outputs[4]:find("key", 1, true), "partial key stays hidden after scrolling")
st.lines = {"more key material", "-----END PRIVATE KEY-----", "late error"}
lastTimer(150).fn(cx)
check(evs.outputs[5]:match("late error$") and not evs.outputs[5]:find("key", 1, true),
    "updates still arrive while BEGIN is out of scrollback")
st.lines = {"more key material", "-----END PRIVATE KEY-----", "final error", marker .. ":E:7", "prompt"}
lastTimer(150).fn(cx)
check(evs.done and evs.done.code == 7 and evs.done.txt:match("^row%-1\n")
    and evs.done.txt:find("[输出已截断]", 1, true) and evs.done.txt:match("final error$")
    and not evs.done.txt:find("key", 1, true), "capture final error and omit prompt after END")

-- 5g. Entire command completed between polls. Do not invent a head or a
-- missing-line count for the data no longer retained in terminal scrollback.
timers = {}
cx, st = makeCx({})
evs = {started = 0, outputs = {}, done = nil, err = nil}
job = terminaljob.start(77, "seq 1 2000", marker, handlers, cx)
st.lines = {"private fragment", "-----END PRIVATE KEY-----", "all done", marker .. ":E:0"}
lastTimer(150).fn(cx)
check(evs.done and evs.done.txt == "[输出已截断]\n[已隐藏]\n[已隐藏]\nall done",
    "no unsanitized key or fabricated count when BEGIN never seen")

print(count .. " terminaljob checks passed")
