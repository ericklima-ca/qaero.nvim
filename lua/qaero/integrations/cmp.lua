-- Cached database metadata shared by nvim-cmp and blink.cmp.
local rpc = require("qaero.rpc.client")
local connections = require("qaero.connections")
local names = require("qaero.integrations.sql_names")

local M = {}
local TABLE_LIMIT = 300
local CACHE_MS = 60000
local cache = setmetatable({}, { __mode = "k" })

local function connection(buf)
  if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].filetype ~= "sql" then
    return nil
  end
  local profile = connections.get_buffer_profile(buf)
  local entry = profile and connections.get_active(profile)
  return entry and entry.state == "connected" and entry or nil
end

function M.is_available(buf)
  return connection(buf) ~= nil
end

local function quote(name, delimiter)
  return delimiter .. name:gsub(delimiter, delimiter .. delimiter) .. delimiter
end

local function find_name(objects, token, postgres)
  if not token then
    return nil
  end
  local name = names.lookup_key(token, postgres)
  for _, object in ipairs(objects) do
    if object.name == name then
      return object.name
    end
  end
  if not postgres then
    for _, object in ipairs(objects) do
      if object.name:lower() == name then
        return object.name
      end
    end
  end
end

local function build_candidates(entry, context, aliases, read)
  local summary = entry.summary or {}
  local capabilities = entry.capabilities or {}
  local driver = summary.driver
  local postgres = driver == "postgres"
  local sqlite = driver == "sqlite"
  local multi_catalog = capabilities.catalogs or driver == "databricks"
  local default_catalog = multi_catalog and summary.catalog or nil
  local default_schema = summary.schema or (sqlite and "main") or (postgres and "public")
  local delimiter = driver == "databricks" and "`" or '"'
  local qualifiers = context.qualifiers
  local first = qualifiers[1]
  local items, seen = {}, {}
  local incomplete, filtered = false, false

  local function list(kind, catalog, schema, parent)
    return read("metadata.list", {
      kind = kind,
      catalog = multi_catalog and catalog or nil,
      schema = schema,
      parent = parent,
      include_system = sqlite and kind == "schemas" or nil,
    }, "objects")
  end

  local function tables(pattern)
    return read("metadata.find_tables", { pattern = pattern, limit = TABLE_LIMIT }, "tables")
  end

  local function add(path, kind, detail)
    local label = table.concat(path, ".")
    local insert = {}
    for i, component in ipairs(path) do
      insert[i] = quote(component, delimiter)
    end
    local insert_text = table.concat(insert, ".")
    if not seen[insert_text] then
      seen[insert_text] = true
      items[#items + 1] = {
        label = label,
        kind = kind,
        detail = detail,
        insertText = insert_text,
        filterText = context.partial.quoted and insert_text or (path[#path] .. " " .. label),
      }
    end
  end

  local function add_schemas(schemas)
    for _, schema in ipairs(schemas) do
      add({ schema.name }, 9, "schema")
    end
  end

  local function add_relations(catalog, schema)
    local kinds = { "tables" }
    if capabilities.views ~= false then
      kinds[#kinds + 1] = "views"
    end
    if capabilities.materialized_views then
      kinds[#kinds + 1] = "materialized_views"
    end
    for _, kind in ipairs(kinds) do
      for _, object in ipairs(list(kind, catalog, schema)) do
        add({ object.name }, 7, (object.kind or "table") .. " · " .. schema)
      end
    end
  end

  local function catalogs()
    if multi_catalog then
      return list("catalogs")
    end
    if postgres and summary.database and summary.database ~= "" then
      return { { name = summary.database } }
    end
    return {}
  end

  local function identifier(token)
    return postgres and not token.quoted and token.text:lower() or token.text
  end

  local function add_columns(path)
    local name = identifier(path[#path])
    local schema = path[#path - 1] and identifier(path[#path - 1]) or nil
    local catalog = path[#path - 2] and identifier(path[#path - 2]) or nil
    if catalog and not multi_catalog and (not postgres or catalog ~= summary.database) then
      return
    end
    if not schema then
      local fallback
      local matches, loaded = tables(name)
      if not loaded then
        return
      end
      for _, relation in ipairs(matches) do
        if (postgres and relation.name == name) or (not postgres and relation.name:lower() == name:lower()) then
          fallback = fallback or relation
          if relation.schema == default_schema and (not default_catalog or not relation.catalog or relation.catalog == default_catalog) then
            fallback = relation
            break
          end
        end
      end
      if fallback then
        schema, catalog, name = fallback.schema, fallback.catalog, fallback.name
      end
    end
    for _, column in ipairs(list("columns", catalog or default_catalog, schema or default_schema, name)) do
      local extra = column.extra or {}
      local detail = extra.data_type or "column"
      add({ column.name }, 5, detail .. (extra.primary_key and " [PK]" or ""))
    end
  end

  if #qualifiers == 0 then
    for _, catalog in ipairs(catalogs()) do
      add({ catalog.name }, 9, postgres and "database" or "catalog")
    end
    add_schemas(list("schemas", default_catalog))
    local relations = tables("")
    if #relations >= TABLE_LIMIT then
      local partial = context.partial.text
      if #partial >= 2 then
        relations = tables(partial)
        filtered = true
      end
      incomplete = #relations >= TABLE_LIMIT
    end
    for _, relation in ipairs(relations) do
      local catalog, schema = relation.catalog, relation.schema
      local path = {}
      if multi_catalog and (catalog or default_catalog) then
        path[#path + 1] = catalog or default_catalog
      end
      if schema and schema ~= "" and not (sqlite and schema == "main") then
        path[#path + 1] = schema
      end
      path[#path + 1] = relation.name
      add(path, 7, relation.kind or "table")
    end
    if not context.relation then
      local paths = {}
      for _, path in pairs(aliases) do
        if not paths[path] then
          paths[path] = true
          add_columns(path)
        end
      end
    end
  elseif #qualifiers == 1 then
    local alias = aliases[names.lookup_key(first, postgres)]
    if alias and not context.relation then
      add_columns(alias)
    else
      local catalog = find_name(catalogs(), first, postgres)
      if catalog then
        add_schemas(list("schemas", catalog))
      end
      local schema = find_name(list("schemas", default_catalog), first, postgres)
      if schema then
        add_relations(default_catalog, schema)
      elseif not catalog and not context.relation and not alias then
        local name = find_name(tables(identifier(first)), first, postgres)
        if name then
          add_columns({ first })
        end
      end
    end
  elseif #qualifiers == 2 then
    local catalog = find_name(catalogs(), first, postgres)
    if catalog then
      local schema = find_name(list("schemas", catalog), qualifiers[2], postgres)
      if schema then
        add_relations(catalog, schema)
      end
    elseif not context.relation then
      add_columns(qualifiers)
    end
  elseif #qualifiers == 3 and not context.relation then
    add_columns(qualifiers)
  end
  return items, incomplete, filtered
end

local function load(entry, state, key, request, done)
  if state.pending[key] then
    table.insert(state.pending[key], done)
    return
  end
  state.pending[key] = { done }
  request.params.connection_id = entry.connection_id
  rpc.request(request.method, request.params, function(err, response)
    local value = not err and response and response[request.field]
    state.data[key] = type(value) == "table" and value or {}
    local waiters = state.pending[key]
    state.pending[key] = nil
    for _, waiter in ipairs(waiters) do
      waiter()
    end
  end)
end

function M.complete(buf, row, line, col, callback)
  local entry = connection(buf)
  if not entry then
    callback({}, false, false)
    return
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local earlier = row > 0 and (table.concat(lines, "\n", 1, row) .. "\n") or ""
  local before = line:sub(1, col)
  local context = names.at_cursor(earlier .. before)
  if not context or context.partial.first <= #earlier then
    callback({}, false, false)
    return
  end
  local first = context.partial.first - #earlier

  local state = cache[entry]
  local now = vim.uv.now()
  if not state or now >= state.expires then
    state = { data = {}, pending = {}, expires = now + CACHE_MS }
    cache[entry] = state
  end

  local sql = table.concat(lines, "\n")
  local aliases = names.table_aliases(sql, entry.summary and entry.summary.driver == "postgres")
  local function complete()
    if connection(buf) ~= entry or cache[entry] ~= state then
      callback({}, false, false)
      return
    end
    local requests = {}
    local items, incomplete, filtered = build_candidates(entry, context, aliases, function(method, params, field)
      local key = table.concat({
        method, params.kind or "", params.catalog or "", params.schema or "", params.parent or "", params.pattern or "",
      }, "\0")
      if state.data[key] then
        return state.data[key], true
      end
      requests[key] = { method = method, params = params, field = field }
      return {}, false
    end)

    local count = vim.tbl_count(requests)
    if count == 0 then
      local last = col
      if context.partial.quoted and not context.partial.closed
          and line:sub(col + 1, col + 1) == line:sub(first, first) then
        last = last + 1
      end
      for _, item in ipairs(items) do
        item.textEdit = {
          newText = item.insertText,
          range = {
            start = { line = row, character = first - 1 },
            ["end"] = { line = row, character = last },
          },
        }
      end
      callback(items, incomplete, filtered)
      return
    end
    for key, request in pairs(requests) do
      load(entry, state, key, request, function()
        count = count - 1
        if count == 0 then
          complete()
        end
      end)
    end
  end
  complete()
end

local source = {}

function source:is_available()
  return M.is_available(vim.api.nvim_get_current_buf())
end

function source:get_trigger_characters()
  return { ".", " " }
end

function source:get_position_encoding_kind()
  return "utf-8"
end

function source:get_debug_name()
  return "qaero"
end

function source:complete(params, callback)
  local ctx = params.context
  local line = ctx.cursor_line
  M.complete(ctx.bufnr, ctx.cursor.row - 1, line, #ctx.cursor_before_line, function(items, incomplete, filtered)
    callback({ items = items, isIncomplete = incomplete or filtered })
  end)
end

local registered = false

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

function M.invalidate(conn_id)
  for entry in pairs(cache) do
    if not conn_id or entry.connection_id == conn_id then
      cache[entry] = nil
    end
  end
end

return M
