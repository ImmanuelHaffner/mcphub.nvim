--- Renders a Mermaid diagram with beautiful-mermaid in every variant the
--- `render_mermaid` tool may show, in one `node` process. The library takes no
--- width, so fitting a chat is a matter of picking the first variant narrow
--- enough, which is pure Lua: a resize never starts a process.
local M = {}

--- Spacings from roomiest, the library's defaults, to tightest.
M.SPACINGS = {
    { paddingX = 5, paddingY = 5, boxBorderPadding = 1 },
    { paddingX = 3, paddingY = 3, boxBorderPadding = 1 },
    { paddingX = 2, paddingY = 2, boxBorderPadding = 1 },
    { paddingX = 1, paddingY = 1, boxBorderPadding = 0 },
}

M.TIMEOUT_MS = 10000

M.SCRIPT = vim.fs.joinpath(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)), "render.mjs")

local KINDS = {
    graph = "flowchart",
    flowchart = "flowchart",
    sequenceDiagram = "sequence diagram",
    classDiagram = "class diagram",
    stateDiagram = "state diagram",
    ["stateDiagram-v2"] = "state diagram",
    erDiagram = "ER diagram",
    xychart = "XY chart",
    ["xychart-beta"] = "XY chart",
}

---@class MCPHub.MermaidVariant
---@field lines string[]
---@field width integer Display width of the widest line
---@field transposed boolean Drawn across the source's axis, top-down for left-to-right or the reverse
---@field direction string? The flowchart direction it is drawn in, a key of `M.DIRECTIONS`
---@field spacing integer Index into `M.SPACINGS`

---@class MCPHub.MermaidDrawing
---@field kind string What the diagram is, e.g. "flowchart"
---@field direction string? The flowchart direction as written, a key of `M.DIRECTIONS`
---@field variants MCPHub.MermaidVariant[] In order of preference

--- How each flowchart direction reads.
M.DIRECTIONS = { LR = "left-to-right", RL = "right-to-left", TD = "top-down", TB = "top-down", BT = "bottom-up" }

--- The header line, the first that is neither blank nor a `%%` comment.
---@param lines string[]
---@return integer? index
---@return string? line
local function header(lines)
    for i, line in ipairs(lines) do
        if line:match("%S") and not line:match("^%s*%%%%") then
            return i, line
        end
    end
end

---@param source string
---@return string
function M.kind(source)
    local _, line = header(vim.split(source, "\n", { plain = true }))
    local word = line and line:match("^%s*([%w%-]+)")
    return word and (KINDS[word] or word) or "diagram"
end

--- A flowchart's header: its index, the line and its direction; nil for any other diagram.
---@param lines string[]
---@return integer? index
---@return string? line
---@return string? direction
local function flowchart_header(lines)
    local i, line = header(lines)
    if not i then
        return nil
    end
    ---@cast line string
    local keyword, direction = line:match("^%s*(%a+)%s+(%a%a)%f[%A]")
    if (keyword == "graph" or keyword == "flowchart") and M.DIRECTIONS[direction] then
        return i, line, direction
    end
end

--- A flowchart's direction as written, nil for any other diagram.
---@param source string
---@return string?
function M.direction(source)
    return select(3, flowchart_header(vim.split(source, "\n", { plain = true })))
end

--- The source of a flowchart redrawn across its axis, and the direction it is
--- then drawn in; nil for any other diagram. Left-to-right turns top-down,
--- which is narrower for a long chain, and top-down turns left-to-right,
--- which is narrower for a wide fan-out, whose siblings then stack.
---@param source string
---@return string? source
---@return string? direction
function M.transposed(source)
    local lines = vim.split(source, "\n", { plain = true })
    local i, line, direction = flowchart_header(lines)
    if not i then
        return nil
    end
    ---@cast line string
    local to = (direction == "LR" or direction == "RL") and "TD" or "LR"
    lines[i] = (line:gsub("^(%s*%a+%s+)%a%a", "%1" .. to, 1))
    return table.concat(lines, "\n"), to
end

---@class MCPHub.MermaidJob
---@field source string
---@field options table
---@field transposed boolean
---@field direction string?
---@field spacing integer

