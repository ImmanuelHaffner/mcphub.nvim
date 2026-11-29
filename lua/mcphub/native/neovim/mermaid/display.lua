--- Shows `render_mermaid` drawings in CodeCompanion chats, as virtual lines
--- below the tool's one-line result, which CodeCompanion leaves unfolded.
--- The latest few of each chat are redrawn when its window changes size;
--- older ones keep what they show.
local State = require("mcphub.state")
local render = require("mcphub.native.neovim.mermaid.render")

local M = {}

M.NS = vim.api.nvim_create_namespace("mcphub_mermaid")
M.HL = "MCPHubMermaid"
--- Text size assumed for a chat that has never been seen in a window.
M.DEFAULT_WIDTH = 100
M.DEFAULT_HEIGHT = 40
--- Window lines a drawing leaves to the rest of the chat, so that it never fills the window.
M.HEADROOM = 2
M.DEFAULT_RERENDER_LAST = 3
M.DEBOUNCE_MS = 100

---@class MCPHub.MermaidChart
---@field mark integer Extmark carrying the drawing
---@field drawing MCPHub.MermaidDrawing
---@field shown integer Index of the variant on screen
---@field rows integer How many lines of it are on screen, counting the cut-off note

--- The charts of each chat buffer that are redrawn on resize, oldest first.
---@type table<integer, MCPHub.MermaidChart[]>
M.charts = {}

---@type table<integer, { width: integer, height: integer }>
local last_size = {}

--- Drawings rendered for a chat whose result line CodeCompanion has not written
--- yet, queued by source, so that two calls drawing the same source each find one.
---@type table<string, MCPHub.MermaidDrawing[]>
local stash = {}
local stashed = 0
local STASH_LIMIT = 16

---@return integer
local function rerender_last()
    local cfg = (State.config.builtin_tools or {}).mermaid or {}
    return tonumber(cfg.rerender_last) or M.DEFAULT_RERENDER_LAST
end

---@param source string
---@param drawing MCPHub.MermaidDrawing
function M.stash(source, drawing)
    -- A drawing nobody takes, because its result never reached a chat, must not pile up.
    if stashed >= STASH_LIMIT then
        stash, stashed = {}, 0
    end
    stash[source] = stash[source] or {}
    table.insert(stash[source], drawing)
    stashed = stashed + 1
end

---@param source string
---@return MCPHub.MermaidDrawing?
function M.take(source)
    local queue = stash[source]
    if not queue then
        return nil
    end
    local drawing = table.remove(queue, 1)
    if #queue == 0 then
        stash[source] = nil
    end
    stashed = stashed - 1
    return drawing
end

--- The text size of the smallest window showing `bufnr`, or nil when none does.
---@param bufnr integer
---@return integer? width
---@return integer? height
function M.window_size(bufnr)
    local width, height
    for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
        local info = vim.fn.getwininfo(win)[1]
        if info then
            local w = info.width - info.textoff
            width = width and math.min(width, w) or w
            height = height and math.min(height, info.height) or info.height
        end
    end
    return width, height
end

--- The size to draw for in `bufnr`: its windows', else the last one seen.
---@param bufnr integer
---@return integer width
---@return integer height
function M.size(bufnr)
    local width, height = M.window_size(bufnr)
    if width and height then
        last_size[bufnr] = { width = width, height = height }
    end
    local size = last_size[bufnr] or { width = M.DEFAULT_WIDTH, height = M.DEFAULT_HEIGHT }
    return size.width, size.height
end

--- How many lines of a drawing fit a window `height` lines tall: all but
--- `M.HEADROOM`, less the blank line above the drawing, and never none.
---@param height integer
---@return integer
function M.rows(height)
    return math.max(height - M.HEADROOM - 1, 1)
end

