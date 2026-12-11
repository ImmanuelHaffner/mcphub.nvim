local buf_utils = require("mcphub.native.neovim.utils.buffer")
local focus_gate = require("mcphub.native.neovim.files.edit_file.focus_gate")
local keymap_utils = require("mcphub.native.neovim.utils.keymap")
local text = require("mcphub.utils.text")
local utils = require("mcphub.utils")

-- Horizontal scrolling of virtual lines (`virt_lines_overflow`) exists since Neovim 0.11
local HAS_VIRT_LINES_OVERFLOW = vim.fn.has("nvim-0.11") == 1

--- Display width of `str` when rendered starting at screen column `start_col`.
--- Hard tabs are the only column dependent case, and virtual lines do honour 'tabstop',
--- so tab stops are computed here rather than taken from the active buffer. Widths come
--- from |nvim_strwidth()| instead of |strdisplaywidth()|, which resolves options against
--- whichever window happens to be current and therefore is not stable here.
---@param str string Text to measure
---@param tabstop integer Value of 'tabstop' of the edited buffer
---@param start_col integer? Screen column the text starts at (default 0)
---@return integer width Display cells consumed by `str`
local function display_width(str, tabstop, start_col)
    if not str:find("\t", 1, true) then
        return vim.api.nvim_strwidth(str)
    end

    local start = start_col or 0
    local col = start
    local pos = 1
    while true do
        local tab = str:find("\t", pos, true)
        if not tab then
            col = col + vim.api.nvim_strwidth(str:sub(pos))
            break
        end
        col = col + vim.api.nvim_strwidth(str:sub(pos, tab - 1))
        col = col + tabstop - (col % tabstop)
        pos = tab + 1
    end
    return col - start
end

--- Parse 'breakindentopt' into the sub-options that affect continuation rows.
--- `list:{n}` is not supported, as it depends on 'formatlistpat' matching.
---@param value string Value of 'breakindentopt'
---@return table briopt Parsed sub-options: `min`, `shift`, `sbr` and optional `column`
local function parse_breakindentopt(value)
    local briopt = { min = 20, shift = 0, sbr = false }
    for _, item in ipairs(vim.split(value or "", ",", { trimempty = true })) do
        local key, number = item:match("^(%a+):(%-?%d+)$")
        if key == "min" or key == "shift" or key == "column" then
            briopt[key] = tonumber(number)
        elseif item == "sbr" then
            briopt.sbr = true
        end
    end
    return briopt
end

---@class VirtLineGeometry
---@field width integer Display cells available to virtual lines
---@field textoff integer Width of the gutter of that window, unavailable to virtual lines
---@field wrap boolean Whether the window has 'wrap' enabled
---@field linebreak boolean Whether the window has 'linebreak' enabled
---@field breakat string Value of 'breakat', the characters 'linebreak' may break at
---@field showbreak string Value of 'showbreak', prefixed to continuation rows
---@field breakindent boolean Whether the window has 'breakindent' enabled
---@field briopt table Parsed 'breakindentopt'
---@field tabstop integer Value of 'tabstop' of the edited buffer

--- Whether `char` may be broken at, mirroring Neovim's restriction of 'breakat' to ASCII
---@param char string Single character
---@param breakat string Value of 'breakat'
---@return boolean
local function is_breakat(char, breakat)
    return #char == 1 and breakat:find(char, 1, true) ~= nil
end

--- Decoration real wrapped text would get at the start of every continuation row,
--- built from 'showbreak', 'breakindent' and 'breakindentopt'.
---@param line string Logical line being wrapped, whose indent 'breakindent' repeats
---@param geometry VirtLineGeometry Geometry of the window showing the edited buffer
---@return string prefix Possibly empty prefix for continuation rows
local function continuation_prefix(line, geometry)
    local showbreak = geometry.showbreak or ""
    if not geometry.breakindent then
        return showbreak
    end

    local briopt = geometry.briopt
    local indent = display_width(line:match("^[ \t]*") or "", geometry.tabstop, 0)
    if briopt.column then
        indent = briopt.column
    end
    indent = indent + briopt.shift

    -- 'breakindentopt' `min` keeps this much room for the text itself, no matter how
    -- deeply the line is indented.
    local room = geometry.width - display_width(showbreak, geometry.tabstop, 0) - briopt.min
    indent = math.max(math.min(indent, math.max(room, 0)), 0)

    local pad = string.rep(" ", indent)
    -- 'breakindentopt' `sbr` puts 'showbreak' before the extra indent instead of after it
    return briopt.sbr and showbreak .. pad or pad .. showbreak
end

