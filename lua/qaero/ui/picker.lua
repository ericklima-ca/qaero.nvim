-- Unified searchable Picker abstraction for qaero.nvim.
-- Provides a fast, zero-dependency native searchable floating picker, plus optional thin adapters
-- for Snacks.nvim, Telescope.nvim, and fzf-lua controlled by `ui.picker`.
-- Security invariant: passes only sanitized display labels to optional external pickers.

local config = require("qaero.config")
local icons = require("qaero.ui.icons")
local theme = require("qaero.ui.theme")
local ui_comp = require("qaero.ui.components")

local M = {}

local ns_picker = vim.api.nvim_create_namespace("qaero_native_picker")

---Simple subsequence + substring scorer for fast responsive fuzzy matching in pure Lua.
---@param query string
---@param text string
---@return integer|nil score Higher is better; nil means no match
function M.fuzzy_score(query, text)
  if not query or query == "" then
    return 1
  end
  local q = query:lower()
  local t = tostring(text or ""):lower()

  -- Exact prefix match scores highest
  if vim.startswith(t, q) then
    return 1000 - #t
  end
  -- Contiguous substring match
  local sub_pos = t:find(q, 1, true)
  if sub_pos then
    return 600 - sub_pos * 2 - #t
  end
  -- Multi-token AND match (space-separated tokens)
  if q:find(" ", 1, true) then
    local all_ok = true
    local score = 500
    for tok in q:gmatch("%S+") do
      local p = t:find(tok, 1, true)
      if not p then
        all_ok = false
        break
      end
      score = score - p
    end
    if all_ok then
      return score
    end
  end
  -- Ordered character subsequence match
  local qi = 1
  local qlen = #q
  local tlen = #t
  local score = 200
  local streak = 0
  for ti = 1, tlen do
    if t:byte(ti) == q:byte(qi) then
      qi = qi + 1
      streak = streak + 1
      score = score + streak * 4
      if qi > qlen then
        return score - (tlen - qlen)
      end
    else
      streak = 0
    end
  end
  return nil
end

---Resolve which picker backend will actually be used given `ui.picker` and installed plugins.
---@param override string|nil
---@return "native"|"snacks"|"telescope"|"fzf"
function M.resolve_backend(override)
  local pref = override or (config.options.ui and config.options.ui.picker) or "auto"
  if pref == "native" then
    return "native"
  end
  if pref == "snacks" then
    return require("qaero.integrations.snacks").is_available() and "snacks" or "native"
  end
  if pref == "telescope" then
    return require("qaero.integrations.telescope").is_available() and "telescope" or "native"
  end
  if pref == "fzf" then
    return require("qaero.integrations.fzf").is_available() and "fzf" or "native"
  end
  -- "auto"
  if require("qaero.integrations.snacks").is_available() then
    return "snacks"
  end
  if require("qaero.integrations.telescope").is_available() then
    return "telescope"
  end
  if require("qaero.integrations.fzf").is_available() then
    return "fzf"
  end
  return "native"
end

