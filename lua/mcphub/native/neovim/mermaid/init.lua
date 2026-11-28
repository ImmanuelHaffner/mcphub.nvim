--- The `render_mermaid` native tool, which draws a Mermaid diagram in the
--- calling CodeCompanion chat as box art sized to its window. Rendering is
--- beautiful-mermaid's, run by `node`; the model gets a one-line summary only.
local State = require("mcphub.state")
local display = require("mcphub.native.neovim.mermaid.display")
local render = require("mcphub.native.neovim.mermaid.render")

local M = {}

--- User-facing configuration for `render_mermaid`, declared in `mcphub/config.lua`
--- under `builtin_tools.mermaid`.
---
---@class MCPHub.MermaidConfig
---@field enabled boolean? Register the tool in the `neovim` server; read once, when the hub starts
---@field node string? The `node` executable
---@field module string? beautiful-mermaid's `dist/index.js`; nil: in the global npm root of `node`
---@field rerender_last integer? How many of a chat's latest diagrams are redrawn when its window resizes
---@field ascii boolean? Draw with ASCII characters instead of Unicode box drawing

M.DEFAULTS = {
    enabled = false,
    node = "node",
    module = nil,
    rerender_last = display.DEFAULT_RERENDER_LAST,
    ascii = false,
}

---@return MCPHub.MermaidConfig
function M.config()
    local cfg = (State.config.builtin_tools or {}).mermaid or {}
    return vim.tbl_extend("force", M.DEFAULTS, cfg)
end

--- `node` and the library it renders with, or why either is missing. The
--- default module path is the global npm root of `node`'s own prefix, which
--- holds for nvm, Homebrew and the official installers, and costs a stat
--- where `npm root -g` costs a process.
---@return { node: string, module: string }? runtime
---@return string? err
function M.locate()
    local cfg = M.config()
    local node = vim.fn.exepath(cfg.node)
    if node == "" then
        return nil, ("`%s` is not executable"):format(cfg.node)
    end
    local module = cfg.module
        or vim.fs.joinpath(vim.fs.dirname(vim.fs.dirname(node)), "lib/node_modules/beautiful-mermaid/dist/index.js")
    module = vim.fs.normalize(module)
    if not vim.uv.fs_stat(module) then
        return nil,
            ("beautiful-mermaid is not installed at %s; install it with `npm install -g beautiful-mermaid`, or point `builtin_tools.mermaid.module` at its `dist/index.js`"):format(
                module
            )
    end
    return { node = node, module = module }
end

local warned = false

--- Whether the tool is registered: enabled, and able to run. Asked when the
--- `neovim` server registers its tools; an enabled tool that cannot run warns
--- once per session.
---@return boolean
function M.enabled()
    if M.config().enabled ~= true then
        return false
    end
    local runtime, err = M.locate()
    if runtime then
        return true
    end
    if not warned then
        warned = true
        vim.schedule(function()
            vim.notify(("MCPHub: `render_mermaid` is unavailable: %s."):format(err), vim.log.levels.WARN)
        end)
    end
    return false
end

M.input_schema = {
    type = "object",
    properties = {
        source = {
            type = "string",
            description = "The diagram in Mermaid syntax, with its header (e.g. `flowchart TD`) on a line of its own",
        },
    },
    required = { "source" },
}

---@param args table
---@return string?
function M.label(args)
    local source = type(args) == "table" and args.source or nil
    return type(source) == "string" and render.kind(source) or nil
end

--- What the model is told about a drawing shown in the chat.
---@param drawing MCPHub.MermaidDrawing
---@param index integer The variant shown
---@param overflow boolean
---@param width integer The chat's text width
---@return string
function M.summary(drawing, index, overflow, width)
    local variant = drawing.variants[index]
    local size = ("%d×%d characters"):format(variant.width, #variant.lines)
    local how = variant.transposed and " top-down" or ""
    if overflow then
        return ("Drew the %s in the chat%s, %s: wider than the chat's %d columns even at its tightest, so its right side is cut off."):format(
            drawing.kind,
            how,
            size,
            width
        )
    end
    if variant.transposed then
        return ("Drew the %s in the chat top-down instead of left-to-right, to fit the chat's %d columns: %s."):format(
            drawing.kind,
            width,
            size
        )
    end
    return ("Drew the %s in the chat, %s, within the chat's %d columns."):format(drawing.kind, size, width)
end

---@param caller table?
---@return { bufnr: integer }?
local function calling_chat(caller)
    local chat = type(caller) == "table"
        and caller.type == "codecompanion"
        and type(caller.codecompanion) == "table"
        and caller.codecompanion.chat
    if type(chat) == "table" and chat.bufnr and vim.api.nvim_buf_is_valid(chat.bufnr) then
        return chat
    end
end

---@param req ToolRequest
---@param res ToolResponse
function M.handler(req, res)
    local source = req.params.source
    if type(source) ~= "string" or not source:match("%S") then
        return res:error("`source` must hold a Mermaid diagram")
    end
    local runtime, err = M.locate()
    if not runtime then
        ---@cast err string
        return res:error(err)
    end
    local chat = calling_chat(req.caller)
    local width = chat and display.width(chat.bufnr) or display.DEFAULT_WIDTH

    render.render(runtime, source, { ascii = M.config().ascii }, function(drawing, render_err)
        local ok, failure = pcall(function()
            if not drawing then
                return res:error(render_err or "rendering failed")
            end
            local index, overflow = render.pick(drawing, width)
            if chat then
                -- CodeCompanion writes the result line after this returns; `chat_output` then shows the drawing.
                display.stash(source, drawing)
                return res:text(M.summary(drawing, index, overflow, width)):send()
            end
            local variant = drawing.variants[index]
            return res:text(
                ("%s, %d×%d characters:\n\n%s"):format(
                    drawing.kind,
                    variant.width,
                    #variant.lines,
                    table.concat(variant.lines, "\n")
                )
            ):send()
        end)
        if not ok then
            res:error(tostring(failure))
        end
    end)
end

M.definition = {
    name = "render_mermaid",
    description = "Draw a Mermaid diagram in the chat as Unicode box art, sized to the chat window, for the user to see. Supports flowchart, state, sequence, class, ER and xychart diagrams. You receive only a summary of the drawing, not the drawing itself.",
    inputSchema = M.input_schema,
    label = M.label,
    call_noun = "diagram",
    chat_output = display.attach,
    handler = M.handler,
}

return M