---@param variant MCPHub.MermaidVariant
---@param rows integer
---@return table[]
local function virt_lines(variant, rows)
    -- A blank line between the result line and the drawing
    local lines = { { { "", M.HL } } }
    local total = #variant.lines
    -- A drawing that is cut off gives its last row to a note saying so.
    local keep = total <= rows and total or rows - 1
    for i = 1, keep do
        lines[#lines + 1] = { { variant.lines[i], M.HL } }
    end
    if keep < total then
        lines[#lines + 1] = { { ("... %d more lines"):format(total - keep), M.HL } }
    end
    return lines
end

---@param bufnr integer
---@param row integer
---@param variant MCPHub.MermaidVariant
---@param rows integer
---@param id? integer
---@return integer mark
local function place(bufnr, row, variant, rows, id)
    -- `invalidate` drops the drawing with its line, e.g. when the chat is cleared.
    return vim.api.nvim_buf_set_extmark(bufnr, M.NS, row, 0, {
        id = id,
        virt_lines = virt_lines(variant, rows),
        invalidate = true,
        undo_restore = false,
    })
end

--- Redraw the tracked charts of `bufnr` whose best variant, or the part of it
--- that fits, changed at the size of its windows. Does nothing while no window shows it.
---@param bufnr integer
function M.refresh(bufnr)
    local charts = M.charts[bufnr]
    if not charts then
        return
    end
    if not vim.api.nvim_buf_is_valid(bufnr) then
        M.charts[bufnr] = nil
        return
    end
    local width, height = M.window_size(bufnr)
    if not (width and height) then
        return
    end
    last_size[bufnr] = { width = width, height = height }
    local rows = M.rows(height)
    for i = #charts, 1, -1 do
        local chart = charts[i]
        local pos = vim.api.nvim_buf_get_extmark_by_id(bufnr, M.NS, chart.mark, {})
        if not pos[1] then
            table.remove(charts, i)
        else
            local index = render.pick(chart.drawing, width, rows)
            local variant = chart.drawing.variants[index]
            local shown_rows = math.min(#variant.lines, rows)
            if index ~= chart.shown or shown_rows ~= chart.rows then
                chart.shown, chart.rows = index, shown_rows
                place(bufnr, pos[1], variant, rows, chart.mark)
            end
        end
    end
    if #charts == 0 then
        M.charts[bufnr] = nil
    end
end

---@type table<integer, true>
local due = {}
---@type uv.uv_timer_t?
local timer

local function flush()
    local bufs = vim.tbl_keys(due)
    due = {}
    for _, bufnr in ipairs(bufs) do
        M.refresh(bufnr)
    end
end

--- Refresh `bufnr` once its window has stopped changing, so a drag redraws once.
---@param bufnr integer
local function queue(bufnr)
    if not M.charts[bufnr] then
        return
    end
    due[bufnr] = true
    timer = timer or vim.uv.new_timer()
    if timer then
        timer:stop()
        timer:start(M.DEBOUNCE_MS, 0, vim.schedule_wrap(flush))
    end
end

local function queue_all()
    for bufnr in pairs(M.charts) do
        queue(bufnr)
    end
end

local augroup
local function watch()
    if augroup then
        return
    end
    augroup = vim.api.nvim_create_augroup("mcphub_mermaid", { clear = true })
    vim.api.nvim_create_autocmd("WinResized", {
        group = augroup,
        callback = function()
            for _, win in ipairs(vim.v.event.windows or {}) do
                if vim.api.nvim_win_is_valid(win) then
                    queue(vim.api.nvim_win_get_buf(win))
                end
            end
        end,
    })
    -- `WinResized` covers the current tab page only
    vim.api.nvim_create_autocmd({ "VimResized", "TabEnter" }, { group = augroup, callback = queue_all })
    vim.api.nvim_create_autocmd("BufWinEnter", {
        group = augroup,
        callback = function(args)
            queue(args.buf)
        end,
    })
    vim.api.nvim_create_autocmd("BufWipeout", {
        group = augroup,
        callback = function(args)
            M.charts[args.buf] = nil
            last_size[args.buf] = nil
        end,
    })
end

--- The `chat_output` hook of `render_mermaid`: show the drawing rendered for
--- `args.source` below `row`, the tool's result line in `chat`.
---@param chat { bufnr: integer }
---@param row integer 0-based
---@param args table The tool's arguments
function M.attach(chat, row, args)
    local bufnr = chat and chat.bufnr
    local drawing = type(args) == "table" and type(args.source) == "string" and M.take(args.source) or nil
    if not (drawing and bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
        return
    end
    local width, height = M.size(bufnr)
    local rows = M.rows(height)
    local shown = render.pick(drawing, width, rows)
    local variant = drawing.variants[shown]
    local mark = place(bufnr, row, variant, rows)
    local charts = M.charts[bufnr] or {}
    table.insert(charts, { mark = mark, drawing = drawing, shown = shown, rows = math.min(#variant.lines, rows) })
    while #charts > math.max(rerender_last(), 0) do
        table.remove(charts, 1)
    end
    M.charts[bufnr] = #charts > 0 and charts or nil
    watch()
end

return M