--- Soft-wrap `line` into the rows a window would break it into.
--- Neovim never wraps virtual lines itself (see |nvim_buf_set_extmark()|: 'wrap' and
--- 'linebreak' do not take effect for `virt_lines`), so the removed side of a hunk has
--- to be broken into one row per screen line by hand to keep it inside the window.
--- 'linebreak', 'showbreak', 'breakindent' and 'breakindentopt' are reproduced here so
--- that removed lines break and align like the surrounding real text.
---@param line string Line to wrap
---@param geometry VirtLineGeometry Geometry of the window showing the edited buffer
---@return string[] rows One entry per screen row, continuation rows already decorated
local function soft_wrap(line, geometry)
    local width, tabstop = geometry.width, geometry.tabstop
    if width <= 0 or line == "" then
        return { line }
    end

    local prefix = continuation_prefix(line, geometry)
    local prefix_width = display_width(prefix, tabstop, 0)
    -- Never let the decoration eat a whole row, which would stall the loop below
    if prefix_width >= width then
        prefix, prefix_width = "", 0
    end

    -- Fast path: undecorated plain ASCII without tabs, where one byte is one display cell
    if prefix == "" and not geometry.linebreak and not line:find("[\t\128-\255]") then
        if #line <= width then
            return { line }
        end
        local rows = {}
        for i = 1, #line, width do
            table.insert(rows, line:sub(i, i + width - 1))
        end
        return rows
    end

    -- Tab stops restart on every virtual line, so widths are measured from the row start
    -- (behind the continuation prefix) rather than from the start of the logical line.
    local chars = vim.fn.split(line, "\\zs")
    local rows = {}
    local index = 1
    while index <= #chars do
        local col = #rows == 0 and 0 or prefix_width
        local stop, last_break = index - 1, nil
        for i = index, #chars do
            local char_width = display_width(chars[i], tabstop, col)
            if col + char_width > width and stop >= index then
                break
            end
            col = col + char_width
            stop = i
            if geometry.linebreak and is_breakat(chars[i], geometry.breakat) then
                last_break = i
            end
        end

        -- 'linebreak': prefer the last word boundary in the row over a hard cut mid-word
        if geometry.linebreak and last_break and last_break < stop and stop < #chars then
            stop = last_break
        end

        local chunk = table.concat(chars, "", index, stop)
        table.insert(rows, #rows == 0 and chunk or prefix .. chunk)
        index = stop + 1
    end
    return rows
end

--- Pad `str` with spaces so that it fills `width` display cells.
---@param str string Text to pad
---@param width integer Target width in display cells
---@param tabstop integer Value of 'tabstop' of the edited buffer
---@return string padded
local function pad_to_width(str, width, tabstop)
    local str_width = display_width(str, tabstop, 0)
    if str_width < width then
        return str .. string.rep(" ", width - str_width)
    end
    return str
end

---@class EditUI
---@field config UIConfig Configuration options
---@field state UIState Current UI state
---@field highlights table Highlight management
---@field defer MCPHub.FocusGate.Config When the review may take focus, resolved from `config.defer`
---@field gate MCPHub.FocusGate.Handle? The gate holding an interactive review back
---@field label MCPHub.FocusGate.Label? What an interactive review's row names
---@field show_pending (fun(row: table): { remove: fun() }?)? Draws the row; nil outside CodeCompanion
---@field row { remove: fun() }|false|nil The row while shown, false once it can no longer be
---@field review { chat_bufnr: integer?, file: string? }? An interactive review that still waits on the user
local EditUI = {}
EditUI.__index = EditUI

-- UI State tracking
---@class UIState
---@field origin_winnr integer Window that was current when the review opened, and that completion returns to
---@field bufnr integer Buffer number being edited
---@field windowless boolean Whether the session works on the buffer without showing it in a window
---@field file_path string Path to the file
---@field located_blocks LocatedBlock[] Blocks to process
---@field original_content string Original file content
---@field callbacks table Success/cancel callbacks
---@field augroup integer Autocommand group ID
---@field is_replacing_entire_file boolean Whether the entire file is being replaced
---@field hunk_extmarks table<string, integer[]> A map of block_id to a list of extmark IDs for its hunks
---@field has_completed boolean Whether the session has been completed
---@field hunk_blocks DiffHunk[] Generated hunk blocks for granular navigation
---@field completed_hunks table<string, string> Map of hunk_id to completion status
---@field current_hunk_index integer Currently active hunk (1-based)
---@field original_keymaps table<string, table|nil> Stored original keymaps before session
---@field virt_line_geometry VirtLineGeometry? Geometry the removed virtual lines were last built for
---@field signcolumn table? Window whose 'signcolumn' was forced, and its previous value

-- Default UI configuration
local DEFAULT_CONFIG = {
    auto_navigate = true,
    go_to_origin_on_complete = true,
    send_diagnostics = true,
    wait_for_diagnostics = 1000,
    diagnostic_severity = vim.diagnostic.severity.WARN, -- Only show warnings and above by default
    keybindings = {
        accept = ".", -- Accept current change
        reject = ",", -- Reject current change
        next = "n", -- Next diff
        prev = "p", -- Previous diff
        accept_all = "ga", -- Accept all remaining changes
        reject_all = "gr", -- Reject all remaining changes
    },
    -- `allow_in_modes` defaults to nil, never `{}`: `tbl_deep_extend` merges lists index by
    -- index, so a default list would splice itself into the user's.
    defer = {
        chat = false,
        settle_ms = 2000,
    },
}

-- Create new EditUI instance
---@param config UIConfig? Optional configuration
---@return EditUI
function EditUI.new(config)
    local self = setmetatable({}, EditUI)
    self.config = vim.tbl_deep_extend("force", DEFAULT_CONFIG, config or {})
    self.defer = focus_gate.resolve(self.config.defer)
    self.state = nil
    self.highlights = {
        namespace_diff = vim.api.nvim_create_namespace("mcphub-editor-diff"),
        namespace_hints = vim.api.nvim_create_namespace("mcphub-editor-hints"),
        priority = 20000,
    }
    return self
end

--- Which buffer every non-floating window shows, and which window is current.
---@return { current: integer, wins: table<integer, integer> }
local function snapshot_layout()
    local wins = {}
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(win).relative == "" then
            wins[win] = vim.api.nvim_win_get_buf(win)
        end
    end
    return { current = vim.api.nvim_get_current_win(), wins = wins }
end

--- Undo showing a buffer: close the windows opened since `layout` was taken and
--- give the others back the buffers they showed.
---@param layout { current: integer, wins: table<integer, integer> }
local function restore_layout(layout)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(win).relative == "" then
            local buf = layout.wins[win]
            if not buf then
                pcall(vim.api.nvim_win_close, win, false)
            elseif vim.api.nvim_win_get_buf(win) ~= buf and vim.api.nvim_buf_is_valid(buf) then
                vim.api.nvim_win_set_buf(win, buf)
            end
        end
    end
    if vim.api.nvim_win_is_valid(layout.current) then
        vim.api.nvim_set_current_win(layout.current)
    end
end

-- Start interactive editing session
---@param opts table Session options. `chat_bufnr` names the chat that asked for the edit, if any.
---  `reference_hash` is the `content_hash` the blocks were located against; when the target no
---  longer matches it, nothing is applied and `on_stale(live_content)` (or `on_cancel`) is called.
---  `on_gate(handle)` receives the gate when the review has to wait, so that the caller can
---  cancel it; a review given up before it opened ends in `on_cancel(reason)`. From when it starts
---  waiting or opens until its last hunk is decided, `show_pending(row)` draws its row, which names
---  `batch = { index, total }` if set.
---  An interactive review fires `User MCPHubReviewStarted` as it starts, whether or not it waits,
---  and `User MCPHubReviewFinished` once, when the user has decided or it is given up; both carry
---  `{ chat_bufnr, file }`, so that a listener can tell which chat waits on the user.
function EditUI:start_interactive_editing(opts)
    -- Auto-approved edits are never held back: there is nothing for the user to look at.
    if opts.interactive == false then
        return self:_open(opts)
    end
    self.review = { chat_bufnr = opts.chat_bufnr, file = opts.file_path }
    utils.fire("MCPHubReviewStarted", self.review)
    -- Loaded now, so that the gate can watch the buffer the reference was taken from.
    local bufnr = opts.file_path and require("mcphub.native.neovim.utils.buffer").load_hidden(opts.file_path)
    self.label = {
        name = vim.fs.basename(opts.file_path or ""),
        hunks = EditUI.count_hunks(opts.located_blocks or {}),
        batch = opts.batch,
    }
    self.show_pending = opts.show_pending
    self.gate = focus_gate.wait({
        config = self.defer,
        chat_bufnr = opts.chat_bufnr,
        bufnr = bufnr,
        reference_hash = opts.reference_hash,
    }, function()
        self:_open(opts)
    end, opts.on_cancel)
    if self.gate.waiting then
        self:_show_row()
        if opts.on_gate then
            opts.on_gate(self.gate)
        end
    end
end

--- Show the review's row in the chat, once: it tells why the review waits while it
--- does, and how many of its hunks are decided once it is open.
function EditUI:_show_row()
    if self.row ~= nil or not self.show_pending then
        return
    end
    self.row = self.show_pending({
        render = function(now)
            local gate = self.gate
            if gate and gate.waiting then
                return focus_gate.render(gate.state, self.label, now, gate.stale())
            end
            local state = self.state
            local total = state and state.hunk_blocks and #state.hunk_blocks or self.label.hunks
            local decided = state and vim.tbl_count(state.completed_hunks) or total
            return focus_gate.render(
                { phase = "reviewing", decided = decided },
                vim.tbl_extend("force", self.label, { hunks = total }),
                now
            )
        end,
    }) or false
end

--- Announce, once, that the review no longer waits on the user.
function EditUI:_finish_review()
    if self.review then
        utils.fire("MCPHubReviewFinished", self.review)
        self.review = nil
    end
end

--- Take the review's row out of the chat for good.
function EditUI:_remove_row()
    if self.row then
        self.row.remove()
    end
    self.row = false
end

-- Open the review: show the file, apply the changes and highlight them
---@param opts table Session options, as given to `start_interactive_editing`
function EditUI:_open(opts)
    -- The user may have moved on while the review waited; completion returns here.
    local origin_winnr = vim.api.nvim_get_current_win()
    local function is_stale(b)
        -- A buffer behind its file is reloaded first, so that the hash compares the file.
        local disk = buf_utils.sync_with_disk(b)
        if disk == "conflict" or disk == "deleted" then
            return true
        end
        return opts.reference_hash and buf_utils.content_hash(b) ~= opts.reference_hash
    end
    local function refuse(b)
        if opts.on_stale then
            return opts.on_stale((buf_utils.normalised_content(b)))
        end
        return opts.on_cancel("`" .. opts.file_path .. "` changed before the edit could be applied.")
    end
    -- Loaded without a window first, so that a stale target is refused before it is shown.
    local bufnr = buf_utils.load_hidden(opts.file_path)
    if bufnr and is_stale(bufnr) then
        return refuse(bufnr)
    end
    -- An auto-approved edit has nothing to show, so it never takes a window.
    local windowless = opts.interactive == false
    if bufnr and not windowless then
        local layout, listed = snapshot_layout(), vim.bo[bufnr].buflisted
        bufnr = buf_utils.open_file_in_editor(opts.file_path)
        -- Showing the buffer can reload it from disk, through the `checktime` that
        -- `BufEnter` or `FocusGained` autocmds commonly run under `'autoread'`. Check
        -- again before the changes make it modified, which exempts it from reloading.
        if bufnr and is_stale(bufnr) then
            restore_layout(layout)
            vim.bo[bufnr].buflisted = listed
            return refuse(bufnr)
        end
    end
    if not bufnr then
        return (opts.on_error or opts.on_cancel)("Couldn't open buffer for editing")
    end
    self.state = {
        origin_winnr = origin_winnr,
        bufnr = bufnr,
        windowless = windowless,
        is_replacing_entire_file = opts.is_replacing_entire_file,
        file_path = opts.file_path,
        located_blocks = opts.located_blocks,
        original_content = opts.original_content,
        hunk_extmarks = {},
        current_hunk_index = 1,
        completed_hunks = {},
        callbacks = {
            on_complete = opts.on_complete,
            on_cancel = opts.on_cancel,
        },
        has_completed = false,
        augroup = vim.api.nvim_create_augroup("mcphub_editor_ui", { clear = true }),
    }

    self:_setup_autocmds()
    self:_apply_all_changes()

    -- Generate hunk blocks for granular navigation
    self:_generate_hunk_blocks()

    -- Early completion if no actual changes were found
    if not self.state.hunk_blocks or #self.state.hunk_blocks == 0 then
        return self:_complete_session()
    end

    if opts.interactive == false then
        return self:_handle_save()
    end

    self:_pin_signcolumn()
    self:_highlight_all_blocks()

    self:_setup_keybindings()

    if self.config.auto_navigate then
        self:_navigate_to_hunk(1)
    end

    self:_update_hints()
    self:_show_row()
end

-- Apply all changes from located blocks to the buffer
function EditUI:_apply_all_changes()
    local base_line_offset = 0

    local sorted_blocks = self.state.located_blocks
    table.sort(sorted_blocks, function(a, b)
        return a.location_result.start_line < b.location_result.start_line
    end)

    -- Apply each block's changes
    for _, block in ipairs(sorted_blocks) do
        local start_line = block.location_result.start_line + base_line_offset
        local end_line = block.location_result.end_line + base_line_offset

        -- Apply the replacement
        vim.api.nvim_buf_set_lines(
            self.state.bufnr,
            start_line - 1, -- Convert to 0-based
            end_line,
            false,
            block.replace_lines
        )

        -- Update the block's position after changes
        block.applied_start_line = start_line
        block.applied_end_line = start_line + #block.replace_lines - 1

        -- Calculate offset for next blocks
        local line_diff = #block.replace_lines - (end_line - start_line + 1)
        base_line_offset = base_line_offset + line_diff
    end
end

--- The hunks of a located block, as `vim.diff` indices; none for a block that was not found.
---@return integer[][]
local function diff_indices(located_block)
    local location_result = located_block.location_result
    if not location_result.found then
        return {}
    end
    return vim.diff(
        table.concat(location_result.found_lines, "\n") .. "\n",
        table.concat(located_block.replace_lines, "\n") .. "\n",
        { result_type = "indices", algorithm = "histogram", ctxlen = 3 }
    ) or {} --[[@as integer[][] ]]
end

--- How many hunks a review of `located_blocks` will show, without touching any buffer.
---@return integer
function EditUI.count_hunks(located_blocks)
    local n = 0
    for _, located_block in ipairs(located_blocks) do
        n = n + #diff_indices(located_block)
    end
    return n
end

---Generate hunk blocks from located blocks for granular navigation
---@return DiffHunk[]
function EditUI:_generate_hunk_blocks()
    self.state.hunk_blocks = {}

    for _, located_block in ipairs(self.state.located_blocks) do
        local precise_diff_hunks = diff_indices(located_block)
        -- Process each precise_diff_hunk
        for hunk_index, hunk in ipairs(precise_diff_hunks) do
            local old_start_idx, old_count, new_start_idx, new_count = unpack(hunk)

            -- Extract actual old/new content for this hunk
            local old_lines = {}
            for i = old_start_idx, old_start_idx + old_count - 1 do
                table.insert(old_lines, located_block.location_result.found_lines[i] or "")
            end

            local new_lines = {}
            for i = new_start_idx, new_start_idx + new_count - 1 do
                table.insert(new_lines, located_block.replace_lines[i] or "")
            end

            -- Determine hunk type
            local hunk_type = "change"
            if old_count == 0 then
                hunk_type = "addition"
            elseif new_count == 0 then
                hunk_type = "deletion"
            end

            -- Calculate absolute position in buffer
            local absolute_start = located_block.applied_start_line + new_start_idx - 1
            local absolute_end = absolute_start + new_count - 1

            -- For pure deletions, position is where content was removed
            if new_count == 0 then
                absolute_start = located_block.applied_start_line + old_start_idx - 1
                absolute_end = absolute_start -- No actual lines in buffer
            end

            ---@type DiffHunk
            local hunk_block = {
                hunk_id = string.format("%s_hunk_%d", located_block.block_id, hunk_index),
                parent_id = located_block.block_id,
                old_lines = old_lines,
                new_lines = new_lines,
                type = hunk_type,
                applied_start_line = absolute_start,
                applied_end_line = absolute_end,
                extmark_id = nil, -- Will be set during highlighting
                deletion_position = new_count == 0 and absolute_start or nil,
                confidence = located_block.location_result.confidence,
            }

            table.insert(self.state.hunk_blocks, hunk_block)
        end
    end
    return self.state.hunk_blocks
end

--- Force a visible sign column on the window showing the edited buffer, remembering the
--- window's own value for `cleanup()`. Added lines are marked with a sign, which 'signcolumn'
--- at `no` would not draw at all, and which under `auto` would make the column appear only
--- once the first sign is placed — changing `textoff` and with it the gutter width the
--- removed lines are padded to, after they have been built.
function EditUI:_pin_signcolumn()
    local winid = self:_get_window_for_buffer()
    if not winid then
        return
    end
    self.state.signcolumn = { winid = winid, value = vim.wo[winid].signcolumn }
    vim.wo[winid].signcolumn = "yes"
end

-- Highlight hunk blocks in the buffer (new hunk-based approach)
function EditUI:_highlight_all_blocks()
    vim.api.nvim_buf_clear_namespace(self.state.bufnr, self.highlights.namespace_diff, 0, -1)

    if not self.state.hunk_blocks then
        return
    end

    for _, hunk_block in ipairs(self.state.hunk_blocks) do
        self:_highlight_hunk_block(hunk_block)
    end
end

--- Highlight a single hunk block with proper boundary handling
---@param hunk_block DiffHunk Block to highlight
function EditUI:_highlight_hunk_block(hunk_block)
    -- Handle new content highlighting (changes and additions)
    if hunk_block.type == "change" or hunk_block.type == "addition" then
        hunk_block.extmark_id = vim.api.nvim_buf_set_extmark(
            self.state.bufnr,
            self.highlights.namespace_diff,
            hunk_block.applied_start_line - 1,
            0,
            {
                hl_group = text.highlights.diff_add,
                end_row = hunk_block.applied_end_line,
                hl_eol = true,
                hl_mode = "combine",
                priority = self.highlights.priority,
            }
        )

        -- A ranged extmark signs every line it covers, so one extmark carries the whole
        -- hunk. Its `end_row` is inclusive, unlike the band's above, whose exclusive bound
        -- the accept and reject arithmetic of `_validate_hunk_block` relies on.
        hunk_block.sign_extmark_id = vim.api.nvim_buf_set_extmark(
            self.state.bufnr,
            self.highlights.namespace_diff,
            hunk_block.applied_start_line - 1,
            0,
            {
                end_row = hunk_block.applied_end_line - 1,
                sign_text = "+",
                sign_hl_group = text.highlights.diff_add_sign,
                priority = self.highlights.priority,
            }
        )
    end

    -- Handle old content as virtual lines (changes and deletions)
    if hunk_block.type == "change" or hunk_block.type == "deletion" then
        -- Calculate virtual line placement with boundary handling
        local virt_line_row, virt_lines_above = self:_calculate_virtual_line_placement(hunk_block)
        hunk_block.virt_lines_above = virt_lines_above

        local extmark_opts = self:_deletion_extmark_opts(hunk_block)
        -- For pure deletions, store the extmark_id for navigation
        if hunk_block.type == "deletion" then
            hunk_block.extmark_id = vim.api.nvim_buf_set_extmark(
                self.state.bufnr,
                self.highlights.namespace_diff,
                virt_line_row,
                0,
                extmark_opts
            )
            hunk_block.del_extmark_id = hunk_block.extmark_id
        else
            -- For changes, just add virtual lines (extmark_id already set above)
            hunk_block.del_extmark_id = vim.api.nvim_buf_set_extmark(
                self.state.bufnr,
                self.highlights.namespace_diff,
                virt_line_row,
                0,
                extmark_opts
            )
        end
    end
end

--- Geometry of the window showing the edited buffer, used to wrap removed content
---@return VirtLineGeometry geometry Falls back to a non-wrapping default without a window
function EditUI:_get_virt_line_geometry()
    local tabstop = vim.bo[self.state.bufnr].tabstop
    local winid = self:_get_window_for_buffer()
    if not winid or not vim.api.nvim_win_is_valid(winid) then
        return {
            width = vim.o.columns,
            textoff = 0,
            wrap = false,
            linebreak = false,
            breakat = vim.o.breakat,
            showbreak = "",
            breakindent = false,
            briopt = parse_breakindentopt(""),
            tabstop = tabstop,
        }
    end

    -- Virtual lines start at the text area, so the gutter (number, sign and fold
    -- columns, reported as `textoff`) is not available to them.
    local info = vim.fn.getwininfo(winid)[1]
    local textoff = info and info.textoff or 0
    local width = info and (info.width - textoff) or vim.api.nvim_win_get_width(winid)
    return {
        width = math.max(width, 1),
        textoff = textoff,
        wrap = vim.wo[winid].wrap,
        linebreak = vim.wo[winid].linebreak,
        breakat = vim.o.breakat,
        -- 'showbreak' is global-local, so resolve it rather than reading the local value
        showbreak = vim.api.nvim_get_option_value("showbreak", { win = winid }),
        breakindent = vim.wo[winid].breakindent,
        briopt = parse_breakindentopt(vim.wo[winid].breakindentopt),
        tabstop = tabstop,
    }
end

--- Build the virtual lines showing a hunk's removed content, honouring 'wrap'
---@param hunk_block DiffHunk Hunk whose `old_lines` are rendered as removed content
---@return table[] virt_lines Virtual lines in |nvim_buf_set_extmark()| format
function EditUI:_build_deletion_virt_lines(hunk_block)
    local geometry = self:_get_virt_line_geometry()
    self.state.virt_line_geometry = geometry

    local virt_lines = {}

    -- Removed lines are drawn from the leftmost window column (`virt_lines_leftcol`), so
    -- their gutter is built by hand: a marker where the sign column sits, padded up to
    -- `textoff` so that the removed text lines up with the real text around it. Like a
    -- real sign, the marker only appears on the first screen row of a wrapped line.
    local function gutter_chunks(is_first_row)
        if geometry.textoff <= 0 then
            return {}
        end
        return {
            { is_first_row and "-" or " ", text.highlights.diff_delete_sign },
            { string.rep(" ", geometry.textoff - 1), text.highlights.diff_delete },
        }
    end

    local function add(line)
        local rows = geometry.wrap and soft_wrap(line, geometry) or { line }
        for index, row in ipairs(rows) do
            -- With 'wrap' fill exactly the text area. With 'nowrap' the row scrolls
            -- horizontally instead, so extend the highlight one window past its own
            -- content to keep the band solid while scrolling through it.
            local pad_width = geometry.width
            if not geometry.wrap then
                pad_width = math.max(vim.o.columns, display_width(row, geometry.tabstop, 0) + geometry.width)
            end
            local padded = pad_to_width(row, pad_width, geometry.tabstop)
            local chunks = gutter_chunks(index == 1)
            table.insert(chunks, { padded, text.highlights.diff_delete })
            table.insert(virt_lines, chunks)
        end
    end

    -- Add deletion indicator for pure deletions
    if hunk_block.type == "deletion" then
        add(string.format("[DELETED %d line%s]", #hunk_block.old_lines, #hunk_block.old_lines > 1 and "s" or ""))
    end

    -- Add old content lines
    for _, line in ipairs(hunk_block.old_lines) do
        add(line)
    end

    return virt_lines
end

--- Extmark options rendering a hunk's removed content as virtual lines
---@param hunk_block DiffHunk Hunk whose `old_lines` are rendered as removed content
---@return table opts Options for |nvim_buf_set_extmark()|
function EditUI:_deletion_extmark_opts(hunk_block)
    -- Build the removed lines first: the geometry they were built for is read below, and
    -- the evaluation order of the fields of a table constructor is not guaranteed.
    local virt_lines = self:_build_deletion_virt_lines(hunk_block)
    local extmark_opts = {
        virt_lines = virt_lines,
        virt_lines_above = hunk_block.virt_lines_above,
        -- The hand-drawn gutter only lands in the gutter when the virtual lines start at
        -- the leftmost window column instead of at the text area.
        virt_lines_leftcol = self.state.virt_line_geometry.textoff > 0,
        priority = self.highlights.priority,
    }

    -- Under 'nowrap' let the removed lines scroll horizontally with the buffer text
    -- instead of staying pinned to the left. Under 'wrap' they are wrapped by hand and
    -- always fit, so the default truncation never kicks in.
    if HAS_VIRT_LINES_OVERFLOW then
        extmark_opts.virt_lines_overflow = self.state.virt_line_geometry.wrap and "trunc" or "scroll"
    end

    return extmark_opts
end

--- Re-wrap the removed content of all pending hunks after the window geometry or 'wrap'
--- changed. Extmark rows are read back from the buffer, so hunks keep their position
--- even when earlier hunks have already been accepted or rejected.
function EditUI:_refresh_deletion_virt_lines()
    if not self.state or self.state.has_completed or not self.state.hunk_blocks then
        return
    end
    if not vim.api.nvim_buf_is_valid(self.state.bufnr) then
        return
    end

    -- Window events fire in bulk, so skip the rebuild while the geometry is unchanged
    local geometry = self:_get_virt_line_geometry()
    if vim.deep_equal(self.state.virt_line_geometry, geometry) then
        return
    end
    self.state.virt_line_geometry = geometry

    for _, hunk_block in ipairs(self.state.hunk_blocks) do
        local extmark_id = hunk_block.del_extmark_id
        if extmark_id and not (self.state.completed_hunks or {})[hunk_block.hunk_id] then
            local mark =
                vim.api.nvim_buf_get_extmark_by_id(self.state.bufnr, self.highlights.namespace_diff, extmark_id, {})
            if mark and mark[1] then
                local extmark_opts = self:_deletion_extmark_opts(hunk_block)
                extmark_opts.id = extmark_id
                vim.api.nvim_buf_set_extmark(self.state.bufnr, self.highlights.namespace_diff, mark[1], 0, extmark_opts)
            end
        end
    end

    -- The hint is padded to the window width
    self:_update_hints()
end

--- Calculate proper placement for virtual lines handling file boundaries
---@param hunk_block  DiffHunk block to calculate placement for
---@return integer virt_line_row The row to place the virtual line
---@return boolean virt_lines_above Whether to place virtual lines above the target line
function EditUI:_calculate_virtual_line_placement(hunk_block)
    local file_line_count = vim.api.nvim_buf_line_count(self.state.bufnr)
    local target_line = hunk_block.applied_start_line - 1 -- Convert to 0-based

    -- At start of file (line 0 or 1)
    if target_line <= 0 then
        if #hunk_block.new_lines > 0 then
            return #hunk_block.new_lines - 1, false -- Place at line 0, above (since below doesn't work at start)
        end
        return 0, false -- Place at line 0, below (since above doesn't work at start)
    end

    -- At end of file
    if target_line >= file_line_count then
        return file_line_count - 1, false -- Place at last line, below
    end

    -- Middle of file - place above the target line
    return target_line, true
end

-- Set up keybindings for diff operations (hunk-based)
function EditUI:_setup_keybindings()
    local bufnr = self.state.bufnr

    local KEYBINDINGS = self.config.keybindings

    -- Store original keymaps before setting temporary ones
    self.state.original_keymaps = keymap_utils.store_original_keymaps("n", KEYBINDINGS, bufnr)

    -- All review keymaps are `nowait` so a complete match fires immediately
    -- instead of waiting `timeoutlen` for a longer sequence. This is load-bearing
    -- for the default `gr` (reject all): since Neovim 0.11 the stock LSP mappings
    -- `grn`, `gra`, `gri`, `grr` and `grt` are global, so `gr` is a *prefix* of
    -- five other maps. Without `nowait`, pressing `gr` during a review does
    -- nothing for a full second (default `timeoutlen` = 1000), and a following
    -- keystroke can resolve to an LSP action instead of rejecting the hunk.

    -- Accept current change
    vim.keymap.set({ "n" }, KEYBINDINGS.accept, function()
        self:_accept_current_hunk()
    end, { buffer = bufnr, nowait = true, desc = "Accept current hunk" })

    -- Reject current change
    vim.keymap.set({ "n" }, KEYBINDINGS.reject, function()
        self:_reject_current_hunk()
    end, { buffer = bufnr, nowait = true, desc = "Reject current hunk" })

    -- Navigate to next hunk
    vim.keymap.set({ "n" }, KEYBINDINGS.next, function()
        self:_navigate_next_hunk()
    end, { buffer = bufnr, nowait = true, desc = "Go to next hunk" })

    -- Navigate to previous hunk
    vim.keymap.set({ "n" }, KEYBINDINGS.prev, function()
        self:_navigate_prev_hunk()
    end, { buffer = bufnr, nowait = true, desc = "Go to previous hunk" })

    -- Accept all remaining changes
    vim.keymap.set({ "n" }, KEYBINDINGS.accept_all, function()
        self:_accept_all_remaining_hunks()
    end, { buffer = bufnr, nowait = true, desc = "Accept all remaining hunks" })

    -- Reject all remaining changes
    vim.keymap.set({ "n" }, KEYBINDINGS.reject_all, function()
        self:_reject_all_remaining_hunks()
    end, { buffer = bufnr, nowait = true, desc = "Reject all remaining hunks" })
end

-- Set up autocommands for buffer events
function EditUI:_setup_autocmds()
    local bufnr = self.state.bufnr

    -- Update hints on cursor movement
    vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
        buffer = bufnr,
        group = self.state.augroup,
        callback = vim.schedule_wrap(function()
            self:_update_hints()
        end),
    })

    -- Re-wrap removed content when the window geometry changes: Neovim does not wrap
    -- virtual lines, so their chunk width has to be recomputed by hand.
    vim.api.nvim_create_autocmd({ "VimResized", "WinResized", "WinEnter", "WinClosed" }, {
        group = self.state.augroup,
        callback = vim.schedule_wrap(function()
            self:_refresh_deletion_virt_lines()
        end),
    })

    -- Same for options that change 'wrap' itself or the width of the text area
    vim.api.nvim_create_autocmd({ "OptionSet" }, {
        pattern = {
            "wrap",
            "linebreak",
            "breakat",
            "breakindent",
            "breakindentopt",
            "showbreak",
            "number",
            "relativenumber",
            "numberwidth",
            "signcolumn",
            "foldcolumn",
            "tabstop",
        },
        group = self.state.augroup,
        callback = vim.schedule_wrap(function()
            self:_refresh_deletion_virt_lines()
        end),
    })

    -- Handle buffer save
    vim.api.nvim_create_autocmd({ "BufWritePost" }, {
        buffer = bufnr,
        group = self.state.augroup,
        callback = vim.schedule_wrap(function()
            self:_handle_save()
        end),
    })

    -- Handle buffer close
    vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
        buffer = bufnr,
        group = self.state.augroup,
        callback = vim.schedule_wrap(function()
            self:_handle_buffer_close()
        end),
    })
