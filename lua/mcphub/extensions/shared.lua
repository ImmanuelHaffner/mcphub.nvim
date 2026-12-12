local M = {}
local NuiLine = require("mcphub.utils.nuiline")
local State = require("mcphub.state")
local Text = require("mcphub.utils.text")
local async = require("plenary.async")
local confirmation = require("mcphub.native.utils.confirmation")
local focus_gate = require("mcphub.native.neovim.files.edit_file.focus_gate")
local native = require("mcphub.native")
local ui_utils = require("mcphub.utils.ui")
local utils = require("mcphub.utils")

---@class MCPHub.ApprovalHooks What a chat offers the approval window while it waits for focus
---@field show_pending (fun(row: table): { remove: fun() }?)? Draws the waiting approval's row in the chat
---@field on_gate (fun(handle: MCPHub.FocusGate.Handle))? Receives the gate, so that stopping the turn cancels it

---@class MCPHub.ParsedParams
---@field errors string[] List of errors encountered during parsing
---@field action MCPHub.ActionType Action type, either "use_mcp_tool" or "access_mcp_resource"
---@field server_name string Name of the server to call the tool/resource on
---@field tool_name string Name of the tool to call (nil for resources)
---@field arguments table Input arguments for the tool call (empty table for resources)
---@field uri string URI of the resource to access (nil for tools)
---@field is_auto_approved_in_server boolean Whether the tool autoApproved in the servers.json
---@field needs_confirmation_window boolean Whether the tool call needs a confirmation window
---@field forced_reason string? Why the call must be confirmed whatever the auto-approve settings say
---@field forced_scope string? A directory the user may approve for the rest of the chat instead of the one call
---@field chat table? The CodeCompanion chat that made the call

---@class MCPHub.ToolCallArgs
---@field server_name string Name of the server to call the tool on.
---@field tool_name string Name of the tool to call.
---@field tool_input table | string Input for the tool call. Must be an object for `use_mcp_tool` action.

---@class MCPHub.ResourceAccessArgs
---@field server_name string Name of the server to call the resource on.
---@field uri string URI of the resource to access.

---@param server_name string Name of the server to check
---@param tool_name string Name of the tool to check
---@return boolean Whether the tool is auto-approved in the server
function M.is_auto_approved_in_server(server_name, tool_name)
    local config_manager = require("mcphub.utils.config_manager")
    local server_config = config_manager.get_server_config(server_name) or {}
    local auto_approve = server_config.autoApprove
    if not auto_approve then
        return false
    end
    -- If autoApprove is true, approve everything for this server
    if auto_approve == true then
        return true
    end
    -- If autoApprove is an array, check if tool is in the list
    if type(auto_approve) == "table" and vim.islist(auto_approve) then
        return vim.tbl_contains(auto_approve, tool_name)
    end
    return false
end

---@param params MCPHub.ToolCallArgs | MCPHub.ResourceAccessArgs
---@param action_name MCPHub.ActionType
---@param ctx? MCPHub.ConfirmationContext The caller, so a tool can scope its forced confirmation to the chat
---@return MCPHub.ParsedParams
function M.parse_params(params, action_name, ctx)
    params = params or {}

    local server_name = params.server_name
    local tool_name = params.tool_name
    local uri = params.uri
    local arguments = params.tool_input or {}
    if type(arguments) == "string" then
        local json_ok, decode_result = utils.json_decode(arguments or "{}")
        if json_ok then
            arguments = decode_result or {}
        else
            arguments = {}
        end
    end
    local errors = {}
    if not vim.tbl_contains({ "use_mcp_tool", "access_mcp_resource" }, action_name) then
        table.insert(errors, "Action must be one of `use_mcp_tool` or `access_mcp_resource`")
    end
    if not server_name then
        table.insert(errors, "server_name is required")
    end
    if action_name == "use_mcp_tool" and not tool_name then
        table.insert(errors, "tool_name is required")
    end
    if action_name == "use_mcp_tool" and type(arguments) ~= "table" then
        table.insert(errors, "tool_input must be an object")
    end

    if action_name == "access_mcp_resource" and not uri then
        table.insert(errors, "uri is required")
    end

    local forced_reason, forced_scope
    if action_name == "use_mcp_tool" then
        forced_reason, forced_scope = M.forced_confirmation_reason(server_name, tool_name, arguments, ctx)
    end

    return {
        errors = errors,
        action = action_name or "nil",
        server_name = server_name or "nil",
        tool_name = tool_name or "nil",
        arguments = arguments or {},
        uri = uri or "nil",
        needs_confirmation_window = M.needs_confirmation_window(server_name, tool_name),
        is_auto_approved_in_server = M.is_auto_approved_in_server(server_name, tool_name),
        forced_reason = forced_reason,
        forced_scope = forced_scope,
        chat = ctx and ctx.chat,
    }
