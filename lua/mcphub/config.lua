local M = {}

local SHUTDOWN_DELAY = 5 * 60 * 1000 -- 5 minutes

---@class MCPHub.WorkspaceConfig
---@field enabled boolean Master switch for workspace-specific hubs
---@field look_for string[] Files to search for (in order)
---@field port_range { min: number, max: number } Port range for workspace hubs
---@field reload_on_dir_changed boolean Whether to listen to DirChanged events to reload workspace config
---@field get_port fun(): number | nil Function that determines that returns the port

---@class MCPHub.ConfigOverlay
---@field path string Absolute path of an extra config file, created when missing
---@field ephemeral? boolean Disable every server in this file before spawning a new hub

---@class MCPHub.ApprovalConfig
---@field defer UIDeferConfig? When the confirmation window may take focus
---@field arm_ms integer? Ignore the window's keys until none has been typed into it for this long, in ms; 0: never

---@class MCPHub.Config
local defaults = {
    port = 37373, -- Default port for MCP Hub
    server_url = nil, -- In cases where mcp-hub is hosted somewhere, set this to the server URL e.g `http://mydomain.com:customport` or `https://url_without_need_for_port.com`
    config = vim.fn.expand("~/.config/mcphub/servers.json"), -- Default config location
    -- Extra config files the hub reads after `config` in global mode; later files win per server name.
    -- Each entry is a path or a `MCPHub.ConfigOverlay`.
    ---@type (string|MCPHub.ConfigOverlay)[]
    config_overlays = {},
    shutdown_delay = SHUTDOWN_DELAY, -- Delay before shutting down the mcp-hub
    mcp_request_timeout = 60000, --Timeout for MCP requests in milliseconds, useful for long running tasks
    ---@type table<string, NativeServerDef>
    native_servers = {},
    builtin_tools = {
        ---@type EditSessionConfig
        edit_file = {
            parser = {
                track_issues = true,
                extract_inline_content = true,
            },
            locator = {
                fuzzy_threshold = 0.8,
                enable_fuzzy_matching = true,
            },
            ui = {
                go_to_origin_on_complete = true,
                keybindings = {
                    accept = ".", -- Accept current change
                    reject = ",", -- Reject current change
                    next = "n", -- Next diff
                    prev = "p", -- Previous diff
                    accept_all = "ga", -- Accept all remaining changes
                    reject_all = "gr", -- Reject all remaining changes
                },
                ---@type UIDeferConfig
                defer = { -- When a review may take focus; also governs `write_file`. The defaults open it at once.
                    allow_in_modes = nil, -- Exact mode codes, e.g. { "n" }; nil: any mode
                    chat = false, -- false | "visible" (in the current tab) | "focused": the chat that asked for it
                    settle_ms = 2000, -- Wait this long, in ms, once a held-back review's conditions clear
                    restart_on_input = false, -- Whether a typed key starts the settle period afresh
                },
            },
            feedback = {
                include_parser_feedback = true,
                include_locator_feedback = true,
                include_ui_summary = true,
                ui = {
                    include_session_summary = true,
                    include_final_diff = true,
                    send_diagnostics = true,
                    wait_for_diagnostics = 500,
                    diagnostic_severity = vim.diagnostic.severity.WARN, -- Only show warnings and above by default
                },
            },
        },
        ---@type MCPHub.ApplyEditConfig
        apply_edit = {
            -- Review UI. `apply_edit` drives the same `EditUI` as `edit_file`,
            -- but keeps its own settings instead of inheriting them: since
            -- `edit_file` is soft-deprecated, tying the replacement's config to
            -- it would point users at the tool they are being steered away
            -- from. Only the four fields `EditUI` actually reads are exposed;
            -- its `send_diagnostics` / `wait_for_diagnostics` /
            -- `diagnostic_severity` defaults are inert on this path, because
            -- `apply_edit` reports diagnostics itself.
            ui = {
                auto_navigate = true, -- Move to the next hunk after a decision
                go_to_origin_on_complete = true,
                keybindings = {
                    accept = ".", -- Accept current change
                    reject = ",", -- Reject current change
                    next = "n", -- Next diff
                    prev = "p", -- Previous diff
                    accept_all = "ga", -- Accept all remaining changes
                    reject_all = "gr", -- Reject all remaining changes
                },
                ---@type UIDeferConfig
                defer = { -- When a review may take focus. The defaults open it at once.
                    allow_in_modes = nil, -- Exact mode codes, e.g. { "n" }; nil: any mode
                    chat = false, -- false | "visible" (in the current tab) | "focused": the chat that asked for it
                    settle_ms = 2000, -- Wait this long, in ms, once a held-back review's conditions clear
                    restart_on_input = false, -- Whether a typed key starts the settle period afresh
                },
            },
            -- Per-client ceilings (ms) on the post-write wait for LSP
            -- diagnostics, merged OVER the curated table in
            -- `native/neovim/files/apply_edit/ui_backend.lua`, where the
            -- rationale for each value lives. An entry here overrides exactly
            -- that client, e.g. `{ metals = 8000 }`.
            ---@type table<string, integer>
            lsp_wait_ms = {},
            default_lsp_wait_ms = 1000, -- Ceiling for a client with no curated entry
            diagnostic_context_lines = 10, -- Report diagnostics within N lines of an edited range
        },
        ---@type MCPHub.ExecuteCommandConfig
        execute_command = {
            timeout_default = 30, -- Seconds a command may run when the model passes no `timeout`
            timeout_soft_limit = 600, -- Largest `timeout`, in seconds, that runs without asking you
            capture_bytes = 4 * 1024 * 1024, -- Output kept in memory per stream; the full output goes to a log file
            -- Signals sent to a command's process group before SIGKILL, which always follows: { signal, grace_ms }.
            -- Signals: sigint, sigterm, sighup; each grace within [100, 10000] ms, summing to at most 30000 ms.
            kill_ladder = { { "sigint", 2000 }, { "sigterm", 3000 } },
            nice = 10, -- CPU niceness of commands, within [0, 19] (anything else is clamped); false: Neovim's priority
            oom_score_adj = 1000, -- Linux only: OOM-killer score of commands, so they go before Neovim; false: unchanged
            -- Memory a command's process group uses, in bytes, above which it is terminated; sampled once a second.
            -- Counted as summed PSS on Linux, so pages its processes share count once; elsewhere as summed RSS.
            -- "auto": min(25 % of RAM, 8 GiB); false: no limit.
            memory_limit = "auto",
            refresh_ms = 500, -- How often the progress line above a running command's fold is redrawn, in ms
            keys = {
                cancel = "<LocalLeader>k", -- In a CodeCompanion chat, on a running command's label: cancel that command
                -- In a CodeCompanion chat, on a command's label: show its output; elsewhere the keys do what they did
                output = { "K", "gO" },
            },
        },
        ---@type MCPHub.ViewImageConfig
        view_image = {
            enabled = false, -- Register the `view_image` tool in the `neovim` server; read when the hub starts
        },
        ---@type MCPHub.MermaidConfig
        mermaid = {
            enabled = false, -- Register the `render_mermaid` tool in the `neovim` server; read when the hub starts
            node = "node", -- The `node` executable
            module = nil, -- beautiful-mermaid's `dist/index.js`; nil: in the global npm root of `node`
            rerender_last = 3, -- How many of a chat's latest diagrams are redrawn when its window resizes
            ascii = false, -- Draw with ASCII characters instead of Unicode box drawing
            markers = true, -- Mark edge sources and head-on merges, and draw vertical arrowheads flush
            layers = true, -- Place flowchart nodes on ELK's layers, with lanes for edges spanning several
        },
    },
    --- Custom function to parse json file (e.g `require'json5'.parse` from `https://github.com/Joakker/lua-json5 to parse json5 syntax for .vscode/mcp.json like files)
    ---@type function | nil
    json_decode = nil,
    ---@type boolean | fun(parsed_params: MCPHub.ParsedParams): boolean | nil | string  Function to determine if a call should be auto-approved
    auto_approve = false,
    ---@type MCPHub.ApprovalConfig
    approval = { -- The confirmation window of a call that is not auto-approved. The defaults open it at once.
        ---@type UIDeferConfig
        defer = { -- When the window may take focus
            allow_in_modes = nil, -- Exact mode codes, e.g. { "n" }; nil: any mode
            chat = false, -- false | "visible" (in the current tab) | "focused": the chat that made the call
            settle_ms = 2000, -- Wait this long, in ms, once a held-back window's conditions clear
            restart_on_input = false, -- Whether a typed key starts the settle period afresh
        },
        arm_ms = 0, -- Ignore the window's keys until none has been typed into it for this long, in ms
    },
    auto_toggle_mcp_servers = true, -- Let LLMs start and stop MCP servers automatically
    use_bundled_binary = false, -- Whether to use bundled mcp-hub binary
    ---@type table | fun(context: MCPHub.JobContext): table Global environment variables available to all MCP servers
    global_env = {}, -- Environment variables that will be available to all MCP servers
    ---@type string?
    cmd = nil, -- will be set based on system if not provided
    ---@type table?
    cmdArgs = nil, -- will be set based on system if not provided
    ---@type LogConfig
    log = {
        level = vim.log.levels.ERROR,
        to_file = false,
        file_path = nil,
        prefix = "MCPHub",
    },
    ---@type MCPHub.UIConfig
    ui = {
        window = {},
        wo = {},
    },
    ---@type MCPHub.Extensions.Config
    extensions = {
        avante = {
            enabled = true,
            make_slash_commands = true,
        },
        copilotchat = {
            enabled = true,
            convert_tools_to_functions = true,
            convert_resources_to_functions = true,
            add_mcp_prefix = false,
        },
    },
    ---@type MCPHub.WorkspaceConfig
    workspace = {
        enabled = true, -- Enables workspace-specific hubs
        look_for = { ".mcphub/servers.json", ".vscode/mcp.json", ".cursor/mcp.json" }, -- Files to search for (in order)
        reload_on_dir_changed = true, -- Whether to listen to DirChanged events to reload workspace config
        port_range = { min = 40000, max = 41000 }, -- Port range for workspace hubs
        -- function that determines that returns the port
        --- @type fun(): number | nil
        get_port = nil,
    },
    on_ready = function() end,
    ---@param msg string
    on_error = function(msg) end,
}

---@param opts MCPHub.Config?
---@return MCPHub.Config
function M.setup(opts)
    M.config = vim.tbl_deep_extend("force", defaults, opts or {})
    return M.config
end

return setmetatable(M, {
    __index = function(_, key)
        if key == "setup" then
            return M.setup
        end
        return rawget(M.config, key)
    end,
})
