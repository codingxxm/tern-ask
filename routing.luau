-- The transcript and the model never select the execution host. Bind each
-- action to its source pane, even if several tabs have identical prompts.
local tern = require("tern")
local target = require("./target")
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

local function readProcess(cx, argv, done)
    local ok = pcall(tern.process.run, argv, {timeout_ms = 1800}, function(r, fresh)
        if fresh then done(r.status == 0 and not r.timed_out and r.stdout or nil, fresh) end
    end)
    if not ok then done(nil, cx) end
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
        or info.child.pid == parent then return done(nil, cx) end
    readProcess(cx, {"/usr/bin/pgrep", "-g", tostring(parent), "-x", "ssh"}, function(pids, n)
        local id = pids and pids:match("^%s*(%d+)%s*$")
        if not id then return done(nil, n) end
        readProcess(n, {"/bin/ps", "-ww", "-p", id, "-o", "pid=,ppid=,pgid=,comm=,args="},
            function(row, nextCx)
                if not row then return done(nil, nextCx) end
                local p, pp, group, exe, name, host = row:match(
                    "^%s*(%d+)%s+(%d+)%s+(%d+)%s+(%S+)%s+(%S+)%s+(%S+)%s*$")
                if p ~= id or tonumber(pp) ~= parent or tonumber(group) ~= parent
                    or (exe ~= "ssh" and exe ~= "/usr/bin/ssh") then return done(nil, nextCx) end
                local dest = target.fromArgv({name, host})
                if dest then dest.identity = tostring(parent) .. "/" .. id end
                done(dest, nextCx)
            end)
    end)
end

function M.resolve(source, cx, done)
    if not M.owned(cx, source.pane) then return done(nil, cx) end
    -- The running ssh may have a different destination, port, config file or
    -- control socket than the command the user typed. Prefer the live argv.
    readProcess(cx, {"tern", "process", tostring(source.pane), "--json"}, function(raw, n)
        if not raw then
            -- Some headless or older Tern builds lack the CLI process API.
            -- A command-launched agent pane needs a verified SSH process.
            if source.kind == "agent" then return done(nil, n) end
            return done(target.parse(source.line) or (idle(source) and {kind="local"} or nil), n)
        end
        local ok, info = pcall(tern.json.decode, raw)
        if not ok or type(info) ~= "table" or info.pane ~= source.pane
            or type(info.child) ~= "table" or not pid(info.child.pid) then return done(nil, n) end
        local fg = info.foreground
        if fg == nil or fg == tern.json.null then
            return done(idle(source) and {kind="local"} or nil, n)
        end
        if type(fg) ~= "table" or not pid(fg.pid) then return done(nil, n) end
        if fg.name == "ssh" or fg.name == "ssh.exe" then
            local dest = target.fromArgv(fg.argv)
            if dest then dest.identity = tostring(fg.pid) end
            return done(dest, n)
        end
        if idle(source) and fg.pid == info.child.pid and shell(fg.name) then
            return done({kind="local", identity=tostring(fg.pid)}, n)
        end
        return wrapped(n, info, done)
    end)
end

function M.verify(source, dest, cx, done)
    if not dest.identity then return done(true, cx) end
    M.resolve(source, cx, function(live, n)
        done(live ~= nil and live.kind == dest.kind and live.identity == dest.identity
            and live.host == dest.host and table.concat(live.args or {}, "\0")
                == table.concat(dest.args or {}, "\0"), n)
    end)
end

return M
