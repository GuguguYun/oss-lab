-- avante.nvim streaming cost vs. conversation length, against a local fake
-- OpenAI-compatible server (fixed reply, no key). Run:
--   AVANTE_DIR=... DEPS_PATH=... PERF_OUT=out.json PERF_TURNS=40 nvim --headless -u perf_init.lua
-- Every turn streams the same reply; we record, per turn: time spent in
-- Sidebar:update_content / get_history_lines / Utils.update_buffer_lines,
-- Neovim CPU time, and how late a 5 ms timer fires (what a keypress would wait).
local uv = vim.uv or vim.loop
local AV = assert(os.getenv("AVANTE_DIR"))
local DEPS = assert(os.getenv("DEPS_PATH"))
local OUT = assert(os.getenv("PERF_OUT"))
local TURNS = tonumber(os.getenv("PERF_TURNS") or "40")
local PORT = os.getenv("FAKE_PORT") or "18080"

vim.opt.rtp:prepend(AV)
local deps = DEPS .. "/share/lua/5.1/"
package.path = deps .. "?.lua;" .. deps .. "?/init.lua;" .. package.path
package.cpath = DEPS .. "/lib/lua/5.1/?.so;" .. package.cpath
vim.o.swapfile = false
vim.o.columns = tonumber(os.getenv("PERF_COLUMNS") or "200")
vim.o.lines = tonumber(os.getenv("PERF_LINES") or "60")
vim.cmd("runtime plugin/avante.lua")

local log = {}
local function note(s) table.insert(log, s); io.stderr:write(s .. "\n") end

local ok_setup, err_setup = pcall(function()
  require("avante").setup({
    provider = "fake",
    providers = {
      fake = {
        __inherited_from = "openai",
        endpoint = "http://127.0.0.1:" .. PORT .. "/v1",
        model = "fake-model",
        api_key_name = "FAKE_API_KEY",
        use_response_api = false,
        support_previous_response_id = false,
      },
    },
    behaviour = { auto_suggestions = false },
  })
end)
if not ok_setup then note("setup failed: " .. tostring(err_setup)) end

local stats = {}
local function wrap(tbl, name, key)
  local orig = tbl[name]
  assert(type(orig) == "function", key .. " not found")
  tbl[name] = function(...)
    local t = uv.hrtime()
    local r = { orig(...) }
    local dt = (uv.hrtime() - t) / 1e6
    local s = stats[key] or { n = 0, total = 0, max = 0 }
    s.n = s.n + 1
    s.total = s.total + dt
    if dt > s.max then s.max = dt end
    stats[key] = s
    return unpack(r)
  end
end
-- count treesitter fold evaluations (the result window uses foldexpr=v:lua.vim.treesitter.foldexpr())
do
  local orig = vim.treesitter.foldexpr
  vim.treesitter.foldexpr = function(...)
    local t = uv.hrtime()
    local r = orig(...)
    local st = stats.foldexpr or { n = 0, total = 0, max = 0 }
    st.n = st.n + 1
    st.total = st.total + (uv.hrtime() - t) / 1e6
    stats.foldexpr = st
    return r
  end
end
if os.getenv("PERF_NOFOLD") == "1" then
  vim.api.nvim_create_autocmd("FileType", {
    pattern = "Avante",
    callback = function() vim.schedule(function() vim.wo.foldmethod = "manual" end) end,
  })
end
local Sidebar = require("avante.sidebar")
wrap(Sidebar, "update_content", "update_content")
wrap(Sidebar, "get_history_lines", "get_history_lines")
wrap(require("avante.utils"), "update_buffer_lines", "update_buffer_lines")
wrap(require("avante.history.storage"), "write", "history_write")
wrap(Sidebar, "add_history_messages", "add_history_messages")
wrap(Sidebar, "render_state", "render_state")
wrap(Sidebar, "render_tool_use_control_buttons", "render_tool_use_control_buttons")
wrap(require("avante.history"), "get_history_messages", "get_history_messages")

