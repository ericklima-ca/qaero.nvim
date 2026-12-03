-- Unified floating Connections Manager Dashboard (:QaeroConnections / <leader>dC).
-- View, connect, disconnect, test, add, edit, delete, and quick-connect all databases in one place.

local config = require("qaero.config")
local connections = require("qaero.connections")
local store = require("qaero.connections.store")
local security = require("qaero.security")
local menu = require("qaero.ui.menu")
local theme = require("qaero.ui.theme")
local ui_comp = require("qaero.ui.components")

local M = {}

local ns = vim.api.nvim_create_namespace("qaero_conn_manager")

local function describe_target(prof)
  local drv = (prof.driver or ""):lower()
  if drv == "sqlite" or drv == "sqlite3" or (prof.path and prof.path ~= "") then
    if prof.path and prof.path ~= "" then
      return "sqlite:" .. prof.path
    end
    if type(prof.url) == "table" then
      if prof.url.dotenv then
        return string.format("sqlite:%s::%s", prof.url.dotenv, prof.url.key or "?")
      elseif prof.url.env then
        return "sqlite:$" .. prof.url.env
      elseif prof.url.keychain then
        return "sqlite:keychain:" .. prof.url.keychain
      end
    end
    if prof.database and prof.database ~= "" then
      return "sqlite:" .. prof.database
    end
    return "sqlite"
  end
  if prof.host and prof.host ~= "" then
    local port = prof.port and (":" .. tostring(prof.port)) or ""
    local db = (prof.database and prof.database ~= "") and ("/" .. prof.database) or ""
    return prof.host .. port .. db
  end
  if type(prof.url) == "table" then
    if prof.url.dotenv then
      return string.format("%s::%s", prof.url.dotenv, prof.url.key or "?")
    elseif prof.url.env then
      return "$" .. prof.url.env
    elseif prof.url.keychain then
      return "keychain:" .. prof.url.keychain
    elseif prof.url.prompt then
      return "(prompt URL)"
    end
  end
  return "(url)"
end

local function describe_auth_short(prof)
  local drv = (prof.driver or ""):lower()
  local ref = prof.password or prof.url
  if type(ref) == "table" then
    if ref.keychain then
      return "keychain"
    elseif ref.dotenv then
      return ".env"
    elseif ref.env then
      return "env"
    elseif ref.prompt then
      return "prompt"
    elseif ref.value then
      return "session"
    end
  elseif prof.prompt_password then
    return "prompt"
  end
  if drv == "sqlite" or drv == "sqlite3" or (prof.path and prof.path ~= "") then
    return "sqlite"
  end
  return "none"
end

---Prompt for a one-off ephemeral PostgreSQL/SQLite URL or SQLite path (uses clipboard automatically if detected).
---@param bind_buf integer|nil
---@param cb fun(err, entry)|nil
function M.quick_connect_prompt(bind_buf, cb)
  local default_url = ""
  for _, reg in ipairs({ "+", "*" }) do
    local ok, val = pcall(vim.fn.getreg, reg)
    if ok and type(val) == "string" and connections.is_connection_url(val) then
      default_url = vim.trim(val)
      break
    end
  end

  ui_comp.input({
    title = "Quick-connect URL or SQLite path (postgres://, sqlite://, ./app.db, :memory:)",
    default = default_url,
  }, function(raw)
    if not raw or vim.trim(raw) == "" then
      return
    end
    connections.quick_connect_url(raw, {
      bind_buf = (bind_buf and vim.api.nvim_buf_is_valid(bind_buf) and vim.bo[bind_buf].filetype == "sql") and bind_buf
        or nil,
    }, cb)
  end)
end

