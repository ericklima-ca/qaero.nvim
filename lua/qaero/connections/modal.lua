-- Polished, keyboard-first floating Connection Editor modal for adding and editing profiles.
-- Natural Vim UX:
--   - `j`/`k`/`<Tab>`/`<S-Tab>` navigate cleanly across interactive fields & buttons
--   - `<CR>` / `i` / `c` edit text fields (auto-advancing on submit for fast creation)
--   - `<Space>` / `l` / `<Right>` cycle enums/booleans forward; `h` / `<Left>` cycle backward
--   - Auto-detects PostgreSQL URLs in system clipboard (shows redacted banner, 1-key `u` auto-fill)
--   - `u` Paste URL (uses clipboard URL or visible prompt), `E` Import from `.env`
--   - `t` Live connection test right inside the modal, `s` / `<C-s>` Save & Connect
--   - `?` Opens styled interactive modal help overlay

local config = require("qaero.config")
local rpc = require("qaero.rpc.client")
local security = require("qaero.security")
local store = require("qaero.connections.store")
local theme = require("qaero.ui.theme")
local ui_comp = require("qaero.ui.components")
local picker = require("qaero.ui.picker")

local M = {}

local ns = vim.api.nvim_create_namespace("qaero_conn_modal")

local DRIVERS = { "postgres", "sqlite" }
local TLS_MODES = { "prefer", "verify-full", "verify-ca", "require", "disable" }
local ENVIRONMENTS = { "development", "staging", "production" }
local SCOPES = { "user", "project", "ephemeral" }

local function is_sqlite_driver(drv)
  local d = tostring(drv or ""):lower()
  return d == "sqlite" or d == "sqlite3"
end

