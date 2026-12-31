-- A single ephemeral omp conversation. Only the window can service terminal_exec.
local tern = require("tern")
local t = require("./i18n")
local rpc = {}

function rpc.start(callbacks, model, mode, initialReadOnly)
    local tools = {{
        name = "terminal_exec", loadMode = "essential",
        description = t("rpc_tool"),
        parameters = {
            type = "object", properties = {command = {type = "string"}},
            required = {"command"}, additionalProperties = false,
        },
    }}

    -- A busy foreground program is temporary. Toggle host tools between
    -- turns so a read-only question keeps the same conversation history.
    local readOnly = mode == "chat" or initialReadOnly == true
    local registration, registrationId = 0, "tools"

    local client = {}
    local child, active, queued, pending
    local stopped, ready, serial = false, false, 0
    local streamed = {}

    function client:stop()
        if stopped then return end
        stopped = true
        pending, active, queued = nil, nil, nil
        pcall(function() child:close_stdin() end)
        pcall(function() child:kill() end)
    end

    local function fail(message, cx)
        if stopped then return end
        client:stop()
        callbacks.error(message, cx)
    end

    local function send(frame)
        if stopped then return false end
        local ok = pcall(function() child:write(tern.json.encode(frame) .. "\n") end)
        if not ok then
            -- The caller might be an input handler. Obtain a new window context.
            tern.timer(0, function(cx) fail(t("rpc_write"), cx) end)
        end
        return ok
    end

    local function register()
        return send({id = registrationId, type = "set_host_tools",
            tools = readOnly and tern.json.array({}) or tools})
    end

    function client:prompt(text, disableTools)
        if stopped or active or queued then return false end
        local locked = mode == "chat" or disableTools == true
        if locked ~= readOnly then
            readOnly, ready = locked, false
            registration = registration + 1
            registrationId = "tools-" .. registration
            queued = text
            return register()
        end
        if not ready then
            queued = text
            return true
        end
        serial = serial + 1
        active, self.lastTokens = "q" .. serial, nil
        streamed = {}
        local ok = send({type = "prompt", id = active, message = text})
        if ok and callbacks.submitted then callbacks.submitted() end
        return ok
    end

    local function reply(id, text, isError)
        return send({
            type = "host_tool_result", id = id, isError = isError == true,
            result = {content = {{type = "text", text = text}}},
        })
    end

    function client:result(id, text, isError)
        if stopped or not pending or pending ~= id then return false end
        pending = nil
        return reply(id, text, isError)
    end

    local function onFrame(f, cx)
        local kind = f.type
        if kind == "response" and f.id == registrationId and not ready then
            if not f.success then return fail(t("rpc_register"), cx) end
            ready = true
            if queued then
                local text = queued
                queued = nil
                client:prompt(text, readOnly)
            end
        elseif kind == "rpc_frame_error" or kind == "rpc_chunk" then
            fail(t("rpc_too_large"), cx)
        elseif kind == "host_tool_call" then
            if readOnly or not active or f.toolName ~= "terminal_exec" or type(f.arguments) ~= "table"
                or type(f.arguments.command) ~= "string" or f.arguments.command == "" then
                return reply(f.id, t("rpc_invalid_tool"), true)
            end
            if pending then return reply(f.id, t("rpc_pending"), true) end
            pending = f.id
            callbacks.tool(f.id, f.arguments.command, cx)
        elseif kind == "host_tool_cancel" and pending and f.targetId == pending then
            pending = nil
            callbacks.cancel(f.targetId, cx)
        elseif not active then
            return
        elseif kind == "response" and f.id == active then
            if not f.success or (type(f.data) == "table" and f.data.agentInvoked == false) then
                fail(t("rpc_rejected"), cx)
            end
        elseif kind == "message_update" then
            local e = f.assistantMessageEvent
            if type(e) == "table" and e.type == "text_delta" and type(e.delta) == "string" and e.delta ~= "" then
                streamed[f.messageId or 1] = true
                callbacks.text(e.delta, cx)
            end
        elseif kind == "message_end" then
            -- Providers without deltas may supply only the complete message.
            local m = f.message
            if type(m)=="table" and m.role=="assistant" then
                local usage=m.usage
                local total=type(usage)=="table" and (usage.totalTokens or usage.total_tokens)
                client.lastTokens=type(total)=="number" and total>0 and total<1e12 and total%1==0 and total or nil
            end
            local key = f.messageId or 1
            if type(m) == "table" and m.role == "assistant" and not streamed[key] and type(m.content) == "table" then
                for _, block in ipairs(m.content) do
                    if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
                        callbacks.text(block.text, cx)
                    end
                end
            end
            streamed[key] = nil
        elseif kind == "prompt_result" and f.id == active then
            active = nil
            if pending then
                local id = pending
                pending = nil
                callbacks.cancel(id, cx)
            end
            if f.status == "completed" then
                callbacks.done(cx)
            else
                fail(f.status == "aborted" and t("rpc_aborted") or t("rpc_failed"), cx)
            end
        end
    end

    local argv = {
        "omp", "--mode", "rpc", "--no-ui", "--no-tools", "--no-session",
        "--no-extensions", "--no-prewalk", "--no-title", "--no-skills",
        "--no-rules", "--no-context-files", "--offline",
        "--system-prompt", t("rpc_system").."\n"..t("rpc_evidence"),
    }
    -- An unset Carly preference delegates model selection to omp. Keep an
    -- explicit choice intact, including presets and provider-qualified IDs.
    if type(model) == "string" and model:find("%S") then
        table.insert(argv, "--model")
        table.insert(argv, model:match("^%s*(.-)%s*$"))
    end
    child = tern.process.spawn(argv, {
        cwd = tern.plugin.data, split = "lines",
        stdout = function(line, cx)
            if stopped then return end
            local ok, frame = pcall(tern.json.decode, line)
            if ok and type(frame) == "table" then onFrame(frame, cx) end
        end,
        stderr = function() end, -- Never render diagnostics containing provider data.
        exit = function(_, cx)
            fail(t("rpc_exit"), cx)
        end,
    })
    register()
    return client
end

return rpc
