--[[ MCPHub highlight utilities ]]
local M = {}
M.setup_called = false

-- Highlight group names
M.groups = {
    title = "MCPHubTitle",
    header = "MCPHubHeader",
    header_btn = "MCPHubHeaderBtn",
    header_btn_shortcut = "MCPHubHeaderBtnShortcut",
    header_shortcut = "MCPHubHeaderShortcut",
    keymap = "MCPHubKeymap",

    success = "MCPHubSuccess",
    success_italic = "MCPHubSuccessItalic",
    success_fill = "MCPHubSuccessFill",
    info = "MCPHubInfo",
    warn = "MCPHubWarning",
    warn_fill = "MCPHubWarnFill",
    warn_italic = "MCPHubWarnItalic",
    error = "MCPHubError",
    error_fill = "MCPHubErrorFill",
    muted = "MCPHubMuted",
    link = "MCPHubLink",

    -- Button highlights for confirmation dialogs
    button_active = "MCPHubButtonActive",
    button_inactive = "MCPHubButtonInactive",
    -- Seamless border (matches float background)
    seamless_border = "MCPHubSeamlessBorder",

    -- JSON syntax highlights
    json_property = "MCPHubJsonProperty",
    json_string = "MCPHubJsonString",
    json_number = "MCPHubJsonNumber",
    json_boolean = "MCPHubJsonBoolean",
    json_null = "MCPHubJsonNull",
    json_punctuation = "MCPHubJsonPunctuation",
    -- Markdown specific highlights
    text = "MCPHubText", -- Regular markdown text
    code = "MCPHubCode", -- Code blocks
    heading = "MCPHubHeading", -- Markdown headings
    -- Diff visualization highlights
    diff_add = "MCPHubDiffAdd", -- Background band behind added lines
    diff_add_sign = "MCPHubDiffAddSign", -- Sign column marker on added lines
    diff_change = "MCPHubDiffChange", -- New content being added
    diff_delete = "MCPHubDiffDelete", -- Band behind removed lines
    diff_delete_sign = "MCPHubDiffDeleteSign", -- Gutter marker on removed lines
    mermaid = "MCPHubMermaid", -- `render_mermaid` drawings in a chat
    hint = "MCPHubHint", -- Body of the review hint above a hunk
    hint_cap = "MCPHubHintCap", -- Rounded caps closing that body
}

-- Get highlight attributes from a highlight group
local function get_hl_attrs(name)
    -- `link = false` resolves links, so a group a colorscheme defines as a link to another
    -- one still yields effective attributes here instead of just the linked group's name.
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
    if not ok or not hl then
        return {}
    end
    return hl
end

-- Get color from highlight group or fallback
local function get_color(group, attr, fallback)
    local hl = get_hl_attrs(group)
    local val = hl[attr] and string.format("#%06x", hl[attr])
    if not val then
        val = fallback
    end
    return val
end

--- Mix `color` into `base`.
---@param color string Colour mixed in, as `#rrggbb`
---@param base string Colour mixed into, as `#rrggbb`
---@param alpha number Share of `color` in the result, in [0, 1]
---@return string blended Result as `#rrggbb`
local function blend(color, base, alpha)
    local function channels(value)
        local rgb = tonumber(value:sub(2), 16) or 0
        return math.floor(rgb / 65536) % 256, math.floor(rgb / 256) % 256, rgb % 256
    end
    local color_r, color_g, color_b = channels(color)
    local base_r, base_g, base_b = channels(base)
    local function mix(front, back)
        return math.floor(front * alpha + back * (1 - alpha) + 0.5)
    end
    return string.format("#%02x%02x%02x", mix(color_r, base_r), mix(color_g, base_g), mix(color_b, base_b))
end

