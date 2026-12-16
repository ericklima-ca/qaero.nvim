-- Redesigned 4-Tab Output, High-Performance Data Grid, Selection, Column Manager,
-- Multi-Mode Record Inspector Bridge, Pinned Result Sets & Side-by-Side Comparison.
-- Uses `nvim_set_decoration_provider` for O(visible_rows) semantic, alternating-row,
-- cursor-cell, and selection highlighting even on 10,000+ row results!

local config = require("qaero.config")
local core_state = require("qaero.core.state")
local rpc = require("qaero.rpc.client")
local icons = require("qaero.ui.icons")
local layout = require("qaero.ui.layout")
local renderer = require("qaero.results.renderer")
local drawer = require("qaero.results.drawer")
local filter = require("qaero.results.filter")
local ui_comp = require("qaero.ui.components")
local picker = require("qaero.ui.picker")
local history_summary = require("qaero.history.summary")

local M = {}

local ns_body = vim.api.nvim_create_namespace("qaero_results_body")
local ns_hdr = vim.api.nvim_create_namespace("qaero_results_header")
local ns_decor = vim.api.nvim_create_namespace("qaero_results_decor")
local ns_cmp = vim.api.nvim_create_namespace("qaero_results_compare")

local decor_registered = false

local function default_output()
  return {
    active_view = "data", -- "data" | "explain" | "messages" | "runs"
    query_id = nil,
    connection_id = nil,
    profile_name = nil,
    database = nil,
    environment = nil,
    readonly = false,
    status = "idle",
    status_msg = "",
    total_statements = 0,
    result_sets = {},
    active_set = 1,
    show_types = config.options.results.show_types == true,
    explain = nil,
    messages = {},
    runs = {},
    source_sql = nil,
    source_object = nil,
    exec_scope = nil,
    started_at = nil,
    active_pin = nil, -- non-nil when viewing a pinned historical snapshot
  }
end

local ui = {
  body_buf = nil,
  header_buf = nil,
  compare_a_buf = nil,
  compare_b_buf = nil,
  split_win = nil,
  split_origin = nil,
  output = default_output(),
  last_rendered = nil,
  header_offset = 0,
  is_body_only = false,
  displayed_rows = {},
  message_line_jumps = {},
  message_line_texts = {},
  run_line_items = {},
  -- Logical cursor & selection state (updated on CursorMoved without rebuilding the grid!)
  cursor_row = 1,
  cursor_vis_col = 1,
  cursor_orig_col = 1,
  selection = nil, -- nil | { mode = "cell"|"row"|"col"|"rect", anchor_r, anchor_c, r1, c1, r2, c2 }
}

local function active_results_win()
  if layout.is_open() then
    return layout.get_win("results_body")
  end
  if ui.split_win and vim.api.nvim_win_is_valid(ui.split_win) and ui.body_buf and vim.api.nvim_win_get_buf(ui.split_win) == ui.body_buf then
    return ui.split_win
  end
  return nil
end

---Normalize selection bounds so r1<=r2, c1<=c2.
local function normalize_selection(sel)
  if not sel then
    return nil
  end
  sel.r1, sel.r2 = math.min(sel.r1, sel.r2), math.max(sel.r1, sel.r2)
  sel.c1, sel.c2 = math.min(sel.c1, sel.c2), math.max(sel.c1, sel.c2)
  return sel
end

---Format selection dimensions string for StatusBar.
---@return string|nil
function M.format_selection_desc()
  local sel = ui.selection
  if not sel or not ui.last_rendered or #ui.displayed_rows == 0 then
    return nil
  end
  local ncols = #(ui.last_rendered.vis_cols or {})
  local nrows = #ui.displayed_rows
  if sel.mode == "row" then
    local rc = sel.r2 - sel.r1 + 1
    return string.format("Sel %d row%s (%d cells)", rc, rc == 1 and "" or "s", rc * ncols)
  elseif sel.mode == "col" then
    local cc = sel.c2 - sel.c1 + 1
    return string.format("Sel %d col%s (%d cells)", cc, cc == 1 and "" or "s", cc * nrows)
  else
    local rc = sel.r2 - sel.r1 + 1
    local cc = sel.c2 - sel.c1 + 1
    return string.format("Sel %dx%d (%d cells)", rc, cc, rc * cc)
  end
end

---Register viewport-only decoration provider ONCE for O(visible_lines) semantic/selection/cursor highlighting!
local function ensure_decoration_provider()
  if decor_registered then
    return
  end
  decor_registered = true

  vim.api.nvim_set_decoration_provider(ns_decor, {
    on_win = function(_, _, buf, topline, botline)
      if buf ~= ui.body_buf then
        return false
      end
      if ui.output.active_view ~= "data" or not ui.last_rendered or #ui.displayed_rows == 0 then
        return false
      end
      -- Return true to receive on_line callbacks ONLY for [topline..botline]
      local _ = topline
      local _b = botline
      return true
    end,
    on_line = function(_, _, buf, row0)
      if buf ~= ui.body_buf or not ui.last_rendered then
        return
      end
      local first_row_line0 = ui.is_body_only and ui.header_offset or (ui.header_offset + ui.last_rendered.data_start_line - 1)
      local data_row_idx = row0 - first_row_line0 + 1
      if data_row_idx < 1 or data_row_idx > #ui.displayed_rows then
        return
      end

      local res_cfg = (config.options.ui and config.options.ui.results) or {}
      -- Alternating row tint (ephemeral extmark; never stored in buffer!)
      if res_cfg.alternating_rows ~= false and (data_row_idx % 2 == 0) then
        pcall(vim.api.nvim_buf_set_extmark, buf, ns_decor, row0, 0, {
          line_hl_group = "QaeroGridAlternateRow",
          ephemeral = true,
          priority = 90,
        })
      end

      local line_str = vim.api.nvim_buf_get_lines(buf, row0, row0 + 1, false)[1]
      if not line_str or line_str == "" then
        return
      end

      local hls = renderer.compute_line_highlights(ui.last_rendered, ui.displayed_rows, data_row_idx, line_str, {
        cursor_row = ui.cursor_row,
        cursor_vis_col = ui.cursor_vis_col,
        selection = ui.selection,
        hl_cursor_cell = res_cfg.highlight_cursor_cell ~= false,
      })

      for _, h in ipairs(hls) do
        if h.col_end > h.col_start then
          pcall(vim.api.nvim_buf_set_extmark, buf, ns_decor, row0, h.col_start, {
            end_col = h.col_end,
            hl_group = h.hl,
            ephemeral = true,
            priority = h.priority or 120,
          })
        end
      end
    end,
  })
end

---Return active body buffer if valid.
---@return integer|nil
function M.get_buf()
  if ui.body_buf and vim.api.nvim_buf_is_valid(ui.body_buf) then
    return ui.body_buf
  end
  return nil
end

---Return the currently displayed output state table (compatible with export & tests).
---@return table
function M.get_state()
  local out = ui.output
  return {
    buf = ui.body_buf,
    win = active_results_win(),
    query_id = out.query_id,
    connection_id = out.connection_id,
    profile_name = out.profile_name,
    database = out.database,
    environment = out.environment,
    readonly = out.readonly,
    status = out.status,
    status_msg = out.status_msg,
    total_statements = out.total_statements,
    result_sets = out.result_sets,
    active_set = out.active_set,
    active_view = out.active_view,
    show_types = out.show_types,
    last_rendered = ui.last_rendered,
    header_offset = ui.header_offset,
    is_body_only = ui.is_body_only,
    displayed_rows = ui.displayed_rows,
    source_sql = out.source_sql,
    source_object = out.source_object,
    messages = out.messages,
    runs = out.runs,
    explain = out.explain,
    cursor_row = ui.cursor_row,
    cursor_vis_col = ui.cursor_vis_col,
    cursor_orig_col = ui.cursor_orig_col,
    selection = ui.selection,
    active_pin = out.active_pin,
  }
end

---Return the currently selected result set (or active pinned snapshot when viewing a pin).
---@return table|nil
function M.current_result_set()
  if ui.output.active_pin then
    return ui.output.active_pin
  end
  return ui.output.result_sets[ui.output.active_set]
end

local function current_schema_sig(rs)
  if not rs or not rs.columns then
    return ""
  end
  return renderer.schema_signature(ui.output.profile_name, rs.columns)
end

local function current_col_prefs(rs)
  local sig = current_schema_sig(rs)
  if sig == "" then
    return nil
  end
  return core_state.get_column_prefs(sig)
end

local function save_col_prefs(rs, prefs)
  local sig = current_schema_sig(rs)
  if sig == "" then
    return
  end
  core_state.set_column_prefs(sig, prefs)
  pcall(function() require("qaero.editor.tabs").save_session() end)
end

local function map_status_label(st)
  if st == "running" then return "Running…"
  elseif st == "streaming" then return "Streaming…"
  elseif st == "completed" then return "Completed"
  elseif st == "canceled" then return "Canceled"
  elseif st == "error" then return "Failed"
  end
  return "Ready"
end

