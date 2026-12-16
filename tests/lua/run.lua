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

-- 1. Zero-cost lazy startup & exact 7-command surface check
test("plugin/qaero.lua registers exact 7 commands lazily without spawning engine", function()
  vim.cmd("runtime plugin/qaero.lua")
  local cmds = vim.api.nvim_get_commands({})
  local registered = {}
  for name, _ in pairs(cmds) do
    if vim.startswith(name, "Qaero") then
      registered[#registered + 1] = name
    end
  end
  table.sort(registered)
  assert_eq(registered, {
    "Qaero",
    "QaeroActions",
    "QaeroBuild",
    "QaeroCancel",
    "QaeroConnect",
    "QaeroExplain",
    "QaeroQuery",
  }, "exact 7 public Qaero commands")
  assert_eq(cmds.QaeroQuery.nargs, "?", "QaeroQuery accepts optional 'all' argument")
  assert_true(cmds.QaeroQuery.range ~= nil, "QaeroQuery supports visual ranges")
  assert_eq(cmds.QaeroExplain.bang, true, "QaeroExplain supports bang (!)")
  assert_true(cmds.QaeroExplain.range ~= nil, "QaeroExplain supports visual ranges")
  assert_eq(cmds.QaeroConnect.nargs, "?", "QaeroConnect accepts optional target")

  -- Heavy submodules must not be loaded before first command invocation.
  assert_true(package.loaded["qaero.rpc.client"] == nil, "rpc client should not load at startup")
  assert_true(package.loaded["qaero.explorer"] == nil, "explorer should not load at startup")
  assert_true(package.loaded["qaero.core.actions"] == nil, "action registry should not load at startup")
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
  local byte = renderer.col_cursor_byte(st.last_rendered, line_text, 2)
  vim.api.nvim_win_set_cursor(win, { first_data_line, byte })

  local copied, is_null = results.copy_current_cell()
  assert_eq(is_null, false, "copied cell is not null")
  assert_eq(copied, long_text, "copied value must be exact underlying 100-char string, not truncated display text")
  pcall(vim.api.nvim_win_close, win, true)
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
  assert_true(joined:find("Import from .env", 1, true) ~= nil, "modal shows .env import button")
  vim.api.nvim_win_close(mwin, true)

  -- Connections Manager Dashboard renders profiles and quick actions
  local manager = require("qaero.connections.manager")
  local cbuf, cwin = manager.open()
  assert_true(vim.api.nvim_buf_is_valid(cbuf), "connections manager buffer created")
  assert_true(vim.api.nvim_win_is_valid(cwin), "connections manager floating window opened")
  local clines = table.concat(vim.api.nvim_buf_get_lines(cbuf, 0, -1, false), "\n")
  assert_true(clines:find("saved_local", 1, true) ~= nil, "manager lists saved_local")
  assert_true(clines:find("New connection", 1, true) ~= nil, "manager displays quick Add button")
  local cm_maps = {}
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(cbuf, "n")) do
    cm_maps[m.lhs] = true
  end
  assert_true(cm_maps["A"] == true, "connections manager binds A for Contextual Action Palette")
  assert_true(cm_maps["T"] == true, "connections manager binds T for Trust project")
  vim.api.nvim_win_close(cwin, true)

  -- Standalone main command menu is retired; menu widget remains for contextual popups and help sheets
  local menu = require("qaero.ui.menu")
  assert_eq(menu.open_main_menu, nil, "standalone open_main_menu is retired")
  local hbuf, hwin = menu.show_help("Test Help", {
    { title = "Actions", items = { { key = "a", label = "Sample action" } } },
  })
  assert_true(vim.api.nvim_buf_is_valid(hbuf), "help menu widget buffer created")
  assert_true(vim.api.nvim_win_is_valid(hwin), "help menu widget floating window opened")
  vim.api.nvim_win_close(hwin, true)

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
  assert_eq(g.frame.row + 1, g.outer.row, "frame uses the margin above the workspace")
  assert_eq(g.frame.col + 1, g.outer.col, "frame uses the margin beside the workspace")
  assert_eq(g.frame.width, g.outer.width, "frame preserves the workspace width")
  assert_eq(g.frame.height, g.outer.height, "frame preserves the workspace height")
  assert_eq(layout.compute_geometry(80, 24, { ascii = true }).frame.border[4], "|", "ASCII side border uses plain text")
  assert_eq(layout.compute_geometry(140, 44, { border = "none" }).frame, nil, "borderless style omits the frame")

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
  local frame = vim.api.nvim_win_get_config(layout.get_win("frame"))
  local editor_win = vim.api.nvim_win_get_config(layout.get_win("editor"))
  assert_eq(frame.focusable, false, "frame is outside keyboard navigation")
  assert_true(frame.zindex < editor_win.zindex, "frame sits behind the working panes")

  workspace.toggle_maximize()
  assert_eq(layout.get_state().mode, "maximized", "studio maximized")
  assert_eq(layout.get_win("frame"), nil, "maximized layout uses the full available area")
  workspace.toggle_maximize()
  workspace.toggle_zoom("editor")
  assert_eq(layout.get_state().zoomed_pane, "editor", "editor pane zoomed")
  assert_eq(layout.get_win("frame"), nil, "zoomed editor uses its own border")
  workspace.toggle_zoom("editor")
  assert_eq(layout.get_state().zoomed_pane, nil, "zoom restored to 3-pane")
  assert_true(layout.get_win("frame") ~= nil, "outer frame returns with the centered layout")

  workspace.hide()
  assert_eq(layout.is_open(), false, "studio minimized cleanly")
  assert_eq(layout.get_win("frame"), nil, "minimize removes the frame")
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

-- 11. Minimalist sticky table renderer + Column Quick Stats
test("column quick stats are calculated accurately", function()
  local renderer = require("qaero.results.renderer")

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
end)

-- 12. SQLite URL detection, profile preparation, modal rendering
test("SQLite URL detection, profile prep, modal rendering work", function()
  local connections = require("qaero.connections")
  local security = require("qaero.security")
  local modal = require("qaero.connections.modal")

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

  -- SQLite modal renders Path instead of Host/Port/TLS
  local buf, win = modal.open({
    existing = { name = "sq_edit", driver = "sqlite", path = "./app.db", _source = "user" },
  })
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  assert_true(text:find("Path", 1, true) ~= nil, "SQLite modal shows Path field")
  assert_true(text:find("TLS", 1, true) == nil, "SQLite modal hides TLS")
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
end)

test("Databricks form remembers only after save and can forget the sign-in", function()
  local jdbc = "jdbc:databricks://workspace.example:443;httpPath=/sql/1.0/warehouses/abc"
  local connections = require("qaero.connections")
  local rpc = require("qaero.rpc.client")
  local store = require("qaero.connections.store")
  local modal = require("qaero.connections.modal")
  local getreg, request, save, get = vim.fn.getreg, rpc.request, store.save, connections.get_profile_config
  local win
  local ok, err = pcall(function()
    vim.fn.getreg = function() return jdbc end
    local tested, saved, forgotten
    rpc.request = function(method, params, cb, opts)
      if method == "profile.list" then
        cb(nil, { user_connections = {}, project = { found = false } })
      elseif method == "profile.parse_url" then
        assert_eq(params.url, jdbc)
        cb(nil, { parsed = {
          driver = "databricks", suggested_name = "analytics", host = "workspace.example", port = 443,
          http_path = "/sql/1.0/warehouses/abc", catalog = "main", schema = "reports",
        } })
      elseif method == "connection.test" then
        assert_eq(opts.timeout_ms, 310000)
        tested = params.profile
        cb(nil, { summary = { driver = "databricks", catalog = "main", schema = "reports" } })
      elseif method == "connection.forget_signin" then
        forgotten = params.profile
        cb(nil, { forgotten = true })
      else
        error("unexpected request: " .. method)
      end
    end
    store.save = function(args, cb)
      assert_true(tested, "live test runs before saving")
      saved = args.profile
      cb(nil, { profile = saved })
    end
    local buf
    buf, win = modal.open({ connect_after = false })
    local keys = {}
    for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
      keys[mapping.lhs] = mapping.callback
    end
    keys.u()
    local rendered = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    assert_true(rendered:find("Databricks SQL", 1, true))
    assert_true(rendered:find("Sign in with browser", 1, true))
    assert_true(connections.is_connection_url(jdbc))
    for line, text in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      if text:find("Remember sign-in", 1, true) then
        vim.api.nvim_win_set_cursor(win, { line, 2 })
        keys["<CR>"]()
        break
      end
    end
    keys.s()
    assert_eq(tested.http_path, "/sql/1.0/warehouses/abc")
    assert_eq(tested.catalog, "main")
    assert_eq(tested.schema, "reports")
    assert_eq(tested.remember_signin, nil, "preview does not save a new credential")
    assert_eq(saved.remember_signin, true)
    assert_eq(saved.name, "analytics")
    assert_eq(saved.http_path, tested.http_path)
    assert_eq(saved.password, nil)
    assert_eq(saved.url, nil)
    connections.get_profile_config = function() return saved end
    connections.forget_signin(saved.name)
    assert_eq(forgotten.name, saved.name)
    assert_eq(forgotten.remember_signin, true)
    assert_eq(forgotten.http_path, saved.http_path)
  end)
  vim.fn.getreg, rpc.request, store.save, connections.get_profile_config = getreg, request, save, get
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
  if not ok then error(err) end
end)

test("SQL completion follows the bound connection and scopes qualified names", function()
  local connections = require("qaero.connections")
  local rpc = require("qaero.rpc.client")
  local completion = require("qaero.integrations.cmp")
  local blink = require("qaero.integrations.blink").new()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = "sql"
  local entry = { connection_id = "completion-test", state = "connected", summary = {}, capabilities = {} }
  local get_profile, get_active, request = connections.get_buffer_profile, connections.get_active, rpc.request
  local calls = {}
  connections.get_buffer_profile = function(b) return b == buf and "completion-test" or nil end
  connections.get_active = function() return entry end
  rpc.request = function(method, params, cb)
    calls[#calls + 1] = vim.deepcopy(params)
    local result = { objects = {} }
    if method == "metadata.find_tables" then
      local driver = entry.summary.driver
      if driver == "postgres" and params.pattern == "" then
        result = { tables = {} }
        for i = 1, 300 do
          result.tables[i] = { schema = "public", name = "early_" .. i }
        end
      else
        result = { tables = {
          driver == "sqlite" and { schema = "main", name = "notes" } or { schema = "public", name = "late_table" },
        } }
      end
    elseif params.kind == "catalogs" then
      result.objects = { { name = "sales" }, { name = "support" } }
    elseif params.kind == "schemas" then
      if entry.summary.driver == "databricks" then
        result.objects = { { name = "reporting" } }
      elseif entry.summary.driver == "sqlite" then
        result.objects = { { name = "main" }, { name = "attached" } }
      else
        result.objects = { { name = "public" }, { name = "empty_schema" } }
      end
    elseif params.kind == "tables" then
      local name = params.catalog and (params.catalog .. " table")
        or (params.schema == "attached" and "attached_table")
        or (params.schema == "main" and "notes") or "late_table"
      result.objects = { { name = name, kind = "table" } }
    elseif params.kind == "columns" then
      result.objects = { { name = params.catalog and (params.catalog .. "_id") or "id" } }
    end
    vim.schedule(function() cb(nil, result) end)
  end

  local function complete(line, before, use_blink)
    local lines = vim.split(line, "\n", { plain = true })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    local cursor = vim.split(before or line, "\n", { plain = true })
    local row, col = #cursor, #cursor[#cursor]
    local items
    if use_blink then
      blink:get_completions({ bufnr = buf, cursor = { row, col }, line = lines[row] }, function(result) items = result.items end)
    else
      completion.complete(buf, row - 1, lines[row], col, function(result) items = result end)
    end
    assert_true(vim.wait(1000, function() return items ~= nil end), "completion callback arrived")
    local by_label = {}
    for _, item in ipairs(items) do
      by_label[item.label] = item
    end
    return by_label
  end

  local ok, err = pcall(function()
    entry.summary = { driver = "postgres", database = "shop" }
    assert_true(complete("SELECT * FROM shop.").empty_schema, "current database lists empty schemas too")
    assert_true(complete("SELECT * FROM public.").late_table, "qualified table appears beyond the global snapshot")
    assert_true(complete("SELECT * FROM late")["public.late_table"], "bare search looks beyond the global snapshot")
    assert_true(complete("SELECT l. FROM public.late_table l", "SELECT l.").id, "qualified alias still completes columns")

    completion.invalidate(entry.connection_id)
    entry.summary = { driver = "sqlite", database = "local.sqlite" }
    local root_items = complete("SELECT * FROM ", nil, true)
    assert_true(root_items.notes, "blink completes main tables with bare names")
    assert_true(root_items.attached, "SQLite suggests attached schemas")
    assert_true(complete("SELECT * FROM attached.").attached_table, "SQLite completes attached tables")
    assert_true(complete('SELECT * FROM "main".').notes, "quoted SQLite schema completes tables")
    assert_true(complete("SELECT * FROM\n  main.", nil, true).notes, "qualification works after a newline")
    assert_eq(complete('SELECT * FROM "notes" '), {}, "space after a complete table name does not reopen suggestions")
    assert_eq(complete('SELECT * FROM "notes" n '), {}, "space after an alias does not reopen suggestions")
    assert_eq(complete('SELECT * FROM "notes".'), {}, "a table name in FROM is not a schema qualifier")
    assert_true(complete('SELECT * FROM "notes", ').notes, "a comma in FROM allows another table")
    assert_true(complete('SELECT * FROM "notes" JOIN ').notes, "JOIN allows another table")
    assert_true(complete('SELECT * FROM "notes" WHERE "notes".').id, "a table qualifier in an expression completes columns")

    completion.invalidate(entry.connection_id)
    entry.summary = { driver = "databricks", catalog = "sales", schema = "reporting" }
    entry.capabilities = { catalogs = true }
    assert_true(complete("SELECT * FROM ").support, "Databricks catalogs are suggested")
    assert_true(complete("SELECT * FROM support.").reporting, "schemas are loaded for the selected catalog")
    local prefix = "SELECT * FROM `support`.`reporting`."
    local support = complete(prefix .. "`support t`", prefix .. "`support t", true)
    assert_eq(support["support table"].textEdit, {
      newText = "`support table`",
      range = { start = { line = 0, character = #prefix }, ["end"] = { line = 0, character = #prefix + #"`support t`" } },
    }, "blink replaces a quoted partial without touching its qualifiers")
    assert_true(complete("SELECT * FROM sales.reporting.")["sales table"], "same schema has independent table suggestions per catalog")
    assert_true(complete("SELECT s. FROM support.reporting.`support table` AS s", "SELECT s.").support_id,
      "column lookups retain the catalog of the aliased table")
    local count = #calls
    complete("SELECT * FROM sales.reporting.")
    assert_eq(#calls, count, "cached metadata avoids repeated requests while typing")
  end)
  connections.get_buffer_profile, connections.get_active, rpc.request = get_profile, get_active, request
  completion.invalidate(entry.connection_id)
  vim.api.nvim_buf_delete(buf, { force = true })
  assert_true(ok, err)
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

-- 14. Theme semantic highlights, ColorScheme adaptation, user overrides & transparent background
test("theme adapts to dark/light ColorScheme, preserves user overrides, and respects transparent bg", function()
  local theme = require("qaero.ui.theme")
  local orig_bg = vim.o.background

  -- User override must survive theme.apply()
  vim.api.nvim_set_hl(0, "QaeroValueNumber", { fg = 0x123456 })
  vim.o.background = "dark"
  theme.setup()
  local num_hl = vim.api.nvim_get_hl(0, { name = "QaeroValueNumber", link = false })
  assert_eq(num_hl.fg, 0x123456, "user highlight override preserved")

  -- Switch to light background and trigger ColorScheme
  vim.o.background = "light"
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  assert_true(#theme.group_names() >= 45, "all semantic highlight groups registered")

  -- Transparent background safety: when Normal.bg is nil, QaeroGridAlternateRow does not force opaque bg
  vim.api.nvim_set_hl(0, "Normal", { fg = 0xFFFFFF })
  vim.api.nvim_set_hl(0, "NormalFloat", { fg = 0xFFFFFF })
  vim.api.nvim_set_hl(0, "QaeroGridAlternateRow", {})
  theme.apply()
  local alt_hl = vim.api.nvim_get_hl(0, { name = "QaeroGridAlternateRow", link = false })
  assert_eq(alt_hl.bg, nil, "transparent background leaves alternating row transparent")

  -- Focused vs inactive winhighlight differs
  local wh_foc = theme.winhighlight(true)
  local wh_in = theme.winhighlight(false)
  assert_true(wh_foc:find("QaeroBorderFocused", 1, true) ~= nil, "focused winhighlight uses QaeroBorderFocused")
  assert_true(wh_in:find("QaeroBorder,", 1, true) ~= nil, "inactive winhighlight uses QaeroBorder")

  vim.o.background = orig_bg
end)

-- 15. Icon registry Nerd Font / pure-ASCII fallback parity & config validation
test("icons have 100% pure-ASCII fallbacks and config.validate catches invalid values safely", function()
  local icons = require("qaero.ui.icons")
  local config = require("qaero.config")
  local nerd, ascii = icons._sets()

  for k, v in pairs(nerd) do
    if type(v) == "string" then
      assert_true(type(ascii[k]) == "string" and #ascii[k] > 0, "missing ASCII fallback for icon: " .. k)
      assert_true(ascii[k]:find("[\128-\255]") == nil, "ASCII fallback must be pure 7-bit ASCII for: " .. k)
    end
  end
  for k, _ in pairs(nerd.kind) do
    assert_true(type(ascii.kind[k]) == "string" and #ascii.kind[k] > 0, "missing ASCII kind fallback: " .. k)
    assert_true(ascii.kind[k]:find("[\128-\255]") == nil, "ASCII kind fallback must be pure ASCII: " .. k)
  end

  local orig_icons = config.options.ui.icons
  config.options.ui.icons = false
  assert_eq(icons.is_ascii(), true, "ui.icons = false enables ASCII fallback")
  assert_eq(icons.get("chevron_down"), "v", "ASCII chevron_down")
  config.options.ui.icons = "ascii"
  assert_eq(icons.is_ascii(), true, "ui.icons = 'ascii' enables ASCII fallback")
  config.options.ui.icons = orig_icons

  local bad = vim.deepcopy(config.defaults)
  bad.ui.layout = "nonexistent"
  bad.ui.presentation = "invalid_pres"
  bad.ui.picker = "unknown_picker"
  bad.results.batch_size = -5
  local warnings = config.validate(bad)
  assert_true(#warnings >= 4, "config.validate reports all invalid fields")
  assert_eq(bad.ui.layout, "studio", "invalid layout falls back to studio")
  assert_eq(bad.ui.presentation, "floating", "invalid presentation falls back to floating")
  assert_eq(bad.ui.picker, "auto", "invalid picker falls back to auto")
  assert_eq(bad.results.batch_size, 100, "invalid batch_size falls back to 100")
end)

-- 16. Adaptive geometry across all 5 layouts and 5 terminal sizes (80x24 .. 200x60)
test("adaptive layout geometry stays valid across 80x24, 100x30, 120x40, 160x50, 200x60 and all 5 layouts", function()
  local layout = require("qaero.ui.layout")
  local sizes = { { 80, 24 }, { 100, 30 }, { 120, 40 }, { 160, 50 }, { 200, 60 } }
  local layouts = { "studio", "editor", "data", "side_by_side", "compare" }

  for _, sz in ipairs(sizes) do
    local cols, lines = sz[1], sz[2]
    for _, lname in ipairs(layouts) do
      local g = layout.compute_geometry(cols, lines, {
        layout = lname,
        mode = "float",
        sidebar_visible = true,
        drawer_visible = (lname == "studio" or lname == "data"),
        sticky_header = true,
        show_header = true,
        show_statusbar = true,
      })
      assert_true(g.outer.width <= cols and g.outer.height <= lines, string.format("outer fits %dx%d (%s)", cols, lines, lname))
      for k, rect in pairs(g) do
        if k ~= "outer" then
          assert_true(rect.width >= 10, string.format("%s width >= 10 at %dx%d (%s)", k, cols, lines, lname))
          assert_true(rect.height >= 1, string.format("%s height >= 1 at %dx%d (%s)", k, cols, lines, lname))
          assert_true(rect.row >= 0 and rect.col >= 0, string.format("%s non-negative origin at %dx%d (%s)", k, cols, lines, lname))
          assert_true(rect.col + rect.width <= cols, string.format("%s fits horizontally at %dx%d (%s)", k, cols, lines, lname))
        end
      end
      if lines >= 30 then
        assert_true(g.header ~= nil and g.statusbar ~= nil, string.format("header & statusbar shown at %dx%d", cols, lines))
      end
    end
  end
end)

-- 17. Repeated layout switching, floating <-> docked presentation, window deletion recovery & focus restoration
test("Studio switches all layouts & floating/docked presentations preserving buffers and recovering from WinClosed", function()
  local config = require("qaero.config")
  local core_state = require("qaero.core.state")
  local workspace = require("qaero.ui.workspace")
  local layout = require("qaero.ui.layout")
  local tabs = require("qaero.editor.tabs")

  local tmp_data = vim.fn.tempname()
  vim.fn.mkdir(tmp_data, "p")
  config.options.engine.data_dir = tmp_data
  core_state._reset_for_test()
  tabs._reset_for_test()
  workspace._reset_for_test()

  local orig_win = vim.api.nvim_get_current_win()
  workspace.open()
  local t1 = tabs.new_tab({ title = "Main SQL", sql = "SELECT 42;" })
  local orig_buf = t1.buf

  for _, lname in ipairs({ "editor", "data", "side_by_side", "compare", "studio" }) do
    assert_eq(workspace.set_layout(lname), true, "switch layout to " .. lname)
    assert_eq(layout.get_state().layout, lname, "state reflects " .. lname)
    assert_true(vim.api.nvim_buf_is_valid(orig_buf), "SQL buffer survived layout switch to " .. lname)
  end

  -- Switch floating -> docked tabpage -> floating without losing tabs or buffers
  assert_eq(workspace.set_presentation("docked"), true, "switched to docked tabpage")
  assert_eq(layout.get_state().presentation, "docked", "presentation is docked")
  assert_eq(layout.get_win("frame"), nil, "docked presentation uses native split borders")
  assert_true(vim.api.nvim_buf_is_valid(orig_buf), "SQL buffer survived docked switch")

  assert_eq(workspace.set_presentation("floating"), true, "switched back to floating")
  assert_eq(layout.get_state().presentation, "floating", "presentation is floating")
  assert_eq(layout.get_win("editor") ~= nil, true, "editor float restored")

  -- Simulate manual `:q` on sidebar window: Studio stays open & recovers cleanly
  local sb_win = layout.get_win("sidebar")
  if sb_win then
    vim.api.nvim_win_close(sb_win, true)
    vim.wait(30, function() return layout.get_state().sidebar_visible == false end)
    assert_eq(layout.is_open(), true, "Studio remains open after sidebar closed")
  end

  workspace.close()
  assert_eq(layout.is_open(), false, "Studio closed cleanly")
  assert_eq(vim.api.nvim_get_current_win(), orig_win, "focus returned to original window")

  tabs._reset_for_test()
  core_state._reset_for_test()
  config.options.engine.data_dir = nil
end)

-- 18. Connection Dashboard & error classification
test("Connection Dashboard renders cleanly and error classifier categorizes connection failures", function()
  local connections = require("qaero.connections")
  local dashboard = require("qaero.connections.dashboard")

  assert_eq(connections.classify_error("dial tcp: lookup bad.host: no such host").category, "DNS failure", "DNS classified")
  assert_eq(connections.classify_error("i/o timeout after 5s").category, "Connection timeout", "timeout classified")
  assert_eq(connections.classify_error("FATAL: password authentication failed for user admin (SQLSTATE 28P01)").category, "Authentication failure", "auth classified")
  assert_eq(connections.classify_error("x509: certificate signed by unknown authority").category, "TLS failure", "TLS classified")
  assert_eq(connections.classify_error("FATAL: database \"nope\" does not exist (3D000)").category, "Invalid database", "invalid db classified")
  assert_eq(connections.classify_error("permission denied for database app (42501)").category, "Permission error", "permission classified")
  -- Must redact secrets even inside error classification!
  local c_err = connections.classify_error("connect postgres://admin:s3cr3tPass@db:5432/app failed")
  assert_true(c_err.message:find("s3cr3tPass", 1, true) == nil, "classified error redacts password")

  local dbuf, dwin = dashboard.open()
  assert_true(vim.api.nvim_buf_is_valid(dbuf) and vim.api.nvim_win_is_valid(dwin), "dashboard opened cleanly")
  local dtext = table.concat(vim.api.nvim_buf_get_lines(dbuf, 0, -1, false), "\n")
  assert_true(dtext:find("Search connections", 1, true) ~= nil, "dashboard exposes connection search")
  assert_true(dtext:find("Q A E R O", 1, true) == nil, "dashboard omits the repeated brand banner")
  assert_true(dtext:find("New connection", 1, true) ~= nil, "dashboard shows New connection action")
  assert_true(dtext:find("Restore workspace", 1, true) ~= nil, "dashboard shows Restore workspace action")
  local search_map = vim.api.nvim_buf_call(dbuf, function() return vim.fn.maparg("/", "n", false, true) end)
  assert_true(search_map.buffer == 1, "search has a dashboard-local shortcut")
  dashboard.close()
  assert_eq(dashboard.is_open(), false, "dashboard closed cleanly")
end)

test("Escape backs through connection views and leaves the startup dashboard open", function()
  local dashboard = require("qaero.connections.dashboard")
  local store = require("qaero.connections.store")
  local parent = vim.api.nvim_get_current_win()
  local original_sync = store.sync
  local original_windows = vim.api.nvim_list_wins()
  local function press(key)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "mx", false)
  end
  local ok, err = pcall(function()
    store.sync = function() end
    local _, dashboard_win = dashboard.open()
    press("<Esc>")
    assert_eq(vim.api.nvim_get_current_win(), dashboard_win, "Escape keeps the startup dashboard visible")

    press("n")
    assert_eq(vim.bo.filetype, "qaero-connection-form")
    local form_win = vim.api.nvim_get_current_win()
    press("<CR>")
    assert_eq(vim.bo.filetype, "qaero-input")
    press("<Esc>")
    assert_eq(vim.api.nvim_get_current_win(), form_win, "Escape cancels only the field editor")
    press("<Esc>")
    assert_eq(vim.api.nvim_get_current_win(), dashboard_win, "new connection returns to Dashboard")

    press("c")
    local manager_win = vim.api.nvim_get_current_win()
    assert_eq(vim.bo.filetype, "qaero-connections")
    press("a")
    assert_eq(vim.bo.filetype, "qaero-connection-form")
    press("<Esc>")
    assert_eq(vim.api.nvim_get_current_win(), manager_win, "form returns to the same manager window")
    press("<Esc>")
    assert_eq(vim.api.nvim_get_current_win(), dashboard_win, "manager returns to Dashboard")

    press("/")
    assert_eq(vim.bo.filetype, "qaero-picker-prompt")
    press("<Esc>")
    assert_eq(vim.api.nvim_get_current_win(), dashboard_win, "picker returns to Dashboard")
    press("q")
    assert_true(not dashboard.is_open(), "q explicitly closes the dashboard")
    assert_eq(vim.api.nvim_get_current_win(), parent, "close restores the original Neovim window")
  end)
  store.sync = original_sync
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if not vim.tbl_contains(original_windows, win) then pcall(vim.api.nvim_win_close, win, true) end
  end
  if not ok then error(err) end
end)

test("history summaries skip comments and identify simple SQL targets", function()
  local summary = require("qaero.history.summary")
  local title, preview = summary.sql('-- schema note\n; /* skip /* inner */ outer */\nSELECT id FROM public."Order.Items"; SELECT 2;')
  assert_eq(title, 'SELECT · public."Order.Items"', "qualified relation preserved")
  assert_eq(preview, 'SELECT id FROM public."Order.Items"', "preview starts at actual SQL and ends at the first statement")
  assert_eq(summary.sql("SELECT * FROM json_each(document)"), "SELECT", "table functions are not labeled as relations")
  assert_eq(summary.sql("WITH data AS (SELECT 1) INSERT INTO orders(id) SELECT * FROM data"), "INSERT · orders", "main statement after a CTE recognized")
  assert_eq(summary.execution({ status = "error", duration_ms = 8 }), "8 ms · Failed", "failure metadata")
end)

-- 19. Action Registry, contextual prioritization, unavailability safety & Picker fuzzy matching
test("Action Registry enforces availability without substitution and Picker fuzzy scores accurately", function()
  local actions = require("qaero.core.actions")
  local picker = require("qaero.ui.picker")
  local results = require("qaero.results")
  local core_state = require("qaero.core.state")
  core_state._reset_for_test()
  results._set_test_state({ result_sets = {} })

  -- Unavailable action MUST return false + reason and NOT execute another action
  local ok, reason = actions.execute("results.filter", { pane = "results", has_results = false })
  assert_eq(ok, false, "results.filter unavailable with no results")
  assert_true(type(reason) == "string" and #reason > 0, "returns clear unavailability reason")

  -- Contextual list prioritizes focused pane first
  local ed_list = actions.list({ pane = "editor", ft = "sql" })
  assert_true(#ed_list > 5, "editor actions listed")
  assert_eq(ed_list[1].category, "Query", "editor palette prioritizes Query actions first")

  -- Fuzzy scorer ranks prefix > substring > subsequence > nil
  local s_pre = picker.fuzzy_score("ord", "orders")
  local s_sub = picker.fuzzy_score("ord", "user_orders")
  local s_seq = picker.fuzzy_score("ord", "o_r_d_e_r")
  local s_nil = picker.fuzzy_score("xyz", "orders")
  assert_true(s_pre and s_sub and s_seq and s_pre > s_sub and s_sub > s_seq, "fuzzy score ranking order")
  assert_eq(s_nil, nil, "non-matching returns nil")
  assert_eq(picker.resolve_backend("native"), "native", "explicit native backend respected")

  -- Optional integrations degrade gracefully when absent
  assert_eq(type(require("qaero.integrations.snacks").is_available()), "boolean", "snacks probe safe")
  assert_eq(type(require("qaero.integrations.telescope").is_available()), "boolean", "telescope probe safe")
  assert_eq(type(require("qaero.integrations.fzf").is_available()), "boolean", "fzf probe safe")
  assert_eq(type(require("qaero.integrations.which_key").is_available()), "boolean", "which-key probe safe")
end)

-- 20. Semantic highlighting, Unicode widths, selection, exact serialization, column management, pinning, compare & Record Inspector
test("Grid semantics, Unicode widths, selection, exact serialization, column prefs, pins & Inspector work", function()
  local renderer = require("qaero.results.renderer")
  local results = require("qaero.results")
  local drawer = require("qaero.results.drawer")
  local core_state = require("qaero.core.state")
  local ui_comp = require("qaero.ui.components")
  core_state._reset_for_test()

  -- Unicode & emoji display width + truncation
  local long_uni = "🚀 こんにちは世界 — very long string value"
  local trunc, did_trunc = ui_comp.truncate_display(long_uni, 14)
  assert_eq(did_trunc, true, "long Unicode truncated")
  assert_true(ui_comp.display_width(trunc) <= 14, "truncated Unicode fits display width <= 14")

  -- Semantic value classification: NULL, empty string, zero, false, date, JSON, binary, FK all distinct
  local cols = {
    { name = "id", data_type = "bigint", kind = "integer" },
    { name = "customer_id", data_type = "bigint", kind = "integer" },
    { name = "name", data_type = "text", kind = "string" },
    { name = "active", data_type = "bool", kind = "boolean" },
    { name = "created_at", data_type = "timestamptz", kind = "timestamp" },
    { name = "meta", data_type = "jsonb", kind = "json" },
    { name = "raw_bin", data_type = "bytea", kind = "binary" },
  }
  local rows = {
    {
      { text = "9223372036854775807", kind = "integer" },
      { text = "42", kind = "integer" },
      { text = "", kind = "string" }, -- empty string (NOT null!)
      { text = "false", kind = "boolean" },
      { text = "2026-12-03T10:00:00Z", kind = "timestamp" },
      { text = '{"tier":"pro"}', kind = "json" },
      { text = "\\xdeadbeef", kind = "binary" },
    },
    {
      { text = "0", kind = "integer" },
      { is_null = true, kind = "null" },
      { text = "Ada │ 🚀 こんにちは", kind = "string" },
      { text = "true", kind = "boolean" },
      { text = "2026-12-04T11:00:00Z", kind = "timestamp" },
      { is_null = true, kind = "null" },
      { is_null = true, kind = "null" },
    },
  }

  local rendered = renderer.render_table(cols, rows, {
    max_cell_width = 24,
    lazy_highlights = true,
    fk_map = { customer_id = true },
    pk_map = { id = true },
    filtered_columns = { [4] = true },
    col_prefs = { hidden = { [7] = true }, frozen = 1 },
  })
  assert_eq(#rendered.vis_cols, 6, "hidden column 7 excluded from visible columns")
  assert_eq(rendered.frozen_count, 1, "frozen column count applied")

  -- Viewport single-line highlight computation covers all semantic groups + selection + cursor cell
  local line1_hls = renderer.compute_line_highlights(rendered, rows, 1, rendered.body_lines[1], {
    cursor_row = 1,
    cursor_vis_col = 2,
    selection = { mode = "rect", r1 = 1, c1 = 1, r2 = 2, c2 = 3 },
  })
  local seen_hls = {}
  for _, h in ipairs(line1_hls) do seen_hls[h.hl] = true end
  assert_true(seen_hls["QaeroValueNumber"], "Number semantic hl")
  assert_true(seen_hls["QaeroValueForeignKey"], "FK semantic hl")
  assert_true(seen_hls["QaeroValueEmptyString"], "EmptyString semantic hl")
  assert_true(seen_hls["QaeroValueBooleanFalse"], "false has a muted semantic highlight")
  assert_true(seen_hls["QaeroValueDate"], "Date semantic hl")
  assert_true(seen_hls["QaeroValueJSON"], "JSON semantic hl")
  assert_true(seen_hls["QaeroGridSelection"], "Selection hl")
  assert_true(seen_hls["QaeroGridCursorCell"], "Cursor cell hl")
  assert_true(seen_hls["QaeroGridFrozenSep"], "Frozen divider hl")
  local header_hls = {}
  for _, h in ipairs(rendered.header_hls) do header_hls[h.hl] = true end
  assert_true(header_hls.QaeroGridPrimaryKey, "PK marked in grid header")
  assert_true(header_hls.QaeroValueForeignKey, "FK marked in grid header")
  assert_true(header_hls.QaeroGridFiltered, "local predicate column marked in grid header")
  local spans = renderer.row_cell_spans(rendered, rendered.body_lines[2])
  local cell = rendered.body_lines[2]:sub(spans[3].byte_start + 1, spans[3].byte_end)
  assert_eq(vim.trim(cell), rows[2][3].text, "Unicode and literal dividers retain accurate cell spans")

  -- Exact serialization preserves full int64 & empty string vs NULL
  local json_out = renderer.serialize_selection(cols, rows, { 1, 3 }, { 1, 2 }, "json")
  assert_true(json_out:find('"9223372036854775807"', 1, true) ~= nil, "lossless int64 preserved in JSON export")
  local csv_out = renderer.serialize_selection(cols, rows, { 1, 3 }, { 1, 2 }, "csv")
  assert_true(csv_out:find("id,name", 1, true) ~= nil, "CSV header included")
  local md_out = renderer.serialize_selection(cols, rows, { 1, 3 }, { 1, 2 }, "markdown")
  assert_true(md_out:find("| id | name |", 1, true) ~= nil, "Markdown table rendered")

  -- Pinning respects bounded cap & marks snapshots historical
  results._set_test_state({
    profile_name = "dev",
    database = "app",
    result_sets = { { statement_index = 0, columns = cols, rows = rows, elapsed_ms = 7, truncated = true } },
  })
  local p1 = results.pin_current("Before")
  local p2 = results.pin_current("After")
  assert_eq(#core_state.list_pins(), 2, "two snapshots pinned")
  assert_eq(p1.historical, true, "pinned snapshot explicitly tagged historical")
  assert_eq(p1.truncated, true, "pinned snapshot preserves truncated flag")
  assert_eq(p2.label, "After", "custom pin label preserved")

  -- Multi-mode Record Inspector: Record, JSON (lossless int64), SQL (refuses fabricated identity for ad-hoc)
  drawer.update(cols, rows[1], 1, { total_rows = 2 })
  drawer.set_mode("json")
  local d_st = drawer._get_state_for_test()
  local j_lines = table.concat(vim.api.nvim_buf_get_lines(d_st.buf, 0, -1, false), "\n")
  assert_true(j_lines:find('"9223372036854775807"', 1, true) ~= nil, "Inspector JSON preserves lossless int64 as string")
  drawer.set_mode("sql")
  local s_lines = table.concat(vim.api.nvim_buf_get_lines(d_st.buf, 0, -1, false), "\n")
  assert_true(s_lines:find("Row identity unavailable", 1, true) ~= nil, "Inspector SQL does not fabricate identity for ad-hoc query")
  drawer.set_mode("record")
end)

-- 21. Expanded workspace persistence v2 + public Lua API compatibility
test("workspace persistence v2 preserves cursor, layout, favorites & prefs safely and public API works", function()
  local qaero = require("qaero")
  local config = require("qaero.config")
  local core_state = require("qaero.core.state")
  local tabs = require("qaero.editor.tabs")

  local tmp_data = vim.fn.tempname()
  vim.fn.mkdir(tmp_data, "p")
  config.options.engine.data_dir = tmp_data
  core_state._reset_for_test()
  tabs._reset_for_test()

  core_state.set_layout("side_by_side")
  core_state.touch_recent_connection("dev")
  core_state.toggle_favorite_connection("dev")
  core_state.set_column_prefs("dev|id:int8", { frozen = 1, widths = { [1] = 12 } })
  local t = tabs.new_tab({ title = "Analysis", profile = "dev", sql = "SELECT 1;\nSELECT 2;\nSELECT 3;" })
  t.cursor = { 3, 2 }
  t.topline = 2
  tabs.save_session()

  -- Verify no result data or credentials in session.json
  local sess_raw = table.concat(vim.fn.readfile(tmp_data .. "/workspace/session.json"), "\n")
  assert_true(sess_raw:find("password", 1, true) == nil, "no credentials persisted")
  assert_true(sess_raw:find("pinned_results", 1, true) == nil, "no result rows persisted")

  -- Simulate restart
  core_state._reset_for_test()
  tabs._reset_for_test()
  local restored = tabs.list()
  assert_eq(core_state.get().layout, "side_by_side", "layout restored")
  assert_eq(core_state.is_favorite_connection("dev"), true, "favorite connection restored")
  assert_eq(core_state.get_column_prefs("dev|id:int8").frozen, 1, "column prefs restored")
  assert_eq(restored[1].cursor, { 3, 2 }, "tab cursor position restored")
  assert_eq(restored[1].topline, 2, "tab topline scroll restored")

  -- Public API shapes
  assert_eq(type(qaero.open), "function", "qaero.open")
  assert_eq(type(qaero.close), "function", "qaero.close")
  assert_eq(type(qaero.toggle), "function", "qaero.toggle")
  assert_eq(type(qaero.menu), "function", "qaero.menu preserved as palette entrypoint")
  assert_eq(type(qaero.actions.open), "function", "qaero.actions.open")
  assert_eq(type(qaero.actions.execute), "function", "qaero.actions.execute")
  assert_eq(type(qaero.workspace.set_layout), "function", "qaero.workspace.set_layout")
  assert_eq(type(qaero.workspace.focus), "function", "qaero.workspace.focus")
  assert_eq(type(qaero.workspace.toggle_panel), "function", "qaero.workspace.toggle_panel")
  assert_eq(type(qaero.workspace.open_file), "function", "qaero.workspace.open_file")
  assert_eq(type(qaero.connections.select), "function", "qaero.connections.select")
  assert_eq(type(qaero.connections.trust_project), "function", "qaero.connections.trust_project")
  assert_eq(type(getmetatable(qaero.connections).__call), "function", "qaero.connections callable for legacy compat")
  assert_eq(type(qaero.results.inspect), "function", "qaero.results.inspect")

  tabs._reset_for_test()
  core_state._reset_for_test()
  config.options.engine.data_dir = nil
end)

-- 22. Regression tests: strict z-index pyramid (>50 above Snacks.explorer), modal native auth picker & masked password input, sidebar width/resize, non-overlapping right_align virtual text
test("z-index pyramid sits above Snacks.explorer (50), modal uses native picker & masked input, and sidebar never overlaps text", function()
  local modal = require("qaero.connections.modal")
  local menu = require("qaero.ui.menu")
  local ui_comp = require("qaero.ui.components")
  local layout = require("qaero.ui.layout")
  local workspace = require("qaero.ui.workspace")
  local core_state = require("qaero.core.state")
  local explorer = require("qaero.explorer")
  local store = require("qaero.connections.store")

  -- 1. Studio backdrop (51), panes (52), and bars (53) sit strictly ABOVE default/Snacks.explorer floats (50)
  workspace.open()
  local bd_w = layout.get_win("backdrop")
  local sb_w = layout.get_win("sidebar")
  local hdr_w = layout.get_win("header")
  if bd_w then
    assert_true((vim.api.nvim_win_get_config(bd_w).zindex or 0) > 50, "studio backdrop zindex > 50 (above Snacks.explorer)")
  end
  if sb_w then
    assert_true((vim.api.nvim_win_get_config(sb_w).zindex or 0) >= 52, "studio pane zindex >= 52 (above backdrop)")
  end
  if hdr_w then
    assert_true((vim.api.nvim_win_get_config(hdr_w).zindex or 0) >= 53, "studio header zindex >= 53 (above panes)")
  end
  workspace.close()

  -- 2. Modal opens at zindex 60 (above Studio 53), with zero overlapping right_align hints
  local mbuf, mwin = modal.open({ on_close = function() end })
  local mcfg = vim.api.nvim_win_get_config(mwin)
  assert_true((mcfg.zindex or 0) >= 60, "connection modal zindex (" .. tostring(mcfg.zindex) .. ") must be >= 60 (above Studio)")

  local m_lines = vim.api.nvim_buf_get_lines(mbuf, 0, -1, false)
  local m_ns = vim.api.nvim_get_namespaces()["qaero_conn_modal"]
  local m_marks = vim.api.nvim_buf_get_extmarks(mbuf, m_ns, 0, -1, { details = true })
  for _, mk in ipairs(m_marks) do
    local d = mk[4] or {}
    if d.virt_text_pos == "right_align" and d.virt_text and d.virt_text[1] then
      local ltxt = m_lines[mk[2] + 1] or ""
      local total_w = ui_comp.display_width(ltxt) + ui_comp.display_width(d.virt_text[1][1])
      assert_true(total_w <= mcfg.width, "modal right_align hint must not overlap line: " .. ltxt)
    end
  end

  -- Trigger <CR> on Password row: MUST NOT call vim.ui.select (prevents fzf-lua warning) and MUST open native picker at zindex >= 80
  local ui_select_called = false
  local orig_ui_select = vim.ui.select
  vim.ui.select = function()
    ui_select_called = true
  end
  local pw_line = nil
  for i, l in ipairs(m_lines) do
    if l:find("Password", 1, true) then
      pw_line = i
      break
    end
  end
  assert_true(pw_line ~= nil, "modal has Password field")
  vim.api.nvim_win_set_cursor(mwin, { pw_line, 2 })
  local wins_before = {}
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    wins_before[w] = true
  end
  local maps = vim.api.nvim_buf_get_keymap(mbuf, "n")
  for _, km in ipairs(maps) do
    if km.lhs == "<CR>" and type(km.callback) == "function" then
      km.callback()
      break
    end
  end
  vim.ui.select = orig_ui_select
  assert_eq(ui_select_called, false, "Password row must not invoke vim.ui.select (avoids fzf-lua warning)")

  local picker_wins = {}
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if not wins_before[w] then
      picker_wins[#picker_wins + 1] = w
      local pcfg = vim.api.nvim_win_get_config(w)
      assert_true((pcfg.zindex or 0) >= 80, "native auth picker zindex must be >= 80 (strictly above modal=60)")
    end
  end
  assert_true(#picker_wins >= 1, "native auth picker opened")
  for _, w in ipairs(picker_wins) do
    pcall(vim.api.nvim_win_close, w, true)
  end
  pcall(vim.api.nvim_win_close, mwin, true)

  -- 3. Native masked password input (ui_comp.input) opens at zindex >= 85 (strictly above modal/menu/picker),
  -- conceals text, preserves special chars like '@', and wipes buffer before close
  local got_secret = nil
  local ibuf, iwin = ui_comp.input({ title = "OS Keychain Password", secret = true }, function(v)
    got_secret = v
  end)
  local iz = vim.api.nvim_win_get_config(iwin).zindex
  assert_true((iz or 0) >= 85, "native floating input zindex (" .. tostring(iz) .. ") must be >= 85 (in front of modals & pickers)")
  assert_eq(vim.wo[iwin].conceallevel, 2, "secret input enables conceallevel=2")
  assert_eq(vim.wo[iwin].concealcursor, "nvic", "secret input masks characters in all modes")
  assert_eq(vim.bo[ibuf].undolevels, -1, "secret input disables undo history")
  vim.api.nvim_buf_set_lines(ibuf, 0, -1, false, { "p@ss#word!42" })
  for _, km in ipairs(vim.api.nvim_buf_get_keymap(ibuf, "n")) do
    if km.lhs == "<CR>" and type(km.callback) == "function" then
      km.callback()
      break
    end
  end
  vim.wait(100, function() return got_secret ~= nil end)
  assert_eq(got_secret, "p@ss#word!42", "secret input delivers exact password including '@' to callback")

  -- 4. Menu opens at zindex 65 (strictly above modal=60 and strictly below input=85)
  local _, menu_win = menu.open_actions("Test", { { key = "a", label = "Action" } })
  local menu_z = vim.api.nvim_win_get_config(menu_win).zindex
  assert_true(menu_z > 60 and menu_z < 80, "menu zindex (" .. tostring(menu_z) .. ") is between modal(60) and picker/input(80+)")
  pcall(vim.api.nvim_win_close, menu_win, true)

  -- 5. Default sidebar width is widened to 40 and interactive resize updates persisted logical state
  core_state._reset_for_test()
  local g160 = layout.compute_geometry(160, 48, { layout = "studio", sidebar_visible = true })
  assert_true(g160.sidebar.width >= 38, "default sidebar inner width >= 38 on 160-col screen (got " .. tostring(g160.sidebar.width) .. ")")
  local before_w = core_state.get().sidebar_width
  assert_eq(before_w, 40, "default logical sidebar_width is 40")
  layout.resize_sidebar(8, 160)
  assert_eq(core_state.get().sidebar_width, 48, "resize_sidebar(+8) widens logical sidebar_width on 160-col screen")
  local g160_wide = layout.compute_geometry(160, 48, { layout = "studio", sidebar_visible = true, sidebar_width = 48 })
  assert_eq(g160_wide.sidebar.width, 46, "widened sidebar geometry honors sidebar_width=48 (inner 46)")
  local exported = core_state.export_persisted()
  assert_eq(exported.sidebar_width, 48, "sidebar_width exported for persistence")
  layout.resize_sidebar(-12, 160)
  assert_eq(core_state.get().sidebar_width, 36, "resize_sidebar(-12) narrows logical sidebar_width")

  -- 6. set_right_virt_text switches cleanly to `eol` instead of overwriting text when window is narrow
  local tbuf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(tbuf, 0, -1, false, { " short", "       very_long_column_name_here" })
  local tns = vim.api.nvim_create_namespace("qaero_test_rvt")
  ui_comp.set_right_virt_text(tbuf, tns, 0, " short", "TEXT ", "QaeroTreeMeta", 30, 2)
  ui_comp.set_right_virt_text(tbuf, tns, 1, "       very_long_column_name_here", "INTEGER? ", "QaeroTreeMeta", 30, 2)
  local marks = vim.api.nvim_buf_get_extmarks(tbuf, tns, 0, -1, { details = true })
  assert_eq(marks[1][4].virt_text_pos, "right_align", "short line uses right_align")
  assert_eq(marks[2][4].virt_text_pos, "eol", "tight line falls back to eol without overwriting text")
  vim.api.nvim_buf_delete(tbuf, { force = true })

  -- 7. Explorer compact indentation + shortened constraint badge (`PRIMARY KEY` -> `PK`)
  local est = explorer._get_state_for_test()
  store.register_ephemeral("pg_test", { driver = "sqlite", path = ":memory:" })
  est.expanded["conn:pg_test"] = true
  est.children["conn:pg_test"] = {
    { id = "col_1", kind = "column", profile = "pg_test", name = "created_at", extra = { data_type = "TEXT", nullable = false } },
    { id = "con_1", kind = "constraint", profile = "pg_test", name = "audit_log_pkey", extra = { type = "PRIMARY KEY" } },
  }
  local ebuf = explorer.ensure_buffer()
  explorer.render()
  local e_ns = vim.api.nvim_get_namespaces()["qaero_explorer"]
  local e_marks = vim.api.nvim_buf_get_extmarks(ebuf, e_ns, 0, -1, { details = true })
  local saw_pk_short = false
  for _, mk in ipairs(e_marks) do
    local d = mk[4] or {}
    if d.virt_text and d.virt_text[1] and d.virt_text[1][1]:find("PK", 1, true) then
      saw_pk_short = true
    end
  end
  assert_eq(saw_pk_short, true, "Explorer shortens PRIMARY KEY constraint badge to PK")
  est.expanded["conn:pg_test"] = nil
  est.children["conn:pg_test"] = nil
  store.remove_ephemeral("pg_test")
  core_state._reset_for_test()
end)

-- 23. :QaeroQuery [all] dispatch & argument/range safety validation
test(":QaeroQuery [all] dispatches statement/selection/buffer and rejects invalid args or range+all", function()
  local commands = require("qaero.commands")
  local editor = require("qaero.editor")

  local orig_cur = editor.execute_current
  local orig_buf = editor.execute_buffer
  local orig_notify = vim.notify

  local calls = {}
  local warnings = {}
  editor.execute_current = function(a)
    calls[#calls + 1] = { fn = "current", args = a }
  end
  editor.execute_buffer = function()
    calls[#calls + 1] = { fn = "buffer" }
  end
  vim.notify = function(msg, lvl)
    warnings[#warnings + 1] = { msg = msg, lvl = lvl }
  end

  local ok, err = pcall(function()
    commands.dispatch("query", { args = "", range = 0 })
    assert_eq(#calls, 1, "no-arg :QaeroQuery executes current statement")
    assert_eq(calls[1].fn, "current", "calls execute_current")

    commands.dispatch("query", { args = "", range = 2, line1 = 1, line2 = 3 })
    assert_eq(#calls, 2, "visual range :'<,'>QaeroQuery executes selection")
    assert_eq(calls[2].fn, "current", "range calls execute_current")

    commands.dispatch("query", { args = "all", range = 0 })
    assert_eq(#calls, 3, ":QaeroQuery all executes full buffer")
    assert_eq(calls[3].fn, "buffer", "calls execute_buffer")

    -- Reject range + all
    commands.dispatch("query", { args = "all", range = 2, line1 = 1, line2 = 2 })
    assert_eq(#calls, 3, "range + all must NOT execute")
    assert_eq(#warnings, 1, "range + all emits warning")
    assert_eq(warnings[1].lvl, vim.log.levels.WARN, "range + all warning level")

    -- Reject unknown argument
    commands.dispatch("query", { args = "everything", range = 0 })
    assert_eq(#calls, 3, "unknown arg must NOT execute")
    assert_eq(#warnings, 2, "unknown arg emits warning")
    assert_eq(warnings[2].lvl, vim.log.levels.WARN, "unknown arg warning level")
  end)

  editor.execute_current = orig_cur
  editor.execute_buffer = orig_buf
  vim.notify = orig_notify
  assert_true(ok, err)
end)

-- 24. Action Registry completeness, SQL file guard, scratch vs tab semantics, results.open guard, context preservation & project trust safety
test("Action Registry enforces SQL file, scratch/tab, results.open, execution context, and live project trust guards", function()
  local actions = require("qaero.core.actions")
  local workspace = require("qaero.ui.workspace")
  local layout = require("qaero.ui.layout")
  local tabs = require("qaero.editor.tabs")
  local editor = require("qaero.editor")
  local explorer = require("qaero.explorer")
  local results = require("qaero.results")
  local store = require("qaero.connections.store")
  local core_state = require("qaero.core.state")
  local config = require("qaero.config")

  -- 1. All new actions registered & zero removed Ex command keymaps
  for _, id in ipairs({
    "workspace.open_file",
    "editor.open_scratch",
    "results.open",
    "connection.quick_connect",
    "connection.delete",
    "connection.trust_project",
  }) do
    assert_true(actions.get(id) ~= nil, "missing registered action: " .. id)
  end

  local retained_ex = {
    [":Qaero"] = true,
    [":QaeroActions"] = true,
    [":QaeroConnect"] = true,
    [":QaeroQuery"] = true,
    [":QaeroExplain"] = true,
    [":QaeroExplain!"] = true,
    [":QaeroCancel"] = true,
    [":QaeroBuild"] = true,
  }
  for _, pane in ipairs({ "global", "editor", "explorer", "results", "inspector", "dashboard", "connections" }) do
    for _, item in ipairs(actions.list({ pane = pane }, { include_unavailable = true })) do
      if type(item.keymap) == "string" and vim.startswith(item.keymap, ":Qaero") then
        assert_true(retained_ex[item.keymap] == true, "stale removed command keymap on " .. item.id .. ": " .. item.keymap)
      end
    end
  end

  -- 2. workspace.open_file restricts to actual file-backed SQL files/buffers
  local tmp_root = vim.fn.tempname()
  vim.fn.mkdir(tmp_root, "p")
  local lua_path = tmp_root .. "/init.lua"
  local sql_path = tmp_root .. "/query.sql"
  vim.fn.writefile({ "return {}" }, lua_path)
  vim.fn.writefile({ "SELECT 1;" }, sql_path)

  local lua_buf = vim.fn.bufadd(lua_path)
  vim.fn.bufload(lua_buf)
  vim.bo[lua_buf].filetype = "lua"
  assert_eq(actions.is_available("workspace.open_file", { buf = lua_buf }), false, "non-SQL file rejected by workspace.open_file")

  local unnamed_sql = vim.api.nvim_create_buf(false, true)
  vim.bo[unnamed_sql].buftype = "nofile"
  vim.bo[unnamed_sql].filetype = "sql"
  assert_eq(actions.is_available("workspace.open_file", { buf = unnamed_sql }), false, "unnamed scratch buffer rejected by workspace.open_file")

  local sql_buf = vim.fn.bufadd(sql_path)
  vim.fn.bufload(sql_buf)
  vim.bo[sql_buf].filetype = "sql"
  assert_eq(actions.is_available("workspace.open_file", { buf = sql_buf }), true, "real .sql file accepted by workspace.open_file")

  -- 3. Scratchpad vs Studio tab semantics
  workspace.close()
  core_state._reset_for_test()
  tabs._reset_for_test()
  assert_eq(actions.is_available("tab.new", { pane = "global" }), false, "tab.new unavailable when Studio is closed")
  assert_eq(actions.is_available("editor.open_scratch", { pane = "global" }), true, "editor.open_scratch available outside Studio")

  local ok_sc = actions.execute("editor.open_scratch", { pane = "global" })
  assert_eq(ok_sc, true, "editor.open_scratch executes outside Studio")
  assert_eq(layout.is_open(), false, "editor.open_scratch does not open Studio")
  local sc_buf = vim.api.nvim_get_current_buf()
  assert_eq(vim.b[sc_buf].qaero_scratch, true, "editor.open_scratch creates standalone scratch buffer")
  pcall(vim.api.nvim_buf_delete, sc_buf, { force = true })

  config.options.engine.data_dir = tmp_root .. "/ws"
  workspace.open()
  assert_eq(actions.is_available("tab.new", { pane = "editor" }), true, "tab.new available when Studio is open")
  local before_tabs = #tabs.list()
  assert_eq(actions.execute("tab.new", { pane = "editor" }), true, "tab.new executes inside Studio")
  assert_eq(#tabs.list(), before_tabs + 1, "tab.new adds a Studio tab")
  -- Running editor.open_scratch while Studio is open minimizes Studio cleanly first
  assert_eq(actions.execute("editor.open_scratch", { pane = "editor" }), true, "editor.open_scratch runs cleanly from open Studio")
  assert_eq(layout.is_open(), false, "Studio minimized before opening standalone scratchpad")
  local sc2 = vim.api.nvim_get_current_buf()
  assert_eq(vim.b[sc2].qaero_scratch, true, "standalone scratchpad buffer created")
  pcall(vim.api.nvim_buf_delete, sc2, { force = true })

  -- 4. results.open availability guard
  results._set_test_state({ status = "idle", result_sets = {} })
  assert_eq(actions.is_available("results.open", { pane = "global", has_results = false, pin_count = 0 }), false, "results.open unavailable when idle outside Studio")
  results._set_test_state({
    status = "completed",
    result_sets = { { columns = { { name = "x" } }, rows = { { { raw = "1", text = "1" } } } } },
  })
  assert_eq(actions.is_available("results.open", { pane = "global", has_results = true, pin_count = 0 }), true, "results.open available when results exist")
  results._set_test_state({ status = "idle", result_sets = {} })

  -- 5. Execution context preservation (originating buffer, cursor, profile, explorer node)
  local sql_a = vim.api.nvim_create_buf(false, true)
  vim.bo[sql_a].filetype = "sql"
  vim.api.nvim_buf_set_lines(sql_a, 0, -1, false, { "SELECT 'a';" })

  local picker_dummy = vim.api.nvim_create_buf(false, true)
  vim.bo[picker_dummy].buftype = "nofile"
  vim.bo[picker_dummy].filetype = "qaero-picker-prompt"

  local captured_ctx = actions.build_context({
    buf = sql_a,
    cursor = { 1, 5 },
    profile = "origin_prof",
    node = { kind = "table", profile = "origin_prof", schema = "public", name = "orders" },
    pane = "editor",
  })

  -- Simulate focus sitting on picker buffer when callback executes
  vim.api.nvim_win_set_buf(0, picker_dummy)
  local orig_exec_cur = editor.execute_current
  local orig_copy_node = explorer.copy_cursor_name
  local got_exec_args, got_copy_node = nil, nil
  editor.execute_current = function(a) got_exec_args = a end
  explorer.copy_cursor_name = function(n) got_copy_node = n end

  local ok_ctx, err_ctx = pcall(function()
    local ok_q = actions.execute("query.execute_statement", captured_ctx)
    assert_eq(ok_q, true, "query.execute_statement executes with captured SQL context")
    assert_eq(got_exec_args.buf, sql_a, "targeted originating SQL buffer, not picker buffer")
    assert_eq(got_exec_args.cursor, { 1, 5 }, "preserved originating cursor")

    local ok_c = actions.execute("explorer.copy_identifier", captured_ctx)
    assert_eq(ok_c, true, "explorer.copy_identifier executes with captured explorer node")
    assert_eq(got_copy_node.name, "orders", "preserved originating explorer node")
  end)
  editor.execute_current = orig_exec_cur
  explorer.copy_cursor_name = orig_copy_node
  assert_true(ok_ctx, err_ctx)

  -- 6. Live project trust availability (ignores stale cached trusted=true) & explicit sync error handling
  local orig_cwd = vim.fn.getcwd()
  local trust_dir = tmp_root .. "/proj"
  vim.fn.mkdir(trust_dir, "p")
  vim.cmd("cd " .. vim.fn.fnameescape(trust_dir))

  local ok_tr, err_tr = pcall(function()
    assert_eq(actions.is_available("connection.trust_project"), false, "trust_project unavailable when no .qaero.json exists")
    vim.fn.writefile({ '{"connections":{"p1":{"driver":"sqlite","path":":memory:"}}}' }, trust_dir .. "/.qaero.json")
    assert_eq(actions.is_available("connection.trust_project"), true, "trust_project available via live upward scan")

    local orig_sync = store.sync
    local orig_prompt = store.prompt_trust_project
    local orig_notify = vim.notify
    local prompted = false
    local saw_err_notify = false
    local cb_res = nil

    store.prompt_trust_project = function(cb)
      prompted = true
      if cb then cb(true) end
    end
    vim.notify = function(msg, lvl)
      if lvl == vim.log.levels.ERROR and tostring(msg):find("Failed to inspect", 1, true) then
        saw_err_notify = true
      end
    end

    -- Sync error must be surfaced explicitly and MUST NOT open trust prompt
    store.sync = function(cb)
      cb({ code = -32000, message = "engine offline" })
    end
    store.trust_project_interactive(function(trusted, serr)
      cb_res = { trusted = trusted, err = serr }
    end)
    assert_eq(prompted, false, "sync error does not open trust prompt")
    assert_eq(saw_err_notify, true, "sync error notifies explicitly")
    assert_eq(cb_res.trusted, false, "callback reports false on sync error")
    assert_true(cb_res.err ~= nil, "callback receives sync error")

    store.sync = orig_sync
    store.prompt_trust_project = orig_prompt
    vim.notify = orig_notify
  end)

  vim.cmd("cd " .. vim.fn.fnameescape(orig_cwd))
  pcall(vim.api.nvim_buf_delete, lua_buf, { force = true })
  pcall(vim.api.nvim_buf_delete, unnamed_sql, { force = true })
  pcall(vim.api.nvim_buf_delete, sql_buf, { force = true })
  pcall(vim.api.nvim_buf_delete, sql_a, { force = true })
  pcall(vim.api.nvim_buf_delete, picker_dummy, { force = true })
  tabs._reset_for_test()
  core_state._reset_for_test()
  config.options.engine.data_dir = nil
  assert_true(ok_tr, err_tr)
end)

-- 25. Keymap customization preservation, disabled mappings & shared command palette
test("ui.keymaps preserves user mappings and the shared command palette uses live shortcuts", function()
  local config = require("qaero.config")
  local actions = require("qaero.core.actions")
  local explorer = require("qaero.explorer")

  -- Pre-install a user mapping on <leader>dd before setup()
  vim.keymap.set("n", "<leader>dd", "<cmd>echo 'user_custom'<cr>", { silent = true, desc = "User custom mapping" })

  local ok, err = pcall(function()
    config.setup({
      ui = {
        keymaps = {
          query = "<leader>qr",
          cancel = false,
        },
      },
    })

    -- User mapping on default <leader>dd is preserved untouched
    local dd_map = vim.fn.maparg("<leader>dd", "n", false, true)
    assert_true(tostring(dd_map.rhs):find("user_custom", 1, true) ~= nil, "pre-existing user mapping on <leader>dd preserved")
    assert_eq(config.get_effective_keymap("toggle"), nil, "toggle does not claim user's <leader>dd")

    -- Customized query keymap reflected in both config and Action Registry
    assert_eq(config.get_effective_keymap("query"), "<leader>qr", "custom query keymap tracked")
    -- Disabled cancel keymap is NOT bound and returns nil
    assert_eq(config.get_effective_keymap("cancel"), nil, "disabled cancel keymap returns nil")
    assert_true(vim.tbl_isempty(vim.fn.maparg("<leader>dx", "n", false, true)), "<leader>dx not bound when disabled")

    local ed_actions = actions.list({ pane = "editor", ft = "sql" }, { include_unavailable = true })
    local by_id = {}
    for _, it in ipairs(ed_actions) do
      by_id[it.id] = it
    end
    assert_eq(by_id["query.execute_statement"].keymap, "<leader>qr", "Action Registry shows custom <leader>qr")
    assert_eq(by_id["query.cancel"].keymap, nil, "Action Registry omits disabled cancel keymap")

    local sql_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[sql_buf].filetype = "sql"
    vim.keymap.set("n", "<leader>ep", "<cmd>QaeroExplain<cr>", { buffer = sql_buf, nowait = true })
    local sql_actions = actions.list({ buf = sql_buf, pane = "editor" }, { include_unavailable = true })
    for _, item in ipairs(sql_actions) do
      if item.id == "query.explain" then
        assert_eq(item.keymap, "<leader>ep", "Action Registry shows the SQL-local Explain shortcut")
      end
    end
    vim.api.nvim_buf_delete(sql_buf, { force = true })

    -- Opening from ? uses the same searchable palette and preserves the origin.
    local ebuf = explorer.ensure_buffer()
    vim.keymap.del("n", "R", { buffer = ebuf })
    local executed
    actions.register({
      id = "test.palette", title = "Palette origin check", category = "Explorer", panes = { "explorer" },
      description = "Verify the captured Explorer buffer.", execute = function(ctx) executed = ctx.buf end,
    })
    local hbuf, hwin = actions.show_help("explorer", { buf = ebuf, pane = "explorer" })
    assert_eq(vim.bo[hbuf].filetype, "qaero-picker-prompt", "help opens the command search prompt")
    assert_eq(vim.bo[hbuf].buftype, "prompt", "completion engines recognize command search as a prompt")
    assert_true(vim.api.nvim_win_is_valid(hwin), "command palette visible")
    local explorer_actions = actions.list({ buf = ebuf, pane = "explorer" }, { only_pane = "explorer", include_unavailable = true })
    for _, item in ipairs(explorer_actions) do
      if item.id == "explorer.refresh" then assert_eq(item.keymap, nil, "removed buffer-local key omitted") end
    end
    vim.api.nvim_buf_set_lines(hbuf, 0, -1, false, { "Palette origin check" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = hbuf })
    for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(hbuf, "n")) do
      if mapping.lhs == "<CR>" then mapping.callback() end
    end
    assert_true(vim.wait(1000, function() return executed == ebuf end), "Enter runs selected command against originating buffer")
    -- Restore explorer buffer cleanly
    pcall(vim.api.nvim_buf_delete, ebuf, { force = true })
  end)

  -- Clean up test global mappings
  for _, lhs in ipairs({
    "<leader>dd",
    "<leader>d:",
    "<leader>dc",
    "<leader>qr",
    "<leader>da",
    "<leader>dn",
    "<leader>ds",
    "<leader>dt",
    "<leader>dr",
    "<leader>dh",
    "<leader>de",
    "<leader>dp",
    "<leader>dx",
  }) do
    pcall(vim.keymap.del, "n", lhs)
    pcall(vim.keymap.del, "v", lhs)
  end
  config._installed_keymaps = {}
  config.setup({ ui = { keymaps = false } })
  assert_true(ok, err)
end)

io.write(string.format("\nLua unit tests finished: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  vim.cmd("cquit 1")
end
vim.cmd("qall!")