end

--- The definition of a native tool, or nil for anything else (remote tools, resources).
---@param server_name string?
---@param tool_name string?
---@return MCPTool?
function M.find_native_tool(server_name, tool_name)
    local server = server_name and native.is_native_server(server_name)
    if not server then
        return nil
    end
    for _, tool in ipairs(server.capabilities.tools) do
        if tool.name == tool_name then
            return tool
        end
    end
    return nil
end

--- Why the call must be confirmed whatever the auto-approve settings say, if
--- its native tool declares `confirm_if` and objects to these arguments, and
--- the directory the user may approve for the chat instead.
---@param server_name string?
---@param tool_name string?
---@param arguments table
---@param ctx? MCPHub.ConfirmationContext
---@return string? reason
---@return string? scope
function M.forced_confirmation_reason(server_name, tool_name, arguments, ctx)
    local tool = M.find_native_tool(server_name, tool_name)
    if not tool then
        return nil
    end
    return confirmation.reason(tool, arguments, ctx)
end

---@class MCPHub.DeclineContext
---@field noun string The tool's `call_noun`, or "call"
---@field tool table The native tool definition, or an empty table
---@field arguments table
---@field timeout? any The call's `timeout_param` argument, nil when absent
---@field soft_limit? number The tool's `timeout_soft_limit()`
---@field text? string Free text from an `input` reason
---@field scope? string The directory the call's tool offers to approve for the chat
---@field chat? table The CodeCompanion chat that made the call

---@class MCPHub.DeclineReason
---@field id string
---@field key string Hard-coded so muscle memory carries across tools; never reused
---@field label string|fun(ctx: MCPHub.DeclineContext): string A string may contain one `%s` for the noun
---@field input? boolean
---@field requires? string A condition from `CONDITIONS`, or else a tool field; without it the reason is not offered
---@field message? fun(ctx: MCPHub.DeclineContext): string What the LLM is told when the reason declines
---@field approves? boolean The reason approves the call, with `arguments(ctx)` instead of the call's
---@field arguments? fun(ctx: MCPHub.DeclineContext): table
---@field on_approve? fun(ctx: MCPHub.DeclineContext) Run when the reason approves, before the call

---@param v any
---@return string
local function quote_number(v)
    return type(v) == "number" and ("%g"):format(v) or vim.inspect(v)
end

