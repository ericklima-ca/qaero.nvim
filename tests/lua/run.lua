-- Headless Neovim Lua unit test suite for qaero.nvim.
-- Run with: nvim --headless -u NONE -l tests/lua/run.lua

local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)

local passed, failed = 0, 0

local function assert_eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error(string.format("%s\n  expected: %s\n  actual:   %s", msg or "assertion failed", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

local function assert_true(cond, msg)
  if not cond then
    error(msg or "expected truthy value", 2)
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

io.write("Running qaero.nvim Lua unit tests...\n")

-- 1. Zero-cost lazy startup check
test("plugin/qaero.lua registers commands lazily without spawning engine", function()
  vim.cmd("runtime plugin/qaero.lua")
  local cmds = vim.api.nvim_get_commands({})
  for _, c in ipairs({
    "Qaero",
    "QaeroMenu",
    "QaeroHelp",
    "QaeroConnections",
    "QaeroConnect",
    "QaeroAddConnection",
    "QaeroEditConnection",
    "QaeroDeleteConnection",
    "QaeroTrustProject",
    "QaeroDisconnect",
    "QaeroQuery",
    "QaeroQueryAll",
    "QaeroScratch",
    "QaeroExplorer",
    "QaeroFindTable",
    "QaeroResults",
    "QaeroHistory",
    "QaeroExport",
    "QaeroExplain",
    "QaeroCancel",
  }) do
    assert_true(cmds[c] ~= nil, "missing command :" .. c)
  end
  -- Heavy submodules must not be loaded before first command invocation.
  assert_true(package.loaded["qaero.rpc.client"] == nil, "rpc client should not load at startup")
  assert_true(package.loaded["qaero.explorer"] == nil, "explorer should not load at startup")
end)

-- 2. Config defaults, opt-in keymaps, and secret redaction
test("config setup preserves defaults and keeps keymaps opt-in", function()
  local qaero = require("qaero")
  local config = require("qaero.config")
  qaero.setup({
    connections = {
      dev = {
        driver = "postgres",
        url = { env = "DEV_DB_URL" },
        environment = "development",
      },
      prod = {
        driver = "postgres",
        host = "prod.db.local",
        password = { env = "PROD_DB_PASS" },
        environment = "production",
        readonly = true,
        history = false,
      },
    },
    ui = { keymaps = false },
  })
  assert_eq(config.options.results.batch_size, 100, "default batch_size")
  assert_eq(config.options.ai.enabled, false, "AI disabled by default")
  -- Verify <leader>dq was NOT mapped when keymaps = false
  local map = vim.fn.maparg("<leader>dq", "n", false, true)
  assert_true(vim.tbl_isempty(map), "keymaps should not be installed when ui.keymaps = false")
end)

test("security redacts URLs and DSN passwords and preserves env references", function()
  local security = require("qaero.security")
  assert_eq(
    security.redact("err: postgres://admin:s3cr3t@host:5432/db"),
    "err: postgres://admin:***@host:5432/db",
    "URI password redaction"
  )
  assert_eq(
    security.redact("err: postgres://admin:p@ss@word#1@myazure.postgres.database.azure.com:5432/db"),
    "err: postgres://admin:***@myazure.postgres.database.azure.com:5432/db",
    "URI password redaction with @ and #"
  )
  assert_eq(
    security.redact("host=localhost password='my secret' user=bob"),
    "host=localhost password=*** user=bob",
    "KV password redaction"
  )

  local payload, err = security.prepare_profile("dev", {
    driver = "postgres",
    url = { env = "DEV_DB_URL" },
    readonly = true,
    history = false,
  }, false)
  assert_eq(err, nil, "no error preparing profile")
  assert_eq(payload.url, { env = "DEV_DB_URL" }, "env ref stays symbolic for engine")
  assert_eq(payload.readonly, true, "readonly preserved")
  assert_eq(payload.history, false, "history=false preserved")

  local kc_payload, kerr = security.prepare_profile("kc_db", {
    driver = "postgres",
    host = "127.0.0.1",
    password = { keychain = "kc_db" },
  }, false)
  assert_eq(kerr, nil, "keychain ref prepares cleanly")
  assert_eq(kc_payload.password, { keychain = "kc_db" }, "keychain ref preserved")

  local env_payload, derr = security.prepare_profile("dotenv_db", {
    driver = "postgres",
    url = { dotenv = ".env", key = "DATABASE_URL" },
    base_dir = "/tmp/proj",
  }, false)
  assert_eq(derr, nil, "dotenv ref prepares cleanly")
  assert_eq(env_payload.url, { dotenv = ".env", key = "DATABASE_URL" }, "dotenv ref preserved")
  assert_eq(env_payload.base_dir, "/tmp/proj", "base_dir preserved")
end)

test("advisory mutation detection distinguishes SELECT from mutating SQL", function()
  local security = require("qaero.security")
  local is_m = security.is_likely_mutation("-- note\nSELECT * FROM orders;")
  assert_eq(is_m, false, "SELECT is not mutation")

  local is_m2, kind2 = security.is_likely_mutation("/* hdr */ UPDATE orders SET status='paid';")
  assert_eq(is_m2, true, "UPDATE detected")
  assert_eq(kind2, "UPDATE", "kind is UPDATE")

  local is_m3, kind3 = security.is_likely_mutation("WITH d AS (DELETE FROM logs RETURNING *) SELECT * FROM d;")
  assert_eq(is_m3, true, "CTE DELETE detected")
  assert_eq(kind3, "WITH/DELETE", "kind is WITH/DELETE")
end)

-- 3. RPC LineFramer handles arbitrary partial/chunked stdout delivery
test("RPC LineFramer reassembles arbitrary partial chunks accurately", function()
  local Framer = require("qaero.rpc.framer")
  local f = Framer.new()

  local l1 = f:push_chunks({ '{"jsonrpc":"2.0",' })
  assert_eq(l1, {}, "incomplete chunk emits nothing")

  local l2 = f:push_chunks({ '"id":1,"result":{"ok":true}}', '{"jsonrpc":"2.0","id":2,"result":{}}' , '{"partial":' })
  assert_eq(#l2, 2, "two complete lines emitted")
  assert_eq(vim.json.decode(l2[1]).id, 1, "first frame valid")
  assert_eq(vim.json.decode(l2[2]).id, 2, "second frame valid")

  local l3 = f:push_chunks({ 'true}\r', "" })
  assert_eq(#l3, 1, "trailing CR stripped and completed")
  assert_eq(vim.json.decode(l3[1]).partial, true, "third frame valid")
  assert_eq(f:flush(), nil, "buffer empty after trailing newline")
end)

-- 4. Result renderer separates structured values from truncated display & copies exact values
test("result renderer preserves NULL vs empty string and copies exact underlying cell", function()
  local renderer = require("qaero.results.renderer")
  local results = require("qaero.results")
  local long_text = string.rep("abcdefghij", 10) -- 100 chars > max_cell_width(20)

  local cols = {
    { name = "id", data_type = "int8", kind = "integer" },
    { name = "label", data_type = "text", kind = "string" },
    { name = "note", data_type = "text", kind = "string" },
  }
  local rows = {
    {
      { text = "9223372036854775807", kind = "integer" },
      { text = long_text, kind = "string" },
      { is_null = true, kind = "null" },
    },
    {
      { text = "7", kind = "integer" },
      { text = "short", kind = "string" },
      { is_null = false, text = "", kind = "string" },
    },
  }

  local rendered = renderer.render_table(cols, rows, { max_cell_width = 20, show_types = true, null_display = "NULL" })
  assert_true(#rendered.lines >= 5, "table lines rendered with header + types + 2 rows")
  assert_true(rendered.lines[rendered.data_start_line]:find("…", 1, true) ~= nil, "long text truncated visually")
  assert_true(rendered.lines[rendered.data_start_line]:find("NULL", 1, true) ~= nil, "NULL rendered visually")

  -- Verify copy_current_cell copies exact 100-char underlying string, NOT truncated display text!
  results._set_test_state({
    profile_name = "dev",
    environment = "development",
    result_sets = {
      {
        statement_index = 0,
        columns = cols,
        rows = rows,
        has_more = false,
        truncated = false,
        elapsed_ms = 5,
      },
    },
  })
  local _, win = results.open(true)
  local st = results.get_state()
  local first_data_line = st.header_offset + st.last_rendered.data_start_line
  -- Put cursor inside column 2 ("label")
  local line_text = vim.api.nvim_buf_get_lines(st.buf, first_data_line - 1, first_data_line, false)[1]
  local first_sep = line_text:find("│", 1, true)
  local second_sep = line_text:find("│", first_sep + 3, true)
  vim.api.nvim_win_set_cursor(win, { first_data_line, second_sep + 3 })

  local copied, is_null = results.copy_current_cell()
  assert_eq(is_null, false, "copied cell is not null")
  assert_eq(copied, long_text, "copied value must be exact underlying 100-char string, not truncated display text")
end)

-- 5. Strict per-buffer connection isolation (never silently switch buffers to prod!)
test("per-buffer connection binding never silently switches another SQL buffer", function()
  local connections = require("qaero.connections")
  local editor = require("qaero.editor")
  connections._reset_for_test()

  local buf_dev = editor.open_scratch({ profile = "dev", title = "dev-work" })
  local buf_prod = editor.open_scratch({ profile = "prod", title = "prod-readonly" })

  assert_eq(connections.get_buffer_profile(buf_dev), "dev", "buf_dev bound to dev")
  assert_eq(connections.get_buffer_profile(buf_prod), "prod", "buf_prod bound to prod")

  -- Rebinding buf_prod or opening a third scratchpad must NOT mutate buf_dev
  local buf_other = editor.open_scratch({ profile = "prod", title = "other" })
  assert_eq(connections.get_buffer_profile(buf_dev), "dev", "buf_dev stayed isolated on dev")
  assert_eq(connections.get_buffer_profile(buf_other), "prod", "buf_other bound to prod")

  -- Statusline clearly surfaces environment and [RO]
  local sl = connections.statusline(buf_prod)
  assert_true(sl:find("%[PRODUCTION%]") ~= nil, "statusline must show [PRODUCTION]: " .. sl)
  assert_true(sl:find("%[RO%]") ~= nil, "statusline must show [RO]: " .. sl)

  -- Renaming a profile updates only buffers bound to the renamed profile
  connections.rebind_buffers("dev", "dev_renamed")
  assert_eq(connections.get_buffer_profile(buf_dev), "dev_renamed", "buf_dev followed rename")
  assert_eq(connections.get_buffer_profile(buf_prod), "prod", "buf_prod untouched by rename")

  -- Deleting a profile clears stale bindings without touching other buffers
  connections.rebind_buffers("dev_renamed", nil)
  assert_eq(connections.get_buffer_profile(buf_dev), nil, "buf_dev cleared after delete")
  assert_eq(connections.get_buffer_profile(buf_prod), "prod", "buf_prod untouched by delete")
end)

-- 6. Unexpected subprocess exit / crash handling
test("RPC client recovers cleanly and rejects pending requests if engine binary exits", function()
  local config = require("qaero.config")
  local rpc = require("qaero.rpc.client")
  rpc._reset_for_test()

  local orig_bin = config.options.engine.binary
  -- Use `false` (exits immediately with code 1 without answering initialize)
  config.options.engine.binary = vim.fn.exepath("false")

  local crash_seen = false
  rpc.on_crash(function(code)
    if code ~= 0 then
      crash_seen = true
    end
  end)

  local err = rpc.request_sync("engine.ping", {}, 2000)
  assert_true(err ~= nil, "expected error when subprocess exits unexpectedly")
  assert_true(crash_seen, "crash handler must be invoked on unexpected exit")
  assert_eq(rpc.is_running(), false, "client reports not running after crash")

  config.options.engine.binary = orig_bin
  rpc._reset_for_test()
end)

-- 7. Layered profile store & interactive floating connection modal
test("layered profile store loads user JSON + ephemeral and modal opens/renders cleanly", function()
  local config = require("qaero.config")
  local store = require("qaero.connections.store")
  local modal = require("qaero.connections.modal")
  local connections = require("qaero.connections")

  local tmp_data = vim.fn.tempname()
  vim.fn.mkdir(tmp_data, "p")
  vim.fn.writefile({
    vim.json.encode({
      version = 1,
      connections = {
        saved_local = {
          name = "saved_local",
          driver = "postgres",
          host = "127.0.0.1",
          port = 5432,
          database = "saved_db",
          user = "postgres",
          password = { keychain = "saved_local" },
          environment = "development",
        },
      },
    }),
  }, tmp_data .. "/connections.json")

  config.options.engine.data_dir = tmp_data
  store._reset_for_test()

  local saved = store.get("saved_local")
  assert_true(saved ~= nil, "saved_local loaded lazily from connections.json")
  assert_eq(saved._source, "user", "source tagged as user")
  assert_eq(saved.database, "saved_db", "database preserved")

  store.register_ephemeral("quick_db", {
    driver = "postgres",
    host = "127.0.0.1",
    database = "temp",
  })
  assert_eq(store.get("quick_db")._source, "ephemeral", "ephemeral source tagged")
  assert_true(connections.is_connection_url("postgres://u:p@localhost:5432/db"), "URL detector matches postgres://")
  assert_eq(connections.is_connection_url("dev"), false, "URL detector ignores profile names")

  local mbuf, mwin = modal.open({ existing = saved })
  assert_true(vim.api.nvim_buf_is_valid(mbuf), "modal buffer created")
  assert_true(vim.api.nvim_win_is_valid(mwin), "modal floating window opened")
  local mlines = vim.api.nvim_buf_get_lines(mbuf, 0, -1, false)
  local joined = table.concat(mlines, "\n")
  assert_true(joined:find("saved_local", 1, true) ~= nil, "modal displays profile name")
  assert_true(joined:find("OS Keychain", 1, true) ~= nil, "modal displays OS Keychain auth")
  assert_true(joined:find("Paste URL / SQLite Path", 1, true) ~= nil, "modal shows URL/SQLite paste button")
  assert_true(joined:find("Import from Project .env", 1, true) ~= nil, "modal shows .env import button")
  vim.api.nvim_win_close(mwin, true)

  -- Connections Manager Dashboard renders profiles and quick actions
  local manager = require("qaero.connections.manager")
  local cbuf, cwin = manager.open()
  assert_true(vim.api.nvim_buf_is_valid(cbuf), "connections manager buffer created")
  assert_true(vim.api.nvim_win_is_valid(cwin), "connections manager floating window opened")
  local clines = table.concat(vim.api.nvim_buf_get_lines(cbuf, 0, -1, false), "\n")
  assert_true(clines:find("saved_local", 1, true) ~= nil, "manager lists saved_local")
  assert_true(clines:find("Add New Connection", 1, true) ~= nil, "manager displays quick Add button")
  vim.api.nvim_win_close(cwin, true)

  -- Styled interactive Command Menu renders categorized actions and runs hotkey callbacks
  local menu = require("qaero.ui.menu")
  local menubuf, menuwin = menu.open_main_menu()
  assert_true(vim.api.nvim_buf_is_valid(menubuf), "command menu buffer created")
  assert_true(vim.api.nvim_win_is_valid(menuwin), "command menu floating window opened")
  local menulines = table.concat(vim.api.nvim_buf_get_lines(menubuf, 0, -1, false), "\n")
  assert_true(menulines:find("Manage Connections Dashboard", 1, true) ~= nil, "main menu includes Connections Manager")
  assert_true(menulines:find("Floating Studio & Tabs", 1, true) ~= nil, "main menu has Floating Studio section")
  vim.api.nvim_win_close(menuwin, true)

  -- Catalog tree binds nvim-tree style + 3-mode sidebar shortcuts cleanly
  local explorer = require("qaero.explorer")
  explorer.open(true)
  local ebuf = vim.api.nvim_get_current_buf()
  assert_eq(vim.bo[ebuf].filetype, "qaero-explorer", "explorer filetype set")
  local buf_maps = {}
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(ebuf, "n")) do
    buf_maps[m.lhs] = m.desc or true
  end
  for _, key in ipairs({ "1", "2", "3", "/", "a", "d", "e", "r", "R", "h", "l", "o", "i", "K", "y", "Y", "t", "c", "x", "f", "W", "m", "M", "?", "g?" }) do
    assert_true(buf_maps[key] ~= nil, "missing catalog tree keymap: " .. key)
  end
  explorer.close()

  config.options.engine.data_dir = nil
  store._reset_for_test()
end)

-- 8. Floating Studio Layout Engine, sticky header geometry, maximize, pane-zoom & minimize
test("Floating Studio layout computes exact sticky-header geometry and toggles cleanly", function()
  local layout = require("qaero.ui.layout")
  local workspace = require("qaero.ui.workspace")
  local config = require("qaero.config")
  local tabs = require("qaero.editor.tabs")

  local g = layout.compute_geometry(140, 44, {
    mode = "float",
    sidebar_visible = true,
    drawer_visible = true,
    sticky_header = true,
    sidebar_width = 32,
  })
  assert_true(g.sidebar ~= nil and g.editor ~= nil and g.results_header ~= nil and g.results_body ~= nil and g.drawer ~= nil, "all studio panes computed")
  assert_eq(g.results_header.height, 2, "sticky header is 2 lines tall")
  assert_eq(g.results_body.row, g.results_header.row + 3, "body attaches flush beneath sticky header")

  local gz = layout.compute_geometry(140, 44, { mode = "maximized", zoomed_pane = "results", sticky_header = true })
  assert_eq(gz.sidebar, nil, "zoomed results hides sidebar")
  assert_eq(gz.editor, nil, "zoomed results hides editor")
  assert_true(gz.results_header ~= nil and gz.results_body ~= nil, "zoomed results keeps sticky header + body")

  -- Live Floating Studio open -> maximize -> zoom -> minimize restores code focus
  local tmp_data = vim.fn.tempname()
  vim.fn.mkdir(tmp_data, "p")
  config.options.engine.data_dir = tmp_data
  tabs._reset_for_test()

  local code_win = vim.api.nvim_get_current_win()
  workspace.open()
  assert_eq(layout.is_open(), true, "floating studio opened")
  assert_true(layout.get_win("editor") ~= nil, "editor float exists")
  assert_true(layout.get_win("sidebar") ~= nil, "sidebar float exists")
  assert_true(layout.get_win("results_body") ~= nil, "results float exists")

  workspace.toggle_maximize()
  assert_eq(layout.get_state().mode, "maximized", "studio maximized")
  workspace.toggle_zoom("editor")
  assert_eq(layout.get_state().zoomed_pane, "editor", "editor pane zoomed")
  workspace.toggle_zoom("editor")
  assert_eq(layout.get_state().zoomed_pane, nil, "zoom restored to 3-pane")

  workspace.hide()
  assert_eq(layout.is_open(), false, "studio minimized cleanly")
  assert_eq(vim.api.nvim_get_current_win(), code_win, "focus returned to original coding window")

  tabs._reset_for_test()
  config.options.engine.data_dir = nil
end)

-- 9. Active Statement Gutter pure-Lua PostgreSQL span parser
test("active statement gutter parses PG dollar-quoting, escapes, and nested comments", function()
  local gutter = require("qaero.editor.gutter")
  local sql = table.concat({
    "-- comment ; ignored",
    "SELECT 'a;b', E'it\\'s;ok'",
    "FROM t;",
    "",
    "/* outer /* ; */ still comment */",
    "CREATE FUNCTION f() RETURNS int AS $fn$",
    "BEGIN",
    "  RETURN 1;",
    "END;",
    "$fn$ LANGUAGE plpgsql;",
  }, "\n")
  local spans = gutter.find_spans(sql)
  assert_eq(#spans, 2, "2 PostgreSQL statements detected")
  assert_eq(spans[1], { start_line = 2, end_line = 3 }, "stmt 1 span")
  assert_eq(spans[2], { start_line = 6, end_line = 10 }, "dollar-quoted function span")
  local at8 = gutter.span_at_line(sql, 8)
  assert_eq(at8.start_line, 6, "cursor inside function highlights whole function")
end)

-- 10. Global persisted tabs respect history=false security exclusion
test("persisted query tabs save/restore dev SQL and skip disk persistence for history=false prod", function()
  local config = require("qaero.config")
  local tabs = require("qaero.editor.tabs")
  local tmp_data = vim.fn.tempname()
  vim.fn.mkdir(tmp_data, "p")
  config.options.engine.data_dir = tmp_data
  tabs._reset_for_test()

  local t_dev = tabs.new_tab({ title = "Orders Report", profile = "dev", sql = "SELECT * FROM public.orders;" })
  local t_prod = tabs.new_tab({ title = "Prod Check", profile = "prod", sql = "SELECT count(*) FROM secret_table;" })
  tabs.save_session()

  local ws = tmp_data .. "/workspace"
  assert_eq(vim.fn.filereadable(ws .. "/session.json"), 1, "session.json persisted")
  assert_eq(vim.fn.filereadable(ws .. "/tabs/" .. t_dev.id .. ".sql"), 1, "dev tab SQL persisted")
  assert_eq(vim.fn.filereadable(ws .. "/tabs/" .. t_prod.id .. ".sql"), 0, "prod (history=false) SQL MUST NOT be persisted to disk")

  -- Simulate Neovim restart and restore tabs
  tabs._reset_for_test()
  local restored = tabs.list()
  assert_eq(#restored, 2, "both tab entries restored")
  assert_eq(restored[1].title, "Orders Report", "tab 1 title restored")
  local restored_sql = table.concat(vim.api.nvim_buf_get_lines(restored[1].buf, 0, -1, false), "\n")
  assert_eq(restored_sql, "SELECT * FROM public.orders;", "dev SQL restored accurately")
  local prod_sql = table.concat(vim.api.nvim_buf_get_lines(restored[2].buf, 0, -1, false), "\n")
  assert_true(not prod_sql:find("secret_table", 1, true), "prod secret SQL was never written/restored from disk")

  tabs._reset_for_test()
  config.options.engine.data_dir = nil
end)

-- 11. Minimalist sticky table renderer + Column Quick Stats + nvim-cmp schema completion
test("column quick stats and schema-aware nvim-cmp candidate generation work accurately", function()
  local renderer = require("qaero.results.renderer")
  local cmp_src = require("qaero.integrations.cmp")

  local cols = {
    { name = "id", data_type = "int8", kind = "integer" },
    { name = "price", data_type = "numeric", kind = "decimal" },
  }
  local rows = {
    { { text = "1", kind = "integer" }, { text = "10.00", kind = "decimal" } },
    { { text = "2", kind = "integer" }, { text = "30.00", kind = "decimal" } },
    { { text = "3", kind = "integer" }, { is_null = true, kind = "null" } },
  }
  local rendered = renderer.render_table(cols, rows, { sort_col = 2, sort_asc = true })
  assert_eq(#rendered.header_lines, 2, "sticky header has exact 2 lines")
  assert_eq(#rendered.body_lines, 3, "body has 3 numbered rows")
  assert_true(rendered.header_lines[1]:find("▲", 1, true) ~= nil, "sort arrow rendered in header")

  local st = renderer.column_stats(cols, rows, 2)
  assert_eq(st.total, 3, "total 3")
  assert_eq(st.nulls, 1, "1 null")
  assert_eq(st.min, 10, "min 10")
  assert_eq(st.max, 30, "max 30")
  assert_eq(st.sum, 40, "sum 40")
  assert_eq(st.avg, 20, "avg 20")

  -- nvim-cmp alias & dot-completion
  local mock_cache = {
    schemas = { public = true, analytics = true },
    tables = {
      { schema = "public", name = "orders", kind = "table", row_estimate = 5 },
      { schema = "public", name = "customers", kind = "table", row_estimate = 5 },
    },
    columns = {
      ["public.orders"] = {
        { name = "id", extra = { data_type = "bigint", primary_key = true } },
        { name = "total", extra = { data_type = "numeric(10,2)", primary_key = false } },
      },
    },
  }
  local tbl_items = cmp_src.build_candidates(mock_cache, "SELECT * FROM public.", "SELECT * FROM public.")
  assert_eq(#tbl_items, 2, "public. completes 2 tables")
  local col_items = cmp_src.build_candidates(mock_cache, "SELECT o.", "SELECT o. FROM public.orders o")
  assert_eq(#col_items, 2, "alias o. completes 2 columns of public.orders")
end)

-- 12. SQLite URL detection, profile preparation, modal rendering, and main-schema cmp completion
test("SQLite URL detection, profile prep, modal rendering, and main-schema cmp completion work", function()
  local connections = require("qaero.connections")
  local security = require("qaero.security")
  local modal = require("qaero.connections.modal")
  local cmp_src = require("qaero.integrations.cmp")

  assert_eq(connections.is_connection_url("sqlite:///tmp/app.db"), true, "sqlite:// URL recognized")
  assert_eq(connections.is_connection_url("file:./dev.db"), true, "file: URI recognized")
  assert_eq(connections.is_connection_url("./local.sqlite3"), true, ".sqlite3 file path recognized")
  assert_eq(connections.is_connection_url(":memory:"), true, ":memory: recognized")
  assert_eq(connections.is_connection_url('psql "host=myazure.postgres.database.azure.com port=5432 dbname=app user=admin sslmode=require"'), true, "Azure psql libpq string recognized")
  assert_eq(connections.is_connection_url("host=myazure.postgres.database.azure.com dbname=app user=admin"), true, "libpq key-value string recognized")
  assert_eq(connections.is_connection_url("host=localhost\r\nuser=postgres"), false, "multiline clipboard text rejected as URL")
  assert_eq(connections.is_connection_url("my_profile"), false, "plain profile name not treated as URL")

  -- Regression test (Issue #1): multiline Windows CRLF clipboard containing host=/user= must not crash modal.open()
  local orig_getreg = vim.fn.getreg
  vim.fn.getreg = function(reg)
    if reg == "+" or reg == "*" then
      return "host=myserver.postgres.database.azure.com\r\nuser=admin\r\ndbname=app\r\n"
    end
    return orig_getreg(reg)
  end
  local ok_ml, mbuf_ml, mwin_ml = pcall(modal.open)
  vim.fn.getreg = orig_getreg
  assert_eq(ok_ml, true, "modal.open() succeeds with multiline CRLF clipboard: " .. tostring(mbuf_ml))
  assert_true(vim.api.nvim_buf_is_valid(mbuf_ml), "modal buffer valid despite multiline CRLF clipboard")
  local ml_text = table.concat(vim.api.nvim_buf_get_lines(mbuf_ml, 0, -1, false), "\n")
  assert_true(ml_text:find("Fill from Clipboard URL", 1, true) == nil, "multiline snippet not mistaken for clipboard URL")
  if mwin_ml and vim.api.nvim_win_is_valid(mwin_ml) then
    vim.api.nvim_win_close(mwin_ml, true)
  end

  local payload, err = security.prepare_profile("sq_local", { path = "./data.db", readonly = true }, false)
  assert_eq(err, nil, "sqlite profile prepared cleanly")
  assert_eq(payload.driver, "sqlite", "driver inferred as sqlite from path")
  assert_eq(payload.path, "./data.db", "path preserved")
  assert_eq(payload.readonly, true, "readonly preserved")

  local mut_rep, kw_rep = security.is_likely_mutation("REPLACE INTO users VALUES (1, 'a')")
  assert_eq(mut_rep, true, "REPLACE flagged as mutation")
  assert_eq(kw_rep, "REPLACE", "REPLACE keyword")

  -- SQLite modal renders File Path instead of Host/Port/TLS
  local buf, win = modal.open({
    existing = { name = "sq_edit", driver = "sqlite", path = "./app.db", _source = "user" },
  })
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  assert_true(text:find("File Path", 1, true) ~= nil, "SQLite modal shows File Path field")
  assert_true(text:find("TLS Mode", 1, true) == nil, "SQLite modal hides TLS Mode")
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end

  -- nvim-cmp resolves SQLite `main` schema aliases and bare table labels
  local sq_cache = {
    schemas = { main = true },
    tables = {
      { schema = "main", name = "notes", kind = "table" },
    },
    columns = {
      ["main.notes"] = {
        { name = "id", extra = { data_type = "INTEGER", primary_key = true } },
        { name = "body", extra = { data_type = "TEXT", primary_key = false } },
      },
    },
  }
  local gen_items = cmp_src.build_candidates(sq_cache, "SELECT * FROM ", "SELECT * FROM ")
  local saw_bare_notes = false
  for _, it in ipairs(gen_items) do
    if it.label == "notes" then
      saw_bare_notes = true
    end
  end
  assert_true(saw_bare_notes, "SQLite main tables complete as bare table names")
  local sq_cols = cmp_src.build_candidates(sq_cache, "SELECT n.", "SELECT n. FROM notes n")
  assert_eq(#sq_cols, 2, "unqualified SQLite table alias completes main.notes columns")
end)

-- 13. SQL-predicate local result filtering (WHERE-style + plain text fallback)
test("results SQL predicate filter evaluates =, !=, >, <, AND/OR/NOT, IN, BETWEEN, LIKE, IS NULL & text fallback", function()
  local filt = require("qaero.results.filter")

  local cols = {
    { name = "id", kind = "integer" },
    { name = "name", kind = "string" },
    { name = "tier", kind = "string" },
    { name = "total", kind = "float" },
    { name = "meta", kind = "json" },
  }
  local rows = {
    { { text = "1", number = 1 }, { text = "Ada Lovelace" }, { text = "enterprise" }, { text = "578.99", number = 578.99 }, { text = '{"region":"UK"}' } },
    { { text = "2", number = 2 }, { text = "Grace Hopper" }, { text = "pro" }, { text = "229.49", number = 229.49 }, { text = '{"region":"US"}' } },
    { { text = "3", number = 3 }, { text = "Linus Torvalds" }, { text = "pro" }, { text = "149.99", number = 149.99 }, { text = '{"region":"US"}' } },
    { { text = "4", number = 4 }, { text = "Ken Thompson" }, { text = "standard" }, { text = "90.00", number = 90 }, { is_null = true, kind = "null" } },
  }

  local r1, m1 = filt.apply(rows, cols, "tier = pro")
  assert_eq(m1, "sql", "tier = pro uses SQL mode")
  assert_eq(#r1, 2, "tier = pro matches 2 rows")

  local r2 = filt.apply(rows, cols, "tier = 'pro' AND total > 200")
  assert_eq(#r2, 1, "compound AND + numeric > matches 1 row")
  assert_eq(r2[1][2].text, "Grace Hopper", "Grace Hopper matched")

  local r3 = filt.apply(rows, cols, "(tier = enterprise OR tier = standard) AND total >= 90")
  assert_eq(#r3, 2, "parenthesized OR + AND matches 2 rows")

  local r4 = filt.apply(rows, cols, "tier IN (pro, enterprise) AND NOT id = 1")
  assert_eq(#r4, 2, "IN + NOT matches 2 rows")

  local r5 = filt.apply(rows, cols, "total BETWEEN 100 AND 300")
  assert_eq(#r5, 2, "BETWEEN matches 2 rows")

  local r6 = filt.apply(rows, cols, "name LIKE 'Ada%'")
  assert_eq(#r6, 1, "LIKE prefix matches Ada")

  local r7 = filt.apply(rows, cols, "name ~ hopper")
  assert_eq(#r7, 1, "~ substring matches Hopper")

  local r7b = filt.apply(rows, cols, "name !~ hopper")
  assert_eq(#r7b, 3, "!~ negated substring matches 3 rows")

  local r8 = filt.apply(rows, cols, "meta IS NULL")
  assert_eq(#r8, 1, "IS NULL matches Ken")
  assert_eq(r8[1][2].text, "Ken Thompson", "Ken Thompson has NULL meta")

  local r8b = filt.apply(rows, cols, "meta IS NOT NULL")
  assert_eq(#r8b, 3, "IS NOT NULL matches 3 rows")

  local r8c = filt.apply(rows, cols, "tier NOT IN (pro, standard)")
  assert_eq(#r8c, 1, "NOT IN matches enterprise")

  local r8d = filt.apply(rows, cols, "name NOT LIKE 'Ada%'")
  assert_eq(#r8d, 3, "NOT LIKE matches 3 non-Ada rows")

  local r8e = filt.apply(rows, cols, "total NOT BETWEEN 100 AND 300")
  assert_eq(#r8e, 2, "NOT BETWEEN matches 2 rows")

  local r9 = filt.apply(rows, cols, "meta != null")
  assert_eq(#r9, 3, "ergonomic != null matches 3 non-null rows")

  -- Plain text fallback
  local r10, m10, w10 = filt.apply(rows, cols, "torvalds")
  assert_eq(m10, "text", "plain word uses substring fallback")
  assert_eq(w10, nil, "no warning for plain text")
  assert_eq(#r10, 1, "plain text matches Linus Torvalds")

  -- Typo on column name produces helpful warning
  local _, m11, w11 = filt.apply(rows, cols, "teir = pro")
  assert_eq(m11, "text", "unknown column falls back safely")
  assert_true(w11 ~= nil and w11:find("Unknown column", 1, true) ~= nil, "warns about unknown column")
end)

io.write(string.format("\nLua unit tests finished: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  vim.cmd("cquit 1")
end
vim.cmd("qall!")
