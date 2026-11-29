-- Tests for mcphub.native.neovim.mermaid, the `render_mermaid` tool: its
-- availability check, the variants it renders and picks between, the drawings
-- it shows in a chat and redraws on resize, and the `chat_output` hook in the
-- CodeCompanion extension that hands it the result line.
--
-- Run with `make test`, or just this file with
-- `make test_file FILE=tests/native/neovim/mermaid/test_mermaid.lua`.
local new_set = MiniTest.new_set
local eq = MiniTest.expect.equality

local NativeServer = require("mcphub.native.utils.server")
local State = require("mcphub.state")
local core = require("mcphub.extensions.codecompanion.core")
local display = require("mcphub.native.neovim.mermaid.display")
local native = require("mcphub.native")
local render = require("mcphub.native.neovim.mermaid.render")

local MODULE = "mcphub.native.neovim.mermaid"

local real = {}

--- A fresh copy of the tool module, so its once-per-session warning starts unsent.
---@return table
local function fresh_mermaid()
    package.loaded[MODULE] = nil
    return require(MODULE)
end

---@param widths integer[]
---@param heights? integer[] How many lines each variant has, 2 when omitted
---@return MCPHub.MermaidDrawing
local function drawing(widths, heights)
    local variants = {}
    for i, width in ipairs(widths) do
        local lines = { string.rep("x", width), "v" .. i }
        for j = 3, heights and heights[i] or 2 do
            lines[j] = "row " .. j
        end
        variants[i] = { lines = lines, width = width, transposed = false, spacing = i }
    end
    return { kind = "flowchart", variants = variants }
end

--- A scratch buffer shown in a vertical split whose text area is `width` wide,
--- and `height` tall when given.
---@param width integer
---@param height? integer
---@return integer bufnr
---@return integer win
local function chat_window(width, height)
    local bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "label", "", "result", "" })
    vim.cmd("vsplit")
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, bufnr)
    vim.wo[win].number = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].foldcolumn = "0"
    vim.api.nvim_win_set_width(win, width)
    if height then
        -- A window below gives the height somewhere to go, which would otherwise be the command line.
        vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, { split = "below", win = win })
        vim.api.nvim_win_set_height(win, height)
    end
    return bufnr, win
end

