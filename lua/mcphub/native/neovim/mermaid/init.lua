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
---@field markers boolean? Mark edge sources and head-on merges, and draw vertical arrowheads flush with their line
---@field layers boolean? Place flowchart nodes on ELK's layers, with lanes for edges spanning several

M.DEFAULTS = {
    enabled = false,
    node = "node",
    module = nil,
    rerender_last = display.DEFAULT_RERENDER_LAST,
    ascii = false,
    markers = true,
    layers = true,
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

--- A minimal example of each kind of diagram the renderer draws well, with what
--- it gets wrong, so the model avoids syntax the user would not see the effect of.
M.SOURCE_GUIDE = [[
The diagram in Mermaid syntax, with its header on a line of its own. One example of each supported kind:

flowchart LR
  subgraph Hub
    A[Box] -->|label| B{Decision}
  end
  B -.-> C[(Store)]
  B ==> D(Rounded)
(Also `TD`, `BT`, `RL`; `graph` works as the keyword too.)

sequenceDiagram
  actor U as User
  participant S as Server
  U->>S: request
  alt cached
    S-->>U: hit
  else miss
    S-->>U: fetched
  end
  Note over U,S: text
(`loop`, `opt` and `par`/`and` work too. Activations (`->>+`, `-->>-`) are ignored, and a self-message inside a block overflows its frame.)

stateDiagram-v2
  [*] --> Idle
  Idle --> Busy: call
  Busy --> Idle: done
  Busy --> [*]
(Keep states flat: a composite `state X { ... }` draws garbled.)

classDiagram
  class Tool {
    <<interface>>
    +String name
    +handler() bool
  }
  Tool <|.. Impl
  Hub *-- Server : owns
  Server o-- Tool
(Cardinalities such as `"1" *-- "many"` and method parameters are not shown.)

erDiagram
  SERVER ||--o{ TOOL : exposes
  TOOL {
    string name PK
  }
(Never write the left end as `}o`: the relationship, and an entity named nowhere else, disappear; turn it around instead. Labels are cut to the gap between the boxes, so keep them to one short word.)

xychart-beta
  title "RSS"
  x-axis [a, b, c]
  y-axis "MiB" 0 --> 2500
  bar [2200, 310, 40]
(`line [...]` and `xychart-beta horizontal` work too.)]]

M.input_schema = {
    type = "object",
    properties = {
        source = {
            type = "string",
            description = M.SOURCE_GUIDE,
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
---@param wide boolean It is cut off at the right
---@param tall boolean It is cut off at the bottom
---@param width integer The chat's text width
---@param rows integer? The lines the chat has room for
---@return string
function M.summary(drawing, index, wide, tall, width, rows)
    local variant = drawing.variants[index]
    local size = ("%d×%d characters"):format(variant.width, #variant.lines)
    local drawn = variant.transposed and render.DIRECTIONS[variant.direction] or nil
    local how = drawn and (" " .. drawn) or ""
    if wide or tall then
        local over, cut
        if wide and tall then
            over = ("wider than the chat's %d columns and taller than the %d lines it has room for"):format(width, rows)
            cut = "its right side and bottom are"
        elseif wide then
            over, cut = ("wider than the chat's %d columns"):format(width), "its right side is"
        else
            over, cut = ("taller than the %d lines the chat has room for"):format(rows), "its bottom is"
        end
        return ("Drew the %s in the chat%s, %s: %s even at its tightest, so %s cut off."):format(
            drawing.kind,
            how,
            size,
            over,
            cut
        )
    end
    if drawn then
        return ("Drew the %s in the chat %s instead of %s, to fit the chat's %d columns: %s."):format(
            drawing.kind,
            drawn,
            render.DIRECTIONS[drawing.direction] or "as written",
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
    local width, rows = display.DEFAULT_WIDTH, nil
    if chat then
        local height
        width, height = display.size(chat.bufnr)
        rows = display.rows(height)
    end

    local cfg = M.config()
    render.render(runtime, source, { ascii = cfg.ascii, markers = cfg.markers, layers = cfg.layers }, function(drawing, render_err)
        local ok, failure = pcall(function()
            if not drawing then
                return res:error(render_err or "rendering failed")
            end
            local index, wide, tall = render.pick(drawing, width, rows)
            if chat then
                -- CodeCompanion writes the result line after this returns; `chat_output` then shows the drawing.
                display.stash(source, drawing)
                return res:text(M.summary(drawing, index, wide, tall, width, rows)):send()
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
    description = table.concat({
        "Draw a Mermaid diagram in the chat as Unicode box art, sized to the chat window, for the user to see.",
        "Use it where structure is the point: how components relate or depend on each other, a control or data flow,",
        "the order of messages between parties, the states something moves through, a type hierarchy, a data model,",
        "or numbers worth comparing.",
        "You receive only a one-line summary of the drawing, not the drawing itself,",
        "so refer to it in prose rather than repeating it.",
        "The chat is narrow and the drawing has no colour: keep to about a dozen nodes, labels of a few words,",
        "and short edge labels.",
        "A drawing too large for the chat is redrawn more tightly and, for a flowchart, along the other axis;",
        "if the summary still reports it cut off, split it or shorten its labels.",
        "Styling (`classDef`, `style`, `linkStyle`, `click`) has no effect.",
    }, " "),
    inputSchema = M.input_schema,
    label = M.label,
    call_noun = "diagram",
    chat_output = display.attach,
    handler = M.handler,
}

return M