local function cycle_list(list, current, delta)
  delta = delta or 1
  for i, v in ipairs(list) do
    if v == current then
      local next_idx = ((i - 1 + delta) % #list) + 1
      return list[next_idx]
    end
  end
  return list[1]
end

local function scope_label(scope)
  if scope == "user" then
    return "User store (~/.local/share/qaero/connections.json)"
  elseif scope == "project" then
    return "Project file (./.qaero.json)"
  end
  return "Session only (ephemeral — not saved)"
end

local function detect_clipboard_db_url()
  for _, reg in ipairs({ "+", "*" }) do
    local ok, val = pcall(vim.fn.getreg, reg)
    if ok and type(val) == "string" then
      local trimmed = vim.trim(val)
      -- Ignore multiline clipboard blocks (e.g., copied code/logs); single-line URLs with trailing CRLF are trimmed cleanly above.
      if trimmed ~= "" and not trimmed:find("[\r\n]") then
        local lower = trimmed:lower()
        local inner = lower
        if vim.startswith(inner, "psql ") then
          inner = vim.trim(inner:sub(6)):gsub('^["\']', ""):gsub('["\']$', "")
        end
        if
          vim.startswith(inner, "postgres://")
          or vim.startswith(inner, "postgresql://")
          or vim.startswith(inner, "sqlite://")
          or vim.startswith(inner, "sqlite3://")
          or vim.startswith(inner, "sqlite:")
          or (inner:find("%f[%w]host%s*=") and (inner:find("%f[%w]dbname%s*=") or inner:find("%f[%w]user%s*=")))
        then
          return trimmed
        end
      end
    end
  end
  return nil
end

local function describe_secret(auth_mode, form)
  if auth_mode == "keychain" then
    local acct = (form.keychain_account and form.keychain_account ~= "") and form.keychain_account or form.name
    if form.pending_secret and form.pending_secret ~= "" then
      return string.format("OS Keychain (%s · ready ●)", acct ~= "" and acct or "<name>")
    elseif form.has_existing_keychain then
      return string.format("OS Keychain (%s · stored ●)", acct ~= "" and acct or "<name>")
    end
    return string.format("OS Keychain (%s · <CR> set)", acct ~= "" and acct or "<name>")
  elseif auth_mode == "env" then
    return string.format("Env var ($%s)", form.env_var ~= "" and form.env_var or "<unset>")
  elseif auth_mode == "dotenv" then
    return string.format(
      ".env (%s :: %s)",
      form.dotenv_file ~= "" and form.dotenv_file or ".env",
      form.dotenv_key ~= "" and form.dotenv_key or "<key>"
    )
  elseif auth_mode == "prompt" then
    return "Prompt on connect (inputsecret)"
  end
  return "None (passwordless / trust)"
end

local function init_form(existing)
  local kc = store.keychain_info()
  local default_auth = kc.available and "keychain" or "prompt"

  local existing_drv = existing and existing.driver
  if (not existing_drv or existing_drv == "") and existing and existing.path and existing.path ~= "" then
    existing_drv = "sqlite"
  end

  local f = {
    is_edit = existing ~= nil,
    original_name = existing and existing.name or nil,
    original_source = existing and existing._source or nil,
    name = existing and existing.name or "",
    driver = is_sqlite_driver(existing_drv) and "sqlite" or "postgres",
    mode = "structured", -- "structured" (PG fields or SQLite path) | "url"
    path = (existing and (existing.path or (is_sqlite_driver(existing_drv) and existing.database))) or "",
    host = (existing and existing.host) or "127.0.0.1",
    port = tostring((existing and existing.port) or 5432),
    database = (existing and existing.database) or "",
    user = (existing and existing.user) or "postgres",
    auth_mode = default_auth, -- "keychain" | "env" | "dotenv" | "prompt" | "none"
    env_var = "",
    dotenv_file = ".env",
    dotenv_key = "DATABASE_URL",
    keychain_account = existing and existing.name or "",
    has_existing_keychain = false,
    pending_secret = nil, -- held strictly in closure memory; wiped on save/close
    tls_mode = (existing and existing.tls and existing.tls.mode) or "prefer",
    ca_cert = (existing and existing.tls and existing.tls.ca_cert) or "",
    environment = (existing and existing.environment and existing.environment ~= "") and existing.environment or "development",
    readonly = existing and existing.readonly == true or false,
    history = existing == nil or existing.history ~= false,
    scope = (existing and (existing._source == "project" or existing._source == "ephemeral")) and existing._source or "user",
    clipboard_url = (existing == nil) and detect_clipboard_db_url() or nil,
    status_line = nil,
    status_hl = "QaeroHint",
  }

  if existing then
    local ref = nil
    if existing.url ~= nil then
      f.mode = "url"
      ref = existing.url
    elseif existing.password ~= nil then
      ref = existing.password
    else
      f.auth_mode = "none"
    end
    if type(ref) == "table" then
      if ref.keychain and ref.keychain ~= "" then
        f.auth_mode = "keychain"
        f.keychain_account = ref.keychain
        f.has_existing_keychain = true
      elseif ref.env and ref.env ~= "" then
        f.auth_mode = "env"
        f.env_var = ref.env
      elseif ref.dotenv and ref.dotenv ~= "" then
        f.auth_mode = "dotenv"
        f.dotenv_file = ref.dotenv
        f.dotenv_key = ref.key or "DATABASE_URL"
      elseif ref.prompt then
        f.auth_mode = "prompt"
      elseif ref.value and ref.value ~= "" then
        f.auth_mode = "prompt"
        f.pending_secret = ref.value
      end
    elseif type(ref) == "string" and ref ~= "" then
      f.pending_secret = ref
      f.auth_mode = kc.available and "keychain" or "prompt"
    end
  end

  return f
end

local function build_secret_ref(form, for_runtime)
  if form.auth_mode == "none" then
    return nil
  elseif form.auth_mode == "env" then
    if form.env_var == "" then
      return nil
    end
    return { env = form.env_var }
  elseif form.auth_mode == "dotenv" then
    if form.dotenv_file == "" or form.dotenv_key == "" then
      return nil
    end
    return { dotenv = form.dotenv_file, key = form.dotenv_key }
  elseif form.auth_mode == "keychain" then
    if for_runtime and form.pending_secret and form.pending_secret ~= "" then
      return { value = form.pending_secret }
    end
    local acct = (form.keychain_account and form.keychain_account ~= "") and form.keychain_account or form.name
    return { keychain = acct }
  elseif form.auth_mode == "prompt" then
    if for_runtime and form.pending_secret and form.pending_secret ~= "" then
      return { value = form.pending_secret }
    end
    return { prompt = true }
  end
  return nil
end

local function build_profile(form, for_runtime)
  local drv = form.driver or "postgres"
  local p = {
    name = vim.trim(form.name),
    driver = drv,
    environment = form.environment,
    readonly = form.readonly == true,
    history = form.history ~= false,
    base_dir = vim.fn.getcwd(),
  }

  local ref = build_secret_ref(form, for_runtime)
  if is_sqlite_driver(drv) then
    if form.mode == "url" then
      p.url = ref
    else
      p.path = vim.trim(form.path)
      if p.path ~= "" then
        p.database = (p.path == ":memory:") and ":memory:" or vim.fn.fnamemodify(p.path, ":t")
      end
    end
    return p
  end

  local tls = { mode = form.tls_mode }
  if (form.tls_mode == "verify-full" or form.tls_mode == "verify-ca") and form.ca_cert ~= "" then
    tls.ca_cert = form.ca_cert
  end
  p.tls = tls

  if form.mode == "url" then
    p.url = ref
  else
    p.host = vim.trim(form.host)
    p.port = tonumber(form.port) or 5432
    p.database = vim.trim(form.database)
    p.user = vim.trim(form.user)
    p.password = ref
  end

  return p
end

local function validate_form(form)
  if vim.trim(form.name) == "" then
    return "Profile name is required."
  end
  if form.mode == "url" then
    if form.auth_mode == "env" and vim.trim(form.env_var) == "" then
      return "Environment variable name is required for URL mode."
    end
    if form.auth_mode == "dotenv" and (vim.trim(form.dotenv_file) == "" or vim.trim(form.dotenv_key) == "") then
      return ".env file and key name are required for URL mode."
    end
    if form.auth_mode == "keychain" and not form.has_existing_keychain and (not form.pending_secret or form.pending_secret == "") then
      return "Set the URL secret (<CR> on URL Source or press 'u' to paste URL)."
    end
    if form.auth_mode == "none" then
      return "URL mode requires an env, .env, keychain, or prompt URL source."
    end
  elseif is_sqlite_driver(form.driver) then
    if vim.trim(form.path) == "" then
      return "SQLite file path (or :memory:) is required."
    end
  else
    if vim.trim(form.host) == "" then
      return "Host is required in structured mode."
    end
  end
  return nil
end

---Open the polished interactive Connection Editor modal.
---@param opts table|nil { existing?: table, on_saved?: fun(name: string, profile: table), on_close?: fun(), connect_after?: boolean, bind_buf?: integer }
function M.open(opts)
  opts = opts or {}
  local form = init_form(opts.existing)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "qaero-connection-form"

  local win = nil
  local row_meta = {} -- 1-based line -> { key, kind, hint }
  local nav_lines = {} -- ordered 1-based interactive line numbers
  local current_focus_key = form.is_edit and (is_sqlite_driver(form.driver) and "path" or "host") or "name"

  local function move_to_key(target_key)
    if not win or not vim.api.nvim_win_is_valid(win) then
      return
    end
    for lnum, meta in pairs(row_meta) do
      if meta.key == target_key then
        current_focus_key = target_key
        pcall(vim.api.nvim_win_set_cursor, win, { lnum, 2 })
        return
      end
    end
  end

  local function move_nav(delta)
    if #nav_lines == 0 or not win or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local cur = vim.api.nvim_win_get_cursor(win)[1]
    local idx = 1
    for i, l in ipairs(nav_lines) do
      if l == cur then
        idx = i
        break
      elseif l > cur then
        idx = delta > 0 and i or math.max(1, i - 1)
        vim.api.nvim_win_set_cursor(win, { nav_lines[idx], 2 })
        current_focus_key = row_meta[nav_lines[idx]].key
        return
      end
    end
    local next_idx = ((idx - 1 + delta) % #nav_lines) + 1
    vim.api.nvim_win_set_cursor(win, { nav_lines[next_idx], 2 })
    current_focus_key = row_meta[nav_lines[next_idx]].key
  end

  local function advance_after_edit()
    if not form.is_edit then
      move_nav(1)
    end
  end

  local function compute_sections()
    local is_sq = is_sqlite_driver(form.driver)
    local mode_label
    if is_sq then
      mode_label = form.mode == "url" and "Connection URL / .env" or "File Path / :memory:"
    else
      mode_label = form.mode == "url" and "Connection URL" or "Structured (Host / Port / DB)"
    end

    local conn_fields = {
      { key = "name", label = "Name", value = form.name ~= "" and form.name or "<required>", kind = "text", hint = "<CR>/i edit" },
      { key = "driver", label = "Driver", value = is_sq and "sqlite (local file / :memory:)" or "postgres (PostgreSQL)", kind = "cycle", hint = "h/l or <Space> switch" },
      { key = "mode", label = "Input Mode", value = mode_label, kind = "cycle", hint = "h/l or <Space> toggle" },
    }
    if form.mode == "structured" then
      if is_sq then
        conn_fields[#conn_fields + 1] = {
          key = "path",
          label = "File Path",
          value = form.path ~= "" and form.path or "<required>",
          kind = "text",
          hint = "<CR>/i path or :memory:",
        }
      else
        conn_fields[#conn_fields + 1] = { key = "host", label = "Host", value = form.host ~= "" and form.host or "<required>", kind = "text", hint = "<CR>/i edit" }
        conn_fields[#conn_fields + 1] = { key = "port", label = "Port", value = form.port, kind = "text", hint = "<CR>/i edit" }
        conn_fields[#conn_fields + 1] = { key = "database", label = "Database", value = form.database ~= "" and form.database or "(default)", kind = "text", hint = "<CR>/i edit" }
        conn_fields[#conn_fields + 1] = { key = "user", label = "User", value = form.user ~= "" and form.user or "(default)", kind = "text", hint = "<CR>/i edit" }
        conn_fields[#conn_fields + 1] = { key = "auth", label = "Password", value = describe_secret(form.auth_mode, form), kind = "picker", hint = "<CR> choose provider" }
      end
    else
      conn_fields[#conn_fields + 1] = { key = "auth", label = "URL Source", value = describe_secret(form.auth_mode, form), kind = "picker", hint = "<CR> choose source" }
    end

    local sec_fields = {}
    if not is_sq then
      sec_fields[#sec_fields + 1] = { key = "tls_mode", label = "TLS Mode", value = form.tls_mode, kind = "cycle", hint = "h/l cycle" }
      if form.tls_mode == "verify-full" or form.tls_mode == "verify-ca" then
        sec_fields[#sec_fields + 1] = {
          key = "ca_cert",
          label = "CA Cert",
          value = form.ca_cert ~= "" and form.ca_cert or "(system roots)",
          kind = "text",
          hint = "<CR>/i path",
        }
      end
    end
    sec_fields[#sec_fields + 1] = { key = "environment", label = "Environment", value = form.environment, kind = "cycle", hint = "h/l cycle" }
    sec_fields[#sec_fields + 1] = { key = "readonly", label = "Read-Only", value = form.readonly and "true [RO]" or "false", kind = "cycle", hint = "<Space> toggle" }
    sec_fields[#sec_fields + 1] = { key = "history", label = "Query History", value = form.history and "enabled" or "disabled", kind = "cycle", hint = "<Space> toggle" }
    sec_fields[#sec_fields + 1] = { key = "scope", label = "Save Scope", value = scope_label(form.scope), kind = "cycle", hint = "h/l cycle" }

    return conn_fields, sec_fields
  end

  local width = math.min(math.floor(vim.o.columns * 0.88), 84)

  local function render()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local prev_key = current_focus_key
    if win and vim.api.nvim_win_is_valid(win) then
      local cur_l = vim.api.nvim_win_get_cursor(win)[1]
      if row_meta[cur_l] then
        prev_key = row_meta[cur_l].key
      end
    end

    local lines = {}
    local hls = {}
    local virt_texts = {}
    row_meta = {}
    nav_lines = {}

    local function one_line(s)
      return tostring(s or ""):gsub("\r\n", " "):gsub("[\r\n]", " ")
    end

    local function push(text, hl)
      text = one_line(text)
      local lnum = #lines
      lines[#lines + 1] = text
      if hl then
        hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #text, hl = hl }
      end
      return lnum
    end

    local function push_action_row(key, hotkey_str, label, hint, hl)
      local lnum = #lines
      local hint_str = (hint and hint ~= "") and one_line(hint) or ""
      local prefix = string.format("    [%s] ", hotkey_str)
      local hint_w = (hint_str ~= "") and (ui_comp.display_width(hint_str) + 4) or 2
      local max_lbl_w = math.max(16, width - ui_comp.display_width(prefix) - hint_w)
      local clean_lbl = ui_comp.truncate_display(one_line(label), max_lbl_w)
      local text = prefix .. clean_lbl
      lines[#lines + 1] = text
      row_meta[#lines] = { key = key, kind = "action", hint = hint }
      nav_lines[#nav_lines + 1] = #lines
      hls[#hls + 1] = { line = lnum, col_start = 4, col_end = 4 + #hotkey_str + 2, hl = "QaeroKeycap" }
      hls[#hls + 1] = { line = lnum, col_start = 4 + #hotkey_str + 3, col_end = #text, hl = hl or "QaeroButton" }
      if hint_str ~= "" then
        virt_texts[#virt_texts + 1] = { line = lnum, text = hint_str }
      end
    end

    local function push_field_row(item)
      local lnum = #lines
      local hint_str = (item.hint and item.hint ~= "") and one_line(item.hint) or ""
      local hint_w = (hint_str ~= "") and (ui_comp.display_width(hint_str) + 4) or 2
      local max_val_w = math.max(16, width - 20 - hint_w)
      local val_str = ui_comp.truncate_display(one_line(item.value), max_val_w)
      local text = one_line(string.format("    %-14s  %s", item.label, val_str))
      lines[#lines + 1] = text
      row_meta[#lines] = { key = item.key, kind = item.kind, hint = item.hint }
      nav_lines[#nav_lines + 1] = #lines
      hls[#hls + 1] = { line = lnum, col_start = 4, col_end = 18, hl = "QaeroColumnHeader" }

      local val_start = 20
      if val_str == "<required>" then
        hls[#hls + 1] = { line = lnum, col_start = val_start, col_end = #text, hl = "QaeroTruncated" }
      elseif item.key == "environment" and form.environment == "production" then
        hls[#hls + 1] = { line = lnum, col_start = val_start, col_end = #text, hl = "QaeroEnvProd" }
      elseif item.key == "readonly" and form.readonly then
        hls[#hls + 1] = { line = lnum, col_start = val_start, col_end = #text, hl = "QaeroReadOnly" }
      elseif item.key == "auth" and (form.pending_secret or form.has_existing_keychain) then
        hls[#hls + 1] = { line = lnum, col_start = val_start, col_end = #text, hl = "QaeroConnected" }
      end

      if hint_str ~= "" then
        virt_texts[#virt_texts + 1] = { line = lnum, text = hint_str }
      end
    end

    -- Quick Import Section
    push("  Quick Setup", "QaeroSection")
    if form.clipboard_url then
      push_action_row(
        "action_paste_url",
        "u",
        "Fill from Clipboard URL  (" .. security.redact(form.clipboard_url):sub(1, 36) .. ")",
        "detected!",
        "QaeroConnected"
      )
    else
      push_action_row("action_paste_url", "u", "Paste URL / SQLite Path", "postgres://, sqlite://, .db", "QaeroButton")
    end
    push_action_row("action_import_dotenv", "E", "Import from Project .env", "safe reference only", "QaeroButton")

    -- Connection Fields
    local conn_fields, sec_fields = compute_sections()
    push("")
    push("  Connection", "QaeroSection")
    for _, item in ipairs(conn_fields) do
      push_field_row(item)
    end

    -- Security & Storage Fields
    push("")
    push("  Security & Storage", "QaeroSection")
    for _, item in ipairs(sec_fields) do
      push_field_row(item)
    end

    -- Bottom Action Buttons
    push("")
    push("  Actions", "QaeroSection")
    push_action_row("action_test", "t", "Test Connection Live", "checks auth & TLS", "QaeroAccent")
    local save_label = form.is_edit and "Save Changes" or "Save & Connect"
    push_action_row("action_save", "s", save_label, "<C-s>", "QaeroConnected")

    if form.status_line and form.status_line ~= "" then
      push("")
      for _, sl in ipairs(vim.split(form.status_line:gsub("\r\n", "\n"), "\n", { plain = true })) do
        push("  " .. sl, form.status_hl or "QaeroHint")
      end
    end

    push("")

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false

    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, h in ipairs(hls) do
      pcall(vim.api.nvim_buf_add_highlight, buf, ns, h.hl, h.line, h.col_start, h.col_end)
    end
    for _, vt in ipairs(virt_texts) do
      ui_comp.set_right_virt_text(buf, ns, vt.line, lines[vt.line + 1] or "", vt.text .. "  ", "QaeroHint", width, 2)
    end

    if win and vim.api.nvim_win_is_valid(win) then
      local max_h = math.floor(vim.o.lines * 0.84)
      local new_h = math.min(max_h, math.max(18, #lines))
      pcall(vim.api.nvim_win_set_config, win, {
        relative = "editor",
        width = width,
        height = new_h,
        row = math.max(1, math.floor((vim.o.lines - new_h) / 2) - 1),
        col = math.max(1, math.floor((vim.o.columns - width) / 2)),
      })
      if prev_key then
        move_to_key(prev_key)
      elseif #nav_lines > 0 then
        pcall(vim.api.nvim_win_set_cursor, win, { nav_lines[1], 2 })
      end
    end
  end

  local function close_modal(skip_on_close)
    form.pending_secret = nil -- always wipe in-memory secret
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
      win = nil
    end
    if not skip_on_close and opts.on_close then
      opts.on_close()
    end
  end

  local function parse_and_apply_url(raw_url)
    form.status_line = "Parsing connection URL / path..."
    form.status_hl = "QaeroHint"
    render()

    rpc.request("profile.parse_url", { url = vim.trim(raw_url) }, function(err, res)
      if err then
        form.status_line = "✖ " .. security.redact(err.message or "Invalid URL or SQLite path")
        form.status_hl = "QaeroError"
        render()
        return
      end
      local p = res.parsed or {}
      form.mode = "structured"
      form.clipboard_url = nil
      if form.name == "" and p.suggested_name and p.suggested_name ~= "" then
        form.name = p.suggested_name
        form.keychain_account = p.suggested_name
      end

      if is_sqlite_driver(p.driver) then
        form.driver = "sqlite"
        form.path = p.path or ""
        form.database = p.database or ""
        if p.readonly then
          form.readonly = true
        end
        form.auth_mode = "none"
        form.pending_secret = nil
        form.status_line = "✓ Parsed SQLite: " .. (p.path or "") .. ". Press [t] to test or [s] to save!"
      else
        form.driver = "postgres"
        form.host = p.host or form.host
        form.port = tostring(p.port or 5432)
        form.database = p.database or ""
        form.user = p.user or ""
        if p.tls_mode and p.tls_mode ~= "" then
          form.tls_mode = p.tls_mode
        end
        if p.has_password and res.password then
          form.pending_secret = res.password
          local kc = store.keychain_info()
          form.auth_mode = kc.available and "keychain" or "prompt"
          form.status_line = string.format(
            "✓ Parsed %s (password extracted safely -> %s). Press [t] to test or [s] to save!",
            p.redacted_url or "",
            kc.available and "OS Keychain on save" or "memory/prompt"
          )
        else
          form.auth_mode = "none"
          form.status_line = "✓ Parsed " .. (p.redacted_url or "URL") .. ". Press [t] to test or [s] to save!"
        end
      end
      form.status_hl = "QaeroConnected"
      current_focus_key = "action_test"
      render()
    end)
  end

  local function paste_url()
    if form.clipboard_url then
      local url = form.clipboard_url
      parse_and_apply_url(url)
      return
    end
    ui_comp.input({
      title = "Paste URL or SQLite path (postgres://, sqlite://, ./app.db, :memory:)",
    }, function(raw)
      if not raw or vim.trim(raw) == "" then
        return
      end
      parse_and_apply_url(raw)
    end)
  end

  local function import_dotenv()
    local dir = vim.fn.getcwd()
    form.status_line = "Scanning .env* files in " .. dir .. "..."
    form.status_hl = "QaeroHint"
    render()

    rpc.request("profile.scan_dotenv", { dir = dir }, function(err, res)
      if err then
        form.status_line = "✖ " .. security.redact(err.message or "Failed scanning .env")
        form.status_hl = "QaeroError"
        render()
        return
      end
      local cands = res.candidates or {}
      if #cands == 0 then
        form.status_line = "No database variables found in .env* files under " .. dir
        form.status_hl = "QaeroTruncated"
        render()
        return
      end

      picker.select_native(cands, {
        title = "Import from .env (saves safe reference only)",
        width = math.min(math.max(width, 64), math.floor(vim.o.columns * 0.86)),
        format_item = function(c)
          local drv_tag = (c.driver and c.driver ~= "") and ("[" .. c.driver .. "] ") or ""
          return string.format("%s%s :: %s  —  %s", drv_tag, c.file, c.key ~= "" and c.key or "(PG*)", c.preview or "")
        end,
      }, function(chosen)
        if not chosen then
          return
        end
        if chosen.driver and chosen.driver ~= "" then
          form.driver = is_sqlite_driver(chosen.driver) and "sqlite" or "postgres"
        end
        if form.name == "" and chosen.suggested_name and chosen.suggested_name ~= "" then
          form.name = chosen.suggested_name
        end
        if chosen.environment and chosen.environment ~= "" then
          form.environment = chosen.environment
        end
        if chosen.kind == "url" then
          form.mode = "url"
          form.auth_mode = "dotenv"
          form.dotenv_file = chosen.file
          form.dotenv_key = chosen.key
          form.pending_secret = nil
          form.status_line = string.format("✓ Linked %s :: %s (no secret copied). Press [t] to test or [s] to save!", chosen.file, chosen.key)
        else
          form.mode = "structured"
          if chosen.key and chosen.key ~= "" then
            form.auth_mode = "dotenv"
            form.dotenv_file = chosen.file
            form.dotenv_key = chosen.key
          end
          form.status_line = string.format("✓ Linked %s (%s). Press [t] to test or [s] to save!", chosen.file, chosen.preview or "")
        end
        form.status_hl = "QaeroConnected"
        current_focus_key = "action_test"
        render()
      end)
    end)
  end

  local function test_connection()
    local verr = validate_form(form)
    if verr then
      form.status_line = "✖ " .. verr
      form.status_hl = "QaeroError"
      render()
      return
    end
    local runtime_prof = build_profile(form, true)
    local payload, perr = security.prepare_profile(runtime_prof.name, runtime_prof, true)
    if perr then
      form.status_line = "✖ " .. perr
      form.status_hl = "QaeroError"
      render()
      return
    end

    form.status_line = "⏳ Testing connection..."
    form.status_hl = "QaeroHint"
    render()

    rpc.request("connection.test", { profile = payload }, function(err, res)
      if err then
        local info = require("qaero.connections").classify_error(err.message)
        form.status_line = string.format("✖ [%s] %s\n  Hint: %s", info.category, info.message, info.hint)
        form.status_hl = "QaeroError"
      else
        local sum = res.summary or {}
        local tls_part = (sum.tls_mode and sum.tls_mode ~= "") and (" · TLS=" .. sum.tls_mode) or ""
        form.status_line = string.format(
          "✓ Connected: %s (%d ms · db=%s%s)",
          sum.server_info or sum.driver or "OK",
          res.latency_ms or 0,
          sum.database or "?",
          tls_part
        )
        form.status_hl = "QaeroConnected"
        current_focus_key = "action_save"
      end
      render()
    end)
  end

  local function save_profile()
    local verr = validate_form(form)
    if verr then
      form.status_line = "✖ " .. verr
      form.status_hl = "QaeroError"
      render()
      return
    end

    local storage_prof = build_profile(form, false)
    local sec_pw = (form.mode == "structured") and form.pending_secret or ""
    local sec_url = (form.mode == "url") and form.pending_secret or ""

    form.status_line = "Saving profile..."
    form.status_hl = "QaeroHint"
    render()

    store.save({
      scope = form.scope,
      project_dir = vim.fn.getcwd(),
      profile = storage_prof,
      secret_password = sec_pw,
      secret_url = sec_url,
    }, function(err, res)
      if err then
        form.status_line = "✖ Save failed: " .. security.redact(err.message or "")
        form.status_hl = "QaeroError"
        render()
        return
      end

      -- If profile was renamed while editing a saved profile, migrate buffer bindings & clean up old name.
      if form.is_edit and form.original_name and form.original_name ~= storage_prof.name then
        local conns = require("qaero.connections")
        if conns.get_active(form.original_name) then
          conns.disconnect(form.original_name)
        end
        conns.rebind_buffers(form.original_name, storage_prof.name)
        if form.original_source == form.scope and form.scope ~= "ephemeral" and form.scope ~= "config" then
          store.delete(form.original_name, { scope = form.scope })
        end
      end

      local saved_name = storage_prof.name
      local saved_scope = form.scope
      close_modal(true)

      vim.notify(string.format("Qaero: Saved connection %q (%s).", saved_name, saved_scope), vim.log.levels.INFO)

      if opts.on_saved then
        opts.on_saved(saved_name, res and res.profile or storage_prof)
      elseif opts.connect_after ~= false then
        require("qaero.connections").connect(saved_name, { bind_buf = opts.bind_buf })
      end
    end)
  end

  local function edit_auth()
    local kc = store.keychain_info()
    local choices = {}
    if kc.available then
      choices[#choices + 1] = {
        id = "keychain",
        label = string.format("OS Keychain (%s) — recommended, zero plaintext", kc.backend),
      }
    end
    choices[#choices + 1] = { id = "env", label = "Environment variable ({ env = 'VAR' })" }
    choices[#choices + 1] = { id = "dotenv", label = "Project .env file reference ({ dotenv = '.env', key = '...' })" }
    choices[#choices + 1] = { id = "prompt", label = "Prompt on connect (inputsecret, never saved)" }
    if form.mode == "structured" then
      choices[#choices + 1] = { id = "none", label = "No password (trust / peer auth)" }
    end

    picker.select_native(choices, {
      title = form.mode == "url" and "Select URL Secret Source" or "Select Password Source",
      width = math.min(width, 72),
      format_item = function(c)
        return c.label
      end,
    }, function(chosen)
      if not chosen then
        return
      end
      form.auth_mode = chosen.id
      if chosen.id == "keychain" then
        local label = form.mode == "url" and "connection URL" or "password"
        ui_comp.input({
          title = string.format("Enter %s for OS Keychain (empty keeps existing)", label),
          secret = true,
        }, function(sec)
          if sec and sec ~= "" then
            form.pending_secret = sec
          end
          if form.keychain_account == "" and form.name ~= "" then
            form.keychain_account = form.name
          end
          render()
        end)
      elseif chosen.id == "env" then
        local default_var = form.env_var ~= "" and form.env_var or (form.mode == "url" and "DATABASE_URL" or "PGPASSWORD")
        ui_comp.input({ title = "Environment variable name", default = default_var }, function(val)
          if val and vim.trim(val) ~= "" then
            form.env_var = vim.trim(val)
          end
          render()
        end)
      elseif chosen.id == "dotenv" then
        ui_comp.input({ title = ".env file path (relative to project)", default = form.dotenv_file }, function(fpath)
          if not fpath or vim.trim(fpath) == "" then
            render()
            return
          end
          form.dotenv_file = vim.trim(fpath)
          ui_comp.input({ title = "Key name in " .. form.dotenv_file, default = form.dotenv_key }, function(k)
            if k and vim.trim(k) ~= "" then
              form.dotenv_key = vim.trim(k)
            end
            render()
          end)
        end)
      else
        render()
      end
    end)
  end

  local function activate_row(key, delta)
    delta = delta or 1
    if key == "action_paste_url" then
      paste_url()
    elseif key == "action_import_dotenv" then
      import_dotenv()
    elseif key == "action_test" then
      test_connection()
    elseif key == "action_save" then
      save_profile()
    elseif key == "name" then
      ui_comp.input({ title = "Profile name", default = form.name }, function(v)
        if v ~= nil then
          form.name = vim.trim(v)
          if form.keychain_account == "" or form.keychain_account == form.original_name then
            form.keychain_account = form.name
          end
          render()
          advance_after_edit()
        end
      end)
    elseif key == "driver" then
      form.driver = cycle_list(DRIVERS, form.driver, delta)
      render()
    elseif key == "path" then
      ui_comp.input({ title = "SQLite file path (or :memory:)", default = form.path }, function(v)
        if v ~= nil then
          form.path = vim.trim(v)
          render()
          advance_after_edit()
        end
      end)
    elseif key == "mode" then
      form.mode = (form.mode == "structured") and "url" or "structured"
      if form.mode == "url" and form.auth_mode == "none" then
        form.auth_mode = "env"
      end
      render()
    elseif key == "host" then
      ui_comp.input({ title = "Host", default = form.host }, function(v)
        if v ~= nil then
          form.host = vim.trim(v)
          render()
          advance_after_edit()
        end
      end)
    elseif key == "port" then
      ui_comp.input({ title = "Port", default = form.port }, function(v)
        if v ~= nil and tonumber(v) then
          form.port = tostring(tonumber(v))
          render()
          advance_after_edit()
        end
      end)
    elseif key == "database" then
      ui_comp.input({ title = "Database", default = form.database }, function(v)
        if v ~= nil then
          form.database = vim.trim(v)
          render()
          advance_after_edit()
        end
      end)
    elseif key == "user" then
      ui_comp.input({ title = "User", default = form.user }, function(v)
        if v ~= nil then
          form.user = vim.trim(v)
          render()
          advance_after_edit()
        end
      end)
    elseif key == "auth" then
      edit_auth()
    elseif key == "tls_mode" then
      form.tls_mode = cycle_list(TLS_MODES, form.tls_mode, delta)
      render()
    elseif key == "ca_cert" then
      ui_comp.input({ title = "CA Cert PEM path (empty for system roots)", default = form.ca_cert }, function(v)
        if v ~= nil then
          form.ca_cert = vim.trim(v)
          render()
        end
      end)
    elseif key == "environment" then
      form.environment = cycle_list(ENVIRONMENTS, form.environment, delta)
      if form.environment == "production" and not form.is_edit then
        form.readonly = true
        form.history = false
      end
      render()
    elseif key == "readonly" then
      form.readonly = not form.readonly
      render()
    elseif key == "history" then
      form.history = not form.history
      render()
    elseif key == "scope" then
      form.scope = cycle_list(SCOPES, form.scope, delta)
      render()
    end
  end

  local function show_modal_help()
    require("qaero.ui.menu").show_help("Connection Editor Help", {
      {
        title = "Editing Fields",
        items = {
          { key = "<CR>", label = "Edit current field / activate button", desc = "Also `i` or `c`" },
          { key = "h / l", label = "Cycle enum / toggle boolean values", desc = "Also <Space>" },
          { key = "<Tab>", label = "Jump to next field", desc = "<S-Tab> previous" },
        },
      },
      {
        title = "Shortcuts",
        items = {
          { key = "u", label = "Paste PostgreSQL URL (or fill from clipboard)", action = paste_url },
          { key = "E", label = "Import from workspace .env file", action = import_dotenv },
          { key = "t", label = "Test connection live", action = test_connection },
          { key = "s", label = "Save & Connect", desc = "Also <C-s>", action = save_profile },
          { key = "q", label = "Cancel and wipe unsaved secrets", desc = "Also <Esc>", action = function() close_modal() end },
        },
      },
    })
  end

  local title = form.is_edit and (" Edit Connection: " .. form.name .. " ") or " New Database Connection "
  local init_h = 22
  win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = init_h,
    row = math.max(1, math.floor((vim.o.lines - init_h) / 2) - 1),
    col = math.max(1, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = theme.border_style(),
    zindex = 60,
    title = title,
    title_pos = "center",
    footer = " <CR>/i Edit · h/l Cycle · u URL · E .env · t Test · s Save · ? Help ",
    footer_pos = "center",
  })
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.wo[win].winhighlight = theme.winhighlight(true)

  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
  end

  local activate_current = function(delta)
    local line = vim.api.nvim_win_get_cursor(win)[1]
    local meta = row_meta[line]
    if meta then
      activate_row(meta.key, delta)
    end
  end

  map("<CR>", function() activate_current(1) end, "Edit or activate field")
  map("i", function() activate_current(1) end, "Edit current field")
  map("c", function() activate_current(1) end, "Change current field")
  map("<Space>", function() activate_current(1) end, "Cycle or activate field")
  map("l", function()
    local meta = row_meta[vim.api.nvim_win_get_cursor(win)[1]]
    if meta and meta.kind == "cycle" then
      activate_row(meta.key, 1)
    end
  end, "Cycle value forward")
  map("<Right>", function()
    local meta = row_meta[vim.api.nvim_win_get_cursor(win)[1]]
    if meta and meta.kind == "cycle" then
      activate_row(meta.key, 1)
    end
  end, "Cycle value forward")
  map("h", function()
    local meta = row_meta[vim.api.nvim_win_get_cursor(win)[1]]
    if meta and meta.kind == "cycle" then
      activate_row(meta.key, -1)
    end
  end, "Cycle value backward")
  map("<Left>", function()
    local meta = row_meta[vim.api.nvim_win_get_cursor(win)[1]]
    if meta and meta.kind == "cycle" then
      activate_row(meta.key, -1)
    end
  end, "Cycle value backward")

  map("j", function() move_nav(1) end, "Next field")
  map("<Down>", function() move_nav(1) end, "Next field")
  map("<Tab>", function() move_nav(1) end, "Next field")
  map("k", function() move_nav(-1) end, "Previous field")
  map("<Up>", function() move_nav(-1) end, "Previous field")
  map("<S-Tab>", function() move_nav(-1) end, "Previous field")

  map("u", paste_url, "Paste PostgreSQL URL")
  map("E", import_dotenv, "Import from .env file")
  map("t", test_connection, "Test connection")
  map("s", save_profile, "Save and connect")
  map("<C-s>", save_profile, "Save and connect")
  map("?", show_modal_help, "Show modal help")
  map("q", function() close_modal() end, "Cancel")
  map("<Esc>", function() close_modal() end, "Cancel")

  if rpc.is_running() then
    store.sync(function()
      render()
    end)
  end

  render()
  return buf, win
end

return M