-- Apply highlight groups
function M.apply_highlights()
    -- Get colors from current theme
    local normal_bg = get_color("Normal", "bg", "#1a1b26")
    local normal_fg = get_color("Normal", "fg", "#c0caf5")
    local float_bg = get_color("NormalFloat", "bg", normal_bg)
    local border_fg = get_color("FloatBorder", "fg", "#555555")
    local border_bg = get_color("FloatBorder", "bg", normal_bg)
    local comment_fg = get_color("Comment", "fg", "#808080")

    -- Get semantic colors
    local error_color = get_color("DiagnosticError", "fg", "#f44747")
    local warn_color = get_color("DiagnosticWarn", "fg", "#ff8800")
    local info_color = get_color("DiagnosticInfo", "fg", "#4fc1ff")
    local success_color = get_color("DiagnosticHint", "fg", "#89d185")
    local macro_color = get_color("Macro", "fg", "#98c379")

    -- Get UI colors
    local pmenu_sel_bg = get_color("PmenuSel", "bg", "#444444")
    local pmenu_sel_fg = get_color("PmenuSel", "fg", "#d4d4d4")
    local special_key = get_color("Special", "fg", "#ff966c")
    local title_color = get_color("Title", "fg", "#c792ea")

    -- Diff colours. The bands come from the colorscheme's diff backgrounds, which are
    -- already tuned to sit on 'Normal', and the markers from the standard `Added` and
    -- `Removed` groups. Without a diff background, tint 'Normal' with the marker colour.
    local add_fg = get_color("Added", "fg", get_color("DiffAdd", "fg", "#1abc9c"))
    local del_fg = get_color("Removed", "fg", get_color("DiffDelete", "fg", "#db4b4b"))
    local add_bg = get_color("DiffAdd", "bg", blend(add_fg, normal_bg, 0.12))
    local del_bg = get_color("DiffDelete", "bg", blend(del_fg, normal_bg, 0.12))

    -- The hint's surface is derived from 'Normal' rather than borrowed from a UI group: its
    -- caps are drawn in the surface colour, so they only join up with a background we own.
    local hint_bg = blend(normal_fg, normal_bg, 0.14)

    local highlights = {
        -- Title and headers
        -- pink
        [M.groups.title] = "Title",

        -- Header buttons - these need custom styling for visibility
        [M.groups.header_btn] = {
            fg = normal_bg,
            bg = title_color,
            bold = true,
        },
        [M.groups.header_btn_shortcut] = {
            fg = normal_bg,
            bg = title_color,
            bold = true,
        },

        -- Header components - use existing UI highlights for consistency
        [M.groups.header] = {
            fg = title_color,
            bg = "NONE",
            bold = true,
        },
        [M.groups.header_shortcut] = {
            fg = title_color,
            bold = true,
        },

        -- Button highlights for confirmation dialogs
        [M.groups.button_active] = "Visual",
        [M.groups.button_inactive] = "CursorLine",
        -- Status and messages
        [M.groups.error] = {
            bg = "NONE",
            fg = error_color,
        },
        [M.groups.error_fill] = {
            bg = error_color,
            fg = normal_bg,
            bold = true,
        },
        [M.groups.warn] = {
            bg = "NONE",
            fg = warn_color,
        },
        [M.groups.warn] = {
            bg = "NONE",
            fg = warn_color,
        },
        [M.groups.warn_italic] = {
            bg = "NONE",
            fg = warn_color,
            italic = true,
        },
        [M.groups.warn_fill] = {
            bg = warn_color,
            fg = normal_bg,
            bold = true,
        },
        [M.groups.info] = {
            bg = "NONE",
            fg = info_color,
        },
        [M.groups.success] = {
            bg = "NONE",
            fg = success_color,
        },
        [M.groups.success_italic] = {
            bg = "NONE",
            fg = success_color,
            bold = true,
            italic = true,
        },
        [M.groups.success_fill] = {
            bg = success_color,
            fg = normal_bg,
            bold = true,
        },
        [M.groups.muted] = {
            fg = comment_fg,
        },
        [M.groups.keymap] = {
            fg = special_key,
            bold = true,
        },
        [M.groups.link] = {
            bg = "NONE",
            fg = info_color,
            underline = true,
        },
        -- JSON syntax highlights linked to built-in groups
        [M.groups.json_property] = "@property",
        [M.groups.json_string] = "String",
        [M.groups.json_number] = "Number",
        [M.groups.json_boolean] = "Boolean",
        [M.groups.json_null] = "keyword",
        [M.groups.json_punctuation] = "Delimiter",

        -- Markdown highlights
        [M.groups.text] = {
            fg = normal_fg,
            bg = "NONE",
        },
        [M.groups.code] = "Special",
        [M.groups.heading] = "Title",

        -- Seamless border (matches float background)
        [M.groups.seamless_border] = "FloatBorder",

        -- `render_mermaid` drawings: uncoloured, so they take the chat window's own background
        [M.groups.mermaid] = {},

        [M.groups.hint] = {
            bg = hint_bg,
            fg = normal_fg,
        },
        [M.groups.hint_cap] = {
            fg = hint_bg,
            bg = "NONE",
        },

        -- Diff visualization highlights. The added band lies on real buffer lines at a
        -- priority above treesitter, so it carries a background only: a foreground here
        -- would replace their syntax highlighting. Removed lines are virtual text without
        -- syntax of their own, so their band does set one.
        [M.groups.diff_add] = {
            bg = add_bg,
        },
        [M.groups.diff_add_sign] = {
            fg = add_fg,
            bg = "NONE",
            bold = true,
        },
        [M.groups.diff_change] = "DiffChange",
        [M.groups.diff_delete] = {
            bg = del_bg,
            fg = del_fg,
            italic = true,
        },
        [M.groups.diff_delete_sign] = {
            fg = del_fg,
            bg = del_bg,
            bold = true,
        },
    }

    for group, link in pairs(highlights) do
        local hl = type(link) == "table" and link or { link = link }
        hl.default = true
        vim.api.nvim_set_hl(0, group, hl)
    end
end

function M.setup()
    if M.setup_called then
        return
    end
    M.setup_called = true
    M.apply_highlights()

    local group = vim.api.nvim_create_augroup("MCPHubHighlights", { clear = true })
    vim.api.nvim_create_autocmd("ColorScheme", {
        group = group,
        callback = M.apply_highlights,
        desc = "Update MCPHub highlights when colorscheme changes",
    })
    vim.api.nvim_create_autocmd("VimEnter", {
        group = group,
        callback = M.apply_highlights,
        desc = "Apply MCPHub highlights on VimEnter",
    })
end

return M
