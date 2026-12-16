local rpc = require("qaero.rpc.client")
local security = require("qaero.security")
local store = require("qaero.connections.store")

local M = {}

---@type table<string, {connection_id: string, summary: table, capabilities: table, state: string}>
local active = {}
---@type string|nil
local default_profile = nil
local change_listeners = {}

local function notify_change()
  for _, fn in ipairs(change_listeners) do
    pcall(fn)
  end
end

store.on_change(function()
  notify_change()
end)

rpc.on_notification("connection.warning", function(params)
  vim.notify("Qaero: " .. params.message, vim.log.levels.WARN)
end)

---Register a listener called whenever connection or profile states change.
---@param fn fun()
function M.on_change(fn)
  table.insert(change_listeners, fn)
end

-- Mark active connections uncertain when engine crashes unexpectedly.
rpc.on_crash(function(code, stderr)
  local had_active = false
  for _, entry in pairs(active) do
    if entry.state == "connected" then
      entry.state = "uncertain"
      had_active = true
    end
  end
  if had_active then
    local detail = (#stderr > 0) and (" (" .. stderr[#stderr] .. ")") or ""
    vim.schedule(function()
      vim.notify(
        string.format(
          "Qaero engine exited unexpectedly (code %d)%s. Active connections marked uncertain; reconnect explicitly with :QaeroConnect.",
          code,
          detail
        ),
        vim.log.levels.ERROR
      )
      notify_change()
    end)
  end
end)

---List all available profile names across config, user store, trusted project, and ephemeral sessions.
---@return string[]
function M.list_configured()
  return store.list_names()
end

---List currently active profile names sorted alphabetically.
---@return string[]
function M.list_active()
  local names = {}
  for name, entry in pairs(active) do
    if entry.state == "connected" then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  return names
end

---Get the active session entry for a profile name.
---@param profile_name string|nil
---@return table|nil
function M.get_active(profile_name)
  if not profile_name or profile_name == "" then
    return nil
  end
  return active[profile_name]
end

---Get the profile definition table for a profile name (across all layers).
---@param profile_name string|nil
---@return table|nil
function M.get_profile_config(profile_name)
  return store.get(profile_name)
end

---Get the default profile used only when creating a NEW scratchpad or when no buffer is bound.
---@return string|nil
function M.get_default_profile()
  return default_profile
end

---Explicitly bind a buffer to a connection profile (never affects other buffers).
---@param buf integer
---@param profile_name string
---@param schema string|nil
function M.bind_buffer(buf, profile_name, schema)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.b[buf].qaero_connection = profile_name
  if schema ~= nil then
    vim.b[buf].qaero_schema = schema
  end
  notify_change()
end

---Update or clear bindings across open buffers when a profile is renamed or deleted.
---Never touches buffers bound to any other profile.
---@param old_name string
---@param new_name string|nil nil clears stale bindings when deleted
function M.rebind_buffers(old_name, new_name)
  if not old_name or old_name == "" then
    return
  end
  local changed = false
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.b[buf].qaero_connection == old_name then
      vim.b[buf].qaero_connection = new_name
      changed = true
    end
  end
  if changed then
    notify_change()
  end
end

---Get the explicit connection profile bound to `buf`.
---Does NOT silently fall back to another window's selection if `buf` already has a binding.
---@param buf integer|nil
---@return string|nil
function M.get_buffer_profile(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  local bound = vim.b[buf].qaero_connection
  if bound and bound ~= "" then
    return bound
  end
  return nil
end

---Resolve connection info for executing from `buf`.
---@param buf integer|nil
---@return string|nil, table|nil
function M.resolve_for_buffer(buf)
  local prof = M.get_buffer_profile(buf)
  if prof then
    return prof, active[prof]
  end
  return nil, nil
end

---Format a clear human-readable context badge for winbar/statusline.
---Explicitly distinguishes profile alias, actual database/catalog name, and environment label.
---@param buf integer|nil
---@return string
function M.format_context(buf)
  local prof = M.get_buffer_profile(buf)
  if not prof then
    return "[No DB bound]"
  end
  local cfg = M.get_profile_config(prof) or {}
  local entry = active[prof]

  local db_name = nil
  if entry and entry.summary and entry.summary.database and entry.summary.database ~= "" then
    db_name = entry.summary.database
  elseif cfg.database and cfg.database ~= "" then
    db_name = cfg.database
  elseif cfg.path and cfg.path ~= "" then
    db_name = (cfg.path == ":memory:") and ":memory:" or vim.fn.fnamemodify(cfg.path, ":t")
  end

  local header = db_name and string.format("%s (db: %s)", prof, db_name) or prof
  local parts = { header }

  local env = (entry and entry.summary and entry.summary.environment) or cfg.environment or ""
  if env ~= "" then
    parts[#parts + 1] = "[" .. env:upper() .. "]"
  end

  local ro = (entry and entry.summary and entry.summary.readonly) or (cfg.readonly == true)
  if ro then
    parts[#parts + 1] = "[RO]"
  end

  if not entry then
    parts[#parts + 1] = "(disconnected)"
  elseif entry.state == "uncertain" then
    parts[#parts + 1] = "(UNCERTAIN - reconnect)"
  elseif entry.state ~= "connected" then
    parts[#parts + 1] = "(" .. entry.state .. ")"
  end

  return table.concat(parts, " · ")
end

---Compact statusline helper for external statusline plugins (lualine, heirline, etc.).
---@param buf integer|nil
---@return string
function M.statusline(buf)
  local prof = M.get_buffer_profile(buf)
  if not prof then
    return ""
  end
  return "DB: " .. M.format_context(buf)
end

---Check whether an argument looks like a PostgreSQL/SQLite URL or local SQLite file path for quick-connect.
---@param s string|nil
---@return boolean
function M.is_connection_url(s)
  if type(s) ~= "string" then
    return false
  end
  local trimmed = vim.trim(s)
  if trimmed == "" or trimmed:find("[\r\n]") then
    return false
  end
  local lower = trimmed:lower()
  -- Strip optional `psql ` command wrapper and surrounding quotes (e.g. copied from Azure Portal)
  if vim.startswith(lower, "psql ") then
    trimmed = vim.trim(trimmed:sub(6))
    if (#trimmed >= 2) and ((trimmed:sub(1, 1) == '"' and trimmed:sub(-1) == '"') or (trimmed:sub(1, 1) == "'" and trimmed:sub(-1) == "'")) then
      trimmed = vim.trim(trimmed:sub(2, -2))
    end
    lower = trimmed:lower()
  end
  if
    vim.startswith(lower, "postgres://")
    or vim.startswith(lower, "postgresql://")
    or vim.startswith(lower, "sqlite://")
    or vim.startswith(lower, "sqlite3://")
    or vim.startswith(lower, "sqlite:")
    or vim.startswith(lower, "sqlite3:")
    or vim.startswith(lower, "file:")
    or vim.startswith(lower, "jdbc:databricks://")
    or vim.startswith(lower, "jdbc:spark://")
    or lower == ":memory:"
  then
    return true
  end
  -- libpq key=value connection string (e.g. Azure Portal: `host=... port=5432 dbname=... user=...`)
  if lower:find("%f[%w]host%s*=") and (lower:find("%f[%w]dbname%s*=") or lower:find("%f[%w]user%s*=") or lower:find("%f[%w]port%s*=")) then
    return true
  end
  local path_part = lower:gsub("%?.*$", "")
  if not path_part:find("://", 1, true) then
    for _, ext in ipairs({ ".db", ".sqlite", ".sqlite3", ".sdb", ".s3db" }) do
      if vim.endswith(path_part, ext) then
        return true
      end
    end
  end
  return false
end

---Quick-connect to a PostgreSQL URL, SQLite URL, or local SQLite file path ephemerally (never saved to disk).
---@param raw_url string
---@param opts table|nil { bind_buf?: integer, name?: string }
---@param cb fun(err: table|nil, entry: table|nil)|nil
function M.quick_connect_url(raw_url, opts, cb)
  opts = opts or {}
  rpc.request("profile.parse_url", { url = vim.trim(raw_url) }, function(err, res)
    if err then
      local msg = security.redact(err.message or "invalid connection URL or SQLite path")
      if cb then
        cb(err, nil)
      else
        vim.notify("Qaero Quick-Connect failed: " .. msg, vim.log.levels.ERROR)
      end
      return
    end
    local parsed = res.parsed or {}
    local drv = parsed.driver or "postgres"
    local name = opts.name or ("session_" .. (parsed.suggested_name or drv))
    if drv == "databricks" then
      store.register_ephemeral(name, {
        name = name,
        driver = drv,
        host = parsed.host,
        port = parsed.port,
        http_path = parsed.http_path,
        catalog = parsed.catalog,
        schema = parsed.schema,
        environment = "development",
        history = false,
      })
    elseif drv == "sqlite" then
      store.register_ephemeral(name, {
        name = name,
        driver = "sqlite",
        path = parsed.path,
        database = parsed.database,
        environment = "development",
        readonly = parsed.readonly == true,
        history = false, -- ephemeral quick-connect defaults to no history
        base_dir = vim.fn.getcwd(),
      })
    else
      store.register_ephemeral(name, {
        name = name,
        driver = "postgres",
        host = parsed.host,
        port = parsed.port,
        database = parsed.database,
        user = parsed.user,
        password = (res.password and res.password ~= "") and { value = res.password } or nil,
        tls = { mode = parsed.tls_mode or "prefer" },
        environment = "development",
        readonly = false,
        history = false, -- ephemeral quick-connect defaults to no history
      })
    end
    M.connect(name, opts, cb)
  end)
end

-- Leave time for SSO/MFA and a cold SQL warehouse. The engine's deadline expires first.
function M.request_options(profile)
  return profile.driver == "databricks" and { timeout_ms = 310000 } or nil
end

---Connect to a configured/saved profile (or quick-connect to a connection URL).
---@param profile_name string
---@param opts table|nil { interactive?: boolean, bind_buf?: integer }
---@param cb fun(err: table|nil, entry: table|nil)|nil
function M.connect(profile_name, opts, cb)
  opts = opts or {}
  if M.is_connection_url(profile_name) then
    M.quick_connect_url(profile_name, opts, cb)
    return
  end

  local cfg = M.get_profile_config(profile_name)
  if not cfg then
    local err = { code = -32004, message = string.format("Unknown connection profile %q", tostring(profile_name)) }
    if cb then
      cb(err, nil)
    else
      vim.notify("Qaero: " .. err.message, vim.log.levels.ERROR)
    end
    return
  end

  local interactive = opts.interactive ~= false
  local payload, perr = security.prepare_profile(profile_name, cfg, interactive)
  if perr then
    local err = { code = -32004, message = perr }
    if cb then
      cb(err, nil)
    else
      vim.notify("Qaero: " .. perr, vim.log.levels.ERROR)
    end
    return
  end

  local existing = active[profile_name]
  local conn_id = existing and existing.connection_id or nil

  if payload.driver == "databricks" and interactive then
    vim.notify("Qaero: Connecting to Databricks. Complete browser sign-in if prompted.", vim.log.levels.INFO)
  end
  rpc.request("connection.open", {
    connection_id = conn_id,
    profile = payload,
  }, function(err, res)
    if err then
      local msg = security.redact(err.message or "connection failed")
      if cb then
        cb(err, nil)
      else
        vim.notify(string.format("Qaero: Failed to connect %q: %s", profile_name, msg), vim.log.levels.ERROR)
      end
      return
    end

    local entry = {
      profile_name = profile_name,
      connection_id = res.connection_id,
      summary = res.summary or {},
      capabilities = res.capabilities or {},
      state = "connected",
    }
    active[profile_name] = entry
    default_profile = profile_name
    pcall(function()
      require("qaero.core.state").touch_recent_connection(profile_name)
    end)

    -- Only bind the explicitly requested buffer; never silently switch other buffers!
    if opts.bind_buf and vim.api.nvim_buf_is_valid(opts.bind_buf) then
      M.bind_buffer(opts.bind_buf, profile_name)
    else
      notify_change()
    end

    if cb then
      cb(nil, entry)
    else
      local ro_tag = entry.summary.readonly and " [RO]" or ""
      local env_tag = (entry.summary.environment and entry.summary.environment ~= "")
          and (" [" .. entry.summary.environment .. "]")
        or ""
      vim.notify(
        string.format(
          "Qaero: Connected to %s (%s)%s%s",
          profile_name,
          entry.summary.server_info or entry.summary.driver or "db",
          env_tag,
          ro_tag
        ),
        vim.log.levels.INFO
      )
    end
  end, M.request_options(payload))
end

local function clear_active(profile_name)
  active[profile_name] = nil
  if default_profile == profile_name then
    default_profile = M.list_active()[1]
  end
  notify_change()
end

---Disconnect an active profile.
---@param profile_name string
---@param cb fun(err: table|nil)|nil
function M.disconnect(profile_name, cb)
  local entry = active[profile_name]
  if not entry then
    if cb then
      cb(nil)
    end
    return
  end
  local conn_id = entry.connection_id
  clear_active(profile_name)

  if not rpc.is_running() then
    if cb then
      cb(nil)
    end
    return
  end

  rpc.request("connection.close", { connection_id = conn_id }, function(err)
    if cb then
      cb(err)
    elseif err then
      vim.notify("Qaero: Disconnect error: " .. security.redact(err.message or ""), vim.log.levels.WARN)
    else
      vim.notify(string.format("Qaero: Disconnected %s", profile_name), vim.log.levels.INFO)
    end
  end)
end

---Forget a Databricks sign-in while keeping the connection profile.
function M.forget_signin(profile_name)
  local profile = M.get_profile_config(profile_name)
  if not profile or profile.driver ~= "databricks" then
    return
  end
  local entry = active[profile_name]
  rpc.request("connection.forget_signin", {
    profile = {
      name = profile_name,
      driver = profile.driver,
      host = profile.host,
      port = profile.port,
      http_path = profile.http_path,
      source = profile._source or profile.source,
      base_dir = profile.base_dir,
      remember_signin = profile.remember_signin,
    },
  }, function(err, res)
    if err then
      vim.notify("Qaero: " .. security.redact(err.message), vim.log.levels.ERROR)
      return
    end
    if entry and active[profile_name] == entry
      and (entry.state == "uncertain" or vim.tbl_contains(res.closed_connections or {}, entry.connection_id)) then
      clear_active(profile_name)
    end
    if res.warning then
      vim.notify("Qaero: " .. res.warning, vim.log.levels.WARN)
    else
      vim.notify(string.format("Qaero: Forgot Databricks sign-in for %q.", profile_name), vim.log.levels.INFO)
    end
  end)
end

---Classify a redacted database connection error into an actionable category.
---@param raw_msg string|nil
---@return { category: string, hint: string, message: string }
function M.classify_error(raw_msg)
  local clean = security.redact(tostring(raw_msg or "connection failed"))
  local lower = clean:lower()

  if lower:find("invalid databricks sql warehouse http path", 1, true) then
    return {
      category = "Invalid warehouse path",
      hint = "Copy the full HTTP path from the warehouse Connection details, including any ?o= suffix.",
      message = clean,
    }
  end
  if lower:find("no such host") or lower:find("lookup ") or lower:find("nodename nor servname") or lower:find("temporary failure in name resolution") then
    return {
      category = "DNS failure",
      hint = "Verify the hostname, VPN/network connectivity, and DNS resolution.",
      message = clean,
    }
  end
  if lower:find("timeout") or lower:find("deadline exceeded") or lower:find("timed out") then
    return {
      category = "Connection timeout",
      hint = "Check host/port reachability, firewall rules, or increase engine.request_timeout_ms.",
      message = clean,
    }
  end
  if lower:find("28p01") or lower:find("28000") or lower:find("password authentication failed") or lower:find("authentication failed") or lower:find("sasl") or lower:find("no pg_hba.conf entry") then
    return {
      category = "Authentication failure",
      hint = "Verify username, password/keychain/env secret, and pg_hba.conf / server auth rules.",
      message = clean,
    }
  end
  if lower:find("tls") or lower:find("ssl") or lower:find("x509") or lower:find("certificate") or lower:find("handshake") then
    return {
      category = "TLS failure",
      hint = "Adjust tls.mode (e.g. require / verify-ca / verify-full) or verify CA certificates.",
      message = clean,
    }
  end
  if lower:find("3d000") or (lower:find("database") and lower:find("does not exist")) or lower:find("unable to open database file") or lower:find("no such file or directory") then
    return {
      category = "Invalid database",
      hint = "Check the database name or SQLite file path exists and is readable.",
      message = clean,
    }
  end
  if lower:find("42501") or lower:find("permission denied") or lower:find("access denied") or lower:find("readonly database") or lower:find("read%-only") then
    return {
      category = "Permission error",
      hint = "Verify database user privileges or file permissions for this target.",
      message = clean,
    }
  end
  if lower:find("invalid") or lower:find("unsupported") or lower:find("missing ") or lower:find("parse ") then
    return {
      category = "Unsupported configuration",
      hint = "Review connection driver, port, URL syntax, and credential configuration.",
      message = clean,
    }
  end
  return {
    category = "Connection error",
    hint = "Verify server status and profile settings (edit profile via Connections Manager or :QaeroActions).",
    message = clean,
  }
end

---Test connectivity for a profile without keeping the session open.
---@param profile_name string
---@param cb fun(err: table|nil, res: table|nil)|nil
function M.test(profile_name, cb)
  local cfg = M.get_profile_config(profile_name)
  if not cfg then
    local err = { code = -32004, message = string.format("Unknown connection profile %q", tostring(profile_name)) }
    if cb then
      cb(err, nil)
    else
      vim.notify("Qaero: " .. err.message, vim.log.levels.ERROR)
    end
    return
  end

  local payload, perr = security.prepare_profile(profile_name, cfg, true)
  if perr then
    if cb then
      cb({ code = -32004, message = perr }, nil)
    else
      vim.notify("Qaero: " .. perr, vim.log.levels.ERROR)
    end
    return
  end

  rpc.request("connection.test", { profile = payload }, function(err, res)
    if cb then
      cb(err, res)
      return
    end
    if err then
      local info = M.classify_error(err.message)
      vim.notify(
        string.format("Qaero: Test failed for %s [%s]: %s\nHint: %s", profile_name, info.category, info.message, info.hint),
        vim.log.levels.ERROR
      )
    else
      local tls_str = (res.summary and res.summary.tls_mode and res.summary.tls_mode ~= "")
          and (" · TLS " .. res.summary.tls_mode)
        or ""
      vim.notify(
        string.format(
          "Qaero: %s OK (%d ms · %s%s)",
          profile_name,
          res.latency_ms or 0,
          (res.summary and res.summary.server_info) or "ok",
          tls_str
        ),
        vim.log.levels.INFO
      )
    end
  end, M.request_options(payload))
end

---Return sorted list of removable (non-config) profile names.
---@return string[]
function M.list_deletable()
  local removable = {}
  for name, p in pairs(store.get_all()) do
    if p._source ~= "config" then
      removable[#removable + 1] = name
    end
  end
  table.sort(removable)
  return removable
end

---Interactively test a profile (prompting when profile_name is omitted).
---@param profile_name string|nil
function M.test_interactive(profile_name)
  if profile_name and profile_name ~= "" then
    M.test(profile_name)
    return
  end
  local names = M.list_configured()
  if #names == 0 then
    vim.notify("Qaero: No connections configured.", vim.log.levels.WARN)
    return
  end
  require("qaero.ui.picker").select_native(names, { title = "Test Connection Profile" }, function(choice)
    if choice then
      M.test(choice)
    end
  end)
end

---Interactively disconnect an active profile (prompting when profile_name is omitted).
---@param profile_name string|nil
function M.disconnect_interactive(profile_name)
  if profile_name and profile_name ~= "" then
    M.disconnect(profile_name)
    return
  end
  local active_names = M.list_active()
  if #active_names == 0 then
    vim.notify("Qaero: No active connections.", vim.log.levels.INFO)
    return
  end
  require("qaero.ui.picker").select_native(active_names, { title = "Disconnect Profile" }, function(choice)
    if choice then
      M.disconnect(choice)
    end
  end)
end

---Open the floating modal to add a new connection.
---@param opts table|nil
function M.add_interactive(opts)
  require("qaero.connections.modal").open(opts)
end

---Open the floating modal to edit an existing connection (clones config profiles into user store).
---@param profile_name string|nil
function M.edit_interactive(profile_name)
  local open_for = function(name)
    local existing = M.get_profile_config(name)
    if not existing then
      vim.notify(string.format("Qaero: Profile %q not found.", tostring(name)), vim.log.levels.ERROR)
      return
    end
    require("qaero.connections.modal").open({
      existing = existing,
      connect_after = false,
    })
  end

  if profile_name and profile_name ~= "" then
    open_for(profile_name)
    return
  end

  local names = M.list_configured()
  if #names == 0 then
    M.add_interactive()
    return
  end
  require("qaero.ui.picker").select_native(names, { title = "Edit Connection Profile" }, function(choice)
    if choice then
      open_for(choice)
    end
  end)
end

---Interactively confirm and delete a saved/project/ephemeral profile (and optionally its keychain item).
---@param profile_name string|nil
function M.delete_interactive(profile_name)
  local delete_target = function(name)
    local existing = M.get_profile_config(name)
    if not existing then
      vim.notify(string.format("Qaero: Profile %q not found.", tostring(name)), vim.log.levels.ERROR)
      return
    end
    if existing._source == "config" then
      vim.notify(
        string.format("Qaero: %q comes from your Lua config (opts.connections); remove it there.", name),
        vim.log.levels.WARN
      )
      return
    end

    local kc_acct = nil
    if type(existing.password) == "table" and existing.password.keychain then
      kc_acct = existing.password.keychain
    elseif type(existing.url) == "table" and existing.url.keychain then
      kc_acct = existing.url.keychain
    end

    local choices = { "Cancel", "Delete profile" }
    if kc_acct then
      choices[#choices + 1] = "Delete profile & OS Keychain secret"
    end

    require("qaero.ui.picker").select_native(choices, {
      title = string.format("Delete %q (%s)?", name, existing._source or "user"),
    }, function(choice)
      if not choice or choice == "Cancel" then
        return
      end
      if active[name] then
        M.disconnect(name)
      end
      store.delete(name, {
        scope = existing._source,
        project_dir = existing.base_dir,
        delete_keychain = choice == "Delete profile & OS Keychain secret",
        keychain_account = kc_acct,
      }, function(err)
        if err then
          vim.notify("Qaero: " .. security.redact(err.message or "delete failed"), vim.log.levels.ERROR)
        else
          M.rebind_buffers(name, nil)
          vim.notify(string.format("Qaero: Deleted connection %q.", name), vim.log.levels.INFO)
        end
      end)
    end)
  end

  if profile_name and profile_name ~= "" then
    delete_target(profile_name)
    return
  end

  local removable = M.list_deletable()
  if #removable == 0 then
    vim.notify("Qaero: No saved/project/session connections to delete.", vim.log.levels.INFO)
    return
  end
  require("qaero.ui.picker").select_native(removable, { title = "Delete Connection Profile" }, function(choice)
    if choice then
      delete_target(choice)
    end
  end)
end

---Open the interactive Connections Manager Dashboard to pick, connect, test, add, or edit profiles.
---@param opts table|nil { prompt?: string, bind_buf?: integer, on_selected?: fun(profile_name: string, entry: table) }
function M.pick_and_connect(opts)
  opts = opts or {}
  require("qaero.connections.manager").open(opts)
end

---Reset state for unit tests.
function M._reset_for_test()
  active = {}
  default_profile = nil
  store._reset_for_test()
end

return M