end

-- Accept all remaining hunks
function EditUI:_accept_all_remaining_hunks()
    if not self.state.hunk_blocks then
        return self:_complete_session()
    end

    for _, hunk in ipairs(self.state.hunk_blocks) do
        if not self.state.completed_hunks[hunk.hunk_id] then
            self:_accept_current_hunk(hunk)
        end
    end
    self:_complete_session()
end

-- Reject all remaining hunks
function EditUI:_reject_all_remaining_hunks()
    if not self.state.hunk_blocks then
        return self:_complete_session()
    end

    for _, hunk in ipairs(self.state.hunk_blocks) do
        if not (self.state.completed_hunks and self.state.completed_hunks[hunk.hunk_id]) then
            self:_reject_current_hunk(hunk)
        end
    end
    self:_complete_session()
end

--- Write the edited buffer, if it has changes.
---@return string? error Why the changes did not reach the file; nil once they did.
function EditUI:write_if_modified()
    local file = self.state.file_path
    local bufnr = self.state.bufnr
    local buf_state = vim.bo[bufnr]
    if not (file and buf_state and buf_state.modified) then
        return nil
    end
    -- The file may have changed on disk since the buffer was read, e.g. during the review.
    -- `:write` would then ask whether to overwrite it, and a reload slipping in while it
    -- asks would write the file back without the changes; refuse instead.
    local disk = buf_utils.sync_with_disk(bufnr)
    if disk == "conflict" then
        return string.format("`%s` changed on disk while it was being edited; it was not written.", file)
    elseif disk == "deleted" then
        return string.format("`%s` was deleted while it was being edited; it was not written.", file)
    end
    -- `:write` writes the current buffer, which need not be this one: an
    -- auto-approved edit never shows its buffer in a window. No file argument:
    -- a buffer created before its directory existed keeps an unresolved name,
    -- and `:write {file}` would take the canonical path for another file.
    local ok, err = pcall(vim.api.nvim_buf_call, bufnr, function()
        local written, write_err = pcall(vim.cmd.write)
        if not written and tostring(write_err):match("E212") then
            local dir = vim.fn.fnamemodify(file, ":h")
            if vim.fn.isdirectory(dir) == 0 then
                vim.fn.mkdir(dir, "p")
            end
            vim.cmd.write()
        elseif not written then
            error(write_err, 0)
        end
    end)
    if not ok then
        return string.format("writing `%s` failed: %s", file, tostring(err))
    end
    -- A `:write` the user declined, or one a `BufWriteCmd` swallowed, raises nothing.
    if vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].modified then
        return string.format("`%s` was not written; its buffer still has unsaved changes.", file)
    end
    return nil