--- Reasons the user can give for declining a call, in display order.
---@type MCPHub.DeclineReason[]
M.DECLINE_REASONS = {
    {
        id = "wrong",
        key = "w",
        label = "Wrong %s",
        message = function(ctx)
            return ("The user says this %s is wrong. Reconsider it before retrying."):format(ctx.noun)
        end,
    },
    {
        id = "dont",
        key = "d",
        label = "Don't execute",
        message = function(ctx)
            return ("The user declined to run this %s. Do not retry it."):format(ctx.noun)
        end,
    },
    {
        id = "scope",
        key = "s",
        label = "Scope too broad",
        message = function(ctx)
            return ("The user says this %s's scope is too broad. Narrow it (paths, filters, limits) and retry."):format(
                ctx.noun
            )
        end,
    },
    {
        id = "cwd",
        key = "x",
        label = "Wrong cwd",
        requires = "cwd_param",
        message = function(ctx)
            local param = ctx.tool.cwd_param
            return ("The user says the working directory `%s` is wrong for this %s. Reconsider `%s` before retrying."):format(
                tostring(ctx.arguments[param]),
                ctx.noun,
                param
            )
        end,
    },
    {
        id = "ask",
        key = "a",
        label = "Ask first",
        message = function(ctx)
            return ("The user wants to know why this %s is needed. Explain your reasoning and wait for their go-ahead before retrying."):format(
                ctx.noun
            )
        end,
    },
    {
        id = "myself",
        key = "m",
        label = "I'll run it myself",
        message = function(ctx)
            return ("The user will run this %s themselves. Do not retry it; wait for them to report back."):format(
                ctx.noun
            )
        end,
    },
    {
        id = "timeout",
        key = "t",
        label = "Timeout too high",
        requires = "timeout_given",
        message = function(ctx)
            local param = ctx.tool.timeout_param
            return ("The user declined `%s = %s` s%s. Retry with a lower `%s`, or narrow or split the %s."):format(
                param,
                quote_number(ctx.timeout),
                ctx.soft_limit and (" (soft limit %g s)"):format(ctx.soft_limit) or "",
                param,
                ctx.noun
            )
        end,
    },
    {
        id = "clamp",
        key = "r",
        label = function(ctx)
            return ("Run with %g s"):format(ctx.soft_limit)
        end,
        requires = "over_soft_limit",
        approves = true,
        arguments = function(ctx)
            return vim.tbl_extend(
                "force",
                ctx.arguments,
                { [ctx.tool.timeout_param] = ctx.soft_limit, _clamped_from = ctx.timeout }
            )
        end,
    },
    {
        id = "allow_scope",
        key = "f",
        label = function(ctx)
            return ("Allow %s for this chat"):format(vim.fn.fnamemodify(ctx.scope, ":~"))
        end,
        requires = "scope_offered",
        approves = true,
        arguments = function(ctx)
            return ctx.arguments
        end,
        on_approve = function(ctx)
            confirmation.allow_scope(ctx.chat, ctx.scope)
            confirmation.grant(ctx.arguments)
        end,
    },
    {
        id = "other",
        key = "o",
        label = "Other…",
        input = true,
        message = function(ctx)
            return "The user declined: " .. ctx.text
        end,
    },
}

--- Conditions a reason can require that depend on the call, not only on the
--- tool's declarations. A `requires` not listed here names a tool field.
---@type table<string, fun(ctx: MCPHub.DeclineContext): boolean>
local CONDITIONS = {
    timeout_given = function(ctx)
        return ctx.timeout ~= nil
    end,
    over_soft_limit = function(ctx)
        local t = ctx.timeout
        return type(t) == "number" and ctx.soft_limit ~= nil and (t == 0 or t > ctx.soft_limit)
    end,
    -- Without a chat there is nowhere to remember the directory
    scope_offered = function(ctx)
        return ctx.scope ~= nil and ctx.chat ~= nil
    end,
}

---@param id string
---@return MCPHub.DeclineReason?
local function find_reason(id)
    for _, reason in ipairs(M.DECLINE_REASONS) do
        if reason.id == id then
            return reason
        end
    end
end

---@param parsed_params MCPHub.ParsedParams
---@return MCPHub.DeclineContext
local function decline_context(parsed_params)
    local tool = M.find_native_tool(parsed_params.server_name, parsed_params.tool_name) or {}
    local arguments = parsed_params.arguments or {}
    local timeout = tool.timeout_param and arguments[tool.timeout_param]
    return {
        noun = tool.call_noun or "call",
        tool = tool,
        arguments = arguments,
        timeout = timeout ~= vim.NIL and timeout or nil,
        soft_limit = tool.timeout_soft_limit and tool.timeout_soft_limit(),
        scope = parsed_params.forced_scope,
        chat = parsed_params.chat,
    }
end

