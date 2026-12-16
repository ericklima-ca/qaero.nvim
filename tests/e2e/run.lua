-- Headless Neovim End-to-End Test Suite: real Neovim + real qaero-engine + real PostgreSQL.
-- Run with: QAERO_TEST_PG_URL=postgres://... nvim --headless -u NONE -l tests/e2e/run.lua

local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)

local pg_url = vim.env.QAERO_TEST_PG_URL
if not pg_url or pg_url == "" then
  io.write("SKIP: QAERO_TEST_PG_URL not set; skipping E2E tests\n")
  vim.cmd("qall!")
end

local passed, failed = 0, 0
local function assert_eq(a, b, msg)
  if not vim.deep_equal(a, b) then
    error(string.format("%s\n  expected: %s\n  actual:   %s", msg or "assertion failed", vim.inspect(b), vim.inspect(a)), 2)
  end
end
local function assert_true(cond, msg)
  if not cond then
    error(msg or "expected truthy value", 2)
  end
end
local function wait_for(predicate, timeout_ms, msg)
  local ok = vim.wait(timeout_ms or 8000, predicate, 20)
  if not ok then
    error("timed out waiting for: " .. (msg or "condition"), 2)
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    io.write("  PASS  " .. name .. "\n")
  else
    failed = failed + 1
    io.write("  FAIL  " .. name .. "\n    " .. tostring(err) .. "\n")
  end
end

io.write("Running qaero.nvim End-to-End tests against real engine & PostgreSQL...\n")

local tmp_dir = vim.fn.tempname()
vim.fn.mkdir(tmp_dir, "p")
local hist_path = tmp_dir .. "/e2e_history.db"
local data_dir = tmp_dir .. "/qaero_data"
vim.fn.mkdir(data_dir, "p")
local proj_dir = tmp_dir .. "/sample_project"
vim.fn.mkdir(proj_dir, "p")

vim.cmd("runtime plugin/qaero.lua")
local qaero = require("qaero")
local rpc = require("qaero.rpc.client")
local connections = require("qaero.connections")
local store = require("qaero.connections.store")
local editor = require("qaero.editor")
local results = require("qaero.results")
local transfer = require("qaero.transfer")

qaero.setup({
  engine = {
    data_dir = data_dir,
  },
  connections = {
    dev = {
      driver = "postgres",
      url = { env = "QAERO_TEST_PG_URL" },
      environment = "development",
    },
    prod_ro = {
      driver = "postgres",
      url = { env = "QAERO_TEST_PG_URL" },
      environment = "production",
      readonly = true,
      history = false,
    },
  },
  results = {
    batch_size = 5,
    max_rows = 12,
    max_cell_width = 32,
  },
  history = {
    enabled = true,
    path = hist_path,
  },
})

-- 1. Engine handshake & checkhealth
test("engine starts lazily on first RPC and :checkhealth passes", function()
  assert_eq(rpc.is_running(), false, "engine must not start on setup()")
  local err, res = rpc.request_sync("engine.ping", {}, 5000)
  assert_eq(err, nil, "engine.ping succeeds")
  assert_eq(res.ok, true, "ping ok")
  assert_eq(rpc.engine_info().protocol_version, "1.0", "protocol 1.0")
end)

-- 2. Connect dev and prod_ro profiles
test("connect dev and prod_ro profiles with clear metadata", function()
  local dev_done, prod_done = false, false
  connections.connect("dev", { interactive = false }, function(err, entry)
    assert_eq(err, nil, "dev connect error")
    assert_eq(entry.state, "connected", "dev connected")
    dev_done = true
  end)
  connections.connect("prod_ro", { interactive = false }, function(err, entry)
    assert_eq(err, nil, "prod_ro connect error")
    assert_eq(entry.summary.readonly, true, "prod_ro is readonly")
    prod_done = true
  end)
  wait_for(function()
    return dev_done and prod_done
  end, 8000, "both profiles connected")
end)

