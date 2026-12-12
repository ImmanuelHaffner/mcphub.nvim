-- Tests for mcphub.utils.ui.confirm: its decline choices and its arming delay.
--
-- Run with `make test`, or just this file with
-- `make test_file FILE=tests/utils/test_ui_confirm.lua`.
local new_set = MiniTest.new_set
local eq = MiniTest.expect.equality

local async = require("plenary.async")
local ui = require("mcphub.utils.ui")

local CHOICES = {
    { key = "w", label = "Wrong command", id = "wrong" },
    { key = "d", label = "Don't execute", id = "dont" },
    { key = "o", label = "Other…", id = "other", input = true },
}

--- Open a confirmation window, focused, without waiting for its answer.
---@param opts? table
---@return fun(): boolean, boolean, table? wait Waits for the window's answer and returns it
local function open(opts)
    local result
    async.run(function()
        local confirmed, cancelled, choice = ui.confirm("Run it?", opts or { choices = CHOICES })
        result = { confirmed, cancelled, choice }
    end)
    return function()
        assert(
            vim.wait(1000, function()
                return result ~= nil
            end, 10),
            "confirm did not return"
        )
        return result[1], result[2], result[3]
    end
end

---@param keys string
local function press(keys)
    vim.api.nvim_feedkeys(vim.keycode(keys), "x", false)
end

local T = new_set({
    hooks = {
        post_case = function()
            vim.cmd("stopinsert")
            for _, win in ipairs(vim.api.nvim_list_wins()) do
                if vim.api.nvim_win_get_config(win).relative ~= "" then
                    vim.api.nvim_win_close(win, true)
                end
            end
        end,
    },
})

T["a reason key declines with its id"] = function()
    local wait = open()
    press("w")
    local confirmed, cancelled, choice = wait()
    eq({ confirmed, cancelled, choice }, { false, false, { id = "wrong" } })
end

T["an uppercase key works the same"] = function()
    local wait = open()
    press("D")
    eq(select(3, wait()), { id = "dont" })
end

T["Other declines with the text typed"] = function()
    local wait = open()
    press("o")
    press("itoo broad<Esc><CR>")
    local confirmed, cancelled, choice = wait()
    eq({ confirmed, cancelled, choice }, { false, false, { id = "other", text = "too broad" } })
end

T["Other opens its input above the window"] = function()
    open()
    local win = vim.api.nvim_get_current_win()
    press("o")
    local input = vim.api.nvim_get_current_win()
    eq(input ~= win, true)
    eq(vim.api.nvim_win_get_config(input).zindex > vim.api.nvim_win_get_config(win).zindex, true)
end

T["Other without text returns to the window"] = function()
    local wait = open()
    local win = vim.api.nvim_get_current_win()
    press("o")
    press("<CR>")
    eq(vim.api.nvim_win_is_valid(win), true)
    eq(vim.api.nvim_get_current_win(), win)
    press("o")
    press("<Esc>")
    eq(vim.api.nvim_get_current_win(), win)
    press("n")
    local confirmed, cancelled, choice = wait()
    eq({ confirmed, cancelled, choice }, { false, false, nil })
end

T["plain No and Cancel carry no choice"] = function()
    local wait = open()
    press("n")
    eq({ wait() }, { false, false })
    wait = open()
    press("c")
    eq({ wait() }, { false, true })
end

T["choices wrap between entries within the window"] = function()
    local choices = {}
    for i, key in ipairs({ "a", "b", "d", "e", "f", "g", "h", "i", "j" }) do
        table.insert(choices, { key = key, label = "Reason number " .. i, id = key })
    end
    open({ choices = choices })
    local win = vim.api.nvim_get_current_win()
    local width = vim.api.nvim_win_get_width(win)
    local text = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
    local rows = 0
    for _, line in ipairs(text) do
        eq(vim.fn.strdisplaywidth(line) <= width, true)
        rows = rows + (line:find("[", 1, true) and 1 or 0)
    end
    eq(rows > 1, true)
    for _, choice in ipairs(choices) do
        local entry = ("[%s] %s"):format(choice.key, choice.label)
        eq(#vim.tbl_filter(function(line)
            return line:find(entry, 1, true) ~= nil
        end, text), 1)
    end
end

T["a colliding key raises"] = function()
    for _, key in ipairs({ "y", "Q" }) do
        MiniTest.expect.error(function()
            ui.confirm("Run it?", { choices = { { key = key, label = "Clash", id = "clash" } } })
        end, "collides")
    end
    MiniTest.expect.error(function()
        ui.confirm("Run it?", { choices = { CHOICES[1], { key = "W", label = "Twice", id = "twice" } } })
    end, "collides")
end

T["arming"] = new_set()

--- Type `keys` as the user would; `press` feeds keys that count as no one's.
---@param keys string
local function type_keys(keys)
    vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

---@param ms integer
local function sleep(ms)
    vim.wait(ms, function()
        return false
    end, 10)
end

--- Whether the window's Yes button is drawn active.
---@param win integer
---@return boolean
local function yes_active(win)
    for _, chunk in ipairs(vim.api.nvim_win_get_config(win).footer) do
        if chunk[1] == " Yes " then
            return chunk[2] == require("mcphub.utils.text").highlights.button_active
        end
    end
    error("no Yes button")
end

T["arming"]["an unarmed window swallows typed keys and ignores fed ones"] = function()
    local listeners = vim.on_key()
    local wait = open({ choices = CHOICES, arm_ms = 150 })
    local win = vim.api.nvim_get_current_win()
    eq(yes_active(win), false)
    type_keys("y")
    press("n")
    eq(vim.api.nvim_win_is_valid(win), true)
    sleep(250)
    eq(yes_active(win), true)
    eq(vim.on_key(), listeners)
    press("y")
    eq({ wait() }, { true, false })
end

T["arming"]["a typed key starts the delay afresh"] = function()
    local wait = open({ choices = CHOICES, arm_ms = 200 })
    local win = vim.api.nvim_get_current_win()
    sleep(120)
    type_keys("w")
    sleep(120)
    -- 240 ms after opening, but only 120 ms after the key.
    eq(yes_active(win), false)
    press("y")
    eq(vim.api.nvim_win_is_valid(win), true)
    sleep(200)
    press("y")
    eq({ wait() }, { true, false })
end

T["arming"]["closing an unarmed window removes its key listener"] = function()
    local listeners = vim.on_key()
    local wait = open({ choices = CHOICES, arm_ms = 5000 })
    eq(vim.on_key(), listeners + 1)
    vim.api.nvim_win_close(0, true)
    eq({ wait() }, { false, true })
    eq(vim.on_key(), listeners)
end

T["arming"]["no delay arms the window at once"] = function()
    local listeners = vim.on_key()
    local wait = open({ choices = CHOICES, arm_ms = 0 })
    eq(vim.on_key(), listeners)
    eq(yes_active(vim.api.nvim_get_current_win()), true)
    type_keys("y")
    eq({ wait() }, { true, false })
end

return T
