local names = require("qaero.integrations.sql_names")
local icons = require("qaero.ui.icons")

local M = {}

local relation_after = {
  SELECT = "FROM", DELETE = "FROM", INSERT = "INTO", MERGE = "INTO",
}

local function word(token)
  return token and token.identifier and not token.quoted and token.text:upper() or ""
end

local function relation_name(sql, tokens, idx, allow_call)
  if word(tokens[idx]) == "ONLY" then idx = idx + 1 end
  if not tokens[idx] or not tokens[idx].identifier then return nil end
  local parts = {}
  while tokens[idx] and tokens[idx].identifier do
    local token = tokens[idx]
    parts[#parts + 1] = sql:sub(token.first, token.last)
    idx = idx + 1
    if not tokens[idx] or tokens[idx].identifier or tokens[idx].text ~= "." then break end
    if not tokens[idx + 1] or not tokens[idx + 1].identifier then return nil end
    idx = idx + 1
  end
  if not allow_call and tokens[idx] and not tokens[idx].identifier and tokens[idx].text == "(" then return nil end
  return table.concat(parts, ".")
end

function M.sql(sql)
  sql = sql or ""
  local tokens = names.tokens(sql)
  local code = {}
  local end_pos = #sql
  for _, token in ipairs(tokens) do
    if token.identifier or token.text ~= " " then
      if not token.identifier and token.text == ";" then
        if #code > 0 then
          end_pos = token.last - 1
          break
        end
      else
        code[#code + 1] = token
      end
    end
  end
  local statement_at = 1
  if word(code[1]) == "WITH" then
    local depth = 0
    for idx = 2, #code do
      local token = code[idx]
      local kind = word(token)
      if depth == 0 and (relation_after[kind] or kind == "UPDATE") then
        statement_at = idx
        break
      elseif not token.identifier and token.text == "(" then
        depth = depth + 1
      elseif not token.identifier and token.text == ")" then
        depth = math.max(0, depth - 1)
      end
    end
  end
  local statement = word(code[statement_at])
  if statement == "" then return "SQL", "" end

  local relation
  local marker = relation_after[statement]
  if marker then
    local depth = 0
    for i = statement_at + 1, #code do
      local token = code[i]
      if token.identifier then
        if depth == 0 and word(token) == marker then
          relation = relation_name(sql, code, i + 1, statement == "INSERT")
          break
        end
      elseif token.text == "(" then
        depth = depth + 1
      elseif token.text == ")" then
        depth = math.max(0, depth - 1)
      end
    end
  elseif statement == "UPDATE" or statement == "PRAGMA" then
    relation = relation_name(sql, code, statement_at + 1, statement == "PRAGMA")
  elseif statement == "TRUNCATE" then
    relation = relation_name(sql, code, word(code[2]) == "TABLE" and 3 or 2)
  end

  local preview = vim.trim(sql:sub(code[1].first, end_pos):gsub("%s+", " "))
  return relation and (statement .. " · " .. relation) or statement, preview
end

function M.status(status, favorite)
  if status == "error" then return icons.get("err"), "QaeroStatusError" end
  if status == "canceled" then return icons.get("canceled"), "QaeroStatusWarning" end
  if favorite then return icons.get("star"), "QaeroStatusWarning" end
  if status == "ok" then return icons.get("ok"), "QaeroStatusSuccess" end
  return icons.get("history"), "QaeroHint"
end

function M.execution(entry)
  local elapsed = string.format("%d ms", entry.duration_ms or 0)
  if entry.status == "error" then return elapsed .. " · Failed" end
  if entry.status == "canceled" then return elapsed .. " · Canceled" end
  if entry.status == "ok" then
    local rows = entry.rows_affected or entry.rows or 0
    return string.format("%s · %d %s", elapsed, rows, rows == 1 and "row" or "rows")
  end
  return ""
end

return M
