-- Offline transport tests. Only process doubles are used, even for Windows.
local marker, script = "ternask_1234ab", "echo '项目 42'\necho done"
local tag = marker .. ":READY"
local tern = {runtime = {}, process = {}, base64 = {}}
local saved, timer, kill, calls
function tern.getenv(k) assert(k == "SystemRoot"); return "D:\\Windows" end
function tern.base64.encode(value) assert(value == script); return "encoded" end
function tern.timer(ms, cb)
    assert(ms == 30000)
    timer = {callback = cb, cancel = function(self) self.off = true end}
    return timer
end
function tern.process.spawn(argv, opts)
    assert(opts.split == "lines")
    local cli = table.concat(argv, " ")
    assert(cli:find(tag, 1, true) and not cli:find("项目", 1, true))
    saved = {pid = 217, argv = argv, opts = opts, writes = {}}
    function saved:close_stdin() self.closed = true end
    function saved:kill() self.killed = true end
    function saved:write(value)
        assert(not self.closed and not self.killed and not self.reject)
        table.insert(self.writes, value)
    end
    return saved
end
function tern.process.run(argv, opts, callback)
    assert(tern.runtime.os == "windows")
    assert(argv[1] == "D:\\Windows\\System32\\taskkill.exe")
    assert(argv[2] == "/PID" and argv[3] == tostring(saved.pid))
    assert(argv[#argv-1] == "/T" and argv[#argv] == "/F")
    assert(opts.timeout_ms > 0)
    kill = callback
end
package.loaded.tern = tern
package.loaded["./i18n"] = function(k) return k end
local remote = dofile("remote.luau")
package.loaded["./remote"] = remote
local job = dofile("localjob.luau")

local function start(platform)
    saved, timer, kill = nil, nil, nil
    tern.runtime.os = platform
    calls = {valid = true, updates = 0}
    local cwd = platform == "windows" and "C:\\work folder" or "/work folder"
    local j = job.start(cwd, script, marker, {
        valid = function() return calls.valid end,
        started = function() assert(not calls.started); calls.started = true end,
        output = function(s) calls.updates = calls.updates+1; calls.text = s end,
        done = function(s, code) assert(not calls.code and not calls.error); calls.code, calls.text = code, s end,
        error = function(msg) assert(not calls.error and not calls.code); calls.error = msg end,
    })
    assert(saved.opts.cwd == cwd and #saved.writes == 0)
    assert(not j:interrupt() and not calls.started)
    saved.opts.stdout("ternask_9999:READY")
    saved.opts.stderr(tag)
    assert(#saved.writes == 0 and not calls.started)
    return j
end
local function ready()
    saved.opts.stdout(tag)
    assert(timer.off and calls.started and #saved.writes == 1)
    timer.callback()
    assert(not calls.error)
end
for _, platform in ipairs({"macos", "linux", "windows"}) do
    local j = start(platform)
    if platform == "windows" then
        assert(saved.argv[1]:match("powershell%.exe$") and saved.argv[3] == "-NoProfile")
        assert(saved.argv[4] == "-NonInteractive" and saved.argv[6]:find("UTF8.GetString",1,true))
    else
        assert(saved.argv[1] == "/usr/bin/script")
        assert(saved.argv[2] == (platform == "macos" and "-q" or "-qefc"))
        assert(saved.opts.env.SHELL == "/bin/sh")
    end
    ready()
    assert(saved.writes[1] == (platform == "windows" and "encoded\n" or remote.payload(script)))
    assert((saved.closed == true) == (platform == "windows"))
    saved.opts.stdout("hello")
    saved.opts.stderr("api_key=private")
    assert(calls.text == "hello\nhidden")
    for i=1,300 do saved.opts.stdout("more-" .. i) end
    assert(calls.updates == 302 and calls.text:find("omitted_lines", 1, true))
    assert(calls.text:match("^hello\nhidden\n") and calls.text:match("more%-300$"))
    saved.opts.exit({status=255})
    assert(calls.code == 255 and not calls.error and not j:interrupt())

    j = start(platform)
    calls.valid = false
    saved.opts.stdout(tag)
    assert(saved.killed and #saved.writes == 0 and calls.error == "local_changed")
    saved.opts.exit({status=-1})
    j = start(platform)
    j:detach()
    saved.opts.stdout(tag)
    assert(saved.killed and #saved.writes == 0 and not calls.error)
    start(platform)
    timer.callback()
    assert(saved.killed and calls.error == "local_timeout" and #saved.writes == 0)
    start(platform)
    saved.opts.exit({status=1})
    assert(calls.error == "local_start" and #saved.writes == 0)
    start(platform)
    saved.reject = true
    saved.opts.stdout(tag)
    assert(calls.error == "local_write" and saved.killed and not calls.started)
    start(platform)
    ready()
    saved.opts.exit({status=-1})
    assert(calls.error == "local_lost")
    j = start(platform)
    ready()
    j:detach()
    saved.opts.stdout("late")
    saved.opts.exit({status=0})
    assert(not saved.killed and not calls.code and calls.updates == 0 and not j:interrupt())

    j = start(platform)
    ready()
    assert(j:interrupt() and not j:interrupt())
    if platform == "windows" then
        assert(kill and #saved.writes == 1)
        saved.opts.exit({status=1})
        assert(not calls.code)
        kill({status=0})
    else
        assert(not kill and saved.writes[2] == "\3")
        saved.opts.exit({status=130})
    end
    assert(calls.code == 130)
end
local j = start("windows")
ready()
assert(j:interrupt())
kill({status=1})
saved.opts.exit({status=42})
assert(calls.code == 42)
saved = nil
assert(not pcall(job.start, "relative", script, marker, {}))
assert(not pcall(job.start, "C:\\tmp", script, "unsafe'", {}))
assert(not saved)
print("Local process isolation, stream, approval boundary and interrupt tests passed")
