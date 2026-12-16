-- Headless Neovim End-to-End Test Suite for SQLite: real Neovim + real qaero-engine + real SQLite.
-- Zero external dependencies (no Docker required!).
-- Run with: nvim --headless -u NONE -l tests/e2e/sqlite_run.lua

local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)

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

io.write("Running qaero.nvim SQLite End-to-End tests against real engine & SQLite...\n")

local tmp_dir = vim.fn.tempname()
vim.fn.mkdir(tmp_dir, "p")
local db_path = tmp_dir .. "/studio_test.sqlite"
local hist_path = tmp_dir .. "/e2e_sq_history.db"
local data_dir = tmp_dir .. "/qaero_data"
vim.fn.mkdir(data_dir, "p")

vim.cmd("runtime plugin/qaero.lua")
local qaero = require("qaero")
local rpc = require("qaero.rpc.client")
local connections = require("qaero.connections")
local editor = require("qaero.editor")
local results = require("qaero.results")
local transfer = require("qaero.transfer")
local workspace = require("qaero.ui.workspace")
local layout = require("qaero.ui.layout")

qaero.setup({
  engine = {
    data_dir = data_dir,
  },
  connections = {
    sq_dev = {
      driver = "sqlite",
      path = db_path,
      environment = "development",
    },
    sq_ro = {
      driver = "sqlite",
      path = db_path,
      environment = "production",
      readonly = true,
      history = false,
    },
  },
  results = {
    batch_size = 5,
    max_rows = 50,
    max_cell_width = 32,
  },
  history = {
    enabled = true,
    path = hist_path,
  },
})

-- 1. Engine reports sqlite driver and opens file-backed SQLite profile
test("engine reports sqlite driver and connects file-backed SQLite profile", function()
  local done = false
  connections.connect("sq_dev", { interactive = false }, function(err, entry)
    assert_eq(err, nil, "sq_dev connect error")
    assert_eq(entry.state, "connected", "sq_dev connected")
    assert_eq(entry.summary.driver, "sqlite", "driver is sqlite")
    assert_eq(entry.summary.database, "studio_test.sqlite", "database is filename")
    assert_eq(entry.capabilities.triggers, true, "triggers capability enabled")
    assert_eq(entry.capabilities.materialized_views, false, "materialized_views disabled for sqlite")
    done = true
  end)
  wait_for(function() return done end, 8000, "sq_dev connected")
  local info = rpc.engine_info() or {}
  assert_true(vim.tbl_contains(info.drivers or {}, "sqlite"), "engine.initialize advertises sqlite")
end)