end

-- Navigate to next hunk
---@return boolean success True if navigated to next hunk
function EditUI:_navigate_next_hunk()
    if not self.state.hunk_blocks then
        return false
    end

    local current_index = self.state.current_hunk_index or 1

    -- Find next uncompleted hunk
    for i = current_index + 1, #self.state.hunk_blocks do
        local hunk = self.state.hunk_blocks[i]
        if not (self.state.completed_hunks and self.state.completed_hunks[hunk.hunk_id]) then
            if self:_navigate_to_hunk(i) then
                self.state.current_hunk_index = i
                return true
            end
        end
    end

    -- Wrap to beginning
    for i = 1, current_index do
        local hunk = self.state.hunk_blocks[i]
        if not (self.state.completed_hunks and self.state.completed_hunks[hunk.hunk_id]) then
            if self:_navigate_to_hunk(i) then
                self.state.current_hunk_index = i
                return true
            end
        end
    end

    return false -- No more hunks
end

-- Navigate to previous hunk
---@return boolean success True if navigated to previous hunk
function EditUI:_navigate_prev_hunk()
    if not self.state.hunk_blocks then
        return false
    end

    local current_index = self.state.current_hunk_index or 1

    -- Find previous uncompleted hunk
    for i = current_index - 1, 1, -1 do
        local hunk = self.state.hunk_blocks[i]
        if not (self.state.completed_hunks and self.state.completed_hunks[hunk.hunk_id]) then
            if self:_navigate_to_hunk(i) then
                self.state.current_hunk_index = i
                return true
            end
        end
    end

    -- Wrap to end
    for i = #self.state.hunk_blocks, current_index + 1, -1 do
        local hunk = self.state.hunk_blocks[i]
        if not (self.state.completed_hunks and self.state.completed_hunks[hunk.hunk_id]) then
            if self:_navigate_to_hunk(i) then
                self.state.current_hunk_index = i
                return true
            end
        end
    end

    return false -- No more hunks
