-- Minimalist, borderless table renderer with row numbers, Nerd Font type glyphs,
-- sticky-header split output (header_lines + body_lines), and column quick statistics.
local icons = require("qaero.ui.icons")

local M = {}

local function display_width(str)
  return vim.fn.strdisplaywidth(str)
end

---Sanitize a cell value for single-line table display (never mutating underlying cell.text).
---@param cell table|nil
---@param max_width integer
---@param null_display string
---@return string, boolean
function M.format_cell_display(cell, max_width, null_display)
  if not cell or cell.is_null then
    return null_display, true
  end
  local text = tostring(cell.text or "")
  text = text:gsub("\r\n", "↵"):gsub("\n", "↵"):gsub("\r", "↵"):gsub("\t", " ")

  if max_width > 3 and display_width(text) > max_width then
    local truncated = vim.fn.strcharpart(text, 0, max_width - 1)
    while display_width(truncated) > max_width - 1 and #truncated > 0 do
      truncated = vim.fn.strcharpart(truncated, 0, vim.fn.strchars(truncated) - 1)
    end
    return truncated .. "…", false
  end
  return text, false
end

local function is_right_aligned(kind)
  return kind == "integer" or kind == "float" or kind == "decimal"
end

local function pad_cell(text, width, right_align)
  local w = display_width(text)
  if w >= width then
    return text
  end
  local pad = string.rep(" ", width - w)
  if right_align then
    return pad .. text
  end
  return text .. pad
end

---@class RenderedTable
---@field header_lines string[]
---@field header_hls table[]
---@field body_lines string[]
---@field body_hls table[]
---@field lines string[]          Combined header + body lines (for non-sticky/split fallback)
---@field highlights table[]      Combined highlights for `lines`
---@field data_start_line integer 1-based line number of first data row in `lines`
---@field col_spans table[]       Column index descriptors