-- 2. Execute DDL, INSERT RETURNING, lossless SELECT, and EXPLAIN QUERY PLAN inside Floating Studio
test("Floating Studio executes SQLite DDL, lossless SELECT, and EXPLAIN QUERY PLAN", function()
  workspace.open()
  assert_eq(layout.is_open(), true, "Floating Studio opened")

  local buf = editor.open_scratch({ profile = "sq_dev", title = "SQLite Main" })
  local ddl_done = false
  editor.execute_sql(
    [[
      CREATE TABLE books (
        id INTEGER PRIMARY KEY,
        title TEXT NOT NULL,
        rating REAL,
        meta JSON,
        cover BLOB
      );
      CREATE INDEX idx_books_title ON books(title);
      CREATE VIEW top_books AS SELECT id, title FROM books WHERE rating >= 4.5;
      CREATE TRIGGER trg_books_noop AFTER INSERT ON books BEGIN SELECT 1; END;
      INSERT INTO books VALUES (9223372036854775807, 'SICP', 5.0, '{"classic":true}', X'CAFE');
      INSERT INTO books VALUES (2, '', NULL, NULL, NULL);
    ]],
    {
      buf = buf,
      split_statements = true,
      skip_confirm = true,
      cb = function(err)
        assert_eq(err, nil, "DDL+seed error")
        ddl_done = true
      end,
    }
  )
  wait_for(function() return ddl_done end, 8000, "DDL+seed completed")

  local sel_done = false
  editor.execute_sql("SELECT id, title, rating, meta, cover FROM books ORDER BY id DESC", {
    buf = buf,
    skip_confirm = true,
    cb = function(err)
      assert_eq(err, nil, "SELECT error")
      sel_done = true
    end,
  })
  wait_for(function() return sel_done end, 8000, "SELECT completed")

  local rs = results.current_result_set()
  assert_true(rs ~= nil and #rs.rows == 2, "2 rows returned")
  assert_eq(rs.rows[1][1].text, "9223372036854775807", "exact 64-bit integer preserved")
  assert_eq(rs.rows[1][4].kind, "json", "JSON kind preserved")
  assert_eq(rs.rows[1][5].kind, "binary", "BLOB kind preserved")
  assert_eq(rs.rows[2][2].is_null, nil, "empty string not NULL")
  assert_eq(rs.rows[2][2].text, "", "empty string preserved")
  assert_eq(rs.rows[2][3].is_null, true, "NULL preserved")
  assert_true(layout.get_win("results_header") ~= nil, "Sticky header visible in Studio")

  -- EXPLAIN QUERY PLAN
  local entry = connections.get_active("sq_dev")
  local eerr, eres = rpc.request_sync("query.explain", {
    connection_id = entry.connection_id,
    sql = "SELECT * FROM books WHERE title = 'SICP'",
    format_json = false,
  }, 5000)
  assert_eq(eerr, nil, "explain error")
  assert_eq(eres.format, "text", "SQLite explain format is text")
  assert_true((eres.plan_text or ""):upper():find("IDX_BOOKS_TITLE", 1, true) ~= nil, "EXPLAIN QUERY PLAN mentions index")
end)

-- 3. Metadata discovery, verbatim DDL, and FindTables on SQLite
test("SQLite metadata lists tables, views, triggers and returns verbatim DDL", function()
  local entry = connections.get_active("sq_dev")
  local cid = entry.connection_id

  local _, t_res = rpc.request_sync("metadata.list", { connection_id = cid, kind = "tables", schema = "main" }, 5000)
  assert_eq(#(t_res.objects or {}), 1, "1 user table")
  assert_eq(t_res.objects[1].name, "books", "table name is books")

  local _, v_res = rpc.request_sync("metadata.list", { connection_id = cid, kind = "views", schema = "main" }, 5000)
  assert_eq(#(v_res.objects or {}), 1, "1 view")
  assert_eq(v_res.objects[1].name, "top_books", "view name is top_books")

  local _, tr_res = rpc.request_sync("metadata.list", { connection_id = cid, kind = "triggers", schema = "main" }, 5000)
  assert_eq(#(tr_res.objects or {}), 1, "1 trigger")
  assert_eq(tr_res.objects[1].name, "trg_books_noop", "trigger name")

  local _, desc_res = rpc.request_sync("metadata.describe", { connection_id = cid, kind = "table", schema = "main", name = "books" }, 5000)
  assert_eq(desc_res.details.reconstructed, false, "SQLite DDL is verbatim (not reconstructed)")
  assert_true((desc_res.details.definition or ""):find("CREATE TABLE books", 1, true) ~= nil, "verbatim CREATE TABLE")

  local _, ft_res = rpc.request_sync("metadata.find_tables", { connection_id = cid, pattern = "book" }, 5000)
  assert_eq(#(ft_res.tables or {}), 2, "FindTables matches books + top_books")

  local buf = editor.open_scratch({ profile = "sq_dev", title = "Completion" })
  local line = "SELECT * FROM main."
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
  local items
  require("qaero.integrations.cmp").complete(buf, 0, line, #line, function(result) items = result end)
  wait_for(function() return items ~= nil end, 5000, "schema completion arrived")
  local suggestions = {}
  for _, item in ipairs(items) do
    suggestions[item.label] = item.textEdit.newText
  end
  assert_eq(suggestions, { books = '"books"', top_books = '"top_books"' }, "completion includes SQLite tables and views")
end)

-- 4. Read-only SQLite enforces SQLITE_READONLY and records zero history
test("read-only SQLite rejects writes with SQLITE_READONLY and skips history", function()
  local ro_conn_done = false
  connections.connect("sq_ro", { interactive = false }, function(err, entry)
    assert_eq(err, nil, "sq_ro connect error")
    assert_eq(entry.summary.readonly, true, "sq_ro is readonly")
    ro_conn_done = true
  end)
  wait_for(function() return ro_conn_done end, 5000, "sq_ro connected")

  local buf = editor.open_scratch({ profile = "sq_ro", title = "SQLite RO" })
  local w_done = false
  editor.execute_sql("INSERT INTO books (id, title) VALUES (99, 'nope')", {
    buf = buf,
    skip_confirm = true,
    cb = function()
      w_done = true
    end,
  })
  wait_for(function() return w_done end, 5000, "readonly write finished")

  local rs = results.current_result_set()
  assert_true(rs ~= nil and rs.error ~= nil, "readonly write errored")
  assert_eq(rs.error_detail.code, "SQLITE_READONLY", "error code is SQLITE_READONLY")

  vim.wait(150)
  local _, hres = rpc.request_sync("history.search", { profile_name = "sq_ro" }, 3000)
  assert_eq(#(hres.entries or {}), 0, "sq_ro recorded 0 history entries")
end)

-- 5. Quick-connect via bare file path & :memory: + CSV/JSON export
test("quick-connect via bare SQLite file path and :memory:, plus CSV export", function()
  local qc_done = false
  local qc_entry = nil
  connections.connect(db_path, { interactive = false }, function(err, entry)
    assert_eq(err, nil, "quick-connect bare file path error")
    qc_entry = entry
    qc_done = true
  end)
  wait_for(function() return qc_done end, 5000, "quick-connect file path")
  assert_eq(qc_entry.summary.driver, "sqlite", "quick-connect driver is sqlite")

  local mem_done = false
  connections.connect(":memory:", { interactive = false }, function(err, entry)
    assert_eq(err, nil, "quick-connect :memory: error")
    assert_eq(entry.summary.database, ":memory:", "in-memory database name")
    mem_done = true
  end)
  wait_for(function() return mem_done end, 5000, "quick-connect :memory:")

  -- Export loaded results from sq_dev
  local csv_out = tmp_dir .. "/books.csv"
  local exp_done = false
  local sel_done = false
  local buf = editor.open_scratch({ profile = "sq_dev", title = "SQLite Export" })
  editor.execute_sql("SELECT id, title FROM books ORDER BY id", {
    buf = buf,
    skip_confirm = true,
    cb = function() sel_done = true end,
  })
  wait_for(function() return sel_done end, 5000, "export seed select")
  transfer.export_loaded("csv", "file", csv_out, function(err)
    assert_eq(err, nil, "csv export ok")
    exp_done = true
  end)
  wait_for(function() return exp_done end, 5000, "csv exported")
  local csv_lines = vim.fn.readfile(csv_out)
  assert_eq(csv_lines[1], "id,title", "CSV header")
  assert_eq(csv_lines[3], "9223372036854775807,SICP", "CSV exact bigint row")

  workspace.hide()
  assert_eq(layout.is_open(), false, "Floating Studio minimized")
end)

-- 6. Foreign-key column metadata, Inspector PK SQL, Pinning & Side-by-Side Comparison
test("SQLite FK metadata, Inspector PK SQL & Compare layout work end-to-end", function()
  local entry = connections.get_active("sq_dev")
  local cid = entry.connection_id
  local buf = editor.open_scratch({ profile = "sq_dev", title = "FK Test" })

  local fk_ddl_done = false
  editor.execute_sql(
    [[
      CREATE TABLE reviews (
        id INTEGER PRIMARY KEY,
        book_id INTEGER NOT NULL REFERENCES books(id),
        body TEXT
      );
      INSERT INTO reviews VALUES (10, 2, 'Great read');
    ]],
    {
      buf = buf,
      split_statements = true,
      skip_confirm = true,
      cb = function(err)
        assert_eq(err, nil, "reviews DDL error")
        fk_ddl_done = true
      end,
    }
  )
  wait_for(function() return fk_ddl_done end, 5000, "reviews table created")

  local _, col_res = rpc.request_sync("metadata.list", {
    connection_id = cid,
    kind = "columns",
    schema = "main",
    parent = "reviews",
    force_refresh = true,
  }, 5000)
  local saw_pk, saw_fk = false, false
  for _, obj in ipairs(col_res.objects or {}) do
    if obj.name == "id" and obj.extra and obj.extra.primary_key then
      saw_pk = true
    end
    if obj.name == "book_id" and obj.extra and obj.extra.foreign_key and obj.extra.ref_table == "books" and obj.extra.ref_column == "id" then
      saw_fk = true
    end
  end
  assert_true(saw_pk, "reviews.id exposed as primary_key")
  assert_true(saw_fk, "reviews.book_id exposed as foreign_key -> books.id")

  -- Browse reviews via Explorer provenance so Inspector builds exact PK SQL
  vim.o.columns = 132
  vim.o.lines = 36
  workspace.open({ layout = "studio" })
  local browse_done = false
  editor.execute_sql('SELECT "id", "book_id", "body" FROM "reviews" ORDER BY "id" LIMIT 10;', {
    buf = buf,
    skip_confirm = true,
    source_object = {
      profile = "sq_dev",
      connection_id = cid,
      driver = "sqlite",
      kind = "table",
      schema = "main",
      name = "reviews",
    },
    cb = function() browse_done = true end,
  })
  wait_for(function() return browse_done end, 5000, "reviews browse completed")

  local drawer = require("qaero.results.drawer")
  local rs = results.current_result_set()
  drawer.set_visible(true)
  drawer.update(rs.columns, rs.rows[1], 1, {
    total_rows = #rs.rows,
    source_object = results.get_state().source_object,
  })
  wait_for(function() return drawer._get_state_for_test().table_meta ~= nil end, 5000, "inspector fetched table_meta")
  drawer.set_mode("sql")
  local sql_txt = table.concat(vim.api.nvim_buf_get_lines(drawer._get_state_for_test().buf, 0, -1, false), "\n")
  assert_true(sql_txt:find('WHERE "id" = 10;', 1, true) ~= nil, "Inspector generates exact PK WHERE clause: " .. sql_txt)

  drawer.set_mode("record")
  local dwin = layout.get_win("drawer")
  vim.api.nvim_set_current_win(dwin)
  for line, field in pairs(drawer._get_state_for_test().line_values) do
    if field.col_name == "book_id" then
      vim.api.nvim_win_set_cursor(dwin, { line, 0 })
      break
    end
  end
  local field_cursor = vim.api.nvim_win_get_cursor(dwin)
  drawer.follow_fk()
  wait_for(function()
    return drawer._get_state_for_test().source_object.name == "books"
  end, 5000, "inspector followed foreign key")
  local function escape()
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "mx", false)
  end
  escape()
  assert_eq(drawer._get_state_for_test().source_object.name, "reviews", "Escape returns to the previous inspected record")
  assert_eq(vim.api.nvim_win_get_cursor(dwin), field_cursor, "Escape restores the original field")
  escape()
  assert_eq(vim.api.nvim_get_current_win(), layout.get_win("results_body"), "Escape returns to Results")
  results.toggle_selection("row")
  escape()
  assert_eq(vim.api.nvim_get_current_win(), layout.get_win("results_body"), "Escape clears selection before leaving Results")
  escape()
  assert_eq(vim.api.nvim_get_current_win(), layout.get_win("editor"), "Escape from Results returns to the editor")

  -- Pin & Compare layout
  local p1 = results.pin_current("Reviews A")
  local p2 = results.pin_current("Reviews B")
  workspace.set_layout("side_by_side")
  results.open_compare(p1.id, p2.id)
  assert_eq(layout.get_state().layout, "compare", "switched to compare layout")
  assert_true(layout.get_win("compare_a") ~= nil and layout.get_win("compare_b") ~= nil, "both compare panes visible")

  vim.api.nvim_set_current_win(layout.get_win("compare_a"))
  escape()
  assert_eq(layout.get_state().layout, "side_by_side", "Escape returns to the previous workspace layout")
  workspace.hide()
end)

-- 7. Graceful shutdown
test("graceful engine shutdown terminates subprocess cleanly", function()
  qaero.shutdown(true)
  assert_eq(rpc.is_running(), false, "engine subprocess stopped cleanly")
end)

io.write(string.format("\nSQLite E2E tests finished: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  vim.cmd("cquit 1")
end
vim.cmd("qall!")