end

-- Validate hunk block and return location info to avoid duplicate extmark fetching
---@param hunk_block table Hunk block to validate
---@return table result Validation result with location info
function EditUI:_validate_hunk_block(hunk_block)
    -- Check if extmark_id exists
    if not hunk_block.extmark_id then
        return {
            status = "no_extmark_id",
            navigable = false,
            start_row = hunk_block.deletion_position or hunk_block.applied_start_line or 0,
            end_row = hunk_block.deletion_position or hunk_block.applied_end_line or 0,
        }
    end

    local extmark_details = vim.api.nvim_buf_get_extmark_by_id(
        self.state.bufnr,
        self.highlights.namespace_diff,
        hunk_block.extmark_id,
        { details = true }
    )

    -- Return both validation and location info
    local start_row = extmark_details[1] or 0
    local end_row = extmark_details[3] and extmark_details[3].end_row or start_row

    local result = {
        start_row = start_row,
        end_row = end_row,
        extmark_details = extmark_details,
    }

    -- Check if extmark exists
    if #extmark_details == 0 then
        result.status = "extmark_missing"
        result.navigable = false
        return result
    end

    -- Special handling for pure deletions
    if hunk_block.type == "deletion" then
        -- For deletions, extmark should point to virtual line with deletion marker
        result.status = "deletion_marker_present"
        result.navigable = true
        result.end_row = start_row -- Same line for deletion marker
        return result
    end

    -- Check if hunk was deleted (start == end but we expect multiple lines)
    if start_row == end_row and #hunk_block.new_lines > 1 then
        result.status = "content_deleted"
        result.navigable = false
        return result
    end

    -- Get current content in the range for additions and changes
    local current_lines = vim.api.nvim_buf_get_lines(self.state.bufnr, start_row, end_row, false)

    -- Check content status
    if vim.deep_equal(current_lines, hunk_block.new_lines) then
        result.status = "matches_new"
        result.navigable = true
    elseif vim.deep_equal(current_lines, hunk_block.old_lines) then
        result.status = "matches_old"
        result.navigable = true
    else
        result.status = "user_modified"
        result.navigable = true
    end
    return result
