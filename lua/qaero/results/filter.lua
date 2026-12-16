-- Local SQL-predicate filter compiler & evaluator for loaded Qaero result rows.
-- Supports SQL WHERE-style predicates with optional quotes around simple values:
--   tier = pro
--   tier = 'pro' AND total > 200
--   (tier = pro OR tier = enterprise) AND meta IS NOT NULL
--   tier IN (pro, enterprise)
--   total BETWEEN 100 AND 500
--   name LIKE 'Ada%'  /  name ILIKE '%ada%'  /  name ~ ada
--   NOT tier = standard
-- Falls back seamlessly to case-insensitive full-row substring matching for plain text queries.

local M = {}

local KEYWORDS = {
  AND = true,
  OR = true,
  NOT = true,
  IS = true,
  NULL = true,
  IN = true,
  LIKE = true,
  ILIKE = true,
  BETWEEN = true,
}

---Tokenize a filter expression into typed tokens.
---@param src string
---@return table[]|nil, string|nil
local function tokenize(src)
  local tokens = {}
  local i = 1
  local n = #src

  local function is_space(ch)
    return ch == " " or ch == "\t" or ch == "\n" or ch == "\r"
  end

  local function is_delim(ch)
    return is_space(ch)
      or ch == "("
      or ch == ")"
      or ch == ","
      or ch == "="
      or ch == "!"
      or ch == "<"
      or ch == ">"
      or ch == "~"
      or ch == "'"
      or ch == '"'
  end

  while i <= n do
    local ch = src:sub(i, i)
    if is_space(ch) then
      i = i + 1
    elseif ch == "(" then
      tokens[#tokens + 1] = { kind = "lparen", value = "(" }
      i = i + 1
    elseif ch == ")" then
      tokens[#tokens + 1] = { kind = "rparen", value = ")" }
      i = i + 1
    elseif ch == "," then
      tokens[#tokens + 1] = { kind = "comma", value = "," }
      i = i + 1
    elseif ch == "'" or ch == '"' then
      local quote = ch
      local j = i + 1
      local parts = {}
      local closed = false
      while j <= n do
        local c = src:sub(j, j)
        if c == quote then
          if j < n and src:sub(j + 1, j + 1) == quote then
            parts[#parts + 1] = quote
            j = j + 2
          else
            closed = true
            j = j + 1
            break
          end
        else
          parts[#parts + 1] = c
          j = j + 1
        end
      end
      if not closed then
        return nil, "Unterminated quoted string (" .. quote .. ")"
      end
      tokens[#tokens + 1] = {
        kind = (quote == "'") and "squote" or "dquote",
        value = table.concat(parts),
      }
      i = j
    elseif ch == "!" or ch == "<" or ch == ">" or ch == "=" or ch == "~" then
      local two = src:sub(i, i + 1)
      if two == "!=" or two == "<>" or two == "<=" or two == ">=" or two == "!~" then
        tokens[#tokens + 1] = { kind = "op", value = two }
        i = i + 2
      elseif two == "==" then
        tokens[#tokens + 1] = { kind = "op", value = "=" }
        i = i + 2
      elseif ch == "!" then
        return nil, "Unexpected '!' (use !=, !~, or NOT)"
      else
        tokens[#tokens + 1] = { kind = "op", value = ch }
        i = i + 1
      end
    else
      local j = i
      while j <= n and not is_delim(src:sub(j, j)) do
        j = j + 1
      end
      local word = src:sub(i, j - 1)
      local upper = word:upper()
      if KEYWORDS[upper] then
        tokens[#tokens + 1] = { kind = "kw", value = upper, raw = word }
      else
        tokens[#tokens + 1] = { kind = "word", value = word }
      end
      i = j
    end
  end

  return tokens, nil
end

---Convert a SQL LIKE pattern (`%` and `_`) into a Lua anchored pattern.
---@param pat string
---@return string
local function sql_like_to_lua(pat)
  local out = { "^" }
  local i = 1
  local n = #pat
  while i <= n do
    local ch = pat:sub(i, i)
    if ch == "%" then
      out[#out + 1] = ".*"
    elseif ch == "_" then
      out[#out + 1] = "."
    elseif ch:match("[%^%$%(%)%%%.%[%]%*%+%-%?]") then
      out[#out + 1] = "%" .. ch
    else
      out[#out + 1] = ch
    end
    i = i + 1
  end
  out[#out + 1] = "$"
  return table.concat(out)
end

local function cell_is_null(cell)
  return cell == nil or cell.is_null == true
end

local function cell_num(cell)
  if cell_is_null(cell) then
    return nil
  end
  if cell.number ~= nil then
    return cell.number
  end
  return tonumber(cell.text)
end

local function cell_str(cell)
  if cell_is_null(cell) then
    return ""
  end
  return tostring(cell.text or "")
end

local function normalize_bool_str(s)
  local low = tostring(s or ""):lower()
  if low == "true" or low == "t" then
    return "true"
  elseif low == "false" or low == "f" then
    return "false"
  end
  return nil
end

local function equals_val(cell, val)
  if val.is_null then
    return cell_is_null(cell)
  end
  if cell_is_null(cell) then
    return false
  end
  local cn = cell_num(cell)
  if cn ~= nil and val.num ~= nil then
    return cn == val.num
  end
  if cell.kind == "boolean" then
    local cb = cell.bool ~= nil and tostring(cell.bool) or normalize_bool_str(cell.text)
    local vb = normalize_bool_str(val.text)
    if cb ~= nil and vb ~= nil then
      return cb == vb
    end
  end
  return cell_str(cell):lower() == val.lower
end

local function compare_val(cell, val)
  if cell_is_null(cell) or val.is_null then
    return nil
  end
  local cn = cell_num(cell)
  if cn ~= nil and val.num ~= nil then
    if cn < val.num then
      return -1
    elseif cn > val.num then
      return 1
    end
    return 0
  end
  local cs = cell_str(cell):lower()
  if cs < val.lower then
    return -1
  elseif cs > val.lower then
    return 1
  end
  return 0
end

local function eval_ast(node, row)
  local k = node.kind
  if k == "and" then
    return eval_ast(node.left, row) and eval_ast(node.right, row)
  elseif k == "or" then
    return eval_ast(node.left, row) or eval_ast(node.right, row)
  elseif k == "not" then
    return not eval_ast(node.expr, row)
  elseif k == "is_null" then
    local is_n = cell_is_null(row[node.col_idx])
    if node.negated then
      return not is_n
    end
    return is_n
  elseif k == "cmp" then
    local cell = row[node.col_idx]
    local op = node.op
    if op == "=" then
      return equals_val(cell, node.val)
    elseif op == "!=" or op == "<>" then
      if node.val.is_null then
        return not cell_is_null(cell)
      end
      if cell_is_null(cell) then
        return false
      end
      return not equals_val(cell, node.val)
    elseif op == "~" or op == "!~" then
      if cell_is_null(cell) then
        return false
      end
      local matched = cell_str(cell):lower():find(node.val.lower, 1, true) ~= nil
      if op == "!~" then
        return not matched
      end
      return matched
    else
      local c = compare_val(cell, node.val)
      if c == nil then
        return false
      end
      if op == "<" then
        return c < 0
      elseif op == "<=" then
        return c <= 0
      elseif op == ">" then
        return c > 0
      elseif op == ">=" then
        return c >= 0
      end
    end
  elseif k == "like" then
    local cell = row[node.col_idx]
    if cell_is_null(cell) then
      return false
    end
    local hay = node.case_sensitive and cell_str(cell) or cell_str(cell):lower()
    local matched = hay:match(node.lua_pat) ~= nil
    if node.negated then
      return not matched
    end
    return matched
  elseif k == "in" then
    local cell = row[node.col_idx]
    if cell_is_null(cell) then
      return false
    end
    local matched = false
    for _, v in ipairs(node.values) do
      if equals_val(cell, v) then
        matched = true
        break
      end
    end
    if node.negated then
      return not matched
    end
    return matched
  elseif k == "between" then
    local cell = row[node.col_idx]
    local c1 = compare_val(cell, node.low)
    local c2 = compare_val(cell, node.high)
    if c1 == nil or c2 == nil then
      return false
    end
    local matched = (c1 >= 0 and c2 <= 0)
    if node.negated then
      return not matched
    end
    return matched
  end
  return true
end

local function make_val(tok)
  if tok.kind == "kw" and tok.value == "NULL" then
    return { text = "NULL", lower = "null", is_null = true }
  end
  local txt = tok.kind == "kw" and (tok.raw or tok.value) or tok.value
  local is_quoted = tok.kind == "squote" or tok.kind == "dquote"
  return {
    text = txt,
    lower = txt:lower(),
    num = (not is_quoted) and tonumber(txt) or nil,
    is_null = false,
    quoted = is_quoted,
  }
end

---Attempt to parse `tokens` as a SQL WHERE predicate against `col_map`.
---@param tokens table[]
---@param col_map table<string, integer>
---@return table|nil ast, string|nil err, boolean looks_like_predicate
local function parse_predicate_tokens(tokens, col_map)
  local pos = 1
  local n = #tokens
  local saw_predicate_syntax = false

  local function peek(offset)
    return tokens[pos + (offset or 0)]
  end

  local function consume()
    local t = tokens[pos]
    pos = pos + 1
    return t
  end

  local function expect_value()
    local t = peek()
    if not t then
      return nil, "Expected a value"
    end
    if t.kind == "squote" or t.kind == "dquote" or t.kind == "word" or t.kind == "kw" then
      consume()
      return make_val(t), nil
    end
    return nil, "Expected a value near " .. tostring(t.value)
  end

  local parse_or, parse_and, parse_not, parse_primary

  parse_or = function()
    local left, err = parse_and()
    if err then
      return nil, err
    end
    while peek() and peek().kind == "kw" and peek().value == "OR" do
      saw_predicate_syntax = true
      consume()
      local right, rerr = parse_and()
      if rerr then
        return nil, rerr
      end
      left = { kind = "or", left = left, right = right }
    end
    return left, nil
  end

  parse_and = function()
    local left, err = parse_not()
    if err then
      return nil, err
    end
    while peek() and peek().kind == "kw" and peek().value == "AND" do
      saw_predicate_syntax = true
      consume()
      local right, rerr = parse_not()
      if rerr then
        return nil, rerr
      end
      left = { kind = "and", left = left, right = right }
    end
    return left, nil
  end

  parse_not = function()
    if peek() and peek().kind == "kw" and peek().value == "NOT" then
      saw_predicate_syntax = true
      consume()
      local inner, err = parse_not()
      if err then
        return nil, err
      end
      return { kind = "not", expr = inner }, nil
    end
    return parse_primary()
  end

  parse_primary = function()
    local t = peek()
    if not t then
      return nil, "Unexpected end of filter expression"
    end

    if t.kind == "lparen" then
      saw_predicate_syntax = true
      consume()
      local inner, err = parse_or()
      if err then
        return nil, err
      end
      if not peek() or peek().kind ~= "rparen" then
        return nil, "Expected closing ')'"
      end
      consume()
      return inner, nil
    end

    if t.kind ~= "word" and t.kind ~= "dquote" then
      return nil, "Expected column name near " .. tostring(t.value)
    end

    local col_tok = consume()
    local col_name = col_tok.value
    local col_idx = col_map[col_name:lower()]

    local next_t = peek()
    if not next_t then
      -- Bare single word (e.g. `ada` or `enterprise`) -> not a SQL predicate
      return nil, "Expected operator after " .. col_name
    end

    -- Check for `IS [NOT] NULL`
    if next_t.kind == "kw" and next_t.value == "IS" then
      saw_predicate_syntax = true
      consume()
      local negated = false
      if peek() and peek().kind == "kw" and peek().value == "NOT" then
        negated = true
        consume()
      end
      if not peek() or peek().kind ~= "kw" or peek().value ~= "NULL" then
        return nil, "Expected NULL after IS"
      end
      consume()
      if not col_idx then
        return nil, string.format("Unknown column %q", col_name)
      end
      return { kind = "is_null", col_idx = col_idx, negated = negated }, nil
    end

    -- Optional `NOT` before `IN` / `LIKE` / `ILIKE` / `BETWEEN`
    local negated = false
    if next_t.kind == "kw" and next_t.value == "NOT" then
      saw_predicate_syntax = true
      negated = true
      consume()
      next_t = peek()
      if not next_t then
        return nil, "Expected IN, LIKE, ILIKE, or BETWEEN after NOT"
      end
    end

    -- `[NOT] IN (v1, v2, ...)`
    if next_t.kind == "kw" and next_t.value == "IN" then
      saw_predicate_syntax = true
      consume()
      if not peek() or peek().kind ~= "lparen" then
        return nil, "Expected '(' after IN"
      end
      consume()
      local vals = {}
      while true do
        local v, verr = expect_value()
        if verr then
          return nil, verr
        end
        vals[#vals + 1] = v
        if peek() and peek().kind == "comma" then
          consume()
        else
          break
        end
      end
      if not peek() or peek().kind ~= "rparen" then
        return nil, "Expected ')' to close IN list"
      end
      consume()
      if not col_idx then
        return nil, string.format("Unknown column %q", col_name)
      end
      return { kind = "in", col_idx = col_idx, values = vals, negated = negated }, nil
    end

    -- `[NOT] BETWEEN v1 AND v2`
    if next_t.kind == "kw" and next_t.value == "BETWEEN" then
      saw_predicate_syntax = true
      consume()
      local low, lerr = expect_value()
      if lerr then
        return nil, lerr
      end
      if not peek() or peek().kind ~= "kw" or peek().value ~= "AND" then
        return nil, "Expected AND in BETWEEN predicate"
      end
      consume()
      local high, herr = expect_value()
      if herr then
        return nil, herr
      end
      if not col_idx then
        return nil, string.format("Unknown column %q", col_name)
      end
      return { kind = "between", col_idx = col_idx, low = low, high = high, negated = negated }, nil
    end

    -- `[NOT] LIKE / ILIKE pattern`
    if next_t.kind == "kw" and (next_t.value == "LIKE" or next_t.value == "ILIKE") then
      saw_predicate_syntax = true
      consume()
      local pat_val, perr = expect_value()
      if perr then
        return nil, perr
      end
      if not col_idx then
        return nil, string.format("Unknown column %q", col_name)
      end
      return {
        kind = "like",
        col_idx = col_idx,
        lua_pat = sql_like_to_lua(pat_val.lower),
        case_sensitive = false,
        negated = negated,
      }, nil
    end

    if negated then
      return nil, "Expected IN, LIKE, ILIKE, or BETWEEN after NOT"
    end

    -- Comparison operators: `=`, `!=`, `<>`, `<`, `<=`, `>`, `>=`, `~`, `!~`
    if next_t.kind == "op" then
      saw_predicate_syntax = true
      local op = consume().value
      local val, verr = expect_value()
      if verr then
        return nil, verr
      end
      if not col_idx then
        return nil, string.format("Unknown column %q", col_name)
      end
      return { kind = "cmp", col_idx = col_idx, op = op, val = val }, nil
    end

    return nil, "Expected operator after " .. col_name
  end

  local ast, err = parse_or()
  if err then
    return nil, err, saw_predicate_syntax
  end
  if pos <= n then
    return nil, "Unexpected token near " .. tostring(tokens[pos].value), saw_predicate_syntax
  end
  return ast, nil, saw_predicate_syntax
end

local function substring_matcher(text)
  local needle = text:lower()
  return function(row)
    for _, cell in ipairs(row) do
      local txt = (cell and not cell.is_null) and tostring(cell.text or ""):lower() or "null"
      if txt:find(needle, 1, true) then
        return true
      end
    end
    return false
  end
end

local function referenced_columns(node, columns)
  if node.col_idx then columns[node.col_idx] = true end
  if node.left then referenced_columns(node.left, columns) end
  if node.right then referenced_columns(node.right, columns) end
  if node.expr then referenced_columns(node.expr, columns) end
  return columns
end

---Compile a filter string against `columns`.
---Returns `{ fn = fun(row): boolean, mode = "none"|"sql"|"text", warning = string|nil }`.
---@param raw_text string|nil
---@param columns table[]|nil
---@return { fn: fun(row: table[]): boolean, mode: string, warning: string|nil }
function M.compile(raw_text, columns)
  local text = vim.trim(raw_text or "")
  if text == "" then
    return {
      fn = function()
        return true
      end,
      mode = "none",
      warning = nil,
    }
  end

  local col_map = {}
  local col_names = {}
  for i, col in ipairs(columns or {}) do
    if col and col.name then
      col_map[tostring(col.name):lower()] = i
      col_names[#col_names + 1] = tostring(col.name)
    end
  end

  local tokens, tok_err = tokenize(text)
  if tokens and #tokens > 0 then
    local ast, parse_err, looks_like_pred = parse_predicate_tokens(tokens, col_map)
    if ast then
      return {
        fn = function(row)
          return eval_ast(ast, row)
        end,
        mode = "sql",
        warning = nil,
        columns = referenced_columns(ast, {}),
      }
    end
    if looks_like_pred and parse_err then
      local hint = parse_err
      if parse_err:find("Unknown column", 1, true) and #col_names > 0 then
        hint = string.format("%s (columns: %s)", parse_err, table.concat(col_names, ", "))
      end
      return {
        fn = substring_matcher(text),
        mode = "text",
        warning = hint,
      }
    end
  elseif tok_err then
    return {
      fn = substring_matcher(text),
      mode = "text",
      warning = tok_err,
    }
  end

  -- Plain substring search across every column in the row.
  return {
    fn = substring_matcher(text),
    mode = "text",
    warning = nil,
  }
end

---Filter a list of rows using `raw_text` and `columns`.
---@param rows table[][]
---@param columns table[]
---@param raw_text string|nil
---@return table[][], string mode, string|nil warning, table<integer, boolean>|nil filtered_columns
function M.apply(rows, columns, raw_text)
  local compiled = M.compile(raw_text, columns)
  if not rows or #rows == 0 then
    return {}, compiled.mode, compiled.warning, compiled.columns
  end
  if compiled.mode == "none" then
    local copy = {}
    for i, r in ipairs(rows) do
      copy[i] = r
    end
    return copy, "none", nil
  end
  local out = {}
  for _, row in ipairs(rows) do
    if compiled.fn(row) then
      out[#out + 1] = row
    end
  end
  return out, compiled.mode, compiled.warning, compiled.columns
end

return M
