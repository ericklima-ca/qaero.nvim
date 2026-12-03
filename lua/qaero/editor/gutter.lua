-- Fast pure-Lua PostgreSQL statement span highlighter (active statement gutter bar `▎`).
-- Respects single quotes (''), C-escaped strings (E'...'), double-quoted identifiers (""),
-- dollar-quoted strings ($$...$$ and $tag$...$tag$), line comments (--), and nested /* */ comments.
local M = {}

local ns = vim.api.nvim_create_namespace("qaero_stmt_gutter")

local function is_ident_part(b)
  return (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 95 or b == 36
end

local function is_dollar_start(b)
  return (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 or b >= 128
end

local function is_dollar_part(b)
  return is_dollar_start(b) or (b >= 48 and b <= 57)
end

local function parse_dollar_tag(src, idx)
  local n = #src
  if idx + 1 > n or src:byte(idx) ~= 36 then
    return nil, 0
  end
  if src:byte(idx + 1) == 36 then
    return "$$", 2
  end
  if not is_dollar_start(src:byte(idx + 1)) then
    return nil, 0
  end
  for j = idx + 2, n do
    local b = src:byte(j)
    if b == 36 then
      return src:sub(idx, j), j - idx + 1
    end
    if not is_dollar_part(b) then
      return nil, 0
    end
  end
  return nil, 0
end

---Parse PostgreSQL SQL text into 1-based line spans `{ start_line, end_line }`.
---@param src string
---@return table[]
function M.find_spans(src)
  local spans = {}
  local n = #src
  if n == 0 then
    return spans
  end

  local line = 1
  local first_code_line = nil
  local last_code_line = nil
  local lead_words = {}
  local is_trigger = false
  local trigger_depth = 0

  local function mark_code()
    if not first_code_line then
      first_code_line = line
    end
    last_code_line = line
  end

  local function flush()
    if first_code_line and last_code_line then
      spans[#spans + 1] = { start_line = first_code_line, end_line = last_code_line }
    end
    first_code_line = nil
    last_code_line = nil
    lead_words = {}
    is_trigger = false
    trigger_depth = 0
  end

  local i = 1
  while i <= n do
    local b = src:byte(i)
    local next_b = (i < n) and src:byte(i + 1) or 0

    -- Line comment: -- ... \n
    if b == 45 and next_b == 45 then
      i = i + 2
      while i <= n and src:byte(i) ~= 10 do
        i = i + 1
      end
    -- Nested block comment: /* ... */
    elseif b == 47 and next_b == 42 then
      local depth = 1
      i = i + 2
      while i <= n and depth > 0 do
        local cb = src:byte(i)
        local nb = (i < n) and src:byte(i + 1) or 0
        if cb == 47 and nb == 42 then
          depth = depth + 1
          i = i + 2
        elseif cb == 42 and nb == 47 then
          depth = depth - 1
          i = i + 2
        else
          if cb == 10 then
            line = line + 1
          end
          i = i + 1
        end
      end
    -- Escaped string: E'...' or e'...'
    elseif (b == 69 or b == 101) and next_b == 39 and (i == 1 or not is_ident_part(src:byte(i - 1))) then
      mark_code()
      i = i + 2
      while i <= n do
        local cb = src:byte(i)
        if cb == 92 and i < n then
          if src:byte(i + 1) == 10 then
            line = line + 1
          end
          i = i + 2
        elseif cb == 39 then
          i = i + 1
          if i <= n and src:byte(i) == 39 then
            i = i + 1
          else
            break
          end
        else
          if cb == 10 then
            line = line + 1
          end
          i = i + 1
        end
        last_code_line = line
      end
    -- Standard single-quoted string: '...'
    elseif b == 39 then
      mark_code()
      i = i + 1
      while i <= n do
        local cb = src:byte(i)
        if cb == 39 then
          i = i + 1
          if i <= n and src:byte(i) == 39 then
            i = i + 1
          else
            break
          end
        else
          if cb == 10 then
            line = line + 1
          end
          i = i + 1
        end
        last_code_line = line
      end
    -- Double-quoted identifier: "..."
    elseif b == 34 then
      mark_code()
      i = i + 1
      while i <= n do
        local cb = src:byte(i)
        if cb == 34 then
          i = i + 1
          if i <= n and src:byte(i) == 34 then
            i = i + 1
          else
            break
          end
        else
          if cb == 10 then
            line = line + 1
          end
          i = i + 1
        end
        last_code_line = line
      end
    -- Backtick-quoted identifier (SQLite): `...`
    elseif b == 96 then
      mark_code()
      i = i + 1
      while i <= n do
        local cb = src:byte(i)
        if cb == 96 then
          i = i + 1
          if i <= n and src:byte(i) == 96 then
            i = i + 1
          else
            break
          end
        else
          if cb == 10 then
            line = line + 1
          end
          i = i + 1
        end
        last_code_line = line
      end
    -- Dollar-quoted string: $$...$$ or $tag$...$tag$
    elseif b == 36 then
      local tag, tlen = parse_dollar_tag(src, i)
      if tag then
        mark_code()
        i = i + tlen
        while i <= n do
          if src:byte(i) == 36 and src:sub(i, i + tlen - 1) == tag then
            i = i + tlen
            break
          end
          if src:byte(i) == 10 then
            line = line + 1
          end
          i = i + 1
          last_code_line = line
        end
      else
        mark_code()
        i = i + 1
      end
    -- Semicolon terminates statement (unless inside SQLite CREATE TRIGGER ... BEGIN ... END)
    elseif b == 59 then
      if trigger_depth > 0 then
        mark_code()
        i = i + 1
      else
        if first_code_line then
          last_code_line = line
          flush()
        end
        i = i + 1
      end
    elseif (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 then
      mark_code()
      local w_start = i
      while i <= n and is_ident_part(src:byte(i)) do
        i = i + 1
      end
      local word = src:sub(w_start, i - 1):upper()
      if #lead_words < 3 then
        lead_words[#lead_words + 1] = word
        if
          (#lead_words == 2 and lead_words[1] == "CREATE" and lead_words[2] == "TRIGGER")
          or (
            #lead_words == 3
            and lead_words[1] == "CREATE"
            and (lead_words[2] == "TEMP" or lead_words[2] == "TEMPORARY")
            and lead_words[3] == "TRIGGER"
          )
        then
          is_trigger = true
        end
      end
      if is_trigger then
        if word == "BEGIN" and trigger_depth == 0 then
          trigger_depth = 1
        elseif word == "CASE" and trigger_depth > 0 then
          trigger_depth = trigger_depth + 1
        elseif word == "END" and trigger_depth > 0 then
          trigger_depth = trigger_depth - 1
        end
      end
    elseif b == 10 then
      line = line + 1
      i = i + 1
    elseif b == 32 or b == 9 or b == 13 or b == 11 or b == 12 then
      i = i + 1
    else
      mark_code()
      i = i + 1
    end
  end

  flush()
  return spans
end

---Find the active statement span for a 1-based cursor line.
---@param src string
---@param cursor_line integer
---@return { start_line: integer, end_line: integer }|nil
function M.span_at_line(src, cursor_line)
  local spans = M.find_spans(src)
  if #spans == 0 then
    return nil
  end
  for _, sp in ipairs(spans) do
    if cursor_line >= sp.start_line and cursor_line <= sp.end_line then
      return sp
    end
  end
  -- Nearest preceding span if cursor is on whitespace/comments between statements
  local prev = nil
  for _, sp in ipairs(spans) do
    if sp.start_line <= cursor_line then
      prev = sp
    end
  end
  return prev or spans[1]
end

---Paint the `▎` gutter indicator on `buf` for the statement enclosing `cursor_line`.
---@param buf integer
---@param cursor_line integer|nil
function M.update(buf, cursor_line)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)

  if not cursor_line then
    local win = vim.fn.bufwinid(buf)
    if win == -1 then
      return
    end
    cursor_line = vim.api.nvim_win_get_cursor(win)[1]
  end

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local sp = M.span_at_line(table.concat(lines, "\n"), cursor_line)
  if not sp then
    return
  end

  local max_line = #lines
  local s = math.max(1, math.min(sp.start_line, max_line))
  local e = math.max(s, math.min(sp.end_line, max_line))
  for l = s, e do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, l - 1, 0, {
      sign_text = "▎",
      sign_hl_group = "QaeroGutter",
      priority = 5,
    })
  end
end

local attached = {}

---Attach debounced active-statement gutter tracking to an SQL buffer.
---@param buf integer
function M.attach(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) or attached[buf] then
    return
  end
  attached[buf] = true

  local timer = vim.uv.new_timer()
  local schedule_update = function()
    if timer:is_closing() then
      return
    end
    timer:stop()
    timer:start(80, 0, vim.schedule_wrap(function()
      if vim.api.nvim_buf_is_valid(buf) then
        M.update(buf)
      end
    end))
  end

  local aug = vim.api.nvim_create_augroup("QaeroStmtGutter_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "TextChanged", "TextChangedI", "BufEnter" }, {
    group = aug,
    buffer = buf,
    callback = schedule_update,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = aug,
    buffer = buf,
    callback = function()
      attached[buf] = nil
      if timer and not timer:is_closing() then
        timer:stop()
        timer:close()
      end
    end,
  })

  M.update(buf)
end

return M