end

-- Navigate to specific hunk using validation result (avoids duplicate extmark fetching)
---@param hunk_index integer Hunk index to navigate to
---@return boolean success True if navigation was successful
function EditUI:_navigate_to_hunk(hunk_index)
    if not self.state.hunk_blocks then
        return false
    end

    local hunk_block = self.state.hunk_blocks[hunk_index]
    if not hunk_block then
        return false
    end

    local validation = self:_validate_hunk_block(hunk_block)
    if not validation.navigable then
        -- Skip this hunk, try next
        return self:_find_next_navigable_hunk(hunk_index)
    end

    -- Use validation.start_row directly, no need to fetch extmark again
    local winid = self:_get_window_for_buffer()
    if winid then
        vim.api.nvim_win_set_cursor(winid, { validation.start_row + 1, 0 })
        vim.api.nvim_win_call(winid, function()
            vim.cmd("normal! zz")
        end)
        return true
    end

    return false
end

-- Reject current hunk using validation result (avoids duplicate extmark fetching)
---@param hunk_block table? Optional specific hunk to reject
function EditUI:_reject_current_hunk(hunk_block)
    local target_hunk = hunk_block or self:_get_current_hunk()
    if not target_hunk then
        return
    end

    local validation = self:_validate_hunk_block(target_hunk)
    if not validation.navigable then
        -- Hunk is not available, just mark as completed
        self.state.completed_hunks[target_hunk.hunk_id] = "skipped"
        return
    end

    -- Handle different hunk types for rejection
    if target_hunk.type == "deletion" then
        -- For deletions, we need to restore the deleted content
        -- Insert the old lines at the deletion position
        local insert_pos = target_hunk.deletion_position or validation.start_row
        vim.api.nvim_buf_set_lines(
            self.state.bufnr,
            insert_pos - 1,
            insert_pos - 1, -- Insert without replacing
            false,
            target_hunk.old_lines
        )
    elseif target_hunk.type == "addition" then
        -- For additions, remove the added lines
        vim.api.nvim_buf_set_lines(
            self.state.bufnr,
            validation.start_row,
            validation.end_row,
            false,
            {} -- Remove lines
        )
    else
        -- For changes, replace new content with old content
        vim.api.nvim_buf_set_lines(
            self.state.bufnr,
            validation.start_row,
            validation.end_row,
            false,
            target_hunk.old_lines
        )
    end

    -- Mark as rejected and remove highlights
    self.state.completed_hunks = self.state.completed_hunks or {}
    self.state.completed_hunks[target_hunk.hunk_id] = "rejected"
    self:_remove_hunk_highlights(target_hunk)
    if not self:_navigate_next_hunk() then
        return self:_complete_session()
    end
end

-- Accept current hunk (just remove highlights and mark as accepted)
---@param hunk_block table? Optional specific hunk to accept
function EditUI:_accept_current_hunk(hunk_block)
    local target_hunk = hunk_block or self:_get_current_hunk()
    if not target_hunk then
        return
    end

    -- Mark as accepted and remove highlights
    self.state.completed_hunks = self.state.completed_hunks or {}
    self.state.completed_hunks[target_hunk.hunk_id] = "accepted"
    self:_remove_hunk_highlights(target_hunk)
    if not self:_navigate_next_hunk() then
        return self:_complete_session()
    end
end

-- Find next navigable hunk starting from given index
---@param current_index integer Current hunk index
---@return boolean success True if found and navigated to next hunk
function EditUI:_find_next_navigable_hunk(current_index)
    if not self.state.hunk_blocks then
        return false
    end

    -- Search forward from current position
    for i = current_index + 1, #self.state.hunk_blocks do
        local hunk_block = self.state.hunk_blocks[i]
        if not self.state.completed_hunks[hunk_block.hunk_id] then
            local validation = self:_validate_hunk_block(hunk_block)
            if validation.navigable then
                return self:_navigate_to_hunk(i)
            end
        end
    end

    -- Wrap around to beginning
    for i = 1, current_index do
        local hunk_block = self.state.hunk_blocks[i]
        if not self.state.completed_hunks[hunk_block.hunk_id] then
            local validation = self:_validate_hunk_block(hunk_block)
            if validation.navigable then
                return self:_navigate_to_hunk(i)
            end
        end
    end

    return false -- No more navigable hunks
end

-- Get current hunk based on cursor position
---@return DiffHunk? Current hunk block or nil if not found
function EditUI:_get_current_hunk()
    if not self.state.hunk_blocks then
        return
    end

    local winid = self:_get_window_for_buffer()
    if not winid then
        return
    end

    local cursor_line = vim.api.nvim_win_get_cursor(winid)[1] - 1

    for _, hunk_block in ipairs(self.state.hunk_blocks) do
        if self.state.completed_hunks[hunk_block.hunk_id] then
            goto continue
        end

        local validation = self:_validate_hunk_block(hunk_block)
        if validation.navigable then
            if cursor_line >= validation.start_row and cursor_line <= validation.end_row then
                return hunk_block
            end
        end

        ::continue::
    end
end

-- Remove highlights for a specific hunk
---@param hunk_block DiffHunk Hunk block to remove highlights from
function EditUI:_remove_hunk_highlights(hunk_block)
    if hunk_block.extmark_id then
        pcall(vim.api.nvim_buf_del_extmark, self.state.bufnr, self.highlights.namespace_diff, hunk_block.extmark_id)
        hunk_block.extmark_id = nil
    end
    if hunk_block.del_extmark_id then
        pcall(vim.api.nvim_buf_del_extmark, self.state.bufnr, self.highlights.namespace_diff, hunk_block.del_extmark_id)
        hunk_block.del_extmark_id = nil
    end
    if hunk_block.sign_extmark_id then
        pcall(
            vim.api.nvim_buf_del_extmark,
            self.state.bufnr,
            self.highlights.namespace_diff,
            hunk_block.sign_extmark_id
        )
        hunk_block.sign_extmark_id = nil
    end
    -- Clear current hint for the removed block's line
    vim.api.nvim_buf_clear_namespace(self.state.bufnr, self.highlights.namespace_hints, 0, -1)
