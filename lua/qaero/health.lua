local M = {}

function M.check()
  local health = vim.health
  local config = require("qaero.config")
  local rpc = require("qaero.rpc.client")

  health.start("qaero.nvim")

  -- 1. Neovim version check
  if vim.fn.has("nvim-0.11") == 1 then
    local v = vim.version()
    health.ok(string.format("Neovim %d.%d.%d (>= 0.11 required)", v.major, v.minor, v.patch))
  else
    health.error("Neovim 0.11+ is required")
  end

  -- 2. Engine binary availability & handshake (never exposes secrets)
  local bin, berr = config.find_engine_binary()
  if not bin then
    health.error(berr or "qaero-engine binary not found")
  else
    health.ok("Engine binary: " .. bin)
    local out = vim.fn.system({ bin, "--version" })
    if vim.v.shell_error == 0 then
      health.ok("Engine version: " .. vim.trim(out))
    else
      health.warn("Engine binary did not respond to --version: " .. vim.trim(out))
    end

    -- Verify protocol handshake without touching any database credentials.
    local was_running = rpc.is_running()
    local err, res = rpc.request_sync("engine.ping", {}, 5000)
    if err then
      health.error("Engine RPC handshake failed: " .. tostring(err.message or ""))
    else
      local info = rpc.engine_info() or {}
      health.ok(
        string.format(
          "Engine RPC healthy (protocol %s, drivers: %s)",
          info.protocol_version or "?",
          table.concat(info.drivers or {}, ", ")
        )
      )
      if info.history_enabled then
        health.info("History database: " .. tostring(info.history_path or "enabled"))
      else
        health.info("Query history: disabled")
      end
      if info.keychain_available then
        health.ok("OS Keychain available (" .. tostring(info.keychain_backend or "native") .. ")")
      else
        health.info("OS Keychain unavailable (" .. tostring(info.keychain_backend or "none") .. "); env/.env/prompt auth still work")
      end
      if info.profile_store_path and info.profile_store_path ~= "" then
        health.info("User connection store: " .. info.profile_store_path)
      end

      local plist_err, plist = rpc.request_sync("profile.list", { cwd = vim.fn.getcwd() }, 3000)
      if not plist_err and plist and plist.project and plist.project.found then
        local ps = plist.project
        if ps.trusted then
          health.ok(string.format("Project .qaero.json trusted (%s)", ps.file_path or ".qaero.json"))
        else
          health.warn(string.format("Project .qaero.json untrusted (%s) — run :QaeroTrustProject to approve", ps.file_path or ".qaero.json"))
        end
      end

      if not was_running then
        rpc.shutdown(true)
      end
    end
  end

  -- 3. Configured & saved profiles summary (strictly non-secret!)
  local store = require("qaero.connections.store")
  local all_profiles = store.get_all()
  local names = store.list_names()
  if #names == 0 then
    health.info("No database profiles registered yet. Run :QaeroAddConnection or press 'a' in :QaeroExplorer.")
  else
    health.ok(string.format("%d connection profile(s) registered", #names))
    for _, name in ipairs(names) do
      local prof = all_profiles[name] or {}
      local env = (prof.environment and prof.environment ~= "") and prof.environment or "unspecified"
      local tls = (prof.tls and prof.tls.mode) or "default"
      local ro = prof.readonly and "readonly" or "read-write"
      local src = prof._source or "config"
      local secret_src = "none"
      local ref = prof.url or prof.password
      if type(ref) == "table" then
        if ref.keychain then
          secret_src = "keychain:" .. ref.keychain
        elseif ref.dotenv then
          secret_src = string.format("dotenv:%s::%s", ref.dotenv, ref.key or "?")
        elseif ref.env then
          local present = vim.env[ref.env] ~= nil and "set" or "NOT SET"
          secret_src = string.format("env:%s (%s)", ref.env, present)
        elseif ref.prompt then
          secret_src = "interactive prompt"
        end
      elseif prof.prompt_password then
        secret_src = "interactive prompt"
      elseif type(ref) == "string" then
        secret_src = "inline (consider keychain, env, or dotenv)"
      end
      local drv = prof.driver or ((prof.path and prof.path ~= "") and "sqlite" or "postgres")
      if drv == "sqlite" or drv == "sqlite3" then
        local target = prof.path or prof.database or secret_src
        health.info(
          string.format("  - %s [%s]: driver=%s env=%s %s path=%s", name, src, drv, env, ro, tostring(target))
        )
      else
        health.info(
          string.format("  - %s [%s]: driver=%s env=%s %s tls=%s auth=%s", name, src, drv, env, ro, tls, secret_src)
        )
      end
    end
  end

  -- 4. Studio UI & optional integrations
  health.start("qaero.nvim studio & integrations")
  local ui_cfg = config.options.ui or {}
  health.info("Icons mode: " .. tostring(ui_cfg.icons or "nerd"))
  health.info("Persisted workspace dir: " .. require("qaero.editor.tabs").workspace_dir())
  if pcall(require, "cmp") then
    health.ok("nvim-cmp available (schema-aware `qaero` completion source supported)")
  else
    health.info("nvim-cmp not loaded (optional)")
  end

  -- 5. Optional external utilities
  health.start("qaero.nvim optional utilities")
  for _, tool in ipairs({ "go", "psql", "pg_dump", "pg_restore", "sqlite3" }) do
    if vim.fn.executable(tool) == 1 then
      health.ok(tool .. " available")
    else
      health.info(tool .. " not found (optional)")
    end
  end
end

return M
