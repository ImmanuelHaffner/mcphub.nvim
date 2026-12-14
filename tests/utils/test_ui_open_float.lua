-- Tests for mcphub.utils.ui.open_float: no autocommand sees a new float before it shows its own buffer.
--
-- Run with `make test`, or just this file with
-- `make test_file FILE=tests/utils/test_ui_open_float.lua`.
local new_set = MiniTest.new_set
local eq = MiniTest.expect.equality

local async = require("plenary.async")
local ui = require("mcphub.utils.ui")

local FLOAT = { relative = "editor", row = 1, col = 1, width = 20, height = 3 }

--- A long buffer in the current window, scrolled to its end, standing in for a chat.
---@return integer bufnr
local function long_buffer()
    local bufnr = vim.api.nvim_create_buf(false, true)
    local lines = {}
    for i = 1, 500 do
        lines[i] = "line " .. i
    end
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.api.nvim_win_set_buf(0, bufnr)
    vim.cmd("normal! G")
    return bufnr
end

--- Record, for each window event until `stop` is called, whether the current window showed `bufnr`.
---@param bufnr integer
---@return fun(): string[] stop Stops recording and returns the events, each suffixed with what it saw
local function record(bufnr)
    local seen = {}
    local id = vim.api.nvim_create_autocmd({ "WinNew", "WinEnter", "BufEnter", "BufWinEnter" }, {
        callback = function(args)
            local showing = vim.api.nvim_win_get_buf(0) == bufnr and "original" or "own"
            seen[#seen + 1] = args.event .. ":" .. showing
        end,
    })
    return function()
        vim.api.nvim_del_autocmd(id)
        return seen
    end
end

local T = new_set({
    hooks = {
        post_case = function()
            for _, win in ipairs(vim.api.nvim_list_wins()) do
                if vim.api.nvim_win_get_config(win).relative ~= "" then
                    vim.api.nvim_win_close(win, true)
                end
            end
        end,
    },
})

T["an entered float is current and seen only showing its own buffer"] = function()
    local stop = record(long_buffer())
    local buf = vim.api.nvim_create_buf(false, true)
    local win = ui.open_float(buf, true, FLOAT)
    eq(stop(), { "WinEnter:own", "BufEnter:own" })
    eq(vim.api.nvim_get_current_win(), win)
    eq(vim.api.nvim_win_get_buf(win), buf)
end

T["a float not entered fires nothing and leaves the current window"] = function()
    local before = vim.api.nvim_get_current_win()
    local stop = record(long_buffer())
    local buf = vim.api.nvim_create_buf(false, true)
    local win = ui.open_float(buf, false, FLOAT)
    eq(stop(), {})
    eq(vim.api.nvim_get_current_win(), before)
    eq(vim.api.nvim_win_get_buf(win), buf)
end

T["the confirmation window is seen only showing its own buffer"] = function()
    local original = long_buffer()
    local stop = record(original)
    async.run(function()
        ui.confirm("Run it?", {})
    end)
    local win = vim.api.nvim_get_current_win()
    eq(vim.api.nvim_win_get_config(win).relative, "editor")
    for _, event in ipairs(stop()) do
        eq(event:match(":original$"), nil)
    end
    vim.api.nvim_feedkeys(vim.keycode("q"), "x", false)
end

return T