---@param reason MCPHub.DeclineReason
---@param ctx MCPHub.DeclineContext
---@return boolean
local function offered(reason, ctx)
    if not reason.requires then
        return true
    end
    local condition = CONDITIONS[reason.requires]
    if condition then
        return condition(ctx)
    end
    return ctx.tool[reason.requires] ~= nil
end

--- The decline choices the approval window offers for this call.
---@param parsed_params MCPHub.ParsedParams
---@return MCPHub.ConfirmChoice[]
function M.decline_choices(parsed_params)
    local ctx = decline_context(parsed_params)
    local choices = {}
    for _, reason in ipairs(M.DECLINE_REASONS) do
        if offered(reason, ctx) then
            table.insert(choices, {
                key = reason.key,
                id = reason.id,
                input = reason.input,
                label = type(reason.label) == "function" and reason.label(ctx) or reason.label:format(ctx.noun),
            })
        end
    end
    return choices
end

--- What the LLM is told when the user declines with `choice`.
---@param choice MCPHub.ConfirmChoiceResult
---@param parsed_params MCPHub.ParsedParams
---@return string
function M.decline_message(choice, parsed_params)
    local reason = find_reason(choice.id)
    if not reason or not reason.message then
        return "User cancelled the operation"
    end
    local ctx = decline_context(parsed_params)
    ctx.text = choice.text
    return reason.message(ctx)
end

--- For some built-in tools, we already show interactive diffs, before confirmation.
---@param server_name string Name of the server
---@param tool_name string Name of the tool to check
function M.needs_confirmation_window(server_name, tool_name)
    local server = native.is_native_server(server_name)
    if not server then
        return true
    end
    for _, tool in ipairs(server.capabilities.tools) do
        if tool.name == tool_name and tool.needs_confirmation_window == false then
            return false
        end
    end
    return true
end
---@param arguments MCPPromptArgument[]
---@param callback fun(values: string[])
function M.collect_arguments(arguments, callback)
    local values = {}
    local should_proceed = true

    local function collect_input(index)
        if index > #arguments and should_proceed then
            callback(values)
            return
        end

        local arg = arguments[index]
        local title = string.format("%s %s", arg.name, arg.required and "(required)" or "")
        local default = arg.default or ""

        local function submit_input(input)
            if arg.required and (input == nil or input == "") then
                vim.notify("Value for " .. arg.name .. " is required", vim.log.levels.ERROR)
                should_proceed = false
                return
            end

            values[arg.name] = input
            collect_input(index + 1)
        end

        local function cancel_input()
            if arg.required then
                vim.notify("Value for " .. arg.name .. " is required", vim.log.levels.ERROR)
                should_proceed = false
                return
            end
            values[arg.name] = nil
            collect_input(index + 1)
        end
        ui_utils.multiline_input(title, default, submit_input, { on_cancel = cancel_input })
    end

    if #arguments > 0 then
        vim.defer_fn(function()
            collect_input(1)
        end, 0)
    else
        callback(values)
    end
end

---Create the confirmation prompt for mcp tool
---@param params MCPHub.ParsedParams
---@return string
function M.get_mcp_tool_prompt(params)
    local action_name = params.action
    local server_name = params.server_name
    local tool_name = params.tool_name
    local uri = params.uri
    local arguments = params.arguments or {}

    local args = ""
    for k, v in pairs(arguments) do
        args = args .. k .. ":\n "
        if type(v) == "string" then
            local lines = vim.split(v, "\n")
            for _, line in ipairs(lines) do
                args = args .. line .. "\n"
            end
        else
            args = args .. vim.inspect(v) .. "\n"
        end
    end
    local msg = ""
    if action_name == "use_mcp_tool" then
        msg = string.format(
            [[Do you want to run the `%s` tool on the `%s` mcp server with arguments:
%s]],
            tool_name,
            server_name,
            args
        )
    elseif action_name == "access_mcp_resource" then
        msg = string.format("Do you want to access the resource `%s` on the `%s` server?", uri, server_name)
    end
    return msg
end

