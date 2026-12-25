-- avante.nvim A/B driver: streaming cost vs. conversation length against a local fake
-- OpenAI-compatible server (fixed reply, no key, no cost). Same scenario as perf_init.lua,
-- plus what the render / spinner-timer changes need:
--   * messages rendered from scratch (Sidebar:_get_message_lines calls) per turn
--   * extmarks left in the result highlight namespace (total and zero-width)
--   * spinner frames (render_state) per turn and while idle
--   * PERF_CHECK=1: after every Utils.update_buffer_lines, check that the buffer holds exactly
--     what a full rewrite of the same lines gives (text, and visible highlights of plain lines),
--     and keep a normalized copy of the result buffer after every turn
--   * PERF_SHOW_LOGO=1: open the sidebar with the logo (skip_line_count > 0)
-- Run: AVANTE_DIR=... DEPS_PATH=... PERF_OUT=out.json PERF_TURNS=20 nvim --headless -u ab_init.lua
local uv = vim.uv or vim.loop
local AV = assert(os.getenv("AVANTE_DIR"))
local DEPS = assert(os.getenv("DEPS_PATH"))
local OUT = assert(os.getenv("PERF_OUT"))
local TURNS = tonumber(os.getenv("PERF_TURNS") or "20")
local PORT = os.getenv("FAKE_PORT") or "18080"
local CHECK = os.getenv("PERF_CHECK") == "1"
local SHOW_LOGO = os.getenv("PERF_SHOW_LOGO") == "1"

vim.opt.rtp:prepend(AV)
local deps = DEPS .. "/share/lua/5.1/"
package.path = deps .. "?.lua;" .. deps .. "?/init.lua;" .. package.path
package.cpath = DEPS .. "/lib/lua/5.1/?.so;" .. package.cpath
vim.o.swapfile = false
vim.o.columns = tonumber(os.getenv("PERF_COLUMNS") or "200")
vim.o.lines = tonumber(os.getenv("PERF_LINES") or "60")
vim.cmd("runtime plugin/avante.lua")

local log = {}
local function note(s)
  table.insert(log, s)
  io.stderr:write(s .. "\n")
end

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
local function add(key, dt)
  local s = stats[key] or { n = 0, total = 0, max = 0 }
  s.n = s.n + 1
  s.total = s.total + dt
  if dt > s.max then s.max = dt end
  stats[key] = s
end
local function wrap(tbl, name, key)
  local orig = tbl[name]
  assert(type(orig) == "function", key .. " not found")
  tbl[name] = function(...)
    local t = uv.hrtime()
    local r = { orig(...) }
    add(key, (uv.hrtime() - t) / 1e6)
    return unpack(r)
  end
  return orig
end

local Sidebar = require("avante.sidebar")
local Utils = require("avante.utils")
local Line = require("avante.ui.line")
wrap(Sidebar, "update_content", "update_content")
wrap(Sidebar, "get_history_lines", "get_history_lines")
wrap(Sidebar, "_get_message_lines", "render_message")
wrap(Sidebar, "add_history_messages", "add_history_messages")
wrap(Sidebar, "render_state", "render_state")
wrap(Sidebar, "render_tool_use_control_buttons", "render_tool_use_control_buttons")
wrap(require("avante.history"), "get_history_messages", "get_history_messages")
wrap(require("avante.history.storage"), "write", "history_write")
local update_buffer_lines = wrap(Utils, "update_buffer_lines", "update_buffer_lines")

-- PERF_CHECK: compare the buffer with what a full rewrite of the same lines gives.
local check = { calls = 0, text_mismatch = 0, hl_mismatch = 0, examples = {} }
local scratch_ns = vim.api.nvim_create_namespace("ab_check_scratch")
local scratch_buf
-- A mark whose end is not after its start draws nothing (empty or inverted range, see
-- nvim_buf_set_extmark docs).
local function drawn(m)
  local d = m[4]
  local er, ec = d.end_row or m[2], d.end_col or m[3]
  return er > m[2] or (er == m[2] and ec > m[3])
end
local function visible_marks(bufnr, ns, from_row, rows)
  local out = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, { from_row, 0 }, -1, { details = true })) do
    local d = m[4]
    if drawn(m) and rows[m[2]] then
      table.insert(out, string.format("%d:%d:%d:%d:%s", m[2], m[3], d.end_row or -1, d.end_col or -1, tostring(d.hl_group)))
    end
  end
  table.sort(out)
  return out
end
local function example(kind, detail)
  if #check.examples < 10 then table.insert(check.examples, kind .. ": " .. detail) end
