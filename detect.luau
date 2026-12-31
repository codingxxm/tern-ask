-- Pure local inspection of process metadata, session history, prompt identity
-- and probe results. Never sends scrollback to the model or guesses hostnames
-- from untrusted terminal text.
local target = require("./target")
local M = {}

local inspectCommands = {
    grep = true, egrep = true, fgrep = true, rg = true, ag = true,
    echo = true, printf = true, cat = true, head = true, tail = true,
    less = true, more = true, sed = true, awk = true, git = true,
    ls = true, man = true, vi = true, vim = true, nvim = true, nano = true,
}

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function stripAnsi(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("\27%[[0-?]*[ -/]*[@-~]", ""):gsub("\27%][^\7\27]*[\7\27]\\?", ""):gsub("\r", ""))
end

function M.normalizeHost(host)
    if type(host) ~= "string" then return nil end
    host = trim(host):lower()
    if host == "" then return nil end
    if host:match("^%d+%.%d+%.%d+%.%d+$") or host:find(":", 1, true) then
        return host
    end
    return host:match("^([^.]+)") or host
end

local function stripDecorations(line)
    local s = trim(stripAnsi(line))
    -- Strip leading virtual-env / conda / nix prompt prefixes such as "(base) ".
    while s:match("^%([^()]+%)%s+") do
        s = s:gsub("^%([^()]+%)%s+", "", 1)
    end
    return s
end

-- Extract {user, host, normalized} only from explicit user@host shell prompts.
function M.promptIdentity(line)
    local s = stripDecorations(line)
    if s == "" then return nil end
    local u, h = s:match("^([%w_.%-]+)@([%w_.%-]+):[^$#%%>]*[$#%%>]%s*")
    if not u then u, h = s:match("^%[([%w_.%-]+)@([%w_.%-]+)[%s:][^%]]*%][$#%%>]%s*") end
    if not u then u, h = s:match("^([%w_.%-]+)@([%w_.%-]+)%s+[^$#%%>]*[$#%%>]%s*") end
    if not u then u, h = s:match("^([%w_.%-]+)@([%w_.%-]+)[$#%%>]%s*") end
    if not u then u, h = s:match("^([%w_.%-]+)@([%w_.%-]+):[^❯]*❯%s*") end
    if not u then return nil end
    local norm = M.normalizeHost(h)
    if not norm then return nil end
    return {user = u, host = h, normalized = norm}
end

-- Extract a typed command following a shell prompt on a history line.
function M.extractPromptCommand(line)
    local s = stripDecorations(line)
    if s == "" then return nil end
    local id = M.promptIdentity(s)
    local cmd
    if id then
        cmd = s:match("^[^$#%%>]*[$#%%>]%s+(%S.*)$") or s:match("^[^❯]*❯%s+(%S.*)$")
        if cmd then return {promptHost = id.normalized, user = id.user, cmd = trim(cmd)} end
        return nil
    end
    -- Generic short prompts without user@host, such as "$ cmd", "# cmd", "bash-5.1$ cmd", "❯ cmd".
    cmd = s:match("^[$#%%]%s+(%S.*)$")
        or s:match("^❯%s+(%S.*)$")
        or s:match("^[%w_.~/%-%[%]]+[$#%%]%s+(%S.*)$")
        or s:match("^[%w_.~/%-]+%s+[$#%%❯]%s+(%S.*)$")
    if cmd then return {promptHost = nil, cmd = trim(cmd)} end
    return nil
end

local function isInspectCommand(line)
    local entry = M.extractPromptCommand(line)
    if not entry then return false end
    local first = entry.cmd:match("^(%S+)")
    if not first then return false end
    first = first:lower():match("[^/]+$") or first:lower()
    return inspectCommands[first] == true
end

function M.isProxyJump(dest)
    if type(dest) ~= "table" or dest.kind ~= "ssh" or type(dest.args) ~= "table" then return false end
    local i = 1
    while i <= #dest.args do
        local a = dest.args[i]
        if a == "-J" then return true end
        if a == "-o" then
            local v = dest.args[i + 1]
            if type(v) == "string" and v:lower():match("^proxyjump[%s=]") then return true end
            i = i + 2
        else
            i = i + 1
        end
    end
    return false
end

local function splitTokens(cmd)
    local tokens = {}
    for tok in trim(cmd):gmatch("%S+") do
        table.insert(tokens, tok)
    end
    return tokens
end

