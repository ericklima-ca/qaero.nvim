-- Shared lightweight UI primitives for qaero.nvim.
-- Standardizes display-width calculations, CRLF-safe buffer text, empty/loading/error states,
-- responsive shortcut hints, confirmation dialogs, and modal popups across all views.

local icons = require("qaero.ui.icons")
local theme = require("qaero.ui.theme")
local security = require("qaero.security")

local M = {}

local ns_dialog = vim.api.nvim_create_namespace("qaero_components_dialog")

---Sanitize any string into a single line (safe for nvim_buf_set_lines on Windows/macOS/Linux).
---@param s any
---@return string
function M.sanitize_line(s)
  local out = tostring(s or ""):gsub("\r\n", " "):gsub("[\r\n]", " ")
  return out
end

---Split/sanitize a list of lines so no element ever contains embedded CR/LF characters.
---@param lines string[]
---@return string[]
function M.sanitize_lines(lines)
  local out = {}
  for _, l in ipairs(lines or {}) do
    local s = tostring(l or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    if s:find("\n", 1, true) then
      for _, seg in ipairs(vim.split(s, "\n", { plain = true })) do
        out[#out + 1] = seg
      end
    else
      out[#out + 1] = s
    end
  end
  return out
end

---Fast-path display width calculation: pure ASCII strings avoid vim.fn bridge overhead (~10x faster).
---@param str string
---@return integer
function M.display_width(str)
  if not str or str == "" then
    return 0
  end
  if not str:find("[%c\128-\255]") then
    return #str
  end
  return vim.fn.strdisplaywidth(str)
end

---Truncate a string to fit within `max_w` terminal display cells, respecting multibyte & emoji widths.
---@param str string
---@param max_w integer
---@param suffix string|nil
---@return string, boolean
function M.truncate_display(str, max_w, suffix)
  str = tostring(str or "")
  if max_w <= 0 then
    return "", #str > 0
  end
  if M.display_width(str) <= max_w then
    return str, false
  end
  local ell = suffix or (icons.is_ascii() and ".." or "…")
  local ell_w = M.display_width(ell)
  if max_w <= ell_w then
    return vim.fn.strcharpart(str, 0, max_w), true
  end
  local target_w = max_w - ell_w
  -- Fast path for pure ASCII
  if not str:find("[%c\128-\255]") then
    return str:sub(1, target_w) .. ell, true
  end
  -- Binary search character count for multibyte/emoji/CJK strings
  local nchars = vim.fn.strchars(str)
  local lo, hi, best = 0, nchars, 0
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local cand = vim.fn.strcharpart(str, 0, mid)
    if M.display_width(cand) <= target_w then
      best = mid
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  return vim.fn.strcharpart(str, 0, best) .. ell, true
end

---Pad string to exact terminal display width (`"left"` | `"right"` | `"center"`).
---@param str string
---@param width integer
---@param align "left"|"right"|"center"|nil
---@return string
function M.pad_display(str, width, align)
  local w = M.display_width(str)
  if w >= width then
    return str
  end
  local diff = width - w
  if align == "right" then
    return string.rep(" ", diff) .. str
  elseif align == "center" then
    local left = math.floor(diff / 2)
    return string.rep(" ", left) .. str .. string.rep(" ", diff - left)
  end
  return str .. string.rep(" ", diff)
end

---Place right-aligned virtual text safely without ever overwriting underlying buffer text.
---Uses `right_align` when the line + virtual text fit inside `win_width` with at least `min_gap`
---blank cells; otherwise falls back gracefully to `eol` (appended after the line).
---@param buf integer
---@param ns integer
---@param line integer 0-based line number
---@param line_text string actual line text on `line`
---@param vt_text string|table virtual text or highlighted chunks
---@param hl string highlight group
---@param win_width integer available inner window width
---@param min_gap integer|nil minimum gap between line text and right_align text (default 2)
function M.set_right_virt_text(buf, ns, line, line_text, vt_text, hl, win_width, min_gap)
  local chunks = type(vt_text) == "table" and vt_text or { { vt_text or "", hl } }
  local parts = {}
  for _, chunk in ipairs(chunks) do parts[#parts + 1] = chunk[1] end
  local text = table.concat(parts)
  if text == "" then return end
  min_gap = min_gap or 2
  local line_w = M.display_width(line_text or "")
  local vt_w = M.display_width(text)
  if (win_width or 0) > 0 and (line_w + min_gap + vt_w <= win_width) then
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, line, 0, {
      virt_text = chunks,
      virt_text_pos = "right_align",
    })
  else
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, line, 0, {
      virt_text = vim.list_extend({ { "  " } }, chunks),
      virt_text_pos = "eol",
    })
  end
end

---Format a list of `{ key, label }` shortcut hints into a single footer string fitting `max_w`.
---@param hints table[] list of strings or { key: string, label: string }
---@param max_w integer|nil
---@param sep string|nil
---@return string
function M.format_key_hints(hints, max_w, sep)
  max_w = max_w or 100
  sep = sep or (icons.is_ascii() and " | " or " · ")
  local sep_w = M.display_width(sep)
  local out = {}
  local cur_w = 2 -- leading & trailing padding spaces

  for _, h in ipairs(hints or {}) do
    local item
    if type(h) == "table" then
      item = (h.key and h.key ~= "") and (h.key .. " " .. (h.label or "")) or (h.label or "")
    else
      item = tostring(h)
    end
    if item ~= "" then
      local w = M.display_width(item)
      local add = (#out > 0) and (sep_w + w) or w
      if cur_w + add <= max_w or #out == 0 then
        out[#out + 1] = item
        cur_w = cur_w + add
      end
    end
  end
  return " " .. table.concat(out, sep) .. " "
end

---Build standardized EmptyState lines, highlights, and optional actionable buttons.
---@param opts table { title: string, message?: string, actions?: table[], indent?: string }
---@return string[], table[], table[] lines, highlights, button_line_map
function M.render_empty_state(opts)
  opts = opts or {}
  local pad = opts.indent or "  "
  local lines = {}
  local hls = {}
  local actions_map = {}

  local function push(txt, hl)
    local lnum = #lines
    lines[#lines + 1] = txt
    if hl then
      hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #txt, hl = hl }
    end
    return lnum
  end

  push("")
  push(pad .. M.sanitize_line(opts.title or "Nothing to display."), "QaeroEmptyTitle")
  if opts.message and opts.message ~= "" then
    for _, seg in ipairs(M.sanitize_lines({ opts.message })) do
      push(pad .. seg, "QaeroEmptyHint")
    end
  end
  if opts.actions and #opts.actions > 0 then
    push("")
    local parts = {}
    local col_pos = #pad
    local lnum = #lines
    local line_btns = {}
    for _, act in ipairs(opts.actions) do
      local key_part = (act.key and act.key ~= "") and (act.key .. " ") or ""
      local label = string.format("[%s%s]", key_part, act.label or "Action")
      local start_c = col_pos
      local end_c = col_pos + #label
      parts[#parts + 1] = label
      hls[#hls + 1] = { line = lnum, col_start = start_c, col_end = end_c, hl = act.hl or "QaeroButton" }
      line_btns[#line_btns + 1] = {
        col_start = start_c,
        col_end = end_c,
        key = act.key,
        label = act.label,
        action = act.action,
      }
      col_pos = end_c + 2
    end
    lines[#lines + 1] = pad .. table.concat(parts, "  ")
    actions_map[#lines] = line_btns
  end
  return lines, hls, actions_map
end

---Build standardized lightweight Loading / Progress state lines & highlights.
---@param opts table { label: string, detail?: string, cancel_hint?: string, frame_idx?: integer, indent?: string }
---@return string[], table[]
function M.render_loading_state(opts)
  opts = opts or {}
  local pad = opts.indent or "  "
  local frames = icons.spinner_frames()
  local idx = opts.frame_idx or ((math.floor(vim.uv.hrtime() / 1e8) % #frames) + 1)
  local spin = frames[((idx - 1) % #frames) + 1]

  local lines = {}
  local hls = {}
  local function push(txt, hl)
    local lnum = #lines
    lines[#lines + 1] = txt
    if hl then
      hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #txt, hl = hl }
    end
  end

  push("")
  push(string.format("%s%s %s", pad, spin, M.sanitize_line(opts.label or "Working...")), "QaeroProgress")
  if opts.detail and opts.detail ~= "" then
    push(pad .. "  " .. M.sanitize_line(opts.detail), "QaeroHint")
  end
  if opts.cancel_hint and opts.cancel_hint ~= "" then
    push("")
    push(pad .. M.sanitize_line(opts.cancel_hint), "QaeroMuted")
  end
  return lines, hls
end

---Build standardized ErrorState lines & highlights (with what failed, context, hint, and details cue).
---@param opts table { title?: string, message: string, context?: string, detail?: string, hint?: string, location?: string, code?: string, action_hint?: string, indent?: string }
---@return string[], table[]
function M.render_error_state(opts)
  opts = opts or {}
  local pad = opts.indent or "  "
  local lines = {}
  local hls = {}
  local function push(txt, hl)
    for _, seg in ipairs(M.sanitize_lines({ txt })) do
      local lnum = #lines
      lines[#lines + 1] = seg
      if hl then
        hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #seg, hl = hl }
      end
    end
  end

  local title = opts.title or "Operation failed"
  local code_part = (opts.code and opts.code ~= "") and (" [" .. opts.code .. "]") or ""
  push("")
  local marker = icons.get("err")
  local title_row = #lines
  push(string.format("%s%s %s%s", pad, marker, title, code_part), "QaeroEmptyTitle")
  if marker ~= "" then
    hls[#hls + 1] = { line = title_row, col_start = #pad, col_end = #pad + #marker, hl = "QaeroStatusError" }
  end

  if opts.message and opts.message ~= "" then
    push(pad .. "  " .. security.redact(opts.message), "QaeroNormal")
  end
  if opts.context and opts.context ~= "" then
    push(pad .. "  Context:  " .. security.redact(opts.context), "QaeroHint")
  end
  if opts.detail and opts.detail ~= "" then
    push(pad .. "  Detail:   " .. security.redact(opts.detail), "QaeroHint")
  end
  if opts.hint and opts.hint ~= "" then
    push(pad .. "  Hint:     " .. security.redact(opts.hint), "QaeroStatusWarning")
  end
  if opts.location and opts.location ~= "" then
    push(pad .. "  Location: " .. opts.location, "QaeroAccent")
  end
  if opts.action_hint and opts.action_hint ~= "" then
    push("")
    push(pad .. opts.action_hint, "QaeroHint")
  end
  return lines, hls
end

---Open a standardized read-only floating modal (with consistent borders, theme winhighlight, and focus return).
---@param opts table { title: string, lines: string[], highlights?: table[], filetype?: string, footer?: string, width?: integer, height?: integer, wrap?: boolean, zindex?: integer, on_close?: fun() }
---@return integer, integer
function M.open_info_float(opts)
  opts = opts or {}
  local prev_win = vim.api.nvim_get_current_win()
  local safe_lines = M.sanitize_lines(opts.lines or {})
  if #safe_lines == 0 then
    safe_lines = { "" }
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  if opts.filetype and opts.filetype ~= "" then
    vim.bo[buf].filetype = opts.filetype
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, safe_lines)
  vim.bo[buf].modifiable = false

  if opts.highlights and #opts.highlights > 0 then
    for _, h in ipairs(opts.highlights) do
      pcall(vim.api.nvim_buf_add_highlight, buf, ns_dialog, h.hl, h.line, h.col_start, h.col_end)
    end
  end

  local max_w = math.max(36, math.floor(vim.o.columns * 0.80))
  local max_h = math.max(6, math.floor(vim.o.lines * 0.76))
  local title_str = " " .. M.sanitize_line(opts.title or "Qaero") .. " "
  local width = opts.width
  if not width then
    width = math.max(44, M.display_width(title_str) + 4)
    for _, l in ipairs(safe_lines) do
      width = math.max(width, M.display_width(l) + 4)
    end
  end
  width = math.min(max_w, math.max(36, width))
  local height = math.min(max_h, math.max(4, opts.height or #safe_lines))

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = theme.border_style(),
    zindex = opts.zindex or 68,
    title = title_str,
    title_pos = "center",
    footer = opts.footer or " Esc Back · q Close ",
    footer_pos = "center",
  })
  vim.wo[win].wrap = opts.wrap ~= false
  vim.wo[win].winhighlight = theme.winhighlight(true)

  local closed = false
  local function close()
    if closed then
      return
    end
    closed = true
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if prev_win and vim.api.nvim_win_is_valid(prev_win) then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
    if opts.on_close then
      pcall(opts.on_close)
    end
  end

  vim.keymap.set("n", "q", close, { buffer = buf, silent = true, nowait = true, desc = "Close dialog" })
  vim.keymap.set("n", "<Esc>", close, { buffer = buf, silent = true, nowait = true, desc = "Back to previous view" })
  return buf, win
end

---Open a safe, keyboard-first confirmation dialog (defaults to Cancel, never auto-executes on focus).
---@param opts table { title?: string, message: string, detail?: string, confirm_label?: string, cancel_label?: string, danger?: boolean }
---@param cb fun(confirmed: boolean)
function M.confirm(opts, cb)
  opts = opts or {}
  local prev_win = vim.api.nvim_get_current_win()
  local confirm_label = opts.confirm_label or "Confirm"
  local cancel_label = opts.cancel_label or "Cancel"
  local selected = 1 -- 1 = Cancel (safe default), 2 = Confirm

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "qaero-dialog"

  local msg_lines = M.sanitize_lines({ opts.message or "Proceed?" })
  local detail_lines = opts.detail and opts.detail ~= "" and M.sanitize_lines({ opts.detail }) or {}

  local max_w = math.max(40, math.min(72, math.floor(vim.o.columns * 0.75)))
  local width = math.max(44, M.display_width(opts.title or "Confirm") + 8)
  for _, l in ipairs(msg_lines) do
    width = math.max(width, M.display_width(l) + 6)
  end
  for _, l in ipairs(detail_lines) do
    width = math.max(width, M.display_width(l) + 6)
  end
  width = math.min(max_w, width)

  local function build_lines()
    local lines = { "" }
    local hls = {}
    for _, l in ipairs(msg_lines) do
      local lnum = #lines
      lines[#lines + 1] = "  " .. l
      hls[#hls + 1] = {
        line = lnum,
        col_start = 2,
        col_end = 2 + #l,
        hl = opts.danger and "QaeroStatusError" or "QaeroTitle",
      }
    end
    if #detail_lines > 0 then
      lines[#lines + 1] = ""
      for _, l in ipairs(detail_lines) do
        local lnum = #lines
        lines[#lines + 1] = "  " .. l
        hls[#hls + 1] = { line = lnum, col_start = 2, col_end = 2 + #l, hl = "QaeroHint" }
      end
    end
    lines[#lines + 1] = ""
    local btn_lnum = #lines
    local b1 = string.format(" [n] %s ", cancel_label)
    local b2 = string.format(" [y] %s ", confirm_label)
    local btn_line = "  " .. b1 .. "   " .. b2
    lines[#lines + 1] = btn_line
    hls[#hls + 1] = {
      line = btn_lnum,
      col_start = 2,
      col_end = 2 + #b1,
      hl = selected == 1 and "QaeroTabActive" or "QaeroHint",
    }
    local b2_start = 2 + #b1 + 3
    hls[#hls + 1] = {
      line = btn_lnum,
      col_start = b2_start,
      col_end = b2_start + #b2,
      hl = selected == 2 and (opts.danger and "QaeroStatusError" or "QaeroTabActive") or "QaeroButton",
    }
    lines[#lines + 1] = ""
    return lines, hls
  end

  local init_lines = build_lines()
  local height = math.max(5, math.min(math.floor(vim.o.lines * 0.5), #init_lines))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = theme.border_style(),
    zindex = 90,
    title = " " .. M.sanitize_line(opts.title or "Confirm") .. " ",
    title_pos = "center",
    footer = " y Confirm · n Cancel ",
    footer_pos = "center",
  })
  vim.wo[win].wrap = true
  vim.wo[win].winhighlight = theme.winhighlight(true)

  local function render()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local lines, hls = build_lines()
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns_dialog, 0, -1)
    for _, h in ipairs(hls) do
      pcall(vim.api.nvim_buf_add_highlight, buf, ns_dialog, h.hl, h.line, h.col_start, h.col_end)
    end
  end

  local done = false
  local function finish(result)
    if done then
      return
    end
    done = true
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if prev_win and vim.api.nvim_win_is_valid(prev_win) then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
    if cb then
      vim.schedule(function()
        cb(result == true)
      end)
    end
  end

  local map = function(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true })
  end
  map("h", function() selected = 1; render() end)
  map("<Left>", function() selected = 1; render() end)
  map("l", function() selected = 2; render() end)
  map("<Right>", function() selected = 2; render() end)
  map("<Tab>", function() selected = (selected == 1) and 2 or 1; render() end)
  map("<S-Tab>", function() selected = (selected == 1) and 2 or 1; render() end)
  map("y", function() finish(true) end)
  map("Y", function() finish(true) end)
  map("n", function() finish(false) end)
  map("N", function() finish(false) end)
  map("q", function() finish(false) end)
  map("<Esc>", function() finish(false) end)
  map("<CR>", function() finish(selected == 2) end)

  render()
end

---Open a styled, self-contained floating single-line input prompt (guaranteed above Studio, Modals, and external floats).
---Supports `secret = true` for masked password entry (concealed display, no undo history, wiped before close).
---@param opts table { title?: string, prompt?: string, default?: string, secret?: boolean, width?: integer, zindex?: integer }
---@param cb fun(value: string|nil)
---@return integer, integer
function M.input(opts, cb)
  opts = opts or {}
  local prev_win = vim.api.nvim_get_current_win()
  local raw_title = opts.title or opts.prompt or "Input"
  local clean_title = M.sanitize_line(raw_title):gsub(":%s*$", ""):gsub("%s+$", "")
  if clean_title == "" then
    clean_title = "Input"
  end

  local default_val = opts.secret and "" or M.sanitize_line(opts.default or "")
  local width = opts.width or math.max(46, math.min(72, math.floor(vim.o.columns * 0.68)))
  width = math.min(math.max(32, vim.o.columns - 4), math.max(width, M.display_width(clean_title) + 6))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].undofile = false
  vim.bo[buf].filetype = "qaero-input"
  if opts.secret then
    vim.bo[buf].undolevels = -1
  end
  -- Prevent completion plugins (blink.cmp, nvim-cmp, mini.completion) from popping over form/password inputs
  vim.b[buf].completion = false
  vim.b[buf].cmp_enabled = false
  vim.b[buf].mini_completion_disable = true

  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { default_val })

  local footer = opts.secret and " Masked · <CR> Confirm · <Esc> Cancel " or " <CR> Confirm · <Esc> Cancel "
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = 1,
    row = math.max(1, math.floor((vim.o.lines - 3) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = theme.border_style(),
    zindex = opts.zindex or 85,
    title = " " .. M.truncate_display(clean_title, width - 4) .. " ",
    title_pos = "left",
    footer = footer,
    footer_pos = "right",
  })
  vim.wo[win].wrap = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].winhighlight = theme.winhighlight(true)

  local ns_inp = vim.api.nvim_create_namespace("qaero_input_prompt")
  pcall(vim.api.nvim_buf_set_extmark, buf, ns_inp, 0, 0, {
    virt_text = { { " " .. icons.get("chevron_right") .. " ", "QaeroAccent" } },
    virt_text_pos = "inline",
    right_gravity = false,
  })

  if opts.secret then
    vim.wo[win].conceallevel = 2
    vim.wo[win].concealcursor = "nvic"
    local mask_ch = icons.is_ascii() and "*" or "•"
    pcall(vim.fn.matchadd, "Conceal", ".", 10, -1, { conceal = mask_ch })
  end

  local done = false
  local function finish(confirmed)
    if done then
      return
    end
    done = true
    local val = nil
    if confirmed and vim.api.nvim_buf_is_valid(buf) then
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      val = table.concat(lines, ""):gsub("[\r\n]", "")
    end
    -- Always wipe secret text out of buffer memory before closing
    if opts.secret and vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, { "" })
    end
    pcall(vim.cmd, "stopinsert")
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if prev_win and vim.api.nvim_win_is_valid(prev_win) then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
    if cb then
      vim.schedule(function()
        cb(val)
      end)
    end
  end

  local aug = vim.api.nvim_create_augroup("QaeroInput_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = aug,
    pattern = tostring(win),
    once = true,
    callback = function()
      finish(false)
    end,
  })

  for _, mode in ipairs({ "i", "n" }) do
    vim.keymap.set(mode, "<CR>", function() finish(true) end, { buffer = buf, silent = true, nowait = true })
    vim.keymap.set(mode, "<Esc>", function() finish(false) end, { buffer = buf, silent = true, nowait = true })
    vim.keymap.set(mode, "<C-c>", function() finish(false) end, { buffer = buf, silent = true, nowait = true })
  end
  vim.keymap.set("n", "q", function() finish(false) end, { buffer = buf, silent = true, nowait = true })

  pcall(vim.api.nvim_win_set_cursor, win, { 1, #default_val })
  if #vim.api.nvim_list_uis() > 0 then
    pcall(vim.cmd, "startinsert!")
  end
  return buf, win
end

---Consistent, redacted notification helper.
---@param msg string
---@param level integer|nil vim.log.levels.*
function M.notify(msg, level)
  local clean = security.redact(tostring(msg or ""))
  if not vim.startswith(clean, "Qaero") then
    clean = "Qaero: " .. clean
  end
  vim.notify(clean, level or vim.log.levels.INFO)
end

return M
