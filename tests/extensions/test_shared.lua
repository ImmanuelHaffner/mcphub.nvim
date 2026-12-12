-- Tests for forced confirmation: the approval gate in mcphub.extensions.shared
-- and its enforcement in NativeServer:call_tool.
--
-- Run with `make test`, or just this file with
-- `make test_file FILE=tests/extensions/test_shared.lua`.
local new_set = MiniTest.new_set
local eq = MiniTest.expect.equality

local NativeServer = require("mcphub.native.utils.server")
local State = require("mcphub.state")
local confirmation = require("mcphub.native.utils.confirmation")
local exec_command = require("mcphub.native.neovim.exec_command")
local native = require("mcphub.native")
local shared = require("mcphub.extensions.shared")

local real = {}

--- Every call that opened the approval window, with the reason it showed.
---@type { forced_reason?: string }[]
local prompts

--- Answer of the stubbed approval window, and the decline reason it returns.
local answer, choice

--- Serve `tool` as the only tool of the native server "fake".
---@param tool table
local function serve(tool)
    native.is_native_server = function(name)
        return name == "fake" and { capabilities = { tools = { tool } } } or nil
    end
end

---@param arguments table
---@return MCPHub.ParsedParams
local function parse(arguments)
    return shared.parse_params(
        { server_name = "fake", tool_name = "execute_command", tool_input = arguments },
        "use_mcp_tool"
    )
end

--- A connected native server whose `execute_command` records the params it
--- was called with instead of running anything.
---@return NativeServer server
---@return table[] calls
local function recording_server()
    local calls = {}
    local tool = vim.tbl_extend("force", exec_command.definition, {
        handler = function(req, res)
            table.insert(calls, req.params)
            return res:text("ran"):send()
        end,
    })
    local server =
        setmetatable({ name = "fake", status = "connected", capabilities = { tools = { tool } } }, NativeServer)
    return server, calls
end

---@param server NativeServer
---@param arguments table
---@return any result
---@return string? err
local function call(server, arguments)
    local result, err, done
    server:call_tool("execute_command", arguments, {
        callback = function(r, e)
            result, err, done = r, e, true
        end,
    })
    assert(vim.wait(1000, function()
        return done
    end, 10))
    return result, err
end

local T = new_set({
    hooks = {
        pre_case = function()
            real.is_native_server = native.is_native_server
            real.is_auto_approved_in_server = shared.is_auto_approved_in_server
            real.show_mcp_tool_prompt = shared.show_mcp_tool_prompt
            real.auto_approve = State.config.auto_approve
            real.builtin_tools = State.config.builtin_tools
            State.config.builtin_tools = nil
            prompts, answer, choice = {}, true, nil
            shared.is_auto_approved_in_server = function()
                return false
            end
            shared.show_mcp_tool_prompt = function(params)
                table.insert(prompts, { forced_reason = params.forced_reason })
                return answer, false, choice
            end
            serve(exec_command.definition)
        end,
        post_case = function()
            native.is_native_server = real.is_native_server
            shared.is_auto_approved_in_server = real.is_auto_approved_in_server
            shared.show_mcp_tool_prompt = real.show_mcp_tool_prompt
            State.config.auto_approve = real.auto_approve
            State.config.builtin_tools = real.builtin_tools
        end,
    },
})

T["gate"] = new_set()

