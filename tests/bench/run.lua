-- Local reproducible performance benchmark harness for qaero.nvim.
-- Measures startup, grid rendering (100 / 1,000 / 10,000 / wide / unicode / JSON),
-- Studio open/hide, layout switching, cursor movement, workspace restoration,
-- live SQLite metadata & streaming, and Lua heap memory.
-- Run with: nvim --headless -u NONE -l tests/bench/run.lua

local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)

local function hr_ms(ns)
  return ns / 1e6
end

local function percentile(sorted, p)
  if #sorted == 0 then
    return 0
  end
  local idx = math.max(1, math.min(#sorted, math.ceil((p / 100) * #sorted)))
  return sorted[idx]
end

local function bench(name, runs, fn)
  collectgarbage("collect")
  local samples = {}
  for _ = 1, runs do
    local s = vim.uv.hrtime()
    fn()
    samples[#samples + 1] = hr_ms(vim.uv.hrtime() - s)
  end
  table.sort(samples)
  io.write(
    string.format(
      "%-42s p50=%7.2f ms  p95=%7.2f ms  max=%7.2f ms\n",
      name,
      percentile(samples, 50),
      percentile(samples, 95),
      samples[#samples]
    )
  )
end

local v = vim.version()
io.write(string.format("qaero.nvim Benchmark (Neovim %d.%d.%d, %s)\n", v.major, v.minor, v.patch, vim.uv.os_uname().machine))
io.write(string.rep("=", 86) .. "\n")

-- 1. Lazy startup (plugin/qaero.lua)
local t0 = vim.uv.hrtime()
vim.cmd("runtime plugin/qaero.lua")
local startup_ms = hr_ms(vim.uv.hrtime() - t0)
local engine_loaded = package.loaded["qaero.rpc.client"] ~= nil
io.write(
  string.format(
    "%-42s %.3f ms (engine_loaded=%s, lua_mem=%.1f KB)\n",
    "Lazy plugin startup (plugin/qaero.lua)",
    startup_ms,
    tostring(engine_loaded),
    collectgarbage("count")
  )
)

-- 2. Dataset generator & pure renderer benchmarks
local renderer = require("qaero.results.renderer")

local function make_dataset(nrows, ncols, mode)
  local cols = {}
  for c = 1, ncols do
    if mode == "json" and c == ncols then
      cols[c] = { name = "payload", data_type = "jsonb", kind = "json" }
    elseif c == 1 then
      cols[c] = { name = "id", data_type = "int8", kind = "integer" }
    elseif c % 4 == 2 then
      cols[c] = { name = "col_str_" .. c, data_type = "text", kind = "string" }
    elseif c % 4 == 3 then
      cols[c] = { name = "col_num_" .. c, data_type = "numeric", kind = "decimal" }
    else
      cols[c] = { name = "col_ts_" .. c, data_type = "timestamptz", kind = "timestamp" }
    end
  end
  local rows = {}
  for r = 1, nrows do
    local row = {}
    for c = 1, ncols do
      if c == 1 then
        row[c] = { text = tostring(r), number = r, kind = "integer" }
      elseif mode == "json" and c == ncols then
        row[c] = { text = string.format('{"order":{"id":%d,"tags":["vip","rush"],"meta":{"region":"US-East","score":99.5}}}', r), kind = "json" }
      elseif mode == "long" and c == 2 then
        row[c] = { text = string.format("🚀 Row #%d — %s こんにちは世界", r, string.rep("long_description_segment_", 8)), kind = "string" }
      elseif r % 7 == 0 and c == 2 then
        row[c] = { is_null = true, kind = "null" }
      elseif c % 4 == 2 then
        row[c] = { text = string.format("Customer Order Item #%d", r), kind = "string" }
      elseif c % 4 == 3 then
        row[c] = { text = string.format("%d.95", 100 + (r % 900)), number = 100 + (r % 900) + 0.95, kind = "decimal" }
      else
        row[c] = { text = "2026-12-03T14:22:10Z", kind = "timestamp" }
      end
    end
    rows[r] = row
  end
  return cols, rows
end

local c100, r100 = make_dataset(100, 6, "std")
local c1k, r1k = make_dataset(1000, 6, "std")
local c10k, r10k = make_dataset(10000, 6, "std")
local cwide, rwide = make_dataset(200, 25, "std")
local clong, rlong = make_dataset(200, 6, "long")
local cjson, rjson = make_dataset(200, 6, "json")

bench("Render 100 rows x 6 cols (lazy_hl)", 25, function()
  renderer.render_table(c100, r100, { max_cell_width = 48, lazy_highlights = true, body_only = true })
end)
bench("Render 1,000 rows x 6 cols (lazy_hl)", 10, function()
  renderer.render_table(c1k, r1k, { max_cell_width = 48, lazy_highlights = true, body_only = true })
end)
bench("Render 10,000 rows x 6 cols (lazy_hl)", 5, function()
  renderer.render_table(c10k, r10k, { max_cell_width = 48, lazy_highlights = true, body_only = true })
end)
bench("Render 200 rows x 25 cols (wide)", 10, function()
  renderer.render_table(cwide, rwide, { max_cell_width = 36, lazy_highlights = true, body_only = true })
end)
bench("Render 200 rows x 6 cols (long+unicode)", 10, function()
  renderer.render_table(clong, rlong, { max_cell_width = 48, lazy_highlights = true, body_only = true })
end)
bench("Render 200 rows x 6 cols (nested JSON)", 10, function()
  renderer.render_table(cjson, rjson, { max_cell_width = 48, lazy_highlights = true, body_only = true })
end)

-- 3. Studio lifecycle, layout switching, results buffer render & cursor movement
local config = require("qaero.config")
local workspace = require("qaero.ui.workspace")
local layout = require("qaero.ui.layout")
local tabs = require("qaero.editor.tabs")
local results = require("qaero.results")

local tmp_data = vim.fn.tempname()
vim.fn.mkdir(tmp_data, "p")
config.options.engine.data_dir = tmp_data
tabs._reset_for_test()

for i = 1, 5 do
  tabs.new_tab({ title = "Tab " .. i, sql = string.format("SELECT * FROM orders WHERE id > %d;\n", i * 10) })
end
tabs.save_session()

bench("Workspace restore (5 persisted tabs)", 10, function()
  tabs._reset_for_test()
  tabs.ensure_loaded()
end)

bench("Studio open + hide cycle", 10, function()
  workspace.open()
  workspace.hide()
end)

workspace.open()
local layout_cycle = { "editor", "data", "side_by_side", "studio" }
local li = 0
bench("Studio layout switch cycle", 16, function()
  li = (li % #layout_cycle) + 1
  workspace.set_layout(layout_cycle[li])
end)
bench("Studio maximize/restore switch", 15, function()
  workspace.toggle_maximize()
end)

results._set_test_state({
  profile_name = "bench",
  database = "playground.db",
  result_sets = { { statement_index = 0, columns = c1k, rows = r1k, elapsed_ms = 5 } },
})
bench("Results buffer render (1,000 rows)", 8, function()
  results.render()
end)

local bw = layout.get_win("results_body")
if bw and vim.api.nvim_win_is_valid(bw) then
  vim.api.nvim_set_current_win(bw)
  local line_idx = 1
  bench("Cursor move in 1,000-row results", 50, function()
    line_idx = (line_idx % 900) + 1
    vim.api.nvim_win_set_cursor(bw, { line_idx, 10 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = results.get_buf() })
  end)
end

results._set_test_state({
  profile_name = "bench",
  database = "playground.db",
  result_sets = { { statement_index = 0, columns = c10k, rows = r10k, elapsed_ms = 25 } },
})
bench("Results buffer render (10,000 rows)", 5, function()
  results.render()
end)

workspace.hide()

-- 4. Warm RPC & SQLite engine benchmarks
local rpc = require("qaero.rpc.client")
local err = rpc.request_sync("engine.ping", {}, 5000)
if not err then
  bench("Warm JSON-RPC roundtrip (engine.ping)", 30, function()
    rpc.request_sync("engine.ping", {}, 5000)
  end)

  local tmp_db = tmp_data .. "/bench.sqlite"
  local oerr, ores = rpc.request_sync("connection.open", {
    profile = { name = "bench_sq", driver = "sqlite", path = tmp_db, history = false },
  }, 5000)
  if not oerr and ores and ores.connection_id then
    local cid = ores.connection_id
    local _, sres = rpc.request_sync("query.start", {
      connection_id = cid,
      sql = "CREATE TABLE bench_orders (id INTEGER PRIMARY KEY, customer TEXT, total REAL); INSERT INTO bench_orders VALUES (1, 'Ada', 99.5);",
      split_statements = true,
      record_history = false,
    }, 5000)
    if sres and sres.query_id then
      rpc.request_sync("query.next", { query_id = sres.query_id, batch_size = 10 }, 5000)
      rpc.request_sync("query.next", { query_id = sres.query_id, batch_size = 10, advance = true }, 5000)
      rpc.request_sync("query.close", { query_id = sres.query_id }, 5000)
    end

    bench("SQLite metadata.list tables (cold/refresh)", 10, function()
      rpc.request_sync("metadata.list", { connection_id = cid, kind = "tables", schema = "main", force_refresh = true }, 5000)
    end)
    bench("SQLite metadata.list tables (cached)", 30, function()
      rpc.request_sync("metadata.list", { connection_id = cid, kind = "tables", schema = "main", force_refresh = false }, 5000)
    end)
    bench("SQLite query.start+next (1,000 rows)", 10, function()
      local _, sr = rpc.request_sync("query.start", {
        connection_id = cid,
        sql = "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt WHERE x < 1000) SELECT x, 'item_' || x AS name, x * 1.5 AS amt FROM cnt;",
        batch_size = 1000,
        max_rows = 1000,
        record_history = false,
      }, 5000)
      if sr and sr.query_id then
        rpc.request_sync("query.next", { query_id = sr.query_id, batch_size = 1000 }, 5000)
        rpc.request_sync("query.close", { query_id = sr.query_id }, 5000)
      end
    end)
  end
  rpc.shutdown(true)
end

collectgarbage("collect")
io.write(string.format("%-42s %.1f KB\n", "Final Lua heap memory", collectgarbage("count")))
vim.cmd("qall!")