local function sync_statusbar()
  local out = ui.output
  local rs = M.current_result_set()
  local fetched = rs and rs.rows and #rs.rows or nil
  local displayed = (rs and rs.columns and #rs.columns > 0) and #ui.displayed_rows or nil
  local col_name = nil
  if rs and rs.columns and ui.cursor_orig_col and rs.columns[ui.cursor_orig_col] then
    col_name = rs.columns[ui.cursor_orig_col].name
  end
  local sort_desc = nil
  if rs and rs.sort_col and rs.columns and rs.columns[rs.sort_col] then
    sort_desc = rs.columns[rs.sort_col].name .. (rs.sort_asc ~= false and (" " .. icons.get("sort_asc")) or (" " .. icons.get("sort_desc")))
  end
  core_state.patch_status({
    execution_state = map_status_label(out.status),
    duration_ms = (rs and rs.elapsed_ms) or vim.NIL,
    fetched_rows = fetched or vim.NIL,
    displayed_rows = displayed or vim.NIL,
    affected_rows = (rs and #(rs.columns or {}) == 0 and rs.rows_affected) or vim.NIL,
    cell_row = (displayed and displayed > 0) and ui.cursor_row or vim.NIL,
    cell_col = (displayed and displayed > 0) and ui.cursor_vis_col or vim.NIL,
    col_name = col_name or vim.NIL,
    selection_desc = M.format_selection_desc() or vim.NIL,
    filter_text = (rs and rs.filter_text and rs.filter_text ~= "") and rs.filter_text or vim.NIL,
    filter_scope = "local",
    sort_desc = sort_desc or vim.NIL,
    truncated = rs and rs.truncated == true or false,
    has_more = rs and rs.has_more == true or false,
    pinned_label = (out.active_pin and out.active_pin.label) or vim.NIL,
  })
end

---Bind a specific tab's isolated output state to the Results Viewer and re-render.
---@param output_state table
function M.bind_output(output_state)
  if not output_state then
    return
  end
  ui.output = output_state
  ui.selection = nil
  M.render()
end

---Switch the active output sub-tab (`data` | `explain` | `messages` | `runs`).
---@param view "data"|"explain"|"messages"|"runs"
function M.set_view(view)
  if view ~= "data" and view ~= "explain" and view ~= "messages" and view ~= "runs" then
    return
  end
  ui.output.active_view = view
  M.render()
end

---Append a structured server/execution message to `target_output` (or current output).
---@param target_output table|nil
---@param msg table
function M.push_message(target_output, msg)
  local out = target_output or ui.output
  out.messages = out.messages or {}
  msg.time = msg.time or os.date("%H:%M:%S")
  out.messages[#out.messages + 1] = msg
  if #out.messages > 300 then
    table.remove(out.messages, 1)
  end
  if out == ui.output and out.active_view == "messages" then
    M.render()
  end
end

---Append a completed execution entry to the per-tab Runs log.
---@param target_output table|nil
---@param run table
function M.push_run(target_output, run)
  local out = target_output or ui.output
  out.runs = out.runs or {}
  run.time = run.time or os.date("%H:%M:%S")
  table.insert(out.runs, 1, run)
  if #out.runs > 100 then
    table.remove(out.runs)
  end
  if out == ui.output and out.active_view == "runs" then
    M.render()
  end
end

local function close_remote_query(out)
  out = out or ui.output
  if out.query_id and rpc.is_running() then
    local qid = out.query_id
    out.query_id = nil
    rpc.request("query.close", { query_id = qid }, function() end)
  else
    out.query_id = nil
  end
end

local function compare_cells(a, b, asc)
  local anull = (not a) or a.is_null
  local bnull = (not b) or b.is_null
  if anull and bnull then
    return false
  end
  if anull then
    return not asc
  end
  if bnull then
    return asc
  end
  local anum = a.number or tonumber(a.text)
  local bnum = b.number or tonumber(b.text)
  if anum and bnum then
    if asc then
      return anum < bnum
    end
    return anum > bnum
  end
  local at = tostring(a.text or "")
  local bt = tostring(b.text or "")
  if asc then
    return at < bt
  end
  return at > bt
end

local function compute_view_rows(rs)
  if not rs or not rs.rows then
    return {}
  end
  local rows, mode, warning, filtered_columns = filter.apply(rs.rows, rs.columns or {}, rs.filter_text)
  rs.filter_mode = mode
  rs.filter_warning = warning
  rs.filtered_columns = filtered_columns

  if rs.sort_col then
    local col = rs.sort_col
    local asc = rs.sort_asc ~= false
    table.sort(rows, function(r1, r2)
      return compare_cells(r1[col], r2[col], asc)
    end)
  end
  return rows
end

local function build_output_chrome()
  local out = ui.output
  local rs = M.current_result_set()
  local row_cnt = rs and #(rs.rows or {}) or 0
  local msg_cnt = #(out.messages or {})
  local run_cnt = #(out.runs or {})
  local pin_cnt = #core_state.list_pins()
  local data_lbl = row_cnt > 0 and string.format("Data %d", row_cnt) or "Data"
  local msg_lbl = msg_cnt > 0 and string.format("Messages %d", msg_cnt) or "Messages"
  local run_lbl = run_cnt > 0 and string.format("Runs %d", run_cnt) or "Runs"

  local tabs = {
    { id = "data", label = data_lbl },
    { id = "explain", label = "Explain" },
    { id = "messages", label = msg_lbl },
    { id = "runs", label = run_lbl },
  }

  local title_chunks = { { " ", "Normal" } }
  for _, t in ipairs(tabs) do
    local hl = (out.active_view == t.id) and "QaeroTabActive" or "QaeroTabInactive"
    title_chunks[#title_chunks + 1] = { " " .. t.label .. " ", hl }
  end
  if out.active_pin then
    title_chunks[#title_chunks + 1] = {
      string.format("  [%s SNAPSHOT · %s · %s]", icons.get("pin"), out.active_pin.label, out.active_pin.timestamp or ""),
      "QaeroStatusWarning",
    }
  elseif out.active_view == "data" and #(out.result_sets or {}) > 1 then
    title_chunks[#title_chunks + 1] = { string.format("  [Set %d/%d]", out.active_set, #out.result_sets), "QaeroAccent" }
  elseif out.active_view == "data" and out.source_object and out.source_object.name then
    title_chunks[#title_chunks + 1] = { "  " .. ui_comp.truncate_display(out.source_object.name, 24), "QaeroHint" }
  end
  if pin_cnt > 0 and not out.active_pin then
    title_chunks[#title_chunks + 1] = { string.format("  %s%d", icons.get("pin"), pin_cnt), "QaeroHint" }
  end

  local bw = active_results_win()
  local max_w = (bw and vim.api.nvim_win_is_valid(bw)) and math.max(30, vim.api.nvim_win_get_width(bw) - 2) or 90
  local badges = {}
  if out.status == "running" or out.status == "streaming" then
    badges[#badges + 1] = icons.spinner_frames()[1] .. " Running…"
  elseif rs and rs.filter_text and rs.filter_text ~= "" then
    badges[#badges + 1] = string.format("Filter: %s (%d/%d) F:clear", ui_comp.truncate_display(rs.filter_text, 20), #ui.displayed_rows, row_cnt)
  end
  if rs and rs.truncated then
    badges[#badges + 1] = "TRUNCATED"
  elseif rs and rs.has_more then
    badges[#badges + 1] = "n:more"
  end
  if out.active_pin then
    badges[#badges + 1] = "P:pins"
  end

  local footer = (#badges > 0) and ui_comp.format_key_hints(badges, max_w) or ""
  return title_chunks, footer
end

local function update_split_winbar()
  if layout.is_open() or not ui.split_win or not vim.api.nvim_win_is_valid(ui.split_win) then
    return
  end
  local out = ui.output
  local rs = M.current_result_set()
  local parts = { string.format("RESULTS [%s]", out.active_view:upper()) }
  if out.active_pin then
    parts[#parts + 1] = string.format("[SNAPSHOT: %s · %s]", out.active_pin.label, out.active_pin.timestamp or "")
  elseif out.profile_name then
    local badge = out.profile_name
    if out.database and out.database ~= "" then
      badge = string.format("%s (%s)", badge, out.database)
    end
    if out.environment and out.environment ~= "" then
      badge = badge .. " [" .. out.environment:upper() .. "]"
    end
    if out.readonly then
      badge = badge .. " [RO]"
    end
    parts[#parts + 1] = badge
  end
  if rs then
    if rs.filter_text and rs.filter_text ~= "" then
      parts[#parts + 1] = string.format("Filter[local]: %s (%d/%d)", rs.filter_text, #ui.displayed_rows, #(rs.rows or {}))
    else
      parts[#parts + 1] = string.format("%d rows", #(rs.rows or {}))
    end
    parts[#parts + 1] = string.format("%d ms", rs.elapsed_ms or 0)
    if rs.truncated then
      parts[#parts + 1] = "[TRUNCATED]"
    elseif rs.has_more then
      parts[#parts + 1] = "[more: n]"
    end
  end
  parts[#parts + 1] = "1-4:Tabs a:Actions ?:Help"
  vim.wo[ui.split_win].winbar = " " .. table.concat(parts, " · ") .. " "
end

local function sync_cursor_and_drawer()
  if ui.output.active_view ~= "data" or not ui.last_rendered or #ui.displayed_rows == 0 then
    if layout.is_open() and layout.get_state().drawer_visible then
      drawer.update(nil, nil, nil)
    end
    sync_statusbar()
    return
  end
  local bw = active_results_win()
  if not bw or not vim.api.nvim_win_is_valid(bw) or not ui.body_buf or not vim.api.nvim_buf_is_valid(ui.body_buf) then
    return
  end
  local rs = M.current_result_set()
  if not rs or not rs.columns then
    return
  end
  local pos = vim.api.nvim_win_get_cursor(bw)
  local line_str = vim.api.nvim_buf_get_lines(ui.body_buf, pos[1] - 1, pos[1], false)[1] or ""
  local row_idx, orig_col, vis_col = renderer.cell_at_cursor(
    ui.last_rendered,
    line_str,
    pos[1],
    pos[2],
    ui.header_offset,
    #ui.displayed_rows,
    ui.is_body_only
  )
  if row_idx then
    ui.cursor_row = row_idx
    ui.cursor_orig_col = orig_col or 1
    ui.cursor_vis_col = vis_col or 1
    if ui.selection and ui.selection.extending then
      ui.selection.r1 = ui.selection.anchor_r
      ui.selection.c1 = ui.selection.anchor_c
      ui.selection.r2 = row_idx
      ui.selection.c2 = vis_col or 1
      normalize_selection(ui.selection)
    end
  end
  if layout.is_open() and layout.get_state().drawer_visible then
    local target_r = row_idx or ui.cursor_row or 1
    drawer.update(rs.columns, ui.displayed_rows[target_r], target_r, {
      total_rows = #ui.displayed_rows,
      source_object = ui.output.source_object,
    })
  end
  sync_statusbar()
  -- Lightweight window-scoped redraw so cursor cell & selection extmarks update without full screen flush
  if vim.api.nvim__redraw then
    pcall(vim.api.nvim__redraw, { win = bw, valid = true, flush = false })
  else
    pcall(vim.cmd, "redraw")
  end
end

---Jump cursor programmatically to logical `(row_idx, vis_col)` inside the Results grid.
---@param row_idx integer
---@param vis_col integer
function M.goto_cell(row_idx, vis_col)
  local bw = active_results_win()
  if not bw or not vim.api.nvim_win_is_valid(bw) or not ui.last_rendered or #ui.displayed_rows == 0 then
    return
  end
  local nrows = #ui.displayed_rows
  local ncols = #(ui.last_rendered.vis_cols or {})
  if ncols == 0 then
    return
  end
  local r = math.max(1, math.min(nrows, row_idx))
  local vc = math.max(1, math.min(ncols, vis_col))
  local first_line = ui.is_body_only and (ui.header_offset + 1) or (ui.header_offset + ui.last_rendered.data_start_line)
  local target_line = first_line + r - 1
  local line_str = vim.api.nvim_buf_get_lines(ui.body_buf, target_line - 1, target_line, false)[1] or ""
  local byte_col = renderer.col_cursor_byte(ui.last_rendered, line_str, vc) or 0
  ui.cursor_row = r
  ui.cursor_vis_col = vc
  ui.cursor_orig_col = ui.last_rendered.vis_cols[vc] or 1
  pcall(vim.api.nvim_win_set_cursor, bw, { target_line, byte_col })
  sync_cursor_and_drawer()
end

-- Wire Inspector callbacks for prev/next record & focus restoration back to exact grid cell!
drawer.set_callbacks({
  on_step = function(delta)
    if #ui.displayed_rows == 0 then
      return
    end
    local next_r = math.max(1, math.min(#ui.displayed_rows, (ui.cursor_row or 1) + delta))
    M.goto_cell(next_r, ui.cursor_vis_col or 1)
  end,
  on_close = function()
    if layout.is_open() and layout.get_win("results_body") then
      layout.focus("results")
      M.goto_cell(ui.cursor_row or 1, ui.cursor_vis_col or 1)
    end
  end,
})

local function fetch_column_keys(out)
  local src = out.source_object
  local query_id = out.query_id
  out.pk_map, out.fk_map = nil, nil
  if not src or not src.connection_id or not src.name or src.name == "" then
    return
  end
  rpc.request("metadata.describe", {
    connection_id = src.connection_id,
    kind = src.kind or "table",
    catalog = src.catalog,
    schema = src.schema,
    name = src.name,
  }, function(err, res)
    if err or not res or out.query_id ~= query_id or out.source_object ~= src then
      return
    end
    local primary, foreign = {}, {}
    for _, c in ipairs((res.details and res.details.columns) or {}) do
      local name = tostring(c.name or ""):lower()
      if c.primary_key then primary[name] = true end
      if c.foreign_key then foreign[name] = true end
    end
    out.pk_map = next(primary) and primary or nil
    out.fk_map = next(foreign) and foreign or nil
    if ui.output == out and not out.active_pin and ui.last_rendered then
      M.render()
    end
  end)
end

local function render_explain_lines(explain_res)
  local lines = {}
  local hls = {}
  local function push(txt, hl)
    local lnum = #lines
    lines[#lines + 1] = ui_comp.sanitize_line(txt)
    if hl then
      hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #lines[#lines], hl = hl }
    end
  end

  if not explain_res then
    local explain_key = config.get_effective_keymap("explain", "qaeroexplain") or ":QaeroExplain"
    local el, eh = ui_comp.render_empty_state({
      title = "No EXPLAIN plan yet.",
      message = string.format("Run %s for estimated plan or :QaeroExplain! for EXPLAIN ANALYZE.", explain_key),
    })
    return el, eh
  end

  local mode = explain_res.analyzed and "EXPLAIN ANALYZE (executed statement)" or "EXPLAIN (estimated plan)"
  push(string.format("  %s %s · %d ms elapsed", icons.get("explain"), mode, explain_res.elapsed_ms or 0), "QaeroTitle")
  push("")

  if explain_res.format == "json" and type(explain_res.plan_json) == "table" then
    local chev = icons.get("chevron_right")
    local function walk(node, indent)
      if type(node) ~= "table" then return end
      local prefix = "  " .. string.rep("  ", indent)
      local ntype = tostring(node["Node Type"] or "Node")
      local label = ntype
      if node["Relation Name"] then label = label .. " on " .. tostring(node["Relation Name"]) end
      if node["Index Name"] then label = label .. " using " .. tostring(node["Index Name"]) end
      local metrics = {}
      local cost = tonumber(node["Total Cost"]) or 0
      if node["Total Cost"] then
        metrics[#metrics + 1] = string.format("cost=%.2f..%.2f", node["Startup Cost"] or 0, cost)
      end
      if node["Plan Rows"] then
        metrics[#metrics + 1] = string.format("rows=%s", tostring(node["Plan Rows"]))
      end
      local actual_ms = tonumber(node["Actual Total Time"])
      if actual_ms then
        metrics[#metrics + 1] = string.format("actual=%.3fms rows=%s", actual_ms, tostring(node["Actual Rows"] or "?"))
      end
      local hl = "QaeroAccent"
      if (actual_ms and actual_ms >= 50) or cost >= 10000 or ntype == "Seq Scan" then
        hl = "QaeroStatusWarning"
      end
      if actual_ms and actual_ms >= 250 then
        hl = "QaeroStatusError"
      end
      push(string.format("%s%s %s  (%s)", prefix, chev, label, table.concat(metrics, " · ")), hl)
      if node["Filter"] then push(string.format("%s    Filter: %s", prefix, tostring(node["Filter"])), "QaeroHint") end
      if node["Index Cond"] then push(string.format("%s    Index Cond: %s", prefix, tostring(node["Index Cond"])), "QaeroStatusSuccess") end
      for _, child in ipairs(node["Plans"] or {}) do
        walk(child, indent + 1)
      end
    end
    for _, root in ipairs(explain_res.plan_json) do
      if root["Plan"] then walk(root["Plan"], 0) end
      if root["Planning Time"] then
        push("")
        push(string.format("  Planning Time:  %.3f ms", root["Planning Time"]), "QaeroHint")
      end
      if root["Execution Time"] then
        push(string.format("  Execution Time: %.3f ms", root["Execution Time"]), "QaeroStatusSuccess")
      end
    end
  else
    for _, l in ipairs(vim.split(explain_res.plan_text or "", "\n", { plain = true })) do
      push("  " .. l, nil)
    end
  end

  return lines, hls
end

local function render_messages_lines(messages)
  local lines = {}
  local hls = {}
  local jumps = {}
  local texts = {}

  local function push(txt, hl, jump, copy_txt)
    for idx, seg in ipairs(ui_comp.sanitize_lines({ txt })) do
      local line_txt = (idx == 1) and seg or ("              " .. seg)
      local lnum = #lines
      lines[#lines + 1] = line_txt
      if hl then
        hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #line_txt, hl = hl }
      end
      if jump then
        jumps[#lines] = jump
      end
      if copy_txt then
        texts[#lines] = copy_txt
      end
    end
  end

  if not messages or #messages == 0 then
    local el, eh = ui_comp.render_empty_state({
      title = "No query messages yet.",
      message = "PostgreSQL notices, warnings, command tags, and SQL errors appear here.",
    })
    return el, eh, jumps, texts
  end

  push("  Press <CR> on an error location to jump to SQL · `y` to copy message.", "QaeroHint")
  push("")

  for _, m in ipairs(messages) do
    local tag = "[INFO]"
    local hl = "QaeroHint"
    if m.kind == "error" then
      tag = "[ERROR]"
      hl = "QaeroStatusError"
    elseif m.kind == "warning" then
      tag = "[WARN]"
      hl = "QaeroStatusWarning"
    elseif m.kind == "notice" then
      tag = "[NOTICE]"
      hl = "QaeroNotice"
    elseif m.kind == "tag" then
      tag = "[OK]"
      hl = "QaeroStatusSuccess"
    end
    local jump = (m.line and m.line > 0) and { line = m.line, col = m.col or 1 } or nil
    local code_str = (m.code and m.code ~= "") and (" (" .. m.code .. ")") or ""
    local full_msg = string.format("%s %s%s", tag, m.text or "", code_str)
    if m.detail and m.detail ~= "" then full_msg = full_msg .. "\nDetail: " .. m.detail end
    if m.hint and m.hint ~= "" then full_msg = full_msg .. "\nHint: " .. m.hint end

    push(string.format("  %s  %-8s %s%s", m.time or "", tag, m.text or "", code_str), hl, jump, full_msg)
    if m.detail and m.detail ~= "" then
      push("              Detail: " .. m.detail, "QaeroHint", jump, full_msg)
    end
    if m.hint and m.hint ~= "" then
      push("              Hint:   " .. m.hint, "QaeroStatusWarning", jump, full_msg)
    end
    if jump then
      push(string.format("              %s Line %d, Col %d  (<CR> jump to SQL)", icons.get("arrow_right"), jump.line, jump.col), "QaeroAccent", jump, full_msg)
    end
  end

  return lines, hls, jumps, texts
end

local function render_runs_lines(runs)
  local lines = {}
  local hls = {}
  local items = {}

  local function push(txt, hl, item)
    local lnum = #lines
    lines[#lines + 1] = ui_comp.sanitize_line(txt)
    if hl then
      hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #lines[#lines], hl = hl }
    end
    if item then
      items[#lines] = item
    end
  end

  if not runs or #runs == 0 then
    local el, eh = ui_comp.render_empty_state({
      title = "No runs recorded for this tab yet.",
      message = "Execute SQL with <leader>dq to record run history here.",
    })
    return el, eh, items
  end

  push("  Press <CR> on a run to load its SQL into a new tab (`y` copies SQL).", "QaeroHint")
  push("")

  for _, r in ipairs(runs) do
    local symbol, hl = history_summary.status(r.status)
    local title = history_summary.sql(r.sql)
    push("  " .. symbol .. " " .. title, nil, r)
    hls[#hls + 1] = { line = #lines - 1, col_start = 2, col_end = 2 + #symbol, hl = hl }
    local info = history_summary.execution(r)
    local metadata = table.concat({ r.time or "", info, r.profile or "?" }, " · ")
    push("    " .. metadata, "QaeroHint", r)
  end

  return lines, hls, items
end

---Render the active output tab (`Data` | `Explain` | `Messages` | `Runs`) using viewport-only highlighting!
function M.render()
  local body_buf = M.get_buf()
  if not body_buf then
    return
  end
  ensure_decoration_provider()

  local out = ui.output
  local view = out.active_view or "data"
  local in_studio = layout.is_open()
  local rs = M.current_result_set()
  local res_cfg = (config.options.ui and config.options.ui.results) or {}

  ui.last_rendered = nil
  ui.displayed_rows = {}
  ui.message_line_jumps = {}
  ui.message_line_texts = {}
  ui.run_line_items = {}
  ui.header_offset = 0
  ui.is_body_only = false

  local body_lines = {}
  local body_hls = {}

  if view == "explain" then
    if in_studio then layout.set_sticky_header(false) end
    body_lines, body_hls = render_explain_lines(out.explain)
  elseif view == "messages" then
    if in_studio then layout.set_sticky_header(false) end
    body_lines, body_hls, ui.message_line_jumps, ui.message_line_texts = render_messages_lines(out.messages)
  elseif view == "runs" then
    if in_studio then layout.set_sticky_header(false) end
    body_lines, body_hls, ui.run_line_items = render_runs_lines(out.runs)
  else
    -- DATA VIEW
    local has_table = rs and rs.columns and #rs.columns > 0
    local use_sticky = in_studio
      and has_table
      and (not out.show_types)
      and ((config.options.ui.studio or {}).sticky_header ~= false)
      and (res_cfg.sticky_header ~= false)
      and core_state.get().presentation == "floating"

    if in_studio then
      layout.set_sticky_header(use_sticky)
    end

    if has_table then
      local view_rows = compute_view_rows(rs)
      ui.displayed_rows = view_rows
      local col_prefs = current_col_prefs(rs)
      local rendered = renderer.render_table(rs.columns, view_rows, {
        max_cell_width = config.options.results.max_cell_width or 48,
        show_types = out.show_types,
        show_row_numbers = res_cfg.show_row_numbers ~= false,
        null_display = config.options.results.null_display or "NULL",
        sort_col = rs.sort_col,
        sort_asc = rs.sort_asc,
        col_prefs = col_prefs,
        lazy_highlights = true, -- viewport-only highlighting!
        body_only = use_sticky,
        pk_map = not out.active_pin and out.pk_map or nil,
        fk_map = not out.active_pin and out.fk_map or nil,
        filtered_columns = rs.filtered_columns,
        semantic_highlighting = res_cfg.semantic_highlighting ~= false,
      })
      ui.last_rendered = rendered

      -- Clamp saved logical cursor cleanly
      if #view_rows > 0 then
        ui.cursor_row = math.max(1, math.min(#view_rows, ui.cursor_row or 1))
        ui.cursor_vis_col = math.max(1, math.min(#rendered.vis_cols, ui.cursor_vis_col or 1))
        ui.cursor_orig_col = rendered.vis_cols[ui.cursor_vis_col] or 1
      end

      if use_sticky and ui.header_buf and vim.api.nvim_buf_is_valid(ui.header_buf) then
        ui.is_body_only = true
        ui.header_offset = 0

        vim.bo[ui.header_buf].modifiable = true
        vim.api.nvim_buf_set_lines(ui.header_buf, 0, -1, false, rendered.header_lines)
        vim.bo[ui.header_buf].modifiable = false
        vim.api.nvim_buf_clear_namespace(ui.header_buf, ns_hdr, 0, -1)
        for _, h in ipairs(rendered.header_hls) do
          pcall(vim.api.nvim_buf_add_highlight, ui.header_buf, ns_hdr, h.hl, h.line, h.col_start, h.col_end)
        end

        body_lines = rendered.body_lines
        if #body_lines == 0 then
          if rs.filter_text and rs.filter_text ~= "" then
            body_lines, body_hls = ui_comp.render_empty_state({
              title = "No rows matched your local filter.",
              message = string.format("Filter [local]: %s  (0 of %d fetched rows). Press F to clear.", rs.filter_text, #(rs.rows or {})),
            })
          else
            body_lines, body_hls = ui_comp.render_empty_state({
              title = "Query returned 0 rows.",
              message = "The query completed successfully with an empty result set.",
            })
          end
        end
      else
        -- Combined single-buffer rendering (docked mode, split mode, or show_types)
        local banner = {}
        local banner_hls = {}
        local function add_b(txt, hl)
          local l = #banner
          banner[#banner + 1] = ui_comp.sanitize_line(txt)
          if hl then
            banner_hls[#banner_hls + 1] = { line = l, col_start = 0, col_end = #banner[#banner], hl = hl }
          end
        end

        if out.active_pin then
          add_b(string.format(" %s PINNED SNAPSHOT (%s · %s · %d rows%s) — press P to return to live results",
            icons.get("pin"), out.active_pin.profile_name or "?", out.active_pin.timestamp or "", out.active_pin.row_count or 0,
            out.active_pin.truncated and " · TRUNCATED" or ""), "QaeroStatusWarning")
        end
        if rs.truncated then
          add_b(" " .. icons.get("warn") .. " Result truncated at display limit. Press 'e' (or Export results in :QaeroActions) to stream full results.", "QaeroStatusWarning")
        elseif rs.has_more then
          add_b(" " .. icons.get("info") .. " More rows available — press `n` to fetch next batch.", "QaeroHint")
        end
        if rs.filter_text and rs.filter_text ~= "" then
          add_b(string.format(" Filter [local]: %s (%d/%d fetched rows) — press F to clear", rs.filter_text, #view_rows, #(rs.rows or {})), "QaeroStatusWarning")
        end
        if #banner > 0 then
          add_b("")
        end

        ui.header_offset = #banner
        for _, l in ipairs(banner) do
          body_lines[#body_lines + 1] = l
        end
        for _, h in ipairs(banner_hls) do
          body_hls[#body_hls + 1] = h
        end
        for _, l in ipairs(rendered.header_lines) do
          body_lines[#body_lines + 1] = l
        end
        for _, h in ipairs(rendered.header_hls) do
          body_hls[#body_hls + 1] = {
            line = h.line + ui.header_offset,
            col_start = h.col_start,
            col_end = h.col_end,
            hl = h.hl,
          }
        end
        for _, l in ipairs(rendered.body_lines) do
          body_lines[#body_lines + 1] = l
        end
        if #view_rows == 0 then
          local el, eh = ui_comp.render_empty_state({
            title = (rs.filter_text and rs.filter_text ~= "") and "No rows matched your local filter." or "Query returned 0 rows.",
            message = (rs.filter_text and rs.filter_text ~= "") and "Press F to clear filter and restore fetched rows." or "Query succeeded with 0 rows.",
          })
          local base = #body_lines
          for _, l in ipairs(el) do body_lines[#body_lines + 1] = l end
          for _, h in ipairs(eh) do
            body_hls[#body_hls + 1] = { line = base + h.line, col_start = h.col_start, col_end = h.col_end, hl = h.hl }
          end
        end
      end
    else
      -- Non-tabular states: standardized Loading / Error / Empty / Command completed
      if out.status == "running" or out.status == "streaming" then
        local cancel_key = config.get_effective_keymap("cancel", "qaerocancel")
        local cancel_hint = cancel_key
            and string.format("Press %s (:QaeroCancel) to cancel.", cancel_key)
          or "Run :QaeroCancel to cancel."
        body_lines, body_hls = ui_comp.render_loading_state({
          label = out.status == "streaming" and "Streaming results…" or "Running query…",
          detail = out.exec_scope and ("Scope: " .. out.exec_scope) or nil,
          cancel_hint = cancel_hint,
        })
      elseif out.status == "canceled" then
        body_lines, body_hls = ui_comp.render_empty_state({
          title = icons.get("canceled") .. " Query canceled.",
          message = "Execution was canceled before completion.",
        })
      elseif out.status == "error" then
        local d = rs and rs.error_detail or nil
        local loc = (d and d.line and d.line > 0) and string.format("line %d, col %d", d.line, d.col or 1) or nil
        body_lines, body_hls = ui_comp.render_error_state({
          title = "Query failed",
          message = (rs and rs.error) or out.status_msg or "Query execution failed",
          code = d and d.code,
          detail = d and d.detail,
          hint = d and d.hint,
          location = loc,
          action_hint = "Press `3` for full Messages & jump to error position.",
        })
      elseif rs then
        local msg = rs.command_tag and rs.command_tag ~= "" and (icons.get("ok") .. " " .. rs.command_tag)
          or string.format("%s %d rows affected", icons.get("ok"), rs.rows_affected or 0)
        body_lines, body_hls = ui_comp.render_empty_state({
          title = msg,
          message = (#(out.messages or {}) > 0) and "Press 3 for messages." or nil,
        })
      else
        body_lines, body_hls = ui_comp.render_empty_state({
          title = "No results",
          message = "<leader>dq to run",
        })
      end
    end
  end

  vim.bo[body_buf].modifiable = true
  vim.api.nvim_buf_set_lines(body_buf, 0, -1, false, body_lines)
  vim.bo[body_buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(body_buf, ns_body, 0, -1)
  for _, h in ipairs(body_hls) do
    pcall(vim.api.nvim_buf_add_highlight, body_buf, ns_body, h.hl, h.line, h.col_start, h.col_end)
  end

  if in_studio then
    local title_chunks, footer = build_output_chrome()
    layout.set_chrome("results", title_chunks, footer)
    sync_cursor_and_drawer()
  else
    update_split_winbar()
    sync_statusbar()
  end
end

---Toggle live Record Inspector drawer (or open modal inspect in standalone split mode).
function M.toggle_inspector()
  if layout.is_open() then
    drawer.toggle()
    sync_cursor_and_drawer()
    if layout.get_state().drawer_visible then
      layout.focus("drawer")
    end
  else
    M.inspect_current()
  end
end

---Inspect current cell/row (Data), jump to error line (Messages), or reopen run SQL (Runs).
function M.inspect_current()
  local view = ui.output.active_view or "data"
  local cur_line = vim.api.nvim_win_get_cursor(0)[1]

  if view == "messages" then
    local jump = ui.message_line_jumps[cur_line]
    if jump then
      if layout.is_open() then
        layout.focus("editor")
      end
      pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, jump.line), math.max(0, (jump.col or 1) - 1) })
    end
    return
  end

  if view == "runs" then
    local run = ui.run_line_items[cur_line]
    if run and run.sql then
      require("qaero.editor.tabs").new_tab({
        profile = run.profile,
        sql = run.sql,
        title = "Run " .. (run.time or ""),
      })
      if layout.is_open() then
        layout.focus("editor")
      end
    end
    return
  end

  local rs = M.current_result_set()
  if not rs or not ui.last_rendered or #ui.displayed_rows == 0 then
    return
  end
  sync_cursor_and_drawer()
  if layout.is_open() then
    drawer.set_visible(true)
    drawer.update(rs.columns, ui.displayed_rows[ui.cursor_row], ui.cursor_row, {
      total_rows = #ui.displayed_rows,
      source_object = ui.output.source_object,
    })
    layout.focus("drawer")
    return
  end

  -- Standalone split fallback: clean modal info float
  local row = ui.displayed_rows[ui.cursor_row]
  local col = rs.columns[ui.cursor_orig_col]
  local cell = row and row[ui.cursor_orig_col]
  local out = {}
  if col and cell then
    out[#out + 1] = string.format("-- Selected Cell: %s (%s)", col.name, col.data_type or cell.kind or "?")
    out[#out + 1] = cell.is_null and "NULL" or tostring(cell.text or "")
    out[#out + 1] = ""
  end
  out[#out + 1] = string.format("-- Full Record (row %d)", ui.cursor_row)
  for c, cmeta in ipairs(rs.columns) do
    local cval = row[c]
    local repr = (not cval or cval.is_null) and "NULL" or tostring(cval.text or "")
    out[#out + 1] = string.format("%s (%s): %s", cmeta.name, cmeta.data_type or "?", repr:gsub("\n", "\\n"))
  end
  ui_comp.open_info_float({
    title = string.format("Row %d · %s", ui.cursor_row, col and col.name or "Record"),
    lines = out,
  })
end

---Resolve the active selection (or single current cell) into row & original-column index lists.
---@return integer[] row_indices, integer[] orig_col_indices
function M.resolve_selection_indices()
  local rs = M.current_result_set()
  if not rs or not ui.last_rendered or #ui.displayed_rows == 0 then
    return {}, {}
  end
  local vis = ui.last_rendered.vis_cols or {}
  local sel = ui.selection
  local r_list, c_list = {}, {}

  if not sel then
    return { ui.cursor_row }, { ui.cursor_orig_col }
  end
  if sel.mode == "row" then
    for r = math.max(1, sel.r1), math.min(#ui.displayed_rows, sel.r2) do r_list[#r_list + 1] = r end
    for _, orig_c in ipairs(vis) do c_list[#c_list + 1] = orig_c end
  elseif sel.mode == "col" then
    for r = 1, #ui.displayed_rows do r_list[#r_list + 1] = r end
    for vc = math.max(1, sel.c1), math.min(#vis, sel.c2) do c_list[#c_list + 1] = vis[vc] end
  else
    for r = math.max(1, sel.r1), math.min(#ui.displayed_rows, sel.r2) do r_list[#r_list + 1] = r end
    for vc = math.max(1, sel.c1), math.min(#vis, sel.c2) do c_list[#c_list + 1] = vis[vc] end
  end
  return r_list, c_list
end

local function write_clipboard(text, label)
  vim.fn.setreg('"', text)
  pcall(vim.fn.setreg, "+", text)
  ui_comp.notify(string.format("Copied %s (%d bytes)", label, #text), vim.log.levels.INFO)
end

---Copy the exact underlying value of the selected cell (never truncated display text!).
---@return string|nil, boolean
function M.copy_current_cell()
  if ui.output.active_view == "messages" then
    local msg = ui.message_line_texts[vim.api.nvim_win_get_cursor(0)[1]]
    if msg then
      write_clipboard(msg, "message")
      return msg, false
    end
    return nil, false
  end
  if ui.output.active_view == "runs" then
    local run = ui.run_line_items[vim.api.nvim_win_get_cursor(0)[1]]
    if run and run.sql then
      write_clipboard(run.sql, "run SQL")
      return run.sql, false
    end
    return nil, false
  end

  local rs = M.current_result_set()
  if not rs or not ui.last_rendered or #ui.displayed_rows == 0 then
    return nil, false
  end
  local bw = active_results_win()
  local pos = bw and vim.api.nvim_win_get_cursor(bw) or vim.api.nvim_win_get_cursor(0)
  local line_str = vim.api.nvim_buf_get_lines(ui.body_buf, pos[1] - 1, pos[1], false)[1] or ""
  local row_idx, orig_col = renderer.cell_at_cursor(
    ui.last_rendered,
    line_str,
    pos[1],
    pos[2],
    ui.header_offset,
    #ui.displayed_rows,
    ui.is_body_only
  )
  if not row_idx or not orig_col then
    return nil, false
  end
  local row = ui.displayed_rows[row_idx]
  local cell = row and row[orig_col]
  local text = (not cell or cell.is_null) and "NULL" or tostring(cell.text or "")
  vim.fn.setreg('"', text)
  pcall(vim.fn.setreg, "+", text)
  vim.notify(
    string.format("Qaero: Copied %s (%d bytes)", rs.columns[orig_col].name or "cell", #text),
    vim.log.levels.INFO
  )
  return text, (cell == nil or cell.is_null == true)
end

---Copy the entire selected record as a TSV line (exact values).
function M.copy_current_row()
  local rs = M.current_result_set()
  if not rs or not ui.last_rendered or #ui.displayed_rows == 0 then
    return
  end
  sync_cursor_and_drawer()
  local text = renderer.serialize_selection(rs.columns, ui.displayed_rows, ui.last_rendered.vis_cols, { ui.cursor_row }, "tsv")
  write_clipboard(text, string.format("row %d (TSV)", ui.cursor_row))
end

---Copy the entire current column (one exact value per line).
function M.copy_current_column()
  local rs = M.current_result_set()
  if not rs or not ui.last_rendered or #ui.displayed_rows == 0 then
    return
  end
  sync_cursor_and_drawer()
  local r_all = {}
  for r = 1, #ui.displayed_rows do r_all[r] = r end
  local text = renderer.serialize_selection(rs.columns, ui.displayed_rows, { ui.cursor_orig_col }, r_all, "tsv")
  write_clipboard(text, "column " .. (rs.columns[ui.cursor_orig_col].name or tostring(ui.cursor_orig_col)))
end

---Open the discoverable multi-format Copy Menu (exact cell/row/col/range/headers/CSV/TSV/JSON/Markdown).
function M.open_copy_menu()
  if ui.output.active_view ~= "data" then
    M.copy_current_cell()
    return
  end
  local rs = M.current_result_set()
  if not rs or not ui.last_rendered or #ui.displayed_rows == 0 then
    ui_comp.notify("No tabular data to copy.", vim.log.levels.INFO)
    return
  end
  sync_cursor_and_drawer()
  local r_all = {}
  for r = 1, #ui.displayed_rows do r_all[r] = r end
  local vis = ui.last_rendered.vis_cols
  local sel_r, sel_c = M.resolve_selection_indices()

  local items = {
    { id = "cell", label = "Copy exact cell value", category = "Cell", meta = "yy" },
    { id = "row", label = "Copy row (TSV)", category = "Row", meta = "yr" },
    { id = "col", label = "Copy column values", category = "Column", meta = "yc" },
    { id = "headers", label = "Copy column names", category = "Headers" },
  }
  if ui.selection then
    items[#items + 1] = { id = "sel_tsv", label = "Copy selected range as TSV (" .. M.format_selection_desc() .. ")", category = "Selection" }
    items[#items + 1] = { id = "sel_csv", label = "Copy selected range as CSV", category = "Selection" }
    items[#items + 1] = { id = "sel_json", label = "Copy selected range as JSON", category = "Selection" }
    items[#items + 1] = { id = "sel_md", label = "Copy selected range as Markdown", category = "Selection" }
  end
  items[#items + 1] = { id = "all_csv", label = string.format("Copy displayed results as CSV (%d rows)", #ui.displayed_rows), category = "Table" }
  items[#items + 1] = { id = "all_tsv", label = string.format("Copy displayed results as TSV (%d rows)", #ui.displayed_rows), category = "Table" }
  items[#items + 1] = { id = "all_json", label = string.format("Copy displayed results as JSON (%d rows)", #ui.displayed_rows), category = "Table" }
  items[#items + 1] = { id = "all_md", label = string.format("Copy displayed results as Markdown (%d rows)", #ui.displayed_rows), category = "Table" }

  picker.select(items, { title = "Copy Results (Exact Values)" }, function(ch)
    if not ch then return end
    if ch.id == "cell" then M.copy_current_cell()
    elseif ch.id == "row" then M.copy_current_row()
    elseif ch.id == "col" then M.copy_current_column()
    elseif ch.id == "headers" then write_clipboard(renderer.serialize_selection(rs.columns, ui.displayed_rows, vis, {}, "headers"), "column headers")
    elseif ch.id == "sel_tsv" then write_clipboard(renderer.serialize_selection(rs.columns, ui.displayed_rows, sel_c, sel_r, "tsv"), "selection TSV")
    elseif ch.id == "sel_csv" then write_clipboard(renderer.serialize_selection(rs.columns, ui.displayed_rows, sel_c, sel_r, "csv"), "selection CSV")
    elseif ch.id == "sel_json" then write_clipboard(renderer.serialize_selection(rs.columns, ui.displayed_rows, sel_c, sel_r, "json"), "selection JSON")
    elseif ch.id == "sel_md" then write_clipboard(renderer.serialize_selection(rs.columns, ui.displayed_rows, sel_c, sel_r, "markdown"), "selection Markdown")
    elseif ch.id == "all_csv" then write_clipboard(renderer.serialize_selection(rs.columns, ui.displayed_rows, vis, r_all, "csv"), "results CSV")
    elseif ch.id == "all_tsv" then write_clipboard(renderer.serialize_selection(rs.columns, ui.displayed_rows, vis, r_all, "tsv"), "results TSV")
    elseif ch.id == "all_json" then write_clipboard(renderer.serialize_selection(rs.columns, ui.displayed_rows, vis, r_all, "json"), "results JSON")
    elseif ch.id == "all_md" then write_clipboard(renderer.serialize_selection(rs.columns, ui.displayed_rows, vis, r_all, "markdown"), "results Markdown")
    end
  end)
end

---Jump directly to any visible column via unified Picker (`gc`).
function M.jump_to_column()
  local rs = M.current_result_set()
  if not rs or not ui.last_rendered then
    return
  end
  local items = {}
  for vc, orig_c in ipairs(ui.last_rendered.vis_cols or {}) do
    local col = rs.columns[orig_c]
    items[#items + 1] = {
      vis_col = vc,
      label = col.name or ("col_" .. orig_c),
      category = col.data_type or col.kind or "col",
      meta = string.format("#%d", vc),
    }
  end
  picker.select(items, { title = "Jump to Column" }, function(ch)
    if ch and ch.vis_col then
      M.goto_cell(ui.cursor_row or 1, ch.vis_col)
    end
  end)
end

---Column management operations (resize, auto-fit, hide, restore, reorder, freeze, reset).
function M.modify_column(action)
  local rs = M.current_result_set()
  if not rs or not ui.last_rendered or not rs.columns or #rs.columns == 0 then
    return
  end
  local prefs = vim.deepcopy(current_col_prefs(rs) or {})
  prefs.widths = prefs.widths or {}
  prefs.hidden = prefs.hidden or {}
  local vis = ui.last_rendered.vis_cols
  local vc = math.max(1, math.min(#vis, ui.cursor_vis_col or 1))
  local orig_c = vis[vc]
  local cur_w = ui.last_rendered.widths[vc] or 16

  if action == "widen" then
    prefs.widths[orig_c] = math.min(120, cur_w + 8)
  elseif action == "narrow" then
    prefs.widths[orig_c] = math.max(4, cur_w - 6)
  elseif action == "autofit" then
    prefs.widths[orig_c] = nil
  elseif action == "hide" then
    if #vis <= 1 then
      ui_comp.notify("Cannot hide the last visible column.", vim.log.levels.WARN)
      return
    end
    prefs.hidden[orig_c] = true
  elseif action == "restore_all" then
    prefs.hidden = {}
  elseif action == "move_left" and vc > 1 then
    local ord = vim.deepcopy(vis)
    ord[vc], ord[vc - 1] = ord[vc - 1], ord[vc]
    prefs.order = ord
    ui.cursor_vis_col = vc - 1
  elseif action == "move_right" and vc < #vis then
    local ord = vim.deepcopy(vis)
    ord[vc], ord[vc + 1] = ord[vc + 1], ord[vc]
    prefs.order = ord
    ui.cursor_vis_col = vc + 1
  elseif action == "freeze" then
    prefs.frozen = (prefs.frozen == vc) and 0 or vc
  elseif action == "reset" then
    prefs = nil
  end

  save_col_prefs(rs, prefs)
  M.render()
  M.goto_cell(ui.cursor_row or 1, ui.cursor_vis_col or 1)
end

---Open Column Management picker (`c`).
function M.open_column_menu()
  local rs = M.current_result_set()
  if not rs or not ui.last_rendered then
    return
  end
  local cname = (rs.columns[ui.cursor_orig_col] and rs.columns[ui.cursor_orig_col].name) or "column"
  local items = {
    { id = "widen", label = "Widen column `" .. cname .. "` (+8)", category = "Width", meta = "+" },
    { id = "narrow", label = "Narrow column `" .. cname .. "` (-6)", category = "Width", meta = "-" },
    { id = "autofit", label = "Auto-fit column `" .. cname .. "`", category = "Width", meta = "=" },
    { id = "move_left", label = "Move column `" .. cname .. "` left", category = "Order", meta = "<" },
    { id = "move_right", label = "Move column `" .. cname .. "` right", category = "Order", meta = ">" },
    { id = "freeze", label = "Toggle freeze up to `" .. cname .. "`", category = "Freeze" },
    { id = "hide", label = "Hide column `" .. cname .. "`", category = "Visibility" },
    { id = "restore_all", label = "Restore all hidden columns", category = "Visibility" },
    { id = "reset", label = "Reset column layout to default", category = "Reset" },
  }
  picker.select(items, { title = "Column Layout: " .. cname }, function(ch)
    if ch and ch.id then
      M.modify_column(ch.id)
    end
  end)
end

---Pin the current result set into bounded session memory (`p`).
function M.pin_current(label)
  local rs = M.current_result_set()
  if not rs or not rs.columns or #rs.columns == 0 then
    ui_comp.notify("No tabular result set available to pin.", vim.log.levels.WARN)
    return nil
  end
  local pin = core_state.pin_result({
    label = label,
    profile_name = ui.output.profile_name,
    database = ui.output.database,
    environment = ui.output.environment,
    readonly = ui.output.readonly,
    sql = rs.statement_sql or ui.output.source_sql or "",
    columns = rs.columns,
    rows = rs.rows,
    elapsed_ms = rs.elapsed_ms,
    truncated = rs.truncated,
    has_more = rs.has_more,
  })
  ui_comp.notify(
    string.format("Pinned snapshot %q (%d rows%s).", pin.label, pin.row_count, pin.truncated and ", TRUNCATED" or ""),
    vim.log.levels.INFO
  )
  M.render()
  return pin
end

---Render two pinned snapshots side-by-side inside the `compare` layout.
function M.render_compare()
  local pins = core_state.list_pins()
  local cmp = core_state.get().compare
  local left_pin = core_state.get_pin(cmp.left_id) or pins[1]
  local right_pin = core_state.get_pin(cmp.right_id) or pins[2] or pins[1]

  local function ensure_cmp_buf(key, name)
    if not ui[key] or not vim.api.nvim_buf_is_valid(ui[key]) then
      local b = vim.api.nvim_create_buf(false, true)
      vim.bo[b].buftype = "nofile"
      vim.bo[b].bufhidden = "hide"
      vim.bo[b].swapfile = false
      vim.bo[b].filetype = "qaero-compare"
      vim.bo[b].modifiable = false
      pcall(vim.api.nvim_buf_set_name, b, name)
      layout.bind_studio_nav(b, { is_editor = false })
      vim.keymap.set("n", "q", function()
        ui.compare_origin = nil
        require("qaero.ui.workspace").set_layout("studio")
      end, { buffer = b, silent = true, nowait = true, desc = "Exit compare layout" })
      vim.keymap.set("n", "<Esc>", function()
        local previous = ui.compare_origin
        ui.compare_origin = nil
        require("qaero.ui.workspace").set_layout(previous or "studio")
      end, { buffer = b, silent = true, nowait = true, desc = "Back to previous layout" })
      vim.keymap.set("n", "P", function() M.open_pins_menu() end, { buffer = b, silent = true, nowait = true, desc = "Manage pins" })
      ui[key] = b
    end
    return ui[key]
  end

  local function paint_pin(buf, pane_key, slot_lbl, pin)
    layout.set_buf(pane_key, buf)
    local lines, hls = {}, {}
    if not pin then
      lines, hls = ui_comp.render_empty_state({
        title = "No pinned snapshot in " .. slot_lbl .. ".",
        message = "Press `p` on a result set to pin a snapshot, then press `P` to compare.",
      })
      layout.set_chrome(pane_key, " " .. slot_lbl .. " (empty) ", " P Pins · Esc Back ")
    else
      local meta_line = string.format(" %s SNAPSHOT · %s (%s) · %s · %d rows%s",
        icons.get("pin"), pin.profile_name, pin.database ~= "" and pin.database or "db",
        pin.timestamp, pin.row_count, pin.truncated and " · TRUNCATED" or "")
      local sql_line = " SQL: " .. ui_comp.truncate_display((pin.sql or ""):gsub("%s+", " "), 72)
      local rendered = renderer.render_table(pin.columns, pin.rows, {
        max_cell_width = 36,
        lazy_highlights = false,
      })
      lines = { meta_line, sql_line, "" }
      hls = {
        { line = 0, col_start = 0, col_end = #meta_line, hl = "QaeroStatusWarning" },
        { line = 1, col_start = 0, col_end = #sql_line, hl = "QaeroHint" },
      }
      local offset = #lines
      for _, l in ipairs(rendered.lines) do lines[#lines + 1] = l end
      for _, h in ipairs(rendered.highlights) do
        hls[#hls + 1] = { line = h.line + offset, col_start = h.col_start, col_end = h.col_end, hl = h.hl }
      end
      layout.set_chrome(pane_key, string.format(" %s: %s (%d rows) ", slot_lbl, pin.label, pin.row_count), " <C-h/l> Switch · P Pins · Esc Back ")
    end

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns_cmp, 0, -1)
    for _, h in ipairs(hls) do
      pcall(vim.api.nvim_buf_add_highlight, buf, ns_cmp, h.hl, h.line, h.col_start, h.col_end)
    end
  end

  local ba = ensure_cmp_buf("compare_a_buf", "qaero://compare/A")
  local bb = ensure_cmp_buf("compare_b_buf", "qaero://compare/B")
  paint_pin(ba, "compare_a", "Result A", left_pin)
  paint_pin(bb, "compare_b", "Result B", right_pin)
end

---Open side-by-side comparison layout for pinned result snapshots.
---@param left_id string|nil
---@param right_id string|nil
function M.open_compare(left_id, right_id)
  local pins = core_state.list_pins()
  if #pins == 0 then
    ui_comp.notify("Pin at least one result set first (`p` in Results).", vim.log.levels.INFO)
    return
  end
  core_state.set_compare_pair(left_id or pins[1].id, right_id or (pins[2] and pins[2].id or pins[1].id))
  local current_layout = layout.get_state().layout
  if current_layout ~= "compare" then ui.compare_origin = current_layout end
  require("qaero.ui.workspace").set_layout("compare")
  M.render_compare()
end

---Manage, view, compare, or unpin pinned result snapshots (`P`).
function M.open_pins_menu()
  local pins = core_state.list_pins()
  local items = {}
  if ui.output.active_pin then
    items[#items + 1] = { id = "live", label = "Return to live query results", category = "View", hl = "QaeroConnectionActive" }
  end
  if #pins >= 2 then
    items[#items + 1] = { id = "compare_latest", label = "Compare latest two pinned snapshots side-by-side", category = "Compare", hl = "QaeroAccent" }
  end
  for _, p in ipairs(pins) do
    items[#items + 1] = {
      id = "view:" .. p.id,
      pin = p,
      label = string.format("%s (%d rows · %s%s)", p.label, p.row_count, p.profile_name, p.truncated and " · TRUNC" or ""),
      category = "Snapshot",
      meta = p.timestamp,
    }
  end
  if #pins > 0 then
    items[#items + 1] = { id = "clear_all", label = "Clear all pinned snapshots from memory", category = "Cleanup", hl = "QaeroStatusWarning" }
  end
  if #items == 0 then
    ui_comp.notify("No pinned snapshots yet. Press `p` on a result set to pin one.", vim.log.levels.INFO)
    return
  end

  picker.select(items, { title = "Pinned Result Snapshots (Historical)" }, function(ch)
    if not ch then return end
    if ch.id == "live" then
      ui.output.active_pin = nil
      M.render()
    elseif ch.id == "compare_latest" then
      M.open_compare(pins[1].id, pins[2].id)
    elseif ch.id == "clear_all" then
      core_state.clear_pins()
      ui.output.active_pin = nil
      M.render()
      ui_comp.notify("Cleared all pinned snapshots.", vim.log.levels.INFO)
    elseif ch.pin then
      ui.output.active_pin = ch.pin
      ui.output.active_view = "data"
      M.render()
    end
  end)
end

---Show instant client-side column statistics for the column under the cursor (`S`).
function M.show_column_stats()
  local rs = M.current_result_set()
  if not rs or not ui.last_rendered or #ui.displayed_rows == 0 then
    ui_comp.notify("No tabular data loaded for column stats.", vim.log.levels.INFO)
    return
  end
  sync_cursor_and_drawer()
  local st = renderer.column_stats(rs.columns, ui.displayed_rows, ui.cursor_orig_col or 1)
  if not st then return end
  local note = (rs.truncated or rs.has_more) and " (loaded rows only)" or ""
  local lines = {
    string.format("Column:    %s (%s)%s", st.column, st.data_type or st.kind or "?", note),
    string.format("Rows:      %d", st.total),
    string.format("Non-NULL:  %d", st.non_null),
    string.format("NULLs:     %d", st.nulls),
    string.format("Distinct:  %d", st.distinct),
  }
  if st.min ~= nil then
    lines[#lines + 1] = ""
    lines[#lines + 1] = string.format("Min:       %s", tostring(st.min))
    lines[#lines + 1] = string.format("Max:       %s", tostring(st.max))
    lines[#lines + 1] = string.format("Sum:       %.4f", st.sum)
    lines[#lines + 1] = string.format("Avg:       %.4f", st.avg)
  end
  ui_comp.open_info_float({ title = "Column Stats · " .. st.column, lines = lines })
end

---Prompt for local filter (SQL WHERE predicate or plain text).
function M.prompt_filter()
  local rs = M.current_result_set()
  if not rs then return end
  ui_comp.input({
    title = "Filter (SQL WHERE or text)",
    default = rs.filter_text or "",
  }, function(val)
    if val == nil then return end
    rs.filter_text = vim.trim(val)
    M.render()
    if rs.filter_warning and rs.filter_text ~= "" then
      ui_comp.notify("Filter: " .. rs.filter_warning .. " (using text match)", vim.log.levels.WARN)
    end
  end)
end

---Clear active local results filter.
function M.clear_filter()
  local rs = M.current_result_set()
  if rs and rs.filter_text and rs.filter_text ~= "" then
    rs.filter_text = ""
    rs.filter_warning = nil
    M.render()
    ui_comp.notify("Cleared local results filter", vim.log.levels.INFO)
  end
end

---Sort loaded rows locally by the column under the cursor.
function M.sort_current_column()
  local rs = M.current_result_set()
  if not rs or not ui.last_rendered then return end
  sync_cursor_and_drawer()
  local col_idx = ui.cursor_orig_col or 1
  if rs.sort_col == col_idx then
    rs.sort_asc = not rs.sort_asc
  else
    rs.sort_col = col_idx
    rs.sort_asc = true
  end
  M.render()
end

---Fetch the next batch of rows from the active engine stream.
function M.fetch_next_batch()
  local out = ui.output
  local rs = M.current_result_set()
  if not rs or not rs.has_more or not out.query_id then
    ui_comp.notify("No additional rows available to fetch.", vim.log.levels.INFO)
    return
  end
  local qid = out.query_id
  local batch_size = config.options.results.batch_size or 100
  rpc.request("query.next", {
    query_id = qid,
    batch_size = batch_size,
    advance = false,
  }, function(err, res)
    if out.query_id ~= qid then return end
    if err then
      ui_comp.notify("Failed to fetch next batch: " .. (err.message or ""), vim.log.levels.ERROR)
      return
    end
    M.apply_batch_response(res, out)
  end)
end

---Clear logical grid selection.
function M.clear_selection()
  if ui.selection then
    ui.selection = nil
    sync_statusbar()
    pcall(vim.cmd, "redraw")
  end
end

---Start or toggle a logical grid selection (`"rect"` | `"row"` | `"col"` | `"cell"`).
---@param mode "rect"|"row"|"col"|"cell"
function M.toggle_selection(mode)
  if ui.output.active_view ~= "data" or not ui.last_rendered or #ui.displayed_rows == 0 then
    return
  end
  sync_cursor_and_drawer()
  if ui.selection and ui.selection.mode == mode and not ui.selection.extending then
    M.clear_selection()
    return
  end
  local r = ui.cursor_row or 1
  local c = ui.cursor_vis_col or 1
  if ui.selection and ui.selection.extending then
    -- Freeze extending selection at current corner
    ui.selection.extending = false
  else
    ui.selection = {
      mode = mode,
      anchor_r = r,
      anchor_c = c,
      r1 = r,
      c1 = c,
      r2 = r,
      c2 = c,
      extending = (mode == "rect" or mode == "row" or mode == "col"),
    }
  end
  sync_statusbar()
  pcall(vim.cmd, "redraw")
end

local function setup_buffer_keymaps(buf)
  layout.bind_studio_nav(buf, { is_editor = false })
  local map = function(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, nowait = true, desc = desc })
  end

  -- 4 Output tabs
  map("1", function() M.set_view("data") end, "Output tab: Data")
  map("2", function() M.set_view("explain") end, "Output tab: Explain")
  map("3", function() M.set_view("messages") end, "Output tab: Messages")
  map("4", function() M.set_view("runs") end, "Output tab: Runs")

  -- Logical cell & column navigation
  map("<Tab>", function() M.goto_cell(ui.cursor_row, (ui.cursor_vis_col or 1) + 1) end, "Next column cell")
  map("<S-Tab>", function() M.goto_cell(ui.cursor_row, (ui.cursor_vis_col or 1) - 1) end, "Previous column cell")
  map("L", function() M.goto_cell(ui.cursor_row, (ui.cursor_vis_col or 1) + 1) end, "Next column cell")
  map("H", function() M.goto_cell(ui.cursor_row, (ui.cursor_vis_col or 1) - 1) end, "Previous column cell")
  map("0", function() M.goto_cell(ui.cursor_row, 1) end, "First visible column")
  map("$", function()
    local n = ui.last_rendered and #(ui.last_rendered.vis_cols or {}) or 1
    M.goto_cell(ui.cursor_row, n)
  end, "Last visible column")
  map("gc", M.jump_to_column, "Jump to column")

  -- Selection modes (non-intrusive; leaves normal Vim visual mode available via `v`->inspector or `<C-v>`)
  map("<Space>", function() M.toggle_selection("rect") end, "Start/freeze rectangular range selection")
  map("x", function() M.toggle_selection("cell") end, "Toggle single cell selection")
  map("V", function() M.toggle_selection("row") end, "Select row(s)")
  map("C", function() M.toggle_selection("col") end, "Select column(s)")
  map("<Esc>", function()
    if ui.selection then
      M.clear_selection()
    elseif ui.output.active_pin then
      ui.output.active_pin = nil
      M.render()
    elseif layout.is_open() then
      layout.focus("editor")
    elseif ui.split_origin and vim.api.nvim_win_is_valid(ui.split_origin) then
      vim.api.nvim_set_current_win(ui.split_origin)
    end
  end, "Back in Results")

  -- Inspect, Copy, Stats, Filter, Sort, Columns, Pins, Export
  map("<CR>", M.inspect_current, "Inspect record / jump to error / reopen run")
  map("<2-LeftMouse>", function()
    local m = vim.fn.getmousepos()
    local bw = active_results_win()
    if m and bw and m.winid == bw and m.line and m.line >= 1 then
      pcall(vim.api.nvim_win_set_cursor, bw, { m.line, math.max(0, (m.column or 1) - 1) })
      sync_cursor_and_drawer()
      M.inspect_current()
    end
  end, "Inspect clicked record")
  map("y", M.open_copy_menu, "Open Copy menu (exact values)")
  map("yy", M.copy_current_cell, "Copy exact cell value")
  map("yr", M.copy_current_row, "Copy full row (TSV)")
  map("yc", M.copy_current_column, "Copy full column")
  map("v", M.toggle_inspector, "Toggle live Record Inspector")
  map("S", M.show_column_stats, "Column quick statistics")
  map("n", M.fetch_next_batch, "Fetch next batch of rows")
  map("]", function()
    if ui.output.active_set < #ui.output.result_sets then
      ui.output.active_set = ui.output.active_set + 1
      ui.selection = nil
      M.render()
    end
  end, "Next result set")
  map("[", function()
    if ui.output.active_set > 1 then
      ui.output.active_set = ui.output.active_set - 1
      ui.selection = nil
      M.render()
    end
  end, "Previous result set")
  map("t", function()
    ui.output.show_types = not ui.output.show_types
    M.render()
  end, "Toggle full column types row")
  map("s", M.sort_current_column, "Sort loaded rows by current column")
  map("f", M.prompt_filter, "Filter loaded rows (local SQL predicate or text)")
  map("F", M.clear_filter, "Clear active local filter")
  map("c", M.open_column_menu, "Manage columns (resize/hide/reorder/freeze)")
  map("+", function() M.modify_column("widen") end, "Widen current column")
  map("-", function() M.modify_column("narrow") end, "Narrow current column")
  map("=", function() M.modify_column("autofit") end, "Auto-fit current column")
  map("<", function() M.modify_column("move_left") end, "Move column left")
  map(">", function() M.modify_column("move_right") end, "Move column right")
  map("p", function() M.pin_current() end, "Pin current result snapshot")
  map("P", M.open_pins_menu, "View / Compare / Clear pinned snapshots")
  map("e", function() require("qaero.transfer").export_interactive() end, "Export results")

  map("a", function()
    require("qaero.core.actions").open_palette({ pane = "results" })
  end, "Open Contextual Action Palette")
  map("m", function()
    require("qaero.core.actions").open_palette({ pane = "results" })
  end, "Open Contextual Action Palette")
  map("?", function()
    require("qaero.core.actions").show_help("results")
  end, "Show Results contextual help")

  map("q", function()
    if ui.selection then
      M.clear_selection()
      return
    end
    if layout.is_open() then
      layout.hide()
    elseif ui.split_win and vim.api.nvim_win_is_valid(ui.split_win) then
      vim.api.nvim_win_close(ui.split_win, false)
      ui.split_win = nil
    end
  end, "Hide studio / close results")
end

---Ensure both Sticky Header and Scrollable Body buffers exist and are attached to the Layout Engine.
---@return integer, integer
function M.ensure_buffers()
  ensure_decoration_provider()

  if not ui.header_buf or not vim.api.nvim_buf_is_valid(ui.header_buf) then
    ui.header_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[ui.header_buf].buftype = "nofile"
    vim.bo[ui.header_buf].bufhidden = "hide"
    vim.bo[ui.header_buf].swapfile = false
    vim.bo[ui.header_buf].filetype = "qaero-results-header"
    vim.bo[ui.header_buf].modifiable = false
  end

  if not ui.body_buf or not vim.api.nvim_buf_is_valid(ui.body_buf) then
    ui.body_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[ui.body_buf].buftype = "nofile"
    vim.bo[ui.body_buf].bufhidden = "hide"
    vim.bo[ui.body_buf].swapfile = false
    vim.bo[ui.body_buf].filetype = "qaero-results"
    vim.bo[ui.body_buf].modifiable = false
    pcall(vim.api.nvim_buf_set_name, ui.body_buf, "qaero://results")
    setup_buffer_keymaps(ui.body_buf)

    local aug = vim.api.nvim_create_augroup("QaeroResultsCursor", { clear = true })
    vim.api.nvim_create_autocmd("CursorMoved", {
      group = aug,
      buffer = ui.body_buf,
      callback = function()
        sync_cursor_and_drawer()
      end,
    })
    vim.api.nvim_create_autocmd("BufWipeout", {
      group = aug,
      buffer = ui.body_buf,
      callback = function()
        close_remote_query(ui.output)
        ui.body_buf = nil
        ui.split_win = nil
      end,
    })
  end

  layout.set_buf("results_header", ui.header_buf)
  layout.set_buf("results_body", ui.body_buf)
  return ui.body_buf, ui.header_buf
end

---Open or focus the results buffer (inside Studio if open, or as a split in editor-first mode).
---@param focus boolean|nil
---@return integer, integer
function M.open(focus)
  M.ensure_buffers()

  if layout.is_open() then
    M.render()
    if focus then
      layout.focus("results")
    end
    return ui.body_buf, layout.get_win("results_body")
  end

  if not ui.split_win or not vim.api.nvim_win_is_valid(ui.split_win) then
    local prev_win = vim.api.nvim_get_current_win()
    ui.split_origin = prev_win
    if config.options.ui.layout == "vertical" then
      local w = (config.options.ui.results and config.options.ui.results.width) or 64
      vim.cmd(string.format("botright vertical %dsplit", w))
    else
      local h = (config.options.ui.results and config.options.ui.results.height) or 16
      vim.cmd(string.format("belowright %dsplit", h))
    end
    ui.split_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(ui.split_win, ui.body_buf)
    vim.wo[ui.split_win].wrap = false
    vim.wo[ui.split_win].number = false
    vim.wo[ui.split_win].relativenumber = false
    vim.wo[ui.split_win].signcolumn = "no"
    vim.wo[ui.split_win].cursorline = true

    if not focus and vim.api.nvim_win_is_valid(prev_win) then
      vim.api.nvim_set_current_win(prev_win)
    end
  elseif focus then
    vim.api.nvim_set_current_win(ui.split_win)
  end

  M.render()
  return ui.body_buf, ui.split_win
end

---Begin tracking a new query execution on `target_output` (defaults to current output).
---@param meta table
---@param target_output table|nil
function M.begin_query(meta, target_output)
  local out = target_output or ui.output
  close_remote_query(out)

  out.query_id = meta.query_id
  out.connection_id = meta.connection_id
  out.profile_name = meta.profile_name
  out.database = meta.database
  out.environment = meta.environment
  out.readonly = meta.readonly == true
  out.total_statements = meta.total_statements or 1
  out.source_sql = meta.source_sql
  out.source_object = meta.source_object
  out.exec_scope = meta.exec_scope
  out.active_pin = nil
  out.status = "running"
  out.status_msg = ""
  out.result_sets = {}
  out.active_set = 1
  out.active_view = "data"
  out.started_at = vim.uv.hrtime()
  ui.selection = nil

  fetch_column_keys(out)

  M.push_message(out, {
    kind = "info",
    text = string.format("Started query on %s (%s)", meta.profile_name or "?", meta.database or "?"),
  })

  if target_output then
    ui.output = target_output
  end
  if layout.is_open() then
    M.ensure_buffers()
    M.render()
  else
    M.open(false)
  end
end

---Handle asynchronous `query.state` notifications (routes to owning tab even if backgrounded!).
---@param ev table
function M.on_query_state(ev)
  if not ev or not ev.query_id then return end
  local tabs = require("qaero.editor.tabs")
  local tab = tabs.find_by_query_id(ev.query_id)
  local out = (tab and tab.output) or (ui.output.query_id == ev.query_id and ui.output) or nil
  if not out then return end

  out.status = ev.state or out.status
  if ev.error and ev.error ~= "" then
    out.status_msg = ev.error
  end

  if ev.state == "canceled" or ev.state == "error" then
    if #out.result_sets == 0 and ev.error then
      out.result_sets[1] = {
        statement_index = ev.statement_index or 0,
        columns = {},
        rows = {},
        has_more = false,
        truncated = false,
        statement_done = true,
        elapsed_ms = ev.elapsed_ms or 0,
        error = ev.error,
        error_detail = ev.error_detail,
      }
    end
    M.push_message(out, {
      kind = ev.state == "canceled" and "warning" or "error",
      text = ev.error or ("Query " .. ev.state),
      code = ev.error_detail and ev.error_detail.code,
      detail = ev.error_detail and ev.error_detail.detail,
      hint = ev.error_detail and ev.error_detail.hint,
      line = ev.error_detail and ev.error_detail.line,
      col = ev.error_detail and ev.error_detail.col,
    })
  end

  tabs.update_chrome()
  if out == ui.output then
    M.render()
  end
end

---Handle live PostgreSQL `NOTICE` / `WARNING` messages streamed from Go `OnNotice`.
---@param ev table
function M.on_query_notice(ev)
  if not ev or not ev.message then return end
  local kind = (ev.severity or ""):upper() == "WARNING" and "warning" or "notice"
  local delivered = false
  local tabs = require("qaero.editor.tabs")
  for _, tab in ipairs(tabs.list()) do
    if tab.output and tab.output.connection_id == ev.connection_id then
      M.push_message(tab.output, {
        kind = kind,
        text = ev.message,
        code = ev.code,
        detail = ev.detail,
        hint = ev.hint,
      })
      delivered = true
    end
  end
  if not delivered then
    M.push_message(ui.output, {
      kind = kind,
      text = ev.message,
      code = ev.code,
      detail = ev.detail,
      hint = ev.hint,
    })
  end
end

---Apply a `query.next` response to `target_output` (or current output) and re-render.
---@param res table
---@param target_output table|nil
function M.apply_batch_response(res, target_output)
  if not res then return end
  local out = target_output or ui.output
  local set_idx = (res.statement_index or 0) + 1
  local rs = out.result_sets[set_idx]
  if not rs then
    rs = {
      statement_index = res.statement_index or 0,
      statement_sql = res.statement_sql or "",
      columns = res.columns or {},
      rows = {},
      has_more = false,
      truncated = false,
      statement_done = false,
      command_tag = "",
      rows_affected = 0,
      elapsed_ms = 0,
      sort_asc = true,
    }
    out.result_sets[set_idx] = rs
  end

  if res.columns and #res.columns > 0 then
    rs.columns = res.columns
  end
  for _, row in ipairs(res.rows or {}) do
    rs.rows[#rs.rows + 1] = row
  end

  rs.has_more = res.has_more == true
  rs.truncated = res.truncated == true
  rs.statement_done = res.statement_done == true
  rs.command_tag = res.command_tag or rs.command_tag
  rs.rows_affected = res.rows_affected or rs.rows_affected
  rs.elapsed_ms = res.elapsed_ms or rs.elapsed_ms
  rs.error = (res.error and res.error ~= "") and res.error or nil
  rs.error_detail = res.error_detail

  out.status = res.state or out.status
  if rs.error then
    out.status = "error"
    out.status_msg = rs.error
    M.push_message(out, {
      kind = "error",
      text = rs.error,
      code = rs.error_detail and rs.error_detail.code,
      detail = rs.error_detail and rs.error_detail.detail,
      hint = rs.error_detail and rs.error_detail.hint,
      line = rs.error_detail and rs.error_detail.line,
      col = rs.error_detail and rs.error_detail.col,
    })
  elseif rs.statement_done then
    local tag = (rs.command_tag and rs.command_tag ~= "") and rs.command_tag
      or string.format("%d rows", #(rs.rows or {}))
    M.push_message(out, {
      kind = "tag",
      text = string.format("%s (%d ms elapsed)", tag, rs.elapsed_ms or 0),
    })
  end

  if res.state == "completed" or res.state == "error" or res.state == "canceled" then
    M.push_run(out, {
      sql = out.source_sql or rs.statement_sql or "",
      duration_ms = rs.elapsed_ms or 0,
      rows = (#(rs.rows or {}) > 0) and #(rs.rows or {}) or (rs.rows_affected or 0),
      status = res.state == "completed" and "ok" or res.state,
      profile = out.profile_name or "?",
    })
    if res.state == "completed" and #(rs.columns or {}) == 0 and #out.result_sets == 1 then
      out.active_view = "messages"
    end
  end

  out.active_set = set_idx
  require("qaero.editor.tabs").update_chrome()
  if out == ui.output then
    M.render()
  end
end

---Store EXPLAIN result in the Explain output tab and focus it cleanly.
function M.show_explain(explain_res, profile_name, target_output)
  local out = target_output or ui.output
  out.explain = explain_res
  out.profile_name = profile_name or out.profile_name
  out.active_view = "explain"
  M.push_message(out, {
    kind = "tag",
    text = string.format(
      "%s completed in %d ms",
      explain_res.analyzed and "EXPLAIN ANALYZE" or "EXPLAIN",
      explain_res.elapsed_ms or 0
    ),
  })
  ui.output = out
  if layout.is_open() then
    M.ensure_buffers()
    M.render()
  else
    M.open(true)
  end
end

---Set results directly (for unit tests).
function M._set_test_state(opts)
  local out = default_output()
  out.profile_name = opts.profile_name or "test"
  out.database = opts.database or "test_db"
  out.environment = opts.environment or "development"
  out.readonly = opts.readonly == true
  out.status = opts.status or "completed"
  out.result_sets = opts.result_sets or {}
  out.active_set = opts.active_set or 1
  out.show_types = opts.show_types == true
  out.active_view = opts.active_view or "data"
  out.source_object = opts.source_object
  ui.output = out
  ui.selection = nil
  ui.cursor_row = 1
  ui.cursor_vis_col = 1
  ui.cursor_orig_col = 1
end

rpc.on_notification("query.state", function(ev)
  vim.schedule(function()
    M.on_query_state(ev)
  end)
end)

rpc.on_notification("query.notice", function(ev)
  vim.schedule(function()
    M.on_query_notice(ev)
  end)
end)

return M
