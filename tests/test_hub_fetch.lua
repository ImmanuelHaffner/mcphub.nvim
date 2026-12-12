-- Tests for `hub_fetch.mjs`, which mcp-hub loads to renew a remote server's `${cmd: …}` headers on a 401, and for
-- the NODE_OPTIONS flag that loads it.
--
-- Run with `make test`, or just this file with `make test_file FILE=tests/test_hub_fetch.lua`.
local new_set = MiniTest.new_set
local eq = MiniTest.expect.equality

local MCPHub = require("mcphub.hub")

local ROOT = vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")))
local SCENARIO = vim.fs.joinpath(ROOT, "tests", "hub_fetch", "scenario.mjs")

local T = new_set()

T["flag"] = new_set()

T["flag"]["loads hub_fetch.mjs from the plugin"] = function()
    local flag = MCPHub._with_hub_fetch(nil)
    eq(flag, "--import=" .. vim.uri_from_fname(vim.fs.joinpath(ROOT, "lua", "mcphub", "hub_fetch.mjs")))
    eq(vim.uv.fs_stat(vim.uri_to_fname(flag:sub(#"--import=" + 1))) ~= nil, true)
    eq(MCPHub._with_hub_fetch(""), flag)
end

T["flag"]["keeps the options the hub inherits, and adds itself once"] = function()
    local flag = MCPHub._with_hub_fetch(nil)
    eq(MCPHub._with_hub_fetch("--max-old-space-size=4096"), "--max-old-space-size=4096 " .. flag)
    eq(MCPHub._with_hub_fetch("--max-old-space-size=4096 " .. flag), "--max-old-space-size=4096 " .. flag)
end

--- Runs the scenario as mcp-hub runs: hub_fetch.mjs loaded through NODE_OPTIONS, its config named by `--config`.
--- @return table result, string stderr
local function run_scenario()
    if vim.fn.executable("node") == 0 then
        MiniTest.skip("node is not on PATH")
    end
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local config = vim.fs.joinpath(dir, "servers.json")
    local env = vim.fn.environ()
    env.NODE_OPTIONS = MCPHub._with_hub_fetch(nil)
    local done = vim.system({ "node", SCENARIO, "--config", config, dir }, { env = env, clear_env = true }):wait(30000)
    vim.fn.delete(dir, "rf")
    eq(done.code, 0, done.stderr)
    return vim.json.decode(done.stdout), done.stderr
end

T["renewal"] = new_set()

T["renewal"]["retries a refused request once with headers resolved anew"] = function()
    local out = run_scenario()
    eq(out.first, { status = 200, body = '{"n":1}', sent = { "Bearer t0", "Bearer t1" } })
    eq(out.runs_first, 1)
    eq(out.static, "kept")
end

T["renewal"]["sends later requests with the renewed headers, without running the command"] = function()
    local out = run_scenario()
    eq(out.second, { status = 200, body = '{"n":1}', sent = { "Bearer t1" } })
    eq(out.runs_second, 1)
end

T["renewal"]["renews again once the renewed token is refused"] = function()
    local out = run_scenario()
    eq(out.rotated, { status = 200, body = '{"n":1}', sent = { "Bearer t1", "Bearer t2" } })
    eq(out.runs_rotated, 2)
end

T["renewal"]["shares one renewal among concurrent refusals"] = function()
    local out = run_scenario()
    eq(out.concurrent, { 200, 200, 200 })
    eq(out.runs_concurrent, 3)
end

T["renewal"]["leaves static headers, unknown URLs and failing commands at their 401"] = function()
    local out, stderr = run_scenario()
    eq(out.fixed, 401)
    eq(out.elsewhere, 401)
    eq(out.failing, 401)
    eq(out.runs_last, 3)
    eq(stderr:find("hub_fetch: renewing the headers of failing failed", 1, true) ~= nil, true)
end

T["renewal"]["keeps itself out of the commands it runs"] = function()
    local out = run_scenario()
    eq(out.node_options, vim.NIL)
end

return T
