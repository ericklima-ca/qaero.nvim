-- Optional schema-aware nvim-cmp completion source for bound Qaero SQL buffers.
-- Uses cached metadata from qaero-engine (never blocks Neovim's UI loop; zero hard dependency on nvim-cmp).

local rpc = require("qaero.rpc.client")
local connections = require("qaero.connections")

local M = {}

local cache = {
  -- conn_id -> { tables = TableSummary[], schemas = { [schema] = true }, columns = { ["schema.table"] = ColumnNode[] }, fetching = {} }
  by_conn = {},
}

local function ensure_conn_cache(conn_id)
  local c = cache.by_conn[conn_id]
  if not c then
    c = { tables = {}, schemas = {}, columns = {}, fetching = {}, loaded_tables = false }
    cache.by_conn[conn_id] = c
  end
  return c
end

local function fetch_tables_async(conn_id, cb)
  local c = ensure_conn_cache(conn_id)
  if c.loaded_tables or c.fetching["__tables"] then
    if cb then
      cb()
    end
    return
  end
  c.fetching["__tables"] = true
  rpc.request("metadata.find_tables", {
    connection_id = conn_id,
    pattern = "",
    include_system = false,
    limit = 300,
  }, function(err, res)
    c.fetching["__tables"] = nil
    if not err and res and type(res.tables) == "table" then
      c.tables = res.tables
      c.schemas = {}
      for _, t in ipairs(c.tables) do
        if t.schema then
          c.schemas[t.schema] = true
        end
      end
      c.loaded_tables = true
    end
    if cb then
      cb()
    end
  end)
end

local function fetch_columns_async(conn_id, schema, table_name, cb)
  local c = ensure_conn_cache(conn_id)
  local key = (schema or "public") .. "." .. table_name
  if c.columns[key] or c.fetching[key] then
    if cb then
      cb()
    end
    return
  end
  c.fetching[key] = true
  rpc.request("metadata.list", {
    connection_id = conn_id,
    kind = "columns",
    schema = schema or "public",
    parent = table_name,
  }, function(err, res)
    c.fetching[key] = nil
    if not err and res and type(res.objects) == "table" then
      c.columns[key] = res.objects
    end
    if cb then
      cb()
    end
  end)
end

---Extract simple `FROM/JOIN [schema.]table [AS] alias` mappings from SQL buffer lines.
---@param sql string
---@return table<string, { schema: string, table: string }>
function M.extract_table_aliases(sql)
  local aliases = {}
  local keywords = {
    WHERE = true,
    JOIN = true,
    LEFT = true,
    RIGHT = true,
    INNER = true,
    OUTER = true,
    CROSS = true,
    FULL = true,
    NATURAL = true,
    LATERAL = true,
    ON = true,
    USING = true,
    GROUP = true,
    ORDER = true,
    LIMIT = true,
    OFFSET = true,
    FETCH = true,
    SET = true,
    VALUES = true,
    UNION = true,
    INTERSECT = true,
    EXCEPT = true,
    HAVING = true,
    WINDOW = true,
    RETURNING = true,
    SELECT = true,
    FROM = true,
    INTO = true,
    UPDATE = true,
    DELETE = true,
    WITH = true,
    AS = true,
  }

  -- Strip comments and single-quoted literals so keywords inside them are ignored.
  local cleaned = (sql or "")
    :gsub("%-%-[^\n]*", " ")
    :gsub("/%*.-%*/", " ")
    :gsub("''", " ")
    :gsub("'[^']*'", " ")

  local tokens = {}
  local i = 1
  local n = #cleaned
  while i <= n do
    local ch = cleaned:sub(i, i)
    if ch:match("%s") then
      i = i + 1
    elseif ch == "," or ch == ";" or ch == "(" or ch == ")" then
      tokens[#tokens + 1] = ch
      i = i + 1
    elseif ch:match('[%w_"]') then
      local s, e = cleaned:find('[%w_\"%.]+', i)
      if s then
        tokens[#tokens + 1] = cleaned:sub(s, e)
        i = e + 1
      else
        i = i + 1
      end
    else
      i = i + 1
    end
  end

  local function is_ident(tok)
    return tok ~= nil and tok ~= "," and tok ~= ";" and tok ~= "(" and tok ~= ")" and tok:match('^[%a_"]') ~= nil
  end

  local function register_rel(rel, alias)
    local clean = rel:gsub('"', ""):gsub("`", "")
    local parts = {}
    for p in clean:gmatch("[^%.]+") do
      parts[#parts + 1] = p
    end
    if #parts == 0 then
      return
    end
    local sch, tbl
    if #parts >= 2 then
      sch = parts[#parts - 1]
      tbl = parts[#parts]
    else
      sch = nil -- resolved dynamically against cached schemas (public for PG, main for SQLite)
      tbl = parts[1]
    end
    aliases[tbl:lower()] = { schema = sch, table = tbl }
    if alias then
      local clean_alias = alias:gsub('"', ""):gsub("`", "")
      if clean_alias ~= "" then
        aliases[clean_alias:lower()] = { schema = sch, table = tbl }
      end
    end
  end

  local idx = 1
  local total = #tokens
  while idx <= total do
    local u = tokens[idx]:upper()
    if u == "FROM" or u == "JOIN" or u == "UPDATE" or u == "INTO" then
      idx = idx + 1
      -- Loop handles comma-separated relations after FROM (e.g., FROM orders o, customers c)
      while idx <= total do
        if tokens[idx]:upper() == "ONLY" then
          idx = idx + 1
        end
        local rel = tokens[idx]
        if not is_ident(rel) or keywords[rel:upper()] then
          break
        end
        idx = idx + 1
        local alias = nil
        if idx <= total and tokens[idx]:upper() == "AS" then
          if idx + 1 <= total and is_ident(tokens[idx + 1]) then
            alias = tokens[idx + 1]
            idx = idx + 2
          else
            idx = idx + 1
          end
        elseif idx <= total and is_ident(tokens[idx]) and not keywords[tokens[idx]:upper()] then
          alias = tokens[idx]
          idx = idx + 1
        end
        register_rel(rel, alias)
        if u == "FROM" and idx <= total and tokens[idx] == "," then
          idx = idx + 1
        else
          break
        end
      end
    else
      idx = idx + 1
    end
  end

  return aliases
end

---Build completion items purely from cached metadata + cursor line context (also unit-testable!).
---@param conn_cache table
---@param line_before_cursor string
---@param full_sql string
---@return table[], table|nil pending_col_fetch { schema, table }
function M.build_candidates(conn_cache, line_before_cursor, full_sql)
  local items = {}
  local pending_col = nil

  -- 1. Dot-qualified completion: `<prefix>.<partial>` (either schema.table or alias.column)
  local qualifier = line_before_cursor:match("([%w_]+)%.([%w_]*)$")
  if qualifier then
    local qlow = qualifier:lower()

    -- Check if qualifier matches a known schema -> complete its tables/views
    if conn_cache.schemas[qualifier] or conn_cache.schemas[qlow] then
      for _, t in ipairs(conn_cache.tables or {}) do
        if t.schema and t.schema:lower() == qlow then
          items[#items + 1] = {
            label = t.name,
            kind = 7, -- Class
            detail = string.format("[%s] %s.%s", t.kind or "table", t.schema, t.name),
          }
        end
      end
      if #items > 0 then
        return items, nil
      end
    end

    -- Check if qualifier matches a table or alias referenced in the query -> complete its columns!
    local aliases = M.extract_table_aliases(full_sql or "")
    local ref = aliases[qlow]
    if not ref then
      for _, t in ipairs(conn_cache.tables or {}) do
        if t.name and t.name:lower() == qlow then
          ref = { schema = t.schema or "public", table = t.name }
          break
        end
      end
    end

    local function resolve_ref_schema(ref)
      if ref.schema and ref.schema ~= "" then
        return ref
      end
      local tlow = ref.table:lower()
      for _, t in ipairs(conn_cache.tables or {}) do
        if t.name and t.name:lower() == tlow then
          return { schema = t.schema or "public", table = t.name }
        end
      end
      local fallback = conn_cache.schemas["main"] and "main" or "public"
      return { schema = fallback, table = ref.table }
    end

    if ref then
      ref = resolve_ref_schema(ref)
      local key = ref.schema .. "." .. ref.table
      local cols = conn_cache.columns[key]
      if cols then
        for _, col in ipairs(cols) do
          local extra = col.extra or {}
          local pk = extra.primary_key and " [PK]" or ""
          items[#items + 1] = {
            label = col.name,
            kind = 5, -- Field
            detail = (extra.data_type or "column") .. pk,
          }
        end
      else
        pending_col = ref
      end
      return items, pending_col
    end
  end

  -- 2. General completion: schemas, schema.table, and cached columns for tables referenced in query
  for sch, _ in pairs(conn_cache.schemas or {}) do
    items[#items + 1] = {
      label = sch,
      kind = 9, -- Module
      detail = "schema",
    }
  end
  for _, t in ipairs(conn_cache.tables or {}) do
    local est = t.row_estimate ~= nil and string.format(" (~%d rows)", t.row_estimate) or ""
    local tbl_label = (t.schema and t.schema ~= "" and t.schema ~= "main") and (t.schema .. "." .. t.name) or t.name
    items[#items + 1] = {
      label = tbl_label,
      filterText = t.name .. " " .. (t.schema or ""),
      kind = 7, -- Class
      detail = string.format("[%s]%s", t.kind or "table", est),
    }
  end

  local aliases = M.extract_table_aliases(full_sql or "")
  local seen_cols = {}
  for _, raw_ref in pairs(aliases) do
    local ref = raw_ref
    if not ref.schema or ref.schema == "" then
      local tlow = ref.table:lower()
      local matched = nil
      for _, t in ipairs(conn_cache.tables or {}) do
        if t.name and t.name:lower() == tlow then
          matched = { schema = t.schema or "public", table = t.name }
          break
        end
      end
      ref = matched or { schema = conn_cache.schemas["main"] and "main" or "public", table = ref.table }
    end
    local key = ref.schema .. "." .. ref.table
    local cols = conn_cache.columns[key]
    if cols then
      for _, col in ipairs(cols) do
        if not seen_cols[col.name] then
          seen_cols[col.name] = true
          local extra = col.extra or {}
          items[#items + 1] = {
            label = col.name,
            kind = 5, -- Field
            detail = string.format("%s.%s (%s)", ref.table, col.name, extra.data_type or "?"),
          }
        end
      end
    elseif not pending_col then
      pending_col = ref
    end
  end

  return items, pending_col
end

local source = {}

function source:is_available()
  local buf = vim.api.nvim_get_current_buf()
  if vim.bo[buf].filetype ~= "sql" then
    return false
  end
  local prof = connections.get_buffer_profile(buf)
  if not prof then
    return false
  end
  local entry = connections.get_active(prof)
  return entry ~= nil and entry.state == "connected"
end

function source:get_trigger_characters()
  return { "." }
end

function source:get_debug_name()
  return "qaero"
end

function source:complete(params, callback)
  local buf = vim.api.nvim_get_current_buf()
  local prof = connections.get_buffer_profile(buf)
  local entry = prof and connections.get_active(prof)
  if not entry or entry.state ~= "connected" then
    callback({ items = {}, isIncomplete = false })
    return
  end

  local conn_id = entry.connection_id
  local c = ensure_conn_cache(conn_id)
  local line_before = (params.context and params.context.cursor_before_line) or ""
  local full_sql = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")

  if not c.loaded_tables then
    fetch_tables_async(conn_id, function()
      local items, pending_col = M.build_candidates(c, line_before, full_sql)
      if pending_col then
        fetch_columns_async(conn_id, pending_col.schema, pending_col.table, function()
          local items2 = M.build_candidates(c, line_before, full_sql)
          callback({ items = items2, isIncomplete = false })
        end)
      else
        callback({ items = items, isIncomplete = false })
      end
    end)
    return
  end

  local items, pending_col = M.build_candidates(c, line_before, full_sql)
  if pending_col then
    fetch_columns_async(conn_id, pending_col.schema, pending_col.table, function()
      local items2 = M.build_candidates(c, line_before, full_sql)
      callback({ items = items2, isIncomplete = false })
    end)
    return
  end

  callback({ items = items, isIncomplete = false })
end

local registered = false

---Register the Qaero completion source with nvim-cmp if installed.
---@return boolean
function M.register()
  if registered then
    return true
  end
  local ok, cmp = pcall(require, "cmp")
  if not ok or not cmp or not cmp.register_source then
    return false
  end
  cmp.register_source("qaero", source)
  registered = true
  return true
end

---Invalidate cached completion metadata for a connection.
---@param conn_id string|nil
function M.invalidate(conn_id)
  if conn_id then
    cache.by_conn[conn_id] = nil
  else
    cache.by_conn = {}
  end
end

return M
