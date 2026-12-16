local M = {}

---Redact embedded credentials from URIs or key-value DSN strings before logging or display.
---@param text string|nil
---@return string
function M.redact(text)
  if type(text) ~= "string" or text == "" then
    return ""
  end
  local out = text:gsub("([%a][%w%+%.%-]*://[^/%s:]+:)([^/%s]+)(@)", "%1***%3")
  out = out:gsub("([pP][aA][sS][sS][wW][oO][rR][dD]%s*=%s*)('[^']*')", "%1***")
  out = out:gsub('([pP][aA][sS][sS][wW][oO][rR][dD]%s*=%s*)("[^"]*")', "%1***")
  out = out:gsub("([pP][aA][sS][sS][wW][oO][rR][dD]%s*=%s*)(%S+)", "%1***")
  return out
end

---Normalize a secret field into a safe RPC payload without logging plaintext secrets.
---Supports:
---  - { env = "VAR_NAME" }             (resolved lazily by engine from process env)
---  - { keychain = "account_name" }    (resolved lazily by engine from OS Keychain)
---  - { dotenv = ".env", key = "KEY" } (resolved lazily by engine from project .env file)
---  - { prompt = true }                (prompts user via inputsecret at connect time)
---  - "literal"                        (passed in-memory to engine, never persisted)
---@param ref any
---@param label string
---@param interactive boolean
---@return table|nil, string|nil
function M.prepare_secret_ref(ref, label, interactive)
  if ref == nil then
    return nil, nil
  end
  if type(ref) == "string" then
    if ref == "" then
      return nil, nil
    end
    return { value = ref }, nil
  end
  if type(ref) == "table" then
    if ref.value and ref.value ~= "" then
      return { value = ref.value }, nil
    end
    if ref.env and ref.env ~= "" then
      return { env = ref.env }, nil
    end
    if ref.keychain and ref.keychain ~= "" then
      return { keychain = ref.keychain }, nil
    end
    if ref.dotenv and ref.dotenv ~= "" then
      return { dotenv = ref.dotenv, key = ref.key or "" }, nil
    end
    if ref.prompt then
      if not interactive then
        return nil, string.format("Secret %s requires interactive prompt", label)
      end
      local secret = vim.fn.inputsecret(string.format("Qaero %s: ", label))
      if secret == nil or secret == "" then
        return nil, "Credential prompt canceled"
      end
      return { value = secret }, nil
    end
  end
  return nil, nil
end

---Build an RPC-ready profile object from user/project/config definition.
---@param name string
---@param cfg table
---@param interactive boolean
---@return table|nil, string|nil
function M.prepare_profile(name, cfg, interactive)
  if type(cfg) ~= "table" then
    return nil, string.format("Profile %q configuration must be a table", name)
  end

  local url_ref, uerr = M.prepare_secret_ref(cfg.url, name .. " URL", interactive)
  if uerr then
    return nil, uerr
  end

  local pass_spec = cfg.password
  if pass_spec == nil and cfg.prompt_password then
    pass_spec = { prompt = true }
  end
  local pass_ref, perr = M.prepare_secret_ref(pass_spec, name .. " password", interactive)
  if perr then
    return nil, perr
  end

  local driver = cfg.driver
  if not driver or driver == "" then
    driver = (cfg.path and cfg.path ~= "") and "sqlite" or "postgres"
  end

  local payload = {
    name = name,
    driver = driver,
    url = url_ref,
    path = cfg.path,
    host = cfg.host,
    port = cfg.port,
    http_path = cfg.http_path,
    catalog = cfg.catalog,
    schema = cfg.schema,
    remember_signin = cfg.remember_signin == true or nil,
    database = cfg.database,
    user = cfg.user,
    password = pass_ref,
    tls = cfg.tls,
    environment = cfg.environment or "",
    readonly = cfg.readonly == true,
    timeout_ms = cfg.timeout_ms,
    max_conns = cfg.max_conns,
    application_name = cfg.application_name,
    source = cfg._source or cfg.source,
    base_dir = cfg.base_dir or vim.fn.getcwd(),
  }
  if cfg.history ~= nil then
    payload.history = cfg.history == true
  end
  if cfg.ai ~= nil then
    payload.ai = cfg.ai == true
  end
  return payload, nil
end

---Best-effort advisory check for mutating SQL statements (pure Lua fallback).
---This is strictly a UI confirmation safeguard, NOT an authorization boundary.
---@param sql string
---@return boolean, string|nil
function M.is_likely_mutation(sql)
  if type(sql) ~= "string" then
    return false, nil
  end
  -- Strip leading whitespace and SQL comments.
  local s = sql
  while true do
    s = s:gsub("^%s+", "")
    if s:sub(1, 2) == "--" then
      local nl = s:find("\n", 1, true)
      if not nl then
        return false, nil
      end
      s = s:sub(nl + 1)
    elseif s:sub(1, 2) == "/*" then
      local close = s:find("*/", 3, true)
      if not close then
        return false, nil
      end
      s = s:sub(close + 2)
    else
      break
    end
  end
  s = s:gsub("^%(+%s*", "")
  local kw = (s:match("^([%a_]+)") or ""):upper()
  local mutating = {
    INSERT = true,
    UPDATE = true,
    DELETE = true,
    MERGE = true,
    REPLACE = true,
    DROP = true,
    ALTER = true,
    CREATE = true,
    TRUNCATE = true,
    GRANT = true,
    REVOKE = true,
    VACUUM = true,
    REINDEX = true,
    CLUSTER = true,
    COMMENT = true,
    COPY = true,
    CALL = true,
    DO = true,
    ATTACH = true,
    DETACH = true,
  }
  if mutating[kw] then
    return true, kw
  end
  if kw == "WITH" then
    local upper = s:upper()
    for _, word in ipairs({ "INSERT", "UPDATE", "DELETE", "MERGE" }) do
      if upper:find("%f[%w_]" .. word .. "%f[^%w_]") then
        return true, "WITH/" .. word
      end
    end
  end
  return false, nil
end

return M