end

-- Get window ID for the buffer
---@return integer? winid Window ID or nil if not found
function EditUI:_get_window_for_buffer()
    for _, winid in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(winid) == self.state.bufnr then
            return winid
        end
    end
    return nil
end

-- Restore original content for a block
---@param block LocatedBlock Block to restore
function EditUI:_restore_block_original_content(block)
    local start_line = block.applied_start_line or 1
    local end_line = block.applied_end_line or 1
    vim.api.nvim_buf_set_lines(self.state.bufnr, start_line - 1, end_line, false, block.location_result.found_lines)

    -- Update the block's position after restoration
    block.applied_end_line = start_line + #block.location_result.found_lines - 1
end

-- Update hint display (hunk-based)
function EditUI:_update_hints()
    if not self.state or not self.state.hunk_blocks then
        return
    end

    vim.api.nvim_buf_clear_namespace(self.state.bufnr, self.highlights.namespace_hints, 0, -1)
    local current_hunk = self:_get_current_hunk()
    if not current_hunk then
        return
    end

    -- For all hunks of a block, show the block confidence
    local confidence = current_hunk.confidence
    local current_index = self.state.current_hunk_index or 1
    local index = string.format("%d/%d", current_index, #self.state.hunk_blocks)
    local chunks = self:_create_hint_line(confidence, index)

    -- Virtual lines cannot be right-aligned, so pad the hint up to the right edge of the text area
    local width = 0
    for _, chunk in ipairs(chunks) do
        width = width + vim.api.nvim_strwidth(chunk[1])
    end
    local room = self:_get_virt_line_geometry().width - width
    if room > 0 then
        table.insert(chunks, 1, { string.rep(" ", room) })
    end

    local row, above = self:_hint_placement(current_hunk)
    vim.api.nvim_buf_set_extmark(self.state.bufnr, self.highlights.namespace_hints, row, 0, {
        virt_lines = { chunks },
        virt_lines_above = above,
        priority = self.highlights.priority,
    })
end

--- Where the hint for `hunk_block` goes. It sits on a virtual line of its own so that it
--- hides no buffer text, normally right before the hunk and its removed lines. Virtual
--- lines above the first buffer line are never scrolled into view, and removed lines
--- drawn below their anchor (at either end of the file) would end up between the hint
--- and the hunk, so in those cases the hint follows the hunk instead.
---@param hunk_block DiffHunk Hunk the hint describes
---@return integer row 0-based row to anchor the hint at
---@return boolean above Whether the hint goes above that row rather than below it
function EditUI:_hint_placement(hunk_block)
    local bufnr, ns = self.state.bufnr, self.highlights.namespace_diff
    if hunk_block.del_extmark_id and hunk_block.virt_lines_above == false then
        local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, ns, hunk_block.del_extmark_id, {})
        if mark[1] then
            -- Virtual lines below one row are drawn in creation order, and the hint is
            -- recreated on every update, so it always lands after the removed lines.
            return mark[1], false
        end
    end

    local validation = self:_validate_hunk_block(hunk_block)
    local start_row = math.max(0, validation.start_row)
    if start_row > 0 then
        return start_row - 1, false
    end

    -- The band's `end_row` is exclusive: the first row after the hunk
    local line_count = vim.api.nvim_buf_line_count(bufnr)
    local end_row = math.max(validation.end_row or 0, 1)
    if end_row < line_count then
        return end_row, true
    end
    return line_count - 1, false
end

-- Handle buffer save
function EditUI:_handle_save()
    -- If there are still pending hunks, treat save as accept all
    local has_pending = #vim.tbl_filter(function(hunk)
        return not self.state.completed_hunks[hunk.hunk_id]
    end, self.state.hunk_blocks) > 0

    if has_pending then
        return self:_accept_all_remaining_hunks()
    end
    self:_complete_session()
end

-- Handle buffer close
function EditUI:_handle_buffer_close()
    if not self.state or self.state.has_completed then
        return
    end
    self.state.callbacks.on_cancel("User closed the editor without accepting the changes.")
end

-- Complete the editing session
function EditUI:_complete_session()
    if not self.state or self.state.has_completed then
        return
    end
    self.state.has_completed = true
    self:_remove_row()
    self:_finish_review()
    local write_error = self:write_if_modified()
    vim.schedule(function()
        local origin_winnr = self.state.origin_winnr
        local windowless = self.state.windowless
        -- The session decides how to report a write that failed; the review itself is over.
        self.state.callbacks.on_complete(write_error)
        -- A session that never left the user's window has nothing to go back to.
        if
            not windowless
            and self.config.go_to_origin_on_complete
            and origin_winnr
            and vim.api.nvim_win_is_valid(origin_winnr)
        then
            pcall(vim.api.nvim_set_current_win, origin_winnr)
        end
    end)
end

--- Generate block-focused summary for LLM
--- @param final_content string Final content after edits
--- @param config table Configuration options for summary generation
--- @return string Summary of block results formatted for markdown
function EditUI:_generate_block_summary(final_content, config)
    -- Handle case where no hunk blocks were generated (no actual changes)
    if not self.state.hunk_blocks or #self.state.hunk_blocks == 0 then
        return string.format(
            "No changes were applied in `%s` file. Because, REPLACE content of all provided SEARCH/REPLACE block(s) was found identical to the content found at that location",
            self.state.file_path
        )
    end

    -- Analyze block results
    local block_results = self:_analyze_block_results()

    -- Count block statuses
    local fully_applied = 0
    local partially_applied = 0
    local fully_rejected = 0

    for _, result in pairs(block_results) do
        if result.status == "FULLY_APPLIED" then
            fully_applied = fully_applied + 1
        elseif result.status == "PARTIALLY_APPLIED" then
            partially_applied = partially_applied + 1
        else
            fully_rejected = fully_rejected + 1
        end
    end

    local total_blocks = fully_applied + partially_applied + fully_rejected
    local summary = ""

    -- Simple messages for straightforward cases
    if fully_applied == total_blocks then
        summary = string.format("All %d block(s) were successfully applied to `%s`", total_blocks, self.state.file_path)
    elseif fully_rejected == total_blocks then
        summary = string.format(
            "All %d block(s) were rejected - no changes were applied to `%s`",
            total_blocks,
            self.state.file_path
        )
    else
        -- Detailed breakdown for mixed results
        local applied_count = fully_applied + partially_applied
        summary = string.format(
            "%d of %d block(s) were applied to `%s`\n\n",
            applied_count,
            total_blocks,
            self.state.file_path
        )

        -- Add details for each block in order
        local sorted_blocks = {}
        for block_id, result in pairs(block_results) do
            table.insert(sorted_blocks, result)
        end
        table.sort(sorted_blocks, function(a, b)
            return a.block_id < b.block_id
        end)

        for _, result in ipairs(sorted_blocks) do
            summary = summary .. self:_format_block_result(result) .. "\n\n"
        end
    end

    -- Always add final diff
    if config.include_final_diff then
        summary = summary .. self:_create_final_diff_section(final_content)
    end

    return summary
end

--- Analyze hunk results grouped by parent blocks
---@return table<integer, table> block_results
function EditUI:_analyze_block_results()
    local block_results = {}

    -- Group hunks by parent block
    for _, hunk in ipairs(self.state.hunk_blocks) do
        local parent_id = hunk.parent_id
        if not block_results[parent_id] then
            block_results[parent_id] = {
                block_id = parent_id,
                rejected_lines = {},
                total_hunks = 0,
                accepted_hunks = 0,
            }
        end

        block_results[parent_id].total_hunks = block_results[parent_id].total_hunks + 1

        local status = self.state.completed_hunks[hunk.hunk_id] or "accepted"
        if status == "accepted" then
            block_results[parent_id].accepted_hunks = block_results[parent_id].accepted_hunks + 1
        else
            block_results[parent_id].rejected_lines = vim.deepcopy(hunk.new_lines)
        end
    end

    -- Determine status for each block
    for _, result in pairs(block_results) do
        if result.accepted_hunks == result.total_hunks then
            result.status = "FULLY_APPLIED"
        elseif result.accepted_hunks == 0 then
            result.status = "REJECTED"
        else
            result.status = "PARTIALLY_APPLIED"
        end
    end

    return block_results