T["gate"]["forces confirmation despite auto_approve = true"] = function()
    State.config.auto_approve = true
    local decision = shared.handle_auto_approval_decision(parse({ command = "true", cwd = "/tmp", timeout = 601 }))
    eq(#prompts, 1)
    eq(prompts[1].forced_reason, "timeout 601 s exceeds the 600 s soft limit")
    eq(decision.approve, true)
end

T["gate"]["forces confirmation despite servers.json autoApprove"] = function()
    shared.is_auto_approved_in_server = function()
        return true
    end
    shared.handle_auto_approval_decision(parse({ command = "true", cwd = "/tmp", timeout = 0 }))
    eq(#prompts, 1)
    eq(prompts[1].forced_reason, "no timeout requested (timeout = 0)")
end

T["gate"]["forces confirmation despite a custom auto_approve function"] = function()
    State.config.auto_approve = function()
        return true
    end
    shared.handle_auto_approval_decision(parse({ command = "true", cwd = "/tmp", timeout = 0 }))
    eq(#prompts, 1)
end

T["gate"]["does not force within the soft limit"] = function()
    State.config.auto_approve = true
    local decision = shared.handle_auto_approval_decision(parse({ command = "true", cwd = "/tmp", timeout = 600 }))
    eq(#prompts, 0)
    eq(decision.approve, true)
end

T["gate"]["declining rejects"] = function()
    State.config.auto_approve = true
    answer = false
    local decision = shared.handle_auto_approval_decision(parse({ command = "true", cwd = "/tmp", timeout = 0 }))
    eq(decision.approve, false)
    eq(decision.error, "User cancelled the operation")
end

T["gate"]["a throwing confirm_if forces confirmation"] = function()
    State.config.auto_approve = true
    serve({
        name = "execute_command",
        confirm_if = function()
            error("boom")
        end,
        handler = function() end,
    })
    shared.handle_auto_approval_decision(parse({}))
    eq(#prompts, 1)
    eq(vim.startswith(prompts[1].forced_reason, "confirm_if failed"), true)
end

T["decline reasons"] = new_set()

T["decline reasons"]["keys are unique and avoid the window's own"] = function()
    local taken = {}
    for _, key in ipairs(require("mcphub.utils.ui").CONFIRM_RESERVED_KEYS) do
        taken[key:lower()] = "reserved"
    end
    for _, reason in ipairs(shared.DECLINE_REASONS) do
        eq({ reason.id, taken[reason.key:lower()] }, { reason.id, nil })
        taken[reason.key:lower()] = reason.id
    end
end

---@param decision_choice MCPHub.ConfirmChoiceResult
---@param arguments? table Defaults to an `ls` in /tmp
---@return string
local function declined_with(decision_choice, arguments)
    answer, choice = false, decision_choice
    local decision = shared.handle_auto_approval_decision(parse(arguments or { command = "ls", cwd = "/tmp" }))
    eq(decision.approve, false)
    return decision.error
end

T["decline reasons"]["each reason's message reaches the LLM"] = function()
    eq(declined_with({ id = "wrong" }), "The user says this command is wrong. Reconsider it before retrying.")
    eq(declined_with({ id = "dont" }), "The user declined to run this command. Do not retry it.")
    eq(declined_with({ id = "scope" }):find("this command's scope is too broad", 1, true) ~= nil, true)
    eq(
        declined_with({ id = "cwd" }),
        "The user says the working directory `/tmp` is wrong for this command. Reconsider `cwd` before retrying."
    )
    eq(declined_with({ id = "ask" }):find("why this command is needed", 1, true) ~= nil, true)
    eq(declined_with({ id = "myself" }):find("will run this command themselves", 1, true) ~= nil, true)
    eq(declined_with({ id = "other", text = "use git mv instead" }), "The user declined: use git mv instead")
    eq(#prompts, 7)
end

T["decline reasons"]["other tools are a call"] = function()
    serve({ name = "execute_command", handler = function() end })
    eq(declined_with({ id = "wrong" }), "The user says this call is wrong. Reconsider it before retrying.")
end

---@param parsed MCPHub.ParsedParams
---@return table<string, string> labels by id
local function offered(parsed)
    local labels = {}
    for _, c in ipairs(shared.decline_choices(parsed)) do
        labels[c.id] = c.label
    end
    return labels
end

T["decline reasons"]["Wrong cwd only for tools that declare cwd_param"] = function()
    local labels = offered(parse({ command = "ls", cwd = "/tmp" }))
    eq(labels.cwd, "Wrong cwd")
    eq(labels.wrong, "Wrong command")

    serve({ name = "execute_command", handler = function() end })
    labels = offered(parse({ command = "ls", cwd = "/tmp" }))
    eq(labels.cwd, nil)
    eq(labels.wrong, "Wrong call")
    -- Neither timeout reason is offered without a `timeout` argument, nor the chat scope without a scope.
    eq(vim.tbl_count(labels), #shared.DECLINE_REASONS - 4)
end

T["decline reasons"]["Timeout too high only when the call passes a timeout"] = function()
    eq(offered(parse({ command = "ls", cwd = "/tmp", timeout = 1800 })).timeout, "Timeout too high")
    eq(offered(parse({ command = "ls", cwd = "/tmp", timeout = 60 })).timeout, "Timeout too high")
    eq(offered(parse({ command = "ls", cwd = "/tmp" })).timeout, nil)
    eq(offered(parse({ command = "ls", cwd = "/tmp", timeout = vim.NIL })).timeout, nil)

    serve({ name = "execute_command", handler = function() end })
    eq(offered(parse({ command = "ls", cwd = "/tmp", timeout = 1800 })).timeout, nil)
end

T["decline reasons"]["Run with the soft limit only beyond it"] = function()
    eq(offered(parse({ command = "ls", cwd = "/tmp", timeout = 601 })).clamp, "Run with 600 s")
    eq(offered(parse({ command = "ls", cwd = "/tmp", timeout = 0 })).clamp, "Run with 600 s")
    eq(offered(parse({ command = "ls", cwd = "/tmp", timeout = 600 })).clamp, nil)
    eq(offered(parse({ command = "ls", cwd = "/tmp" })).clamp, nil)

    State.config.builtin_tools = { execute_command = { timeout_soft_limit = 300 } }
    eq(offered(parse({ command = "ls", cwd = "/tmp", timeout = 301 })).clamp, "Run with 300 s")
end

T["decline reasons"]["Run with the soft limit approves clamped arguments"] = function()
    State.config.auto_approve = true
    answer, choice = false, { id = "clamp" }
    local parsed = parse({ command = "true", cwd = "/tmp", timeout = 1800 })
    local decision = shared.handle_auto_approval_decision(parsed)
    eq(decision, {
        approve = true,
        arguments = { command = "true", cwd = "/tmp", timeout = 600, _clamped_from = 1800 },
    })
    eq(parsed.arguments.timeout, 1800)

    -- The clamped call is within the soft limit, so it needs no grant.
    local server, calls = recording_server()
    eq(select(2, call(server, decision.arguments)), nil)
    eq(calls[1].timeout, 600)
end

T["decline reasons"]["Timeout too high quotes the declined timeout"] = function()
    eq(
        declined_with({ id = "timeout" }, { command = "ls", cwd = "/tmp", timeout = 1800 }),
        "The user declined `timeout = 1800` s (soft limit 600 s). Retry with a lower `timeout`, or narrow or split the command."
    )
end

T["decline reasons"]["the approval window offers them"] = function()
    shared.show_mcp_tool_prompt = real.show_mcp_tool_prompt
    local ui = require("mcphub.utils.ui")
    local confirm = ui.confirm
    local seen
    ui.confirm = function(_, opts)
        seen = opts.choices
        return false, false, { id = "dont" }
    end
    local ok, err = pcall(function()
        eq(declined_with({ id = "dont" }), "The user declined to run this command. Do not retry it.")
    end)
    ui.confirm = confirm
    assert(ok, err)
    eq(seen, shared.decline_choices(parse({ command = "ls", cwd = "/tmp" })))
end

T["approval events"] = new_set()

--- Show the real approval window over a stubbed `ui.confirm`, and collect the approval events it fires.
---@param context? { chat?: table }
---@return table<string, table> data by event name
local function approval_events(context)
    shared.show_mcp_tool_prompt = real.show_mcp_tool_prompt
    local ui = require("mcphub.utils.ui")
    local confirm = ui.confirm
    ui.confirm = function()
        return true, false, nil
    end
    local seen = {}
    local id = vim.api.nvim_create_autocmd("User", {
        pattern = { "MCPHubApprovalWindowOpened", "MCPHubApprovalWindowClosed" },
        callback = function(args)
            seen[args.match] = args.data
        end,
    })
    local ok, err = pcall(function()
        local params = shared.parse_params(
            { server_name = "fake", tool_name = "execute_command", tool_input = { command = "ls", cwd = "/tmp" } },
            "use_mcp_tool",
            context
        )
        shared.show_mcp_tool_prompt(params)
        -- `utils.fire` schedules the events.
        assert(vim.wait(1000, function()
            return seen.MCPHubApprovalWindowClosed ~= nil
        end, 10))
    end)
    ui.confirm = confirm
    vim.api.nvim_del_autocmd(id)
    assert(ok, err)
    return seen
end

T["approval events"]["name the chat the call came from"] = function()
    local seen = approval_events({ chat = { bufnr = 42 } })
    eq(seen.MCPHubApprovalWindowOpened.chat_bufnr, 42)
    eq(seen.MCPHubApprovalWindowClosed.chat_bufnr, 42)
    eq(seen.MCPHubApprovalWindowClosed.confirmed, true)
end

T["approval events"]["name no chat outside one"] = function()
    local seen = approval_events()
    eq(seen.MCPHubApprovalWindowOpened.chat_bufnr, nil)
    eq(seen.MCPHubApprovalWindowOpened.tool_name, "execute_command")
end

T["waiting for focus"] = new_set()

--- Ask for approval from a chat no window shows, under `approval`, over a stubbed `ui.confirm`.
--- `run()` drives it to its end: the decision, the windows opened, the rows shown, the events fired.
---@param approval table `State.config.approval` for the call
---@param drive fun(probe: table) Acts while the approval waits
---@return table probe
local function waiting_approval(approval, drive)
    local async = require("plenary.async")
    local ui = require("mcphub.utils.ui")
    local confirm, saved = ui.confirm, State.config.approval
    local chat = vim.api.nvim_create_buf(false, true)
    local previous = vim.api.nvim_get_current_buf()
    local probe = { chat = chat, confirms = {}, rows = {}, events = {}, gates = {} }
    shared.show_mcp_tool_prompt = real.show_mcp_tool_prompt
    State.config.approval = approval
    ui.confirm = function(_, opts)
        table.insert(probe.confirms, opts)
        return true, false, nil
    end
    local id = vim.api.nvim_create_autocmd("User", {
        pattern = { "MCPHubApprovalWindowOpened", "MCPHubApprovalWindowClosed" },
        callback = function(args)
            probe.events[args.match] = args.data
        end,
    })
    local ok, err = pcall(function()
        local parsed = shared.parse_params(
            { server_name = "fake", tool_name = "execute_command", tool_input = { command = "ls", cwd = "/tmp" } },
            "use_mcp_tool",
            { chat = { bufnr = chat } }
        )
        async.run(function()
            probe.decision = shared.handle_auto_approval_decision(parsed, {
                show_pending = function(row)
                    local entry = { row = row, removed = false }
                    table.insert(probe.rows, entry)
                    return {
                        remove = function()
                            entry.removed = true
                        end,
                    }
                end,
                on_gate = function(handle)
                    table.insert(probe.gates, handle)
                end,
            })
        end)
        drive(probe)
        assert(
            vim.wait(1000, function()
                return probe.decision ~= nil and probe.events.MCPHubApprovalWindowClosed ~= nil
            end, 10),
            "the approval never ended"
        )
    end)
    ui.confirm, State.config.approval = confirm, saved
    vim.api.nvim_del_autocmd(id)
    vim.api.nvim_win_set_buf(0, previous)
    vim.api.nvim_buf_delete(chat, { force = true })
    assert(ok, err)
    return probe
end

---@param entry { row: table }
---@return string
local function row_text(entry)
    return table.concat(
        vim.tbl_map(function(chunk)
            return chunk[1]
        end, entry.row.render(vim.uv.now())),
        ""
    )
end

local FOCUSED = { defer = { chat = "focused", settle_ms = 0 }, arm_ms = 300 }

T["waiting for focus"]["opens the window only once the chat has focus"] = function()
    local probe = waiting_approval(FOCUSED, function(p)
        vim.wait(50, function()
            return p.events.MCPHubApprovalWindowOpened ~= nil
        end, 10)
        -- The chat waits on the user from the start, though no window is open yet.
        eq(p.events.MCPHubApprovalWindowOpened.chat_bufnr, p.chat)
        eq(#p.confirms, 0)
        eq(#p.rows, 1)
        eq(row_text(p.rows[1]):find("approve execute_command on fake", 1, true) ~= nil, true)
        eq(row_text(p.rows[1]):find("chat hidden", 1, true) ~= nil, true)
        vim.api.nvim_win_set_buf(0, p.chat)
    end)
    eq(#probe.confirms, 1)
    eq(probe.confirms[1].arm_ms, 300)
    eq(probe.rows[1].removed, true)
    eq(probe.decision.approve, true)
    eq(probe.events.MCPHubApprovalWindowClosed.confirmed, true)
end

T["waiting for focus"]["a stopped turn gives the approval up without a window"] = function()
    local probe = waiting_approval(FOCUSED, function(p)
        eq(#p.gates, 1)
        p.gates[1]:cancel("Stopped by the user.")
    end)
    eq(#probe.confirms, 0)
    eq(probe.rows[1].removed, true)
    eq(probe.decision, { error = "Stopped by the user.", approve = false })
    eq(probe.events.MCPHubApprovalWindowClosed.gave_up, "Stopped by the user.")
    eq(probe.events.MCPHubApprovalWindowClosed.cancelled, true)
end

T["waiting for focus"]["the defaults open the window at once"] = function()
    local probe = waiting_approval({}, function() end)
    eq(#probe.confirms, 1)
    eq(#probe.rows, 0)
    eq(#probe.gates, 0)
    eq(probe.confirms[1].arm_ms, nil)
end

T["enforcement"] = new_set()

T["enforcement"]["refuses an exemption the gate never approved"] = function()
    local server, calls = recording_server()
    for _, timeout in ipairs({ 0, 601, math.huge }) do
        local _, err = call(server, { command = "true", cwd = "/tmp", timeout = timeout })
        eq(err ~= nil and err:find("needs the user's confirmation", 1, true) ~= nil, true)
    end
    eq(#calls, 0)
end

T["enforcement"]["runs a call within the soft limit without a grant"] = function()
    local server, calls = recording_server()
    local _, err = call(server, { command = "true", cwd = "/tmp", timeout = 600 })
    eq(err, nil)
    eq(#calls, 1)
end

T["enforcement"]["runs the exact arguments the gate approved, once"] = function()
    local server, calls = recording_server()
    State.config.auto_approve = true
    local parsed = parse({ command = "true", cwd = "/tmp", timeout = 0 })
    eq(shared.handle_auto_approval_decision(parsed).approve, true)

    eq(select(2, call(server, vim.deepcopy(parsed.arguments))) ~= nil, true)
    eq(select(2, call(server, parsed.arguments)), nil)
    eq(select(2, call(server, parsed.arguments)) ~= nil, true)
    eq(#calls, 1)
end

T["enforcement"]["a declined call stays refused"] = function()
    local server, calls = recording_server()
    State.config.auto_approve = true
    answer = false
    local parsed = parse({ command = "true", cwd = "/tmp", timeout = 0 })
    shared.handle_auto_approval_decision(parsed)
    eq(select(2, call(server, parsed.arguments)) ~= nil, true)
    eq(#calls, 0)
end

T["enforcement"]["a manual grant is honoured"] = function()
    local server, calls = recording_server()
    local arguments = { command = "true", cwd = "/tmp", timeout = 0 }
    confirmation.grant(arguments)
    eq(select(2, call(server, arguments)), nil)
    eq(#calls, 1)
end

return T