local function hasInteractiveFlag(tokens, startIdx, allowLongStdin)
    local interactive, detached, disabledTty = false, false, false
    for i = startIdx, #tokens do
        local tok = tokens[i]
        if tok == "--" then break end
        if tok == "-d" or tok == "--detach" then
            detached = true
        elseif tok == "-T" or tok == "--no-tty" then
            disabledTty = true
        elseif tok == "--interactive" or tok == "--tty" or (allowLongStdin and tok == "--stdin") then
            interactive = true
        elseif tok:sub(1, 1) == "-" and tok:sub(2, 2) ~= "-" and #tok > 1 then
            local flags = tok:sub(2)
            if flags:find("d", 1, true) then detached = true end
            if flags:find("i", 1, true) or flags:find("t", 1, true) then interactive = true end
        elseif tok:sub(1, 1) ~= "-" then
            -- Stop scanning flags once positional target/command starts only after target?
            -- Keep scanning because flags like -it can appear before or after subcommand options.
            if interactive then break end
        end
    end
    return interactive and not detached and not disabledTty
end

function M.isContainerArgv(argv)
    if type(argv) ~= "table" or #argv < 2 or type(argv[1]) ~= "string" then return false end
    local idx = 1
    local prog = argv[idx]:lower():gsub("\\", "/"):match("[^/]+$") or ""
    prog = prog:gsub("%.exe$", "")
    if prog == "sudo" or prog == "env" or prog == "command" or prog == "exec" then
        idx = idx + 1
        while idx <= #argv and type(argv[idx]) == "string" and argv[idx]:sub(1, 1) == "-" do
            idx = idx + 1
        end
        if idx > #argv or type(argv[idx]) ~= "string" then return false end
        prog = argv[idx]:lower():gsub("\\", "/"):match("[^/]+$") or ""
        prog = prog:gsub("%.exe$", "")
    end
    local sub = type(argv[idx + 1]) == "string" and argv[idx + 1]:lower() or ""
    if prog == "docker" or prog == "podman" or prog == "nerdctl" then
        if sub == "exec" or sub == "run" then
            return hasInteractiveFlag(argv, idx + 2, false)
        elseif sub == "attach" then
            return true
        elseif sub == "compose" then
            local csub = type(argv[idx + 2]) == "string" and argv[idx + 2]:lower() or ""
            if csub == "exec" or csub == "run" then
                for i = idx + 3, #argv do
                    if argv[i] == "-d" or argv[i] == "--detach" or argv[i] == "-T" then return false end
                end
                return true
            end
        end
        return false
    elseif prog == "docker-compose" then
        if sub == "exec" or sub == "run" then
            for i = idx + 2, #argv do
                if argv[i] == "-d" or argv[i] == "--detach" or argv[i] == "-T" then return false end
            end
            return true
        end
        return false
    elseif prog == "kubectl" or prog == "oc" then
        if sub == "exec" then
            return hasInteractiveFlag(argv, idx + 2, true)
        end
        return false
    elseif prog == "apptainer" or prog == "singularity" then
        return sub == "shell"
    elseif prog == "lxc" or prog == "incus" then
        return sub == "exec" or sub == "shell"
    elseif prog == "toolbox" or prog == "distrobox" then
        return sub == "enter"
    end
    return false
end

function M.isContainerCommand(cmd)
    if type(cmd) ~= "string" or cmd == "" then return false end
    return M.isContainerArgv(splitTokens(cmd))
end

-- Isolate lines from the current session by slicing after the local launch line.
function M.sliceSession(lines, launchLine, baseHost)
    if type(lines) ~= "table" then return {} end
    local start = 1
    local needle = trim(launchLine or "")
    local normBase = M.normalizeHost(baseHost and (baseHost:match("@(.+)$") or baseHost))
    for i = #lines, 1, -1 do
        local clean = stripAnsi(lines[i])
        local entry = M.extractPromptCommand(clean)
        if needle ~= "" and clean:find(needle, 1, true) then
            if trim(clean) == needle or (entry and entry.cmd:find(needle, 1, true)) then
                start = i + 1
                break
            end
        elseif needle == "" and normBase and entry then
            local parsed = target.parse(entry.cmd)
            if parsed and parsed.kind == "ssh" then
                local parsedHost = parsed.host:match("@(.+)$") or parsed.host
                if M.normalizeHost(parsedHost) == normBase then
                    start = i + 1
                    break
                end
            end
        end
    end
    local out = {}
    for i = start, #lines do
        table.insert(out, stripAnsi(lines[i]))
    end
    return out
end

local strongBastionPatterns = {
    "welcome to jumpserver",
    "jumpserver.*开源堡垒机",
    "欢迎使用.*jumpserver",
    "jumpserver.*堡垒机",
    "显示ssh资源列表",
    "请选择ssh资源登录方式",
    "资源已被管控",
    "一切操作将被记录",
    "输入 id 直接登录",
    "进行搜索登录",
    "please enter the id",
    "enter id to directly login",
    "欢迎使用.*堡垒机",
    "登录堡垒机",
    "请选择.*堡垒机",
}