---Native searchable floating picker with live filtering, sections/badges, keyboard & mouse support.
---@param items table[]
---@param opts table { title?: string, prompt?: string, format_item?: fun(item): string, format_meta?: fun(item): string, format_category?: fun(item): string, width?: integer, initial_query?: string }
---@param on_choice fun(item: any|nil)
---@return integer, integer
function M.select_native(items, opts, on_choice)
  opts = opts or {}
  local prev_win = vim.api.nvim_get_current_win()
  local fmt_item = opts.format_item or function(it)
    if type(it) == "table" then
      return tostring(it.label or it.title or it.name or "")
    end
    return tostring(it)
  end
  local fmt_meta = opts.format_meta or function(it)
    if type(it) == "table" then
      return tostring(it.meta or it.keymap or it.desc or "")
    end
    return ""
  end
  local fmt_cat = opts.format_category or function(it)
    if type(it) == "table" then
      return it.category or ""
    end
    return ""
  end
  local rich = opts.rich == true
  local categories, category_index = {}, 0
  if opts.filter_categories then
    local seen = {}
    for _, item in ipairs(items) do
      local name = fmt_cat(item)
      if name ~= "" and not seen[name] then
        seen[name] = true
        categories[#categories + 1] = name
      end
    end
  end

  local width = math.min(vim.o.columns - 4, opts.width or math.max(52, math.min(82, math.floor(vim.o.columns * 0.72))))
  local max_list_h = math.max(4, math.min(20, math.floor(vim.o.lines * 0.58)))
  local list_h = math.max(4, math.min(max_list_h, math.max(#(items or {}), 4)))

  local prompt_buf = vim.api.nvim_create_buf(false, true)
  -- Use an actual prompt so completion engines can distinguish it from an editor buffer.
  vim.bo[prompt_buf].buftype = "prompt"
  vim.bo[prompt_buf].bufhidden = "wipe"
  vim.bo[prompt_buf].swapfile = false
  vim.fn.prompt_setprompt(prompt_buf, "")
  vim.b[prompt_buf].completion = false
  vim.b[prompt_buf].cmp_enabled = false
  vim.b[prompt_buf].mini_completion_disable = true
  vim.bo[prompt_buf].filetype = "qaero-picker-prompt"

  local list_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[list_buf].buftype = "nofile"
  vim.bo[list_buf].bufhidden = "wipe"
  vim.bo[list_buf].swapfile = false
  vim.bo[list_buf].filetype = "qaero-picker-list"
  vim.bo[list_buf].modifiable = false

  local prompt_prefix = " " .. icons.get("search") .. " "
  local query = opts.initial_query or ""
  vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { query })

  local filtered = {}
  local list_rows, row_entries = {}, {}
  local selected_idx = 1
  local closed = false
  local aug

  local total_h = list_h + (rich and 7 or 4)
  local top_row = math.max(1, math.floor((vim.o.lines - total_h) / 2))
  local left_col = math.max(0, math.floor((vim.o.columns - width) / 2))
  local border = theme.border_style()
  local inset = border == "none" and 0 or 1

  local frame_buf, frame_win
  if rich then
    frame_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[frame_buf].bufhidden = "wipe"
    frame_win = vim.api.nvim_open_win(frame_buf, false, {
      relative = "editor", row = top_row, col = left_col, width = width, height = list_h + 5,
      focusable = false, style = "minimal", border = border, zindex = 80,
      title = " " .. ui_comp.sanitize_line(opts.title or "Select") .. " ", title_pos = "left",
      footer = ui_comp.format_key_hints({
        { key = icons.is_ascii() and "Up/Down" or "↑↓", label = "Navigate" },
        { key = "Enter", label = opts.confirm_label or "Select" },
        #categories > 0 and { key = "Ctrl-g", label = "Category" } or "",
        { key = "Esc", label = "Back" },
      }, width - 2), footer_pos = "center",
    })
    vim.wo[frame_win].winhighlight = theme.winhighlight(false)
  end

  local list_win = vim.api.nvim_open_win(list_buf, false, {
    relative = "editor",
    width = width,
    height = list_h,
    row = top_row + (rich and (3 + inset) or 3),
    col = left_col + (rich and inset or 0),
    style = "minimal",
    border = rich and "none" or border,
    zindex = rich and 81 or 80,
    footer = not rich and ui_comp.format_key_hints({
      { key = "<CR>", label = "Select" },
      { key = "Esc", label = "Back" },
    }, width - 2) or nil,
    footer_pos = not rich and "center" or nil,
  })
  vim.wo[list_win].cursorline = true
  vim.wo[list_win].wrap = false
  vim.wo[list_win].winhighlight = theme.winhighlight(false, { cursorline = "QaeroPickerSelected" })

  local prompt_win = vim.api.nvim_open_win(prompt_buf, true, {
    relative = "editor",
    width = width,
    height = 1,
    row = top_row + (rich and inset or 0),
    col = left_col + (rich and inset or 0),
    style = "minimal",
    border = rich and "none" or border,
    zindex = rich and 82 or 81,
    title = not rich and (" " .. ui_comp.sanitize_line(opts.title or opts.prompt or "Select") .. " ") or nil,
    title_pos = not rich and "left" or nil,
  })
  vim.wo[prompt_win].wrap = false
  vim.wo[prompt_win].number = false
  vim.wo[prompt_win].relativenumber = false
  vim.wo[prompt_win].signcolumn = "no"
  vim.wo[prompt_win].winhighlight = theme.winhighlight(true)

  local function close_picker(chosen)
    if closed then
      return
    end
    closed = true
    if aug then pcall(vim.api.nvim_del_augroup_by_id, aug) end
    pcall(vim.cmd, "stopinsert")
    if vim.api.nvim_win_is_valid(prompt_win) then
      pcall(vim.api.nvim_win_close, prompt_win, true)
    end
    if vim.api.nvim_win_is_valid(list_win) then
      pcall(vim.api.nvim_win_close, list_win, true)
    end
    if frame_win and vim.api.nvim_win_is_valid(frame_win) then
      pcall(vim.api.nvim_win_close, frame_win, true)
    end
    if prev_win and vim.api.nvim_win_is_valid(prev_win) then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
    if on_choice then
      vim.schedule(function()
        on_choice(chosen)
      end)
    end
  end

  local function render_frame()
    if not frame_win or not vim.api.nvim_win_is_valid(frame_win) then
      return
    end
    local item = filtered[selected_idx] and filtered[selected_idx].item
    local count = string.format("%d %s", #filtered, opts.count_label or "matches")
    local heading, label_marks = " ", {}
    local available = math.max(1, width - #count - 4)
    if #categories > 0 then
      for i = 0, #categories do
        local idx = (category_index + i) % (#categories + 1)
        local label = " " .. (categories[idx] or "All") .. " "
        if ui_comp.display_width(heading .. label) <= available then
          label_marks[#label_marks + 1] = { #heading, #heading + #label, i == 0 and "QaeroTabActive" or "QaeroTabInactive" }
          heading = heading .. label
        end
      end
    else
      heading = ui_comp.truncate_display("  " .. (opts.context or ""), available)
    end
    local description = item and (opts.details and opts.details(item) or type(item) == "table" and item.description)
    local unavailable = type(item) == "table" and item.available == false
    if unavailable then
      description = item.reason or "Unavailable in this context"
    end
    local rule = " " .. string.rep(icons.is_ascii() and "-" or "─", width - 2)
    local lines = { "", heading, rule }
    for _ = 1, list_h do lines[#lines + 1] = "" end
    lines[#lines + 1] = rule
    lines[#lines + 1] = "  " .. ui_comp.truncate_display(ui_comp.sanitize_line(description or ""), width - 4)
    vim.api.nvim_buf_set_lines(frame_buf, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(frame_buf, ns_picker, 0, -1)
    for _, mark in ipairs(label_marks) do
      vim.api.nvim_buf_add_highlight(frame_buf, ns_picker, mark[3], 1, mark[1], mark[2])
    end
    vim.api.nvim_buf_add_highlight(frame_buf, ns_picker, "QaeroSeparator", 2, 0, -1)
    vim.api.nvim_buf_add_highlight(frame_buf, ns_picker, "QaeroSeparator", list_h + 3, 0, -1)
    vim.api.nvim_buf_add_highlight(frame_buf, ns_picker, unavailable and "QaeroStatusWarning" or "QaeroHint", list_h + 4, 0, -1)
    ui_comp.set_right_virt_text(frame_buf, ns_picker, 1, heading, count .. "  ", "QaeroHint", width, 2)
  end

  local function sync_selection()
    if list_rows[selected_idx] and vim.api.nvim_win_is_valid(list_win) then
      pcall(vim.api.nvim_win_set_cursor, list_win, { list_rows[selected_idx], 0 })
    end
    render_frame()
  end

  local function render_list()
    if closed or not vim.api.nvim_buf_is_valid(list_buf) then
      return
    end
    local q = vim.trim(query)
    filtered = {}
    local category = categories[category_index]
    for i, it in ipairs(items or {}) do
      if not category or fmt_cat(it) == category then
        local hay = fmt_cat(it) .. " " .. fmt_item(it) .. " " .. fmt_meta(it)
        if type(it) == "table" and it.description then
          hay = hay .. " " .. tostring(it.description)
        end
        local sc = q == "" and 1 or M.fuzzy_score(q, hay)
        if sc then
          filtered[#filtered + 1] = { item = it, idx = i, score = sc }
        end
      end
    end
    if q ~= "" then
      table.sort(filtered, function(a, b)
        if a.score ~= b.score then
          return a.score > b.score
        end
        return a.idx < b.idx
      end)
    elseif rich and not category then
      local groups, order = {}, {}
      for _, entry in ipairs(filtered) do
        local name = fmt_cat(entry.item)
        if not groups[name] then
          groups[name] = {}
          order[#order + 1] = name
        end
        groups[name][#groups[name] + 1] = entry
      end
      for i, name in ipairs(order) do
        if name == opts.preferred_category then
          table.remove(order, i)
          table.insert(order, 1, name)
          break
        end
      end
      filtered = {}
      for _, name in ipairs(order) do vim.list_extend(filtered, groups[name]) end
    end

    local lines = {}
    local hls = {}
    local virt_texts = {}
    list_rows, row_entries = {}, {}

    if #filtered == 0 then
      lines[1] = "  No matching items."
      hls[1] = { line = 0, col_start = 0, col_end = #lines[1], hl = "QaeroMuted" }
      selected_idx = 0
    else
      if selected_idx < 1 or selected_idx > #filtered then
        selected_idx = 1
      end
      local previous_category
      for i, entry in ipairs(filtered) do
        local it = entry.item
        local cat = fmt_cat(it)
        local lbl = ui_comp.sanitize_line(fmt_item(it))
        local meta = ui_comp.sanitize_line(fmt_meta(it))
        local is_unavail = type(it) == "table" and it.available == false
        if rich and q == "" and not category and cat ~= "" and cat ~= previous_category then
          lines[#lines + 1] = "  " .. ui_comp.truncate_display(cat:upper(), width - 4)
          hls[#hls + 1] = { line = #lines - 1, col_start = 0, col_end = -1, hl = "QaeroSection" }
        end
        previous_category = cat
        local glyph, glyph_hl
        if opts.format_icon then glyph, glyph_hl = opts.format_icon(it) end
        local glyph_prefix = glyph and glyph ~= "" and (glyph .. " ") or ""
        local cat_prefix = not rich and cat ~= "" and (ui_comp.pad_display(ui_comp.truncate_display(cat:upper(), 11), 11) .. " ") or ""
        local max_lbl_w = math.max(1, width - ui_comp.display_width(cat_prefix .. glyph_prefix) - math.min(24, ui_comp.display_width(meta)) - 6)
        local text = "  " .. cat_prefix .. glyph_prefix .. ui_comp.truncate_display(lbl, max_lbl_w)
        local lnum = #lines
        lines[#lines + 1] = text
        list_rows[i], row_entries[#lines] = #lines, i

        if cat_prefix ~= "" then
          hls[#hls + 1] = { line = lnum, col_start = 2, col_end = 2 + #cat_prefix, hl = is_unavail and "QaeroMuted" or "QaeroSection" }
        end
        if is_unavail then
          hls[#hls + 1] = { line = lnum, col_start = 2 + #cat_prefix, col_end = #text, hl = "QaeroMuted" }
        elseif not rich and type(it) == "table" and it.hl then
          hls[#hls + 1] = { line = lnum, col_start = 2 + #cat_prefix, col_end = #text, hl = it.hl }
        end
        if glyph_prefix ~= "" and glyph_hl and not is_unavail then
          local start = 2 + #cat_prefix
          hls[#hls + 1] = { line = lnum, col_start = start, col_end = start + #glyph_prefix, hl = glyph_hl }
        end
        if meta ~= "" then
          virt_texts[#virt_texts + 1] = {
            line = lnum,
            text = ui_comp.truncate_display(meta, 26) .. "  ",
            hl = is_unavail and "QaeroMuted" or "QaeroKeycap",
          }
        end
      end
    end

    vim.bo[list_buf].modifiable = true
    vim.api.nvim_buf_set_lines(list_buf, 0, -1, false, lines)
    vim.bo[list_buf].modifiable = false

    vim.api.nvim_buf_clear_namespace(list_buf, ns_picker, 0, -1)
    for _, h in ipairs(hls) do
      pcall(vim.api.nvim_buf_add_highlight, list_buf, ns_picker, h.hl, h.line, h.col_start, h.col_end)
    end
    for _, vt in ipairs(virt_texts) do
      ui_comp.set_right_virt_text(list_buf, ns_picker, vt.line, lines[vt.line + 1] or "", vt.text, vt.hl, width, 2)
    end

    sync_selection()
  end

  local function move_sel(delta)
    if #filtered == 0 then
      return
    end
    selected_idx = ((selected_idx - 1 + delta) % #filtered) + 1
    sync_selection()
  end

  local function confirm_sel()
    if selected_idx >= 1 and filtered[selected_idx] then
      local item = filtered[selected_idx].item
      if type(item) ~= "table" or item.available ~= false then close_picker(item) end
    else
      close_picker(nil)
    end
  end

  -- Live prompt virtual prefix
  local function update_prompt_prefix()
    if closed or not vim.api.nvim_buf_is_valid(prompt_buf) then
      return
    end
    vim.api.nvim_buf_clear_namespace(prompt_buf, ns_picker, 0, -1)
    local chunks = { { prompt_prefix, "QaeroAccent" } }
    if query == "" and opts.placeholder then chunks[#chunks + 1] = { opts.placeholder, "QaeroMuted" } end
    pcall(vim.api.nvim_buf_set_extmark, prompt_buf, ns_picker, 0, 0, {
      virt_text = chunks,
      virt_text_pos = "inline",
      right_gravity = false,
    })
  end

  aug = vim.api.nvim_create_augroup("QaeroNativePicker_" .. prompt_buf, { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = aug,
    buffer = prompt_buf,
    callback = function()
      if closed then
        return
      end
      local l = vim.api.nvim_buf_get_lines(prompt_buf, 0, 1, false)[1] or ""
      query = l
      selected_idx = 1
      update_prompt_prefix()
      render_list()
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = aug, buffer = prompt_buf, once = true,
    callback = function() vim.schedule(function() close_picker(nil) end) end,
  })
  local windows = { tostring(prompt_win), tostring(list_win) }
  if frame_win then windows[#windows + 1] = tostring(frame_win) end
  vim.api.nvim_create_autocmd("WinClosed", {
    group = aug, pattern = windows,
    callback = function() vim.schedule(function() close_picker(nil) end) end,
  })

  for _, mode in ipairs({ "i", "n" }) do
    local map = function(lhs, fn)
      vim.keymap.set(mode, lhs, fn, { buffer = prompt_buf, silent = true, nowait = true })
    end
    map("<CR>", confirm_sel)
    map("<Esc>", function() close_picker(nil) end)
    map("<C-c>", function() close_picker(nil) end)
    map("<C-j>", function() move_sel(1) end)
    map("<Down>", function() move_sel(1) end)
    map("<Tab>", function() move_sel(1) end)
    map("<C-k>", function() move_sel(-1) end)
    map("<Up>", function() move_sel(-1) end)
    map("<S-Tab>", function() move_sel(-1) end)
    if #categories > 0 then
      map("<C-g>", function()
        category_index = (category_index + 1) % (#categories + 1)
        selected_idx = 1
        render_list()
      end)
    end
  end
  vim.keymap.set("n", "q", function() close_picker(nil) end, { buffer = prompt_buf, silent = true, nowait = true })
  vim.keymap.set("n", "j", function() move_sel(1) end, { buffer = prompt_buf, silent = true, nowait = true })
  vim.keymap.set("n", "k", function() move_sel(-1) end, { buffer = prompt_buf, silent = true, nowait = true })

  -- Allow clicking directly on list items
  vim.keymap.set("n", "<LeftMouse>", function()
    local m = vim.fn.getmousepos()
    if m and m.winid == list_win and row_entries[m.line] then
      selected_idx = row_entries[m.line]
      sync_selection()
    end
  end, { buffer = list_buf, silent = true })
  vim.keymap.set("n", "<2-LeftMouse>", function()
    local m = vim.fn.getmousepos()
    if m and m.winid == list_win and row_entries[m.line] then
      selected_idx = row_entries[m.line]
      confirm_sel()
    end
  end, { buffer = list_buf, silent = true })
  vim.keymap.set("n", "<CR>", confirm_sel, { buffer = list_buf, silent = true, nowait = true })
  vim.keymap.set("n", "q", function() close_picker(nil) end, { buffer = list_buf, silent = true, nowait = true })
  vim.keymap.set("n", "<Esc>", function() close_picker(nil) end, { buffer = list_buf, silent = true, nowait = true })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = aug, buffer = list_buf,
    callback = function()
      if vim.api.nvim_get_current_win() ~= list_win then return end
      selected_idx = row_entries[vim.api.nvim_win_get_cursor(list_win)[1]] or selected_idx
      render_frame()
    end,
  })

  update_prompt_prefix()
  render_list()
  -- Enter insert mode immediately in interactive sessions (skip in headless tests where stdin isn't a TTY)
  if #vim.api.nvim_list_uis() > 0 then
    pcall(vim.cmd, "startinsert!")
  end
  return prompt_buf, prompt_win
end

---Open a searchable picker using the configured backend (`auto` | `native` | `snacks` | `telescope` | `fzf`).
---@param items table[]
---@param opts table|nil
---@param on_choice fun(item: any|nil)
function M.select(items, opts, on_choice)
  opts = opts or {}
  -- When the floating Studio is open, prefer native picker in `auto` mode if Telescope
  -- would be selected (Telescope hardcodes zindex=50 and would render behind Studio=52).
  local backend = M.resolve_backend(opts.backend)
  local studio_open = package.loaded["qaero.ui.layout"] and require("qaero.ui.layout").is_open()
  if studio_open and (opts.backend == nil) and ((config.options.ui and config.options.ui.picker or "auto") == "auto") and backend == "telescope" then
    return M.select_native(items, opts, on_choice)
  end
  if backend == "snacks" then
    local ok = pcall(require("qaero.integrations.snacks").select, items, opts, on_choice)
    if ok then
      return
    end
  elseif backend == "telescope" then
    local ok = pcall(require("qaero.integrations.telescope").select, items, opts, on_choice)
    if ok then
      return
    end
  elseif backend == "fzf" then
    local ok = pcall(require("qaero.integrations.fzf").select, items, opts, on_choice)
    if ok then
      return
    end
  end
  return M.select_native(items, opts, on_choice)
end

return M
