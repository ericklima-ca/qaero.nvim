-- Unified Contextual Action Registry, Searchable Command Palette, and Dynamic Contextual Help.
-- Single source of truth for Qaero actions across Command Palette, Context Menus,
-- Dynamic Help (`?`), Public Lua API (`qaero.actions`), Opt-in Keymaps, and Picker integrations.

local config = require("qaero.config")
local core_state = require("qaero.core.state")
local picker = require("qaero.ui.picker")
local ui_comp = require("qaero.ui.components")

local M = {}

local registry = {} -- ordered list of action definitions
local by_id = {} -- id -> action definition
local initialized = false

---Register a contextual action (supports user/plugin extensions too).
---@param def table { id: string, title: string, description?: string, category: string, panes?: string[], keymap?: string, pane_keymaps?: table<string, string>, keymap_opt?: string, cmd_hint?: string, hl?: string, available?: fun(ctx: table): (boolean, string|nil), execute: fun(ctx: table) }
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

local function is_studio_open()
  local ok_l, layout = pcall(require, "qaero.ui.layout")
  return ok_l and layout.is_open() == true
end

local function is_sql_buf(ctx)
  if ctx.buf and vim.api.nvim_buf_is_valid(ctx.buf) then
    return vim.bo[ctx.buf].filetype == "sql"
  end
  return ctx.ft == "sql"
end

local function resolve_sql_target(ctx)
  if is_sql_buf(ctx) then
    return ctx.buf, ctx.win, ctx.cursor
  end
  if is_studio_open() then
    local tabs = package.loaded["qaero.editor.tabs"]
    local cur_tab = tabs and tabs.current and tabs.current() or nil
    if cur_tab and cur_tab.buf and vim.api.nvim_buf_is_valid(cur_tab.buf) then
      local ed_win = require("qaero.ui.layout").get_win("editor")
      return cur_tab.buf, ed_win, nil
    end
  end
  return nil, nil, nil
end

local function explorer_node(ctx)
  if ctx.node ~= nil then
    return ctx.node
  end
  if ctx.pane == "explorer" and package.loaded["qaero.explorer"] then
    return require("qaero.explorer").node_at_cursor()
  end
  return nil
end

local function is_relation_node(n)
  return n ~= nil and (n.kind == "table" or n.kind == "view" or n.kind == "materialized_view")
end

local function has_active_studio_tab(ctx)
  if not is_studio_open() then
    return false
  end
  local tabs = package.loaded["qaero.editor.tabs"]
  if not tabs then
    return false
  end
  if ctx.tab_id and tabs.find_by_id then
    if tabs.find_by_id(ctx.tab_id) ~= nil then
      return true
    end
  end
  return tabs.current and tabs.current() ~= nil
end

