-- Unified 4-Tab Output & Sticky-Header Minimalist Results Viewer.
-- Supports both:
--   1. Floating Studio mode (paired Sticky Header float + Scrollable Body float + live Record Drawer)
--   2. Standalone Editor-first split mode (when invoked from a normal .sql buffer outside the studio)
-- Output tabs: [1] Data  |  [2] Explain  |  [3] Messages  |  [4] Runs

local config = require("qaero.config")
local rpc = require("qaero.rpc.client")
local icons = require("qaero.ui.icons")
local layout = require("qaero.ui.layout")
local renderer = require("qaero.results.renderer")
local drawer = require("qaero.results.drawer")
local filter = require("qaero.results.filter")

local M = {}

local ns_body = vim.api.nvim_create_namespace("qaero_results_body")
local ns_hdr = vim.api.nvim_create_namespace("qaero_results_header")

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
    started_at = nil,
  }
end

local ui = {
  body_buf = nil,
  header_buf = nil,
  split_win = nil,
  output = default_output(),
  last_rendered = nil,
  header_offset = 0,
  is_body_only = false,
  displayed_rows = {},
  message_line_jumps = {}, -- 1-based line -> { line, col }
  run_line_items = {}, -- 1-based line -> run object
}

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
    win = layout.is_open() and layout.get_win("results_body") or ui.split_win,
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
    messages = out.messages,
    runs = out.runs,
    explain = out.explain,
  }
end

---Return the currently selected result set.
---@return table|nil
function M.current_result_set()
  return ui.output.result_sets[ui.output.active_set]
end