---Render structured columns and rows into minimalist borderless lines with:
---  - Left `#` row number column
---  - Compact Nerd Font (or ASCII) type glyphs in column headers
---  - Sort arrows (`▲` / `▼`) when sorted
---  - Separate `header_lines` (2 lines for sticky float) and `body_lines` (scrollable data rows)
---@param columns table[]
---@param rows table[]
---@param opts table|nil { max_cell_width?: integer, show_types?: boolean, null_display?: string, sort_col?: integer, sort_asc?: boolean }
---@return RenderedTable
function M.render_table(columns, rows, opts)
  opts = opts or {}
  local max_w = opts.max_cell_width or 48
  local show_types = opts.show_types == true
  local null_display = opts.null_display or "NULL"
  local sort_col = opts.sort_col
  local sort_asc = opts.sort_asc ~= false

  if not columns or #columns == 0 then
    return {
      header_lines = {},
      header_hls = {},
      body_lines = {},
      body_hls = {},
      lines = {},
      highlights = {},
      data_start_line = 1,
      col_spans = {},
    }
  end

  local ncols = #columns
  local nrows = #rows
  local rownum_w = math.max(2, #tostring(math.max(1, nrows)))

  local widths = {}
  local header_labels = {}
  local header_types = {}

  for c = 1, ncols do
    local col = columns[c]
    local name = tostring(col.name or ("col_" .. c))
    local eff_kind = col.kind
    if not eff_kind or eff_kind == "other" then
      for r = 1, math.min(nrows, 20) do
        local cell = rows[r] and rows[r][c]
        if cell and not cell.is_null and cell.kind and cell.kind ~= "other" and cell.kind ~= "null" then
          eff_kind = cell.kind
          break
        end
      end
    end
    local glyph = icons.for_kind(eff_kind)
    local sort_mark = ""
    if sort_col == c then
      sort_mark = sort_asc and " ▲" or " ▼"
    end
    local label = (glyph ~= "" and (glyph .. " " .. name) or name) .. sort_mark
    local dtype = tostring(col.data_type or "")
    header_labels[c] = label
    header_types[c] = dtype

    local w = display_width(label)
    if show_types and dtype ~= "" then
      w = math.max(w, display_width(dtype))
    end
    widths[c] = math.min(math.max(w, 2), max_w)
  end

  local formatted = {}
  local is_null_grid = {}
  for r = 1, nrows do
    local row = rows[r]
    local frow = {}
    local nrow = {}
    for c = 1, ncols do
      local disp, is_null = M.format_cell_display(row[c], max_w, null_display)
      frow[c] = disp
      nrow[c] = is_null
      local dw = display_width(disp)
      if dw > widths[c] then
        widths[c] = math.min(dw, max_w)
      end
    end
    formatted[r] = frow
    is_null_grid[r] = nrow
  end

  local header_lines = {}
  local header_hls = {}
  local col_spans = {}

  -- Header Line 1: ` # │ 󰃭 date │ ...`
  local hparts = { " " .. pad_cell("#", rownum_w, true) .. " " }
  local byte_pos = #hparts[1]
  header_hls[#header_hls + 1] = { line = 0, col_start = 0, col_end = byte_pos, hl = "QaeroRowNum" }

  for c = 1, ncols do
    hparts[#hparts + 1] = "│"
    header_hls[#header_hls + 1] = { line = 0, col_start = byte_pos, col_end = byte_pos + #"│", hl = "QaeroBorder" }
    byte_pos = byte_pos + #"│"

    local label = header_labels[c]
    if display_width(label) > widths[c] then
      label = vim.fn.strcharpart(label, 0, math.max(1, widths[c] - 1)) .. "…"
    end
    local padded = " " .. pad_cell(label, widths[c], false) .. " "
    local start_b = byte_pos
    local end_b = byte_pos + #padded
    col_spans[c] = { col_index = c, byte_start = start_b, byte_end = end_b }
    header_hls[#header_hls + 1] = {
      line = 0,
      col_start = start_b + 1,
      col_end = end_b - 1,
      hl = (sort_col == c) and "QaeroAccent" or "QaeroColumnHeader",
    }
    hparts[#hparts + 1] = padded
    byte_pos = end_b
  end
  header_lines[1] = table.concat(hparts)

  -- Optional type row when toggled explicitly (non-sticky or expanded header)
  if show_types then
    local tparts = { " " .. string.rep(" ", rownum_w) .. " " }
    local tpos = #tparts[1]
    local tlnum = #header_lines
    for c = 1, ncols do
      tparts[#tparts + 1] = "│"
      header_hls[#header_hls + 1] = { line = tlnum, col_start = tpos, col_end = tpos + #"│", hl = "QaeroBorder" }
      tpos = tpos + #"│"

      local dtype = header_types[c]
      if display_width(dtype) > widths[c] then
        dtype = vim.fn.strcharpart(dtype, 0, math.max(1, widths[c] - 1)) .. "…"
      end
      local padded = " " .. pad_cell(dtype, widths[c], false) .. " "
      header_hls[#header_hls + 1] = {
        line = tlnum,
        col_start = tpos + 1,
        col_end = tpos + #padded - 1,
        hl = "QaeroColumnType",
      }
      tparts[#tparts + 1] = padded
      tpos = tpos + #padded
    end
    header_lines[#header_lines + 1] = table.concat(tparts)
  end

  -- Divider Rule: `───┼────────┼────`
  local rule_segs = { string.rep("─", rownum_w + 2) }
  for c = 1, ncols do
    rule_segs[#rule_segs + 1] = string.rep("─", widths[c] + 2)
  end
  local rule_line = table.concat(rule_segs, "┼")
  local rule_lnum = #header_lines
  header_lines[#header_lines + 1] = rule_line
  header_hls[#header_hls + 1] = { line = rule_lnum, col_start = 0, col_end = #rule_line, hl = "QaeroBorder" }

  -- Data rows (body)
  local body_lines = {}
  local body_hls = {}
  for r = 1, nrows do
    local rlnum = r - 1
    local num_str = " " .. pad_cell(tostring(r), rownum_w, true) .. " "
    local rparts = { num_str }
    local rpos = #num_str
    body_hls[#body_hls + 1] = { line = rlnum, col_start = 0, col_end = rpos, hl = "QaeroRowNum" }

    local raw_row = rows[r]
    local frow = formatted[r]
    local nrow = is_null_grid[r]

    for c = 1, ncols do
      rparts[#rparts + 1] = "│"
      body_hls[#body_hls + 1] = { line = rlnum, col_start = rpos, col_end = rpos + #"│", hl = "QaeroBorder" }
      rpos = rpos + #"│"

      local cell = raw_row[c]
      local is_null = nrow[c]
      local kind = (cell and cell.kind) or (columns[c] and columns[c].kind) or "other"
      local right_align = (not is_null) and is_right_aligned(kind)
      local padded = " " .. pad_cell(frow[c], widths[c], right_align) .. " "

      local hl = nil
      if is_null then
        hl = "QaeroNull"
      elseif kind == "integer" or kind == "float" or kind == "decimal" then
        hl = "QaeroNumber"
      elseif kind == "boolean" then
        hl = "QaeroBoolean"
      end
      if hl then
        body_hls[#body_hls + 1] = {
          line = rlnum,
          col_start = rpos + 1,
          col_end = rpos + #padded - 1,
          hl = hl,
        }
      end

      rparts[#rparts + 1] = padded
      rpos = rpos + #padded
    end
    body_lines[r] = table.concat(rparts)
  end

  -- Combined lines/highlights for non-sticky fallback & backwards compatibility
  local lines = {}
  local highlights = {}
  for _, l in ipairs(header_lines) do
    lines[#lines + 1] = l
  end
  for _, h in ipairs(header_hls) do
    highlights[#highlights + 1] = h
  end
  local header_count = #header_lines
  for _, l in ipairs(body_lines) do
    lines[#lines + 1] = l
  end
  for _, h in ipairs(body_hls) do
    highlights[#highlights + 1] = {
      line = h.line + header_count,
      col_start = h.col_start,
      col_end = h.col_end,
      hl = h.hl,
    }
  end

  return {
    header_lines = header_lines,
    header_hls = header_hls,
    body_lines = body_lines,
    body_hls = body_hls,
    lines = lines,
    highlights = highlights,
    data_start_line = header_count + 1,
    col_spans = col_spans,
  }
end

---Determine which 1-based (row_index, col_index) corresponds to a cursor position.
---Works identically for BOTH sticky body buffers (`header_offset = 0`, `first_data_line = 1`)
---and combined buffers (`header_offset + rendered.data_start_line`).
---@param rendered RenderedTable
---@param line_str string
---@param cursor_line integer 1-based line in buffer
---@param cursor_col integer 0-based byte offset on cursor_line
---@param header_offset integer number of lines preceding the data rows
---@param total_rows integer
---@param is_body_only boolean|nil true when rendering body lines separately in sticky mode
---@return integer|nil, integer|nil
function M.cell_at_cursor(rendered, line_str, cursor_line, cursor_col, header_offset, total_rows, is_body_only)
  if not rendered or total_rows <= 0 then
    return nil, nil
  end
  local first_row_line = is_body_only and (header_offset + 1) or (header_offset + rendered.data_start_line)
  local row_idx = cursor_line - first_row_line + 1
  if row_idx < 1 or row_idx > total_rows then
    return nil, nil
  end

  -- Borderless grid: `<rownum> │ col1 │ col2 │ ...`
  -- Number of `│` delimiters before cursor maps 1-to-1 to column index (0 -> col 1).
  local prefix = line_str:sub(1, cursor_col + 1)
  local sep_count = 0
  local idx = 1
  while true do
    local s, e = prefix:find("│", idx, true)
    if not s then
      break
    end
    sep_count = sep_count + 1
    idx = e + 1
  end

  local ncols = #rendered.col_spans
  if sep_count < 1 then
    return row_idx, 1
  end
  if sep_count > ncols then
    return row_idx, ncols
  end
  return row_idx, sep_count
end

---Compute instant client-side summary statistics for a column across loaded rows.
---@param columns table[]
---@param rows table[]
---@param col_idx integer
---@return table|nil
function M.column_stats(columns, rows, col_idx)
  local col = columns and columns[col_idx]
  if not col then
    return nil
  end
  local total = #rows
  local nulls = 0
  local non_null = 0
  local distinct_set = {}
  local distinct_count = 0

  local is_num = col.kind == "integer" or col.kind == "float" or col.kind == "decimal"
  local num_count = 0
  local sum = 0
  local min_v, max_v = nil, nil

  for _, row in ipairs(rows) do
    local cell = row[col_idx]
    if not cell or cell.is_null then
      nulls = nulls + 1
    else
      non_null = non_null + 1
      local txt = tostring(cell.text or "")
      if not distinct_set[txt] then
        distinct_set[txt] = true
        distinct_count = distinct_count + 1
      end
      if is_num then
        local nv = cell.number or tonumber(txt)
        if nv then
          num_count = num_count + 1
          sum = sum + nv
          if not min_v or nv < min_v then
            min_v = nv
          end
          if not max_v or nv > max_v then
            max_v = nv
          end
        end
      end
    end
  end

  local stats = {
    column = col.name,
    data_type = col.data_type,
    kind = col.kind,
    total = total,
    non_null = non_null,
    nulls = nulls,
    distinct = distinct_count,
  }
  if is_num and num_count > 0 then
    stats.min = min_v
    stats.max = max_v
    stats.sum = sum
    stats.avg = sum / num_count
  end
  return stats
end

return M
