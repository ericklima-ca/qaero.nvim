-- Unified Contextual Action Registry, Searchable Command Palette, and Dynamic Contextual Help.
-- Single source of truth for Qaero actions across Command Palette, Context Menus,
-- Dynamic Help (`?`), Public Lua API (`qaero.actions`), and Picker integrations.

local core_state = require("qaero.core.state")
local picker = require("qaero.ui.picker")
local ui_comp = require("qaero.ui.components")

local M = {}

local registry = {} -- ordered list of action definitions
local by_id = {} -- id -> action definition
local initialized = false

---Register a contextual action (supports user/plugin extensions too).
---@param def table { id: string, title: string, description?: string, category: string, panes?: string[], keymap?: string, hl?: string, available?: fun(ctx: table): (boolean, string|nil), execute: fun(ctx: table) }
function M.register(def)
  if not def or not def.id or not def.execute then
    return
  end
  if by_id[def.id] then
    for i, existing in ipairs(registry) do
      if existing.id == def.id then
        registry[i] = def
        break
      end
    end
  else
    registry[#registry + 1] = def
  end
  by_id[def.id] = def
end

---Detect the active Qaero context (`pane`, `buf`, `win`, `profile`, `has_results`, `pin_count`, etc.).
---@param overrides table|nil
---@return table
function M.build_context(overrides)
  local buf = (overrides and overrides.buf) or vim.api.nvim_get_current_buf()
  local ft = (buf and vim.api.nvim_buf_is_valid(buf)) and vim.bo[buf].filetype or ""
  local pane = overrides and overrides.pane
  if not pane then
    if ft == "qaero-explorer" then
      pane = "explorer"
    elseif ft == "qaero-results" or ft == "qaero-results-header" then
      pane = "results"
    elseif ft == "qaero-drawer" or ft == "qaero-inspector" then
      pane = "inspector"
    elseif ft == "qaero-dashboard" then
      pane = "dashboard"
    elseif ft == "qaero-connections" then
      pane = "connections"
    elseif ft == "sql" then
      pane = "editor"
    else
      local ok_l, layout = pcall(require, "qaero.ui.layout")
      if ok_l and layout.is_open() then
        local ap = layout.get_state().active_pane
        pane = (ap == "sidebar") and "explorer" or ((ap == "drawer") and "inspector" or ap)
      else
        pane = "global"
      end
    end
  end

  local results_mod = package.loaded["qaero.results"]
  local rs = results_mod and results_mod.current_result_set and results_mod.current_result_set() or nil
  local has_rows = rs ~= nil and rs.columns ~= nil and #rs.columns > 0
  local pins = core_state.list_pins()

  local ctx = {
    pane = pane,
    buf = buf,
    ft = ft,
    has_results = has_rows,
    result_set = rs,
    pin_count = #pins,
    layout = core_state.get().layout,
    presentation = core_state.get().presentation,
  }
  if overrides then
    for k, v in pairs(overrides) do
      ctx[k] = v
    end
  end
  return ctx
end

local function pane_priority(def, active_pane)
  if not def.panes or #def.panes == 0 then
    return 3
  end
  for _, p in ipairs(def.panes) do
    if p == active_pane then
      return 1
    end
  end
  for _, p in ipairs(def.panes) do
    if p == "global" then
      return 2
    end
  end
  return 4
end

local function format_active_sql_buffer(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    ui_comp.notify("No SQL buffer focused to format.", vim.log.levels.WARN)
    return
  end
  -- 1. Try conform.nvim if installed
  local ok_conf, conform = pcall(require, "conform")
  if ok_conf and type(conform.format) == "function" then
    local ok = pcall(conform.format, { bufnr = buf, async = true, lsp_fallback = true })
    if ok then
      return
    end
  end
  -- 2. Try attached LSP formatter if any
  local clients = vim.lsp.get_clients and vim.lsp.get_clients({ bufnr = buf, method = "textDocument/formatting" }) or {}
  if #clients > 0 then
    vim.lsp.buf.format({ bufnr = buf, async = true })
    return
  end
  -- 3. Try buffer's formatprg if explicitly configured
  if vim.bo[buf].formatprg and vim.bo[buf].formatprg ~= "" then
    vim.cmd("normal! gggqG")
    return
  end
  ui_comp.notify("No SQL formatter configured (install conform.nvim, an SQL LSP, or set 'formatprg').", vim.log.levels.INFO)
end

local function ensure_builtin_actions()
  if initialized then
    return
  end
  initialized = true

  local reg = M.register

  -- ===== QUERY =====
  reg({
    id = "query.execute_statement",
    title = "Execute current statement",
    description = "Run the SQL statement under the cursor",
    category = "Query",
    panes = { "editor", "global" },
    keymap = "<leader>dq",
    hl = "QaeroConnectionActive",
    available = function(ctx)
      if ctx.pane == "editor" or ctx.ft == "sql" then
        return true
      end
      local tabs = package.loaded["qaero.editor.tabs"]
      if tabs and tabs.current and tabs.current() then
        return true
      end
      return false, "Open or focus a SQL buffer first"
    end,
    execute = function()
      local layout = require("qaero.ui.layout")
      if layout.is_open() and vim.bo[vim.api.nvim_get_current_buf()].filetype ~= "sql" then
        layout.focus("editor")
      end
      require("qaero.editor").execute_current({})
    end,
  })
  reg({
    id = "query.execute_buffer",
    title = "Execute complete SQL buffer",
    description = "Run all statements in the active SQL buffer",
    category = "Query",
    panes = { "editor" },
    keymap = "<leader>da",
    available = function(ctx)
      return ctx.pane == "editor" or ctx.ft == "sql", "Focus a SQL editor buffer first"
    end,
    execute = function()
      require("qaero.editor").execute_buffer()
    end,
  })
  reg({
    id = "query.explain",
    title = "Explain current query",
    description = "Inspect estimated execution plan (non-executing)",
    category = "Query",
    panes = { "editor", "global" },
    keymap = "<leader>dp",
    available = function(ctx)
      return ctx.pane == "editor" or ctx.ft == "sql", "Focus a SQL editor buffer first"
    end,
    execute = function()
      require("qaero.editor").explain({})
    end,
  })
  reg({
    id = "query.explain_analyze",
    title = "Explain Analyze current query",
    description = "Execute statement and capture actual timing plan",
    category = "Query",
    panes = { "editor" },
    keymap = ":QaeroExplain!",
    available = function(ctx)
      return ctx.pane == "editor" or ctx.ft == "sql", "Focus a SQL editor buffer first"
    end,
    execute = function()
      require("qaero.editor").explain({ bang = true })
    end,
  })
  reg({
    id = "query.format",
    title = "Format SQL buffer",
    description = "Format via conform.nvim, attached SQL LSP, or formatprg",
    category = "Query",
    panes = { "editor" },
    available = function(ctx)
      return ctx.pane == "editor" or ctx.ft == "sql", "Focus a SQL editor buffer first"
    end,
    execute = function(ctx)
      format_active_sql_buffer(ctx.buf)
    end,
  })
  reg({
    id = "query.save",
    title = "Save / Star current query",
    description = "Save query tab into Favorites (Saved queries)",
    category = "Query",
    panes = { "editor" },
    keymap = "<leader>dS",
    available = function(ctx)
      return ctx.pane == "editor" or ctx.ft == "sql", "Focus a SQL editor tab first"
    end,
    execute = function()
      require("qaero.editor.tabs").toggle_star()
    end,
  })
  reg({
    id = "query.cancel",
    title = "Cancel active query or export",
    description = "Abort currently running query or streaming export",
    category = "Query",
    panes = { "editor", "results", "global" },
    keymap = "<leader>dx",
    hl = "QaeroStatusWarning",
    available = function()
      return true
    end,
    execute = function()
      require("qaero.editor").cancel()
    end,
  })

  -- ===== WORKSPACE & LAYOUTS =====
  reg({
    id = "workspace.toggle",
    title = "Toggle SQL Studio",
    description = "Open or minimize the integrated Qaero workspace",
    category = "Workspace",
    panes = { "global", "editor", "explorer", "results" },
    keymap = "<M-d>",
    execute = function()
      require("qaero.ui.workspace").toggle()
    end,
  })
  reg({
    id = "workspace.dashboard",
    title = "Open Connection Dashboard",
    description = "Quick-access recent & favorite connections",
    category = "Workspace",
    panes = { "global", "editor", "explorer", "results", "connections" },
    keymap = ":QaeroDashboard",
    execute = function()
      require("qaero.connections.dashboard").open()
    end,
  })
  reg({
    id = "workspace.switch_layout",
    title = "Change workspace layout...",
    description = "Switch between studio, editor, data, side_by_side, compare",
    category = "Workspace",
    panes = { "global", "editor", "explorer", "results", "inspector" },
    keymap = ":QaeroLayout",
    execute = function()
      local layouts = {
        { id = "studio", label = "Studio (Explorer + Editor + Results)", category = "Layout" },
        { id = "editor", label = "Editor Focus (Maximized SQL Editor)", category = "Layout" },
        { id = "data", label = "Data Focus (Compact SQL + Maximized Results)", category = "Layout" },
        { id = "side_by_side", label = "Side-by-Side (SQL Editor | Results)", category = "Layout" },
        { id = "compare", label = "Compare (Pinned Result A | Result B)", category = "Layout" },
      }
      picker.select(layouts, { title = "Select Workspace Layout" }, function(chosen)
        if chosen and chosen.id then
          require("qaero.ui.workspace").set_layout(chosen.id)
        end
      end)
    end,
  })
  reg({
    id = "workspace.layout_studio",
    title = "Layout: Studio (3-pane)",
    category = "Layout",
    panes = { "global" },
    execute = function() require("qaero.ui.workspace").set_layout("studio") end,
  })
  reg({
    id = "workspace.layout_editor",
    title = "Layout: Editor Focus",
    category = "Layout",
    panes = { "global", "editor" },
    execute = function() require("qaero.ui.workspace").set_layout("editor") end,
  })
  reg({
    id = "workspace.layout_data",
    title = "Layout: Data Focus",
    category = "Layout",
    panes = { "global", "results" },
    execute = function() require("qaero.ui.workspace").set_layout("data") end,
  })
  reg({
    id = "workspace.layout_side_by_side",
    title = "Layout: Side-by-Side",
    category = "Layout",
    panes = { "global", "editor", "results" },
    execute = function() require("qaero.ui.workspace").set_layout("side_by_side") end,
  })
  reg({
    id = "workspace.layout_compare",
    title = "Layout: Compare Pinned Results",
    category = "Layout",
    panes = { "global", "results" },
    available = function(ctx)
      return (ctx.pin_count or 0) >= 1, "Pin at least one result set first (`p` in Results)"
    end,
    execute = function()
      require("qaero.results").open_compare()
    end,
  })
  reg({
    id = "workspace.toggle_presentation",
    title = "Toggle Floating / Docked presentation",
    description = "Switch between centered floating overlay and dedicated tabpage splits",
    category = "Workspace",
    panes = { "global", "editor", "explorer", "results" },
    execute = function()
      require("qaero.ui.workspace").toggle_presentation()
    end,
  })
  reg({
    id = "workspace.toggle_explorer",
    title = "Toggle Database Explorer",
    category = "Workspace",
    panes = { "global", "editor", "explorer", "results" },
    keymap = "<C-b>",
    execute = function()
      require("qaero.ui.workspace").toggle_panel("explorer")
    end,
  })
  reg({
    id = "workspace.toggle_maximize",
    title = "Maximize / Restore Floating Studio",
    category = "Workspace",
    panes = { "explorer", "results", "inspector", "global" },
    keymap = "z",
    execute = function()
      require("qaero.ui.workspace").toggle_maximize()
    end,
  })
  reg({
    id = "workspace.toggle_zoom",
    title = "Zoom / Unzoom active pane",
    category = "Workspace",
    panes = { "explorer", "results", "inspector", "global" },
    keymap = "Z",
    execute = function()
      require("qaero.ui.workspace").toggle_zoom()
    end,
  })

  -- ===== TABS =====
  reg({
    id = "tab.new",
    title = "New SQL query tab",
    category = "Tabs",
    panes = { "editor", "explorer", "global" },
    keymap = ":QaeroTabNew",
    execute = function() require("qaero.editor").open_scratch() end,
  })
  reg({
    id = "tab.next",
    title = "Next query tab",
    category = "Tabs",
    panes = { "editor" },
    keymap = "<M-l>",
    execute = function() require("qaero.editor.tabs").next_tab() end,
  })
  reg({
    id = "tab.prev",
    title = "Previous query tab",
    category = "Tabs",
    panes = { "editor" },
    keymap = "<M-h>",
    execute = function() require("qaero.editor.tabs").prev_tab() end,
  })
  reg({
    id = "tab.recent",
    title = "Switch to recent query tab",
    category = "Tabs",
    panes = { "editor" },
    keymap = "<leader>d<Tab>",
    execute = function() require("qaero.editor.tabs").switch_recent() end,
  })
  reg({
    id = "tab.move_left",
    title = "Move query tab left",
    category = "Tabs",
    panes = { "editor" },
    keymap = "<leader>d<",
    execute = function() require("qaero.editor.tabs").move_tab(-1) end,
  })
  reg({
    id = "tab.move_right",
    title = "Move query tab right",
    category = "Tabs",
    panes = { "editor" },
    keymap = "<leader>d>",
    execute = function() require("qaero.editor.tabs").move_tab(1) end,
  })
  reg({
    id = "tab.rename",
    title = "Rename query tab",
    category = "Tabs",
    panes = { "editor" },
    keymap = "<leader>dR",
    execute = function() require("qaero.editor.tabs").rename_tab() end,
  })
  reg({
    id = "tab.cycle_limit",
    title = "Cycle tab display row limit (100 / 1000 / 10000)",
    category = "Tabs",
    panes = { "editor" },
    keymap = "<leader>dL",
    execute = function() require("qaero.editor.tabs").cycle_limit() end,
  })
  reg({
    id = "tab.close",
    title = "Close query tab",
    category = "Tabs",
    panes = { "editor" },
    keymap = "<leader>dW",
    execute = function() require("qaero.editor.tabs").close_tab() end,
  })

  -- ===== CONNECTIONS =====
  reg({
    id = "connection.manager",
    title = "Manage connections",
    description = "Connect, test, add, edit, or delete database profiles",
    category = "Connections",
    panes = { "global", "dashboard", "connections", "explorer", "editor" },
    keymap = "<leader>dc",
    hl = "QaeroConnectionActive",
    execute = function()
      local cur_buf = vim.api.nvim_get_current_buf()
      local bind_buf = (vim.bo[cur_buf].filetype == "sql") and cur_buf or nil
      require("qaero.connections.manager").open({ bind_buf = bind_buf })
    end,
  })
  reg({
    id = "connection.add",
    title = "Add new connection",
    description = "Interactive wizard, URL paste, or project .env import",
    category = "Connections",
    panes = { "dashboard", "connections", "explorer", "global" },
    keymap = ":QaeroAddConnection",
    execute = function()
      require("qaero.connections").add_interactive()
    end,
  })
  reg({
    id = "connection.edit",
    title = "Edit connection profile",
    category = "Connections",
    panes = { "dashboard", "connections", "explorer", "global" },
    execute = function(ctx)
      require("qaero.connections").edit_interactive(ctx.profile)
    end,
  })
  reg({
    id = "connection.test",
    title = "Test connection & TLS",
    category = "Connections",
    panes = { "dashboard", "connections", "explorer" },
    keymap = "t",
    available = function(ctx)
      return (ctx.profile ~= nil) or (#require("qaero.connections").list_configured() > 0), "No configured connections"
    end,
    execute = function(ctx)
      if ctx.profile then
        require("qaero.connections").test(ctx.profile)
      else
        require("qaero.commands").dispatch("test_connection", {})
      end
    end,
  })
  reg({
    id = "connection.disconnect",
    title = "Disconnect active profile",
    category = "Connections",
    panes = { "connections", "explorer", "global" },
    available = function()
      return #require("qaero.connections").list_active() > 0, "No active connections"
    end,
    execute = function(ctx)
      if ctx.profile then
        require("qaero.connections").disconnect(ctx.profile)
      else
        require("qaero.commands").dispatch("disconnect", {})
      end
    end,
  })

  -- ===== EXPLORER =====
  reg({
    id = "explorer.search",
    title = "Search catalog objects (fuzzy)",
    description = "Fuzzy search tables, views, and objects across schemas",
    category = "Explorer",
    panes = { "explorer", "editor", "global" },
    keymap = "<leader>dt",
    execute = function()
      require("qaero.explorer").find_table("")
    end,
  })
  reg({
    id = "explorer.browse",
    title = "Browse table records",
    category = "Explorer",
    panes = { "explorer" },
    keymap = "o",
    available = function(ctx)
      local n = ctx.node or (package.loaded["qaero.explorer"] and require("qaero.explorer").node_at_cursor())
      return n ~= nil and (n.kind == "table" or n.kind == "view" or n.kind == "materialized_view"), "Select a table or view in Explorer"
    end,
    execute = function(ctx)
      local exp = require("qaero.explorer")
      local n = ctx.node or exp.node_at_cursor()
      if n then
        exp.browse_object(n.profile, n.kind, n.schema, n.name)
      end
    end,
  })
  reg({
    id = "explorer.inspect",
    title = "Inspect object metadata & DDL",
    category = "Explorer",
    panes = { "explorer" },
    keymap = "K",
    available = function(ctx)
      local n = ctx.node or (package.loaded["qaero.explorer"] and require("qaero.explorer").node_at_cursor())
      return n ~= nil, "Select an object in Explorer"
    end,
    execute = function()
      require("qaero.explorer").inspect_cursor()
    end,
  })
  reg({
    id = "explorer.copy_identifier",
    title = "Copy qualified identifier",
    category = "Explorer",
    panes = { "explorer" },
    keymap = "y",
    available = function(ctx)
      local n = ctx.node or (package.loaded["qaero.explorer"] and require("qaero.explorer").node_at_cursor())
      return n ~= nil, "Select an object in Explorer"
    end,
    execute = function()
      require("qaero.explorer").copy_cursor_name()
    end,
  })
  reg({
    id = "explorer.generate_sql",
    title = "Generate SQL template (SELECT/INSERT/UPDATE/DELETE)",
    category = "Explorer",
    panes = { "explorer" },
    keymap = "g",
    available = function(ctx)
      local n = ctx.node or (package.loaded["qaero.explorer"] and require("qaero.explorer").node_at_cursor())
      return n ~= nil and (n.kind == "table" or n.kind == "view" or n.kind == "materialized_view"), "Select a table or view in Explorer"
    end,
    execute = function()
      require("qaero.explorer").generate_sql_cursor()
    end,
  })
  reg({
    id = "explorer.refresh",
    title = "Refresh explorer metadata",
    category = "Explorer",
    panes = { "explorer" },
    keymap = "R",
    execute = function()
      require("qaero.explorer").refresh_cursor()
    end,
  })
  reg({
    id = "explorer.widen",
    title = "Widen explorer sidebar",
    category = "Explorer",
    panes = { "explorer" },
    keymap = ">",
    execute = function()
      require("qaero.ui.layout").resize_sidebar(4)
      require("qaero.explorer").render()
    end,
  })
  reg({
    id = "explorer.narrow",
    title = "Narrow explorer sidebar",
    category = "Explorer",
    panes = { "explorer" },
    keymap = "<",
    execute = function()
      require("qaero.ui.layout").resize_sidebar(-4)
      require("qaero.explorer").render()
    end,
  })

  -- ===== RESULTS =====
  reg({
    id = "results.inspect",
    title = "Inspect record / cell",
    category = "Results",
    panes = { "results" },
    keymap = "<CR>",
    available = function(ctx)
      return ctx.has_results, "Run a query that returns rows first"
    end,
    execute = function()
      require("qaero.results").inspect_current()
    end,
  })
  reg({
    id = "results.toggle_inspector",
    title = "Toggle Record Inspector drawer",
    category = "Results",
    panes = { "results", "inspector" },
    keymap = "v",
    execute = function()
      require("qaero.results").toggle_inspector()
    end,
  })
  reg({
    id = "results.filter",
    title = "Filter loaded rows (local SQL predicate or text)",
    category = "Results",
    panes = { "results" },
    keymap = "f",
    available = function(ctx)
      return ctx.has_results, "No tabular results loaded"
    end,
    execute = function()
      require("qaero.results").prompt_filter()
    end,
  })
  reg({
    id = "results.clear_filter",
    title = "Clear local filter",
    category = "Results",
    panes = { "results" },
    keymap = "F",
    available = function(ctx)
      return ctx.result_set ~= nil and ctx.result_set.filter_text ~= nil and ctx.result_set.filter_text ~= "", "No active filter"
    end,
    execute = function()
      require("qaero.results").clear_filter()
    end,
  })
  reg({
    id = "results.sort",
    title = "Sort loaded rows by current column",
    category = "Results",
    panes = { "results" },
    keymap = "s",
    available = function(ctx)
      return ctx.has_results, "No tabular results loaded"
    end,
    execute = function()
      require("qaero.results").sort_current_column()
    end,
  })
  reg({
    id = "results.copy_menu",
    title = "Copy menu (cell / row / col / range / CSV / TSV / JSON / MD)",
    category = "Results",
    panes = { "results" },
    keymap = "y",
    available = function(ctx)
      return ctx.has_results, "No tabular results loaded"
    end,
    execute = function()
      require("qaero.results").open_copy_menu()
    end,
  })
  reg({
    id = "results.columns_manage",
    title = "Manage columns (resize / hide / reorder / freeze / reset)",
    category = "Results",
    panes = { "results" },
    keymap = "c",
    available = function(ctx)
      return ctx.has_results, "No tabular results loaded"
    end,
    execute = function()
      require("qaero.results").open_column_menu()
    end,
  })
  reg({
    id = "results.column_stats",
    title = "Column quick statistics (min / max / avg / nulls / distinct)",
    category = "Results",
    panes = { "results" },
    keymap = "S",
    available = function(ctx)
      return ctx.has_results, "No tabular results loaded"
    end,
    execute = function()
      require("qaero.results").show_column_stats()
    end,
  })
  reg({
    id = "results.pin",
    title = "Pin current result snapshot",
    description = "Retain snapshot in memory for later reference or side-by-side comparison",
    category = "Results",
    panes = { "results" },
    keymap = "p",
    available = function(ctx)
      return ctx.has_results, "No tabular results loaded"
    end,
    execute = function()
      require("qaero.results").pin_current()
    end,
  })
  reg({
    id = "results.view_pins",
    title = "Manage / View pinned result snapshots",
    category = "Results",
    panes = { "results", "global" },
    keymap = "P",
    available = function(ctx)
      return (ctx.pin_count or 0) > 0, "No pinned result snapshots yet"
    end,
    execute = function()
      require("qaero.results").open_pins_menu()
    end,
  })
  reg({
    id = "results.export",
    title = "Export results (CSV / TSV / JSON / Markdown)",
    category = "Results",
    panes = { "results", "global" },
    keymap = "e",
    hl = "QaeroConnectionActive",
    available = function(ctx)
      return ctx.has_results, "No tabular results loaded"
    end,
    execute = function()
      require("qaero.transfer").export_interactive()
    end,
  })
  reg({
    id = "results.fetch_next",
    title = "Fetch next batch of rows from server",
    category = "Results",
    panes = { "results" },
    keymap = "n",
    available = function(ctx)
      return ctx.result_set ~= nil and ctx.result_set.has_more == true, "All available rows already fetched"
    end,
    execute = function()
      require("qaero.results").fetch_next_batch()
    end,
  })
  reg({
    id = "results.jump_column",
    title = "Jump to column...",
    category = "Results",
    panes = { "results" },
    keymap = "gc",
    available = function(ctx)
      return ctx.has_results, "No tabular results loaded"
    end,
    execute = function()
      require("qaero.results").jump_to_column()
    end,
  })

  -- ===== INSPECTOR =====
  reg({
    id = "inspector.mode_record",
    title = "Inspector: Record view",
    category = "Inspector",
    panes = { "inspector" },
    keymap = "1",
    execute = function() require("qaero.results.drawer").set_mode("record") end,
  })
  reg({
    id = "inspector.mode_json",
    title = "Inspector: Pretty JSON view",
    category = "Inspector",
    panes = { "inspector" },
    keymap = "2",
    execute = function() require("qaero.results.drawer").set_mode("json") end,
  })
  reg({
    id = "inspector.mode_sql",
    title = "Inspector: SQL reference view",
    category = "Inspector",
    panes = { "inspector" },
    keymap = "3",
    execute = function() require("qaero.results.drawer").set_mode("sql") end,
  })
  reg({
    id = "inspector.prev_record",
    title = "Inspector: Previous record",
    category = "Inspector",
    panes = { "inspector" },
    keymap = "h",
    execute = function() require("qaero.results.drawer").step_record(-1) end,
  })
  reg({
    id = "inspector.next_record",
    title = "Inspector: Next record",
    category = "Inspector",
    panes = { "inspector" },
    keymap = "l",
    execute = function() require("qaero.results.drawer").step_record(1) end,
  })
  reg({
    id = "inspector.copy_field",
    title = "Inspector: Copy field value",
    category = "Inspector",
    panes = { "inspector" },
    keymap = "y",
    execute = function() require("qaero.results.drawer").copy_field() end,
  })
  reg({
    id = "inspector.copy_record",
    title = "Inspector: Copy full record (JSON)",
    category = "Inspector",
    panes = { "inspector" },
    keymap = "Y",
    execute = function() require("qaero.results.drawer").copy_record() end,
  })
  reg({
    id = "inspector.search_fields",
    title = "Inspector: Search fields",
    category = "Inspector",
    panes = { "inspector" },
    keymap = "/",
    execute = function() require("qaero.results.drawer").search_fields() end,
  })

  -- ===== HISTORY & DIAGNOSTICS =====
  reg({
    id = "app.history",
    title = "Search query history",
    category = "Workspace",
    panes = { "global", "editor", "dashboard" },
    keymap = "<leader>dh",
    execute = function() require("qaero.history").search("") end,
  })
  reg({
    id = "app.health",
    title = "Run Qaero health diagnostics",
    category = "Workspace",
    panes = { "global", "dashboard" },
    keymap = ":checkhealth qaero",
    execute = function() vim.cmd("checkhealth qaero") end,
  })
  reg({
    id = "app.help",
    title = "Show contextual shortcuts help",
    category = "Workspace",
    panes = { "explorer", "results", "inspector", "dashboard", "connections", "global" },
    keymap = "?",
    execute = function(ctx) M.show_help(ctx.pane, ctx) end,
  })
end

---Retrieve a single action definition by ID.
---@param id string
---@return table|nil
function M.get(id)
  ensure_builtin_actions()
  return by_id[id]
end

---Check whether an action is available in `ctx`.
---@param id string
---@param ctx table|nil
---@return boolean, string|nil
function M.is_available(id, ctx)
  ensure_builtin_actions()
  local def = by_id[id]
  if not def then
    return false, "Unknown action: " .. tostring(id)
  end
  ctx = ctx or M.build_context()
  if type(def.available) == "function" then
    local ok, avail, reason = pcall(def.available, ctx)
    if not ok then
      return false, "Availability check error"
    end
    return avail == true, reason
  end
  return true, nil
end

---List registered actions sorted by contextual priority for `ctx`.
---@param ctx table|nil
---@param opts table|nil { include_unavailable?: boolean, only_pane?: string }
---@return table[]
function M.list(ctx, opts)
  ensure_builtin_actions()
  opts = opts or {}
  ctx = M.build_context(ctx)
  local active_pane = opts.only_pane or ctx.pane
  local out = {}

  for idx, def in ipairs(registry) do
    local prio = pane_priority(def, active_pane)
    if (not opts.only_pane) or prio == 1 then
      local avail, reason = M.is_available(def.id, ctx)
      if avail or opts.include_unavailable then
        out[#out + 1] = {
          id = def.id,
          title = def.title,
          label = def.title,
          description = def.description,
          category = def.category,
          keymap = def.keymap,
          meta = avail and (def.keymap or "") or ("(unavailable: " .. (reason or "n/a") .. ")"),
          hl = def.hl,
          available = avail,
          reason = reason,
          _prio = prio,
          _idx = idx,
        }
      end
    end
  end

  table.sort(out, function(a, b)
    if a.available ~= b.available then
      return a.available
    end
    if a._prio ~= b._prio then
      return a._prio < b._prio
    end
    return a._idx < b._idx
  end)

  return out
end

---Execute an action by ID strictly verifying availability first (never substitutes another action!).
---@param id string
---@param ctx table|nil
---@return boolean, string|nil
function M.execute(id, ctx)
  ensure_builtin_actions()
  local def = by_id[id]
  if not def then
    local msg = "Unknown action: " .. tostring(id)
    ui_comp.notify(msg, vim.log.levels.WARN)
    return false, msg
  end
  ctx = M.build_context(ctx)
  local avail, reason = M.is_available(id, ctx)
  if not avail then
    local msg = string.format("%s is unavailable: %s", def.title, reason or "not applicable in current context")
    ui_comp.notify(msg, vim.log.levels.INFO)
    return false, reason
  end
  def.execute(ctx)
  return true, nil
end

---Open the searchable, contextual Qaero Command Palette.
---@param ctx table|nil
function M.open_palette(ctx)
  ensure_builtin_actions()
  local full_ctx = M.build_context(ctx)
  local items = M.list(full_ctx, { include_unavailable = false })
  local pane_lbl = full_ctx.pane and (full_ctx.pane:sub(1, 1):upper() .. full_ctx.pane:sub(2)) or "Workspace"
  picker.select(items, {
    title = "Qaero Actions (" .. pane_lbl .. ")",
    format_item = function(it) return it.title end,
    format_meta = function(it) return it.keymap or "" end,
    format_category = function(it) return it.category or "" end,
  }, function(chosen)
    if chosen and chosen.id then
      M.execute(chosen.id, full_ctx)
    end
  end)
end

---Dynamically build and open Contextual Help (`?`) from the Action Registry for `pane`.
---@param pane string|nil
---@param ctx table|nil
function M.show_help(pane, ctx)
  ensure_builtin_actions()
  local full_ctx = M.build_context(ctx)
  local target_pane = pane or full_ctx.pane or "global"
  local actions = M.list(full_ctx, { only_pane = target_pane, include_unavailable = true })

  -- Group by category preserving registration order
  local by_cat = {}
  local cat_order = {}
  for _, act in ipairs(actions) do
    if act.keymap and act.keymap ~= "" then
      local cat = act.category or "Actions"
      if not by_cat[cat] then
        by_cat[cat] = {}
        cat_order[#cat_order + 1] = cat
      end
      by_cat[cat][#by_cat[cat] + 1] = {
        key = act.keymap,
        label = act.title,
        desc = act.available and act.description or ("(" .. (act.reason or "unavailable") .. ")"),
        hl = act.available and act.hl or "QaeroMuted",
        action = act.available and function() M.execute(act.id, full_ctx) end or nil,
      }
    end
  end

  local sections = {}
  for _, cat in ipairs(cat_order) do
    sections[#sections + 1] = { title = cat:upper(), items = by_cat[cat] }
  end

  -- Append universal pane navigation section
  sections[#sections + 1] = {
    title = "WORKSPACE NAVIGATION",
    items = {
      { key = "<C-h/j/k/l>", label = "Move focus between Studio panes" },
      { key = "<C-b>", label = "Toggle Database Explorer", action = function() require("qaero.ui.workspace").toggle_panel("explorer") end },
      { key = "a", label = "Open searchable Contextual Action Palette", action = function() M.open_palette(full_ctx) end },
      { key = "q", label = "Hide Studio or close active popup" },
    },
  }

  local title_pane = target_pane:sub(1, 1):upper() .. target_pane:sub(2)
  require("qaero.ui.menu").show_help(title_pane .. " Help", sections, "Generated dynamically from active actions · <CR> runs available action")
end

---Reset registry (for unit tests).
function M._reset_for_test()
  registry = {}
  by_id = {}
  initialized = false
end

return M