--- Wait until the approval window may take focus, as `approval.defer` configures.
--- Must run in a coroutine unless `approval.defer` is inert.
---@param params MCPHub.ParsedParams
---@param hooks MCPHub.ApprovalHooks?
---@return string? gave_up Why the approval was given up before its window opened
local function wait_for_focus(params, hooks)
    local approval = State.config and State.config.approval or {}
    local config = focus_gate.resolve(approval.defer)
    if focus_gate.inert(config) then
        return nil
    end
    hooks = hooks or {}
    local chat_bufnr = params.chat and params.chat.bufnr
    if not (type(chat_bufnr) == "number" and vim.api.nvim_buf_is_valid(chat_bufnr)) then
        chat_bufnr = nil
    end
    local is_tool = params.action == "use_mcp_tool"
    local label = {
        name = ("approve %s on %s"):format(is_tool and params.tool_name or params.uri, params.server_name),
    }

    return async.wrap(function(done)
        local row
        local function finish(reason)
            if row then
                row.remove()
            end
            done(reason)
        end
        local gate
        gate = focus_gate.wait({
            config = config,
            chat_bufnr = chat_bufnr,
            chat_gone = "The chat that made this call was closed.",
        }, function()
            finish(nil)
        end, finish)
        if gate.waiting then
            if hooks.show_pending then
                row = hooks.show_pending({
                    render = function(now)
                        return gate.state and focus_gate.render(gate.state, label, now) or {}
                    end,
                })
            end
            if hooks.on_gate then
                hooks.on_gate(gate)
            end
        end
    end, 1)()
end

---@param params MCPHub.ParsedParams
---@param hooks MCPHub.ApprovalHooks?
---@return boolean confirmed
---@return boolean cancelled
---@return MCPHub.ConfirmChoiceResult? choice The decline reason the user picked, if any
---@return string? gave_up Why the approval was given up before its window opened
function M.show_mcp_tool_prompt(params, hooks)
    local action_name = params.action
    local server_name = params.server_name
    local tool_name = params.tool_name
    local uri = params.uri
    local arguments = params.arguments or {}

    local lines = {}
    local is_tool = action_name == "use_mcp_tool"

    -- Header as a question
    local header_line = NuiLine()
    header_line:append(Text.icons.event, Text.highlights.warn)
    header_line:append(" Do you want to ", Text.highlights.text)
    if is_tool then
        header_line:append("call ", Text.highlights.text)
        header_line:append(tool_name, Text.highlights.warn_italic)
    else
        header_line:append("access ", Text.highlights.text)
        header_line:append(uri, Text.highlights.link)
    end
    header_line:append(" on ", Text.highlights.text)
    header_line:append(server_name, Text.highlights.success_italic)
    header_line:append("?", Text.highlights.text)
    table.insert(lines, header_line)

    if params.forced_reason then
        local reason_line = NuiLine()
        reason_line:append(Text.icons.warn .. " Confirmation required: ", Text.highlights.warn)
        reason_line:append(params.forced_reason, Text.highlights.warn_italic)
        table.insert(lines, reason_line)
    end

    -- Parameters section
    if is_tool and next(arguments) then
        table.insert(lines, NuiLine():append(""))

        for key, value in pairs(arguments) do
            -- Parameter name
            local param_name_line = NuiLine()
            param_name_line:append(Text.icons.param, Text.highlights.info)
            param_name_line:append(" " .. key .. ":", Text.highlights.json_property)
            table.insert(lines, param_name_line)

            -- Parameter value
            local function add_value_lines(val)
                if type(val) == "string" then
                    local value_lines = val:find("\n") and vim.split(val, "\n", { plain = true })
                        or { '"' .. val .. '"' }
                    for _, line in ipairs(value_lines) do
                        local value_line = NuiLine()
                        value_line:append("    " .. line, Text.highlights.json_string)
                        table.insert(lines, value_line)
                    end
                elseif type(val) == "boolean" then
                    local value_line = NuiLine()
                    value_line:append("    " .. tostring(val), Text.highlights.json_boolean)
                    table.insert(lines, value_line)
                elseif type(val) == "number" then
                    local value_line = NuiLine()
                    value_line:append("    " .. tostring(val), Text.highlights.json_number)
                    table.insert(lines, value_line)
                else
                    for _, line in ipairs(vim.split(vim.inspect(val), "\n", { plain = true })) do
                        local value_line = NuiLine()
                        value_line:append("    " .. line, Text.highlights.muted)
                        table.insert(lines, value_line)
                    end
                end
            end

            add_value_lines(value)
            table.insert(lines, NuiLine():append(""))
        end
    end

    -- The chat the call came from, so that a listener can tell which chat waits on the user; nil outside a chat.
    local chat_bufnr = params.chat and params.chat.bufnr

    -- Fired before the wait for focus, since the call waits on the user from here on.
    utils.fire("MCPHubApprovalWindowOpened", {
        action = action_name,
        chat_bufnr = chat_bufnr,
        server_name = server_name,
        tool_name = tool_name,
        uri = uri,
        arguments = arguments,
    })
    local confirmed, cancelled, choice = false, true, nil
    local gave_up = wait_for_focus(params, hooks)
    if not gave_up then
        confirmed, cancelled, choice = require("mcphub.utils.ui").confirm(lines, {
            min_width = 70,
            max_width = 100,
            choices = M.decline_choices(params),
            arm_ms = State.config and State.config.approval and State.config.approval.arm_ms,
        })
    end
    -- Fire event after user makes decision
    utils.fire("MCPHubApprovalWindowClosed", {
        action = action_name,
        chat_bufnr = chat_bufnr,
        server_name = server_name,
        tool_name = tool_name,
        uri = uri,
        arguments = arguments,
        confirmed = confirmed,
        cancelled = cancelled,
        gave_up = gave_up,
    })

    return confirmed, cancelled, choice, gave_up
