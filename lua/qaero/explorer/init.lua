-- Redesigned 3-Mode Database Explorer:
--   [1] Catalog (hierarchical lazy tree with PK/FK badges, aligned types, counts, stale-response guards)
--   [2] History (date-grouped query history)
--   [3] Saved   (starred queries)
-- Renders inside the SQL Studio (floating or docked) or standalone left split.

local config = require("qaero.config")
local core_state = require("qaero.core.state")
local rpc = require("qaero.rpc.client")
local connections = require("qaero.connections")
local store = require("qaero.connections.store")
local editor = require("qaero.editor")
local security = require("qaero.security")
local icons = require("qaero.ui.icons")
local layout = require("qaero.ui.layout")
local ui_comp = require("qaero.ui.components")
local picker = require("qaero.ui.picker")
local theme = require("qaero.ui.theme")

local M = {}

local ns = vim.api.nvim_create_namespace("qaero_explorer")
local ns_selection = vim.api.nvim_create_namespace("qaero_explorer_selection")
local history_summary = require("qaero.history.summary")

local state = {
  buf = nil,
  split_win = nil,
  split_origin = nil,
  mode = "catalog", -- "catalog" | "history" | "saved"
  filter = "",
  expanded = {}, -- node_id -> boolean
  children = {}, -- node_id -> list of child node structs
  loading = {}, -- node_id -> boolean
  req_seq = {}, -- node_id -> monotonic sequence counter (stale-response guard)
  history_seq = 0,
  line_nodes = {}, -- 1-based line -> node struct
  line_parent = {}, -- 1-based line -> 1-based parent line
  first_child_line = {}, -- node_id -> 1-based line of first child
  history_entries = {},
  saved_entries = {},
  history_loading = false,
}

local function active_win()
  if layout.is_open() then
    return layout.get_win("sidebar")
  end
  if state.split_win and vim.api.nvim_win_is_valid(state.split_win) then
    return state.split_win
  end
  return nil
end

local function conn_node_id(profile_name)
  return "conn:" .. profile_name
end

local function sync_expanded_to_logical()
  local persisted = {}
  for id, is_exp in pairs(state.expanded) do
    if is_exp then
      persisted[id] = true
    end
  end
  core_state.get().explorer_expanded = persisted
end

local function show_info_float(title, lines, ft)
  ui_comp.open_info_float({
    title = title,
    lines = lines,
    filetype = ft,
  })
end

