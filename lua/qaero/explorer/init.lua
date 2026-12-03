-- 3-Mode Sidebar: [1] Catalog (nvim-tree style + inline filter + counts) | [2] History | [3] Saved.
-- Renders inside the Floating Studio when open, or as a left split when toggled standalone.

local config = require("qaero.config")
local rpc = require("qaero.rpc.client")
local connections = require("qaero.connections")
local store = require("qaero.connections.store")
local editor = require("qaero.editor")
local security = require("qaero.security")
local icons = require("qaero.ui.icons")
local layout = require("qaero.ui.layout")

local M = {}

local ns = vim.api.nvim_create_namespace("qaero_explorer")

local state = {
  buf = nil,
  split_win = nil,
  mode = "catalog", -- "catalog" | "history" | "saved"
  filter = "",
  expanded = {}, -- node_id -> boolean
  children = {}, -- node_id -> list of child node structs
  loading = {}, -- node_id -> boolean
  line_nodes = {}, -- 1-based line -> node struct (catalog) or entry struct (history/saved)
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

local function show_info_float(title, lines, ft)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  if ft and ft ~= "" then
    vim.bo[buf].filetype = ft
  end
  local safe_lines = {}
  for _, l in ipairs(lines) do
    for _, seg in ipairs(vim.split(tostring(l or ""):gsub("\r\n", "\n"), "\n", { plain = true })) do
      safe_lines[#safe_lines + 1] = seg
    end
  end
  lines = safe_lines
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  local max_w = math.floor(vim.o.columns * 0.76)
  local max_h = math.floor(vim.o.lines * 0.72)
  local width = math.min(max_w, math.max(50, #title + 6))
  for _, l in ipairs(lines) do
    width = math.min(max_w, math.max(width, vim.fn.strdisplaywidth(l) + 4))
  end
  local height = math.min(max_h, math.max(6, #lines))

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = config.options.ui.float_border or "rounded",
    zindex = 60,
    title = " " .. title .. " ",
    title_pos = "center",
    footer = " q / <Esc> Close ",
    footer_pos = "center",
  })
  vim.wo[win].wrap = true
  local close = function()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  vim.keymap.set("n", "q", close, { buffer = buf, silent = true, nowait = true })
  vim.keymap.set("n", "<Esc>", close, { buffer = buf, silent = true, nowait = true })
end

local function conn_node_id(profile_name)
  return "conn:" .. profile_name
end

local function build_sidebar_chrome()
  local w = active_win()
  local win_w = (w and vim.api.nvim_win_is_valid(w)) and vim.api.nvim_win_get_width(w) or 30

  local tabs
  if win_w >= 42 then
    tabs = {
      { id = "catalog", label = " 1:" .. icons.get("catalog") .. " Catalog " },
      { id = "history", label = " 2:" .. icons.get("history") .. " History " },
      { id = "saved", label = " 3:" .. icons.get("saved") .. " Saved " },
    }
  elseif win_w >= 28 then
    tabs = {
      { id = "catalog", label = "1:" .. icons.get("catalog") .. "Cat" },
      { id = "history", label = "2:" .. icons.get("history") .. "Hist" },
      { id = "saved", label = "3:" .. icons.get("saved") .. "Sav" },
    }
  else
    tabs = {
      { id = "catalog", label = "1:" .. icons.get("catalog") },
      { id = "history", label = "2:" .. icons.get("history") },
      { id = "saved", label = "3:" .. icons.get("saved") },
    }
  end

  local chunks = { { " ", "Normal" } }
  for i, t in ipairs(tabs) do
    local hl = (state.mode == t.id) and "QaeroTabActive" or "QaeroTabInactive"
    chunks[#chunks + 1] = { t.label, hl }
    if i < #tabs then
      chunks[#chunks + 1] = { "│", "QaeroBorder" }
    end
  end
  chunks[#chunks + 1] = { " ", "Normal" }
  local footer = state.mode == "catalog"
      and " a:Add d:Del /:Filter ?:Help "
    or " <CR>:Open /:Filter f:Star d:Del "
  return chunks, footer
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
  if kind == "column" and extra and extra.primary_key then
    return icons.get("pk")
  end
  return icons.get(kind) or ""
end

local function build_catalog_lines()
  local lines = {}
  local hls = {}
  local line_nodes = {}
  local line_parent = {}
  local first_child_line = {}

  local function push(text, node, hl, parent_lnum)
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
    push(string.format(" %s Filter: %s  (<BS> clear)", icons.get("search"), state.filter), nil, "QaeroTruncated")
  else
    push(string.format(" %s / Filter catalog...", icons.get("search")), { id = "action:filter", kind = "filter" }, "Comment")
  end
  push("", nil, nil)

  local ps = store.project_status()
  if ps and ps.found and not ps.trusted then
    push(
      string.format(" ⚠ Trust .qaero.json (%d) [<CR>]", #(ps.profile_names or {})),
      { id = "action:trust_project", kind = "trust_project", has_children = false },
      "QaeroUncertain"
    )
    push("", nil, nil)
  end

  local profiles = connections.list_configured()
  if #profiles == 0 then
    push(" (no connections yet)", nil, "Comment")
    push(
      " Press 'a' to add a database",
      { id = "action:add", kind = "add_connection", has_children = false },
      "QaeroConnected"
    )
    return lines, hls, line_nodes, line_parent, first_child_line
  end

  local q = state.filter:lower()

  local function render_node(node, depth, parent_lnum)
    if q ~= "" and not node_matches_filter(node, q) then
      return nil
    end
    local indent = string.rep("  ", depth)
    local exp = state.expanded[node.id] == true or (q ~= "" and state.children[node.id] ~= nil)
    local arrow = " "
    if node.has_children then
      if state.loading[node.id] then
        arrow = "…"
      elseif exp then
        arrow = "▾"
      else
        arrow = "▸"
      end
    end

    local glyph = node_icon(node.kind, node.extra)
    local glyph_str = glyph ~= "" and (glyph .. " ") or ""
    local suffix = ""
    local hl = nil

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
        suffix = suffix .. " (" .. db_name .. ")"
      end
      if env ~= "" then
        local short_env = env == "development" and "dev" or (env == "production" and "PROD" or env)
        suffix = suffix .. " [" .. short_env .. "]"
      end
      if ro then
        suffix = suffix .. " [RO]"
      end
      if entry and entry.state == "connected" then
        hl = "QaeroConnected"
      elseif entry and entry.state == "uncertain" then
        suffix = suffix .. " [!]"
        hl = "QaeroUncertain"
      else
        hl = "QaeroDisconnected"
      end
    elseif node.kind == "database" then
      suffix = " (db)"
      hl = "QaeroAccent"
    elseif node.kind == "schema" then
      hl = "QaeroTreeFolder"
    elseif node.kind == "folder" then
      local kids = state.children[node.id]
      if kids then
        suffix = string.format(" (%d)", #kids)
      end
      hl = "QaeroTreeFolder"
    elseif node.kind == "table" then
      hl = "QaeroTreeTable"
    elseif node.kind == "view" or node.kind == "materialized_view" then
      hl = "QaeroTreeView"
    elseif node.kind == "column" then
      local extra = node.extra or {}
      local pk = extra.primary_key and " [PK]" or ""
      local dtype = extra.data_type and (" : " .. extra.data_type) or ""
      suffix = pk .. dtype
      hl = "QaeroTreeColumn"
    elseif node.kind == "index" or node.kind == "constraint" then
      hl = "Comment"
    end

    local my_lnum = push(
      string.format(" %s%s %s%s%s", indent, arrow, glyph_str, node.label or node.name, suffix),
      node,
      hl,
      parent_lnum
    )

    if exp then
      local kids = state.children[node.id]
      if kids then
        if #kids == 0 then
          push(" " .. string.rep("  ", depth + 1) .. "  (empty)", nil, "Comment", my_lnum)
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

  return lines, hls, line_nodes, line_parent, first_child_line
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

local function build_history_lines(entries, is_saved)
  local lines = {}
  local hls = {}
  local line_nodes = {}

  local function push(text, item, hl)
    local lnum = #lines
    lines[#lines + 1] = text
    line_nodes[#lines] = item
    if hl then
      hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #text, hl = hl }
    end
  end

  local filter_prompt = is_saved and "/ Filter saved queries..." or "/ Search query history..."
  if state.filter ~= "" then
    push(string.format(" %s Filter: %s  (<BS> clear)", icons.get("search"), state.filter), nil, "QaeroTruncated")
  else
    push(string.format(" %s %s", icons.get("search"), filter_prompt), { kind = "filter" }, "Comment")
  end
  push("", nil, nil)

  if state.history_loading then
    push(" ⏳ Loading...", nil, "Comment")
    return lines, hls, line_nodes, {}, {}
  end

  if not entries or #entries == 0 then
    if is_saved then
      push(" (no saved queries yet)", nil, "Comment")
      push(" Star a tab with <leader>dS", nil, "QaeroHint")
      push(" or press `f` in History.", nil, "QaeroHint")
    else
      push(" (no query history yet)", nil, "Comment")
    end
    return lines, hls, line_nodes, {}, {}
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

    local sym = e.is_favorite and icons.get("star")
      or (e.status == "ok" and icons.get("ok") or (e.status == "canceled" and icons.get("canceled") or icons.get("err")))
    local hl = e.is_favorite and "QaeroAccent"
      or (e.status == "ok" and "QaeroConnected" or (e.status == "canceled" and "QaeroWarn" or "QaeroError"))

    local preview = (e.sql or ""):gsub("%s+", " "):gsub("^%s+", "")
    local label
    if is_saved and e.title and e.title ~= "" then
      label = string.format(" %s %s (%s)", sym, e.title, e.profile_name or "?")
    else
      local tm = (e.created_at or ""):sub(12, 16)
      label = string.format(" %s %s %s", sym, tm, preview:sub(1, 36))
    end
    push(label, { kind = is_saved and "saved_entry" or "history_entry", entry = e }, hl)
  end

  return lines, hls, line_nodes, {}, {}
end

---Refresh SQLite history / saved queries list asynchronously.
---@param cb fun()|nil
function M.refresh_history(cb)
  state.history_loading = true
  M.render()
  local fav_only = state.mode == "saved"
  rpc.request("history.search", {
    query = state.filter or "",
    favorites_only = fav_only,
    limit = 100,
  }, function(err, res)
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

---Re-render the sidebar buffer if open.
function M.render()
  if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
    return
  end
  local win = active_win()
  local cursor = win and vim.api.nvim_win_get_cursor(win) or nil

  local lines, hls, line_nodes, line_parent, first_child_line
  if state.mode == "history" then
    lines, hls, line_nodes, line_parent, first_child_line = build_history_lines(state.history_entries, false)
  elseif state.mode == "saved" then
    lines, hls, line_nodes, line_parent, first_child_line = build_history_lines(state.saved_entries, true)
  else
    lines, hls, line_nodes, line_parent, first_child_line = build_catalog_lines()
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

  if layout.is_open() then
    local title_chunks, footer = build_sidebar_chrome()
    layout.set_chrome("sidebar", title_chunks, footer)
  elseif state.split_win and vim.api.nvim_win_is_valid(state.split_win) then
    vim.wo[state.split_win].winbar = string.format(" QAERO [%s] · 1-3:Tabs ?:Help ", state.mode:upper())
  end

  if cursor and win and vim.api.nvim_win_is_valid(win) then
    local clamped = math.min(cursor[1], math.max(1, #lines))
    pcall(vim.api.nvim_win_set_cursor, win, { clamped, cursor[2] })
  end
end

connections.on_change(function()
  M.render()
end)

local function load_children(node, force_refresh, cb)
  local entry = connections.get_active(node.profile)
  if not entry or entry.state ~= "connected" then
    connections.connect(node.profile, {}, function(err)
      if err then
        vim.notify("Qaero: " .. security.redact(err.message or "connect failed"), vim.log.levels.ERROR)
        return
      end
      load_children(node, force_refresh, cb)
    end)
    return
  end

  if node.kind == "schema" then
    local base = string.format("%s:%s", node.profile, node.schema)
    local caps = entry.capabilities or {}
    local has_caps = next(caps) ~= nil
    local folders = {
      { id = "folder:tables:" .. base, kind = "folder", list_kind = "tables", profile = node.profile, schema = node.schema, name = "tables", has_children = true },
    }
    if not has_caps or caps.views ~= false then
      folders[#folders + 1] = { id = "folder:views:" .. base, kind = "folder", list_kind = "views", profile = node.profile, schema = node.schema, name = "views", has_children = true }
    end
    if not has_caps or caps.materialized_views then
      folders[#folders + 1] = { id = "folder:matviews:" .. base, kind = "folder", list_kind = "materialized_views", profile = node.profile, schema = node.schema, name = "materialized views", has_children = true }
    end
    if caps.triggers then
      folders[#folders + 1] = { id = "folder:triggers:" .. base, kind = "folder", list_kind = "triggers", profile = node.profile, schema = node.schema, name = "triggers", has_children = true }
    end
    if not has_caps or caps.functions then
      folders[#folders + 1] = { id = "folder:functions:" .. base, kind = "folder", list_kind = "functions", profile = node.profile, schema = node.schema, name = "functions", has_children = true }
    end
    if not has_caps or caps.sequences then
      folders[#folders + 1] = { id = "folder:sequences:" .. base, kind = "folder", list_kind = "sequences", profile = node.profile, schema = node.schema, name = "sequences", has_children = true }
    end
    if not has_caps or caps.types then
      folders[#folders + 1] = { id = "folder:types:" .. base, kind = "folder", list_kind = "types", profile = node.profile, schema = node.schema, name = "types", has_children = true }
    end
    state.children[node.id] = folders
    state.expanded[node.id] = true
    M.render()
    if cb then
      cb()
    end
    return
  end

  if node.kind == "table" or node.kind == "view" or node.kind == "materialized_view" then
    local base = string.format("%s:%s.%s", node.profile, node.schema, node.name)
    local kids = {
      { id = "folder:cols:" .. base, kind = "folder", list_kind = "columns", profile = node.profile, schema = node.schema, parent = node.name, name = "columns", has_children = true },
    }
    if node.kind == "table" or node.kind == "materialized_view" then
      kids[#kids + 1] = { id = "folder:idxs:" .. base, kind = "folder", list_kind = "indexes", profile = node.profile, schema = node.schema, parent = node.name, name = "indexes", has_children = true }
    end
    if node.kind == "table" then
      kids[#kids + 1] = { id = "folder:cons:" .. base, kind = "folder", list_kind = "constraints", profile = node.profile, schema = node.schema, parent = node.name, name = "constraints", has_children = true }
    end
    state.children[node.id] = kids
    state.expanded[node.id] = true
    M.render()
    if cb then
      cb()
    end
    return
  end

  local list_kind = "schemas"
  if node.kind == "folder" then
    list_kind = node.list_kind
  end

  state.loading[node.id] = true
  M.render()

  rpc.request("metadata.list", {
    connection_id = entry.connection_id,
    kind = list_kind,
    schema = node.schema,
    parent = node.parent,
    include_system = config.options.ui.explorer.include_system == true,
    force_refresh = force_refresh == true,
  }, function(err, res)
    state.loading[node.id] = nil
    if err then
      vim.notify("Qaero metadata error: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
      M.render()
      return
    end
    local kids = {}
    for _, obj in ipairs(res.objects or {}) do
      kids[#kids + 1] = {
        id = node.profile .. ":" .. (obj.id or (obj.kind .. ":" .. obj.name)),
        kind = obj.kind,
        profile = node.profile,
        schema = obj.schema or node.schema,
        name = obj.name,
        owner = obj.owner,
        comment = obj.comment,
        has_children = obj.has_children == true,
        extra = obj.extra,
      }
    end
    if node.kind == "connection" then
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
    M.render()
    if cb then
      cb()
    end
  end)
end

local function node_at_cursor()
  local line = vim.api.nvim_win_get_cursor(0)[1]
  return state.line_nodes[line]
end

---Browse a table/view with a safe bounded preview query.
function M.browse_object(profile, kind, schema, name)
  local entry = connections.get_active(profile)
  if not entry or entry.state ~= "connected" then
    vim.notify("Qaero: Connect to " .. profile .. " first.", vim.log.levels.WARN)
    return
  end
  local limit = config.options.results.batch_size or 100
  rpc.request("metadata.generate_sql", {
    connection_id = entry.connection_id,
    kind = kind,
    schema = schema,
    name = name,
    action = "browse",
    limit = limit,
  }, function(err, res)
    if err then
      vim.notify("Qaero: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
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
    })
  end)
end

---Inspect object metadata and definition in a floating window.
function M.inspect_object(profile, kind, schema, name)
  local entry = connections.get_active(profile)
  if not entry or entry.state ~= "connected" then
    return
  end
  rpc.request("metadata.describe", {
    connection_id = entry.connection_id,
    kind = kind,
    schema = schema,
    name = name,
  }, function(err, res)
    if err then
      vim.notify("Qaero describe error: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
      return
    end
    local d = res.details or {}
    local out = {
      string.format("-- %s %s.%s", (d.kind or kind):upper(), d.schema or schema or "", d.name or name),
      string.format("-- Owner: %s", d.owner or "?"),
    }
    if d.row_estimate ~= nil then
      out[#out + 1] = string.format("-- Estimated rows: %s", tostring(d.row_estimate))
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

local function generate_sql_for_node(node)
  if not node or not node.profile then
    return
  end
  local entry = connections.get_active(node.profile)
  if not entry or entry.state ~= "connected" then
    return
  end
  local actions = { "select", "insert", "update", "delete", "create", "drop" }
  vim.ui.select(actions, {
    prompt = string.format("Generate SQL for %s.%s:", node.schema or "public", node.name),
  }, function(action)
    if not action then
      return
    end
    rpc.request("metadata.generate_sql", {
      connection_id = entry.connection_id,
      kind = node.kind,
      schema = node.schema,
      name = node.name,
      action = action,
      limit = config.options.results.batch_size or 100,
    }, function(err, res)
      if err then
        vim.notify("Qaero: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
        return
      end
      editor.open_scratch({
        profile = node.profile,
        schema = node.schema,
        sql = res.sql,
        title = string.format("%s-%s", node.name, action),
      })
    end)
  end)
end

local function setup_explorer_keymaps(buf)
  layout.bind_studio_nav(buf, { is_editor = false })
  local map = function(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, nowait = true, desc = desc })
  end

  local function is_relation(node)
    return node and (node.kind == "table" or node.kind == "view" or node.kind == "materialized_view")
  end
  local function is_inspectable(node)
    return is_relation(node) or (node and (node.kind == "function" or node.kind == "procedure" or node.kind == "trigger"))
  end

  local function prompt_filter()
    vim.ui.input({ prompt = "Filter " .. state.mode .. " (empty clears): ", default = state.filter }, function(val)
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

  local function open_history_entry(node)
    local e = node and node.entry
    if not e then
      return
    end
    local title = (e.title and e.title ~= "") and e.title or string.format("History #%d", e.id or 0)
    editor.open_scratch({
      profile = e.profile_name,
      sql = e.sql,
      title = title,
    })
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
    show_info_float(e.title ~= "" and e.title or ("History #" .. tostring(e.id or "")), out, "sql")
  end

  local function toggle_or_open(prefer_browse)
    local node = node_at_cursor()
    if not node then
      return
    end
    if node.kind == "filter" then
      prompt_filter()
      return
    end
    if node.kind == "history_entry" or node.kind == "saved_entry" then
      open_history_entry(node)
      return
    end
    if node.kind == "trust_project" then
      store.prompt_trust_project(function() M.render() end)
      return
    end
    if node.kind == "add_connection" then
      connections.add_interactive()
      return
    end
    if prefer_browse and is_relation(node) then
      M.browse_object(node.profile, node.kind, node.schema, node.name)
      return
    end
    if node.has_children then
      if state.expanded[node.id] then
        state.expanded[node.id] = false
        M.render()
      else
        load_children(node, false)
      end
    elseif is_inspectable(node) then
      M.inspect_object(node.profile, node.kind, node.schema, node.name)
    end
  end

  local function expand_or_step_in()
    if state.mode ~= "catalog" then
      toggle_or_open(false)
      return
    end
    local node = node_at_cursor()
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
      M.browse_object(node.profile, node.kind, node.schema, node.name)
    elseif is_inspectable(node) then
      M.inspect_object(node.profile, node.kind, node.schema, node.name)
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
      return
    end
    local cur_line = vim.api.nvim_win_get_cursor(0)[1]
    local parent_line = state.line_parent[cur_line]
    if not parent_line then
      return
    end
    local pnode = state.line_nodes[parent_line]
    if pnode then
      state.expanded[pnode.id] = false
      M.render()
      local w = active_win()
      if w then
        vim.api.nvim_win_set_cursor(w, { parent_line, 0 })
      end
    end
  end

  local function collapse_all()
    state.expanded = {}
    M.render()
  end

  local function delete_node()
    local node = node_at_cursor()
    if state.mode == "history" or state.mode == "saved" then
      if not node or not node.entry then
        return
      end
      local e = node.entry
      vim.ui.select({ "Cancel", "Delete entry" }, {
        prompt = string.format("Delete %s #%d?", state.mode == "saved" and "saved query" or "history entry", e.id),
      }, function(choice)
        if choice ~= "Delete entry" then
          return
        end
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
      vim.ui.select({ "Cancel", "Open DROP SQL draft in editor" }, {
        prompt = string.format("Generate DROP draft for %s %s.%s?", node.kind, node.schema or "public", node.name),
      }, function(choice)
        if choice ~= "Open DROP SQL draft in editor" then
          return
        end
        rpc.request("metadata.generate_sql", {
          connection_id = entry.connection_id,
          kind = node.kind,
          schema = node.schema,
          name = node.name,
          action = "drop",
        }, function(err, res)
          if err then
            vim.notify("Qaero: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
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
    local node = node_at_cursor()
    if (state.mode == "history" or state.mode == "saved") and node and node.entry then
      local e = node.entry
      vim.ui.input({ prompt = "Saved query title: ", default = e.title or "" }, function(title)
        if not title or vim.trim(title) == "" then
          return
        end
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

  local function refresh_current()
    if state.mode == "history" or state.mode == "saved" then
      M.refresh_history()
      return
    end
    local node = node_at_cursor()
    if not node or not node.profile then
      store.sync(function() M.render() end)
      return
    end
    local entry = connections.get_active(node.profile)
    if entry and entry.state == "connected" then
      rpc.request("metadata.refresh", { connection_id = entry.connection_id }, function()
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

  local function copy_node_name()
    local node = node_at_cursor()
    if not node then
      return
    end
    if node.entry and node.entry.sql then
      vim.fn.setreg('"', node.entry.sql)
      pcall(vim.fn.setreg, "+", node.entry.sql)
      vim.notify("Qaero: Copied query SQL", vim.log.levels.INFO)
      return
    end
    local text = node.name or ""
    if is_relation(node) and node.schema then
      if node.schema == "main" then
        text = string.format('"%s"', node.name)
      else
        text = string.format('"%s"."%s"', node.schema, node.name)
      end
    elseif node.kind == "connection" then
      text = node.profile or node.name
    end
    if text ~= "" then
      vim.fn.setreg('"', text)
      pcall(vim.fn.setreg, "+", text)
      vim.notify("Qaero: Copied " .. text, vim.log.levels.INFO)
    end
  end

  local function copy_select_sql()
    local node = node_at_cursor()
    if not is_relation(node) then
      copy_node_name()
      return
    end
    local target
    if node.schema == "main" then
      target = string.format('"%s"', node.name)
    else
      target = string.format('"%s"."%s"', node.schema or "public", node.name)
    end
    local sql = string.format("SELECT * FROM %s LIMIT 100;", target)
    vim.fn.setreg('"', sql)
    pcall(vim.fn.setreg, "+", sql)
    vim.notify("Qaero: Copied SELECT query for " .. node.name, vim.log.levels.INFO)
  end

  local function inspect_current()
    local node = node_at_cursor()
    if (state.mode == "history" or state.mode == "saved") and node and node.entry then
      preview_history_entry(node)
      return
    end
    if is_inspectable(node) then
      M.inspect_object(node.profile, node.kind, node.schema, node.name)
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

  local function toggle_connect(force_disconnect)
    local node = node_at_cursor()
    if not node or not node.profile then
      return
    end
    local entry = connections.get_active(node.profile)
    if (entry and entry.state == "connected") or force_disconnect then
      connections.disconnect(node.profile)
      state.expanded[conn_node_id(node.profile)] = false
      state.children[conn_node_id(node.profile)] = nil
      M.render()
    else
      connections.connect(node.profile, {}, function() M.render() end)
    end
  end

  local function open_scratch_for_node()
    local node = node_at_cursor()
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

  -- nvim-tree / neo-tree navigation & CRUD
  map("<CR>", function() toggle_or_open(false) end, "Open / toggle node")
  map("o", function() toggle_or_open(true) end, "Open / browse table rows")
  map("l", expand_or_step_in, "Expand node or step into first child")
  map("<Right>", expand_or_step_in, "Expand node or step into first child")
  map("h", collapse_or_parent, "Collapse node or jump to parent")
  map("<Left>", collapse_or_parent, "Collapse node or jump to parent")
  map("<BS>", close_parent_node, "Clear filter or collapse parent")
  map("W", collapse_all, "Collapse all nodes")

  map("a", function() connections.add_interactive() end, "Add new database connection")
  map("d", delete_node, "Delete connection/entry or DROP SQL draft")
  map("D", delete_node, "Delete connection/entry")
  map("e", edit_current, "Edit connection / rename saved query")
  map("r", edit_current, "Edit / rename connection or saved query")
  map("R", refresh_current, "Refresh & invalidate cache")
  map("gr", refresh_current, "Refresh & invalidate cache")

  map("i", inspect_current, "Inspect object DDL / query preview")
  map("K", inspect_current, "Inspect object DDL / query preview")
  map("P", inspect_current, "Peek object metadata & DDL")
  map("b", function()
    local node = node_at_cursor()
    if is_relation(node) then
      M.browse_object(node.profile, node.kind, node.schema, node.name)
    end
  end, "Browse bounded preview rows")
  map("g", function()
    local node = node_at_cursor()
    if is_relation(node) then
      generate_sql_for_node(node)
    end
  end, "Generate SQL template")
  map("y", copy_node_name, "Copy qualified name / SQL")
  map("Y", copy_select_sql, "Copy SELECT SQL")
  map("n", open_scratch_for_node, "New SQL tab / scratchpad")
  map("s", open_scratch_for_node, "New SQL tab / scratchpad")
  map("t", function()
    local node = node_at_cursor()
    if node and node.profile then
      connections.test(node.profile)
    end
  end, "Test connection & TLS")
  map("c", function() toggle_connect(false) end, "Connect / disconnect profile")
  map("x", function() toggle_connect(true) end, "Disconnect profile")
  map("f", function()
    if (state.mode == "history" or state.mode == "saved") then
      local node = node_at_cursor()
      if node and node.entry then
        local e = node.entry
        if not e.is_favorite then
          vim.ui.input({ prompt = "Star query title: ", default = e.title or "" }, function(title)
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
  end, "Find table (Catalog) / Toggle star (History)")

  local function open_context_menu()
    local node = node_at_cursor()
    local menu = require("qaero.ui.menu")
    if state.mode == "history" or state.mode == "saved" then
      menu.open_actions(state.mode == "saved" and "Saved Queries" or "History Actions", {
        { key = "<CR>", label = "Open Query in New Editor Tab", hl = "QaeroConnected", action = function() open_history_entry(node) end },
        { key = "i", label = "Preview Full SQL & Metadata", action = function() preview_history_entry(node) end },
        { key = "r", label = "Rename / Star Query", action = edit_current },
        { key = "y", label = "Copy SQL to Clipboard", action = copy_node_name },
        { key = "d", label = "Delete Entry", hl = "QaeroError", action = delete_node },
        { key = "/", label = "Filter List", action = prompt_filter },
        { key = "R", label = "Refresh List", action = refresh_current },
      })
      return
    end

    if not node or not node.profile then
      menu.open_actions("Catalog Tree Actions", {
        { key = "a", label = "Add New Connection", hl = "QaeroConnected", action = function() connections.add_interactive() end },
        { key = "M", label = "Open Connections Manager", action = function() require("qaero.connections.manager").open() end },
        { key = "/", label = "Filter Catalog", action = prompt_filter },
        { key = "R", label = "Refresh Catalog", action = refresh_current },
        { key = "g", label = "Open Qaero Command Menu", action = function() menu.open_main_menu() end },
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
          hl = is_conn and "QaeroTruncated" or "QaeroConnected",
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
              vim.notify("Qaero: Bound active tab to " .. node.profile, vim.log.levels.INFO)
            end
          end,
        },
        { key = "i", label = "Inspect Connection Details", action = inspect_current },
        { key = "e", label = "Edit / Rename Profile", action = edit_current },
        { key = "d", label = "Delete Saved Profile", hl = "QaeroError", action = delete_node },
        { key = "R", label = "Refresh Metadata Cache", action = refresh_current },
        { key = "M", label = "Open Connections Manager", action = function() require("qaero.connections.manager").open() end },
      })
      return
    end

    if is_relation(node) then
      local qual = (node.schema == "main") and string.format('"%s"', node.name)
        or string.format('"%s"."%s"', node.schema or "public", node.name)
      menu.open_actions(string.format("%s.%s", node.schema or "public", node.name), {
        { key = "o", label = "Browse Preview Rows", hl = "QaeroConnected", action = function() M.browse_object(node.profile, node.kind, node.schema, node.name) end },
        { key = "i", label = "Inspect Columns, Indexes & DDL", action = inspect_current },
        { key = "g", label = "Generate SQL Template", action = function() generate_sql_for_node(node) end },
        { key = "y", label = "Copy Qualified Name (" .. qual .. ")", action = copy_node_name },
        { key = "Y", label = "Copy SELECT Query", action = copy_select_sql },
        { key = "s", label = "New SQL Tab for " .. node.profile, action = open_scratch_for_node },
        {
          key = "b",
          label = "Bind Active Editor Tab to " .. node.profile,
          hl = "QaeroAccent",
          action = function()
            local cur_tab = require("qaero.editor.tabs").current()
            if cur_tab and cur_tab.buf and vim.api.nvim_buf_is_valid(cur_tab.buf) then
              connections.bind_buffer(cur_tab.buf, node.profile)
              vim.notify("Qaero: Bound active tab to " .. node.profile, vim.log.levels.INFO)
            end
          end,
        },
        { key = "d", label = "Generate DROP Draft (Review Only)", hl = "QaeroError", action = delete_node },
      }, "Profile: " .. node.profile)
      return
    end

    menu.open_actions(node.name or "Node", {
      { key = "s", label = "New SQL Tab", action = open_scratch_for_node },
      { key = "y", label = "Copy Name", action = copy_node_name },
      { key = "R", label = "Refresh Node", action = refresh_current },
      { key = "a", label = "Add New Connection", action = function() connections.add_interactive() end },
      { key = "M", label = "Open Connections Manager", action = function() require("qaero.connections.manager").open() end },
    }, "Profile: " .. node.profile)
  end

  local function show_explorer_help()
    require("qaero.ui.menu").show_help("Qaero Sidebar Shortcuts", {
      {
        title = "Sidebar Modes & Filter",
        items = {
          { key = "1 / 2 / 3", label = "Switch Catalog / History / Saved (also H / L)" },
          { key = "/", label = "Inline live filter (press <BS> to clear)", action = prompt_filter },
          { key = "z / Z", label = "Maximize studio / zoom Sidebar pane" },
        },
      },
      {
        title = "Tree Navigation (nvim-tree style)",
        items = {
          { key = "l / <Right>", label = "Expand node (or step into first child)" },
          { key = "h / <Left>", label = "Collapse node (or jump to parent)" },
          { key = "<CR>", label = "Toggle expand / open history query" },
          { key = "o / b", label = "Open / browse preview rows on table or view" },
          { key = "<BS> / W", label = "Clear filter / collapse parent / collapse all" },
          { key = "f", label = "Find table (Catalog) / Star entry (History)" },
          { key = "R", label = "Refresh & invalidate metadata cache", action = refresh_current },
        },
      },
      {
        title = "Connections, Inspect & SQL",
        items = {
          { key = "a", label = "Add new database connection", hl = "QaeroConnected", action = function() connections.add_interactive() end },
          { key = "e / r", label = "Edit / rename connection or saved query", action = edit_current },
          { key = "d", label = "Delete connection / entry / DROP SQL draft", hl = "QaeroError", action = delete_node },
          { key = "i / K", label = "Inspect columns, indexes, DDL / preview SQL", action = inspect_current },
          { key = "g / s", label = "Generate SQL template / new SQL tab" },
          { key = "y / Y", label = "Copy qualified name / copy SELECT query", action = copy_node_name },
          { key = "t / c / x", label = "Test / connect / disconnect profile" },
          { key = "m / M", label = "Context menu / Connections Manager dashboard", action = open_context_menu },
        },
      },
    })
  end

  map("m", open_context_menu, "Open context action menu")
  map("M", function() require("qaero.connections.manager").open() end, "Open Connections Manager Dashboard")
  map("?", show_explorer_help, "Show sidebar shortcuts")
  map("g?", show_explorer_help, "Show sidebar shortcuts")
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
  if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
    state.buf = vim.api.nvim_create_buf(false, true)
    vim.bo[state.buf].buftype = "nofile"
    vim.bo[state.buf].bufhidden = "hide"
    vim.bo[state.buf].swapfile = false
    vim.bo[state.buf].filetype = "qaero-explorer"
    vim.bo[state.buf].modifiable = false
    pcall(vim.api.nvim_buf_set_name, state.buf, "qaero://explorer")
    setup_explorer_keymaps(state.buf)
  end
  layout.set_buf("sidebar", state.buf)
  return state.buf
end

---Open the sidebar (focuses inside Floating Studio if open, or opens standalone left split).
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
    local width = (config.options.ui.explorer and config.options.ui.explorer.width) or 34
    vim.cmd(string.format("topleft vertical %dsplit", width))
    state.split_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(state.split_win, state.buf)
    vim.wo[state.split_win].wrap = false
    vim.wo[state.split_win].number = false
    vim.wo[state.split_win].relativenumber = false
    vim.wo[state.split_win].signcolumn = "no"
    vim.wo[state.split_win].cursorline = true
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

---Find a table/view across the active connection via `vim.ui.select`.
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
      limit = 200,
    }, function(err, res)
      if err then
        vim.notify("Qaero FindTable error: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
        return
      end
      local tables = res.tables or {}
      if #tables == 0 then
        vim.notify("Qaero: No matching tables found.", vim.log.levels.INFO)
        return
      end
      vim.ui.select(tables, {
        prompt = string.format("Tables in %s:", profile_name),
        format_item = function(t)
          local est = t.row_estimate ~= nil and string.format(" (~%d rows)", t.row_estimate) or ""
          return string.format("%s.%s [%s]%s", t.schema, t.name, t.kind, est)
        end,
      }, function(chosen)
        if not chosen then
          return
        end
        vim.ui.select({ "Browse rows", "Inspect structure & DDL", "Open SELECT template" }, {
          prompt = string.format("Action for %s.%s:", chosen.schema, chosen.name),
        }, function(action)
          if action == "Browse rows" then
            M.browse_object(profile_name, chosen.kind, chosen.schema, chosen.name)
          elseif action == "Inspect structure & DDL" then
            M.inspect_object(profile_name, chosen.kind, chosen.schema, chosen.name)
          elseif action == "Open SELECT template" then
            rpc.request("metadata.generate_sql", {
              connection_id = sess_entry.connection_id,
              kind = chosen.kind,
              schema = chosen.schema,
              name = chosen.name,
              action = "select",
              limit = config.options.results.batch_size or 100,
            }, function(gerr, gres)
              if gerr then
                vim.notify("Qaero: " .. security.redact(gerr.message or ""), vim.log.levels.ERROR)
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
      prompt = "Select connection to find tables:",
      on_selected = search_on,
    })
  end
end

return M
