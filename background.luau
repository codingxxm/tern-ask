-- Each approved call has an independent OpenSSH exec channel. Its private PTY
-- accepts Ctrl+C without addressing the interactive pane or the master process.
local tern = require("tern")
local remote = require("./remote")
local context = require("./context")
local t = require("./i18n")
local M = {}

function M.argv(target, marker, withContext)
    local binary = tern.runtime.os == "windows" and "ssh.exe" or "/usr/bin/ssh"
    local args = {binary, "-tt", "-a", "-x", "-e", "none",
        "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
        "-o", "ControlMaster=no", "-o", "ClearAllForwardings=yes",
        "-o", "PermitLocalCommand=no", "-o", "UpdateHostKeys=no",
        "-o", "StdinNull=no", "-o", "ConnectTimeout=12", "-o", "LogLevel=ERROR"}
    for _, arg in ipairs(target.args) do table.insert(args, arg) end
    table.insert(args, "--")
    table.insert(args, target.host)
    table.insert(args, remote.bootstrap(marker, withContext))
    return args
end

local function failure(line)
    if line:find("Permission denied", 1, true) then
        return t("ssh_auth")
    elseif line:find("Host key verification", 1, true) or line:find("HOST IDENTIFICATION", 1, true) then
        return t("ssh_host_key")
    elseif line:find("request failed", 1, true) then
        return t("ssh_refused")
    end
end

function M.start(target, cwd, script, marker, handlers, ctx)
    local job, child, watchdog = {}
    local ready, ended, diagnostic = false, false, nil
    local append, output = remote.collector()
    local payload = remote.payload(script)
    local metadata = ctx and ctx.dir and context.wire(ctx)
    local withContext = metadata ~= nil
    local function clearTimer()
        if watchdog then watchdog:cancel(); watchdog = nil end
    end
    -- Before READY no remote command has been submitted. After READY, merely
    -- dropping the listeners leaves the channel running until it exits.
    function job:detach()
        if ended then return end
        clearTimer()
        handlers, payload, metadata = nil, nil, nil
        if not ready then pcall(function() child:kill() end) end
    end
    function job:interrupt()
        if ended or not handlers or not ready or self.interrupted then return false end
        local ok = pcall(function() child:write("\3") end)
        if ok then self.interrupted = true end
        return ok
    end
    local function fail(message, cx)
        local h = handlers
        job:detach()
        if h then h.error(message, cx) end
    end
    local function stdout(line, cx)
        if not handlers or ended then return end
        if not ready then
            if metadata then
                if line ~= marker .. ":CONTEXT" then return end
                if not handlers.valid(cx) then fail(t("ssh_changed"), cx); return end
                if not pcall(function() child:write(metadata) end) then
                    fail(t("ssh_write"), cx)
                    return
                end
                metadata = nil
                return
            end
            if line == marker .. ":DIR_ERROR" then diagnostic = t("ctx_dir_error"); return end
            if line ~= marker .. ":READY" then return end
            clearTimer()
            if not handlers.valid(cx) then
                fail(t("ssh_changed"), cx)
                return
            end
            if not pcall(function() child:write(payload) end) then
                fail(t("ssh_write"), cx)
                return
            end
            ready, payload = true, nil
            handlers.started(cx)
        elseif append(line) then
            handlers.output(output(), cx)
        end
    end
    child = tern.process.spawn(M.argv(target, marker, withContext), {
        cwd = cwd, env = {TERM = "xterm-256color", SSH_ASKPASS_REQUIRE = "never"},
        split = "lines", stdout = stdout,
        stderr = function(line)
            -- Local ssh diagnostics can contain paths or host details. With
            -- -tt the program's stdout and stderr both arrive on stdout.
            diagnostic = diagnostic or failure(line)
        end,
        exit = function(r, cx)
            clearTimer()
            ended = true
            local h = handlers
            handlers, payload = nil, nil
            if not h then return end
            if not ready then
                h.error((diagnostic or t("ssh_connect"))
                    .. t("ssh_unsent"), cx)
            elseif r.status < 0 or r.status == 255 then
                h.error(t("ssh_lost"), cx)
            else
                h.done(output(), r.status, cx)
            end
        end,
    })
    -- Only the initial handshake is bounded. Executing scripts have no deadline.
    watchdog = tern.timer(30000, function(cx)
        if handlers and not ready and not ended then
            fail(t("ssh_timeout"), cx)
        end
    end)
    return job
end

return M
