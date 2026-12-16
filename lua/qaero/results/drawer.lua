-- Multi-Mode Record Inspector Drawer for qaero.nvim.
-- Modes: [1] Record  |  [2] JSON (lossless pretty-printed)  |  [3] SQL (PK-safe dialect-aware)
-- Features:
--   - Previous / Next record navigation (`h` / `l`) synced with originating grid
--   - Field search (`/`), copy field (`y` / `yy`), copy full record (`Y`)
--   - Real PK / FK metadata badges when table provenance is known (never guessed!)
--   - Foreign-key relational drill-down (`gf` / `<CR>` on FK field) with back-navigation (`<C-o>`)
--   - Esc steps back through inspected records, then returns to the Results grid.

local icons = require("qaero.ui.icons")
local layout = require("qaero.ui.layout")
local ui_comp = require("qaero.ui.components")
local rpc = require("qaero.rpc.client")
local renderer = require("qaero.results.renderer")

local M = {}

local ns = vim.api.nvim_create_namespace("qaero_record_drawer")

local state = {
  buf = nil,
  mode = "record", -- "record" | "json" | "sql"
  filter = "",
  columns = nil,
  row = nil,
  row_idx = nil,
  total_rows = 0,
  source_object = nil, -- { profile, connection_id, driver, schema, name }
  table_meta = nil, -- cached ObjectDetails for source_object (PKs & FKs)
  table_meta_key = nil,
  line_values = {}, -- 1-based line -> { col_name, text, is_null, kind, fk? }
  on_step_record = nil, -- callback(delta) registered by results/init.lua
  on_close_return = nil, -- callback() to restore exact grid cell focus
  fk_stack = {}, -- back-navigation stack when following FK relationships
  fk_request = nil,
}

---Register callbacks so the Inspector stays cleanly decoupled from results/init.lua.
---@param callbacks table { on_step?: fun(delta: integer), on_close?: fun() }
function M.set_callbacks(callbacks)
  callbacks = callbacks or {}
  state.on_step_record = callbacks.on_step
  state.on_close_return = callbacks.on_close
end

local function quote_ident(name)
  return '"' .. tostring(name or ""):gsub('"', '""') .. '"'
end

local function quote_literal(cell)
  if not cell or cell.is_null then
    return "NULL"
  end
  local txt = tostring(cell.text or "")
  if cell.kind == "integer" or cell.kind == "float" or cell.kind == "decimal" then
    if txt:match("^%-?%d+%.?%d*$") then
      return txt
    end
  elseif cell.kind == "boolean" then
    local low = txt:lower()
    if low == "true" or low == "false" then
      return low:upper()
    end
  end
  return "'" .. txt:gsub("'", "''") .. "'"
end