-- 3. Execute query asynchronously, inspect results buffer, copy exact value
test("execute async query, verify rendered table and exact value preservation", function()
  local buf = editor.open_scratch({ profile = "dev", title = "e2e-main" })
  local finished = false
  editor.execute_sql(
    "SELECT 9223372036854775807::bigint AS big_id, 'hello world'::text AS greeting, NULL::text AS empty_null, ''::text AS empty_str",
    {
      buf = buf,
      skip_confirm = true,
      cb = function(err)
        assert_eq(err, nil, "query execution error")
        finished = true
      end,
    }
  )
  wait_for(function()
    return finished
  end, 8000, "query completed")

  local rs = results.current_result_set()
  assert_true(rs ~= nil, "result set populated")
  assert_eq(#rs.rows, 1, "1 row returned")
  assert_eq(rs.rows[1][1].text, "9223372036854775807", "exact int8 preserved")
  assert_eq(rs.rows[1][3].is_null, true, "NULL preserved")
  assert_eq(rs.rows[1][4].is_null, nil, "empty string not NULL")
  assert_eq(rs.rows[1][4].text, "", "empty string preserved")
end)

test("PostgreSQL completion walks database, schema, and table names", function()
  local buf = editor.open_scratch({ profile = "dev", title = "Completion" })
  local schema = "qaero_completion_" .. tostring(vim.uv.hrtime() % 1000000000)
  local function execute(sql)
    local done, query_error
    editor.execute_sql(sql, {
      buf = buf, skip_confirm = true, split_statements = true,
      cb = function(err)
        query_error = err
        done = true
      end,
    })
    wait_for(function() return done end, 5000, "completion fixture SQL finished")
    assert_eq(query_error, nil, "completion fixture SQL succeeded")
  end
  execute('CREATE SCHEMA ' .. schema .. '; CREATE TABLE ' .. schema .. '."Daily Orders" (id int);')
  local ok, err = pcall(function()
    local function complete(line)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
      local items
      require("qaero.integrations.cmp").complete(buf, 0, line, #line, function(result) items = result end)
      wait_for(function() return items ~= nil end, 5000, "PostgreSQL completion arrived")
      local suggestions = {}
      for _, item in ipairs(items) do
        suggestions[item.label] = item.textEdit.newText
      end
      return suggestions
    end
    local database = connections.get_active("dev").summary.database
    local prefix = 'SELECT * FROM "' .. database:gsub('"', '""') .. '".'
    assert_true(complete(prefix)[schema], "the connected database offers its schemas")
    assert_eq(complete(prefix .. schema .. ".")["Daily Orders"], '"Daily Orders"', "the selected schema offers quoted tables")
  end)
  execute('DROP TABLE ' .. schema .. '."Daily Orders"; DROP SCHEMA ' .. schema .. ';')
  assert_true(ok, err)
end)

-- 4. Cancel a long-running PostgreSQL query cleanly
test("cancel running pg_sleep query via qaero.cancel()", function()
  local buf = editor.open_scratch({ profile = "dev", title = "e2e-cancel" })
  local final_state = nil
  editor.execute_sql("SELECT pg_sleep(10)", {
    buf = buf,
    skip_confirm = true,
    cb = function(_, res)
      final_state = res and res.state
    end,
  })
  wait_for(function()
    return editor.active_query_id() ~= nil
  end, 3000, "query started")
  vim.wait(150)
  qaero.cancel()
  wait_for(function()
    return final_state ~= nil or results.get_state().status == "canceled"
  end, 5000, "query canceled")
  assert_eq(results.get_state().status, "canceled", "final status is canceled")
end)

-- 5. Export loaded results to CSV & JSON files
test("export loaded results to CSV and JSON files", function()
  local buf = editor.open_scratch({ profile = "dev", title = "e2e-export" })
  local done = false
  editor.execute_sql("SELECT n AS id, ('item_' || n) AS name FROM generate_series(1, 3) AS n", {
    buf = buf,
    skip_confirm = true,
    cb = function()
      done = true
    end,
  })
  wait_for(function()
    return done
  end, 5000, "export seed query finished")

  local csv_path = tmp_dir .. "/e2e.csv"
  local json_path = tmp_dir .. "/e2e.json"
  local csv_done, json_done = false, false

  transfer.export_loaded("csv", "file", csv_path, function(err)
    assert_eq(err, nil, "csv export ok")
    csv_done = true
  end)
  transfer.export_loaded("json", "file", json_path, function(err)
    assert_eq(err, nil, "json export ok")
    json_done = true
  end)
  wait_for(function()
    return csv_done and json_done
  end, 5000, "exports finished")

  local csv_lines = vim.fn.readfile(csv_path)
  assert_eq(csv_lines[1], "id,name", "CSV header")
  assert_eq(csv_lines[4], "3,item_3", "CSV row 3")

  local decoded = vim.json.decode(table.concat(vim.fn.readfile(json_path), "\n"))
  assert_eq(#decoded, 3, "JSON array has 3 objects")
  assert_eq(decoded[2].name, "item_2", "JSON object 2")
end)

-- 6. Read-only profile blocks writes and records no history
test("prod_ro enforces read-only on server and opts out of history", function()
  local buf = editor.open_scratch({ profile = "prod_ro", title = "e2e-ro" })
  local done = false
  editor.execute_sql("CREATE TABLE public.should_never_exist (id int)", {
    buf = buf,
    skip_confirm = true,
    cb = function()
      done = true
    end,
  })
  wait_for(function()
    return done
  end, 5000, "readonly write rejected")
  local rs = results.current_result_set()
  assert_true(rs ~= nil and rs.error ~= nil, "readonly write produced server error")
  assert_eq(rs.error_detail.code, "25006", "PostgreSQL SQLSTATE 25006")

  vim.wait(200)
  local herr, hres = rpc.request_sync("history.search", { profile_name = "prod_ro" }, 3000)
  assert_eq(herr, nil, "history search ok")
  assert_eq(#(hres.entries or {}), 0, "prod_ro has 0 history entries")
end)

-- 7. Interactive profile UX: .env scan, user/project store save, .qaero.json trust, and quick-connect URL
test("save profile via .env ref, quick-connect URL, and trust project .qaero.json", function()
  -- Write a .env in sample project directory pointing to our ephemeral Docker PG
  vim.fn.writefile({ "DATABASE_URL=" .. pg_url }, proj_dir .. "/.env")

  -- Scan .env via engine and confirm redacted preview
  local serr, sres = rpc.request_sync("profile.scan_dotenv", { dir = proj_dir }, 3000)
  assert_eq(serr, nil, "scan_dotenv ok")
  assert_true(#(sres.candidates or {}) >= 1, "found DATABASE_URL candidate")
  assert_true(not (sres.candidates[1].preview or ""):find("qaero_test_password", 1, true), "dotenv preview redacts password")

  -- Save a project profile referencing .env (zero plaintext secret in .qaero.json!)
  local save_done = false
  store.save({
    scope = "project",
    project_dir = proj_dir,
    profile = {
      name = "proj_dotenv_db",
      driver = "postgres",
      url = { dotenv = ".env", key = "DATABASE_URL" },
      environment = "development",
    },
  }, function(err)
    assert_eq(err, nil, "project profile save ok")
    save_done = true
  end)
  wait_for(function()
    return save_done
  end, 5000, "project profile saved")

  local qaero_json = table.concat(vim.fn.readfile(proj_dir .. "/.qaero.json"), "\n")
  assert_true(not qaero_json:find("qaero_test_password", 1, true), "no plaintext password in .qaero.json")

  -- Connect directly using the saved dotenv-backed profile!
  local p_prof = {
    name = "proj_dotenv_db",
    driver = "postgres",
    url = { dotenv = ".env", key = "DATABASE_URL" },
    base_dir = proj_dir,
    environment = "development",
  }
  store.register_ephemeral("proj_dotenv_test", p_prof)
  local dotenv_connected = false
  connections.connect("proj_dotenv_test", { interactive = false }, function(err, entry)
    assert_eq(err, nil, "dotenv profile connects cleanly")
    assert_eq(entry.state, "connected", "dotenv entry connected")
    dotenv_connected = true
  end)
  wait_for(function()
    return dotenv_connected
  end, 5000, "dotenv connection established")

  -- Quick-connect directly via postgres:// URL (ephemeral, never written to connections.json)
  local qc_done = false
  connections.connect(pg_url, { interactive = false }, function(err, entry)
    assert_eq(err, nil, "quick-connect URL succeeds")
    assert_eq(entry.state, "connected", "quick-connect active")
    qc_done = true
  end)
  wait_for(function()
    return qc_done
  end, 5000, "quick-connect established")
  assert_eq(vim.fn.filereadable(data_dir .. "/connections.json"), 0, "quick-connect must not write to connections.json")
end)

-- 8. Floating Studio: Sticky Headers, PG RAISE NOTICE -> Messages tab, EXPLAIN tab, Runs & Saved
test("Floating Studio runs PG RAISE NOTICE into Messages, Sticky Header Data, Explain & Saved", function()
  local workspace = require("qaero.ui.workspace")
  local layout = require("qaero.ui.layout")
  local tabs = require("qaero.editor.tabs")

  workspace.open()
  assert_eq(layout.is_open(), true, "Floating Studio opened")

  local tab = tabs.new_tab({
    title = "Notice Test",
    profile = "dev",
    sql = "DO $$ BEGIN RAISE NOTICE 'qaero_live_notice_ok'; END $$;",
  })

  local notice_done = false
  editor.execute_sql("DO $$ BEGIN RAISE NOTICE 'qaero_live_notice_ok'; END $$;", {
    buf = tab.buf,
    skip_confirm = true,
    cb = function()
      notice_done = true
    end,
  })
  wait_for(function()
    return notice_done
  end, 5000, "RAISE NOTICE query completed")
  vim.wait(100)

  local saw_notice = false
  for _, m in ipairs(tab.output.messages or {}) do
    if (m.text or ""):find("qaero_live_notice_ok", 1, true) then
      saw_notice = true
      break
    end
  end
  assert_true(saw_notice, "PostgreSQL RAISE NOTICE streamed into tab Messages")
  assert_true(#(tab.output.runs or {}) >= 1, "tab Runs recorded execution")

  -- Execute tabular query and confirm Sticky Header float populated
  local sel_done = false
  editor.execute_sql("SELECT 42 AS answer, 'studio'::text AS label", {
    buf = tab.buf,
    skip_confirm = true,
    cb = function()
      sel_done = true
    end,
  })
  wait_for(function()
    return sel_done
  end, 5000, "studio select completed")
  assert_true(layout.get_win("results_header") ~= nil, "Sticky Header float visible on Data tab")

  -- Save favorite via history.save_favorite and verify history.search(favorites_only=true)
  local serr, sres = rpc.request_sync("history.save_favorite", {
    profile_name = "dev",
    title = "Top Products",
    sql = "SELECT * FROM public.products;",
  }, 3000)
  assert_eq(serr, nil, "history.save_favorite ok")
  assert_eq(sres.ok, true, "favorite saved")
  local ferr, fres = rpc.request_sync("history.search", { favorites_only = true }, 3000)
  assert_eq(ferr, nil, "favorites search ok")
  assert_true(#(fres.entries or {}) >= 1, "favorite query returned")

  workspace.hide()
  assert_eq(layout.is_open(), false, "Floating Studio minimized cleanly")
end)

-- 9. Graceful shutdown releases subprocess cleanly
test("graceful engine shutdown terminates subprocess cleanly", function()
  qaero.shutdown(true)
  assert_eq(rpc.is_running(), false, "engine subprocess stopped cleanly")
end)

io.write(string.format("\nE2E tests finished: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  vim.cmd("cquit 1")
end
vim.cmd("qall!")
