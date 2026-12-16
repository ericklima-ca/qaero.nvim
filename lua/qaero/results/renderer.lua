-- High-performance, semantic Data Grid renderer for qaero.nvim.
-- Features:
--   - Fast-path ASCII display width + exact multibyte/CJK/emoji/tab/multiline handling
--   - Full semantic value highlighting (Number, String, Boolean, Date, Null, EmptyString, JSON, Binary, ForeignKey, Truncated)
--   - Viewport-only lazy highlighting (`compute_line_highlights`) for O(visible_rows) redraw on 10,000+ rows
--   - Column management (hide, reorder, custom width, auto-fit, freeze divider, reset)
--   - Exact-value serialization (TSV, CSV, JSON, Markdown, Headers) never reading truncated display text

local icons = require("qaero.ui.icons")
local ui_comp = require("qaero.ui.components")

local M = {}

local display_width = ui_comp.display_width

---Compute a stable schema signature for column preference persistence.
---Includes profile + exact ordered column names and types so unrelated queries never collide.
---@param profile string|nil
---@param columns table[]|nil
---@return string
function M.schema_signature(profile, columns)
  if not columns or #columns == 0 then
    return ""
  end
  local parts = { tostring(profile or "?") }
  for _, c in ipairs(columns) do
    parts[#parts + 1] = tostring(c.name or "") .. ":" .. tostring(c.data_type or c.kind or "")
  end
  return table.concat(parts, "|")
end

---Sanitize a cell value for single-line grid display (NEVER mutates underlying `cell.text`).
---Distinguishes NULL, empty string `""`, zero `0`, false `false`, and truncated strings clearly.
---@param cell table|nil
---@param max_width integer
---@param null_display string
---@return string display_text, boolean is_null, boolean is_empty, boolean is_truncated
function M.format_cell_display(cell, max_width, null_display)
  if not cell or cell.is_null then
    return null_display, true, false, false
  end
  local raw = tostring(cell.text or "")
  if raw == "" then
    return '""', false, true, false
  end
  local text = raw
  if text:find("[\r\n\t]") then
    local nl_sym = icons.is_ascii() and "\\n" or "↵"
    text = text:gsub("\r\n", nl_sym):gsub("\n", nl_sym):gsub("\r", nl_sym):gsub("\t", " ")
  end
  if display_width(text) > max_width then
    local truncated = ui_comp.truncate_display(text, max_width)
    return truncated, false, false, true
  end
  return text, false, false, false
end

---Determine the semantic highlight group for a typed cell without mutating its value.
---@param cell table|nil
---@param col table|nil
---@param is_null boolean
---@param is_empty boolean
---@param is_truncated boolean
---@param fk_map table|nil map of col_name_lower -> fk_meta
---@return string|nil
function M.classify_cell_hl(cell, col, is_null, is_empty, is_truncated, fk_map)
  if is_null then
    return "QaeroValueNull"
  end
  if is_empty then
    return "QaeroValueEmptyString"
  end
  if is_truncated then
    return "QaeroValueTruncated"
  end
  if fk_map and col and col.name and fk_map[col.name:lower()] then
    return "QaeroValueForeignKey"
  end
  local kind = (cell and cell.kind) or (col and col.kind) or "other"
  if kind == "integer" or kind == "float" or kind == "decimal" then
    return "QaeroValueNumber"
  elseif kind == "boolean" then
    local value = tostring(cell and cell.text or ""):lower()
    return (value == "false" or value == "f" or value == "0") and "QaeroValueBooleanFalse" or "QaeroValueBoolean"
  elseif kind == "date" or kind == "timestamp" or kind == "time" then
    return "QaeroValueDate"
  elseif kind == "json" then
    return "QaeroValueJSON"
  elseif kind == "binary" then
    return "QaeroValueBinary"
  elseif kind == "string" or kind == "uuid" then
    return "QaeroValueString"
  end
  return nil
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

---Resolve visible column ordering given optional user `col_prefs = { order?, hidden?, widths?, frozen? }`.
---@param columns table[]
---@param col_prefs table|nil
---@return integer[] visible_orig_indices
function M.resolve_visible_columns(columns, col_prefs)
  local ncols = #(columns or {})
  if ncols == 0 then
    return {}
  end
  local hidden = (col_prefs and col_prefs.hidden) or {}
  local order = col_prefs and col_prefs.order
  local vis = {}
  local seen = {}

  if type(order) == "table" and #order > 0 then
    for _, idx in ipairs(order) do
      if type(idx) == "number" and idx >= 1 and idx <= ncols and not seen[idx] then
        seen[idx] = true
        if not hidden[idx] then
          vis[#vis + 1] = idx
        end
      end
    end
  end
  for i = 1, ncols do
    if not seen[i] and not hidden[i] then
      vis[#vis + 1] = i
    end
  end
  -- Never allow hiding every single column (keep col 1 as safety fallback)
  if #vis == 0 then
    vis[1] = 1
  end
  return vis
end

---Render structured columns and rows into minimalist borderless lines.
---When `opts.lazy_highlights = true`, skips building O(rows*cols) body highlight tables upfront
---and instead populates compact metadata so `compute_line_highlights` highlights ONLY visible viewport lines!
---@param columns table[]
---@param rows table[]
---@param opts table|nil
---@return table RenderedTable
function M.render_table(columns, rows, opts)
  opts = opts or {}
  local max_w = opts.max_cell_width or 48
  local show_types = opts.show_types == true
  local show_rownums = opts.show_row_numbers ~= false
  local null_display = opts.null_display or "NULL"
  local sort_col = opts.sort_col -- original 1-based column index
  local sort_asc = opts.sort_asc ~= false
  local col_prefs = opts.col_prefs or nil
  local lazy_hl = opts.lazy_highlights == true
  local fk_map = opts.fk_map or nil
  local pk_map = opts.pk_map or {}
  local filtered_columns = opts.filtered_columns or {}
  local semantic = opts.semantic_highlighting ~= false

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
      vis_cols = {},
      widths = {},
      rownum_w = 0,
      show_row_numbers = show_rownums,
      frozen_count = 0,
      sep = " ",
      frozen_sep = icons.is_ascii() and "||" or "┃",
      fk_map = fk_map,
      semantic = semantic,
    }
  end

  local vis_cols = M.resolve_visible_columns(columns, col_prefs)
  local vcount = #vis_cols
  local nrows = #rows
  local rownum_w = show_rownums and math.max(2, #tostring(math.max(1, nrows))) or 0
  local frozen_count = math.max(0, math.min(vcount - 1, (col_prefs and col_prefs.frozen) or 0))
  local custom_widths = (col_prefs and col_prefs.widths) or {}

  local sep = " "
  local frozen_sep = icons.is_ascii() and "||" or "┃"
  local hrule = icons.is_ascii() and "-" or "─"
  local sort_up = icons.get("sort_asc")
  local sort_dn = icons.get("sort_desc")

  local widths = {}
  local header_labels = {}
  local header_types = {}
  local header_badges = {}
  local col_kinds = {}

  for vc = 1, vcount do
    local orig_c = vis_cols[vc]
    local col = columns[orig_c]
    local name = ui_comp.sanitize_line(col.name or ("col_" .. orig_c))
    local eff_kind = col.kind
    if not eff_kind or eff_kind == "other" then
      for r = 1, math.min(nrows, 20) do
        local cell = rows[r] and rows[r][orig_c]
        if cell and not cell.is_null and cell.kind and cell.kind ~= "other" and cell.kind ~= "null" then
          eff_kind = cell.kind
          break
        end
      end
    end
    col_kinds[vc] = eff_kind or "other"
    local badges = {}
    if pk_map[name:lower()] then
      badges[#badges + 1] = { icons.get("pk"), "QaeroGridPrimaryKey" }
    elseif fk_map and fk_map[name:lower()] then
      badges[#badges + 1] = { icons.get("fk"), "QaeroValueForeignKey" }
    end
    if filtered_columns[orig_c] then
      badges[#badges + 1] = { icons.get("filter"), "QaeroGridFiltered" }
    end
    header_badges[vc] = badges
    local sort_mark = ""
    if sort_col == orig_c then
      sort_mark = sort_asc and (" " .. sort_up) or (" " .. sort_dn)
    end
    local label = name .. sort_mark
    for i = #badges, 1, -1 do
      if badges[i][1] ~= "" then label = badges[i][1] .. " " .. label end
    end
    local dtype = tostring(col.data_type or "")
    header_labels[vc] = label
    header_types[vc] = dtype

    if custom_widths[orig_c] then
      widths[vc] = math.max(4, math.min(120, custom_widths[orig_c]))
    else
      local w = display_width(label)
      if show_types and dtype ~= "" then
        w = math.max(w, display_width(dtype))
      end
      widths[vc] = math.min(math.max(w, 2), max_w)
    end
  end

  -- Sample width measurement: measure all rows up to 2,000 rows, or first 1,500 + last 200 on huge sets
  -- so 10,000-row width discovery stays blazing fast while still handling wide values accurately!
  local formatted = {}
  local cell_flags = {} -- compact packed flags per cell: 1=null, 2=empty, 4=trunc
  for r = 1, nrows do
    local row = rows[r]
    local frow = {}
    local flrow = {}
    local measure_w = (nrows <= 2000) or (r <= 1500) or (r > nrows - 200)
    for vc = 1, vcount do
      local orig_c = vis_cols[vc]
      local col_max = custom_widths[orig_c] or max_w
      local disp, is_null, is_empty, is_trunc = M.format_cell_display(row[orig_c], col_max, null_display)
      frow[vc] = disp
      flrow[vc] = (is_null and 1 or 0) + (is_empty and 2 or 0) + (is_trunc and 4 or 0)
      if measure_w and not custom_widths[orig_c] then
        local dw = display_width(disp)
        if dw > widths[vc] then
          widths[vc] = math.min(dw, max_w)
        end
      end
    end
    formatted[r] = frow
    cell_flags[r] = flrow
  end

  local header_lines = {}
  local header_hls = {}
  local col_spans = {}

  -- Header Line 1
  local hparts = {}
  local byte_pos = 0
  if show_rownums then
    local rn = " " .. pad_cell("#", rownum_w, true) .. " "
    hparts[#hparts + 1] = rn
    byte_pos = #rn
    header_hls[#header_hls + 1] = { line = 0, col_start = 0, col_end = byte_pos, hl = "QaeroRowNum" }
  end

  for vc = 1, vcount do
    local orig_c = vis_cols[vc]
    if show_rownums or vc > 1 then
      local div = (frozen_count > 0 and vc == frozen_count + 1) and frozen_sep or sep
      local div_hl = (frozen_count > 0 and vc == frozen_count + 1) and "QaeroGridFrozenSep" or "QaeroBorder"
      hparts[#hparts + 1] = div
      header_hls[#header_hls + 1] = { line = 0, col_start = byte_pos, col_end = byte_pos + #div, hl = div_hl }
      byte_pos = byte_pos + #div
    end

    local label = header_labels[vc]
    if display_width(label) > widths[vc] then
      label = ui_comp.truncate_display(label, widths[vc])
    end
    local padded = " " .. pad_cell(label, widths[vc], false) .. " "
    local start_b = byte_pos
    local end_b = byte_pos + #padded
    col_spans[vc] = {
      col_index = orig_c,
      vis_index = vc,
      name = columns[orig_c].name,
      width = widths[vc],
      byte_start = start_b,
      byte_end = end_b,
      frozen = vc <= frozen_count,
    }
    header_hls[#header_hls + 1] = {
      line = 0,
      col_start = start_b + 1,
      col_end = end_b - 1,
      hl = (sort_col == orig_c) and "QaeroGridHeaderSorted" or "QaeroGridHeader",
    }
    local badge_start = start_b + 1
    for _, badge in ipairs(header_badges[vc]) do
      local glyph, hl = badge[1], badge[2]
      if glyph ~= "" and padded:sub(badge_start - start_b + 1, badge_start - start_b + #glyph) == glyph then
        header_hls[#header_hls + 1] = { line = 0, col_start = badge_start, col_end = badge_start + #glyph, hl = hl }
        badge_start = badge_start + #glyph + 1
      end
    end
    hparts[#hparts + 1] = padded
    byte_pos = end_b
  end
  header_lines[1] = table.concat(hparts)
  table.insert(header_hls, 1, { line = 0, col_start = 0, col_end = #header_lines[1], hl = "QaeroGridHeader" })

  -- Optional Type Row
  if show_types then
    local tparts = {}
    local tpos = 0
    local tlnum = #header_lines
    if show_rownums then
      local rn = " " .. string.rep(" ", rownum_w) .. " "
      tparts[#tparts + 1] = rn
      tpos = #rn
    end
    for vc = 1, vcount do
      if show_rownums or vc > 1 then
        local div = (frozen_count > 0 and vc == frozen_count + 1) and frozen_sep or sep
        local div_hl = (frozen_count > 0 and vc == frozen_count + 1) and "QaeroGridFrozenSep" or "QaeroBorder"
        tparts[#tparts + 1] = div
        header_hls[#header_hls + 1] = { line = tlnum, col_start = tpos, col_end = tpos + #div, hl = div_hl }
        tpos = tpos + #div
      end
      local dtype = header_types[vc]
      if display_width(dtype) > widths[vc] then
        dtype = ui_comp.truncate_display(dtype, widths[vc])
      end
      local padded = " " .. pad_cell(dtype, widths[vc], false) .. " "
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

  -- Divider Rule
  local rule_line = string.rep(hrule, display_width(header_lines[1]))
  local rule_lnum = #header_lines
  header_lines[#header_lines + 1] = rule_line
  header_hls[#header_hls + 1] = { line = rule_lnum, col_start = 0, col_end = #rule_line, hl = "QaeroBorder" }

  -- Body lines
  local body_lines = {}
  local body_hls = {}
  local row_byte_widths = {}
  local rparts = {} -- reuse scratch array across rows to cut GC pressure dramatically!
  for r = 1, nrows do
    local nparts = 0
    local rpos = 0
    local rlnum = r - 1
    local non_ascii_widths

    if show_rownums then
      local num_str = " " .. pad_cell(tostring(r), rownum_w, true) .. " "
      nparts = nparts + 1
      rparts[nparts] = num_str
      rpos = #num_str
      if not lazy_hl then
        body_hls[#body_hls + 1] = { line = rlnum, col_start = 0, col_end = rpos, hl = "QaeroRowNum" }
      end
    end

    local raw_row = rows[r]
    local frow = formatted[r]
    local flrow = cell_flags[r]

    for vc = 1, vcount do
      local orig_c = vis_cols[vc]
      if show_rownums or vc > 1 then
        local div = (frozen_count > 0 and vc == frozen_count + 1) and frozen_sep or sep
        nparts = nparts + 1
        rparts[nparts] = div
        if not lazy_hl then
          local div_hl = (frozen_count > 0 and vc == frozen_count + 1) and "QaeroGridFrozenSep" or "QaeroBorder"
          body_hls[#body_hls + 1] = { line = rlnum, col_start = rpos, col_end = rpos + #div, hl = div_hl }
        end
        rpos = rpos + #div
      end

      local cell = raw_row[orig_c]
      local flags = flrow[vc]
      local is_null = (flags % 2) == 1
      local is_empty = (math.floor(flags / 2) % 2) == 1
      local is_trunc = (math.floor(flags / 4) % 2) == 1
      local kind = (cell and cell.kind) or col_kinds[vc]
      local right_align = (not is_null) and (not is_empty) and is_right_aligned(kind)
      local disp = frow[vc]
      if display_width(disp) > widths[vc] then
        disp = ui_comp.truncate_display(disp, widths[vc])
        if not is_trunc and not is_null and not is_empty then
          is_trunc = true
          flrow[vc] = flags + 4
        end
      end
      local padded = " " .. pad_cell(disp, widths[vc], right_align) .. " "
      if #padded ~= widths[vc] + 2 then
        non_ascii_widths = non_ascii_widths or {}
        non_ascii_widths[vc] = #padded
      end

      if not lazy_hl and semantic then
        local hl = M.classify_cell_hl(cell, columns[orig_c], is_null, is_empty, is_trunc, fk_map)
        if hl then
          body_hls[#body_hls + 1] = {
            line = rlnum,
            col_start = rpos + 1,
            col_end = rpos + #padded - 1,
            hl = hl,
          }
        end
      end

      nparts = nparts + 1
      rparts[nparts] = padded
      rpos = rpos + #padded
    end

    local line = table.concat(rparts, "", 1, nparts)
    body_lines[r] = line
    if non_ascii_widths then row_byte_widths[line] = non_ascii_widths end
  end

  local header_count = #header_lines
  local lines = nil
  local highlights = nil
  if not lazy_hl then
    lines = {}
    highlights = {}
    for _, l in ipairs(header_lines) do
      lines[#lines + 1] = l
    end
    for _, h in ipairs(header_hls) do
      highlights[#highlights + 1] = h
    end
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
  elseif opts.body_only then
    -- Sticky-header mode only uses header_lines + body_lines; skip duplicating 10k strings!
    lines = body_lines
    highlights = {}
  else
    lines = {}
    for _, l in ipairs(header_lines) do
      lines[#lines + 1] = l
    end
    for _, l in ipairs(body_lines) do
      lines[#lines + 1] = l
    end
    highlights = {}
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
    vis_cols = vis_cols,
    columns = columns,
    widths = widths,
    row_byte_widths = row_byte_widths,
    cell_flags = cell_flags,
    rownum_w = rownum_w,
    show_row_numbers = show_rownums,
    frozen_count = frozen_count,
    sep = sep,
    frozen_sep = frozen_sep,
    fk_map = fk_map,
    semantic = semantic,
  }
end

---Find exact byte spans of each visible cell on a rendered data row string (Unicode-safe!).
---@param rendered table
---@param line_str string
---@return table[] spans { vis_index, orig_index, byte_start, byte_end, div_start, div_end, frozen_div }
function M.row_cell_spans(rendered, line_str)
  local spans = {}
  local vcount = #(rendered.vis_cols or {})
  if vcount == 0 or not line_str or line_str == "" then
    return spans
  end
  local sep = rendered.sep or "│"
  local fsep = rendered.frozen_sep or "┃"
  local fcnt = rendered.frozen_count or 0
  local show_rn = rendered.show_row_numbers ~= false

  local byte_widths = rendered.row_byte_widths and rendered.row_byte_widths[line_str]
  local pos = 0
  if show_rn then
    pos = rendered.rownum_w + 2
    spans.rownum_end = pos
  end

  for vc = 1, vcount do
    local div_start, div_end, is_fdiv
    if show_rn or vc > 1 then
      is_fdiv = fcnt > 0 and vc == fcnt + 1
      div_start = pos
      pos = pos + #(is_fdiv and fsep or sep)
      div_end = pos
    end
    local cell_start = pos
    pos = pos + ((byte_widths and byte_widths[vc]) or rendered.widths[vc] + 2)
    spans[vc] = {
      vis_index = vc,
      orig_index = rendered.vis_cols[vc],
      byte_start = cell_start,
      byte_end = pos,
      div_start = div_start,
      div_end = div_end,
      frozen_div = is_fdiv,
    }
  end
  return spans
end

---Compute semantic highlights for ONE visible data row (called by viewport decoration provider).
---O(ncols) per visible line — zero work for off-screen rows!
---@param rendered table
---@param rows table[]
---@param row_idx integer 1-based row index
---@param line_str string
---@param opts table|nil { cursor_row?: integer, cursor_vis_col?: integer, selection?: table, alternating?: boolean, hl_cursor_cell?: boolean }
---@return table[] list of { col_start, col_end, hl, priority? }
function M.compute_line_highlights(rendered, rows, row_idx, line_str, opts)
  opts = opts or {}
  local out = {}
  local row = rows and rows[row_idx]
  if not rendered or not row or not line_str or line_str == "" then
    return out
  end

  local spans = M.row_cell_spans(rendered, line_str)
  if spans.rownum_end and spans.rownum_end > 0 then
    out[#out + 1] = { col_start = 0, col_end = spans.rownum_end, hl = "QaeroRowNum", priority = 110 }
  end

  local flags_row = rendered.cell_flags and rendered.cell_flags[row_idx]
  local cols = rendered.columns or {}
  local sel = opts.selection
  local is_cursor_row = (opts.cursor_row == row_idx)

  for vc = 1, #spans do
    local sp = spans[vc]
    if sp.div_start then
      out[#out + 1] = {
        col_start = sp.div_start,
        col_end = sp.div_end,
        hl = sp.frozen_div and "QaeroGridFrozenSep" or "QaeroBorder",
        priority = 110,
      }
    end

    if rendered.semantic then
      local orig_c = sp.orig_index
      local cell = row[orig_c]
      local flags = flags_row and flags_row[vc] or 0
      local is_null = (flags % 2) == 1
      local is_empty = (math.floor(flags / 2) % 2) == 1
      local is_trunc = (math.floor(flags / 4) % 2) == 1
      local hl = M.classify_cell_hl(cell, cols[orig_c], is_null, is_empty, is_trunc, rendered.fk_map)
      if hl and sp.byte_end > sp.byte_start + 1 then
        out[#out + 1] = {
          col_start = sp.byte_start + 1,
          col_end = math.max(sp.byte_start + 1, sp.byte_end - 1),
          hl = hl,
          priority = 120,
        }
      end
    end

    -- Active selection highlight
    if sel then
      local in_sel = false
      if sel.mode == "row" then
        in_sel = (row_idx >= sel.r1 and row_idx <= sel.r2)
      elseif sel.mode == "col" then
        in_sel = (vc >= sel.c1 and vc <= sel.c2)
      elseif sel.mode == "cell" or sel.mode == "rect" then
        in_sel = (row_idx >= sel.r1 and row_idx <= sel.r2 and vc >= sel.c1 and vc <= sel.c2)
      end
      if in_sel then
        out[#out + 1] = {
          col_start = sp.byte_start,
          col_end = sp.byte_end,
          hl = "QaeroGridSelection",
          priority = 140,
        }
      end
    end

    -- Active cursor cell highlight (distinct from cursor row!)
    if opts.hl_cursor_cell ~= false and is_cursor_row and opts.cursor_vis_col == vc then
      out[#out + 1] = {
        col_start = sp.byte_start,
        col_end = sp.byte_end,
        hl = "QaeroGridCursorCell",
        priority = 150,
      }
    end
  end

  return out
end

---Determine which 1-based `(row_index, orig_col_index, vis_col_index)` corresponds to a cursor position.
---@param rendered table
---@param line_str string
---@param cursor_line integer 1-based line in buffer
---@param cursor_col integer 0-based byte offset on cursor_line
---@param header_offset integer
---@param total_rows integer
---@param is_body_only boolean|nil
---@return integer|nil row_idx, integer|nil orig_col_idx, integer|nil vis_col_idx
function M.cell_at_cursor(rendered, line_str, cursor_line, cursor_col, header_offset, total_rows, is_body_only)
  if not rendered or total_rows <= 0 then
    return nil, nil, nil
  end
  local first_row_line = is_body_only and (header_offset + 1) or (header_offset + rendered.data_start_line)
  local row_idx = cursor_line - first_row_line + 1
  if row_idx < 1 or row_idx > total_rows then
    return nil, nil, nil
  end

  local spans = M.row_cell_spans(rendered, line_str)
  if #spans == 0 then
    return row_idx, rendered.vis_cols and rendered.vis_cols[1] or 1, 1
  end

  for vc = 1, #spans do
    local sp = spans[vc]
    if cursor_col < sp.byte_end then
      return row_idx, sp.orig_index, vc
    end
  end
  local last = spans[#spans]
  return row_idx, last.orig_index, #spans
end

---Return the 0-based byte offset to jump the cursor cleanly onto visible column `vis_col` of `line_str`.
---@param rendered table
---@param line_str string
---@param vis_col integer
---@return integer|nil
function M.col_cursor_byte(rendered, line_str, vis_col)
  local spans = M.row_cell_spans(rendered, line_str)
  local sp = spans[vis_col]
  if not sp then
    return nil
  end
  return math.min(math.max(0, #line_str - 1), sp.byte_start + 1)
end

local function csv_escape(s)
  if s:find('[,"\r\n]') then
    return '"' .. s:gsub('"', '""') .. '"'
  end
  return s
end

local function md_escape(s)
  return s:gsub("|", "\\|"):gsub("\r\n", " "):gsub("[\r\n]", " ")
end

local function json_escape_str(s)
  return vim.json.encode(s)
end

---Serialize an exact subset of rows & columns into TSV / CSV / JSON / Markdown / Headers.
---Always uses underlying lossless `cell.text` / `cell.is_null`, NEVER truncated display strings!
---@param columns table[]
---@param rows table[]
---@param orig_col_indices integer[]
---@param row_indices integer[]
---@param fmt "tsv"|"csv"|"json"|"markdown"|"headers"
---@return string
function M.serialize_selection(columns, rows, orig_col_indices, row_indices, fmt)
  local headers = {}
  for _, ci in ipairs(orig_col_indices) do
    headers[#headers + 1] = tostring((columns[ci] and columns[ci].name) or ("col_" .. ci))
  end

  if fmt == "headers" then
    return table.concat(headers, ", ")
  end

  if fmt == "json" then
    local recs = {}
    for _, ri in ipairs(row_indices) do
      local row = rows[ri]
      if row then
        local fields = {}
        for _, ci in ipairs(orig_col_indices) do
          local col = columns[ci]
          local cell = row[ci]
          local k = json_escape_str(tostring((col and col.name) or ("col_" .. ci)))
          local v
          if not cell or cell.is_null then
            v = "null"
          elseif cell.kind == "boolean" then
            local low = tostring(cell.text or ""):lower()
            v = (low == "true" or low == "t" or low == "1") and "true" or "false"
          elseif cell.kind == "integer" or cell.kind == "float" or cell.kind == "decimal" then
            local raw = tostring(cell.text or "")
            -- Preserve exact JSON numeric literal when valid JSON number; quote NaN/Infinity or huge precision if needed
            if raw:match("^%-?%d+%.?%d*$") and #raw <= 15 then
              v = raw
            else
              v = json_escape_str(raw)
            end
          elseif cell.kind == "json" then
            local ok_j = pcall(vim.json.decode, tostring(cell.text or ""))
            v = ok_j and tostring(cell.text) or json_escape_str(tostring(cell.text or ""))
          else
            v = json_escape_str(tostring(cell.text or ""))
          end
          fields[#fields + 1] = "    " .. k .. ": " .. v
        end
        recs[#recs + 1] = "  {\n" .. table.concat(fields, ",\n") .. "\n  }"
      end
    end
    return "[\n" .. table.concat(recs, ",\n") .. "\n]"
  end

  if fmt == "markdown" then
    local out = {}
    local hcells = {}
    local seps = {}
    for _, h in ipairs(headers) do
      hcells[#hcells + 1] = md_escape(h)
      seps[#seps + 1] = "---"
    end
    out[#out + 1] = "| " .. table.concat(hcells, " | ") .. " |"
    out[#out + 1] = "| " .. table.concat(seps, " | ") .. " |"
    for _, ri in ipairs(row_indices) do
      local row = rows[ri]
      if row then
        local vals = {}
        for _, ci in ipairs(orig_col_indices) do
          local cell = row[ci]
          local txt = (not cell or cell.is_null) and "NULL" or tostring(cell.text or "")
          vals[#vals + 1] = md_escape(txt)
        end
        out[#out + 1] = "| " .. table.concat(vals, " | ") .. " |"
      end
    end
    return table.concat(out, "\n")
  end

  local out = {}
  if fmt == "csv" then
    local hcells = {}
    for _, h in ipairs(headers) do
      hcells[#hcells + 1] = csv_escape(h)
    end
    out[#out + 1] = table.concat(hcells, ",")
    for _, ri in ipairs(row_indices) do
      local row = rows[ri]
      if row then
        local vals = {}
        for _, ci in ipairs(orig_col_indices) do
          local cell = row[ci]
          local txt = (not cell or cell.is_null) and "" or tostring(cell.text or "")
          vals[#vals + 1] = csv_escape(txt)
        end
        out[#out + 1] = table.concat(vals, ",")
      end
    end
    return table.concat(out, "\n")
  end

  -- Default TSV
  for _, ri in ipairs(row_indices) do
    local row = rows[ri]
    if row then
      local vals = {}
      for _, ci in ipairs(orig_col_indices) do
        local cell = row[ci]
        vals[#vals + 1] = (not cell or cell.is_null) and "NULL" or tostring(cell.text or "")
      end
      out[#out + 1] = table.concat(vals, "\t")
    end
  end
  return table.concat(out, "\n")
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