local function build_sidebar_chrome()
  local w = active_win()
  local win_w = (w and vim.api.nvim_win_is_valid(w)) and vim.api.nvim_win_get_width(w) or 40
  local tabs = {
    { id = "catalog", label = win_w >= 26 and "Catalog" or "Cat" },
    { id = "history", label = win_w >= 26 and "History" or "Hist" },
    { id = "saved", label = "Saved" },
  }

  local chunks = { { " ", "Normal" } }
  for _, t in ipairs(tabs) do
    local hl = (state.mode == t.id) and "QaeroTabActive" or "QaeroTabInactive"
    chunks[#chunks + 1] = { " " .. t.label .. " ", hl }
  end
  chunks[#chunks + 1] = { " ", "Normal" }

  return chunks, ""
end

local function node_matches_filter(node, q)
  if q == "" then
    return true
  end
  local name = tostring(node.name or node.label or ""):lower()
  if name:find(q, 1, true) then
    return true
  end
  local kids = state.children[node.id]
  if kids then
    for _, ch in ipairs(kids) do
      if node_matches_filter(ch, q) then
        return true
      end
    end
  end
  return false
end

local function node_icon(kind, extra)
  if kind == "column" and extra then
    if extra.primary_key then
      return icons.get("pk")
    elseif extra.foreign_key then
      return icons.get("fk")
    end
  end
  return icons.get(kind) or ""
end

local function format_compact_count(n)
  if type(n) ~= "number" or n < 0 then
    return nil
  end
  if n >= 1000000 then
    return string.format("~%.1fM", n / 1000000)
  elseif n >= 1000 then
    return string.format("~%.1fk", n / 1000)
  end
  return "~" .. tostring(n)
end

local function shorten_constraint_type(t)
  local up = tostring(t or ""):upper()
  if up == "PRIMARY KEY" then
    return "PK"
  elseif up == "FOREIGN KEY" then
    return "FK"
  elseif up == "UNIQUE" then
    return "UQ"
  elseif up == "CHECK" then
    return "CHK"
  elseif up == "EXCLUDE" then
    return "EXCL"
  end
  return ui_comp.truncate_display(tostring(t or ""), 12)
end

local function build_catalog_lines(win_w)
  win_w = win_w or 40
  local lines = {}
  local hls = {}
  local virt_texts = {}
  local line_nodes = {}
  local line_parent = {}
  local first_child_line = {}

  local exp_cfg = (config.options.ui and config.options.ui.explorer) or {}
  local show_types = exp_cfg.show_column_types ~= false
  local show_keys = exp_cfg.show_keys ~= false
  local show_row_counts = exp_cfg.show_row_counts == true
  local down_ch = icons.get("chevron_down")
  local right_ch = icons.get("chevron_right")
  local spin_ch = icons.spinner_frames()[1]

  local function push(text, node, hl, parent_lnum)
    text = ui_comp.sanitize_line(text)
    local lnum = #lines
    lines[#lines + 1] = text
    line_nodes[#lines] = node
    if parent_lnum then
      line_parent[#lines] = parent_lnum
    end
    if hl then
      hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #text, hl = hl }
    end
    return #lines
  end

  if state.filter ~= "" then
    local fline = ui_comp.truncate_display(
      string.format(" %s %s  (<BS> clear)", icons.get("search"), state.filter),
      math.max(18, win_w - 1)
    )
    push(fline, { kind = "filter" }, "QaeroAccent")
  else
    push(" " .. icons.get("search") .. " Filter objects", { kind = "filter" }, "QaeroHint")
  end

  local ps = store.project_status()
  if ps and ps.found and not ps.trusted then
    push(
      string.format(" %s Trust .qaero.json (%d) [<CR>]", icons.get("warn"), #(ps.profile_names or {})),
      { id = "action:trust_project", kind = "trust_project", has_children = false },
      "QaeroConnectionUncertain"
    )
    push("", nil, nil)
  end

  local profiles = connections.list_configured()
  if #profiles == 0 then
    local empty_l, empty_h = ui_comp.render_empty_state({
      title = "No connections yet.",
      message = "Connect a PostgreSQL or SQLite database.",
      actions = { { key = "a", label = "New connection", hl = "QaeroConnectionActive" } },
      indent = " ",
    })
    for idx, el in ipairs(empty_l) do
      local target_node = (idx == #empty_l) and { id = "action:add", kind = "add_connection", has_children = false } or nil
      local lnum = #lines
      lines[#lines + 1] = el
      line_nodes[#lines] = target_node
      for _, h in ipairs(empty_h) do
        if h.line == idx - 1 then
          hls[#hls + 1] = { line = lnum, col_start = h.col_start, col_end = h.col_end, hl = h.hl }
        end
      end
    end
    return lines, hls, virt_texts, line_nodes, line_parent, first_child_line
  end

  local q = state.filter:lower()

  local function render_node(node, depth, parent_lnum)
    if q ~= "" and not node_matches_filter(node, q) then
      return nil
    end
    local indent = string.rep(" ", depth)
    local exp = state.expanded[node.id] == true or (q ~= "" and state.children[node.id] ~= nil)
    local arrow = " "
    if node.has_children then
      if state.loading[node.id] then
        arrow = spin_ch
      elseif exp then
        arrow = down_ch
      else
        arrow = right_ch
      end
    end

    local glyph = node_icon(node.kind, node.extra)
    local glyph_str = glyph ~= "" and (glyph .. " ") or ""
    local hl = "QaeroTreeNode"
    local right_meta = nil
    local right_meta_hl = "QaeroTreeMeta"
    local badge_hl = nil
    local badge_text = nil

    if node.kind == "connection" then
      local entry = connections.get_active(node.profile)
      local cfg = connections.get_profile_config(node.profile) or {}
      local db_name = (entry and entry.summary and entry.summary.database) or cfg.database
      if (not db_name or db_name == "") and cfg.path and cfg.path ~= "" then
        db_name = (cfg.path == ":memory:") and ":memory:" or vim.fn.fnamemodify(cfg.path, ":t")
      end
      local env = (entry and entry.summary and entry.summary.environment) or cfg.environment or ""
      local ro = (entry and entry.summary and entry.summary.readonly) or (cfg.readonly == true)
      if db_name and db_name ~= "" and not exp then
        right_meta = db_name
      end
      local badges = {}
      if env:lower() == "production" then
        badges[#badges + 1] = "PROD"
      elseif env:lower() == "staging" then
        badges[#badges + 1] = "staging"
      end
      if ro then
        badges[#badges + 1] = "RO"
      end
      if #badges > 0 then
        right_meta = table.concat(badges, " ")
        if env:lower() == "production" then
          right_meta_hl = "QaeroConnectionProduction"
        elseif ro then
          right_meta_hl = "QaeroConnectionReadOnly"
        end
      end
      if entry and entry.state == "connected" then
        hl = "QaeroTitle"
        badge_hl = "QaeroConnectionActive"
        glyph_str = icons.get("connected") .. " "
      elseif entry and entry.state == "uncertain" then
        badge_hl = "QaeroConnectionUncertain"
        glyph_str = icons.get("uncertain") .. " "
      else
        badge_hl = "QaeroConnectionDisconnected"
        glyph_str = icons.get("disconnected") .. " "
      end
    elseif node.kind == "database" then
      hl = "QaeroBreadcrumb"
    elseif node.kind == "schema" or node.kind == "catalog" then
      hl = "QaeroTreeSchema"
    elseif node.kind == "folder" then
      local kids = state.children[node.id]
      if kids then
        right_meta = tostring(#kids)
      end
      hl = "QaeroTreeFolder"
    elseif node.kind == "table" then
      hl = "QaeroTreeTable"
      if show_row_counts and node.extra and node.extra.row_estimate ~= nil then
        local cnt = format_compact_count(node.extra.row_estimate)
        if cnt then
          right_meta = cnt
          right_meta_hl = "QaeroTreeCount"
        end
      end
    elseif node.kind == "view" or node.kind == "materialized_view" then
      hl = "QaeroTreeView"
    elseif node.kind == "column" then
      local extra = node.extra or {}
      hl = "QaeroTreeColumn"
      if show_keys then
        if extra.primary_key then
          badge_text = "PK"
          badge_hl = "QaeroTreePrimaryKey"
        elseif extra.foreign_key then
          badge_text = "FK"
          badge_hl = "QaeroTreeForeignKey"
        end
      end
      if show_types and extra.data_type and extra.data_type ~= "" then
        local dt = tostring(extra.data_type)
        if extra.nullable == true then
          dt = dt .. "?"
        end
        right_meta = ui_comp.truncate_display(dt, 16)
        right_meta_hl = "QaeroTreeMeta"
      end
    elseif node.kind == "index" or node.kind == "constraint" then
      hl = "QaeroTreeMeta"
      if node.extra and node.extra.type then
        right_meta = shorten_constraint_type(node.extra.type)
      end
    end

    local key_prefix = badge_text and (badge_text .. " ") or ""
    local line_txt = string.format(" %s%s %s%s%s", indent, arrow, glyph_str, key_prefix, node.label or node.name)
    local my_lnum = push(line_txt, node, hl, parent_lnum)

    -- Apply distinct PK / FK badge highlight on column rows
    if badge_text and badge_hl then
      local b_start = 1 + #indent + #arrow + 1 + #glyph_str
      hls[#hls + 1] = { line = my_lnum - 1, col_start = b_start, col_end = b_start + #badge_text, hl = badge_hl }
    elseif badge_hl and node.kind == "connection" and glyph_str ~= "" then
      local start = #indent + #arrow + 2
      hls[#hls + 1] = { line = my_lnum - 1, col_start = start, col_end = start + #glyph_str, hl = badge_hl }
    end
    if right_meta and right_meta ~= "" then
      virt_texts[#virt_texts + 1] = { line = my_lnum - 1, text = right_meta .. " ", hl = right_meta_hl }
    end

    if exp then
      local kids = state.children[node.id]
      if kids then
        if #kids == 0 then
          push(" " .. string.rep(" ", depth + 1) .. " (empty)", nil, "QaeroMuted", my_lnum)
        else
          local first = true
          for _, child in ipairs(kids) do
            local clnum = render_node(child, depth + 1, my_lnum)
            if clnum and first then
              first_child_line[node.id] = clnum
              first = false
            end
          end
        end
      end
    end
    return my_lnum
  end

  for _, name in ipairs(profiles) do
    render_node({
      id = conn_node_id(name),
      kind = "connection",
      profile = name,
      name = name,
      has_children = true,
    }, 0, nil)
  end

  return lines, hls, virt_texts, line_nodes, line_parent, first_child_line
end

local function date_group_label(iso_str)
  local day = (iso_str or ""):sub(1, 10)
  local today = os.date("!%Y-%m-%d")
  local yesterday = os.date("!%Y-%m-%d", os.time() - 86400)
  if day == today then
    return "Today"
  elseif day == yesterday then
    return "Yesterday"
  end
  return day ~= "" and day or "Earlier"
end

local function build_history_lines(entries, is_saved, win_w)
  win_w = win_w or 40
  local lines = {}
  local hls = {}
  local virt_texts = {}
  local line_nodes = {}

  local function push(text, item, hl)
    text = ui_comp.sanitize_line(text)
    local lnum = #lines
    lines[#lines + 1] = text
    line_nodes[#lines] = item
    if hl then
      hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #text, hl = hl }
    end
  end

  if state.filter ~= "" then
    push(ui_comp.truncate_display(string.format(" %s %s  (<BS> clear)", icons.get("search"), state.filter), math.max(18, win_w - 1)), nil, "QaeroStatusWarning")
    push("", nil, nil)
  end

  if state.history_loading then
    local l_lines, l_hls = ui_comp.render_loading_state({ label = "Loading queries...", indent = " " })
    for idx, ll in ipairs(l_lines) do
      local lnum = #lines
      lines[#lines + 1] = ll
      for _, h in ipairs(l_hls) do
        if h.line == idx - 1 then
          hls[#hls + 1] = { line = lnum, col_start = h.col_start, col_end = h.col_end, hl = h.hl }
        end
      end
    end
    return lines, hls, virt_texts, line_nodes, {}, {}
  end

  if not entries or #entries == 0 then
    local empty_l, empty_h = ui_comp.render_empty_state({
      title = is_saved and "No saved queries yet." or "No query history yet.",
      message = is_saved and "Star a tab with <leader>dS or press `f` in History." or "Executed queries appear here automatically.",
      indent = " ",
    })
    for idx, el in ipairs(empty_l) do
      local lnum = #lines
      lines[#lines + 1] = el
      for _, h in ipairs(empty_h) do
        if h.line == idx - 1 then
          hls[#hls + 1] = { line = lnum, col_start = h.col_start, col_end = h.col_end, hl = h.hl }
        end
      end
    end
    return lines, hls, virt_texts, line_nodes, {}, {}
  end

  local last_group = nil
  for _, e in ipairs(entries) do
    if not is_saved then
      local grp = date_group_label(e.created_at)
      if grp ~= last_group then
        if last_group ~= nil then
          push("", nil, nil)
        end
        push(" " .. grp, nil, "QaeroSection")
        last_group = grp
      end
    end

    local symbol, status_hl = history_summary.status(e.status, e.is_favorite)
    local summary, preview = history_summary.sql(e.sql)
    local title = is_saved and e.title and e.title ~= "" and e.title or summary
    local timestamp = (e.created_at or ""):sub(12, 16)
    local node = { kind = is_saved and "saved_entry" or "history_entry", entry = e, first_line = #lines + 1 }
    local prefix = " " .. symbol .. " "
    local available = math.max(6, win_w - ui_comp.display_width(prefix) - #timestamp - 4)
    push(prefix .. ui_comp.truncate_display(title, available), node)
    hls[#hls + 1] = { line = #lines - 1, col_start = 1, col_end = 1 + #symbol, hl = status_hl }
    if timestamp ~= "" then
      virt_texts[#virt_texts + 1] = { line = #lines - 1, text = timestamp .. " ", hl = "QaeroHint" }
    end
    local indent = string.rep(" ", ui_comp.display_width(prefix))
    local detail = e.status == "error" and e.error_summary and e.error_summary ~= "" and e.error_summary or preview
    if detail ~= "" and detail ~= title then
      local detail_hl = detail == e.error_summary and "QaeroStatusError" or "QaeroHint"
      push(indent .. ui_comp.truncate_display(detail, math.max(6, win_w - #indent - 2)), node, detail_hl)
    end
    local execution = history_summary.execution(e)
    if execution ~= "" then push(indent .. execution, node, "QaeroHint") end
    node.last_line = #lines
  end

  return lines, hls, virt_texts, line_nodes, {}, {}
end

---Refresh SQLite history / saved queries list asynchronously (guarded against stale responses).
---@param cb fun()|nil
function M.refresh_history(cb)
  state.history_seq = state.history_seq + 1
  local my_seq = state.history_seq
  local fav_only = state.mode == "saved"
  state.history_loading = true
  M.render()
  rpc.request("history.search", {
    query = state.filter or "",
    favorites_only = fav_only,
    limit = 100,
  }, function(err, res)
    if my_seq ~= state.history_seq then
      return -- stale response discarded
    end
    state.history_loading = false
    if not err and res then
      if fav_only then
        state.saved_entries = res.entries or {}
      else
        state.history_entries = res.entries or {}
      end
    end
    M.render()
    if cb then
      cb()
    end
  end)
end

---Switch active sidebar mode (`catalog` | `history` | `saved`).
---@param mode "catalog"|"history"|"saved"
function M.set_mode(mode)
  if mode ~= "catalog" and mode ~= "history" and mode ~= "saved" then
    return
  end
  if state.mode ~= mode then
    state.mode = mode
    state.filter = ""
  end
  if mode == "history" or mode == "saved" then
    M.refresh_history()
  else
    M.render()
  end
end

---Return current sidebar mode (`catalog` | `history` | `saved`).
---@return string
function M.get_mode()
  return state.mode
end

---Return the tree/history node currently under the Explorer cursor.
---@return table|nil
function M.node_at_cursor()
  local w = active_win()
  if not w or not vim.api.nvim_win_is_valid(w) then
    return nil
  end
  local line = vim.api.nvim_win_get_cursor(w)[1]
  return state.line_nodes[line]
end

local function update_entry_selection()
  vim.api.nvim_buf_clear_namespace(state.buf, ns_selection, 0, -1)
  local node = M.node_at_cursor()
  if node and node.first_line then
    for line = node.first_line, node.last_line do
      vim.api.nvim_buf_set_extmark(state.buf, ns_selection, line - 1, 0, {
        line_hl_group = "QaeroTreeSelected", priority = 10,
      })
    end
  end
end

---Re-render the sidebar buffer if open.
function M.render()
  if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
    return
  end
  local win = active_win()
  local win_w = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_width(win) or 40
  local cursor = win and vim.api.nvim_win_get_cursor(win) or nil

  local lines, hls, virt_texts, line_nodes, line_parent, first_child_line
  if state.mode == "history" then
    lines, hls, virt_texts, line_nodes, line_parent, first_child_line = build_history_lines(state.history_entries, false, win_w)
  elseif state.mode == "saved" then
    lines, hls, virt_texts, line_nodes, line_parent, first_child_line = build_history_lines(state.saved_entries, true, win_w)
  else
    lines, hls, virt_texts, line_nodes, line_parent, first_child_line = build_catalog_lines(win_w)
  end

  state.line_nodes = line_nodes
  state.line_parent = line_parent
  state.first_child_line = first_child_line

  vim.bo[state.buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
  vim.bo[state.buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
  for _, h in ipairs(hls) do
    pcall(vim.api.nvim_buf_add_highlight, state.buf, ns, h.hl, h.line, h.col_start, h.col_end)
  end
  for _, vt in ipairs(virt_texts or {}) do
    ui_comp.set_right_virt_text(state.buf, ns, vt.line, lines[vt.line + 1] or "", vt.text, vt.hl or "QaeroTreeMeta", win_w, 2)
  end

  if layout.is_open() then
    local title_chunks, footer = build_sidebar_chrome()
    layout.set_chrome("sidebar", title_chunks, footer)
  elseif state.split_win and vim.api.nvim_win_is_valid(state.split_win) then
    vim.wo[state.split_win].winbar = string.format(" %s · ? Commands ", state.mode:sub(1, 1):upper() .. state.mode:sub(2))
  end

  if cursor and win and vim.api.nvim_win_is_valid(win) then
    local clamped = math.min(cursor[1], math.max(1, #lines))
    pcall(vim.api.nvim_win_set_cursor, win, { clamped, cursor[2] })
  end
  update_entry_selection()
end

connections.on_change(function()
  M.render()
end)

layout.on_relayout(function()
  if M.is_open() then
    M.render()
  end
end)

local function load_children(node, force_refresh, cb)
  local entry = connections.get_active(node.profile)
  if not entry or entry.state ~= "connected" then
    connections.connect(node.profile, {}, function(err)
      if err then
        ui_comp.notify(err.message or "connect failed", vim.log.levels.ERROR)
        return
      end
      load_children(node, force_refresh, cb)
    end)
    return
  end

  if node.kind == "schema" then
    local base = node.catalog and node.id or string.format("%s:%s", node.profile, node.schema)
    local caps = entry.capabilities or {}
    local has_caps = next(caps) ~= nil
    local folders = {
      { id = "folder:tables:" .. base, kind = "folder", list_kind = "tables", profile = node.profile, catalog = node.catalog, schema = node.schema, name = "Tables", has_children = true },
    }
    if not has_caps or caps.views ~= false then
      folders[#folders + 1] = { id = "folder:views:" .. base, kind = "folder", list_kind = "views", profile = node.profile, catalog = node.catalog, schema = node.schema, name = "Views", has_children = true }
    end
    if not has_caps or caps.materialized_views then
      folders[#folders + 1] = { id = "folder:matviews:" .. base, kind = "folder", list_kind = "materialized_views", profile = node.profile, catalog = node.catalog, schema = node.schema, name = "Materialized Views", has_children = true }
    end
    if caps.triggers then
      folders[#folders + 1] = { id = "folder:triggers:" .. base, kind = "folder", list_kind = "triggers", profile = node.profile, catalog = node.catalog, schema = node.schema, name = "Triggers", has_children = true }
    end
    if not has_caps or caps.functions then
      folders[#folders + 1] = { id = "folder:functions:" .. base, kind = "folder", list_kind = "functions", profile = node.profile, catalog = node.catalog, schema = node.schema, name = "Functions", has_children = true }
    end
    if not has_caps or caps.sequences then
      folders[#folders + 1] = { id = "folder:sequences:" .. base, kind = "folder", list_kind = "sequences", profile = node.profile, catalog = node.catalog, schema = node.schema, name = "Sequences", has_children = true }
    end
    if not has_caps or caps.types then
      folders[#folders + 1] = { id = "folder:types:" .. base, kind = "folder", list_kind = "types", profile = node.profile, catalog = node.catalog, schema = node.schema, name = "Types", has_children = true }
    end
    state.children[node.id] = folders
    state.expanded[node.id] = true
    sync_expanded_to_logical()
    M.render()
    if cb then cb() end
    return
  end

  if node.kind == "table" or node.kind == "view" or node.kind == "materialized_view" then
    local base = node.catalog and node.id or string.format("%s:%s.%s", node.profile, node.schema, node.name)
    local kids = {
      { id = "folder:cols:" .. base, kind = "folder", list_kind = "columns", profile = node.profile, catalog = node.catalog, schema = node.schema, parent = node.name, name = "Columns", has_children = true },
    }
    if not node.catalog and (node.kind == "table" or node.kind == "materialized_view") then
      kids[#kids + 1] = { id = "folder:idxs:" .. base, kind = "folder", list_kind = "indexes", profile = node.profile, catalog = node.catalog, schema = node.schema, parent = node.name, name = "Indexes", has_children = true }
    end
    if not node.catalog and node.kind == "table" then
      kids[#kids + 1] = { id = "folder:cons:" .. base, kind = "folder", list_kind = "constraints", profile = node.profile, catalog = node.catalog, schema = node.schema, parent = node.name, name = "Constraints", has_children = true }
    end
    state.children[node.id] = kids
    state.expanded[node.id] = true
    sync_expanded_to_logical()
    M.render()
    if cb then cb() end
    return
  end

  local list_kind = (node.kind == "folder") and node.list_kind or "schemas"
  local multi_catalog = entry.capabilities and entry.capabilities.catalogs
  if node.kind == "connection" and multi_catalog then
    list_kind = "catalogs"
  end

  -- Stale-response guard: track per-node monotonic sequence and active connection_id
  state.req_seq[node.id] = (state.req_seq[node.id] or 0) + 1
  local my_seq = state.req_seq[node.id]
  local my_conn_id = entry.connection_id

  state.loading[node.id] = true
  M.render()

  rpc.request("metadata.list", {
    connection_id = my_conn_id,
    kind = list_kind,
    catalog = node.catalog,
    schema = node.schema,
    parent = node.parent,
    include_system = config.options.ui.explorer.include_system == true,
    force_refresh = force_refresh == true,
  }, function(err, res)
    if state.req_seq[node.id] ~= my_seq then
      return -- newer request supersedes this stale response
    end
    local cur_entry = connections.get_active(node.profile)
    if not cur_entry or cur_entry.connection_id ~= my_conn_id then
      state.loading[node.id] = nil
      return -- connection changed/disconnected while request was in flight
    end

    state.loading[node.id] = nil
    if err then
      ui_comp.notify("Metadata error: " .. (err.message or ""), vim.log.levels.ERROR)
      M.render()
      return
    end

    local kids = {}
    for _, obj in ipairs(res.objects or {}) do
      kids[#kids + 1] = {
        id = node.profile .. ":" .. (obj.id or (obj.kind .. ":" .. obj.name)),
        kind = obj.kind,
        profile = node.profile,
        catalog = obj.catalog or node.catalog,
        schema = obj.schema or node.schema,
        name = obj.name,
        owner = obj.owner,
        comment = obj.comment,
        has_children = obj.has_children == true,
        extra = obj.extra,
      }
    end
    if node.kind == "connection" and not multi_catalog then
      local db_name = (entry.summary and entry.summary.database and entry.summary.database ~= "")
          and entry.summary.database
        or (entry.summary and entry.summary.driver)
        or "db"
      local db_node_id = string.format("db:%s:%s", node.profile, db_name)
      local db_node = {
        id = db_node_id,
        kind = "database",
        profile = node.profile,
        database = db_name,
        name = db_name,
        has_children = true,
      }
      state.children[node.id] = { db_node }
      state.children[db_node_id] = kids
      state.expanded[node.id] = true
      state.expanded[db_node_id] = true
    else
      state.children[node.id] = kids
      state.expanded[node.id] = true
    end
    sync_expanded_to_logical()
    M.render()
    if cb then cb() end
  end)
end

---Browse a table/view with a safe bounded preview query and attach table provenance for the Record Inspector.
function M.browse_object(profile, kind, schema, name, catalog)
  local entry = connections.get_active(profile)
  if not entry or entry.state ~= "connected" then
    ui_comp.notify("Connect to " .. profile .. " first.", vim.log.levels.WARN)
    return
  end
  local limit = config.options.results.batch_size or 100
  rpc.request("metadata.generate_sql", {
    connection_id = entry.connection_id,
    kind = kind,
    catalog = catalog,
    schema = schema,
    name = name,
    action = "browse",
    limit = limit,
  }, function(err, res)
    if err then
      ui_comp.notify(err.message or "failed to generate browse SQL", vim.log.levels.ERROR)
      return
    end
    local target_buf = nil
    if layout.is_open() then
      local cur_tab = require("qaero.editor.tabs").current()
      target_buf = cur_tab and cur_tab.buf
    end
    editor.execute_sql(res.sql, {
      buf = target_buf,
      profile = profile,
      record_history = false,
      skip_confirm = true,
      source_object = {
        profile = profile,
        connection_id = entry.connection_id,
        driver = entry.summary and entry.summary.driver or nil,
        kind = kind,
        catalog = catalog,
        schema = schema,
        name = name,
      },
    })
  end)
end

---Inspect object metadata, keys/foreign keys, indexes, constraints, and DDL in a floating preview.
function M.inspect_object(profile, kind, schema, name, catalog)
  local entry = connections.get_active(profile)
  if not entry or entry.state ~= "connected" then
    return
  end
  rpc.request("metadata.describe", {
    connection_id = entry.connection_id,
    kind = kind,
    catalog = catalog,
    schema = schema,
    name = name,
  }, function(err, res)
    if err then
      ui_comp.notify("Describe error: " .. (err.message or ""), vim.log.levels.ERROR)
      return
    end
    local d = res.details or {}
    local parts = { d.schema or schema or "", d.name or name }
    if d.catalog or catalog then
      table.insert(parts, 1, d.catalog or catalog)
    end
    local out = {
      string.format("-- %s %s", (d.kind or kind):upper(), table.concat(parts, ".")),
      string.format("-- Owner: %s", d.owner or "?"),
    }
    if d.row_estimate ~= nil then
      out[#out + 1] = string.format("-- Estimated rows: ~%s (catalog estimate)", tostring(d.row_estimate))
    end
    if d.total_size and d.total_size ~= "" then
      out[#out + 1] = string.format("-- Size: total %s (table %s, indexes %s)", d.total_size, d.table_size or "?", d.index_size or "?")
    end
    if d.comment and d.comment ~= "" then
      out[#out + 1] = "-- Comment: " .. d.comment
    end

    if d.columns and #d.columns > 0 then
      out[#out + 1] = ""
      out[#out + 1] = "-- Columns:"
      for _, c in ipairs(d.columns) do
        local flags = {}
        if c.primary_key then flags[#flags + 1] = "PK" end
        if c.foreign_key then
          local ref = c.ref_table or "?"
          if c.ref_column and c.ref_column ~= "" then
            ref = ref .. "." .. c.ref_column
          end
          flags[#flags + 1] = "FK " .. icons.get("arrow_right") .. " " .. ref
        end
        if not c.nullable then flags[#flags + 1] = "NOT NULL" end
        if c.default and c.default ~= "" then flags[#flags + 1] = "DEFAULT " .. c.default end
        local flag_str = #flags > 0 and ("  [" .. table.concat(flags, ", ") .. "]") or ""
        out[#out + 1] = string.format("  %-24s %s%s", c.name, c.data_type, flag_str)
      end
    end

    if d.constraints and #d.constraints > 0 then
      out[#out + 1] = ""
      out[#out + 1] = "-- Constraints:"
      for _, con in ipairs(d.constraints) do
        out[#out + 1] = string.format("  %s (%s): %s", con.name, con.type, con.definition or "")
      end
    end

    if d.indexes and #d.indexes > 0 then
      out[#out + 1] = ""
      out[#out + 1] = "-- Indexes:"
      for _, idx in ipairs(d.indexes) do
        out[#out + 1] = "  " .. (idx.definition or idx.name)
      end
    end

    if d.definition and d.definition ~= "" then
      out[#out + 1] = ""
      for _, l in ipairs(vim.split(d.definition, "\n", { plain = true })) do
        out[#out + 1] = l
      end
    end

    show_info_float(string.format("%s.%s", d.schema or schema or "", d.name or name), out, "sql")
  end)
end

---Inspect foreign key relationships declared on a table (real constraints only — zero guessing).
function M.show_relations(profile, schema, name, catalog)
  local entry = connections.get_active(profile)
  if not entry or entry.state ~= "connected" then
    return
  end
  rpc.request("metadata.describe", {
    connection_id = entry.connection_id,
    kind = "table",
    catalog = catalog,
    schema = schema,
    name = name,
  }, function(err, res)
    if err then
      ui_comp.notify(err.message or "failed to read constraints", vim.log.levels.ERROR)
      return
    end
    local fks = {}
    for _, con in ipairs((res.details and res.details.constraints) or {}) do
      if con.type == "FOREIGN KEY" and con.ref_table and con.ref_table ~= "" then
        fks[#fks + 1] = con
      end
    end
    if #fks == 0 then
      ui_comp.notify(string.format("No foreign key constraints found on %s.%s.", schema or "", name), vim.log.levels.INFO)
      return
    end
    picker.select(fks, {
      title = string.format("Referenced Tables (%s.%s)", schema or "", name),
      format_item = function(fk)
        return string.format(
          "%s (%s) %s %s.%s (%s)",
          fk.name,
          table.concat(fk.columns or {}, ", "),
          icons.get("arrow_right"),
          fk.ref_schema or schema or "",
          fk.ref_table,
          table.concat(fk.ref_columns or {}, ", ")
        )
      end,
      format_category = function() return "FK" end,
    }, function(chosen)
      if chosen then
        M.browse_object(profile, "table", chosen.ref_schema or schema, chosen.ref_table)
      end
    end)
  end)
end

local function generate_sql_for_node(node)
  if not node or not node.profile then
    return
  end
  local entry = connections.get_active(node.profile)
  if not entry or entry.state ~= "connected" then
    return
  end
  local actions = {
    { id = "select", label = "SELECT template", category = "SQL" },
    { id = "insert", label = "INSERT template", category = "SQL" },
    { id = "update", label = "UPDATE template", category = "SQL" },
    { id = "delete", label = "DELETE template", category = "SQL" },
    { id = "create", label = "CREATE / DDL definition", category = "SQL" },
    { id = "drop", label = "DROP draft (review only)", category = "SQL", hl = "QaeroStatusError" },
  }
  if node.catalog then
    actions = { actions[1], actions[5] }
  end
  picker.select(actions, {
    title = string.format("Generate SQL for %s.%s", node.schema or "public", node.name),
  }, function(chosen)
    if not chosen then
      return
    end
    rpc.request("metadata.generate_sql", {
      connection_id = entry.connection_id,
      kind = node.kind,
      catalog = node.catalog,
      schema = node.schema,
      name = node.name,
      action = chosen.id,
      limit = config.options.results.batch_size or 100,
    }, function(err, res)
      if err then
        ui_comp.notify(err.message or "failed to generate SQL", vim.log.levels.ERROR)
        return
      end
      editor.open_scratch({
        profile = node.profile,
        schema = node.schema,
        sql = res.sql,
        title = string.format("%s-%s", node.name, chosen.id),
      })
    end)
  end)
end

local function is_relation(node)
  return node ~= nil and (node.kind == "table" or node.kind == "view" or node.kind == "materialized_view")
end

local function relation_name(node)
  if node.catalog then
    local parts = { node.catalog, node.schema, node.name }
    for i, part in ipairs(parts) do
      parts[i] = "`" .. part:gsub("`", "``") .. "`"
    end
    return table.concat(parts, ".")
  end
  if node.schema == "main" then
    return string.format('"%s"', node.name)
  end
  return string.format('"%s"."%s"', node.schema or "public", node.name)
end

local function is_inspectable(node)
  return is_relation(node) or (node ~= nil and (node.kind == "function" or node.kind == "procedure" or node.kind == "trigger"))
end

---Public cursor helpers (used by both keymaps and unified Action Registry).
---@param node table|nil
function M.copy_cursor_name(node)
  node = node or M.node_at_cursor()
  if not node then
    return
  end
  if node.entry and node.entry.sql then
    vim.fn.setreg('"', node.entry.sql)
    pcall(vim.fn.setreg, "+", node.entry.sql)
    ui_comp.notify("Copied query SQL", vim.log.levels.INFO)
    return
  end
  local text = node.name or ""
  if is_relation(node) and node.schema then
    text = relation_name(node)
  elseif node.kind == "connection" then
    text = node.profile or node.name
  end
  if text ~= "" then
    vim.fn.setreg('"', text)
    pcall(vim.fn.setreg, "+", text)
    ui_comp.notify("Copied " .. text, vim.log.levels.INFO)
  end
end

---@param node table|nil
function M.generate_sql_cursor(node)
  node = node or M.node_at_cursor()
  if is_relation(node) then
    generate_sql_for_node(node)
  end
end

---@param node table|nil
function M.refresh_cursor(node)
  if state.mode == "history" or state.mode == "saved" then
    M.refresh_history()
    return
  end
  node = node or M.node_at_cursor()
  if not node or not node.profile then
    store.sync(function() M.render() end)
    return
  end
  local entry = connections.get_active(node.profile)
  if entry and entry.state == "connected" then
    rpc.request("metadata.refresh", { connection_id = entry.connection_id }, function()
      require("qaero.integrations.cmp").invalidate(entry.connection_id)
      state.children[node.id] = nil
      if node.has_children then
        load_children(node, true)
      else
        M.render()
      end
    end)
  else
    store.sync(function() M.render() end)
  end
end

local function preview_history_entry(node)
  local e = node and node.entry
  if not e then
    return
  end
  local out = {
    string.format("-- Profile: %s (%s) · %s · %dms · %s", e.profile_name or "?", e.database_name or "?", e.status or "?", e.duration_ms or 0, e.created_at or ""),
  }
  if e.title and e.title ~= "" then
    out[#out + 1] = "-- Title: " .. e.title
  end
  if e.error_summary and e.error_summary ~= "" then
    out[#out + 1] = "-- Error: " .. e.error_summary
  end
  out[#out + 1] = ""
  for _, l in ipairs(vim.split(e.sql or "", "\n", { plain = true })) do
    out[#out + 1] = l
  end
  local title = e.title and e.title ~= "" and ("History · " .. e.title) or ("History #" .. tostring(e.id or ""))
  show_info_float(title, out, "sql")
end

function M.open_history_entry(node)
  local entry = node and node.entry
  if not entry then return end
  local title = entry.title and entry.title ~= "" and entry.title or history_summary.sql(entry.sql)
  local label = node.kind == "saved_entry" and title or ("History · " .. title)
  editor.open_scratch({ profile = entry.profile_name, sql = entry.sql, title = label })
end

---@param node table|nil
function M.inspect_cursor(node)
  node = node or M.node_at_cursor()
  if node and node.entry then
    preview_history_entry(node)
    return
  end
  if is_inspectable(node) then
    M.inspect_object(node.profile, node.kind, node.schema, node.name, node.catalog)
  elseif node and node.kind == "column" then
    local ex = node.extra or {}
    local info = {
      "Column:      " .. tostring(node.name),
      "Type:        " .. tostring(ex.data_type or "?"),
      "Nullable:    " .. tostring(ex.nullable ~= false),
      "Primary Key: " .. tostring(ex.primary_key == true),
      "Foreign Key: " .. tostring(ex.foreign_key == true),
    }
    if ex.foreign_key and ex.ref_table and ex.ref_table ~= "" then
      info[#info + 1] = string.format("References:  %s.%s (%s)", ex.ref_schema or "", ex.ref_table, ex.ref_column or "?")
    end
    if ex.default and ex.default ~= "" then
      info[#info + 1] = "Default:     " .. tostring(ex.default)
    end
    show_info_float("Column: " .. tostring(node.name), info, "")
  elseif node and node.kind == "connection" then
    local cfg = connections.get_profile_config(node.profile) or {}
    local entry = connections.get_active(node.profile)
    local drv = (entry and entry.summary and entry.summary.driver) or cfg.driver or ((cfg.path and cfg.path ~= "") and "sqlite" or "postgres")
    local info = {
      "Profile:     " .. node.profile,
      "Source:      " .. tostring(cfg._source or "config"),
      "Driver:      " .. tostring(drv),
      "Environment: " .. tostring((cfg.environment and cfg.environment ~= "") and cfg.environment or "development"),
      "Read-Only:   " .. tostring(cfg.readonly == true),
    }
    if drv == "sqlite" or drv == "sqlite3" then
      local fpath = (entry and entry.summary and entry.summary.path) or cfg.path or cfg.database or "(url)"
      info[#info + 1] = "File Path:   " .. tostring(fpath)
    else
      info[#info + 1] = "TLS Mode:    " .. tostring((cfg.tls and cfg.tls.mode) or "default")
    end
    info[#info + 1] = "Status:      " .. tostring((entry and entry.state) or "disconnected")
    if entry and entry.summary then
      if entry.summary.server_info and entry.summary.server_info ~= "" then
        info[#info + 1] = "Server:      " .. entry.summary.server_info
      end
      if entry.summary.database and entry.summary.database ~= "" then
        info[#info + 1] = "Database:    " .. entry.summary.database
      end
      if entry.summary.user and entry.summary.user ~= "" then
        info[#info + 1] = "User:        " .. entry.summary.user
      end
    end
    show_info_float("Connection: " .. node.profile, info, "")
  end
end

local function setup_explorer_keymaps(buf)
  layout.bind_studio_nav(buf, { is_editor = false })
  local map = function(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, nowait = true, desc = desc })
  end

  local function prompt_filter()
    ui_comp.input({ title = "Filter " .. state.mode .. " (empty clears)", default = state.filter }, function(val)
      if val == nil then
        return
      end
      state.filter = vim.trim(val)
      if state.mode == "history" or state.mode == "saved" then
        M.refresh_history()
      else
        M.render()
      end
    end)
  end

  local function toggle_or_open(prefer_browse)
    local node = M.node_at_cursor()
    if not node then
      return
    end
    if node.kind == "filter" then
      prompt_filter()
      return
    end
    if node.kind == "history_entry" or node.kind == "saved_entry" then
      M.open_history_entry(node)
      return
    end
    if node.kind == "trust_project" then
      store.trust_project_interactive(function() M.render() end)
      return
    end
    if node.kind == "add_connection" then
      connections.add_interactive()
      return
    end
    if prefer_browse and is_relation(node) then
      M.browse_object(node.profile, node.kind, node.schema, node.name, node.catalog)
      return
    end
    if node.has_children then
      if state.expanded[node.id] then
        state.expanded[node.id] = false
        sync_expanded_to_logical()
        M.render()
      else
        load_children(node, false)
      end
    elseif is_inspectable(node) then
      M.inspect_object(node.profile, node.kind, node.schema, node.name, node.catalog)
    end
  end

  local function expand_or_step_in()
    if state.mode ~= "catalog" then
      toggle_or_open(false)
      return
    end
    local node = M.node_at_cursor()
    if not node then
      return
    end
    if node.kind == "trust_project" or node.kind == "add_connection" or node.kind == "filter" then
      toggle_or_open(false)
      return
    end
    if node.has_children then
      if state.expanded[node.id] then
        local first_child = state.first_child_line[node.id]
        local w = active_win()
        if first_child and w then
          vim.api.nvim_win_set_cursor(w, { first_child, 0 })
        end
      else
        load_children(node, false)
      end
    elseif is_relation(node) then
      M.browse_object(node.profile, node.kind, node.schema, node.name, node.catalog)
    elseif is_inspectable(node) then
      M.inspect_object(node.profile, node.kind, node.schema, node.name, node.catalog)
    end
  end

  local function collapse_or_parent()
    if state.mode ~= "catalog" then
      return
    end
    local cur_line = vim.api.nvim_win_get_cursor(0)[1]
    local node = state.line_nodes[cur_line]
    if node and node.has_children and state.expanded[node.id] then
      state.expanded[node.id] = false
      sync_expanded_to_logical()
      M.render()
      return
    end
    local parent_line = state.line_parent[cur_line]
    local w = active_win()
    if parent_line and w then
      vim.api.nvim_win_set_cursor(w, { parent_line, 0 })
    end
  end

  local function close_parent_node()
    if state.filter ~= "" then
      state.filter = ""
      if state.mode == "catalog" then
        M.render()
      else
        M.refresh_history()
      end
      return true
    end
    local cur_line = vim.api.nvim_win_get_cursor(0)[1]
    local parent_line = state.line_parent[cur_line]
    if not parent_line then
      return
    end
    local pnode = state.line_nodes[parent_line]
    if pnode then
      state.expanded[pnode.id] = false
      sync_expanded_to_logical()
      M.render()
      local w = active_win()
      if w then
        vim.api.nvim_win_set_cursor(w, { parent_line, 0 })
      end
      return true
    end
  end

  local function collapse_all()
    state.expanded = {}
    sync_expanded_to_logical()
    M.render()
  end

  local function delete_node()
    local node = M.node_at_cursor()
    if state.mode == "history" or state.mode == "saved" then
      if not node or not node.entry then
        return
      end
      local e = node.entry
      ui_comp.confirm({
        title = "Delete Entry",
        message = string.format("Delete %s #%d?", state.mode == "saved" and "saved query" or "history entry", e.id),
        confirm_label = "Delete",
        danger = true,
      }, function(ok)
        if not ok then return end
        rpc.request("history.delete", { id = e.id }, function()
          M.refresh_history()
        end)
      end)
      return
    end

    if not node then
      connections.delete_interactive()
      return
    end
    if node.kind == "connection" then
      connections.delete_interactive(node.profile)
      return
    end
    if is_relation(node) or node.kind == "sequence" or node.kind == "function" or node.kind == "procedure" or node.kind == "trigger" then
      local entry = connections.get_active(node.profile)
      if not entry or entry.state ~= "connected" then
        return
      end
      ui_comp.confirm({
        title = "Generate DROP Draft",
        message = string.format("Open DROP SQL draft for %s %s.%s in editor?", node.kind, node.schema or "public", node.name),
        detail = "Only drafts SQL in a new tab; does not execute automatically.",
        confirm_label = "Open Draft",
        danger = true,
      }, function(ok)
        if not ok then return end
        rpc.request("metadata.generate_sql", {
          connection_id = entry.connection_id,
          kind = node.kind,
          catalog = node.catalog,
          schema = node.schema,
          name = node.name,
          action = "drop",
        }, function(err, res)
          if err then
            ui_comp.notify(err.message or "", vim.log.levels.ERROR)
            return
          end
          editor.open_scratch({
            profile = node.profile,
            schema = node.schema,
            sql = res.sql,
            title = node.name .. "-drop",
          })
        end)
      end)
      return
    end
    if node.profile then
      connections.delete_interactive(node.profile)
    end
  end

  local function edit_current()
    local node = M.node_at_cursor()
    if (state.mode == "history" or state.mode == "saved") and node and node.entry then
      local e = node.entry
      ui_comp.input({ title = "Saved query title", default = e.title or "" }, function(title)
        if not title or vim.trim(title) == "" then return end
        rpc.request("history.favorite", {
          id = e.id,
          favorite = true,
          title = vim.trim(title),
          tags = e.tags or "",
        }, function()
          M.refresh_history()
        end)
      end)
      return
    end
    if node and node.profile then
      connections.edit_interactive(node.profile)
    else
      connections.edit_interactive()
    end
  end

  local function copy_select_sql()
    local node = M.node_at_cursor()
    if not is_relation(node) then
      M.copy_cursor_name()
      return
    end
    local target = relation_name(node)
    local sql = string.format("SELECT * FROM %s LIMIT 100;", target)
    vim.fn.setreg('"', sql)
    pcall(vim.fn.setreg, "+", sql)
    ui_comp.notify("Copied SELECT query for " .. node.name, vim.log.levels.INFO)
  end

  local function toggle_connect(force_disconnect)
    local node = M.node_at_cursor()
    if not node or not node.profile then
      return
    end
    local entry = connections.get_active(node.profile)
    if (entry and entry.state == "connected") or force_disconnect then
      connections.disconnect(node.profile)
      state.expanded[conn_node_id(node.profile)] = false
      state.children[conn_node_id(node.profile)] = nil
      sync_expanded_to_logical()
      M.render()
    else
      connections.connect(node.profile, {}, function() M.render() end)
    end
  end

  local function open_scratch_for_node()
    local node = M.node_at_cursor()
    local prof = (node and node.profile) or connections.get_default_profile()
    editor.open_scratch({ profile = prof, schema = node and node.schema })
  end

  -- 3-Mode Sidebar Switching
  map("1", function() M.set_mode("catalog") end, "Sidebar: Catalog")
  map("2", function() M.set_mode("history") end, "Sidebar: History")
  map("3", function() M.set_mode("saved") end, "Sidebar: Saved")
  map("H", function()
    M.set_mode(state.mode == "catalog" and "saved" or (state.mode == "saved" and "history" or "catalog"))
  end, "Previous sidebar tab")
  map("L", function()
    M.set_mode(state.mode == "catalog" and "history" or (state.mode == "history" and "saved" or "catalog"))
  end, "Next sidebar tab")
  map("/", prompt_filter, "Filter current sidebar view")

  -- Tree navigation & CRUD
  map("<CR>", function() toggle_or_open(false) end, "Open / toggle node")
  map("<2-LeftMouse>", function()
    local m = vim.fn.getmousepos()
    local w = active_win()
    if m and w and m.winid == w and m.line and m.line >= 1 then
      pcall(vim.api.nvim_win_set_cursor, w, { m.line, 0 })
      toggle_or_open(false)
    end
  end, "Toggle / open node with mouse")
  map("o", function() toggle_or_open(true) end, "Open / browse table rows")
  map("l", expand_or_step_in, "Expand node or step into first child")
  map("<Right>", expand_or_step_in, "Expand node or step into first child")
  map("h", collapse_or_parent, "Collapse node or jump to parent")
  map("<Left>", collapse_or_parent, "Collapse node or jump to parent")
  map("<BS>", close_parent_node, "Clear filter or collapse parent")
  map("<Esc>", function()
    if close_parent_node() then
      return
    end
    if state.mode ~= "catalog" then
      M.set_mode("catalog")
    elseif layout.is_open() then
      layout.focus("editor")
    elseif state.split_origin and vim.api.nvim_win_is_valid(state.split_origin) then
      vim.api.nvim_set_current_win(state.split_origin)
    end
  end, "Back in Explorer")
  map("W", collapse_all, "Collapse all nodes")

  map("a", function() connections.add_interactive() end, "Add new database connection")
  map("A", function()
    require("qaero.core.actions").open_palette({ pane = "explorer", node = M.node_at_cursor() })
  end, "Open Contextual Action Palette")
  map("d", delete_node, "Delete connection/entry or DROP SQL draft")
  map("D", delete_node, "Delete connection/entry")
  map("e", edit_current, "Edit connection / rename saved query")
  map("r", edit_current, "Edit / rename connection or saved query")
  map("R", M.refresh_cursor, "Refresh & invalidate cache")
  map("gr", M.refresh_cursor, "Refresh & invalidate cache")
  map("i", M.inspect_cursor, "Inspect object DDL / query preview")
  map("K", M.inspect_cursor, "Preview object metadata & DDL")
  map("P", M.inspect_cursor, "Peek object metadata & DDL")
  map("b", function()
    local node = M.node_at_cursor()
    if is_relation(node) then
      M.browse_object(node.profile, node.kind, node.schema, node.name, node.catalog)
    end
  end, "Browse bounded preview rows")
  map("g", M.generate_sql_cursor, "Generate SQL template")
  map("y", M.copy_cursor_name, "Copy qualified name / SQL")
  map("Y", copy_select_sql, "Copy SELECT SQL")
  map("n", open_scratch_for_node, "New SQL tab / scratchpad")
  map("s", open_scratch_for_node, "New SQL tab / scratchpad")
  map("t", function()
    local node = M.node_at_cursor()
    if node and node.profile then
      connections.test(node.profile)
    end
  end, "Test connection & TLS")
  map("c", function() toggle_connect(false) end, "Connect / disconnect profile")
  map("x", function() toggle_connect(true) end, "Disconnect profile")
  map("f", function()
    if state.mode == "history" or state.mode == "saved" then
      local node = M.node_at_cursor()
      if node and node.entry then
        local e = node.entry
        if not e.is_favorite then
          ui_comp.input({ title = "Star query title", default = e.title or "" }, function(title)
            if title == nil then return end
            rpc.request("history.favorite", { id = e.id, favorite = true, title = vim.trim(title), tags = "" }, function()
              M.refresh_history()
            end)
          end)
        else
          rpc.request("history.favorite", { id = e.id, favorite = false, title = e.title or "", tags = "" }, function()
            M.refresh_history()
          end)
        end
      end
      return
    end
    M.find_table("")
  end, "Fuzzy catalog search / Toggle star")

  local function open_context_menu()
    local node = M.node_at_cursor()
    local menu = require("qaero.ui.menu")
    if state.mode == "history" or state.mode == "saved" then
      menu.open_actions(state.mode == "saved" and "Saved Queries" or "History Actions", {
        { key = "<CR>", label = "Open Query in New Editor Tab", hl = "QaeroConnectionActive", action = function() M.open_history_entry(node) end },
        { key = "i", label = "Preview Full SQL & Metadata", action = function() preview_history_entry(node) end },
        { key = "r", label = "Rename / Star Query", action = edit_current },
        { key = "y", label = "Copy SQL to Clipboard", action = M.copy_cursor_name },
        { key = "d", label = "Delete Entry", hl = "QaeroError", action = delete_node },
        { key = "/", label = "Filter List", action = prompt_filter },
        { key = "R", label = "Refresh List", action = M.refresh_cursor },
      })
      return
    end

    if not node or not node.profile then
      menu.open_actions("Catalog Tree Actions", {
        { key = "a", label = "Add New Connection", hl = "QaeroConnectionActive", action = function() connections.add_interactive() end },
        { key = "M", label = "Open Connections Manager", action = function() require("qaero.connections.manager").open() end },
        { key = "/", label = "Filter Catalog", action = prompt_filter },
        { key = "f", label = "Fuzzy Catalog Search", action = function() M.find_table("") end },
        { key = "R", label = "Refresh Catalog", action = M.refresh_cursor },
        { key = "A", label = "Open Action Palette", action = function() require("qaero.core.actions").open_palette({ pane = "explorer" }) end },
      })
      return
    end

    if node.kind == "connection" then
      local entry = connections.get_active(node.profile)
      local is_conn = entry and entry.state == "connected"
      menu.open_actions("Connection: " .. node.profile, {
        {
          key = "c",
          label = is_conn and "Disconnect" or "Connect",
          hl = is_conn and "QaeroStatusWarning" or "QaeroConnectionActive",
          action = function() toggle_connect(false) end,
        },
        { key = "t", label = "Test Connectivity & TLS", action = function() connections.test(node.profile) end },
        { key = "s", label = "New SQL Tab for " .. node.profile, action = open_scratch_for_node },
        {
          key = "b",
          label = "Bind Active Editor Tab to " .. node.profile,
          hl = "QaeroAccent",
          action = function()
            local cur_tab = require("qaero.editor.tabs").current()
            if cur_tab and cur_tab.buf and vim.api.nvim_buf_is_valid(cur_tab.buf) then
              connections.bind_buffer(cur_tab.buf, node.profile)
              ui_comp.notify("Bound active tab to " .. node.profile, vim.log.levels.INFO)
            end
          end,
        },
        { key = "i", label = "Inspect Connection Details", action = M.inspect_cursor },
        { key = "e", label = "Edit / Rename Profile", action = edit_current },
        { key = "d", label = "Delete Saved Profile", hl = "QaeroError", action = delete_node },
        { key = "R", label = "Refresh Metadata Cache", action = M.refresh_cursor },
      })
      return
    end

    if is_relation(node) then
      local qual = relation_name(node)
      menu.open_actions(string.format("%s.%s", node.schema or "public", node.name), {
        { key = "o", label = "Browse Preview Rows", hl = "QaeroConnectionActive", action = function() M.browse_object(node.profile, node.kind, node.schema, node.name, node.catalog) end },
        { key = "K", label = "Inspect Columns, Keys, Indexes & DDL", action = M.inspect_cursor },
        { key = "F", label = "View Referenced Tables (Foreign Keys)", action = function() M.show_relations(node.profile, node.schema, node.name, node.catalog) end },
        { key = "g", label = "Generate SQL Template", action = function() generate_sql_for_node(node) end },
        { key = "y", label = "Copy Qualified Name (" .. qual .. ")", action = M.copy_cursor_name },
        { key = "Y", label = "Copy SELECT Query", action = copy_select_sql },
        { key = "s", label = "New SQL Tab for " .. node.profile, action = open_scratch_for_node },
        { key = "d", label = "Generate DROP Draft (Review Only)", hl = "QaeroError", action = delete_node },
      }, "Profile: " .. node.profile)
      return
    end

    menu.open_actions(node.name or "Node", {
      { key = "K", label = "Inspect Metadata", action = M.inspect_cursor },
      { key = "s", label = "New SQL Tab", action = open_scratch_for_node },
      { key = "y", label = "Copy Name", action = M.copy_cursor_name },
      { key = "R", label = "Refresh Node", action = M.refresh_cursor },
      { key = "A", label = "Open Action Palette", action = function() require("qaero.core.actions").open_palette({ pane = "explorer", node = node }) end },
    }, "Profile: " .. node.profile)
  end

  local function show_explorer_help()
    require("qaero.core.actions").show_help("explorer", { node = M.node_at_cursor() })
  end

  local function resize_sidebar(delta)
    if layout.is_open() then
      layout.resize_sidebar(delta)
      M.render()
      pcall(function()
        require("qaero.editor.tabs").save_session()
      end)
    elseif state.split_win and vim.api.nvim_win_is_valid(state.split_win) then
      local cur = vim.api.nvim_win_get_width(state.split_win)
      local max_w = math.max(36, math.floor(vim.o.columns * 0.45))
      local next_w = math.max(24, math.min(max_w, cur + delta))
      pcall(vim.api.nvim_win_set_width, state.split_win, next_w)
      core_state.get().sidebar_width = next_w
      M.render()
    end
  end

  map(">", function() resize_sidebar(4) end, "Widen explorer sidebar")
  map("+", function() resize_sidebar(4) end, "Widen explorer sidebar")
  map("<", function() resize_sidebar(-4) end, "Narrow explorer sidebar")
  map("-", function() resize_sidebar(-4) end, "Narrow explorer sidebar")
  map("m", open_context_menu, "Open context action menu")
  map("M", function() require("qaero.connections.manager").open() end, "Open Connections Manager")
  map("?", show_explorer_help, "Open commands")
  map("g?", show_explorer_help, "Open commands")
  map("q", function()
    if layout.is_open() then
      layout.hide()
    else
      M.close()
    end
  end, "Hide studio / close explorer")
end

---Ensure the sidebar buffer exists and is registered with the Studio Layout Engine.
---@return integer
function M.ensure_buffer()
  -- Restore persisted expansion flags from logical workspace state when opening
  if next(state.expanded) == nil then
    local saved_exp = core_state.get().explorer_expanded
    if type(saved_exp) == "table" then
      for id, v in pairs(saved_exp) do
        if v then
          state.expanded[id] = true
        end
      end
    end
  end
  if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
    state.buf = vim.api.nvim_create_buf(false, true)
    vim.bo[state.buf].buftype = "nofile"
    vim.bo[state.buf].bufhidden = "hide"
    vim.bo[state.buf].swapfile = false
    vim.bo[state.buf].filetype = "qaero-explorer"
    vim.bo[state.buf].modifiable = false
    pcall(vim.api.nvim_buf_set_name, state.buf, "qaero://explorer")
    setup_explorer_keymaps(state.buf)
    vim.api.nvim_create_autocmd("CursorMoved", { buffer = state.buf, callback = update_entry_selection })
  end
  layout.set_buf("sidebar", state.buf)
  return state.buf
end

---Open the sidebar (focuses inside Studio if open, or opens standalone left split).
---@param focus boolean|nil
function M.open(focus)
  M.ensure_buffer()

  if layout.is_open() then
    if not layout.get_state().sidebar_visible then
      layout.toggle_sidebar()
    end
    M.render()
    if focus ~= false then
      layout.focus("sidebar")
    end
    if rpc.is_running() or vim.fn.filereadable(vim.fn.getcwd() .. "/.qaero.json") == 1 then
      store.sync()
    end
    return
  end

  if not state.split_win or not vim.api.nvim_win_is_valid(state.split_win) then
    local prev_win = vim.api.nvim_get_current_win()
    state.split_origin = prev_win
    local width = core_state.get().sidebar_width or (config.options.ui.explorer and config.options.ui.explorer.width) or 40
    vim.cmd(string.format("topleft vertical %dsplit", width))
    state.split_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(state.split_win, state.buf)
    vim.wo[state.split_win].wrap = false
    vim.wo[state.split_win].number = false
    vim.wo[state.split_win].relativenumber = false
    vim.wo[state.split_win].signcolumn = "no"
    vim.wo[state.split_win].cursorline = true
    vim.wo[state.split_win].winhighlight = theme.winhighlight(false, { cursorline = "QaeroTreeSelected" })
    vim.wo[state.split_win].winfixwidth = true
    if focus == false and vim.api.nvim_win_is_valid(prev_win) then
      vim.api.nvim_set_current_win(prev_win)
    end
  elseif focus ~= false then
    vim.api.nvim_set_current_win(state.split_win)
  end

  M.render()
  if rpc.is_running() or vim.fn.filereadable(vim.fn.getcwd() .. "/.qaero.json") == 1 then
    store.sync()
  end
end

function M.close()
  if layout.is_open() then
    if layout.get_state().sidebar_visible then
      layout.toggle_sidebar()
    end
    return
  end
  if state.split_win and vim.api.nvim_win_is_valid(state.split_win) then
    vim.api.nvim_win_close(state.split_win, false)
    state.split_win = nil
  end
end

function M.toggle()
  if layout.is_open() then
    layout.toggle_sidebar()
    M.render()
    return
  end
  if state.split_win and vim.api.nvim_win_is_valid(state.split_win) then
    M.close()
  else
    M.open(true)
  end
end

function M.is_open()
  if layout.is_open() then
    return layout.get_win("sidebar") ~= nil
  end
  return state.split_win ~= nil and vim.api.nvim_win_is_valid(state.split_win)
end

---Fuzzy catalog search across tables and views using the unified Picker (no eager tree expansion).
---@param pattern string|nil
function M.find_table(pattern)
  local prof = connections.get_buffer_profile(0) or connections.get_default_profile()
  if not prof and layout.is_open() then
    local cur_tab = require("qaero.editor.tabs").current()
    prof = cur_tab and cur_tab.profile
  end
  local entry = prof and connections.get_active(prof)

  local search_on = function(profile_name, sess_entry)
    rpc.request("metadata.find_tables", {
      connection_id = sess_entry.connection_id,
      pattern = pattern or "",
      include_system = config.options.ui.explorer.include_system == true,
      limit = 250,
    }, function(err, res)
      if err then
        ui_comp.notify("FindTable error: " .. (err.message or ""), vim.log.levels.ERROR)
        return
      end
      local tables = res.tables or {}
      if #tables == 0 then
        ui_comp.notify("No matching catalog objects found.", vim.log.levels.INFO)
        return
      end
      picker.select(tables, {
        title = string.format("Catalog Search (%s)", profile_name),
        initial_query = pattern or "",
        format_item = function(t)
          return table.concat(t.catalog and { t.catalog, t.schema, t.name } or { t.schema, t.name }, ".")
        end,
        format_category = function(t)
          return t.kind or "table"
        end,
        format_meta = function(t)
          return t.row_estimate ~= nil and (format_compact_count(t.row_estimate) .. " rows") or ""
        end,
      }, function(chosen)
        if not chosen then
          return
        end
        local obj_actions = {
          { id = "browse", label = "Browse records", category = "Action" },
          { id = "inspect", label = "Inspect columns, keys, indexes & DDL", category = "Action" },
          { id = "select", label = "Open SELECT template in new tab", category = "Action" },
          { id = "relations", label = "Inspect foreign key references", category = "Action" },
        }
        picker.select(obj_actions, {
          title = table.concat(chosen.catalog and { chosen.catalog, chosen.schema, chosen.name } or { chosen.schema, chosen.name }, "."),
        }, function(act)
          if not act then return end
          if act.id == "browse" then
            M.browse_object(profile_name, chosen.kind, chosen.schema, chosen.name, chosen.catalog)
          elseif act.id == "inspect" then
            M.inspect_object(profile_name, chosen.kind, chosen.schema, chosen.name, chosen.catalog)
          elseif act.id == "relations" then
            M.show_relations(profile_name, chosen.schema, chosen.name, chosen.catalog)
          elseif act.id == "select" then
            rpc.request("metadata.generate_sql", {
              connection_id = sess_entry.connection_id,
              kind = chosen.kind,
              catalog = chosen.catalog,
              schema = chosen.schema,
              name = chosen.name,
              action = "select",
              limit = config.options.results.batch_size or 100,
            }, function(gerr, gres)
              if gerr then
                ui_comp.notify(gerr.message or "", vim.log.levels.ERROR)
                return
              end
              editor.open_scratch({
                profile = profile_name,
                schema = chosen.schema,
                sql = gres.sql,
                title = chosen.name,
              })
            end)
          end
        end)
      end)
    end)
  end

  if prof and entry and entry.state == "connected" then
    search_on(prof, entry)
  else
    connections.pick_and_connect({
      prompt = "Select connection to search catalog:",
      on_selected = search_on,
    })
  end
end

---Expose internal tree state helpers for unit tests (pure state transition testing).
function M._get_state_for_test()
  return state
end

return M