local strongBastionPrompts = {
    "^%s*opt>%s*",
    "^%s*%[host%]>%s*",
    "^%s*bastion>%s*",
    "^%s*relay>%s*",
    "^%s*jumpserver>%s*",
}

local menuPatterns = {
    "ssh资源%(%d+%)",
    "ssh资源列表",
    "请选择.*主机",
    "请选择.*服务器",
    "请选择.*资产",
    "请选择.*节点",
    "请输入.*序号",
    "请输入.*资产",
    "select asset",
    "select host",
    "select server",
    "choose a host",
    "asset list",
    "host list",
    "资产列表",
    "主机列表",
}

local authPatterns = {
    "二次认证",
    "双因素",
    "动态口令",
    "请输入.*验证码",
    "验证成功",
    "%f[%a]mfa%f[%A]",
    "%f[%a]otp%f[%A]",
    "google authenticator",
    "verification code",
    "duo push",
    "one%-time password",
}

local connectPatterns = {
    "^%s*connecting to%s+[%w_.%-]+@[%w_.%-:]+",
    "开始连接到",
    "正在连接到",
    "reuse ssh connections",
    "user login success",
}

local function matchesAny(text, patterns)
    for _, pat in ipairs(patterns) do
        if text:find(pat) then return true end
    end
    return false
end

function M.detectBastion(sessionLines)
    if type(sessionLines) ~= "table" then return false end
    local hasMenu, hasAuth, hasConnect = false, false, false
    for _, raw in ipairs(sessionLines) do
        local line = stripAnsi(raw)
        if line ~= "" and not isInspectCommand(line) then
            local lower = line:lower()
            if matchesAny(lower, strongBastionPatterns) or matchesAny(lower, strongBastionPrompts) then
                return true
            end
            if matchesAny(lower, menuPatterns) then hasMenu = true end
            if matchesAny(lower, authPatterns) then hasAuth = true end
            if matchesAny(lower, connectPatterns) then hasConnect = true end
        end
    end
    local score = (hasMenu and 1 or 0) + (hasAuth and 1 or 0) + (hasConnect and 1 or 0)
    return score >= 2
end

function M.isBastionText(text)
    if type(text) ~= "string" or text == "" then return false end
    local lines = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do
        table.insert(lines, line)
    end
    return M.detectBastion(lines)
end

local function isNestedSshCommand(cmd)
    if type(cmd) ~= "string" or cmd == "" then return false, false end
    local s = trim(cmd)
    s = s:gsub("^command%s+", ""):gsub("^exec%s+", ""):gsub("^tern%s+", "")
    if not s:match("^ssh%s+") and not s:match("^/usr/bin/ssh%s+") then return false, false end
    -- Reject non-interactive control/query options.
    if s:match("%s%-[VGONfQ]%f[%A]") then return false, false end
    -- target.parse accepts interactive ssh logins without an appended remote command.
    local interactive = target.parse(s) ~= nil
    return true, interactive
end

function M.inspectHistory(lines, launchLine, currentPrompt, baseHost)
    local sessionLines = M.sliceSession(lines, launchLine, baseHost)
    local curId = M.promptIdentity(currentPrompt or "")
    local curHost = curId and curId.normalized or nil
    local bastion = M.detectBastion(sessionLines)

    local nested, container = nil, nil
    for i, raw in ipairs(sessionLines) do
        local line = trim(stripAnsi(raw))
        local entry = M.extractPromptCommand(line)
        if entry then
            local cmd = entry.cmd
            local isSsh, isInteractiveSsh = isNestedSshCommand(cmd)
            if isSsh then
                nested = {index = i, outerHost = entry.promptHost, interactive = isInteractiveSsh, banner = false}
            elseif M.isContainerCommand(cmd) then
                container = {index = i, outerHost = entry.promptHost, exited = false}
            elseif cmd == "exit" or cmd == "logout" or cmd:match("^exit%s+%d+$") then
                if container and (not entry.promptHost or entry.promptHost ~= container.outerHost) then
                    container.exited = true
                elseif nested and (not entry.promptHost or entry.promptHost ~= nested.outerHost) then
                    nested = nil
                end
            end
        else
            local lower = line:lower()
            if line:match("Connection to .+ closed") or lower == "logout" then
                nested = nil
            elseif nested and i > nested.index then
                if lower:find("last login:", 1, true) or lower:find("welcome to ", 1, true) then
                    nested.banner = true
                end
            end
        end
    end

    local inContainer = false
    if container then
        if not container.exited then
            inContainer = true
        elseif curHost and container.outerHost and curHost ~= container.outerHost then
            inContainer = true
        end
    end

    local inNestedSsh = false
    if nested then
        if curHost and nested.outerHost then
            if curHost ~= nested.outerHost then
                inNestedSsh = true
            elseif nested.interactive and nested.banner then
                inNestedSsh = true
            end
        elseif nested.interactive or nested.banner then
            inNestedSsh = true
        end
    end

    local kind
    if inContainer then
        kind = "container"
    elseif inNestedSsh then
        kind = "nested_ssh"
    elseif bastion then
        kind = "bastion"
    end
    return {
        kind = kind,
        bastion = bastion,
        nestedSsh = inNestedSsh,
        container = inContainer,
        promptHost = curHost,
    }