end

---@param parsed_params MCPHub.ParsedParams
---@param hooks MCPHub.ApprovalHooks? Passed to the approval window
---@return {error?:string, approve:boolean, arguments?:table} decision `arguments` replaces the call's when set
function M.handle_auto_approval_decision(parsed_params, hooks)
    local auto_approve = State.config.auto_approve or false
    local status = { approve = false, error = nil }
    --- If user has a custom function that decides whether to auto-approve
    --- call that with params + saved autoApprove state as is_auto_approved_in_server field
    if type(auto_approve) == "function" then
        local ok, res = pcall(auto_approve, parsed_params)
        if not ok or type(res) == "string" then
            --- If auto_approve function throws an error, or returns a string, treat it as an error
            status = { approve = false, error = res }
        elseif type(res) == "boolean" then
            --- If auto_approve function returns a boolean, use that as the decision
            status = { approve = res, error = nil }
        end
    elseif type(auto_approve) == "boolean" then
        status = { approve = auto_approve, error = nil }
    end

    -- Check if auto-approval is enabled in servers.json
    if parsed_params.is_auto_approved_in_server then
        status = { approve = true, error = nil }
    end

    if status.error then
        return { error = status.error or "Something went wrong with auto-approval", approve = false }
    end

    if parsed_params.forced_reason or (status.approve == false and parsed_params.needs_confirmation_window) then
        local confirmed, _, choice, gave_up = M.show_mcp_tool_prompt(parsed_params, hooks)
        if gave_up then
            return { error = gave_up, approve = false }
        end
        if confirmed and parsed_params.forced_reason then
            confirmation.grant(parsed_params.arguments)
        end
        if choice then
            local reason = find_reason(choice.id)
            if reason and reason.approves then
                local ctx = decline_context(parsed_params)
                if reason.on_approve then
                    reason.on_approve(ctx)
                end
                return { approve = true, arguments = reason.arguments(ctx) }
            end
            return { error = M.decline_message(choice, parsed_params), approve = false }
        end
        return { error = not confirmed and "User cancelled the operation", approve = confirmed }
    end
    return status
end

return M