-- loop-lateness probe
local lates = {}
local probe = uv.new_timer()
local last = uv.hrtime()
probe:start(5, 5, function()
  local now = uv.hrtime()
  local late = (now - last) / 1e6 - 5
  if late < 0 then late = 0 end
  table.insert(lates, late)
  last = now
end)

local function cpu_ms()
  local r = uv.getrusage()
  return (r.utime.sec + r.stime.sec) * 1000 + (r.utime.usec + r.stime.usec) / 1000
end

local function pct(xs, p)
  if #xs == 0 then return 0 end
  local c = vim.deepcopy(xs)
  table.sort(c)
  return c[math.max(1, math.ceil(#c * p))]
end

local results = { turns = {}, log = log }

local function run()
  local proj = vim.fn.tempname()
  vim.fn.mkdir(proj, "p")
  vim.fn.chdir(proj)
  local f = proj .. "/main.py"
  vim.fn.writefile({ "def main():", "    print('hello')", "", "main()" }, f)
  vim.cmd("edit " .. f)
  local sidebar
  for turn = 1, TURNS do
    stats = {}
    lates = {}
    local c0 = cpu_ms()
    local t0 = uv.hrtime()
    local prof_turn = tonumber(os.getenv("PERF_PROFILE_TURN") or "-1")
    local prof_file = OUT .. ".profile.txt"
    if turn == prof_turn then require("jit.p").start(os.getenv("PERF_PROFILE_MODE") or "Fi1", prof_file) end
    local q = "question " .. turn .. ": explain this code"
    if turn == 1 then
      require("avante.api").ask({ question = q, without_selection = true })
      sidebar = require("avante").get()
    else
      vim.api.nvim_exec_autocmds("User", { pattern = "AvanteInputSubmitted", data = { request = q } })
    end
    local started = vim.wait(10000, function() return sidebar and sidebar.is_generating end, 2)
    local done = vim.wait(120000, function() return sidebar and not sidebar.is_generating end, 5)
    -- let throttled/deferred renders settle
    vim.wait(300, function() return false end, 10)
    if turn == prof_turn then require("jit.p").stop() end
    local wall = (uv.hrtime() - t0) / 1e6
    local cpu = cpu_ms() - c0
    local lines = (sidebar and sidebar.containers and sidebar.containers.result
      and vim.api.nvim_buf_is_valid(sidebar.containers.result.bufnr))
      and vim.api.nvim_buf_line_count(sidebar.containers.result.bufnr) or -1
    local row = {
      turn = turn, started = started, done = done, wall_ms = wall, cpu_ms = cpu, result_lines = lines,
      late_max = pct(lates, 1.0), late_p99 = pct(lates, 0.99), late_p90 = pct(lates, 0.9),
      late_total = 0, stats = stats,
    }
    for _, l in ipairs(lates) do row.late_total = row.late_total + l end
    table.insert(results.turns, row)
    note(string.format("turn %d lines=%d wall=%.0f cpu=%.0f upd n=%d tot=%.0f max=%.1f late_max=%.1f",
      turn, lines, wall, cpu, (stats.update_content or {}).n or 0, (stats.update_content or {}).total or 0,
      (stats.update_content or {}).max or 0, row.late_max))
    if not done then note("turn did not finish"); break end
  end
  -- idle: nothing streams; does anything keep running?
  local idle_ms = tonumber(os.getenv("PERF_IDLE_MS") or "10000")
  stats = {}
  lates = {}
  local c0 = cpu_ms()
  vim.wait(idle_ms, function() return false end, 50)
  results.idle = { ms = idle_ms, cpu_ms = cpu_ms() - c0, stats = stats, late_max = pct(lates, 1.0) }
  note(string.format("idle %d ms: cpu=%.0f render_state n=%d", idle_ms, results.idle.cpu_ms, (stats.render_state or {}).n or 0))
end

vim.api.nvim_create_autocmd("VimEnter", {
  once = true,
  callback = function()
    vim.schedule(function()
      local ok, err = pcall(run)
      if not ok then note("run failed: " .. tostring(err)) end
      local fh = io.open(OUT, "w")
      fh:write(vim.json.encode(results))
      fh:close()
      vim.cmd("qa!")
    end)
  end,
})