---Bind a specific tab's isolated output state to the Results Viewer and re-render.
---@param output_state table
function M.bind_output(output_state)
  if not output_state then
    return
  end
  ui.output = output_state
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
---@param msg table { kind: "info"|"notice"|"warning"|"error"|"tag", text: string, code?: string, detail?: string, hint?: string, line?: integer, col?: integer }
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
---@param run table { sql: string, duration_ms: integer, rows: integer, status: string, profile: string }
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
  local rows, mode, warning = filter.apply(rs.rows, rs.columns or {}, rs.filter_text)
  rs.filter_mode = mode
  rs.filter_warning = warning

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

  local tabs = {
    { id = "data", label = string.format("1:%s Data (%d)", icons.get("data"), row_cnt) },
    { id = "explain", label = string.format("2:%s Explain", icons.get("explain")) },
    { id = "messages", label = string.format("3:%s Messages (%d)", icons.get("messages"), msg_cnt) },
    { id = "runs", label = string.format("4:%s Runs (%d)", icons.get("runs"), run_cnt) },
  }

  local title_chunks = { { " ", "Normal" } }
  for i, t in ipairs(tabs) do
    local hl = (out.active_view == t.id) and "QaeroTabActive" or "QaeroTabInactive"
    title_chunks[#title_chunks + 1] = { " " .. t.label .. " ", hl }
    if i < #tabs then
      title_chunks[#title_chunks + 1] = { "│", "QaeroBorder" }
    end
  end
  if out.active_view == "data" and #(out.result_sets or {}) > 1 then
    title_chunks[#title_chunks + 1] = { string.format("  [Set %d/%d]", out.active_set, #out.result_sets), "QaeroAccent" }
  end

  local fparts = {}
  if out.status == "running" or out.status == "streaming" then
    fparts[#fparts + 1] = "⏳ Running..."
  elseif out.status == "canceled" then
    fparts[#fparts + 1] = icons.get("canceled") .. " Canceled"
  elseif out.status == "error" then
    fparts[#fparts + 1] = icons.get("err") .. " Error"
  elseif rs then
    local shown = #ui.displayed_rows
    if rs.filter_text and rs.filter_text ~= "" then
      local tag = rs.filter_text
      if #tag > 28 then
        tag = tag:sub(1, 27) .. "…"
      end
      fparts[#fparts + 1] = string.format("filtered %d/%d [%s]", shown, row_cnt, tag)
    else
      fparts[#fparts + 1] = string.format("%d rows", row_cnt)
    end
    fparts[#fparts + 1] = string.format("%s %d ms", icons.get("clock"), rs.elapsed_ms or 0)
    if rs.truncated then
      fparts[#fparts + 1] = "TRUNCATED"
    elseif rs.has_more then
      fparts[#fparts + 1] = "more: n"
    end
  end

  if out.profile_name then
    local badge = out.profile_name
    if out.database and out.database ~= "" then
      badge = string.format("%s (%s)", badge, out.database)
    end
    if out.readonly then
      badge = badge .. " [RO]"
    end
    fparts[#fparts + 1] = badge
  end
  fparts[#fparts + 1] = "v:Drawer S:Stats e:Export ?:Help"

  local footer = " " .. table.concat(fparts, " · ") .. " "
  return title_chunks, footer
end

local function update_split_winbar()
  if layout.is_open() or not ui.split_win or not vim.api.nvim_win_is_valid(ui.split_win) then
    return
  end
  local out = ui.output
  local rs = M.current_result_set()
  local parts = { string.format("RESULTS [%s]", out.active_view:upper()) }
  if out.profile_name then
    local badge = out.profile_name
    if out.database and out.database ~= "" then
      badge = string.format("%s (db: %s)", badge, out.database)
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
    if #out.result_sets > 1 then
      parts[#parts + 1] = string.format("Set %d/%d", out.active_set, #out.result_sets)
    end
    parts[#parts + 1] = string.format("%d rows", #(rs.rows or {}))
    parts[#parts + 1] = string.format("%d ms (client)", rs.elapsed_ms or 0)
    if rs.truncated then
      parts[#parts + 1] = "[TRUNCATED]"
    elseif rs.has_more then
      parts[#parts + 1] = "[more: n]"
    end
  end
  parts[#parts + 1] = "1-4:Tabs m:Menu ?:Help"
  vim.wo[ui.split_win].winbar = " " .. table.concat(parts, " · ") .. " "
end

local function show_float(title, content_lines, filetype)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  if filetype and filetype ~= "" then
    vim.bo[buf].filetype = filetype
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, content_lines)
  vim.bo[buf].modifiable = false

  local max_w = math.floor(vim.o.columns * 0.78)
  local max_h = math.floor(vim.o.lines * 0.72)
  local width = math.min(max_w, math.max(46, #title + 6))
  for _, l in ipairs(content_lines) do
    width = math.min(max_w, math.max(width, vim.fn.strdisplaywidth(l) + 4))
  end
  local height = math.min(max_h, math.max(4, #content_lines))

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

local function sync_drawer_to_cursor()
  if not layout.is_open() or not layout.get_state().drawer_visible then
    return
  end
  if ui.output.active_view ~= "data" or not ui.last_rendered then
    drawer.update(nil, nil, nil)
    return
  end
  local bw = layout.get_win("results_body")
  if not bw or not vim.api.nvim_win_is_valid(bw) then
    return
  end
  local rs = M.current_result_set()
  if not rs or not rs.columns then
    drawer.update(nil, nil, nil)
    return
  end
  local pos = vim.api.nvim_win_get_cursor(bw)
  local line_str = vim.api.nvim_buf_get_lines(ui.body_buf, pos[1] - 1, pos[1], false)[1] or ""
  local row_idx = renderer.cell_at_cursor(
    ui.last_rendered,
    line_str,
    pos[1],
    pos[2],
    ui.header_offset,
    #ui.displayed_rows,
    ui.is_body_only
  )
  if row_idx and ui.displayed_rows[row_idx] then
    drawer.update(rs.columns, ui.displayed_rows[row_idx], row_idx)
  else
    drawer.update(rs.columns, ui.displayed_rows[1], ui.displayed_rows[1] and 1 or nil)
  end
end

local function render_explain_lines(explain_res)
  local lines = {}
  local hls = {}
  local function push(txt, hl)
    local lnum = #lines
    lines[#lines + 1] = txt
    if hl then
      hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #txt, hl = hl }
    end
  end

  if not explain_res then
    push("  No EXPLAIN plan yet. Press <leader>dp (EXPLAIN) or <leader>dP (EXPLAIN ANALYZE).", "Comment")
    return lines, hls
  end

  local mode = explain_res.analyzed and "EXPLAIN ANALYZE (executed statement)" or "EXPLAIN (estimated plan)"
  push(string.format("  %s %s · %d ms client elapsed", icons.get("explain"), mode, explain_res.elapsed_ms or 0), "QaeroHeader")
  push("")

  if explain_res.format == "json" and type(explain_res.plan_json) == "table" then
    local function walk(node, indent)
      if type(node) ~= "table" then
        return
      end
      local prefix = "  " .. string.rep("  ", indent)
      local ntype = tostring(node["Node Type"] or "Node")
      local label = ntype
      if node["Relation Name"] then
        label = label .. " on " .. tostring(node["Relation Name"])
      end
      if node["Index Name"] then
        label = label .. " using " .. tostring(node["Index Name"])
      end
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
        hl = "QaeroWarn"
      end
      if actual_ms and actual_ms >= 250 then
        hl = "QaeroError"
      end
      push(string.format("%s▸ %s  (%s)", prefix, label, table.concat(metrics, " · ")), hl)
      if node["Filter"] then
        push(string.format("%s    Filter: %s", prefix, tostring(node["Filter"])), "Comment")
      end
      if node["Index Cond"] then
        push(string.format("%s    Index Cond: %s", prefix, tostring(node["Index Cond"])), "QaeroConnected")
      end
      for _, child in ipairs(node["Plans"] or {}) do
        walk(child, indent + 1)
      end
    end
    for _, root in ipairs(explain_res.plan_json) do
      if root["Plan"] then
        walk(root["Plan"], 0)
      end
      if root["Planning Time"] then
        push("")
        push(string.format("  Planning Time:  %.3f ms", root["Planning Time"]), "QaeroHint")
      end
      if root["Execution Time"] then
        push(string.format("  Execution Time: %.3f ms", root["Execution Time"]), "QaeroConnected")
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

  local function push(txt, hl, jump)
    for idx, seg in ipairs(vim.split(tostring(txt or ""):gsub("\r\n", "\n"), "\n", { plain = true })) do
      local line_txt = (idx == 1) and seg or ("              " .. seg)
      local lnum = #lines
      lines[#lines + 1] = line_txt
      if hl then
        hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #line_txt, hl = hl }
      end
      if jump then
        jumps[#lines] = jump
      end
    end
  end

  if not messages or #messages == 0 then
    push("  No messages yet. PostgreSQL notices, command tags, and errors appear here.", "Comment")
    return lines, hls, jumps
  end

  for _, m in ipairs(messages) do
    local tag = "[INFO]"
    local hl = "QaeroHint"
    if m.kind == "error" then
      tag = "[ERROR]"
      hl = "QaeroError"
    elseif m.kind == "warning" then
      tag = "[WARN]"
      hl = "QaeroWarn"
    elseif m.kind == "notice" then
      tag = "[NOTICE]"
      hl = "QaeroNotice"
    elseif m.kind == "tag" then
      tag = "[OK]"
      hl = "QaeroConnected"
    end
    local jump = (m.line and m.line > 0) and { line = m.line, col = m.col or 1 } or nil
    local code_str = (m.code and m.code ~= "") and (" (" .. m.code .. ")") or ""
    push(string.format("  %s  %-8s %s%s", m.time or "", tag, m.text or "", code_str), hl, jump)
    if m.detail and m.detail ~= "" then
      push("              Detail: " .. m.detail, "Comment", jump)
    end
    if m.hint and m.hint ~= "" then
      push("              Hint:   " .. m.hint, "QaeroWarn", jump)
    end
    if jump then
      push(string.format("              ↳ Line %d, Col %d  (press <CR> to jump to editor)", jump.line, jump.col), "QaeroAccent", jump)
    end
  end

  return lines, hls, jumps
end

local function render_runs_lines(runs)
  local lines = {}
  local hls = {}
  local items = {}

  local function push(txt, hl, item)
    local lnum = #lines
    lines[#lines + 1] = txt
    if hl then
      hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #txt, hl = hl }
    end
    if item then
      items[#lines] = item
    end
  end

  if not runs or #runs == 0 then
    push("  No runs recorded for this tab yet. Execute SQL with <leader>dq.", "Comment")
    return lines, hls, items
  end

  push("  Press <CR> on a run to load its SQL into a new tab (or `yy` to copy SQL).", "QaeroHint")
  push("")

  for _, r in ipairs(runs) do
    local sym = icons.get("ok")
    local hl = "QaeroConnected"
    if r.status == "error" then
      sym = icons.get("err")
      hl = "QaeroError"
    elseif r.status == "canceled" then
      sym = icons.get("canceled")
      hl = "QaeroWarn"
    end
    local preview = (r.sql or ""):gsub("%s+", " "):sub(1, 68)
    local text = string.format(
      "  %s  %s  %4dms  %4d rows  (%s)  %s",
      r.time or "",
      sym,
      r.duration_ms or 0,
      r.rows or 0,
      r.profile or "?",
      preview
    )
    push(text, hl, r)
  end

  return lines, hls, items
end

---Render the active output tab (`Data` | `Explain` | `Messages` | `Runs`) into Studio or Split buffers.
function M.render()
  local body_buf = M.get_buf()
  if not body_buf then
    return
  end

  local out = ui.output
  local view = out.active_view or "data"
  local in_studio = layout.is_open()
  local rs = M.current_result_set()

  ui.last_rendered = nil
  ui.displayed_rows = {}
  ui.message_line_jumps = {}
  ui.run_line_items = {}
  ui.header_offset = 0
  ui.is_body_only = false

  local body_lines = {}
  local body_hls = {}

  if view == "explain" then
    if in_studio then
      layout.set_sticky_header(false)
    end
    body_lines, body_hls = render_explain_lines(out.explain)
  elseif view == "messages" then
    if in_studio then
      layout.set_sticky_header(false)
    end
    body_lines, body_hls, ui.message_line_jumps = render_messages_lines(out.messages)
  elseif view == "runs" then
    if in_studio then
      layout.set_sticky_header(false)
    end
    body_lines, body_hls, ui.run_line_items = render_runs_lines(out.runs)
  else
    -- DATA VIEW
    local has_table = rs and rs.columns and #rs.columns > 0
    local use_sticky = in_studio
      and has_table
      and (not out.show_types)
      and ((config.options.ui.studio or {}).sticky_header ~= false)

    if in_studio then
      layout.set_sticky_header(use_sticky)
    end

    if has_table then
      local view_rows = compute_view_rows(rs)
      ui.displayed_rows = view_rows
      local rendered = renderer.render_table(rs.columns, view_rows, {
        max_cell_width = config.options.results.max_cell_width or 48,
        show_types = out.show_types,
        null_display = config.options.results.null_display or "NULL",
        sort_col = rs.sort_col,
        sort_asc = rs.sort_asc,
      })
      ui.last_rendered = rendered

      if use_sticky and ui.header_buf and vim.api.nvim_buf_is_valid(ui.header_buf) then
        -- Write 2 pinned lines to Sticky Header float, and rows directly to Scrollable Body float!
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
        body_hls = rendered.body_hls
        if #body_lines == 0 then
          body_lines = { "  (0 rows)" }
          body_hls = { { line = 0, col_start = 0, col_end = #body_lines[1], hl = "Comment" } }
        end
      else
        -- Combined single-buffer rendering (standalone split mode, or when show_types adds 3rd header line)
        local banner = {}
        local banner_hls = {}
        local function add_b(txt, hl)
          local l = #banner
          banner[#banner + 1] = txt
          if hl then
            banner_hls[#banner_hls + 1] = { line = l, col_start = 0, col_end = #txt, hl = hl }
          end
        end

        if rs.truncated then
          add_b("⚠ Result truncated at display limit. Use :QaeroExport (stream) for full results.", "QaeroTruncated")
        elseif rs.has_more then
          add_b("ℹ More rows available — press `n` to fetch next batch.", "Comment")
        end
        if rs.filter_text and rs.filter_text ~= "" then
          add_b(string.format("Filter: %q — press `f` with empty text to clear", rs.filter_text), "QaeroTruncated")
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
        for _, l in ipairs(rendered.lines) do
          body_lines[#body_lines + 1] = l
        end
        for _, h in ipairs(rendered.highlights) do
          body_hls[#body_hls + 1] = {
            line = h.line + ui.header_offset,
            col_start = h.col_start,
            col_end = h.col_end,
            hl = h.hl,
          }
        end
        if #view_rows == 0 then
          local lnum = #body_lines
          body_lines[#body_lines + 1] = "  (0 rows)"
          body_hls[#body_hls + 1] = { line = lnum, col_start = 0, col_end = 10, hl = "Comment" }
        end
      end
    else
      -- Non-tabular status (idle / running / canceled / error / DDL command completed)
      local function add_line(txt, hl)
        local l = #body_lines
        body_lines[#body_lines + 1] = txt
        if hl then
          body_hls[#body_hls + 1] = { line = l, col_start = 0, col_end = #txt, hl = hl }
        end
      end

      if out.status == "running" then
        add_line("  ⏳ Running query... Press <leader>dx (:QaeroCancel) to cancel.", "QaeroHeader")
      elseif out.status == "canceled" then
        add_line("  ⊘ Query canceled.", "QaeroTruncated")
      elseif out.status == "error" then
        local err_msg = (rs and rs.error) or out.status_msg or "Query failed"
        add_line("  ✖ Error: " .. err_msg, "QaeroError")
        if rs and rs.error_detail then
          local d = rs.error_detail
          if d.detail and d.detail ~= "" then
            add_line("    Detail: " .. d.detail, "QaeroError")
          end
          if d.hint and d.hint ~= "" then
            add_line("    Hint:   " .. d.hint, "QaeroWarn")
          end
          if d.line and d.line > 0 then
            add_line(string.format("    Location: line %d, col %d (SQLSTATE %s)", d.line, d.col or 1, d.code or "?"), "Comment")
          end
        end
      elseif rs then
        local msg = rs.command_tag and rs.command_tag ~= "" and ("  ✓ Command completed: " .. rs.command_tag)
          or string.format("  ✓ Command completed (%d rows affected).", rs.rows_affected or 0)
        add_line(msg, "QaeroConnected")
        add_line("  Press `3` to inspect server Messages & Notices.", "Comment")
      else
        add_line("  No results yet. Put cursor on a SQL statement and press <leader>dq.", "Comment")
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
    sync_drawer_to_cursor()
  else
    update_split_winbar()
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
  if not rs or not ui.last_rendered then
    return
  end
  local pos = vim.api.nvim_win_get_cursor(0)
  local line_str = vim.api.nvim_get_current_line()
  local row_idx, col_idx = renderer.cell_at_cursor(
    ui.last_rendered,
    line_str,
    pos[1],
    pos[2],
    ui.header_offset,
    #ui.displayed_rows,
    ui.is_body_only
  )
  if not row_idx then
    return
  end
  local row = ui.displayed_rows[row_idx]
  local col = rs.columns[col_idx]
  local cell = row and row[col_idx]

  local out = {}
  if col and cell then
    out[#out + 1] = string.format("-- Selected Cell: %s (%s)", col.name, col.data_type or cell.kind or "?")
    if cell.is_null then
      out[#out + 1] = "NULL"
    else
      local text = tostring(cell.text or "")
      if cell.kind == "json" then
        local ok, decoded = pcall(vim.json.decode, text)
        if ok then
          text = vim.inspect(decoded)
        end
      end
      for _, l in ipairs(vim.split(text, "\n", { plain = true })) do
        out[#out + 1] = l
      end
    end
    out[#out + 1] = ""
  end

  out[#out + 1] = string.format("-- Full Record (row %d)", row_idx)
  for c, cmeta in ipairs(rs.columns) do
    local cval = row[c]
    local repr = (not cval or cval.is_null) and "NULL" or tostring(cval.text or "")
    out[#out + 1] = string.format("%s (%s): %s", cmeta.name, cmeta.data_type or "?", repr:gsub("\n", "\\n"))
  end

  show_float(string.format("Row %d · %s", row_idx, col and col.name or "Record"), out, "")
end

---Show instant client-side column statistics for the column under the cursor (`S`).
function M.show_column_stats()
  local rs = M.current_result_set()
  if not rs or not ui.last_rendered or #ui.displayed_rows == 0 then
    vim.notify("Qaero: No tabular data loaded for column stats.", vim.log.levels.INFO)
    return
  end
  local pos = vim.api.nvim_win_get_cursor(0)
  local line_str = vim.api.nvim_get_current_line()
  local _, col_idx = renderer.cell_at_cursor(
    ui.last_rendered,
    line_str,
    pos[1],
    pos[2],
    ui.header_offset,
    #ui.displayed_rows,
    ui.is_body_only
  )
  col_idx = col_idx or 1
  local st = renderer.column_stats(rs.columns, ui.displayed_rows, col_idx)
  if not st then
    return
  end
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
  show_float("Column Stats · " .. st.column, lines, "")
end

---Copy the exact underlying value of the selected cell (never truncated display text!).
---@return string|nil, boolean
function M.copy_current_cell()
  if ui.output.active_view == "runs" then
    local run = ui.run_line_items[vim.api.nvim_win_get_cursor(0)[1]]
    if run and run.sql then
      vim.fn.setreg('"', run.sql)
      pcall(vim.fn.setreg, "+", run.sql)
      vim.notify("Qaero: Copied run SQL", vim.log.levels.INFO)
      return run.sql, false
    end
    return nil, false
  end

  local rs = M.current_result_set()
  if not rs or not ui.last_rendered then
    return nil, false
  end
  local pos = vim.api.nvim_win_get_cursor(0)
  local line_str = vim.api.nvim_get_current_line()
  local row_idx, col_idx = renderer.cell_at_cursor(
    ui.last_rendered,
    line_str,
    pos[1],
    pos[2],
    ui.header_offset,
    #ui.displayed_rows,
    ui.is_body_only
  )
  if not row_idx or not col_idx then
    return nil, false
  end
  local row = ui.displayed_rows[row_idx]
  local cell = row and row[col_idx]
  local text = (not cell or cell.is_null) and "NULL" or tostring(cell.text or "")
  vim.fn.setreg('"', text)
  pcall(vim.fn.setreg, "+", text)
  vim.notify(
    string.format("Qaero: Copied %s (%d bytes)", rs.columns[col_idx].name or "cell", #text),
    vim.log.levels.INFO
  )
  return text, (cell == nil or cell.is_null == true)
end

---Copy the entire selected record as a TSV line.
function M.copy_current_row()
  local rs = M.current_result_set()
  if not rs or not ui.last_rendered then
    return
  end
  local pos = vim.api.nvim_win_get_cursor(0)
  local line_str = vim.api.nvim_get_current_line()
  local row_idx = renderer.cell_at_cursor(
    ui.last_rendered,
    line_str,
    pos[1],
    pos[2],
    ui.header_offset,
    #ui.displayed_rows,
    ui.is_body_only
  )
  if not row_idx then
    return
  end
  local row = ui.displayed_rows[row_idx]
  local parts = {}
  for c = 1, #rs.columns do
    local cell = row[c]
    parts[c] = (not cell or cell.is_null) and "NULL" or tostring(cell.text or "")
  end
  local joined = table.concat(parts, "\t")
  vim.fn.setreg('"', joined)
  pcall(vim.fn.setreg, "+", joined)
  vim.notify(string.format("Qaero: Copied row %d", row_idx), vim.log.levels.INFO)
end

---Fetch the next batch of rows from the active engine stream.
function M.fetch_next_batch()
  local out = ui.output
  local rs = M.current_result_set()
  if not rs or not rs.has_more or not out.query_id then
    vim.notify("Qaero: No additional rows available to fetch.", vim.log.levels.INFO)
    return
  end
  local qid = out.query_id
  local batch_size = config.options.results.batch_size or 100
  rpc.request("query.next", {
    query_id = qid,
    batch_size = batch_size,
    advance = false,
  }, function(err, res)
    if out.query_id ~= qid then
      return
    end
    if err then
      vim.notify("Qaero: Failed to fetch next batch: " .. (err.message or ""), vim.log.levels.ERROR)
      return
    end
    M.apply_batch_response(res, out)
  end)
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

  map("<CR>", function() M.inspect_current() end, "Inspect cell / jump / restore run")
  map("yy", function() M.copy_current_cell() end, "Copy exact cell value")
  map("yr", function() M.copy_current_row() end, "Copy entire row (TSV)")
  map("v", function()
    if layout.is_open() then
      drawer.toggle()
      sync_drawer_to_cursor()
    else
      M.inspect_current()
    end
  end, "Toggle live Record Inspector Drawer")
  map("S", function() M.show_column_stats() end, "Show column quick stats")
  map("n", function() M.fetch_next_batch() end, "Fetch next batch of rows")
  map("]", function()
    if ui.output.active_set < #ui.output.result_sets then
      ui.output.active_set = ui.output.active_set + 1
      M.render()
    end
  end, "Next result set")
  map("[", function()
    if ui.output.active_set > 1 then
      ui.output.active_set = ui.output.active_set - 1
      M.render()
    end
  end, "Previous result set")
  map("t", function()
    ui.output.show_types = not ui.output.show_types
    M.render()
  end, "Toggle full PostgreSQL column types row")
  map("s", function()
    local rs = M.current_result_set()
    if not rs or not ui.last_rendered then
      return
    end
    local pos = vim.api.nvim_win_get_cursor(0)
    local line_str = vim.api.nvim_get_current_line()
    local _, col_idx = renderer.cell_at_cursor(
      ui.last_rendered,
      line_str,
      pos[1],
      pos[2],
      ui.header_offset,
      #ui.displayed_rows,
      ui.is_body_only
    )
    col_idx = col_idx or 1
    if rs.sort_col == col_idx then
      rs.sort_asc = not rs.sort_asc
    else
      rs.sort_col = col_idx
      rs.sort_asc = true
    end
    M.render()
  end, "Sort loaded rows by current column")
  local function prompt_filter()
    local rs = M.current_result_set()
    if not rs then
      return
    end
    vim.ui.input({
      prompt = "Filter (e.g. tier = pro AND total > 200, or text; empty clears): ",
      default = rs.filter_text or "",
    }, function(val)
      if val == nil then
        return
      end
      rs.filter_text = vim.trim(val)
      M.render()
      if rs.filter_warning and rs.filter_text ~= "" then
        vim.notify("Qaero filter: " .. rs.filter_warning .. " (using text match)", vim.log.levels.WARN)
      end
    end)
  end
  map("f", prompt_filter, "Filter loaded rows (SQL predicate or text)")
  map("F", function()
    local rs = M.current_result_set()
    if rs and rs.filter_text and rs.filter_text ~= "" then
      rs.filter_text = ""
      rs.filter_warning = nil
      M.render()
      vim.notify("Qaero: Cleared results filter", vim.log.levels.INFO)
    end
  end, "Clear active results filter")
  map("e", function()
    require("qaero.transfer").export_interactive()
  end, "Export results")

  local function open_results_menu()
    require("qaero.ui.menu").open_actions("Output Actions", {
      { key = "1", label = "Switch to Data Table", action = function() M.set_view("data") end },
      { key = "2", label = "Switch to Explain Plan", action = function() M.set_view("explain") end },
      { key = "3", label = "Switch to Server Messages", action = function() M.set_view("messages") end },
      { key = "4", label = "Switch to Tab Runs History", action = function() M.set_view("runs") end },
      { key = "v", label = "Toggle Live Record Drawer", hl = "QaeroAccent", action = function()
        if layout.is_open() then drawer.toggle(); sync_drawer_to_cursor() else M.inspect_current() end
      end },
      { key = "S", label = "Column Quick Stats", action = function() M.show_column_stats() end },
      { key = "<CR>", label = "Inspect Full Cell & Record", action = function() M.inspect_current() end },
      { key = "yy", label = "Copy Exact Underlying Cell Value", action = function() M.copy_current_cell() end },
      { key = "yr", label = "Copy Full Row (TSV)", action = function() M.copy_current_row() end },
      { key = "n", label = "Fetch Next Batch from Server", action = function() M.fetch_next_batch() end },
      { key = "f", label = "Filter Loaded Rows (SQL predicate or text)", action = prompt_filter },
      { key = "e", label = "Export Results (CSV / TSV / JSON / MD)", hl = "QaeroConnected", action = function() require("qaero.transfer").export_interactive() end },
    })
  end

  map("m", open_results_menu, "Open output action menu")
  map("?", function()
    require("qaero.ui.menu").show_help("Qaero Output & Results Shortcuts", {
      {
        title = "Output Tabs & Layout",
        items = {
          { key = "1 / 2 / 3 / 4", label = "Switch Data / Explain / Messages / Runs" },
          { key = "v", label = "Toggle live vertical Record Inspector Drawer", hl = "QaeroAccent", action = function()
            if layout.is_open() then drawer.toggle(); sync_drawer_to_cursor() end
          end },
          { key = "S", label = "Column quick statistics (min/max/sum/avg/nulls)", action = function() M.show_column_stats() end },
          { key = "z / Z", label = "Maximize studio / zoom Results pane" },
        },
      },
      {
        title = "Inspect, Copy, Filter & Export",
        items = {
          { key = "<CR>", label = "Inspect cell / jump to error / restore run", action = function() M.inspect_current() end },
          { key = "yy / yr", label = "Copy exact cell value / full row TSV", action = function() M.copy_current_cell() end },
          { key = "s / f / F", label = "Sort column / SQL filter (tier = pro) / clear filter" },
          { key = "n", label = "Fetch next batch of rows from server", action = function() M.fetch_next_batch() end },
          { key = "] / [", label = "Switch multi-statement result set" },
          { key = "t", label = "Toggle full column data types row", action = function() ui.output.show_types = not ui.output.show_types; M.render() end },
          { key = "e", label = "Export results (CSV / TSV / JSON / Markdown)", hl = "QaeroConnected", action = function() require("qaero.transfer").export_interactive() end },
          { key = "m", label = "Open contextual action menu", action = open_results_menu },
        },
      },
    })
  end, "Show interactive results help")

  map("q", function()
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
        sync_drawer_to_cursor()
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

---Open or focus the results buffer (inside Floating Studio if open, or as a split in editor-first mode).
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
  out.status = "running"
  out.status_msg = ""
  out.result_sets = {}
  out.active_set = 1
  out.active_view = "data"
  out.started_at = vim.uv.hrtime()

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
  if not ev or not ev.query_id then
    return
  end
  local tabs = require("qaero.editor.tabs")
  local tab = tabs.find_by_query_id(ev.query_id)
  local out = (tab and tab.output) or (ui.output.query_id == ev.query_id and ui.output) or nil
  if not out then
    return
  end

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
  if not ev or not ev.message then
    return
  end
  local kind = (ev.severity or ""):upper() == "WARNING" and "warning" or "notice"
  -- Route to any active tab on this connection_id, or currently visible output.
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
  if not res then
    return
  end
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
      text = string.format("%s (%d ms client elapsed)", tag, rs.elapsed_ms or 0),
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
    -- If this statement returned no columns (e.g. CALL / CREATE / DO) and has notices/messages,
    -- show the Messages tab automatically for instant pgAdmin-like feedback!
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
---@param explain_res table
---@param profile_name string
---@param target_output table|nil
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
  ui.output = out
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