end

function M.classify(input)
    local owned = input.owned == true
    local base = input.base
    local containerFg = input.containerFg
    local history = input.history or {}
    local probe = input.probe
    local curId = M.promptIdentity(input.prompt or "")
    local promptHost = curId and curId.normalized or history.promptHost
    local canTerminal = input.canTerminal
    if canTerminal == nil then canTerminal = owned end

    if not owned then
        return {
            autoMode = "chat", reason = "reason_unverified",
            background = nil, canTerminal = false, promptHost = promptHost,
        }
    end
    if base and base.kind == "local" then
        return {
            autoMode = "local", reason = "reason_local",
            background = base, canTerminal = canTerminal, promptHost = promptHost,
        }
    end
    if containerFg then
        return {
            autoMode = "terminal", reason = "reason_container",
            background = nil, terminalTarget = containerFg, canTerminal = canTerminal,
            promptHost = promptHost,
        }
    end
    if base and base.kind == "ssh" then
        if history.kind == "container" then
            return {
                autoMode = "terminal", reason = "reason_container",
                background = base, canTerminal = canTerminal, promptHost = promptHost,
            }
        elseif history.kind == "nested_ssh" then
            return {
                autoMode = "terminal", reason = "reason_nested_ssh",
                background = base, canTerminal = canTerminal, promptHost = promptHost,
            }
        elseif history.kind == "bastion" then
            return {
                autoMode = "terminal", reason = "reason_bastion",
                background = base, canTerminal = canTerminal, promptHost = promptHost,
            }
        elseif probe then
            if probe.ok then
                local probeHost = M.normalizeHost(probe.host)
                if promptHost and probeHost and promptHost ~= probeHost then
                    return {
                        autoMode = "terminal", reason = "reason_prompt_mismatch",
                        background = base, canTerminal = canTerminal, promptHost = promptHost,
                    }
                end
                return {
                    autoMode = "ssh",
                    reason = M.isProxyJump(base) and "reason_ssh_proxyjump" or "reason_ssh_direct",
                    background = base, canTerminal = canTerminal, promptHost = promptHost,
                }
            elseif probe.bastion then
                return {
                    autoMode = "terminal", reason = "reason_bastion",
                    background = base, canTerminal = canTerminal, promptHost = promptHost,
                }
            else
                return {
                    autoMode = "terminal", reason = "reason_background_unavailable",
                    background = base, canTerminal = canTerminal, promptHost = promptHost,
                }
            end
        end
        return {
            autoMode = "ssh",
            reason = M.isProxyJump(base) and "reason_ssh_proxyjump" or "reason_ssh_direct",
            background = base, canTerminal = canTerminal, promptHost = promptHost,
        }
    end
    return {
        autoMode = "chat", reason = "reason_unverified",
        background = nil, canTerminal = canTerminal, promptHost = promptHost,
    }
end

-- Resolve the last visible login boundary even when a foreground tail
-- has scrolled the active prompt away from the bottom of the terminal.
-- Never use this heuristic to grant permission or choose an SSH destination.
function M.scope(lines, running)
    local first, active, waiting = 1, nil, false
    for i, raw in ipairs(lines) do
        local line = trim(stripAnsi(raw))
        local id = M.promptIdentity(line)
        if id then
            if waiting or (active and (active.host ~= id.host or active.user ~= id.user)) then first = i end
            active, waiting = id, false
        end
        local entry = M.extractPromptCommand(line)
        local cmd = entry and entry.cmd or line
        local login = cmd:match("^ssh%s") or cmd:match("^/usr/bin/ssh%s") or cmd:match("^tern%s+ssh%s")
            or cmd:match("^ssh%.exe%s") or cmd:match("^mosh%s") or (entry and M.isContainerCommand(cmd))
        if login and cmd == running and first == 1 then
            first, active, waiting = i + 1, nil, false
        elseif login or line:lower():match("^welcome to jumpserver") or line:match("^JumpServer%s+[Ww]elcome")
            or line:match("^SSH资源") or line:match("^Opt>") or line:match("^Last login:")
            or line:match("^Connection to .+ closed") or cmd == "exit" or cmd == "logout" then
            first, active, waiting = i + 1, nil, true
        elseif waiting or (running and running ~= "" and cmd == running) then
            first = i + 1
        end
    end
    return first, active, waiting
end

return M