local function find_win_for_buf(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  local cur = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_is_valid(cur) and vim.api.nvim_win_get_buf(cur) == buf then
    return cur
  end
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == buf then
      return w
    end
  end
  return nil
end

---Detect and snapshot the active Qaero execution context (`pane`, `buf`, `win`, `cursor`,
---`tab_id`, `profile`, `node`, `has_results`, `pin_count`, etc.).
---@param overrides table|nil
---@return table
function M.build_context(overrides)
  local win
  if overrides and overrides.win and vim.api.nvim_win_is_valid(overrides.win) then
    win = overrides.win
  elseif overrides and overrides.buf then
    win = find_win_for_buf(overrides.buf)
  else
    win = vim.api.nvim_get_current_win()
  end

  local buf = (overrides and overrides.buf)
    or ((win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_buf(win) or vim.api.nvim_get_current_buf())
  local buf_valid = buf ~= nil and vim.api.nvim_buf_is_valid(buf)
  local ft = buf_valid and vim.bo[buf].filetype or ""
  local buf_name = buf_valid and vim.api.nvim_buf_get_name(buf) or ""

  local cursor = overrides and overrides.cursor
  if type(cursor) ~= "table" and win and vim.api.nvim_win_is_valid(win) and buf_valid and vim.api.nvim_win_get_buf(win) == buf then
    local ok_cur, pos = pcall(vim.api.nvim_win_get_cursor, win)
    if ok_cur then
      cursor = pos
    end
  end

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

  local tab_id = (overrides and overrides.tab_id) or (buf_valid and vim.b[buf].qaero_tab_id or nil)

  local node = overrides and overrides.node
  if node == nil and pane == "explorer" and package.loaded["qaero.explorer"] then
    node = require("qaero.explorer").node_at_cursor()
  end

  local profile = overrides and overrides.profile
  if profile == nil then
    if node and node.profile then
      profile = node.profile
    elseif buf_valid and package.loaded["qaero.connections"] then
      profile = require("qaero.connections").get_buffer_profile(buf)
    end
  end

  local results_mod = package.loaded["qaero.results"]
  local rs = results_mod and results_mod.current_result_set and results_mod.current_result_set() or nil
  local has_rows = rs ~= nil and rs.columns ~= nil and #rs.columns > 0
  local pins = core_state.list_pins()

  local ctx = {
    pane = pane,
    buf = buf,
    win = win,
    cursor = cursor,
    ft = ft,
    buf_name = buf_name,
    tab_id = tab_id,
    node = node,
    profile = profile,
    studio_open = is_studio_open(),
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

local function normalize_lhs_key(lhs)
  if type(lhs) ~= "string" or lhs == "" then
    return nil
  end
  return vim.api.nvim_replace_termcodes(lhs, true, true, true)
end

local function collect_buf_keymaps(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  local set = {}
  for _, km in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
    local k = normalize_lhs_key(km.lhs)
    if k then
      set[k] = km
    end
  end
  return set
end

---Resolve the effective shortcut for an action in `active_pane` and `ctx`,
---respecting user-customized/disabled global mappings and live buffer-local bindings.
---@param def table
---@param active_pane string
---@param ctx table
---@param buf_keymaps table|nil
---@return string|nil
local function resolve_keymap(def, active_pane, ctx, buf_keymaps)
  -- 1. Buffer-local pane shortcut (verified against live buffer keymaps when inspecting that pane's buffer)
  local pane_lhs = def.pane_keymaps and def.pane_keymaps[active_pane] or nil
  if pane_lhs then
    if buf_keymaps then
      local norm = normalize_lhs_key(pane_lhs)
      if norm and buf_keymaps[norm] then
        return pane_lhs
      end
      -- Buffer-local binding was removed/disabled by the user; fall through to global check
    else
      return pane_lhs
    end
  end

  -- 2. Global opt-in / user-defined mapping (never fabricates unmapped defaults)
  if def.keymap_opt or def.cmd_hint then
    local eff = config.get_effective_keymap(def.keymap_opt or "", def.cmd_hint)
    if eff and eff ~= "" then
      return eff
    end
  end

  -- 3. Explicit static hint (e.g. `:QaeroExplain!`, `:checkhealth qaero`, or user-registered action keymap)
  if type(def.keymap) == "string" and def.keymap ~= "" then
    return def.keymap
  end

  return nil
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

local function format_active_sql_buffer(buf, win)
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
    local target_win = (win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf)
        and win
      or find_win_for_buf(buf)
    if target_win then
      vim.api.nvim_win_call(target_win, function()
        vim.cmd("normal! gggqG")
      end)
      return
    end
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
    keymap_opt = "query",
    cmd_hint = "qaeroquery",
    hl = "QaeroConnectionActive",
    available = function(ctx)
      local target_buf = resolve_sql_target(ctx)
      return target_buf ~= nil, "Open or focus a SQL buffer first"
    end,
    execute = function(ctx)
      local target_buf, target_win, target_cursor = resolve_sql_target(ctx)
      if not target_buf then
        return
      end
      require("qaero.editor").execute_current({
        buf = target_buf,
        win = target_win,
        cursor = target_cursor,
      })
    end,
  })
  reg({
    id = "query.execute_buffer",
    title = "Execute complete SQL buffer",
    description = "Run all statements in the active SQL buffer",
    category = "Query",
    panes = { "editor" },
    keymap_opt = "query_all",
    cmd_hint = "qaeroquery all",
    available = function(ctx)
      return is_sql_buf(ctx), "Focus a SQL editor buffer first"
    end,
    execute = function(ctx)
      require("qaero.editor").execute_buffer({ buf = ctx.buf })
    end,
  })
  reg({
    id = "query.explain",
    title = "Explain current query",
    description = "Inspect estimated execution plan (non-executing)",
    category = "Query",
    panes = { "editor", "global" },
    keymap_opt = "explain",
    cmd_hint = "qaeroexplain",
    available = function(ctx)
      return is_sql_buf(ctx), "Focus a SQL editor buffer first"
    end,
    execute = function(ctx)
      require("qaero.editor").explain({
        buf = ctx.buf,
        win = ctx.win,
        cursor = ctx.cursor,
      })
    end,
  })
  reg({
    id = "query.explain_analyze",
    title = "Explain Analyze current query",
    description = "Execute statement and capture actual timing plan",
    category = "Query",
    panes = { "editor" },
    cmd_hint = "qaeroexplain!",
    keymap = ":QaeroExplain!",
    available = function(ctx)
      return is_sql_buf(ctx), "Focus a SQL editor buffer first"
    end,
    execute = function(ctx)
      require("qaero.editor").explain({
        buf = ctx.buf,
        win = ctx.win,
        cursor = ctx.cursor,
        bang = true,
      })
    end,
  })
  reg({
    id = "query.format",
    title = "Format SQL buffer",
    description = "Format via conform.nvim, attached SQL LSP, or formatprg",
    category = "Query",
    panes = { "editor" },
    available = function(ctx)
      return is_sql_buf(ctx), "Focus a SQL editor buffer first"
    end,
    execute = function(ctx)
      format_active_sql_buffer(ctx.buf, ctx.win)
    end,
  })
  reg({
    id = "query.save",
    title = "Save / Star current query",
    description = "Save Studio SQL tab into Favorites (Saved queries)",
    category = "Query",
    panes = { "editor" },
    pane_keymaps = { editor = "<leader>dS" },
    available = function(ctx)
      return has_active_studio_tab(ctx), "Open a SQL tab in SQL Studio first"
    end,
    execute = function(ctx)
      require("qaero.editor.tabs").toggle_star(ctx.tab_id)
    end,
  })
  reg({
    id = "query.cancel",
    title = "Cancel active query or export",
    description = "Abort currently running query or streaming export",
    category = "Query",
    panes = { "editor", "results", "global" },
    keymap_opt = "cancel",
    cmd_hint = "qaerocancel",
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
    keymap_opt = "toggle",
    cmd_hint = "qaero",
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
    execute = function()
      require("qaero.connections.dashboard").open()
    end,
  })
  reg({
    id = "workspace.open_file",
    title = "Open current SQL file in Studio",
    description = "Load the active file-backed SQL buffer into a Studio tab",
    category = "Workspace",
    panes = { "global", "editor" },
    available = function(ctx)
      local ws = require("qaero.ui.workspace")
      if not ws.is_sql_file_buffer(ctx.buf) then
        return false, "Focus a file-backed SQL buffer (.sql) first"
      end
      return true
    end,
    execute = function(ctx)
      require("qaero.ui.workspace").open_current_file(ctx.buf)
    end,
  })
  reg({
    id = "workspace.switch_layout",
    title = "Change workspace layout...",
    description = "Switch between studio, editor, data, side_by_side, compare",
    category = "Workspace",
    panes = { "global", "editor", "explorer", "results", "inspector" },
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
    panes = { "global", "editor", "explorer", "results", "inspector" },
    pane_keymaps = {
      editor = "<C-b>",
      explorer = "<C-b>",
      results = "<C-b>",
      inspector = "<C-b>",
    },
    keymap_opt = "explorer",
    execute = function()
      require("qaero.ui.workspace").toggle_panel("explorer")
    end,
  })
  reg({
    id = "workspace.toggle_maximize",
    title = "Maximize / Restore Floating Studio",
    category = "Workspace",
    panes = { "explorer", "results", "inspector", "global" },
    pane_keymaps = {
      explorer = "z",
      results = "z",
      inspector = "z",
    },
    execute = function()
      require("qaero.ui.workspace").toggle_maximize()
    end,
  })
  reg({
    id = "workspace.toggle_zoom",
    title = "Zoom / Unzoom active pane",
    category = "Workspace",
    panes = { "explorer", "results", "inspector", "global" },
    pane_keymaps = {
      explorer = "Z",
      results = "Z",
      inspector = "Z",
    },
    execute = function()
      require("qaero.ui.workspace").toggle_zoom()
    end,
  })

  -- ===== TABS & SCRATCHPAD =====
  reg({
    id = "tab.new",
    title = "New Studio SQL tab",
    description = "Create a new persisted SQL tab inside SQL Studio",
    category = "Tabs",
    panes = { "editor", "explorer", "results", "inspector" },
    pane_keymaps = {
      editor = "<leader>dN",
      explorer = "n",
    },
    available = function()
      return is_studio_open(), "Open SQL Studio first (:Qaero)"
    end,
    execute = function(ctx)
      local tabs = require("qaero.editor.tabs")
      tabs.new_tab(ctx.profile and { profile = ctx.profile } or nil)
      require("qaero.ui.layout").focus("editor")
    end,
  })
  reg({
    id = "editor.open_scratch",
    title = "Open standalone SQL scratchpad",
    description = "Create a standalone SQL buffer outside SQL Studio",
    category = "Tabs",
    panes = { "global", "editor", "explorer" },
    keymap_opt = "scratch",
    execute = function(ctx)
      require("qaero.editor").open_scratch({
        force_split = true,
        profile = ctx.profile,
      })
    end,
  })
  reg({
    id = "tab.next",
    title = "Next query tab",
    category = "Tabs",
    panes = { "editor" },
    pane_keymaps = { editor = "<M-l>" },
    available = function(ctx)
      return has_active_studio_tab(ctx), "Open SQL Studio first (:Qaero)"
    end,
    execute = function() require("qaero.editor.tabs").next_tab() end,
  })
  reg({
    id = "tab.prev",
    title = "Previous query tab",
    category = "Tabs",
    panes = { "editor" },
    pane_keymaps = { editor = "<M-h>" },
    available = function(ctx)
      return has_active_studio_tab(ctx), "Open SQL Studio first (:Qaero)"
    end,
    execute = function() require("qaero.editor.tabs").prev_tab() end,
  })
  reg({
    id = "tab.recent",
    title = "Switch to recent query tab",
    category = "Tabs",
    panes = { "editor" },
    pane_keymaps = { editor = "<leader>d<Tab>" },
    available = function(ctx)
      return has_active_studio_tab(ctx), "Open SQL Studio first (:Qaero)"
    end,
    execute = function() require("qaero.editor.tabs").switch_recent() end,
  })
  reg({
    id = "tab.move_left",
    title = "Move query tab left",
    category = "Tabs",
    panes = { "editor" },
    pane_keymaps = { editor = "<leader>d<" },
    available = function(ctx)
      return has_active_studio_tab(ctx), "Open SQL Studio first (:Qaero)"
    end,
    execute = function() require("qaero.editor.tabs").move_tab(-1) end,
  })
  reg({
    id = "tab.move_right",
    title = "Move query tab right",
    category = "Tabs",
    panes = { "editor" },
    pane_keymaps = { editor = "<leader>d>" },
    available = function(ctx)
      return has_active_studio_tab(ctx), "Open SQL Studio first (:Qaero)"
    end,
    execute = function() require("qaero.editor.tabs").move_tab(1) end,
  })
  reg({
    id = "tab.rename",
    title = "Rename query tab",
    category = "Tabs",
    panes = { "editor" },
    pane_keymaps = { editor = "<leader>dR" },
    available = function(ctx)
      return has_active_studio_tab(ctx), "Open SQL Studio first (:Qaero)"
    end,
    execute = function(ctx) require("qaero.editor.tabs").rename_tab(ctx.tab_id) end,
  })
  reg({
    id = "tab.cycle_limit",
    title = "Cycle tab display row limit (100 / 1000 / 10000)",
    category = "Tabs",
    panes = { "editor" },
    pane_keymaps = { editor = "<leader>dL" },
    available = function(ctx)
      return has_active_studio_tab(ctx), "Open SQL Studio first (:Qaero)"
    end,
    execute = function(ctx) require("qaero.editor.tabs").cycle_limit(ctx.tab_id) end,
  })
  reg({
    id = "tab.close",
    title = "Close query tab",
    category = "Tabs",
    panes = { "editor" },
    pane_keymaps = { editor = "<leader>dW" },
    available = function(ctx)
      return has_active_studio_tab(ctx), "Open SQL Studio first (:Qaero)"
    end,
    execute = function(ctx) require("qaero.editor.tabs").close_tab(ctx.tab_id) end,
  })

  -- ===== CONNECTIONS =====
  reg({
    id = "connection.manager",
    title = "Manage connections",
    description = "Connect, test, add, edit, or delete database profiles",
    category = "Connections",
    panes = { "global", "dashboard", "connections", "explorer", "editor" },
    pane_keymaps = {
      dashboard = "c",
      explorer = "M",
    },
    keymap_opt = "connect",
    cmd_hint = "qaeroconnect",
    hl = "QaeroConnectionActive",
    execute = function(ctx)
      local bind_buf = is_sql_buf(ctx) and ctx.buf or nil
      require("qaero.connections.manager").open({ bind_buf = bind_buf })
    end,
  })
  reg({
    id = "connection.quick_connect",
    title = "Quick-connect URL or SQLite path",
    description = "Connect ephemerally via postgres://, sqlite://, .db path, or :memory:",
    category = "Connections",
    panes = { "global", "dashboard", "connections", "explorer", "editor" },
    pane_keymaps = { connections = "u" },
    execute = function(ctx)
      local bind_buf = is_sql_buf(ctx) and ctx.buf or nil
      require("qaero.connections.manager").quick_connect_prompt(bind_buf)
    end,
  })
  reg({
    id = "connection.add",
    title = "Add new connection",
    description = "Interactive wizard, URL paste, or project .env import",
    category = "Connections",
    panes = { "dashboard", "connections", "explorer", "global" },
    pane_keymaps = {
      dashboard = "n",
      connections = "a",
      explorer = "a",
    },
    execute = function(ctx)
      local bind_buf = is_sql_buf(ctx) and ctx.buf or nil
      require("qaero.connections").add_interactive({ bind_buf = bind_buf })
    end,
  })
  reg({
    id = "connection.edit",
    title = "Edit connection profile",
    category = "Connections",
    panes = { "dashboard", "connections", "explorer", "global" },
    pane_keymaps = {
      dashboard = "e",
      connections = "e",
      explorer = "e",
    },
    available = function(ctx)
      return (ctx.profile ~= nil) or (#require("qaero.connections").list_configured() > 0), "No configured connections"
    end,
    execute = function(ctx)
      require("qaero.connections").edit_interactive(ctx.profile)
    end,
  })
  reg({
    id = "connection.delete",
    title = "Delete connection profile",
    description = "Remove a saved user, project, or ephemeral connection profile",
    category = "Connections",
    panes = { "dashboard", "connections", "explorer", "global" },
    pane_keymaps = {
      connections = "D",
      explorer = "D",
    },
    available = function(ctx)
      local conns = require("qaero.connections")
      if ctx.profile then
        local cfg = conns.get_profile_config(ctx.profile)
        if cfg and cfg._source ~= "config" then
          return true
        end
      end
      return #conns.list_deletable() > 0, "No saved/project/session connections to delete"
    end,
    execute = function(ctx)
      require("qaero.connections").delete_interactive(ctx.profile)
    end,
  })
  reg({
    id = "connection.test",
    title = "Test connection & TLS",
    category = "Connections",
    panes = { "dashboard", "connections", "explorer" },
    pane_keymaps = {
      dashboard = "t",
      connections = "t",
      explorer = "t",
    },
    available = function(ctx)
      return (ctx.profile ~= nil) or (#require("qaero.connections").list_configured() > 0), "No configured connections"
    end,
    execute = function(ctx)
      require("qaero.connections").test_interactive(ctx.profile)
    end,
  })
  reg({
    id = "connection.disconnect",
    title = "Disconnect active profile",
    category = "Connections",
    panes = { "connections", "explorer", "global" },
    pane_keymaps = {
      connections = "x",
      explorer = "x",
    },
    available = function(ctx)
      local conns = require("qaero.connections")
      if ctx.profile and conns.get_active(ctx.profile) then
        return true
      end
      return #conns.list_active() > 0, "No active connections"
    end,
    execute = function(ctx)
      require("qaero.connections").disconnect_interactive(ctx.profile)
    end,
  })
  reg({
    id = "connection.trust_project",
    title = "Trust project .qaero.json",
    description = "Sync and explicitly approve project-local database profiles",
    category = "Connections",
    panes = { "global", "dashboard", "connections", "explorer" },
    pane_keymaps = { connections = "T" },
    hl = "QaeroStatusWarning",
    available = function()
      -- Always perform a live upward filesystem check rather than trusting cached project status,
      -- so directory changes and edits to .qaero.json are never masked by stale state.
      local found = require("qaero.connections.store").find_project_file()
      return found ~= nil, "No .qaero.json found in current directory or parents"
    end,
    execute = function()
      require("qaero.connections.store").trust_project_interactive()
    end,
  })

  -- ===== EXPLORER =====
  reg({
    id = "explorer.search",
    title = "Search catalog objects (fuzzy)",
    description = "Fuzzy search tables, views, and objects across schemas",
    category = "Explorer",
    panes = { "explorer", "editor", "global" },
    pane_keymaps = { explorer = "f" },
    keymap_opt = "find_table",
    execute = function()
      require("qaero.explorer").find_table("")
    end,
  })
  reg({
    id = "explorer.browse",
    title = "Browse table records",
    category = "Explorer",
    panes = { "explorer" },
    pane_keymaps = { explorer = "o" },
    available = function(ctx)
      return is_relation_node(explorer_node(ctx)), "Select a table or view in Explorer"
    end,
    execute = function(ctx)
      local n = explorer_node(ctx)
      if n then
        require("qaero.explorer").browse_object(n.profile, n.kind, n.schema, n.name)
      end
    end,
  })
  reg({
    id = "explorer.inspect",
    title = "Inspect object metadata & DDL",
    category = "Explorer",
    panes = { "explorer" },
    pane_keymaps = { explorer = "K" },
    available = function(ctx)
      return explorer_node(ctx) ~= nil, "Select an object in Explorer"
    end,
    execute = function(ctx)
      require("qaero.explorer").inspect_cursor(explorer_node(ctx))
    end,
  })
  reg({
    id = "explorer.copy_identifier",
    title = "Copy qualified identifier",
    category = "Explorer",
    panes = { "explorer" },
    pane_keymaps = { explorer = "y" },
    available = function(ctx)
      return explorer_node(ctx) ~= nil, "Select an object in Explorer"
    end,
    execute = function(ctx)
      require("qaero.explorer").copy_cursor_name(explorer_node(ctx))
    end,
  })
  reg({
    id = "explorer.generate_sql",
    title = "Generate SQL template (SELECT/INSERT/UPDATE/DELETE)",
    category = "Explorer",
    panes = { "explorer" },
    pane_keymaps = { explorer = "g" },
    available = function(ctx)
      return is_relation_node(explorer_node(ctx)), "Select a table or view in Explorer"
    end,
    execute = function(ctx)
      require("qaero.explorer").generate_sql_cursor(explorer_node(ctx))
    end,
  })
  reg({
    id = "explorer.refresh",
    title = "Refresh explorer metadata",
    category = "Explorer",
    panes = { "explorer" },
    pane_keymaps = { explorer = "R" },
    execute = function(ctx)
      require("qaero.explorer").refresh_cursor(explorer_node(ctx))
    end,
  })
  reg({
    id = "explorer.widen",
    title = "Widen explorer sidebar",
    category = "Explorer",
    panes = { "explorer" },
    pane_keymaps = { explorer = ">" },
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
    pane_keymaps = { explorer = "<" },
    execute = function()
      require("qaero.ui.layout").resize_sidebar(-4)
      require("qaero.explorer").render()
    end,
  })

  -- ===== RESULTS =====
  reg({
    id = "results.open",
    title = "Focus Results pane",
    description = "Focus the active query results, explain plan, messages, or runs pane",
    category = "Results",
    panes = { "global", "editor", "explorer", "inspector" },
    keymap_opt = "results",
    available = function(ctx)
      if ctx.has_results or (ctx.pin_count or 0) > 0 then
        return true
      end
      if is_studio_open() then
        local layout = require("qaero.ui.layout")
        if layout.get_win("results_body") ~= nil then
          return true
        end
      end
      local results_mod = package.loaded["qaero.results"]
      if results_mod and results_mod.get_state then
        local st = results_mod.get_state()
        if
          (st.win and vim.api.nvim_win_is_valid(st.win))
          or st.status == "running"
          or st.status == "streaming"
          or st.status == "error"
          or st.explain ~= nil
          or #(st.result_sets or {}) > 0
          or #(st.messages or {}) > 0
          or #(st.runs or {}) > 0
        then
          return true
        end
      end
      return false, "Run a query or open SQL Studio first"
    end,
    execute = function()
      local layout = require("qaero.ui.layout")
      if layout.is_open() and not layout.get_win("results_body") then
        require("qaero.ui.workspace").set_layout("studio")
      end
      require("qaero.results").open(true)
    end,
  })
  reg({
    id = "results.inspect",
    title = "Inspect record / cell",
    category = "Results",
    panes = { "results" },
    pane_keymaps = { results = "<CR>" },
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
    pane_keymaps = { results = "v", inspector = "v" },
    execute = function()
      require("qaero.results").toggle_inspector()
    end,
  })
  reg({
    id = "results.filter",
    title = "Filter loaded rows (local SQL predicate or text)",
    category = "Results",
    panes = { "results" },
    pane_keymaps = { results = "f" },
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
    pane_keymaps = { results = "F" },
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
    pane_keymaps = { results = "s" },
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
    pane_keymaps = { results = "y" },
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
    pane_keymaps = { results = "c" },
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
    pane_keymaps = { results = "S" },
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
    pane_keymaps = { results = "p" },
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
    pane_keymaps = { results = "P" },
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
    pane_keymaps = { results = "e" },
    keymap_opt = "export",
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
    pane_keymaps = { results = "n" },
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
    pane_keymaps = { results = "gc" },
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
    pane_keymaps = { inspector = "1" },
    execute = function() require("qaero.results.drawer").set_mode("record") end,
  })
  reg({
    id = "inspector.mode_json",
    title = "Inspector: Pretty JSON view",
    category = "Inspector",
    panes = { "inspector" },
    pane_keymaps = { inspector = "2" },
    execute = function() require("qaero.results.drawer").set_mode("json") end,
  })
  reg({
    id = "inspector.mode_sql",
    title = "Inspector: SQL reference view",
    category = "Inspector",
    panes = { "inspector" },
    pane_keymaps = { inspector = "3" },
    execute = function() require("qaero.results.drawer").set_mode("sql") end,
  })
  reg({
    id = "inspector.prev_record",
    title = "Inspector: Previous record",
    category = "Inspector",
    panes = { "inspector" },
    pane_keymaps = { inspector = "h" },
    execute = function() require("qaero.results.drawer").step_record(-1) end,
  })
  reg({
    id = "inspector.next_record",
    title = "Inspector: Next record",
    category = "Inspector",
    panes = { "inspector" },
    pane_keymaps = { inspector = "l" },
    execute = function() require("qaero.results.drawer").step_record(1) end,
  })
  reg({
    id = "inspector.copy_field",
    title = "Inspector: Copy field value",
    category = "Inspector",
    panes = { "inspector" },
    pane_keymaps = { inspector = "y" },
    execute = function() require("qaero.results.drawer").copy_field() end,
  })
  reg({
    id = "inspector.copy_record",
    title = "Inspector: Copy full record (JSON)",
    category = "Inspector",
    panes = { "inspector" },
    pane_keymaps = { inspector = "Y" },
    execute = function() require("qaero.results.drawer").copy_record() end,
  })
  reg({
    id = "inspector.search_fields",
    title = "Inspector: Search fields",
    category = "Inspector",
    panes = { "inspector" },
    pane_keymaps = { inspector = "/" },
    execute = function() require("qaero.results.drawer").search_fields() end,
  })

  -- ===== HISTORY & DIAGNOSTICS =====
  reg({
    id = "app.history",
    title = "Search query history",
    category = "Workspace",
    panes = { "global", "editor", "dashboard" },
    pane_keymaps = { dashboard = "h" },
    keymap_opt = "history",
    execute = function() require("qaero.history").search("") end,
  })
  reg({
    id = "app.health",
    title = "Run Qaero health diagnostics",
    category = "Workspace",
    panes = { "global", "dashboard" },
    pane_keymaps = { dashboard = "d" },
    keymap = ":checkhealth qaero",
    execute = function() vim.cmd("checkhealth qaero") end,
  })
  reg({
    id = "app.help",
    title = "Show contextual shortcuts help",
    category = "Workspace",
    panes = { "explorer", "results", "inspector", "dashboard", "connections", "global" },
    pane_keymaps = {
      explorer = "?",
      results = "?",
      inspector = "?",
      dashboard = "?",
      connections = "?",
    },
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
  local buf_keymaps = (ctx.pane == active_pane) and collect_buf_keymaps(ctx.buf) or nil
  local out = {}

  for idx, def in ipairs(registry) do
    local prio = pane_priority(def, active_pane)
    if (not opts.only_pane) or prio == 1 then
      local avail, reason = M.is_available(def.id, ctx)
      if avail or opts.include_unavailable then
        local km = resolve_keymap(def, active_pane, ctx, buf_keymaps)
        out[#out + 1] = {
          id = def.id,
          title = def.title,
          label = def.title,
          description = def.description,
          category = def.category,
          keymap = km,
          meta = avail and (km or "") or ("(unavailable: " .. (reason or "n/a") .. ")"),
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
---Captures and preserves the originating window, buffer, cursor, tab, profile, and explorer node
---so invoking an action never targets the picker buffer or an unintended SQL tab.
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
      if full_ctx.win and vim.api.nvim_win_is_valid(full_ctx.win) and vim.api.nvim_get_current_win() ~= full_ctx.win then
        pcall(vim.api.nvim_set_current_win, full_ctx.win)
      end
      M.execute(chosen.id, full_ctx)
    end
  end)
end

local PANE_PALETTE_KEYS = {
  explorer = "A",
  connections = "A",
  results = "a",
  inspector = "a",
  dashboard = "a",
  editor = "<leader>d:",
}

---Dynamically build and open Contextual Help (`?`) from the Action Registry for `pane`,
---displaying only effective shortcuts active in the current context.
---@param pane string|nil
---@param ctx table|nil
function M.show_help(pane, ctx)
  ensure_builtin_actions()
  local full_ctx = M.build_context(ctx)
  local target_pane = pane or full_ctx.pane or "global"
  local actions = M.list(full_ctx, { only_pane = target_pane, include_unavailable = true })
  local buf_keymaps = (full_ctx.pane == target_pane) and collect_buf_keymaps(full_ctx.buf) or nil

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

  -- Append pane-accurate workspace navigation section verified against active buffer mappings
  local nav_items = {}
  local is_studio_pane = target_pane == "explorer" or target_pane == "results" or target_pane == "inspector" or target_pane == "editor"
  local function has_buf_key(lhs)
    if not buf_keymaps then
      return true
    end
    local norm = normalize_lhs_key(lhs)
    return norm ~= nil and buf_keymaps[norm] ~= nil
  end

  if is_studio_pane and (not buf_keymaps or has_buf_key("<C-h>") or has_buf_key("<C-l>")) then
    nav_items[#nav_items + 1] = { key = "<C-h/j/k/l>", label = "Move focus between Studio panes" }
  end
  if is_studio_pane and has_buf_key("<C-b>") then
    nav_items[#nav_items + 1] = {
      key = "<C-b>",
      label = "Toggle Database Explorer",
      action = function() require("qaero.ui.workspace").toggle_panel("explorer") end,
    }
  end

  local pal_key = PANE_PALETTE_KEYS[target_pane]
  if pal_key and has_buf_key(pal_key) then
    nav_items[#nav_items + 1] = {
      key = pal_key,
      label = "Open searchable Contextual Action Palette",
      action = function() M.open_palette(full_ctx) end,
    }
  else
    local global_pal = config.get_effective_keymap("actions", "qaeroactions")
    nav_items[#nav_items + 1] = {
      key = global_pal or ":QaeroActions",
      label = "Open searchable Contextual Action Palette",
      action = function() M.open_palette(full_ctx) end,
    }
  end

  if target_pane ~= "editor" and has_buf_key("q") then
    nav_items[#nav_items + 1] = { key = "q", label = "Hide Studio or close active popup" }
  end

  if #nav_items > 0 then
    sections[#sections + 1] = {
      title = "WORKSPACE NAVIGATION",
      items = nav_items,
    }
  end

  local title_pane = target_pane:sub(1, 1):upper() .. target_pane:sub(2)
  return require("qaero.ui.menu").show_help(title_pane .. " Help", sections)
end

---Reset registry (for unit tests).
function M._reset_for_test()
  registry = {}
  by_id = {}
  initialized = false
end

return M
