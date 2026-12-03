-- Local reproducible performance benchmark harness for qaero.nvim.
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
  local idx = math.ceil((p / 100) * #sorted)
  if idx < 1 then
    idx = 1
  end
  if idx > #sorted then
    idx = #sorted
  end
  return sorted[idx]
end

local v = vim.version()
io.write(string.format("qaero.nvim Benchmark (Neovim %d.%d.%d, %s)\n", v.major, v.minor, v.patch, vim.uv.os_uname().machine))
io.write(string.rep("-", 64) .. "\n")

-- 1. Lazy startup (plugin/qaero.lua)
local t0 = vim.uv.hrtime()
vim.cmd("runtime plugin/qaero.lua")
local startup_ms = hr_ms(vim.uv.hrtime() - t0)
io.write(string.format("Lazy plugin startup (plugin/qaero.lua): %.3f ms (engine started: false)\n", startup_ms))

-- 2. Rendering a batch of 100 modest-width rows (target p95 < 50 ms)
local renderer = require("qaero.results.renderer")
local cols = {
  { name = "id", data_type = "int8", kind = "integer" },
  { name = "sku", data_type = "text", kind = "string" },
  { name = "name", data_type = "text", kind = "string" },
  { name = "price", data_type = "numeric", kind = "decimal" },
  { name = "active", data_type = "bool", kind = "boolean" },
  { name = "updated_at", data_type = "timestamptz", kind = "timestamp" },
}
local rows = {}
for i = 1, 100 do
  rows[i] = {
    { text = tostring(i), kind = "integer" },
    { text = string.format("SKU-%05d", i), kind = "string" },
    { text = string.format("Ergonomic Mechanical Keyboard #%d", i), kind = "string" },
    { text = string.format("%d.99", 100 + (i % 500)), kind = "decimal" },
    { text = (i % 2 == 0) and "true" or "false", kind = "boolean" },
    { text = "2026-05-01T12:30:00Z", kind = "timestamp" },
  }
end

local samples = {}
for _ = 1, 40 do
  local s = vim.uv.hrtime()
  renderer.render_table(cols, rows, { max_cell_width = 48, show_types = true, null_display = "NULL" })
  samples[#samples + 1] = hr_ms(vim.uv.hrtime() - s)
end
table.sort(samples)
io.write(
  string.format(
    "Render 100 rows x 6 cols (40 runs):     p50=%.2f ms, p95=%.2f ms, max=%.2f ms (target p95 < 50 ms)\n",
    percentile(samples, 50),
    percentile(samples, 95),
    samples[#samples]
  )
)

-- 3. Warm RPC engine.ping latency
local rpc = require("qaero.rpc.client")
local err = rpc.request_sync("engine.ping", {}, 5000)
if not err then
  local rpc_samples = {}
  for _ = 1, 30 do
    local s = vim.uv.hrtime()
    rpc.request_sync("engine.ping", {}, 5000)
    rpc_samples[#rpc_samples + 1] = hr_ms(vim.uv.hrtime() - s)
  end
  table.sort(rpc_samples)
  io.write(
    string.format(
      "Warm JSON-RPC roundtrip (30 runs):      p50=%.2f ms, p95=%.2f ms, max=%.2f ms\n",
      percentile(rpc_samples, 50),
      percentile(rpc_samples, 95),
      rpc_samples[#rpc_samples]
    )
  )

  -- 4. Optional cached metadata.list latency if QAERO_TEST_PG_URL is provided
  local pg_url = vim.env.QAERO_TEST_PG_URL
  if pg_url and pg_url ~= "" then
    local oerr, ores = rpc.request_sync("connection.open", {
      profile = {
        name = "bench",
        driver = "postgres",
        url = { env = "QAERO_TEST_PG_URL" },
      },
    }, 8000)
    if not oerr and ores and ores.connection_id then
      -- Warm cache
      rpc.request_sync("metadata.list", { connection_id = ores.connection_id, kind = "schemas" }, 5000)
      local meta_samples = {}
      for _ = 1, 30 do
        local s = vim.uv.hrtime()
        rpc.request_sync("metadata.list", { connection_id = ores.connection_id, kind = "schemas" }, 5000)
        meta_samples[#meta_samples + 1] = hr_ms(vim.uv.hrtime() - s)
      end
      table.sort(meta_samples)
      io.write(
        string.format(
          "Warm cached explorer metadata (30 runs):p50=%.2f ms, p95=%.2f ms, max=%.2f ms (target p95 < 100 ms)\n",
          percentile(meta_samples, 50),
          percentile(meta_samples, 95),
          meta_samples[#meta_samples]
        )
      )
    end
  end

  rpc.shutdown(true)
end

vim.cmd("qall!")