--- Every variant to render, in order of preference: the source as written in
--- each spacing, then a flowchart drawn across its axis in each spacing.
---@param source string
---@param opts { ascii?: boolean, markers?: boolean, layers?: boolean }
---@return MCPHub.MermaidJob[]
function M.jobs(source, opts)
    local sources = { { source = source, transposed = false, direction = M.direction(source) } }
    local transposed, to = M.transposed(source)
    if transposed then
        sources[2] = { source = transposed, transposed = true, direction = to }
    end
    local markers = opts.markers == true
    local style = {
        useAscii = opts.ascii == true,
        sourceMarks = markers,
        mergeMarks = markers,
        borderArrowheads = markers,
        elkLayers = opts.layers == true,
    }
    local jobs = {}
    for _, s in ipairs(sources) do
        for i, spacing in ipairs(M.SPACINGS) do
            jobs[#jobs + 1] = {
                source = s.source,
                options = vim.tbl_extend("force", spacing, style),
                transposed = s.transposed,
                direction = s.direction,
                spacing = i,
            }
        end
    end
    return jobs
end

--- The library pads every line to its canvas, so trailing blanks are dropped.
---@param lines string[]
---@return string[]
local function trim(lines)
    local out = {}
    for _, line in ipairs(lines) do
        out[#out + 1] = (line:gsub("%s+$", ""))
    end
    while out[#out] == "" do
        out[#out] = nil
    end
    while out[1] == "" do
        table.remove(out, 1)
    end
    return out
end

--- The drawing from `render.mjs`'s output, or why there is none.
---@param jobs MCPHub.MermaidJob[]
---@param out vim.SystemCompleted
---@param kind string
---@return MCPHub.MermaidDrawing?
---@return string? err
function M.collect(jobs, out, kind)
    if out.code ~= 0 then
        local stderr = vim.trim(out.stderr or "")
        return nil,
            ("node exited with code %d%s"):format(out.code, stderr ~= "" and (": " .. stderr:sub(1, 2000)) or "")
    end
    local ok, decoded = pcall(vim.json.decode, out.stdout or "")
    if not (ok and type(decoded) == "table" and type(decoded.results) == "table") then
        return nil, "render.mjs printed no results: " .. vim.trim(out.stdout or ""):sub(1, 500)
    end
    local variants, first_error = {}, nil
    for i, job in ipairs(jobs) do
        local result = decoded.results[i] or {}
        local lines = type(result.lines) == "table" and trim(result.lines) or nil
        if lines and #lines > 0 then
            local width = 0
            for _, line in ipairs(lines) do
                width = math.max(width, vim.fn.strdisplaywidth(line))
            end
            variants[#variants + 1] = {
                lines = lines,
                width = width,
                transposed = job.transposed,
                direction = job.direction,
                spacing = job.spacing,
            }
        elseif not first_error then
            first_error = lines and "the diagram draws nothing" or tostring(result.error or "no result")
        end
    end
    if #variants == 0 then
        return nil, first_error
    end
    -- The first job is always the source as written
    return { kind = kind, direction = jobs[1] and jobs[1].direction, variants = variants }
end

--- Render every variant of `source`; `callback` runs on the main loop.
---@param runtime { node: string, module: string }
---@param source string
---@param opts { ascii?: boolean, markers?: boolean, layers?: boolean }
---@param callback fun(drawing: MCPHub.MermaidDrawing?, err: string?)
function M.render(runtime, source, opts, callback)
    local jobs = M.jobs(source, opts)
    local payload = { module = runtime.module, jobs = {} }
    for i, job in ipairs(jobs) do
        payload.jobs[i] = { source = job.source, options = job.options }
    end
    local kind = M.kind(source)
    local ok, err = pcall(
        vim.system,
        { runtime.node, M.SCRIPT },
        { stdin = vim.json.encode(payload), text = true, timeout = M.TIMEOUT_MS },
        vim.schedule_wrap(function(out)
            callback(M.collect(jobs, out, kind))
        end)
    )
    if not ok then
        callback(nil, ("cannot run %s: %s"):format(runtime.node, err))
    end
end

--- The variant to show in `width` columns and `rows` lines: the first that fits
--- both; else the shortest that fits the width, whose bottom is then cut off;
--- else the narrowest, which then overflows the width, and maybe the rows too.
---@param drawing MCPHub.MermaidDrawing
---@param width integer
---@param rows? integer nil: as many as the drawing takes
---@return integer index
---@return boolean wide The variant is wider than `width`
---@return boolean tall The variant is taller than `rows`
function M.pick(drawing, width, rows)
    rows = rows or math.huge
    local variants = drawing.variants
    local shortest, narrowest
    for i, variant in ipairs(variants) do
        if variant.width <= width then
            if #variant.lines <= rows then
                return i, false, false
            end
            if not shortest or #variant.lines < #variants[shortest].lines then
                shortest = i
            end
        end
        if not narrowest or variant.width < variants[narrowest].width then
            narrowest = i
        end
    end
    if shortest then
        return shortest, false, true
    end
    return narrowest, true, #variants[narrowest].lines > rows
end

return M
