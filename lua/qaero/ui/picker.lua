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

  local width = opts.width or math.max(52, math.min(82, math.floor(vim.o.columns * 0.72)))
  local max_list_h = math.max(4, math.min(20, math.floor(vim.o.lines * 0.58)))
  local list_h = math.max(4, math.min(max_list_h, math.max(#(items or {}), 4)))

  local prompt_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[prompt_buf].buftype = "nofile"
  vim.bo[prompt_buf].bufhidden = "wipe"
  vim.bo[prompt_buf].swapfile = false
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
  local selected_idx = 1
  local closed = false

  local total_h = list_h + 4
  local top_row = math.max(1, math.floor((vim.o.lines - total_h) / 2))
  local left_col = math.max(0, math.floor((vim.o.columns - width) / 2))

  local list_win = vim.api.nvim_open_win(list_buf, false, {
    relative = "editor",
    width = width,
    height = list_h,
    row = top_row + 3,
    col = left_col,
    style = "minimal",
    border = theme.border_style(),
    zindex = 80,
    footer = ui_comp.format_key_hints({
      { key = "<CR>", label = "Select" },
      { key = "<C-j/k>", label = "Move" },
      { key = "<Esc>", label = "Close" },
    }, width - 2),
    footer_pos = "center",
  })
  vim.wo[list_win].cursorline = true
  vim.wo[list_win].wrap = false
  vim.wo[list_win].winhighlight = theme.winhighlight(false)

  local prompt_win = vim.api.nvim_open_win(prompt_buf, true, {
    relative = "editor",
    width = width,
    height = 1,
    row = top_row,
    col = left_col,
    style = "minimal",
    border = theme.border_style(),
    zindex = 81,
    title = " " .. ui_comp.sanitize_line(opts.title or opts.prompt or "Select") .. " ",
    title_pos = "left",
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
    pcall(vim.cmd, "stopinsert")
    if vim.api.nvim_win_is_valid(prompt_win) then
      pcall(vim.api.nvim_win_close, prompt_win, true)
    end
    if vim.api.nvim_win_is_valid(list_win) then
      pcall(vim.api.nvim_win_close, list_win, true)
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

  local function render_list()
    if closed or not vim.api.nvim_buf_is_valid(list_buf) then
      return
    end
    local q = vim.trim(query)
    filtered = {}

    if q == "" then
      for i, it in ipairs(items or {}) do
        filtered[#filtered + 1] = { item = it, idx = i, score = 1 }
      end
    else
      for i, it in ipairs(items or {}) do
        local hay = fmt_cat(it) .. " " .. fmt_item(it) .. " " .. fmt_meta(it)
        if type(it) == "table" and it.description then
          hay = hay .. " " .. tostring(it.description)
        end
        local sc = M.fuzzy_score(q, hay)
        if sc then
          filtered[#filtered + 1] = { item = it, idx = i, score = sc }
        end
      end
      table.sort(filtered, function(a, b)
        if a.score ~= b.score then
          return a.score > b.score
        end
        return a.idx < b.idx
      end)
    end

    local lines = {}
    local hls = {}
    local virt_texts = {}

    if #filtered == 0 then
      lines[1] = "  No matching items."
      hls[1] = { line = 0, col_start = 0, col_end = #lines[1], hl = "QaeroMuted" }
      selected_idx = 0
    else
      if selected_idx < 1 or selected_idx > #filtered then
        selected_idx = 1
      end
      for i, entry in ipairs(filtered) do
        local it = entry.item
        local cat = fmt_cat(it)
        local lbl = ui_comp.sanitize_line(fmt_item(it))
        local meta = ui_comp.sanitize_line(fmt_meta(it))
        local is_unavail = type(it) == "table" and it.available == false
        local cat_prefix = (cat ~= "") and (string.format("%-11s ", ui_comp.truncate_display(cat:upper(), 11))) or ""
        local max_lbl_w = math.max(16, width - #cat_prefix - math.min(24, ui_comp.display_width(meta)) - 6)
        local text = "  " .. cat_prefix .. ui_comp.truncate_display(lbl, max_lbl_w)
        local lnum = i - 1
        lines[i] = text

        if cat_prefix ~= "" then
          hls[#hls + 1] = { line = lnum, col_start = 2, col_end = 2 + #cat_prefix, hl = is_unavail and "QaeroMuted" or "QaeroSection" }
        end
        if is_unavail then
          hls[#hls + 1] = { line = lnum, col_start = 2 + #cat_prefix, col_end = #text, hl = "QaeroMuted" }
        elseif type(it) == "table" and it.hl then
          hls[#hls + 1] = { line = lnum, col_start = 2 + #cat_prefix, col_end = #text, hl = it.hl }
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

    if vim.api.nvim_win_is_valid(list_win) and selected_idx >= 1 and selected_idx <= #filtered then
      pcall(vim.api.nvim_win_set_cursor, list_win, { selected_idx, 0 })
    end
  end

  local function move_sel(delta)
    if #filtered == 0 then
      return
    end
    selected_idx = ((selected_idx - 1 + delta) % #filtered) + 1
    if vim.api.nvim_win_is_valid(list_win) then
      pcall(vim.api.nvim_win_set_cursor, list_win, { selected_idx, 0 })
    end
  end

  local function confirm_sel()
    if selected_idx >= 1 and filtered[selected_idx] then
      close_picker(filtered[selected_idx].item)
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
    pcall(vim.api.nvim_buf_set_extmark, prompt_buf, ns_picker, 0, 0, {
      virt_text = { { prompt_prefix, "QaeroAccent" } },
      virt_text_pos = "inline",
      right_gravity = false,
    })
  end

  local aug = vim.api.nvim_create_augroup("QaeroNativePicker_" .. prompt_buf, { clear = true })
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
      render_list()
    end,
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
  end
  vim.keymap.set("n", "q", function() close_picker(nil) end, { buffer = prompt_buf, silent = true, nowait = true })
  vim.keymap.set("n", "j", function() move_sel(1) end, { buffer = prompt_buf, silent = true, nowait = true })
  vim.keymap.set("n", "k", function() move_sel(-1) end, { buffer = prompt_buf, silent = true, nowait = true })

  -- Allow clicking directly on list items
  vim.keymap.set("n", "<LeftMouse>", function()
    local m = vim.fn.getmousepos()
    if m and m.winid == list_win and m.line and filtered[m.line] then
      selected_idx = m.line
      pcall(vim.api.nvim_win_set_cursor, list_win, { selected_idx, 0 })
    end
  end, { buffer = list_buf, silent = true })
  vim.keymap.set("n", "<2-LeftMouse>", function()
    local m = vim.fn.getmousepos()
    if m and m.winid == list_win and m.line and filtered[m.line] then
      selected_idx = m.line
      confirm_sel()
    end
  end, { buffer = list_buf, silent = true })
  vim.keymap.set("n", "<CR>", confirm_sel, { buffer = list_buf, silent = true, nowait = true })
  vim.keymap.set("n", "q", function() close_picker(nil) end, { buffer = list_buf, silent = true, nowait = true })
  vim.keymap.set("n", "<Esc>", function() close_picker(nil) end, { buffer = list_buf, silent = true, nowait = true })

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