end

--- Format individual block result for summary
--- @param result table Block result containing status and details
--- @return string Formatted block result for markdown
function EditUI:_format_block_result(result)
    if result.status == "FULLY_APPLIED" then
        return string.format("### %s: FULLY APPLIED\nAll changes from this block were accepted.", result.block_id)
    elseif result.status == "REJECTED" then
        return string.format("### %s: REJECTED\nAll changes from this block were rejected.", result.block_id)
    else
        -- PARTIALLY_APPLIED
        local rejected_content = table.concat(result.rejected_lines, "\n")
        return string.format(
            "### %s: PARTIALLY APPLIED\nThe following lines from your REPLACE content were NOT accepted by the user:\n```\n%s\n```",
            result.block_id,
            rejected_content
        )
    end
end

---Create final diff section only for edits
---@param final_content string Final content after edits
---@param original_content string? Original content (fallback to state if not provided)
---@return string Final diff section formatted for markdown
function EditUI:_create_final_diff_section(final_content, original_content)
    local function add_new_lines(content)
        if content:sub(-1) ~= "\n" then
            return content .. "\n"
        end
        return content
    end

    -- Use provided original content or fallback to state
    local orig_content = original_content or self.state.original_content

    -- Avoiding diff generation if the entire file is being replaced
    if self.state.is_replacing_entire_file then
        return ""
    end

    local diff_output = vim.trim(
        vim.diff(add_new_lines(orig_content), add_new_lines(final_content), { result_type = "unified", ctxlen = 1 })
            or ""
    )

    return string.format(
        "\n\n### BEFORE vs AFTER EDIT SESSION DIFF for `%s`:\nIMPORTANT: Carefully observe this diff to understand the changes applied in the edit session including user edits or formatters etc \n```diff\n%s\n```",
        self.state.file_path,
        diff_output
    )
end

--- Add diagnostic feedback to the summary
--- @param summary string Initial summary text
--- @param config table Configuration options for diagnostics
--- @param callback function Callback to execute with the final summary
function EditUI:_add_diagnostic_feedback(summary, config, callback)
    local lsp_feedback = ""
    local bufnr = self.state.bufnr
    local file_path = self.state.file_path
    if not config.send_diagnostics then
        return callback(summary)
    end
    vim.defer_fn(function()
        local min_severity = config.diagnostic_severity or vim.diagnostic.severity.WARN
        local all_diagnostics = vim.diagnostic.get(bufnr)
        local diagnostics = vim.tbl_filter(function(diag)
            return diag.severity <= min_severity
        end, all_diagnostics)
        if #diagnostics > 0 then
            lsp_feedback = string.format("\n\n## CURRENT DIAGNOSTICS FOR `%s` :\n", file_path)

            -- Get file content for context
            local file_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)

            -- Group diagnostics by line number
            local diag_by_line = {}
            for _, diag in ipairs(diagnostics) do
                local line_num = diag.lnum + 1 -- Convert to 1-based
                if not diag_by_line[line_num] then
                    diag_by_line[line_num] = {}
                end
                table.insert(diag_by_line[line_num], diag)
            end

            -- Format each line with its diagnostics
            for line_num in vim.spairs(diag_by_line) do
                local line_content = file_lines[line_num] or ""
                local number = string.format("%d ", line_num)
                lsp_feedback = lsp_feedback .. string.format("\n%s| %s\n", number, line_content)

                for _, diag in ipairs(diag_by_line[line_num]) do
                    lsp_feedback = lsp_feedback
                        .. string.format(
                            string.rep(" ", #number) .. "| %s (%s from %s)\n",
                            diag.message or "No message",
                            vim.diagnostic.severity[diag.severity],
                            diag.source or "Unknown"
                        )
                end
            end
        end
        callback(summary .. lsp_feedback)
    end, config.wait_for_diagnostics or 0)
end

-- Generate comprehensive summary of the editing session
---@param config table Options including final_content, original_content, config
---@param callback function Callback to receive the summary string
function EditUI:get_summary(config, callback)
    if not self.state then
        return callback("")
    end

    local file_lines = vim.api.nvim_buf_get_lines(self.state.bufnr, 0, -1, false)
    local final_content = table.concat(file_lines, "\n")

    local summary_parts = {}

    -- Generate session summary if enabled
    if config.include_session_summary then
        local session_summary = self:_generate_block_summary(final_content, config)
        if session_summary and session_summary ~= "" then
            table.insert(summary_parts, session_summary)
        end
    end

    local base_summary = table.concat(summary_parts, "\n\n")

    -- Add diagnostic feedback if enabled (asynchronous)
    if config.send_diagnostics then
        self:_add_diagnostic_feedback(base_summary, config, callback)
    else
        callback(base_summary)
    end
end

-- Cleanup UI resources
function EditUI:cleanup()
    self:_remove_row()
    self:_finish_review()
    -- A review still held back has no state yet; dropping it must not report a cancel,
    -- since cleanup is what the cancel path itself ends in.
    if self.gate then
        self.gate:close()
        self.gate = nil
    end
    if not self.state then
        return
    end

    local bufnr = self.state.bufnr

    -- Clear namespaces
    if vim.api.nvim_buf_is_valid(bufnr) then
        vim.api.nvim_buf_clear_namespace(bufnr, self.highlights.namespace_diff, 0, -1)
        vim.api.nvim_buf_clear_namespace(bufnr, self.highlights.namespace_hints, 0, -1)

        -- Restore original keymaps and clean up temporary ones
        if self.state.original_keymaps then
            keymap_utils.restore_keymaps("n", self.config.keybindings, bufnr, self.state.original_keymaps)
        end
    end

    -- Give the window its own 'signcolumn' back
    local pinned = self.state.signcolumn
    if pinned and vim.api.nvim_win_is_valid(pinned.winid) then
        vim.wo[pinned.winid].signcolumn = pinned.value
    end

    -- Clean up autocommands
    pcall(vim.api.nvim_del_augroup_by_id, self.state.augroup)

    self.state = nil
end

-- Powerline's rounded caps (U+E0B6, U+E0B4), spelt as bytes: Lua 5.1 has no `\u{}` escape, and
-- a literal private-use glyph renders blank in most fonts, so it is easily lost unnoticed.
local CAP_LEFT, CAP_RIGHT = "\238\130\182", "\238\130\180"

--- Create a hint line for the current hunk: a pill whose rounded caps each take the background
--- of the segment they close. A confidence badge leads it only for hunks that carry a confidence,
--- i.e. were located by fuzzy matching, where it colours the hunk by how sure that match is.
--- @param confidence number? Confidence percentage of the current hunk, nil when it has none
--- @param progress string Progress string in the format "current/total"
--- @return table Hint line as a table of text segments with highlights
function EditUI:_create_hint_line(confidence, progress)
    local KEYBINDINGS = self.config.keybindings
    local keys = string.format(
        " accept (%s) reject (%s) accept-all (%s) reject-all (%s) ",
        KEYBINDINGS.accept,
        KEYBINDINGS.reject,
        KEYBINDINGS.accept_all,
        KEYBINDINGS.reject_all
    )
    if not confidence then
        return {
            { CAP_LEFT, text.highlights.hint_cap },
            { string.format(" %s │%s", progress, keys), text.highlights.hint },
            { CAP_RIGHT, text.highlights.hint_cap },
        }
    end
    local hl_type = confidence < 100 and "warn" or "success"
    return {
        { CAP_LEFT, text.highlights[hl_type] },
        { string.format(" %d%% │ %s ", confidence, progress), text.highlights[hl_type .. "_fill"] },
        { keys, text.highlights.hint },
        { CAP_RIGHT, text.highlights.hint_cap },
    }
end

return EditUI