---@param bufnr integer
---@param mark integer
---@return string[] lines The drawing's lines, without its leading blank
local function shown(bufnr, mark)
    local details = vim.api.nvim_buf_get_extmark_by_id(bufnr, display.NS, mark, { details = true })[3]
    local lines = {}
    for i = 2, #details.virt_lines do
        lines[#lines + 1] = details.virt_lines[i][1][1]
    end
    return lines
end

local T = new_set({
    hooks = {
        pre_case = function()
            real.builtin_tools = State.config.builtin_tools
            real.notify = vim.notify
            real.is_native_server = native.is_native_server
            real.config = package.loaded["codecompanion.config"]
            real.columns = vim.o.columns
            real.lines = vim.o.lines
            -- Room for the widest split a case asks for, and the tallest
            vim.o.columns = 240
            vim.o.lines = 80
            display.charts = {}
        end,
        post_case = function()
            State.config.builtin_tools = real.builtin_tools
            vim.notify = real.notify
            native.is_native_server = real.is_native_server
            package.loaded["codecompanion.config"] = real.config
            vim.cmd("silent! only")
            vim.o.columns = real.columns
            vim.o.lines = real.lines
        end,
    },
})

T["availability"] = new_set()

T["availability"]["is off unless enabled"] = function()
    State.config.builtin_tools = nil
    eq(fresh_mermaid().enabled(), false)
    State.config.builtin_tools = { mermaid = { enabled = false } }
    eq(fresh_mermaid().enabled(), false)
end

T["availability"]["defaults to disabled in the config"] = function()
    local defaults = require("mcphub.config").setup({})
    eq(defaults.builtin_tools.mermaid.enabled, false)
    eq(defaults.builtin_tools.mermaid.rerender_last, 3)
    eq(defaults.builtin_tools.mermaid.markers, true)
    eq(defaults.builtin_tools.mermaid.layers, true)
end

T["availability"]["is on when node and the module are found"] = function()
    local module = vim.fn.tempname() .. ".js"
    vim.fn.writefile({}, module)
    State.config.builtin_tools = { mermaid = { enabled = true, node = "sh", module = module } }
    local mermaid = fresh_mermaid()
    eq(mermaid.enabled(), true)
    eq(mermaid.locate().module, vim.fs.normalize(module))
    vim.fn.delete(module)
end

T["availability"]["looks for the module in node's global npm root"] = function()
    State.config.builtin_tools = { mermaid = { enabled = true, node = "sh" } }
    local _, err = fresh_mermaid().locate()
    local prefix = vim.fs.dirname(vim.fs.dirname(vim.fn.exepath("sh")))
    eq(err:find(prefix .. "/lib/node_modules/beautiful-mermaid/dist/index.js", 1, true) ~= nil, true)
end

T["availability"]["warns once when enabled but unable to run"] = function()
    local warnings = {}
    vim.notify = function(msg, level)
        table.insert(warnings, { msg = msg, level = level })
    end
    State.config.builtin_tools = { mermaid = { enabled = true, node = "no-such-node-binary" } }
    local mermaid = fresh_mermaid()
    eq(mermaid.enabled(), false)
    eq(mermaid.enabled(), false)
    vim.wait(100, function()
        return #warnings > 1
    end, 10)
    eq(#warnings, 1)
    eq(warnings[1].level, vim.log.levels.WARN)
    eq(warnings[1].msg:find("`no-such-node-binary` is not executable", 1, true) ~= nil, true)
end

T["variants"] = new_set()

T["variants"]["names the diagram from its header"] = function()
    eq(render.kind("graph TD\n  A --> B"), "flowchart")
    eq(render.kind("%% a comment\n\nsequenceDiagram\n  A->>B: hi"), "sequence diagram")
    eq(render.kind("stateDiagram-v2\n  [*] --> A"), "state diagram")
    eq(render.kind('pie\n  "a": 1'), "pie")
    eq(render.kind("   "), "diagram")
end

T["variants"]["redraws a flowchart across its axis"] = function()
    eq({ render.transposed("%% c\nflowchart LR\n  A --> B") }, { "%% c\nflowchart TD\n  A --> B", "TD" })
    eq({ render.transposed("  graph RL\n  A --> B") }, { "  graph TD\n  A --> B", "TD" })
    eq({ render.transposed("graph TD\n  A --> B") }, { "graph LR\n  A --> B", "LR" })
    eq({ render.transposed("flowchart BT;\n  A --> B") }, { "flowchart LR;\n  A --> B", "LR" })
    eq(render.transposed("graph LRX\n  A --> B"), nil)
    eq(render.transposed("graph XY\n  A --> B"), nil)
    eq(render.transposed("sequenceDiagram\n  A->>B: LR"), nil)
    eq(render.direction("%% c\nflowchart TB\n  A --> B"), "TB")
    eq(render.direction("sequenceDiagram\n  A->>B: LR"), nil)
end

T["variants"]["renders every spacing, then the transposed ones"] = function()
    local jobs = render.jobs("graph LR\n  A --> B", { ascii = true })
    eq(#jobs, 2 * #render.SPACINGS)
    eq({ jobs[1].transposed, jobs[1].direction, jobs[1].spacing, jobs[1].options.paddingX }, { false, "LR", 1, 5 })
    eq({ jobs[#jobs].transposed, jobs[#jobs].direction, jobs[#jobs].spacing }, { true, "TD", #render.SPACINGS })
    eq(jobs[1].options.useAscii, true)
    eq({ jobs[1].options.sourceMarks, jobs[1].options.mergeMarks, jobs[1].options.borderArrowheads }, { false, false, false })
    local marked = render.jobs("graph LR\n  A --> B", { markers = true })[1].options
    eq({ marked.sourceMarks, marked.mergeMarks, marked.borderArrowheads }, { true, true, true })
    eq(jobs[1].options.elkLayers, false)
    eq(render.jobs("graph LR\n  A --> B", { layers = true })[1].options.elkLayers, true)
    eq(render.jobs("graph TD\n  A --> B", {})[#jobs].direction, "LR")
    eq(#render.jobs("sequenceDiagram\n  A->>B: hi", {}), #render.SPACINGS)
end

T["variants"]["picks the first that fits, else the narrowest"] = function()
    local d = drawing({ 90, 60, 70, 30 })
    eq({ render.pick(d, 100) }, { 1, false, false })
    eq({ render.pick(d, 65) }, { 2, false, false })
    eq({ render.pick(d, 59) }, { 4, false, false })
    eq({ render.pick(d, 10) }, { 4, true, false })
end

T["variants"]["picks the first that fits in both directions, else the shortest that fits the width"] = function()
    local d = drawing({ 90, 60, 50, 30 }, { 5, 12, 8, 4 })
    eq({ render.pick(d, 100, 10) }, { 1, false, false })
    eq({ render.pick(d, 65, 10) }, { 3, false, false })
    eq({ render.pick(d, 65, 6) }, { 4, false, false })
    eq({ render.pick(d, 65, 3) }, { 4, false, true })
    eq({ render.pick(d, 10, 3) }, { 4, true, true })
    eq({ render.pick(d, 10, 4) }, { 4, true, false })
end

T["variants"]["collects lines, trimmed and measured"] = function()
    local jobs = render.jobs("graph TD\n  A --> B", {})
    local results = {}
    for i = 1, #jobs do
        results[i] = i == 2 and { error = "boom" } or { lines = { "", "┌─┐  ", "│é│", "", "" } }
    end
    local d = render.collect(jobs, { code = 0, stdout = vim.json.encode({ results = results }) }, "flowchart")
    ---@cast d MCPHub.MermaidDrawing
    eq(#d.variants, #jobs - 1)
    eq(d.variants[1].lines, { "┌─┐", "│é│" })
    eq(d.variants[1].width, 3)
    eq(d.variants[2].spacing, 3)
    eq({ d.direction, d.variants[1].direction, d.variants[#d.variants].direction }, { "TD", "TD", "LR" })
end

T["variants"]["reports why nothing was drawn"] = function()
    local jobs = render.jobs("graph TD", {})
    local function results(r)
        local out = {}
        for i = 1, #jobs do
            out[i] = r
        end
        return vim.json.encode({ results = out })
    end
    eq({ render.collect(jobs, { code = 0, stdout = results({ error = "bad header" }) }, "x") }, { nil, "bad header" })
    eq(
        select(2, render.collect(jobs, { code = 0, stdout = results({ lines = { "  " } }) }, "x")),
        "the diagram draws nothing"
    )
    eq(
        select(2, render.collect(jobs, { code = 1, stderr = "Error: no module\n" }, "x")),
        "node exited with code 1: Error: no module"
    )
    eq(select(2, render.collect(jobs, { code = 0, stdout = "nope" }, "x")), "render.mjs printed no results: nope")
end

T["display"] = new_set()

T["display"]["draws below the result line at the chat's width"] = function()
    local bufnr = chat_window(65)
    display.stash("src", drawing({ 90, 60, 30 }))
    display.attach({ bufnr = bufnr }, 2, { source = "src" })

    local mark = display.charts[bufnr][1].mark
    eq(vim.api.nvim_buf_get_extmark_by_id(bufnr, display.NS, mark, {})[1], 2)
    eq(shown(bufnr, mark)[2], "v2")
    -- Taken once: a second attach for the same source has nothing to show
    display.attach({ bufnr = bufnr }, 2, { source = "src" })
    eq(#display.charts[bufnr], 1)
end

T["display"]["redraws on resize only when the pick changes"] = function()
    local bufnr, win = chat_window(65)
    display.stash("src", drawing({ 90, 60, 30 }))
    display.attach({ bufnr = bufnr }, 2, { source = "src" })
    local chart = display.charts[bufnr][1]

    vim.api.nvim_win_set_width(win, 40)
    display.refresh(bufnr)
    eq({ chart.shown, shown(bufnr, chart.mark)[2] }, { 3, "v3" })
    vim.api.nvim_win_set_width(win, 35)
    display.refresh(bufnr)
    eq(chart.shown, 3)
    vim.api.nvim_win_set_width(win, 100)
    display.refresh(bufnr)
    eq(shown(bufnr, chart.mark)[2], "v1")
end

T["display"]["redraws only the latest rerender_last charts"] = function()
    State.config.builtin_tools = { mermaid = { rerender_last = 2 } }
    local bufnr, win = chat_window(100)
    local marks = {}
    for i = 1, 3 do
        display.stash("src" .. i, drawing({ 90, 30 }))
        display.attach({ bufnr = bufnr }, 2, { source = "src" .. i })
        marks[i] = display.charts[bufnr][#display.charts[bufnr]].mark
    end
    eq(#display.charts[bufnr], 2)

    vim.api.nvim_win_set_width(win, 50)
    display.refresh(bufnr)
    eq(shown(bufnr, marks[1])[2], "v1")
    eq(shown(bufnr, marks[2])[2], "v2")
    eq(shown(bufnr, marks[3])[2], "v2")
end

T["display"]["redraws after the window stops resizing"] = function()
    local bufnr, win = chat_window(100)
    display.stash("src", drawing({ 90, 30 }))
    display.attach({ bufnr = bufnr }, 2, { source = "src" })
    local chart = display.charts[bufnr][1]

    vim.api.nvim_win_set_width(win, 50)
    -- Headless, nothing redraws, so `WinResized` never fires; `VimResized` takes the same debounced path.
    vim.api.nvim_exec_autocmds("VimResized", {})
    eq(chart.shown, 1)
    vim.wait(display.DEBOUNCE_MS * 5, function()
        return chart.shown == 2
    end, 10)
    eq(chart.shown, 2)
end

T["display"]["forgets a chart whose line was deleted"] = function()
    local bufnr = chat_window(100)
    display.stash("src", drawing({ 90, 30 }))
    display.attach({ bufnr = bufnr }, 2, { source = "src" })
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "cleared" })

    eq(#vim.api.nvim_buf_get_extmarks(bufnr, display.NS, 0, -1, {}), 0)
    display.refresh(bufnr)
    eq(display.charts[bufnr], nil)
end

T["display"]["cuts off a drawing taller than the window allows"] = function()
    local bufnr, win = chat_window(100, 20)
    display.stash("src", drawing({ 90 }, { 30 }))
    display.attach({ bufnr = bufnr }, 2, { source = "src" })
    local chart = display.charts[bufnr][1]

    -- The blank line above the drawing counts: 20 - 2 lines in all
    local lines = shown(bufnr, chart.mark)
    eq(#lines + 1, 18)
    eq(lines[16], "row 16")
    eq(lines[17], "... 14 more lines")

    vim.api.nvim_win_set_height(win, 40)
    display.refresh(bufnr)
    lines = shown(bufnr, chart.mark)
    eq({ #lines, lines[30] }, { 30, "row 30" })
    vim.api.nvim_win_set_height(win, 10)
    display.refresh(bufnr)
    eq(#shown(bufnr, chart.mark) + 1, 8)
end

T["display"]["prefers a variant that fits the height to one cut off"] = function()
    local bufnr, win = chat_window(100, 20)
    display.stash("src", drawing({ 90, 60 }, { 30, 10 }))
    display.attach({ bufnr = bufnr }, 2, { source = "src" })
    local chart = display.charts[bufnr][1]
    eq({ chart.shown, #shown(bufnr, chart.mark) }, { 2, 10 })

    vim.api.nvim_win_set_height(win, 40)
    display.refresh(bufnr)
    eq({ chart.shown, #shown(bufnr, chart.mark) }, { 1, 30 })
end

T["display"]["keeps the drawing while no window shows the chat"] = function()
    local bufnr, win = chat_window(100)
    display.stash("src", drawing({ 90, 30 }))
    display.attach({ bufnr = bufnr }, 2, { source = "src" })
    local height = vim.api.nvim_win_get_height(win)
    vim.api.nvim_win_close(win, true)
    display.refresh(bufnr)
    eq(display.charts[bufnr][1].shown, 1)
    eq({ display.size(bufnr) }, { 100, height })
end

T["summary"] = new_set()

T["summary"]["says how the drawing fits"] = function()
    local mermaid = fresh_mermaid()
    local d = drawing({ 90, 30 })
    d.direction = "LR"
    d.variants[1].direction = "LR"
    d.variants[2].transposed, d.variants[2].direction = true, "TD"
    eq(
        mermaid.summary(d, 1, false, false, 100, 37),
        "Drew the flowchart in the chat, 90×2 characters, within the chat's 100 columns."
    )
    eq(
        mermaid.summary(d, 2, false, false, 50, 37),
        "Drew the flowchart in the chat top-down instead of left-to-right, to fit the chat's 50 columns: 30×2 characters."
    )
    eq(
        mermaid.summary(d, 2, true, false, 20, 37),
        "Drew the flowchart in the chat top-down, 30×2 characters: wider than the chat's 20 columns even at its tightest, so its right side is cut off."
    )
    eq(
        mermaid.summary(d, 1, false, true, 100, 1),
        "Drew the flowchart in the chat, 90×2 characters: taller than the 1 lines the chat has room for even at its tightest, so its bottom is cut off."
    )
    eq(
        mermaid.summary(d, 2, true, true, 20, 1),
        "Drew the flowchart in the chat top-down, 30×2 characters: wider than the chat's 20 columns and taller than the 1 lines it has room for even at its tightest, so its right side and bottom are cut off."
    )
end

T["summary"]["names a top-down flowchart drawn left-to-right"] = function()
    local d = drawing({ 90, 30 })
    d.direction = "TD"
    d.variants[2].transposed, d.variants[2].direction = true, "LR"
    eq(
        fresh_mermaid().summary(d, 2, false, false, 50, 37),
        "Drew the flowchart in the chat left-to-right instead of top-down, to fit the chat's 50 columns: 30×2 characters."
    )
end

T["chat_output"] = new_set()

--- A chat stub over a real buffer, to which the extension's output is written as CodeCompanion would.
---@return table chat
local function stub_chat()
    local bufnr = vim.api.nvim_create_buf(false, true)
    return {
        bufnr = bufnr,
        add_tool_output = function(self, _, for_llm, for_user)
            local lines = vim.split(for_user or for_llm, "\n", { plain = true })
            vim.api.nvim_buf_set_lines(self.bufnr, -1, -1, false, vim.list_extend({ "" }, lines))
        end,
    }
end

---@param tool table
---@param text string
---@return table chat
---@return table[] calls
local function succeed(tool, text)
    local calls = {}
    if tool.chat_output then
        tool.chat_output = function(chat, row, args)
            table.insert(calls, { chat = chat, row = row, args = args })
        end
    end
    native.is_native_server = function(name)
        return name == "neovim" and { capabilities = { tools = { tool } } } or nil
    end
    package.loaded["codecompanion.config"] = { constants = { USER_ROLE = "user" } }
    local chat = stub_chat()
    ---@diagnostic disable-next-line: missing-fields
    local handlers = core.create_output_handlers(
        "neovim__" .. tool.name,
        true,
        { show_result_in_chat = true },
        { server_name = "neovim", tool_name = tool.name }
    )
    handlers.success(
        { name = "neovim__" .. tool.name, args = { source = "graph TD" } },
        { { text = text } },
        { tools = { chat = chat } }
    )
    return chat, calls
end

T["chat_output"]["shows the one-line result and hands the hook its row"] = function()
    local chat, calls = succeed({ name = "render_mermaid", chat_output = true }, "Drew it.")
    local lines = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
    eq(lines[#lines], "**`neovim__render_mermaid` Tool**: Drew it.")
    eq(#calls, 1)
    eq(calls[1].row, #lines - 1)
    eq(calls[1].args, { source = "graph TD" })
    eq(calls[1].chat, chat)
end

T["chat_output"]["leaves a multi-line result to the fenced block"] = function()
    local chat, calls = succeed({ name = "render_mermaid", chat_output = true }, "two\nlines")
    eq(#calls, 0)
    local text = table.concat(vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false), "\n")
    eq(text:find("Returned the following", 1, true) ~= nil, true)
end

T["chat_output"]["leaves other tools alone"] = function()
    local chat = succeed({ name = "plain" }, "Drew it.")
    local text = table.concat(vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false), "\n")
    eq(text:find("Returned the following", 1, true) ~= nil, true)
end

T["handler"] = new_set()

--- Call `render_mermaid` through a native server that serves only it.
---@param mermaid table
---@param arguments table
---@param caller table?
---@return table? result
local function call(mermaid, arguments, caller)
    ---@diagnostic disable-next-line: missing-fields
    local server = setmetatable(
        { name = "fake", status = "connected", capabilities = { tools = { mermaid.definition } } },
        NativeServer
    )
    local response, done
    server:call_tool("render_mermaid", arguments, {
        caller = caller,
        callback = function(r)
            response, done = r, true
        end,
    })
    assert(vim.wait(10000, function()
        return done
    end, 10))
    return response and response.result
end

local SOURCE = "graph LR\n  A[Parse request] --> B{Valid?}\n  B -->|yes| C[Plan query]\n  B -->|no| D[Reject]"

T["handler"]["draws with the real library"] = function()
    State.config.builtin_tools = { mermaid = { enabled = true } }
    local mermaid = fresh_mermaid()
    if not mermaid.locate() then
        MiniTest.skip("node or beautiful-mermaid is not installed")
    end

    local bufnr = chat_window(40)
    local caller = { type = "codecompanion", codecompanion = { chat = { bufnr = bufnr } } }
    local result = call(mermaid, { source = SOURCE }, caller)
    ---@cast result table
    eq(result.isError, nil)
    eq(result.content[1].text:find("^Drew the flowchart in the chat top%-down") ~= nil, true)
    eq(display.take(SOURCE) ~= nil, true)

    local plain = call(mermaid, { source = SOURCE }, nil)
    ---@cast plain table
    eq(plain.content[1].text:find("^flowchart, %d+×%d+ characters:\n\n┌") ~= nil, true)
end

T["handler"]["draws a wide top-down fan-out left-to-right with the real library"] = function()
    State.config.builtin_tools = { mermaid = { enabled = true } }
    local mermaid = fresh_mermaid()
    if not mermaid.locate() then
        MiniTest.skip("node or beautiful-mermaid is not installed")
    end

    local fanout = { "flowchart TD" }
    for i = 1, 8 do
        fanout[#fanout + 1] = ("  root[Dispatcher] --> w%d[Worker number %d]"):format(i, i)
    end
    local source = table.concat(fanout, "\n")
    local bufnr = chat_window(60, 60)
    local caller = { type = "codecompanion", codecompanion = { chat = { bufnr = bufnr } } }
    local result = call(mermaid, { source = source }, caller)
    ---@cast result table
    eq(result.content[1].text:find("^Drew the flowchart in the chat left%-to%-right instead of top%-down") ~= nil, true)
    display.take(source)
end

T["handler"]["reports the library's error"] = function()
    State.config.builtin_tools = { mermaid = { enabled = true } }
    local mermaid = fresh_mermaid()
    if not mermaid.locate() then
        MiniTest.skip("node or beautiful-mermaid is not installed")
    end
    local result = call(mermaid, { source = "hello world" }, nil)
    ---@cast result table
    eq(result.isError, true)
    eq(result.content[1].text:find("Invalid mermaid header", 1, true) ~= nil, true)
end

T["handler"]["refuses an empty source"] = function()
    local result = call(fresh_mermaid(), { source = "  " }, nil)
    ---@cast result table
    eq(result.isError, true)
end

return T
