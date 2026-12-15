-- Layered connection profile registry:
--   1. Lua config (`opts.connections`)           -> source = "config"
--   2. User store (`~/.local/share/qaero/connections.json`) -> source = "user"
--   3. Trusted project store (`.qaero.json`)     -> source = "project"
--   4. Ephemeral session profiles                -> source = "ephemeral"
--
-- Reads connections.json lazily on first access (zero Neovim startup cost).
-- Writes, OS Keychain storage, and project trust verification go through qaero-engine.

local config = require("qaero.config")
local rpc = require("qaero.rpc.client")

local M = {}

local state = {
  local_loaded = false,
  synced_cwd = nil,
  user_profiles = {},
  project_status = { found = false, trusted = false, profile_names = {}, connections = {} },
  ephemeral_profiles = {},
  keychain = { available = false, backend = "unknown" },
  listeners = {},
}

local function notify_change()
  for _, fn in ipairs(state.listeners) do
    pcall(fn)
  end
end

---Subscribe to profile store updates.
---@param fn fun()
function M.on_change(fn)
  table.insert(state.listeners, fn)
end

---Resolve the default user connections.json path matching the Go engine's XDG layout.
---@return string
function M.user_store_path()
  local data_dir = config.options.engine and config.options.engine.data_dir
  if data_dir and data_dir ~= "" then
    return vim.fn.expand(data_dir) .. "/connections.json"
  end
  local xdg = vim.env.XDG_DATA_HOME
  if xdg and xdg ~= "" then
    return xdg .. "/qaero/connections.json"
  end
  local home = (vim.uv and vim.uv.os_homedir and vim.uv.os_homedir()) or vim.fn.expand("~")
  return home .. "/.local/share/qaero/connections.json"
end

---Fast, non-blocking local read of connections.json so UI/completion knows saved profiles
---immediately without spawning qaero-engine.
function M.ensure_local_loaded()
  if state.local_loaded then
    return
  end
  state.local_loaded = true
  local path = M.user_store_path()
  if vim.fn.filereadable(path) ~= 1 then
    return
  end
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or not lines or #lines == 0 then
    return
  end
  local dok, decoded = pcall(vim.json.decode, table.concat(lines, "\n"))
  if not dok or type(decoded) ~= "table" or type(decoded.connections) ~= "table" then
    return
  end
  local loaded = {}
  for name, p in pairs(decoded.connections) do
    if type(p) == "table" then
      local cp = vim.deepcopy(p)
      cp.name = name
      cp._source = "user"
      loaded[name] = cp
    end
  end
  state.user_profiles = loaded
end

---Return cached OS Keychain availability info.
---@return { available: boolean, backend: string }
function M.keychain_info()
  if state.keychain.backend == "unknown" then
    -- Fast heuristic before engine has started
    if vim.fn.has("mac") == 1 and vim.fn.executable("security") == 1 then
      return { available = true, backend = "macos-keychain" }
    elseif vim.fn.has("win32") == 1 or vim.fn.has("win64") == 1 then
      return { available = true, backend = "windows-credential-manager" }
    elseif vim.fn.executable("secret-tool") == 1 then
      return { available = true, backend = "linux-secret-tool" }
    end
  end
  return state.keychain
end

---Return latest project .qaero.json inspection status.
---@return table
function M.project_status()
  return state.project_status
end

---Synchronize user profiles, project .qaero.json trust state, and keychain status from engine.
---@param cb fun(err: table|nil)|nil
function M.sync(cb)
  local cwd = vim.fn.getcwd()
  rpc.request("profile.list", { cwd = cwd }, function(err, res)
    if err then
      if cb then
        cb(err)
      end
      return
    end
    state.local_loaded = true
    state.synced_cwd = cwd

    local user_map = {}
    for name, p in pairs(res.user_connections or {}) do
      local cp = vim.deepcopy(p)
      cp.name = name
      cp._source = "user"
      user_map[name] = cp
    end
    state.user_profiles = user_map

    if type(res.project) == "table" then
      state.project_status = res.project
      if res.project.trusted and type(res.project.connections) == "table" then
        for name, p in pairs(res.project.connections) do
          p.name = name
          p._source = "project"
          p.base_dir = res.project.project_dir
        end
      end
    else
      state.project_status = { found = false, trusted = false, profile_names = {}, connections = {} }
    end

    if type(res.keychain) == "table" then
      state.keychain = {
        available = res.keychain.available == true,
        backend = res.keychain.backend or "unavailable",
      }
    end

    notify_change()
    if cb then
      cb(nil)
    end
  end)
