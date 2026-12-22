-- The caller owns approval. A fresh local process gets only the approved
-- script, on stdin, after a final check that its source pane is still valid.
local tern = require("tern")
local remote = require("./remote")
local t = require("./i18n")
local M = {}

local function windowsSystem()
    local root = tern.getenv("SystemRoot") or "C:\\Windows"
    return root .. "\\System32\\"
end

local function launch(platform, cwd, script, marker)
    assert(type(cwd) == "string" and not cwd:find("%c"))
    if platform == "windows" then
        assert(cwd:match("^%a:[/\\]") or cwd:match("^\\\\[^\\]+\\[^\\]+"))
        assert(marker:match("^ternask_[0-9a-f]+$"))
        -- Windows PowerShell reads the ASCII envelope from a pipe. Decode the
        -- script explicitly so the active Windows code page cannot change it.
        local boot = [=[
$OutputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::WriteLine('@TAG@:READY')
$line = [Console]::ReadLine()
if (!$line) { exit 125 }
$source = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($line))
$global:LASTEXITCODE = 0
& ([ScriptBlock]::Create($source))
$ok = $?
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
if (!$ok) { exit 1 }
]=]
        local exe = windowsSystem() .. "WindowsPowerShell\\v1.0\\powershell.exe"
        return {exe, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", (boot:gsub("@TAG@", marker))},
            tern.base64.encode(assert(remote.prepare(script))) .. "\n"
    end
    assert(cwd:sub(1,1) == "/")
    -- script(1) allocates a private PTY even when Tern connects it to pipes.
    -- The BSD and util-linux implementations accept different argv layouts.
    local boot = remote.bootstrap(marker, false)
    local payload = remote.payload(script)
    if platform == "macos" then
        return {"/usr/bin/script", "-q", "/dev/null", "/bin/sh", "-c", boot}, payload
    end
    assert(platform == "linux")
    return {"/usr/bin/script", "-qefc", boot, "/dev/null"}, payload
end

function M.start(cwd, script, marker, handlers)
    local platform = tern.runtime.os
    local argv, payload = launch(platform, cwd, script, marker)
    local windows = platform == "windows"
    local job, child, watchdog = {}
    local ready, ended = false, false
    local append, output = remote.collector()
    local function clearTimer()
        if watchdog then watchdog:cancel(); watchdog = nil end
    end
    function job:detach()
        if ended or not handlers then return end
        clearTimer()
        handlers, payload = nil, nil
        if not ready then
            pcall(function() child:close_stdin() end)
            pcall(function() child:kill() end)
        end
    end
    local function fail(key, cx)
        local h = handlers
        job:detach()
        if h then h.error(t(key), cx) end
    end
    local function emit(line, cx)
        if ready and handlers and not ended and append(line) then
            handlers.output(output(), cx)
        end
    end
    local function stdout(line, cx)
        if ended or not handlers then return end
        if ready then emit(line, cx); return end
        if line ~= marker .. ":READY" then return end
        clearTimer()
        if not handlers.valid(cx) then fail("local_changed", cx); return end
        if not pcall(function() child:write(payload) end) then fail("local_write", cx); return end
        ready, payload = true, nil
        if windows then pcall(function() child:close_stdin() end) end
        handlers.started(cx)
    end
    local killing, killed, exitStatus
    local function finish(cx)
        if not ended or not handlers or killing then return end
        local h = handlers
        handlers, payload = nil, nil
        if not ready then h.error(t("local_start"), cx)
        elseif killed then h.done(output(), 130, cx)
        elseif exitStatus < 0 then h.error(t("local_lost"), cx)
        else h.done(output(), exitStatus, cx) end
    end
    function job:interrupt()
        if ended or not handlers or not ready or self.interrupted then return false end
        local ok
        if windows then
            -- A pipe has no terminal driver. Target this PowerShell process
            -- and its children, never the source pane or all shells by name.
            if not child.pid or child.pid <= 0 then return false end
            killing = true
            ok = pcall(function()
                tern.process.run({windowsSystem() .. "taskkill.exe", "/PID", tostring(child.pid),
                    "/FI", "IMAGENAME eq powershell.exe", "/T", "/F"}, {timeout_ms = 5000},
                    function(result, cx)
                        killing, killed = false, result.status == 0
                        finish(cx)
                    end)
            end)
            if not ok then killing = false end
        else
            ok = pcall(function() child:write("\3") end)
        end
        if ok then self.interrupted = true end
        return ok
    end
    child = tern.process.spawn(argv, {
        cwd = cwd, env = windows and {} or {TERM = "xterm-256color", SHELL = "/bin/sh"},
        split = "lines", stdout = stdout, stderr = emit,
        exit = function(result, cx)
            clearTimer()
            ended, exitStatus = true, result.status
            finish(cx)
        end,
    })
    watchdog = tern.timer(30000, function(cx)
        if handlers and not ready and not ended then fail("local_timeout", cx) end
    end)
    return job
end

return M
