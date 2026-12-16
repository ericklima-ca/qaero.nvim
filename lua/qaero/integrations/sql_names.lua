local M = {}

local keywords = {}
for word in ([[
  AS CROSS DELETE EXCEPT FETCH FROM FULL GROUP HAVING INNER INSERT INTERSECT INTO JOIN
  LATERAL LEFT LIMIT MERGE NATURAL OFFSET ON ORDER OUTER RETURNING RIGHT SELECT SET
  UNION UPDATE USING VALUES WHERE WINDOW WITH
]]):gmatch("%u+") do
  keywords[word] = true
end

local function tokenize(sql)
  local tokens = {}
  local i = 1
  while i <= #sql do
    local ch = sql:sub(i, i)
    local pair = sql:sub(i, i + 1)
    if pair == "--" or pair == "/*" then
      local last
      if pair == "--" then
        last = sql:find("\n", i + 2, true)
      else
        local depth, offset = 1, i + 2
        while depth > 0 do
          local first, stop = sql:find("[*/][*/]", offset)
          if not stop then break end
          local marker = sql:sub(first, stop)
          if marker == "/*" then depth = depth + 1 end
          if marker == "*/" then depth = depth - 1 end
          offset = (marker == "/*" or marker == "*/") and stop + 1 or first + 1
          if depth == 0 then last = stop end
        end
      end
      if not last then
        return tokens, false
      end
      tokens[#tokens + 1] = { text = " " }
      i = last + 1
    elseif ch == "'" or ch == '"' or ch == "`" then
      local first = i
      local parts = {}
      local closed = false
      i = i + 1
      while i <= #sql do
        local next_quote = sql:find(ch, i, true)
        if not next_quote then
          parts[#parts + 1] = sql:sub(i)
          i = #sql + 1
        else
          parts[#parts + 1] = sql:sub(i, next_quote - 1)
          if sql:sub(next_quote + 1, next_quote + 1) == ch then
            parts[#parts + 1] = ch
            i = next_quote + 2
          else
            i = next_quote + 1
            closed = true
            break
          end
        end
      end
      if ch == "'" and not closed then
        return tokens, false
      end
      tokens[#tokens + 1] = {
        text = ch == "'" and " " or table.concat(parts),
        identifier = ch ~= "'",
        quoted = ch ~= "'",
        closed = closed,
        first = first,
        last = i - 1,
      }
    elseif ch:match("[%w_$\128-\255]") then
      local _, last = sql:find("[%w_$\128-\255]+", i)
      tokens[#tokens + 1] = { text = sql:sub(i, last), identifier = true, first = i, last = last }
      i = last + 1
    else
      if not ch:match("%s") then
        tokens[#tokens + 1] = { text = ch, last = i }
      end
      i = i + 1
    end
  end
  return tokens, true
end

M.tokens = tokenize

local function keyword(token)
  return token and token.identifier and not token.quoted and token.text:upper() or ""
end

local function identifier(token)
  return token and token.identifier and not keywords[keyword(token)]
end

local function after_relation_keyword(word)
  return word == "FROM" or word == "JOIN" or word == "INTO" or word == "UPDATE"
end

local relation_modifiers = {
  AS = true, LATERAL = true, NATURAL = true, LEFT = true, RIGHT = true,
  FULL = true, INNER = true, OUTER = true, CROSS = true,
}

local function relation_position(tokens, idx)
  local current = tokens[idx]
  local depth = 0
  for i = idx, 1, -1 do
    local token = tokens[i]
    local symbol = not token.identifier and token.text
    if symbol == ")" then
      depth = depth + 1
    elseif symbol == "(" then
      if depth == 0 then return nil end
      depth = depth - 1
    elseif depth == 0 then
      local word = keyword(token)
      if after_relation_keyword(word) then
        local modifier = keyword(current)
        local after_modifier = i == idx - 1 and (modifier == "ONLY" or modifier == "LATERAL")
        local after_comma = word == "FROM" and not current.identifier and current.text == ","
        if i == idx or after_modifier or after_comma then
          return "name"
        end
        return "done"
      end
      if symbol == ";" or (keywords[word] and not relation_modifiers[word]) then
        return nil
      end
    end
  end
end

function M.at_cursor(line)
  local tokens, complete = tokenize(line)
  if not complete then
    return nil
  end
  local idx = #tokens
  local partial = tokens[idx]
  if partial and partial.identifier and partial.last == #line then
    idx = idx - 1
  else
    partial = { text = "", first = #line + 1 }
  end

  local qualifiers = {}
  while tokens[idx] and tokens[idx].text == "." and not tokens[idx].identifier and identifier(tokens[idx - 1]) do
    table.insert(qualifiers, 1, tokens[idx - 1])
    idx = idx - 2
  end
  local position = relation_position(tokens, idx)
  if position == "done" then
    return nil
  end
  return {
    qualifiers = qualifiers,
    partial = partial,
    relation = position == "name",
  }
end

function M.lookup_key(token, postgres)
  return postgres and token.quoted and token.text or token.text:lower()
end

function M.table_aliases(sql, postgres)
  local tokens = tokenize(sql)
  local aliases = {}
  local i = 1
  while i <= #tokens do
    local word = keyword(tokens[i])
    i = i + 1
    if after_relation_keyword(word) then
      while identifier(tokens[i]) do
        if keyword(tokens[i]) == "ONLY" then
          i = i + 1
        end
        if not identifier(tokens[i]) then
          break
        end
        local path = { tokens[i] }
        i = i + 1
        while tokens[i] and not tokens[i].identifier and tokens[i].text == "." and identifier(tokens[i + 1]) do
          path[#path + 1] = tokens[i + 1]
          i = i + 2
        end
        if keyword(tokens[i]) == "AS" then
          i = i + 1
        end
        local name = path[#path]
        aliases[M.lookup_key(name, postgres)] = path
        if identifier(tokens[i]) then
          aliases[M.lookup_key(tokens[i], postgres)] = path
          i = i + 1
        end
        if word ~= "FROM" or not tokens[i] or tokens[i].text ~= "," or tokens[i].identifier then
          break
        end
        i = i + 1
      end
    end
  end
  return aliases
end

return M
