-- The transcript and the model never select the execution host. Bind each
-- action to its source pane, even if several tabs have identical prompts.
local tern = require("tern")
local target = require("./target")
local detect = require("./detect")
local M = {}
local shells = {
    sh=true, bash=true, zsh=true, fish=true, dash=true, ksh=true, nu=true,
    xonsh=true, cmd=true, powershell=true, pwsh=true,
}

local function shell(name)
    if type(name) ~= "string" then return false end
    name = name:lower():gsub("\\", "/"):match("[^/]+$") or ""
    return shells[name:gsub("^%-", ""):gsub("%.exe$", "")] == true
end

function M.owned(cx, id)
    for _, host in ipairs(cx.hosts:list()) do
        for _, pane in ipairs(host.panes or {}) do
            if pane == id then return host.kind == "local" end
        end
    end
    return false
end

local function idle(source)
    return source.kind == "terminal" and source.promptReady and not source.busy and source.line == ""
        and shell(source.program) and type(source.cwd) == "string" and source.cwd ~= ""
end

local function readProcess(cx, argv, done, opts)
    local options = opts or {timeout_ms = 1800}
    local ok = pcall(tern.process.run, argv, options, function(r, fresh)
        if fresh then done(r, fresh) end
    end)
    if not ok then done(nil, cx) end
end

local function readStdout(cx, argv, done)
    readProcess(cx, argv, function(r, fresh)
        done(r and r.status == 0 and not r.timed_out and r.stdout or nil, fresh)
    end)
end

local function pid(id)
    return type(id) == "number" and id > 0 and id == math.floor(id)
end

-- Some login helpers are the foreground process group leader. Only accept
-- one ssh that is a direct child in that same group. ps flattens argv, so
-- this fallback accepts a single literal destination, never extra options.
local function wrapped(cx, info, done)
    local parent = info.foreground.pid
    if tern.runtime.os == "windows" or not pid(parent) or parent ~= info.group
        or info.child.pid == parent then return done(nil, {}, cx) end
    readStdout(cx, {"/usr/bin/pgrep", "-g", tostring(parent), "-x", "ssh"}, function(pids, n)
        local id = pids and pids:match("^%s*(%d+)%s*$")
        if not id then return done(nil, {}, n) end
        readStdout(n, {"/bin/ps", "-ww", "-p", id, "-o", "pid=,ppid=,pgid=,comm=,args="},
            function(row, nextCx)
                if not row then return done(nil, {}, nextCx) end
                local p, pp, group, exe, name, host = row:match(
                    "^%s*(%d+)%s+(%d+)%s+(%d+)%s+(%S+)%s+(%S+)%s+(%S+)%s*$")
                if p ~= id or tonumber(pp) ~= parent or tonumber(group) ~= parent
                    or (exe ~= "ssh" and exe ~= "/usr/bin/ssh") then return done(nil, {}, nextCx) end
                local dest = target.fromArgv({name, host})
                if dest then dest.identity = tostring(parent) .. "/" .. id end
                done(dest, {}, nextCx)
            end)
    end)
end

local function containerInfo(fg)
    if type(fg) ~= "table" or not pid(fg.pid) then return nil end
    if not detect.isContainerArgv(fg.argv) then return nil end
    local name = type(fg.name) == "string" and fg.name:lower():gsub("\\", "/"):match("[^/]+$") or "container"
    return {kind = "container", program = name:gsub("%.exe$", ""), identity = tostring(fg.pid)}
end

function M.inspect(source, cx, done)
    if not M.owned(cx, source.pane) then return done(nil, {}, cx) end
    -- The running ssh may have a different destination, port, config file or
    -- control socket than the command the user typed. Prefer the live argv.
    readStdout(cx, {"tern", "process", tostring(source.pane), "--json"}, function(raw, n)
        if not raw then
            -- Some headless or older Tern builds lack the CLI process API.
            -- A command-launched agent pane needs a verified SSH process.
            if source.kind == "agent" then return done(nil, {}, n) end
            local parsed = target.parse(source.line)
            if parsed then return done(parsed, {}, n) end
            if idle(source) then return done({kind = "local"}, {}, n) end
            if source.kind == "terminal" and detect.isContainerCommand(source.line) then
                local prog = source.line:match("^%s*(%S+)") or "container"
                return done(nil, {containerFg = {kind = "container", program = prog:lower()}}, n)
            end
            return done(nil, {}, n)
        end
        local ok, info = pcall(tern.json.decode, raw)
        if not ok or type(info) ~= "table" or info.pane ~= source.pane
            or type(info.child) ~= "table" or not pid(info.child.pid) then return done(nil, {}, n) end
        local fg = info.foreground
        if fg == nil or fg == tern.json.null then
            return done(idle(source) and {kind = "local"} or nil, {}, n)
        end
        if type(fg) ~= "table" or not pid(fg.pid) then return done(nil, {}, n) end
        if fg.name == "ssh" or fg.name == "ssh.exe" then
            local dest = target.fromArgv(fg.argv)
            if dest then dest.identity = tostring(fg.pid) end
            return done(dest, {}, n)
        end
        local containerFg = containerInfo(fg)
        if containerFg then
            return done(nil, {containerFg = containerFg}, n)
        end
        if idle(source) and fg.pid == info.child.pid and shell(fg.name) then
            return done({kind = "local", identity = tostring(fg.pid)}, {}, n)
        end
        return wrapped(n, info, done)
    end)