---Open the floating Connections Manager Dashboard.
---@param opts table|nil { bind_buf?: integer, on_selected?: fun(name: string, entry: table) }
---@return integer, integer
function M.open(opts)
  opts = opts or {}
  local bind_buf = opts.bind_buf
  if bind_buf and (not vim.api.nvim_buf_is_valid(bind_buf) or vim.bo[bind_buf].filetype ~= "sql") then
    bind_buf = nil
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "qaero-connections"

  local win = nil
  local row_targets = {} -- 1-based line -> { kind, name }
  local nav_lines = {}
  local status_banner = nil
  local status_hl = "QaeroHint"
  local test_results = {} -- profile_name -> { text, hl }

  local width = math.min(math.floor(vim.o.columns * 0.86), 88)

  local function close_win()
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
      win = nil
    end
  end

  local function render()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local prev_line = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_cursor(win)[1] or nil

    local lines = {}
    local hls = {}
    local virt_texts = {}
    row_targets = {}
    nav_lines = {}

    local function push(text, hl)
      text = tostring(text or ""):gsub("\r\n", " "):gsub("[\r\n]", " ")
      local lnum = #lines
      lines[#lines + 1] = text
      if hl then
        hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #text, hl = hl }
      end
      return lnum
    end

    local kc = store.keychain_info()
    local kc_str = kc.available and ("Keychain: " .. kc.backend) or "Keychain: unavailable"
    push(string.format("  %s  ·  Store: %s", kc_str, store.user_store_path()), "QaeroHint")

    local ps = store.project_status()
    if ps and ps.found and not ps.trusted then
      push("")
      local lnum = #lines
      local txt = string.format(
        "  ⚠ Project .qaero.json found (%d profile(s): %s) — press [T] or <CR> to trust",
        #(ps.profile_names or {}),
        table.concat(ps.profile_names or {}, ", ")
      )
      lines[#lines + 1] = txt
      hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #txt, hl = "QaeroUncertain" }
      row_targets[#lines] = { kind = "trust_project" }
      nav_lines[#nav_lines + 1] = #lines
    end

    push("")
    push("  Saved & Configured Profiles", "QaeroSection")

    local all = store.get_all()
    local names = store.list_names()

    if #names == 0 then
      push("    (No connections registered yet — press [a] to add one, or [u] to quick-connect a URL)", "Comment")
    else
      for _, name in ipairs(names) do
        local prof = all[name] or {}
        local entry = connections.get_active(name)
        local dot = "○"
        local dot_hl = "QaeroDisconnected"
        if entry and entry.state == "connected" then
          dot = "●"
          dot_hl = "QaeroConnected"
        elseif entry and entry.state == "uncertain" then
          dot = "⚠"
          dot_hl = "QaeroUncertain"
        end

        local env = (prof.environment and prof.environment ~= "") and prof.environment:upper() or "DEV"
        local ro = prof.readonly and " [RO]" or ""
        local target = describe_target(prof)
        local auth = describe_auth_short(prof)
        local src = prof._source or "config"

        local line = string.format("    %s %-18s  %-28s  [%s]%s", dot, name, target:sub(1, 28), env, ro)
        local lnum = #lines
        lines[#lines + 1] = line
        row_targets[#lines] = { kind = "profile", name = name }
        nav_lines[#nav_lines + 1] = #lines

        hls[#hls + 1] = { line = lnum, col_start = 4, col_end = 4 + #dot, hl = dot_hl }
        if env == "PRODUCTION" then
          local es = line:find("%[PRODUCTION%]")
          if es then
            hls[#hls + 1] = { line = lnum, col_start = es - 1, col_end = es + 11, hl = "QaeroEnvProd" }
          end
        end

        local right_tag = string.format("%s · %s", auth, src)
        local tr = test_results[name]
        if tr then
          virt_texts[#virt_texts + 1] = { line = lnum, text = tr.text .. "  ", hl = tr.hl }
        else
          virt_texts[#virt_texts + 1] = { line = lnum, text = right_tag .. "  ", hl = "QaeroHint" }
        end
      end
    end

    push("")
    push("  Quick Actions", "QaeroSection")
    local add_lnum = #lines
    local add_txt = "    [a] Add New Connection  (Modal · Paste URL · Import .env)"
    lines[#lines + 1] = add_txt
    row_targets[#lines] = { kind = "add" }
    nav_lines[#nav_lines + 1] = #lines
    hls[#hls + 1] = { line = add_lnum, col_start = 4, col_end = 7, hl = "QaeroKeycap" }
    hls[#hls + 1] = { line = add_lnum, col_start = 8, col_end = #add_txt, hl = "QaeroConnected" }

    local qc_lnum = #lines
    local qc_txt = "    [u] Quick-Connect URL / SQLite File  (session only, not saved)"
    lines[#lines + 1] = qc_txt
    row_targets[#lines] = { kind = "quick_url" }
    nav_lines[#nav_lines + 1] = #lines
    hls[#hls + 1] = { line = qc_lnum, col_start = 4, col_end = 7, hl = "QaeroKeycap" }
    hls[#hls + 1] = { line = qc_lnum, col_start = 8, col_end = #qc_txt, hl = "QaeroButton" }

    if status_banner and status_banner ~= "" then
      push("")
      for _, sl in ipairs(vim.split(status_banner:gsub("\r\n", "\n"), "\n", { plain = true })) do
        push("  " .. sl, status_hl)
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
      ui_comp.set_right_virt_text(buf, ns, vt.line, lines[vt.line + 1] or "", vt.text, vt.hl or "QaeroHint", width, 2)
    end

    if win and vim.api.nvim_win_is_valid(win) then
      local max_h = math.floor(vim.o.lines * 0.8)
      local height = math.min(max_h, math.max(12, #lines))
      pcall(vim.api.nvim_win_set_config, win, {
        relative = "editor",
        width = width,
        height = height,
        row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1),
        col = math.max(1, math.floor((vim.o.columns - width) / 2)),
      })
      if prev_line and row_targets[prev_line] then
        pcall(vim.api.nvim_win_set_cursor, win, { prev_line, 4 })
      elseif #nav_lines > 0 then
        pcall(vim.api.nvim_win_set_cursor, win, { nav_lines[1], 4 })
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
      end
    end
    local next_idx = ((idx - 1 + delta) % #nav_lines) + 1
    vim.api.nvim_win_set_cursor(win, { nav_lines[next_idx], 4 })
  end

  local function selected_profile()
    if not win or not vim.api.nvim_win_is_valid(win) then
      return nil
    end
    local t = row_targets[vim.api.nvim_win_get_cursor(win)[1]]
    if t and t.kind == "profile" then
      return t.name
    end
    return nil
  end

  local function do_connect(name)
    status_banner = string.format("⏳ Connecting to %s...", name)
    status_hl = "QaeroHint"
    render()

    connections.connect(name, { bind_buf = bind_buf }, function(err, entry)
      if err then
        status_banner = "✖ " .. security.redact(err.message or "connection failed")
        status_hl = "QaeroError"
        render()
        return
      end
      close_win()
      if opts.on_selected then
        opts.on_selected(name, entry)
      else
        vim.notify(string.format("Qaero: Connected to %s", name), vim.log.levels.INFO)
      end
    end)
  end

  local function do_test(name)
    if not name then
      return
    end
    test_results[name] = { text = "⏳ testing...", hl = "QaeroHint" }
    render()
    connections.test(name, function(err, res)
      if err then
        local info = connections.classify_error(err.message)
        test_results[name] = { text = "✖ " .. info.category, hl = "QaeroError" }
        status_banner = string.format("✖ %s [%s]: %s\n  Hint: %s", name, info.category, info.message, info.hint)
        status_hl = "QaeroError"
      else
        test_results[name] = {
          text = string.format("✓ OK (%dms)", res.latency_ms or 0),
          hl = "QaeroConnected",
        }
        local tls_part = (res.summary and res.summary.tls_mode and res.summary.tls_mode ~= "")
            and (" (TLS " .. res.summary.tls_mode .. ")")
          or ""
        status_banner = string.format(
          "✓ %s: %s%s",
          name,
          (res.summary and res.summary.server_info) or "OK",
          tls_part
        )
        status_hl = "QaeroConnected"
      end
      render()
    end)
  end

  local function do_add()
    close_win()
    require("qaero.connections.modal").open({
      bind_buf = bind_buf,
      connect_after = true,
      on_saved = function(saved_name)
        if opts.on_selected then
          connections.connect(saved_name, { bind_buf = bind_buf }, function(err, entry)
            if not err then
              opts.on_selected(saved_name, entry)
            end
          end)
        else
          connections.connect(saved_name, { bind_buf = bind_buf })
        end
      end,
      on_close = function()
        M.open(opts)
      end,
    })
  end

  local function do_edit(name)
    if not name then
      return
    end
    local existing = connections.get_profile_config(name)
    if not existing then
      return
    end
    close_win()
    require("qaero.connections.modal").open({
      existing = existing,
      connect_after = false,
      on_saved = function()
        M.open(opts)
      end,
      on_close = function()
        M.open(opts)
      end,
    })
  end

  local function do_delete(name)
    if not name then
      return
    end
    connections.delete_interactive(name)
    vim.defer_fn(render, 200)
  end

  local function open_row_menu()
    local name = selected_profile()
    if not name then
      return
    end
    local entry = connections.get_active(name)
    local is_conn = entry and entry.state == "connected"
    local items = {
      {
        key = "c",
        label = is_conn and "Use / Bind Active Connection" or "Connect",
        hl = "QaeroConnected",
        action = function()
          do_connect(name)
        end,
      },
      {
        key = "t",
        label = "Test Connectivity & TLS",
        action = function()
          do_test(name)
        end,
      },
      {
        key = "n",
        label = "Open New SQL Scratchpad for " .. name,
        action = function()
          close_win()
          require("qaero.editor").open_scratch({ profile = name })
        end,
      },
      {
        key = "e",
        label = "Edit Profile",
        action = function()
          do_edit(name)
        end,
      },
    }
    if is_conn then
      items[#items + 1] = {
        key = "x",
        label = "Disconnect",
        hl = "QaeroTruncated",
        action = function()
          connections.disconnect(name, function()
            render()
          end)
        end,
      }
    end
    items[#items + 1] = {
      key = "D",
      label = "Delete Saved Profile",
      hl = "QaeroError",
      action = function()
        do_delete(name)
      end,
    }
    menu.open_actions("Connection: " .. name, items)
  end

  local function show_help()
    menu.show_help("Connections Manager Help", {
      {
        title = "Selected Profile",
        items = {
          { key = "<CR>", label = "Connect / use selected profile" },
          { key = "m", label = "Open action menu for selected profile", action = open_row_menu },
          { key = "e", label = "Edit selected profile in modal", action = function() do_edit(selected_profile()) end },
          { key = "t", label = "Test selected profile live", action = function() do_test(selected_profile()) end },
          { key = "x", label = "Disconnect selected profile", action = function()
            local n = selected_profile()
            if n then connections.disconnect(n, render) end
          end },
          { key = "D", label = "Delete saved/project/session profile", action = function() do_delete(selected_profile()) end },
        },
      },
      {
        title = "New Connections",
        items = {
          { key = "a", label = "Add new connection (Modal / URL / .env)", action = do_add },
          { key = "u", label = "Quick-connect URL (ephemeral session)", action = function()
            M.quick_connect_prompt(bind_buf, function() render() end)
          end },
          { key = "T", label = "Trust project .qaero.json", action = function()
            store.prompt_trust_project(function() render() end)
          end },
        },
      },
    })
  end

  win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = 16,
    row = math.max(1, math.floor((vim.o.lines - 16) / 2) - 1),
    col = math.max(1, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = theme.border_style(),
    zindex = 60,
    title = " Qaero Connections ",
    title_pos = "center",
    footer = " <CR> Connect · a Add · e Edit · t Test · D Delete · m Menu · ? Help · q Close ",
    footer_pos = "center",
  })
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.wo[win].winhighlight = theme.winhighlight(true)

  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
  end

  map("<CR>", function()
    local t = row_targets[vim.api.nvim_win_get_cursor(win)[1]]
    if not t then
      return
    end
    if t.kind == "profile" then
      do_connect(t.name)
    elseif t.kind == "add" then
      do_add()
    elseif t.kind == "quick_url" then
      M.quick_connect_prompt(bind_buf, function(err)
        if not err then
          close_win()
        else
          render()
        end
      end)
    elseif t.kind == "trust_project" then
      store.prompt_trust_project(function()
        render()
      end)
    end
  end, "Activate selected item")

  map("j", function() move_nav(1) end, "Next")
  map("<Down>", function() move_nav(1) end, "Next")
  map("<Tab>", function() move_nav(1) end, "Next")
  map("k", function() move_nav(-1) end, "Previous")
  map("<Up>", function() move_nav(-1) end, "Previous")
  map("<S-Tab>", function() move_nav(-1) end, "Previous")
  map("a", do_add, "Add new connection")
  map("e", function() do_edit(selected_profile()) end, "Edit connection")
  map("t", function() do_test(selected_profile()) end, "Test connection")
  map("x", function()
    local n = selected_profile()
    if n then
      connections.disconnect(n, function()
        render()
      end)
    end
  end, "Disconnect profile")
  map("D", function() do_delete(selected_profile()) end, "Delete profile")
  map("u", function()
    M.quick_connect_prompt(bind_buf, function(err)
      if not err then
        close_win()
      else
        render()
      end
    end)
  end, "Quick-connect URL")
  map("T", function()
    store.prompt_trust_project(function()
      render()
    end)
  end, "Trust project .qaero.json")
  map("m", open_row_menu, "Open action menu")
  map("?", show_help, "Show help")
  map("q", close_win, "Close")
  map("<Esc>", close_win, "Close")

  render()
  -- Sync latest user & project profiles in background
  store.sync(function()
    render()
  end)

  return buf, win
end

return M
