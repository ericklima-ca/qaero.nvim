-- Live Vertical Record Inspector Drawer (right-side split inside Floating Studio Results).
-- Automatically mirrors the selected row as you navigate up/down through wide tables or JSONB values.

local icons = require("qaero.ui.icons")
local layout = require("qaero.ui.layout")

local M = {}

local ns = vim.api.nvim_create_namespace("qaero_record_drawer")

local state = {
  buf = nil,
  line_values = {}, -- 1-based line -> { col_name, text, is_null }
}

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
  pcall(vim.api.nvim_buf_set_name, buf, "qaero://record-drawer")

  layout.bind_studio_nav(buf, { is_editor = false })
  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
  end
  map("yy", function()
    local line = vim.api.nvim_win_get_cursor(0)[1]
    local item = state.line_values[line]
    if not item then
      return
    end
    local val = item.is_null and "NULL" or tostring(item.text or "")
    vim.fn.setreg('"', val)
    pcall(vim.fn.setreg, "+", val)
    vim.notify(string.format("Qaero: Copied %s (%d bytes)", item.col_name or "field", #val), vim.log.levels.INFO)
  end, "Copy exact field value")
  map("q", function()
    M.set_visible(false)
  end, "Close Record Drawer")
  map("v", function()
    M.set_visible(false)
  end, "Toggle Record Drawer")

  state.buf = buf
  layout.set_buf("drawer", buf)
  return buf
end

---Show or hide the live Record Inspector Drawer in the Floating Studio.
---@param visible boolean
function M.set_visible(visible)
  ensure_buf()
  layout.set_drawer_visible(visible)
end

---Toggle Record Inspector Drawer visibility.
function M.toggle()
  local st = layout.get_state()
  M.set_visible(not st.drawer_visible)
end

local function pretty_json_lines(raw)
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok then
    return vim.split(raw, "\n", { plain = true })
  end
  -- Format cleanly via vim.inspect or indented JSON
  local formatted = vim.inspect(decoded)
  return vim.split(formatted, "\n", { plain = true })
end

---Render a selected table row vertically into the Record Inspector Drawer buffer.
---@param columns table[]|nil
---@param row table[]|nil
---@param row_idx integer|nil
function M.update(columns, row, row_idx)
  local buf = ensure_buf()
  local lines = {}
  local hls = {}
  local line_values = {}

  local function push(text, hl, val_item)
    local lnum = #lines
    lines[#lines + 1] = text
    if val_item then
      line_values[#lines] = val_item
    end
    if hl then
      hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #text, hl = hl }
    end
  end

  if not columns or #columns == 0 or not row then
    push("  Move cursor onto a data row", "Comment")
    push("  to inspect full values here.", "Comment")
    layout.set_chrome("drawer", " " .. icons.get("drawer") .. " Record ", " yy Copy · v Close ")
  else
    layout.set_chrome(
      "drawer",
      string.format(" %s Row #%d (%d cols) ", icons.get("drawer"), row_idx or 1, #columns),
      " yy Copy field · v Close "
    )

    for c, col in ipairs(columns) do
      local cell = row[c]
      local is_null = (not cell) or cell.is_null == true
      local raw_text = is_null and "NULL" or tostring(cell.text or "")
      local item = { col_name = col.name, text = raw_text, is_null = is_null }
      local glyph = icons.for_kind(col.kind)

      local hdr = string.format(" %s %s (%s)", glyph, col.name or ("col_" .. c), col.data_type or "?")
      push(hdr, "QaeroColumnHeader", item)

      if is_null then
        push("   NULL", "QaeroNull", item)
      elseif cell.kind == "json" and #raw_text > 0 then
        for _, jl in ipairs(pretty_json_lines(raw_text)) do
          push("   " .. jl, "QaeroString", item)
        end
      else
        local val_hl = nil
        if cell.kind == "integer" or cell.kind == "float" or cell.kind == "decimal" then
          val_hl = "QaeroNumber"
        elseif cell.kind == "boolean" then
          val_hl = "QaeroBoolean"
        end
        for _, vl in ipairs(vim.split(raw_text, "\n", { plain = true })) do
          push("   " .. vl, val_hl, item)
        end
      end
      push("", nil, nil)
    end
  end

  state.line_values = line_values
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(hls) do
    pcall(vim.api.nvim_buf_add_highlight, buf, ns, h.hl, h.line, h.col_start, h.col_end)
  end
end

return M