end

---Return merged map of all available profiles (config < user < trusted project < ephemeral).
---@return table<string, table>
function M.get_all()
  M.ensure_local_loaded()
  local merged = {}

  for name, cfg in pairs(config.options.connections or {}) do
    if type(cfg) == "table" then
      local cp = vim.deepcopy(cfg)
      cp.name = name
      cp._source = "config"
      merged[name] = cp
    end
  end

  for name, p in pairs(state.user_profiles) do
    local cp = vim.deepcopy(p)
    cp._source = "user"
    merged[name] = cp
  end

  if state.project_status.trusted and type(state.project_status.connections) == "table" then
    for name, p in pairs(state.project_status.connections) do
      local cp = vim.deepcopy(p)
      cp._source = "project"
      cp.base_dir = state.project_status.project_dir
      merged[name] = cp
    end
  end

  for name, p in pairs(state.ephemeral_profiles) do
    local cp = vim.deepcopy(p)
    cp._source = "ephemeral"
    merged[name] = cp
  end

  return merged
end

---Return sorted list of all available profile names.
---@return string[]
function M.list_names()
  local all = M.get_all()
  local names = {}
  for name, _ in pairs(all) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

---Look up a single profile by name across all layers.
---@param name string|nil
---@return table|nil
function M.get(name)
  if not name or name == "" then
    return nil
  end
  return M.get_all()[name]
end

---Register an in-memory ephemeral profile (never written to disk).
---@param name string
---@param profile table
function M.register_ephemeral(name, profile)
  local cp = vim.deepcopy(profile)
  cp.name = name
  cp._source = "ephemeral"
  state.ephemeral_profiles[name] = cp
  notify_change()
end

---Remove an in-memory ephemeral profile.
---@param name string
function M.remove_ephemeral(name)
  state.ephemeral_profiles[name] = nil
  notify_change()
end

---Persist a profile to `"user"` or `"project"` store (and optionally OS Keychain), or `"ephemeral"` in memory.
---@param opts table { scope: "user"|"project"|"ephemeral", project_dir?: string, profile: table, secret_password?: string, secret_url?: string }
---@param cb fun(err: table|nil, res: table|nil)
function M.save(opts, cb)
  local scope = opts.scope or "user"
  if scope == "ephemeral" then
    local prof = vim.deepcopy(opts.profile)
    -- Keep runtime secret only in memory for this session.
    if opts.secret_password and opts.secret_password ~= "" then
      prof.password = { value = opts.secret_password }
    end
    if opts.secret_url and opts.secret_url ~= "" then
      prof.url = { value = opts.secret_url }
    end
    M.register_ephemeral(prof.name, prof)
    if cb then
      cb(nil, { saved = true, scope = "ephemeral", profile = prof })
    end
    return
  end

  rpc.request("profile.save", {
    scope = scope,
    project_dir = opts.project_dir or vim.fn.getcwd(),
    profile = opts.profile,
    secret_password = opts.secret_password or "",
    secret_url = opts.secret_url or "",
  }, function(err, res)
    if err then
      if cb then
        cb(err, nil)
      end
      return
    end
    -- Refresh in-memory cache immediately.
    if scope == "user" and res and res.profile then
      local cp = vim.deepcopy(res.profile)
      cp._source = "user"
      state.user_profiles[cp.name] = cp
      notify_change()
      if cb then
        cb(nil, res)
      end
    else
      M.sync(function()
        if cb then
          cb(nil, res)
        end
      end)
    end
  end)
end

---Delete a saved profile from `"user"`, `"project"`, or `"ephemeral"` scope.
---@param name string
---@param opts table|nil { scope?: string, project_dir?: string, delete_keychain?: boolean, keychain_account?: string }
---@param cb fun(err: table|nil, res: table|nil)|nil
function M.delete(name, opts, cb)
  opts = opts or {}
  local existing = M.get(name)
  local scope = opts.scope or (existing and existing._source) or "user"

  if scope == "config" then
    local err = { code = -32004, message = string.format("Profile %q is defined in Lua config; edit your Neovim config to remove it.", name) }
    if cb then
      cb(err, nil)
    end
    return
  end

  if scope == "ephemeral" then
    M.remove_ephemeral(name)
    if cb then
      cb(nil, { deleted = true, name = name, scope = "ephemeral" })
    end
    return
  end

  rpc.request("profile.delete", {
    scope = scope,
    project_dir = opts.project_dir or (existing and existing.base_dir) or vim.fn.getcwd(),
    name = name,
    delete_keychain = opts.delete_keychain == true,
    keychain_account = opts.keychain_account or name,
  }, function(err, res)
    if err then
      if cb then
        cb(err, nil)
      end
      return
    end
    if scope == "user" then
      state.user_profiles[name] = nil
      notify_change()
      if cb then
        cb(nil, res)
      end
    else
      M.sync(function()
        if cb then
          cb(nil, res)
        end
      end)
    end
  end)