---Pretty-print a decoded JSON Lua value recursively (for nested JSONB inspection).
local function format_json_value(val, indent)
  indent = indent or 0
  local pad = string.rep("  ", indent)
  local t = type(val)
  if val == vim.NIL or t == "nil" then
    return "null"
  elseif t == "boolean" then
    return val and "true" or "false"
  elseif t == "number" then
    return tostring(val)
  elseif t == "string" then
    return vim.json.encode(val)
  elseif t == "table" then
    if vim.islist(val) then
      if #val == 0 then
        return "[]"
      end
      local parts = {}
      for _, v in ipairs(val) do
        parts[#parts + 1] = pad .. "  " .. format_json_value(v, indent + 1)
      end
      return "[\n" .. table.concat(parts, ",\n") .. "\n" .. pad .. "]"
    else
      local keys = {}
      for k, _ in pairs(val) do
        keys[#keys + 1] = tostring(k)
      end
      table.sort(keys)
      if #keys == 0 then
        return "{}"
      end
      local parts = {}
      for _, k in ipairs(keys) do
        parts[#parts + 1] = pad .. "  " .. vim.json.encode(k) .. ": " .. format_json_value(val[k], indent + 1)
      end
      return "{\n" .. table.concat(parts, ",\n") .. "\n" .. pad .. "}"
    end
  end
  return vim.json.encode(tostring(val))
end

local function pretty_json_string(raw)
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok then
    return vim.split(tostring(raw or ""), "\n", { plain = true })
  end
  return vim.split(format_json_value(decoded, 0), "\n", { plain = true })
end

---Build lossless JSON representation of the current record, explicitly annotating non-JSON types.
---@return string[] lines, string raw_json
local function build_record_json(columns, row)
  local notes = {}
  local fields = {}
  for c, col in ipairs(columns) do
    local cell = row[c]
    local cname = tostring(col.name or ("col_" .. c))
    local key_json = vim.json.encode(cname)
    local val_json
    if not cell or cell.is_null then
      val_json = "null"
    elseif cell.kind == "boolean" then
      local low = tostring(cell.text or ""):lower()
      val_json = (low == "true" or low == "t" or low == "1") and "true" or "false"
    elseif cell.kind == "integer" or cell.kind == "float" or cell.kind == "decimal" then
      local raw = tostring(cell.text or "")
      if raw:match("^%-?%d+%.?%d*$") and #raw <= 15 then
        val_json = raw
      else
        -- Preserve arbitrary-precision numeric / int64 losslessly as JSON string
        val_json = vim.json.encode(raw)
        notes[#notes + 1] = string.format("`%s` encoded as string to preserve exact precision", cname)
      end
    elseif cell.kind == "json" and cell.text and cell.text ~= "" then
      local ok, dec = pcall(vim.json.decode, cell.text)
      if ok then
        val_json = format_json_value(dec, 1)
      else
        val_json = vim.json.encode(cell.text)
      end
    elseif cell.kind == "binary" then
      val_json = vim.json.encode(tostring(cell.text or ""))
      notes[#notes + 1] = string.format("`%s` is binary data represented as text/hex", cname)
    else
      val_json = vim.json.encode(tostring(cell.text or ""))
    end
    fields[#fields + 1] = "  " .. key_json .. ": " .. val_json
  end

  local raw_json = "{\n" .. table.concat(fields, ",\n") .. "\n}"
  local lines = vim.split(raw_json, "\n", { plain = true })
  if #notes > 0 then
    lines[#lines + 1] = ""
    for _, n in ipairs(notes) do
      lines[#lines + 1] = "// Note: " .. n
    end
  end
  return lines, raw_json
end

local function build_key_maps()
  local pk_set = {}
  local fk_map = {} -- col_lower -> { ref_schema, ref_table, ref_column, constraint? }
  if state.table_meta and state.table_meta.columns then
    for _, c in ipairs(state.table_meta.columns) do
      local low = tostring(c.name or ""):lower()
      if c.primary_key then
        pk_set[low] = true
      end
      if c.foreign_key and c.ref_table and c.ref_table ~= "" then
        fk_map[low] = {
          ref_schema = c.ref_schema or (state.source_object and state.source_object.schema) or "",
          ref_table = c.ref_table,
          ref_column = c.ref_column or "",
        }
      end
    end
    -- Attach full composite FK constraint descriptors when present
    for _, con in ipairs(state.table_meta.constraints or {}) do
      if con.type == "FOREIGN KEY" and con.columns and con.ref_table and con.ref_table ~= "" then
        for i, col_name in ipairs(con.columns) do
          local low = tostring(col_name):lower()
          fk_map[low] = {
            ref_schema = con.ref_schema or (state.source_object and state.source_object.schema) or "",
            ref_table = con.ref_table,
            ref_column = (con.ref_columns and con.ref_columns[i]) or "",
            constraint = con, -- preserves composite keys cleanly!
          }
        end
      end
    end
  end
  return pk_set, fk_map
end

local function build_record_sql(columns, row, pk_set)
  local src = state.source_object
  local lines = {}

  if not src or not src.name or src.name == "" then
    lines[#lines + 1] = "-- Row identity unavailable: result came from an ad-hoc query."
    lines[#lines + 1] = "-- Browse a table directly (`o` in Explorer) to inspect PK-based SQL."
    lines[#lines + 1] = ""
    lines[#lines + 1] = "-- Column values snapshot:"
    for c, col in ipairs(columns) do
      lines[#lines + 1] = string.format("--   %s = %s", quote_ident(col.name), quote_literal(row[c]))
    end
    return lines
  end

  local is_sqlite = (src.driver or ""):lower() == "sqlite"
  local target = (is_sqlite and (not src.schema or src.schema == "main"))
      and quote_ident(src.name)
    or (quote_ident(src.schema or "public") .. "." .. quote_ident(src.name))

  -- Build WHERE clause strictly from known PK columns (never fabricating identity!)
  local pk_preds = {}
  local col_list = {}
  for c, col in ipairs(columns) do
    col_list[#col_list + 1] = quote_ident(col.name)
    if pk_set[tostring(col.name or ""):lower()] then
      local cell = row[c]
      if not cell or cell.is_null then
        pk_preds[#pk_preds + 1] = quote_ident(col.name) .. " IS NULL"
      else
        pk_preds[#pk_preds + 1] = quote_ident(col.name) .. " = " .. quote_literal(cell)
      end
    end
  end

  if #pk_preds == 0 then
    lines[#lines + 1] = string.format("-- No primary key metadata found for %s.", target)
    lines[#lines + 1] = "-- Row identity is not guaranteed; review predicate carefully."
    lines[#lines + 1] = ""
    lines[#lines + 1] = string.format("SELECT %s", table.concat(col_list, ", "))
    lines[#lines + 1] = string.format("FROM %s", target)
    lines[#lines + 1] = "-- WHERE <specify unique condition>;"
    return lines
  end

  lines[#lines + 1] = string.format("-- Primary-key lookup for %s (Row #%d)", target, state.row_idx or 1)
  lines[#lines + 1] = string.format("SELECT %s", table.concat(col_list, ", "))
  lines[#lines + 1] = string.format("FROM %s", target)
  lines[#lines + 1] = string.format("WHERE %s;", table.concat(pk_preds, "\n  AND "))
  return lines
end

local function fetch_table_meta_if_needed(src)
  if not src or not src.connection_id or not src.name or src.name == "" then
    state.table_meta = nil
    state.table_meta_key = nil
    return
  end
  local key = string.format("%s:%s.%s", src.connection_id, src.schema or "", src.name)
  if state.table_meta_key == key then
    return
  end
  state.table_meta_key = key
  state.table_meta = nil
  rpc.request("metadata.describe", {
    connection_id = src.connection_id,
    kind = src.kind or "table",
    catalog = src.catalog,
    schema = src.schema,
    name = src.name,
  }, function(err, res)
    if err or not res or state.table_meta_key ~= key then
      return
    end
    state.table_meta = res.details
    M.render()
  end)
end

local function build_chrome()
  local sep_ch = icons.get("sep")
  local modes = {
    { id = "record", label = "1:" .. icons.get("record") .. " Record" },
    { id = "json", label = "2:" .. icons.get("json") .. " JSON" },
    { id = "sql", label = "3:" .. icons.get("sql") .. " SQL" },
  }
  local chunks = { { " ", "Normal" } }
  if state.row_idx then
    local total_str = (state.total_rows and state.total_rows > 0) and string.format("%d/%d", state.row_idx, state.total_rows) or tostring(state.row_idx)
    chunks[#chunks + 1] = { "Row " .. total_str .. " ", "QaeroTitle" }
    chunks[#chunks + 1] = { sep_ch .. " ", "QaeroBorder" }
  end
  for i, m in ipairs(modes) do
    local hl = (state.mode == m.id) and "QaeroTabActive" or "QaeroTabInactive"
    chunks[#chunks + 1] = { " " .. m.label .. " ", hl }
    if i < #modes then
      chunks[#chunks + 1] = { sep_ch, "QaeroBorder" }
    end
  end
  chunks[#chunks + 1] = { " ", "Normal" }

  return chunks, " Esc Back · q Close "
end

---Follow a foreign key relationship on the cursor line (supports composite keys; never guesses!).
function M.follow_fk()
  local w = layout.get_win("drawer")
  if not w or not vim.api.nvim_win_is_valid(w) then
    return
  end
  local line = vim.api.nvim_win_get_cursor(w)[1]
  local item = state.line_values[line]
  if not item or not item.fk then
    ui_comp.notify("Current field has no foreign key relationship.", vim.log.levels.INFO)
    return
  end
  if item.is_null then
    ui_comp.notify("Cannot follow foreign key: field value is NULL.", vim.log.levels.INFO)
    return
  end
  local src = state.source_object
  if not src or not src.connection_id then
    ui_comp.notify("Active connection required to follow foreign key.", vim.log.levels.WARN)
    return
  end

  local fk = item.fk
  local con = fk.constraint
  local preds = {}
  if con and con.columns and con.ref_columns and #con.columns > 0 and #con.columns == #con.ref_columns then
    -- Composite or single FK resolved strictly via constraint column alignment
    for idx, src_col_name in ipairs(con.columns) do
      local ref_col_name = con.ref_columns[idx]
      local found_cell = nil
      for ci, c in ipairs(state.columns or {}) do
        if tostring(c.name or ""):lower() == tostring(src_col_name):lower() then
          found_cell = state.row and state.row[ci]
          break
        end
      end
      if not found_cell or found_cell.is_null then
        ui_comp.notify("Composite foreign key contains NULL value; cannot resolve referenced record.", vim.log.levels.INFO)
        return
      end
      preds[#preds + 1] = quote_ident(ref_col_name) .. " = " .. quote_literal(found_cell)
    end
  elseif fk.ref_column and fk.ref_column ~= "" then
    preds[1] = quote_ident(fk.ref_column) .. " = " .. quote_literal({ text = item.text, kind = item.kind, is_null = false })
  else
    ui_comp.notify("Referenced key column metadata unavailable.", vim.log.levels.WARN)
    return
  end

  local is_sqlite = (src.driver or ""):lower() == "sqlite"
  local ref_target = (is_sqlite and (not fk.ref_schema or fk.ref_schema == "" or fk.ref_schema == "main"))
      and quote_ident(fk.ref_table)
    or (quote_ident(fk.ref_schema ~= "" and fk.ref_schema or "public") .. "." .. quote_ident(fk.ref_table))
  local sql = string.format("SELECT * FROM %s WHERE %s LIMIT 10;", ref_target, table.concat(preds, " AND "))

  local previous = {
    columns = state.columns,
    row = state.row,
    row_idx = state.row_idx,
    total_rows = state.total_rows,
    source_object = state.source_object,
    table_meta = state.table_meta,
    table_meta_key = state.table_meta_key,
    cursor = vim.api.nvim_win_get_cursor(w),
  }
  state.fk_request = previous

  rpc.request("query.start", {
    connection_id = src.connection_id,
    sql = sql,
    timeout_ms = 10000,
    batch_size = 10,
    max_rows = 10,
    record_history = false,
  }, function(err, sres)
    if state.fk_request ~= previous then
      if sres and sres.query_id then
        rpc.request("query.close", { query_id = sres.query_id }, function() end)
      end
      return
    end
    if err or not sres or not sres.query_id then
      state.fk_request = nil
      ui_comp.notify("FK lookup failed: " .. tostring(err and err.message or "error"), vim.log.levels.ERROR)
      return
    end
    rpc.request("query.next", { query_id = sres.query_id, batch_size = 10 }, function(nerr, nres)
      rpc.request("query.close", { query_id = sres.query_id }, function() end)
      if state.fk_request ~= previous then return end
      state.fk_request = nil
      if nerr or not nres or not nres.rows or #nres.rows == 0 then
        ui_comp.notify("No referenced record found in " .. fk.ref_table, vim.log.levels.INFO)
        return
      end
      state.fk_stack[#state.fk_stack + 1] = previous
      local next_src = {
        profile = src.profile,
        connection_id = src.connection_id,
        driver = src.driver,
        kind = "table",
        schema = fk.ref_schema ~= "" and fk.ref_schema or src.schema,
        name = fk.ref_table,
      }
      M.update(nres.columns, nres.rows[1], 1, {
        total_rows = #nres.rows,
        source_object = next_src,
        keep_fk_stack = true,
      })
    end)
  end)
end

---Pop back to the previous record in the foreign-key navigation stack (`<C-o>`).
function M.go_back()
  if state.fk_request then
    state.fk_request = nil
    return true
  end
  local prev = table.remove(state.fk_stack)
  if not prev then
    return
  end
  state.columns = prev.columns
  state.row = prev.row
  state.row_idx = prev.row_idx
  state.total_rows = prev.total_rows
  state.source_object = prev.source_object
  state.table_meta = prev.table_meta
  state.table_meta_key = prev.table_meta_key
  M.render()
  local w = layout.get_win("drawer")
  if w and prev.cursor then
    pcall(vim.api.nvim_win_set_cursor, w, prev.cursor)
  end
  return true
end

---Copy the exact underlying value of the field under the Inspector cursor.
function M.copy_field()
  local w = layout.get_win("drawer")
  if not w or not vim.api.nvim_win_is_valid(w) then
    return
  end
  local line = vim.api.nvim_win_get_cursor(w)[1]
  local item = state.line_values[line]
  if not item then
    return
  end
  local val = item.is_null and "NULL" or tostring(item.text or "")
  vim.fn.setreg('"', val)
  pcall(vim.fn.setreg, "+", val)
  ui_comp.notify(string.format("Copied %s (%d bytes)", item.col_name or "field", #val), vim.log.levels.INFO)
end

---Copy the entire inspected record as lossless pretty JSON.
function M.copy_record()
  if not state.columns or not state.row then
    return
  end
  local _, raw_json = build_record_json(state.columns, state.row)
  vim.fn.setreg('"', raw_json)
  pcall(vim.fn.setreg, "+", raw_json)
  ui_comp.notify(string.format("Copied record #%d as JSON (%d bytes)", state.row_idx or 1, #raw_json), vim.log.levels.INFO)
end

---Filter fields inside the Record Inspector by name or value.
function M.search_fields()
  ui_comp.input({ title = "Search fields (empty clears)", default = state.filter }, function(val)
    if val == nil then
      return
    end
    state.filter = vim.trim(val)
    M.render()
  end)
end

---Switch Inspector presentation mode (`"record"` | `"json"` | `"sql"`).
---@param mode "record"|"json"|"sql"
function M.set_mode(mode)
  if mode ~= "record" and mode ~= "json" and mode ~= "sql" then
    return
  end
  state.mode = mode
  M.render()
end

---Step to previous (`-1`) or next (`+1`) record in the originating Results grid.
---@param delta integer
function M.step_record(delta)
  if state.on_step_record then
    state.on_step_record(delta)
  end
end

local function close_and_return()
  M.set_visible(false)
  if state.on_close_return then
    pcall(state.on_close_return)
  elseif layout.is_open() and layout.get_win("results_body") then
    layout.focus("results")
  end
end

local function ensure_buf()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    return state.buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "qaero-drawer"
  vim.bo[buf].modifiable = false
  pcall(vim.api.nvim_buf_set_name, buf, "qaero://record-inspector")

  layout.bind_studio_nav(buf, { is_editor = false })
  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
  end

  map("1", function() M.set_mode("record") end, "Inspector: Record view")
  map("2", function() M.set_mode("json") end, "Inspector: JSON view")
  map("3", function() M.set_mode("sql") end, "Inspector: SQL view")
  map("<Tab>", function()
    local nxt = (state.mode == "record") and "json" or ((state.mode == "json") and "sql" or "record")
    M.set_mode(nxt)
  end, "Cycle Inspector mode")
  map("h", function() M.step_record(-1) end, "Previous record")
  map("[", function() M.step_record(-1) end, "Previous record")
  map("l", function() M.step_record(1) end, "Next record")
  map("]", function() M.step_record(1) end, "Next record")
  map("y", M.copy_field, "Copy exact field value")
  map("yy", M.copy_field, "Copy exact field value")
  map("Y", M.copy_record, "Copy full record as JSON")
  map("/", M.search_fields, "Search fields")
  map("<BS>", function()
    if state.filter ~= "" then
      state.filter = ""
      M.render()
    end
  end, "Clear field search")
  map("gf", M.follow_fk, "Follow foreign key relationship")
  map("<CR>", M.follow_fk, "Follow foreign key relationship")
  map("<C-o>", M.go_back, "Back to previous inspected record")
  map("a", function()
    require("qaero.core.actions").open_palette({ pane = "inspector" })
  end, "Open Inspector actions")
  map("m", function()
    require("qaero.core.actions").open_palette({ pane = "inspector" })
  end, "Open Inspector actions")
  map("?", function()
    require("qaero.core.actions").show_help("inspector")
  end, "Open commands")
  map("q", close_and_return, "Close Record Inspector")
  map("v", close_and_return, "Toggle Record Inspector")
  map("<Esc>", function()
    if not M.go_back() then close_and_return() end
  end, "Back to previous record or Results")

  state.buf = buf
  layout.set_buf("drawer", buf)
  return buf
end

---Show or hide the Record Inspector Drawer in the Studio.
---@param visible boolean
function M.set_visible(visible)
  ensure_buf()
  layout.set_drawer_visible(visible)
  if visible then
    M.render()
  else
    state.fk_request = nil
  end
end

---Toggle Record Inspector Drawer visibility.
function M.toggle()
  local st = layout.get_state()
  M.set_visible(not st.drawer_visible)
end

---Render the currently loaded record into the Inspector buffer according to `state.mode`.
function M.render()
  local buf = ensure_buf()
  local lines = {}
  local hls = {}
  local line_values = {}

  local function push(text, hl, val_item)
    for _, seg in ipairs(ui_comp.sanitize_lines({ text })) do
      local lnum = #lines
      lines[#lines + 1] = seg
      if val_item then
        line_values[#lines] = val_item
      end
      if hl then
        hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #seg, hl = hl }
      end
    end
  end

  if not state.columns or #state.columns == 0 or not state.row then
    local el, eh = ui_comp.render_empty_state({
      title = "No record selected.",
      message = "Move cursor onto a result row to inspect it.",
      indent = " ",
    })
    for idx, l in ipairs(el) do
      local lnum = #lines
      lines[#lines + 1] = l
      for _, h in ipairs(eh) do
        if h.line == idx - 1 then
          hls[#hls + 1] = { line = lnum, col_start = h.col_start, col_end = h.col_end, hl = h.hl }
        end
      end
    end
  else
    local pk_set, fk_map = build_key_maps()

    if state.source_object and state.source_object.name then
      local obj_lbl = (state.source_object.schema and state.source_object.schema ~= "" and state.source_object.schema ~= "main")
          and (state.source_object.schema .. "." .. state.source_object.name)
        or state.source_object.name
      local depth_note = (#state.fk_stack > 0) and string.format("  (FK depth %d · <C-o> back)", #state.fk_stack) or ""
      push(" " .. icons.get("table") .. " " .. obj_lbl .. depth_note, "QaeroBreadcrumb")
      push("")
    end

    if state.mode == "json" then
      local jlines = build_record_json(state.columns, state.row)
      vim.bo[buf].filetype = "json"
      for _, jl in ipairs(jlines) do
        push(" " .. jl, nil)
      end
    elseif state.mode == "sql" then
      local slines = build_record_sql(state.columns, state.row, pk_set)
      vim.bo[buf].filetype = "sql"
      for _, sl in ipairs(slines) do
        push(" " .. sl, nil)
      end
    else
      vim.bo[buf].filetype = "qaero-drawer"
      if state.filter ~= "" then
        push(string.format(" %s Filter: %s  (<BS> clear)", icons.get("search"), state.filter), "QaeroStatusWarning")
        push("")
      end

      local q = state.filter:lower()
      local shown = 0
      for c, col in ipairs(state.columns) do
        local cell = state.row[c]
        local is_null = (not cell) or cell.is_null == true
        local raw_text = is_null and "NULL" or tostring(cell.text or "")
        local is_empty = (not is_null) and raw_text == ""
        local cname = col.name or ("col_" .. c)
        local low = cname:lower()
        local is_pk = pk_set[low] == true
        local fk = fk_map[low]

        if q == "" or low:find(q, 1, true) or raw_text:lower():find(q, 1, true) then
          shown = shown + 1
          local item = {
            col_name = cname,
            text = raw_text,
            is_null = is_null,
            kind = (cell and cell.kind) or col.kind,
            fk = fk,
          }
          local badges = {}
          if is_pk then badges[#badges + 1] = "PK" end
          if fk then
            local ref = fk.ref_table .. (fk.ref_column ~= "" and ("." .. fk.ref_column) or "")
            badges[#badges + 1] = "FK " .. icons.get("arrow_right") .. " " .. ref .. " [gf]"
          end
          local title = "  " .. ui_comp.sanitize_line(cname)
          local data_type = col.data_type and col.data_type ~= "" and ("  " .. ui_comp.sanitize_line(col.data_type)) or ""
          local badge_str = #badges > 0 and ("  [" .. ui_comp.sanitize_line(table.concat(badges, " · ")) .. "]") or ""
          local line = #lines
          push(title .. data_type .. badge_str, nil, item)
          hls[#hls + 1] = { line = line, col_start = 0, col_end = #title, hl = "QaeroTitle" }
          if data_type ~= "" then
            hls[#hls + 1] = { line = line, col_start = #title, col_end = #title + #data_type, hl = "QaeroHint" }
          end
          if badge_str ~= "" then
            hls[#hls + 1] = { line = line, col_start = #title + #data_type, col_end = -1,
              hl = is_pk and "QaeroTreePrimaryKey" or "QaeroTreeForeignKey" }
          end

          if is_null then
            push("   NULL", "QaeroValueNull", item)
          elseif is_empty then
            push('   ""', "QaeroValueEmptyString", item)
          elseif cell and cell.kind == "json" and #raw_text > 0 then
            for _, jl in ipairs(pretty_json_string(raw_text)) do
              push("   " .. jl, "QaeroValueJSON", item)
            end
          else
            local val_hl = renderer.classify_cell_hl(cell, col, is_null, is_empty, false, nil)
            for _, vl in ipairs(vim.split(raw_text, "\n", { plain = true })) do
              push("   " .. vl, val_hl, item)
            end
          end
          push("", nil, nil)
        end
      end

      if shown == 0 then
        push(" No fields matched filter " .. string.format("%q", state.filter) .. ".", "QaeroMuted")
      end
    end
  end

  state.line_values = line_values
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  if state.mode == "record" then
    for _, h in ipairs(hls) do
      pcall(vim.api.nvim_buf_add_highlight, buf, ns, h.hl, h.line, h.col_start, h.col_end)
    end
  end

  local title_chunks, footer = build_chrome()
  layout.set_chrome("drawer", title_chunks, footer)
end

---Update the Record Inspector with a selected table row and optional provenance metadata.
---@param columns table[]|nil
---@param row table[]|nil
---@param row_idx integer|nil
---@param opts table|nil { total_rows?: integer, source_object?: table, keep_fk_stack?: boolean }
function M.update(columns, row, row_idx, opts)
  opts = opts or {}
  state.columns = columns
  state.row = row
  state.row_idx = row_idx
  state.total_rows = opts.total_rows or state.total_rows or 0
  state.fk_request = nil
  if not opts.keep_fk_stack then
    state.fk_stack = {}
  end
  if opts.source_object ~= nil then
    state.source_object = opts.source_object
    fetch_table_meta_if_needed(opts.source_object)
  elseif not columns then
    state.source_object = nil
    state.table_meta = nil
    state.table_meta_key = nil
  end
  M.render()
end

---Expose current inspector state for unit tests.
function M._get_state_for_test()
  return state
end

return M