end

function M.resolve(source, cx, done)
    M.inspect(source, cx, function(dest, _, n)
        done(dest, n)
    end)
end

function M.probeArgv(dest, marker)
    assert(type(dest) == "table" and dest.kind == "ssh")
    assert(type(marker) == "string" and marker:match("^ternask_[0-9a-f]+$"))
    local binary = tern.runtime.os == "windows" and "ssh.exe" or "/usr/bin/ssh"
    local args = {
        binary, "-T", "-a", "-x", "-e", "none",
        "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
        "-o", "ControlMaster=no", "-o", "ClearAllForwardings=yes",
        "-o", "PermitLocalCommand=no", "-o", "UpdateHostKeys=no",
        "-o", "StdinNull=yes", "-o", "ConnectTimeout=3", "-o", "LogLevel=ERROR",
    }
    for _, arg in ipairs(dest.args or {}) do table.insert(args, arg) end
    table.insert(args, "--")
    table.insert(args, dest.host)
    table.insert(args, string.format(
        [[sh -c 'printf "\n%s:%%s\n" "$(hostname -s 2>/dev/null || hostname 2>/dev/null || uname -n 2>/dev/null)"']],
        marker
    ))
    return args
end

-- Fast, read-only, non-interactive check to distinguish direct/ProxyJump SSH
-- from interactive bastions or mismatched foreground hosts.
function M.probe(dest, cwd, marker, cx, done)
    local argv = M.probeArgv(dest, marker)
    readProcess(cx, argv, function(r, n)
        if not r then return done({ok = false}, n) end
        local stdout = type(r.stdout) == "string" and r.stdout or ""
        local stderr = type(r.stderr) == "string" and r.stderr or ""
        if r.status == 0 and not r.timed_out then
            for line in (stdout .. "\n"):gmatch("(.-)\n") do
                local host = line:gsub("\r$", ""):match("^" .. marker .. ":([%w_.%-]+)%s*$")
                if host and host ~= "" then
                    return done({ok = true, host = host}, n)
                end
            end
        end
        local combined = stdout .. "\n" .. stderr
        if detect.isBastionText(combined) then
            return done({ok = false, bastion = true}, n)
        end
        return done({ok = false, timedOut = r.timed_out == true}, n)
    end, {cwd = cwd, timeout_ms = 3500, env = {SSH_ASKPASS_REQUIRE = "never"}})
end

local function sameSsh(live, dest)
    return live ~= nil and live.kind == "ssh" and live.identity == dest.identity
        and live.host == dest.host
        and table.concat(live.args or {}, "\0") == table.concat(dest.args or {}, "\0")
end

function M.verify(source, dest, cx, done)
    if not M.owned(cx, source.pane) then return done(false, cx) end
    if dest.kind == "terminal" then
        if not dest.identity then return done(true, cx) end
        M.inspect(source, cx, function(live, meta, n)
            if dest.via == "ssh" then
                done(sameSsh(live, dest), n)
            elseif dest.via == "container" then
                local fg = meta and meta.containerFg
                done(fg ~= nil and fg.identity == dest.identity and fg.program == dest.program, n)
            elseif dest.via == "local" then
                done(live ~= nil and live.kind == "local" and live.identity == dest.identity, n)
            else
                done(M.owned(n, source.pane), n)
            end
        end)
        return
    end
    if not dest.identity then return done(true, cx) end
    M.resolve(source, cx, function(live, n)
        done(live ~= nil and live.kind == dest.kind and live.identity == dest.identity
            and live.host == dest.host and table.concat(live.args or {}, "\0")
                == table.concat(dest.args or {}, "\0"), n)
    end)
end

return M