end

---Prompt user to approve or skip an untrusted/changed project-local .qaero.json file.
---@param cb fun(trusted: boolean)|nil
function M.prompt_trust_project(cb)
  local ps = state.project_status
  if not ps or not ps.found or ps.trusted then
    if cb then
      cb(ps and ps.trusted == true)
    end
    return
  end

  local names = table.concat(ps.profile_names or {}, ", ")
  local reason = ps.changed and "Project .qaero.json changed since last approval"
    or "Found project .qaero.json"
  local prompt = string.format(
    "%s in %s (%s). Trust definitions? (Never auto-connects):",
    reason,
    ps.project_dir or ".",
    names ~= "" and names or "empty"
  )

  require("qaero.ui.components").confirm({
    title = "Trust Project .qaero.json",
    message = prompt,
    confirm_label = "Trust project profiles",
    cancel_label = "Skip for now",
  }, function(confirmed)
    if not confirmed then
      if cb then
        cb(false)
      end
      return
    end
    rpc.request("profile.trust_project", {
      project_dir = ps.project_dir,
      trust = true,
    }, function(err, res)
      if err then
        vim.notify("Qaero: Failed to trust project: " .. tostring(err.message or ""), vim.log.levels.ERROR)
        if cb then
          cb(false)
        end
        return
      end
      if res and res.project then
        state.project_status = res.project
        if res.project.trusted and type(res.project.connections) == "table" then
          for name, p in pairs(res.project.connections) do
            p.name = name
            p._source = "project"
            p.base_dir = res.project.project_dir
          end
        end
        notify_change()
      end
      vim.notify(string.format("Qaero: Trusted project profiles in %s", ps.project_dir or "."), vim.log.levels.INFO)
      if cb then
        cb(true)
      end
    end)
  end)
end

---Locate a project-local .qaero.json in `cwd` or any parent directory without spawning the engine.
---@param cwd string|nil
---@return string|nil
function M.find_project_file(cwd)
  local dir = (cwd and cwd ~= "") and cwd or vim.fn.getcwd()
  local found = vim.fs.find(".qaero.json", { upward = true, path = dir, type = "file" })
  return found and found[1] or nil
end

---Synchronize with engine for the current working directory, verify project .qaero.json status/hash,
---and prompt the user for explicit approval if untrusted or modified.
---@param cb fun(trusted: boolean, err: table|nil)|nil
function M.trust_project_interactive(cb)
  M.sync(function(err)
    if err then
      local msg = require("qaero.security").redact(err.message or "failed to synchronize project profiles")
      vim.notify("Qaero: Failed to inspect project .qaero.json: " .. msg, vim.log.levels.ERROR)
      if cb then
        cb(false, err)
      end
      return
    end
    local ps = M.project_status()
    if not ps or not ps.found then
      vim.notify("Qaero: No .qaero.json found in current directory or parents.", vim.log.levels.INFO)
      if cb then
        cb(false, nil)
      end
      return
    end
    if ps.trusted then
      vim.notify("Qaero: Project .qaero.json in " .. (ps.project_dir or ".") .. " is already trusted.", vim.log.levels.INFO)
      if cb then
        cb(true, nil)
      end
      return
    end
    M.prompt_trust_project(function(trusted)
      if cb then
        cb(trusted == true, nil)
      end
    end)
  end)
end

---Reset in-memory state (for unit tests).
function M._reset_for_test()
  state.local_loaded = false
  state.synced_cwd = nil
  state.user_profiles = {}
  state.project_status = { found = false, trusted = false, profile_names = {}, connections = {} }
  state.ephemeral_profiles = {}
  state.keychain = { available = false, backend = "unknown" }
end

return M
