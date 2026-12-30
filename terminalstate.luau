-- A foreground launch needs a fresh, empty prompt in addition to the
-- controller's identity check. A running SSH process describes the outer
-- connection only. The remote shell may be in tail, top, an editor or a menu.
local target = require("./target")
local detect = require("./detect")
local M = {}

local shells = {sh=true, bash=true, zsh=true, fish=true, dash=true, ksh=true, ash=true}
local containers = {
    docker=true, ["docker-compose"]=true, podman=true, nerdctl=true,
    kubectl=true, oc=true, apptainer=true, singularity=true,
    lxc=true, incus=true, toolbox=true, distrobox=true,
}

local function basename(program)
    if type(program) ~= "string" then return "" end
    local name = program:lower():gsub("\\", "/"):match("[^/]+$") or ""
    return name:gsub("^%-", ""):gsub("%.exe$", "")
end

local function emptyPrompt(line, localShell)
    if type(line) ~= "string" or #line > 1024 then return false end
    -- Tern normally returns plain text. Only tolerate color styling here.
    local text = line:gsub("\27%[[%d;]*m", ""):gsub(" +$", "")
    if text == "" or text:find("%c") then return false end
    while text:match("^%([^()]+%) +") do
        text = text:gsub("^%([^()]+%) +", "", 1)
    end
    local prefix = text:match("^(.-)[$#%%]$") or text:match("^(.-)❯$")
    if not prefix or prefix:find("[$#%%<>|;&]") or prefix:find("❯", 1, true) then return false end
    -- A bare '>' can be a shell continuation or an interactive application.
    -- Matching the full line also rejects a draft that ends in another sigil.
    prefix = prefix:gsub(" +$", "")
    if prefix == "" then return localShell end
    if detect.promptIdentity(text) then
        -- Also exclude progress updates such as 'worker@node CPU 90%'.
        local suffix = prefix:match("^[%w_.%-]+@[%w_.%-]+[: ]+(.+)$")
        return not suffix or suffix:find("^[~/]") ~= nil or suffix:match("^[%a_][%w_./%-]*$") ~= nil
    end
    if prefix:match("^[a-z]+%-%d[%d.]*$") and shells[prefix:match("^([a-z]+)")] then return true end
    if prefix:match("^[~/][%w_./%-]*$") then return true end
    -- Directory-only prompts such as 'my-project %' require local shell
    -- integration. A remote progress line ending in '%' cannot authorize input.
    return localShell and prefix:match("^[%w_.%-]+$") ~= nil and not prefix:match("^%d+$")
end

local function outerLogin(line, via)
    if line == "" then return nil end
    if via == "ssh" then
        -- SSH Hosts can wrap its verified connection with an askpass helper.
        line = line:gsub("^env 'SSH_ASKPASS=[^']+' 'SSH_ASKPASS_REQUIRE=force' 'TERN_SSH_HOP=[^']+' ", "")
    end
    if target.parse(line) then return "ssh" end
    -- An interactive exec can run a program other than a shell. In particular,
    -- never authorize 'kubectl logs -f' or 'docker exec -it ... tail -f'.
    if detect.isContainerCommand(line) and shells[basename(line:match("(%S+)%s*$"))] then
        return "container"
    end
end

function M.writable(pane, lines, via)
    if type(pane) ~= "table" or (pane.kind ~= "terminal" and pane.kind ~= "agent")
        or pane.exited ~= nil or pane.block or type(lines) ~= "table" or #lines == 0 then
        return false, "unknown"
    end
    local program = basename(pane.program)
    if pane.running ~= nil and type(pane.running) ~= "table" then return false, "unknown" end
    local line = pane.running and pane.running.line or ""
    if type(line) ~= "string" or (pane.running and line == "") then return false, "busy" end
    local connected = outerLogin(line, via)
    if line ~= "" and (not connected or (via and connected ~= via)) then return false, "busy" end
    if not (shells[program] or containers[program] or program == "ssh" or program == "tern") then
        return false, "unknown"
    end
    local remote = connected or via == "ssh" or via == "container" or program == "ssh"
    if not remote and (not shells[program] or pane.kind ~= "terminal"
        or pane.at_prompt ~= true or pane.busy ~= false) then return false, "busy" end
    -- Do not skip blank rows or scan backwards. The previous prompt can be
    -- followed by a running command's output or an empty line at the cursor.
    if not emptyPrompt(lines[#lines], not remote) then return false, "busy" end
    return true, "idle"
end

return M