end
if CHECK then
  Utils.update_buffer_lines = function(ns_id, bufnr, old_lines, new_lines, skip, ...)
    local t = uv.hrtime()
    update_buffer_lines(ns_id, bufnr, old_lines, new_lines, skip, ...)
    add("update_buffer_lines", (uv.hrtime() - t) / 1e6)
    check.calls = check.calls + 1
    skip = skip or 0
    local want = {}
    local plain_rows = {}
    local row = skip
    for _, line in ipairs(new_lines or {}) do
      local pieces = vim.split(tostring(line), "\n")
      if getmetatable(line) == Line and #pieces == 1 then plain_rows[row] = line end
      vim.list_extend(want, pieces)
      row = row + #pieces
    end
    local got = vim.api.nvim_buf_get_lines(bufnr, skip, -1, false)
    if not vim.deep_equal(want, got) then
      check.text_mismatch = check.text_mismatch + 1
      for i = 1, math.max(#want, #got) do
        if want[i] ~= got[i] then
          example("text", string.format("row %d want %q got %q (want %d rows, got %d)", skip + i - 1,
            tostring(want[i]), tostring(got[i]), #want, #got))
          break
        end
      end
    end
    -- expected highlights: the same plain lines highlighted in a scratch buffer
    if not scratch_buf then scratch_buf = vim.api.nvim_create_buf(false, true) end
    vim.api.nvim_buf_clear_namespace(scratch_buf, scratch_ns, 0, -1)
    local filler = {}
    for _ = 1, skip do table.insert(filler, "") end
    vim.api.nvim_buf_set_lines(scratch_buf, 0, -1, false, vim.list_extend(filler, want))
    for r, line in pairs(plain_rows) do line:set_highlights(scratch_ns, scratch_buf, r) end
    local want_marks = visible_marks(scratch_buf, scratch_ns, skip, plain_rows)
    local got_marks = visible_marks(bufnr, ns_id, skip, plain_rows)
    if not vim.deep_equal(want_marks, got_marks) then
      check.hl_mismatch = check.hl_mismatch + 1
      example("hl", string.format("want %d marks, got %d; first want %s got %s", #want_marks, #got_marks,
        tostring(want_marks[1]), tostring(got_marks[1])))
    end
  end
end

-- loop-lateness probe: how late a 5 ms timer fires = how long a keypress would wait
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

local function result_marks(bufnr)
  local ns = vim.api.nvim_get_namespaces()["AVANTE_RESULT_BUF_HL"]
  if not ns then return -1, -1 end
  local total, empty = 0, 0
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })) do
    total = total + 1
    if not drawn(m) then empty = empty + 1 end
  end
  return total, empty
end

local function normalized_text(bufnr)
  local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  text = text:gsub("%d%d%d%d%-%d%d%-%d%d[ T]%d%d:%d%d:%d%d", "<time>")
  return text
end

local results = { turns = {}, log = log, check = check }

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
    local q = "question " .. turn .. ": explain this code"
    if turn == 1 then
      require("avante.api").ask({ question = q, without_selection = true, show_logo = SHOW_LOGO })
      sidebar = require("avante").get()
    else
      vim.api.nvim_exec_autocmds("User", { pattern = "AvanteInputSubmitted", data = { request = q } })
    end
    local started = vim.wait(10000, function() return sidebar and sidebar.is_generating end, 2)
    local done = vim.wait(120000, function() return sidebar and not sidebar.is_generating end, 5)
    -- let throttled/deferred renders settle
    vim.wait(300, function() return false end, 10)
    local wall = (uv.hrtime() - t0) / 1e6
    local cpu = cpu_ms() - c0
    local bufnr = sidebar and sidebar.containers and sidebar.containers.result and sidebar.containers.result.bufnr
    local valid = bufnr and vim.api.nvim_buf_is_valid(bufnr)
    local lines = valid and vim.api.nvim_buf_line_count(bufnr) or -1
    local marks, empty_marks = -1, -1
    if valid then marks, empty_marks = result_marks(bufnr) end
    local row = {
      turn = turn, started = started, done = done, wall_ms = wall, cpu_ms = cpu, result_lines = lines,
      late_max = pct(lates, 1.0), late_p99 = pct(lates, 0.99), late_p90 = pct(lates, 0.9),
      late_total = 0, stats = stats, marks = marks, empty_marks = empty_marks,
      skip_line_count = sidebar and sidebar.skip_line_count or 0,
    }
    for _, l in ipairs(lates) do row.late_total = row.late_total + l end
    if CHECK and valid then row.text = normalized_text(bufnr) end
    table.insert(results.turns, row)
    note(string.format("turn %d lines=%d wall=%.0f cpu=%.0f upd n=%d tot=%.0f render_message n=%d marks=%d/%d late_max=%.1f",
      turn, lines, wall, cpu, (stats.update_content or {}).n or 0, (stats.update_content or {}).total or 0,
      (stats.render_message or {}).n or 0, marks, empty_marks, row.late_max))
    if not done then note("turn did not finish"); break end
  end
  -- idle: nothing streams; does anything keep running?
  local idle_ms = tonumber(os.getenv("PERF_IDLE_MS") or "10000")
  stats = {}
  lates = {}
  local c0 = cpu_ms()
  vim.wait(idle_ms, function() return false end, 50)
  results.idle = { ms = idle_ms, cpu_ms = cpu_ms() - c0, stats = stats, late_max = pct(lates, 1.0) }
  note(string.format("idle %d ms: cpu=%.0f render_state n=%d", idle_ms, results.idle.cpu_ms,
    (stats.render_state or {}).n or 0))
  if CHECK then
    note(string.format("check: %d updates, %d text mismatches, %d highlight mismatches", check.calls,
      check.text_mismatch, check.hl_mismatch))
  end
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
