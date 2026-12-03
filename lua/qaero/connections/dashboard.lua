-- Compact, keyboard- and mouse-accessible Connection Dashboard for qaero.nvim.
-- Shown when opening Qaero with no active connection (configurable via `ui.dashboard`)
-- or explicitly via `:QaeroDashboard`.

local config = require("qaero.config")
local connections = require("qaero.connections")
local store = require("qaero.connections.store")
local core_state = require("qaero.core.state")
local icons = require("qaero.ui.icons")
local theme = require("qaero.ui.theme")
local ui_comp = require("qaero.ui.components")

local M = {}

local ns = vim.api.nvim_create_namespace("qaero_dashboard")

local active_buf = nil
local active_win = nil

local function format_driver(prof, entry)
  local drv = (entry and entry.summary and entry.summary.driver)
    or prof.driver
    or ((prof.path and prof.path ~= "") and "sqlite" or "postgres")
  drv = tostring(drv):lower()
  if drv == "postgres" or drv == "postgresql" or drv == "pg" then
    return "PostgreSQL"
  elseif drv == "sqlite" or drv == "sqlite3" then
    return "SQLite"
  end
  return drv
end

local function ordered_profiles()
  local all = store.get_all()
  local all_names = store.list_names()
  local st = core_state.get()
  local seen = {}
  local ordered = {}

  -- 1. Favorites first
  local favs = {}
  for _, n in ipairs(all_names) do
    if st.favorite_connections[n] then
      favs[#favs + 1] = n
    end
  end
  for _, n in ipairs(favs) do
    ordered[#ordered + 1] = n
    seen[n] = true
  end

  -- 2. Recent connections next
  for _, n in ipairs(st.recent_connections or {}) do
    if all[n] and not seen[n] then
      ordered[#ordered + 1] = n
      seen[n] = true
    end
  end

  -- 3. Remaining configured profiles alphabetically
  for _, n in ipairs(all_names) do
    if not seen[n] then
      ordered[#ordered + 1] = n
      seen[n] = true
    end
  end

  return ordered, all
end

---Close the Connection Dashboard if open.
function M.close()
  if active_win and vim.api.nvim_win_is_valid(active_win) then
    pcall(vim.api.nvim_win_close, active_win, true)
  end
  active_win = nil
  active_buf = nil
end

---Check whether the Connection Dashboard is currently open.
---@return boolean
function M.is_open()
  return active_win ~= nil and vim.api.nvim_win_is_valid(active_win)
end

---Open the compact Connection Dashboard.
---@param opts table|nil { on_connected?: fun(name: string, entry: table) }
---@return integer, integer
function M.open(opts)
  opts = opts or {}
  if M.is_open() then
    pcall(vim.api.nvim_set_current_win, active_win)
    return active_buf, active_win
  end

  local prev_win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "qaero-dashboard"
  pcall(vim.api.nvim_buf_set_name, buf, "qaero://dashboard")

  local win = nil
  local row_targets = {} -- 1-based line -> { kind, name?, action? }
  local nav_lines = {}
  local number_targets = {} -- "1".."9" -> profile name
  local status_line = nil
  local status_hl = "QaeroHint"

  local function close_and_restore(restore_prev)
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    active_win = nil
    active_buf = nil
    win = nil
    if restore_prev and prev_win and vim.api.nvim_win_is_valid(prev_win) then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
  end

  local function compute_width()
    return math.max(46, math.min(68, math.floor(vim.o.columns * 0.78)))
  end

  local function open_studio_with_profile(name)
    close_and_restore(false)
    local tabs = require("qaero.editor.tabs")
    tabs.ensure_loaded()
    local cur_tab = tabs.current()
    if name and cur_tab and cur_tab.buf and vim.api.nvim_buf_is_valid(cur_tab.buf) then
      local cur_prof = connections.get_buffer_profile(cur_tab.buf)
      if not cur_prof or not connections.get_active(cur_prof) then
        connections.bind_buffer(cur_tab.buf, name)
        cur_tab.profile = name
      end
    end
    require("qaero.ui.workspace").open({ skip_dashboard = true, focus = "editor" })
  end

  local render -- forward declaration

  local function connect_profile(name)
    if not name then
      return
    end
    status_line = string.format("%s Connecting to %s...", icons.spinner_frames()[1], name)
    status_hl = "QaeroProgress"
    render()

    connections.connect(name, {}, function(err, entry)
      if err then
        local info = connections.classify_error(err.message)
        status_line = string.format("%s %s [%s]: %s", icons.get("err"), name, info.category, info.message)
        status_hl = "QaeroStatusError"
        render()
        return
      end
      if opts.on_connected then
        close_and_restore(false)
        opts.on_connected(name, entry)
      else
        open_studio_with_profile(name)
      end
    end)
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

  render = function()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local prev_line = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_cursor(win)[1] or nil
    local width = compute_width()

    local lines = {}
    local hls = {}
    local virt_texts = {}
    row_targets = {}
    nav_lines = {}
    number_targets = {}

    local function push(text, hl)
      text = ui_comp.sanitize_line(text)
      local lnum = #lines
      lines[#lines + 1] = text
      if hl then
        hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #text, hl = hl }
      end
      return lnum
    end

    push("")
    push(ui_comp.pad_display("Q A E R O", width - 2, "center"), "QaeroTitle")
    push(ui_comp.pad_display("Neovim-native SQL workspace", width - 2, "center"), "QaeroHint")

    local ps = store.project_status()
    if ps and ps.found and not ps.trusted then
      push("")
      local txt = string.format(
        "  %s Project .qaero.json (%d profile(s)) — <CR> to trust",
        icons.get("warn"),
        #(ps.profile_names or {})
      )
      local lnum = push(txt, "QaeroConnectionUncertain")
      row_targets[#lines] = { kind = "trust_project" }
      nav_lines[#nav_lines + 1] = #lines
      local _ = lnum
    end

    local names, all = ordered_profiles()
    push("")
    push("  CONNECTIONS", "QaeroSection")

    if #names == 0 then
      push("    No connections registered yet.", "QaeroMuted")
      push("    Press [n] to add a PostgreSQL or SQLite connection.", "QaeroHint")
    else
      local limit = math.min(#names, 9)
      for i = 1, limit do
        local name = names[i]
        local prof = all[name] or {}
        local entry = connections.get_active(name)
        local is_fav = core_state.is_favorite_connection(name)

        local dot = icons.get("disconnected")
        local dot_hl = "QaeroConnectionDisconnected"
        if entry and entry.state == "connected" then
          dot = icons.get("connected")
          dot_hl = "QaeroConnectionActive"
        elseif entry and entry.state == "uncertain" then
          dot = icons.get("uncertain")
          dot_hl = "QaeroConnectionUncertain"
        end

        local fav_mark = is_fav and (icons.get("star") .. " ") or "  "
        local drv = format_driver(prof, entry)
        local env = (prof.environment and prof.environment ~= "") and prof.environment:lower() or nil
        local meta_parts = { drv }
        if env then
          meta_parts[#meta_parts + 1] = env == "production" and "PROD" or env
        end
        if prof.readonly then
          meta_parts[#meta_parts + 1] = "RO"
        end
        local meta_str = table.concat(meta_parts, " · ")

        local num_str = tostring(i)
        local display_name = ui_comp.truncate_display(name, math.max(14, width - 34))
        local line = string.format("    %s  %s%s %s", num_str, fav_mark, dot, display_name)
        local lnum = #lines
        lines[#lines + 1] = line
        row_targets[#lines] = { kind = "profile", name = name }
        nav_lines[#nav_lines + 1] = #lines
        number_targets[num_str] = name

        hls[#hls + 1] = { line = lnum, col_start = 4, col_end = 5, hl = "QaeroKeycap" }
        local fav_start = 7
        if is_fav then
          hls[#hls + 1] = { line = lnum, col_start = fav_start, col_end = fav_start + #icons.get("star"), hl = "QaeroAccent" }
        end
        local dot_start = fav_start + #fav_mark
        hls[#hls + 1] = { line = lnum, col_start = dot_start, col_end = dot_start + #dot, hl = dot_hl }

        local meta_hl = "QaeroHint"
        if env == "production" then
          meta_hl = "QaeroConnectionProduction"
        elseif prof.readonly then
          meta_hl = "QaeroConnectionReadOnly"
        end
        virt_texts[#virt_texts + 1] = { line = lnum, text = meta_str .. "  ", hl = meta_hl }
      end
      if #names > limit then
        push(string.format("    ... and %d more (press [c] to manage all)", #names - limit), "QaeroMuted")
      end
    end

    push("")
    push("  ACTIONS", "QaeroSection")
    local quick_actions = {
      { key = "n", label = "New connection", desc = "Wizard / URL / .env", kind = "new", hl = "QaeroConnectionActive" },
      { key = "w", label = "Restore workspace", desc = "Open SQL Studio", kind = "workspace" },
      { key = "c", label = "Manage connections", desc = "Edit / Test / Delete", kind = "manage" },
      { key = "h", label = "Recent queries", desc = "Search history", kind = "history" },
      { key = "d", label = "Diagnostics", desc = ":checkhealth qaero", kind = "diagnostics" },
    }
    for _, qa in ipairs(quick_actions) do
      local lnum = #lines
      local line = string.format("    %s  %s", qa.key, qa.label)
      lines[#lines + 1] = line
      row_targets[#lines] = { kind = qa.kind }
      nav_lines[#nav_lines + 1] = #lines
      hls[#hls + 1] = { line = lnum, col_start = 4, col_end = 5, hl = "QaeroKeycap" }
      if qa.hl then
        hls[#hls + 1] = { line = lnum, col_start = 7, col_end = #line, hl = qa.hl }
      end
      virt_texts[#virt_texts + 1] = { line = lnum, text = qa.desc .. "  ", hl = "QaeroHint" }
    end

    if status_line and status_line ~= "" then
      push("")
      push("  " .. ui_comp.truncate_display(status_line, width - 4), status_hl)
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
      pcall(vim.api.nvim_buf_set_extmark, buf, ns, vt.line, 0, {
        virt_text = { { vt.text, vt.hl or "QaeroHint" } },
        virt_text_pos = "right_align",
      })
    end

    if win and vim.api.nvim_win_is_valid(win) then
      local max_h = math.max(12, math.floor(vim.o.lines * 0.82))
      local height = math.min(max_h, math.max(12, #lines))
      pcall(vim.api.nvim_win_set_config, win, {
        relative = "editor",
        width = width,
        height = height,
        row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
        col = math.max(0, math.floor((vim.o.columns - width) / 2)),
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
    pcall(vim.api.nvim_win_set_cursor, win, { nav_lines[next_idx], 4 })
  end

  local function activate_target(t)
    if not t then
      return
    end
    if t.kind == "profile" then
      connect_profile(t.name)
    elseif t.kind == "trust_project" then
      store.prompt_trust_project(function() render() end)
    elseif t.kind == "new" then
      close_and_restore(false)
      require("qaero.connections.modal").open({
        connect_after = true,
        on_saved = function(saved_name)
          connections.connect(saved_name, {}, function(err)
            if not err then
              open_studio_with_profile(saved_name)
            end
          end)
        end,
      })
    elseif t.kind == "workspace" then
      open_studio_with_profile(nil)
    elseif t.kind == "manage" then
      close_and_restore(false)
      require("qaero.connections.manager").open({
        on_selected = function(name)
          open_studio_with_profile(name)
        end,
      })
    elseif t.kind == "history" then
      close_and_restore(false)
      require("qaero.history").search("")
    elseif t.kind == "diagnostics" then
      close_and_restore(false)
      vim.cmd("checkhealth qaero")
    end
  end

  local width = compute_width()
  local init_h = math.min(math.max(12, math.floor(vim.o.lines * 0.78)), 22)
  win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = init_h,
    row = math.max(0, math.floor((vim.o.lines - init_h) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = theme.border_style(),
    zindex = 60,
    title = " " .. icons.get("dashboard") .. " Qaero ",
    title_pos = "center",
    footer = ui_comp.format_key_hints({
      { key = "<CR>/1-9", label = "Connect" },
      { key = "f", label = "Star" },
      { key = "t", label = "Test" },
      { key = "a", label = "Actions" },
      { key = "?", label = "Help" },
      { key = "q", label = "Close" },
    }, width - 2),
    footer_pos = "center",
  })
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.wo[win].winhighlight = theme.winhighlight(true)

  active_buf = buf
  active_win = win

  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
  end

  map("<CR>", function()
    local line = vim.api.nvim_win_get_cursor(win)[1]
    activate_target(row_targets[line])
  end, "Activate selected item")

  -- Mouse click selection & activation
  map("<LeftMouse>", function()
    local m = vim.fn.getmousepos()
    if m and m.winid == win and m.line and row_targets[m.line] then
      pcall(vim.api.nvim_win_set_cursor, win, { m.line, 4 })
    end
  end, "Select dashboard item")
  map("<2-LeftMouse>", function()
    local m = vim.fn.getmousepos()
    if m and m.winid == win and m.line and row_targets[m.line] then
      pcall(vim.api.nvim_win_set_cursor, win, { m.line, 4 })
      activate_target(row_targets[m.line])
    end
  end, "Activate dashboard item")

  for i = 1, 9 do
    local k = tostring(i)
    map(k, function()
      local target_name = number_targets[k]
      if target_name then
        connect_profile(target_name)
      end
    end, "Connect profile #" .. k)
  end

  map("j", function() move_nav(1) end, "Next item")
  map("<Down>", function() move_nav(1) end, "Next item")
  map("<Tab>", function() move_nav(1) end, "Next item")
  map("k", function() move_nav(-1) end, "Previous item")
  map("<Up>", function() move_nav(-1) end, "Previous item")
  map("<S-Tab>", function() move_nav(-1) end, "Previous item")

  map("n", function() activate_target({ kind = "new" }) end, "New connection")
  map("w", function() activate_target({ kind = "workspace" }) end, "Restore workspace")
  map("c", function() activate_target({ kind = "manage" }) end, "Manage connections")
  map("h", function() activate_target({ kind = "history" }) end, "Recent queries")
  map("d", function() activate_target({ kind = "diagnostics" }) end, "Diagnostics")

  map("f", function()
    local name = selected_profile()
    if name then
      core_state.toggle_favorite_connection(name)
      pcall(function() require("qaero.editor.tabs").save_session() end)
      render()
    end
  end, "Toggle favorite connection")

  map("t", function()
    local name = selected_profile()
    if not name then
      return
    end
    status_line = string.format("%s Testing %s...", icons.spinner_frames()[1], name)
    status_hl = "QaeroProgress"
    render()
    connections.test(name, function(err, res)
      if err then
        local info = connections.classify_error(err.message)
        status_line = string.format("%s %s [%s]: %s", icons.get("err"), name, info.category, info.message)
        status_hl = "QaeroStatusError"
      else
        status_line = string.format(
          "%s %s OK (%dms · %s)",
          icons.get("ok"),
          name,
          res.latency_ms or 0,
          (res.summary and res.summary.server_info) or "connected"
        )
        status_hl = "QaeroStatusSuccess"
      end
      render()
    end)
  end, "Test selected connection")

  map("e", function()
    local name = selected_profile()
    if name then
      close_and_restore(false)
      connections.edit_interactive(name)
    end
  end, "Edit selected connection")

  map("a", function()
    local ok_act, actions = pcall(require, "qaero.core.actions")
    if ok_act then
      actions.open_palette({ pane = "dashboard", profile = selected_profile() })
    else
      require("qaero.ui.menu").open_main_menu()
    end
  end, "Open contextual actions")

  map("?", function()
    local ok_act, actions = pcall(require, "qaero.core.actions")
    if ok_act then
      actions.show_help("dashboard")
    else
      require("qaero.ui.menu").show_help("Connection Dashboard Shortcuts", {
        {
          title = "Navigation & Connections",
          items = {
            { key = "1-9 / <CR>", label = "Connect to profile and open SQL Studio" },
            { key = "f", label = "Star / unstar selected connection" },
            { key = "t", label = "Test selected connection" },
            { key = "e", label = "Edit selected connection" },
            { key = "n", label = "New connection wizard" },
            { key = "w", label = "Open / restore SQL Studio workspace" },
            { key = "c", label = "Open full Connections Manager" },
            { key = "h", label = "Search recent queries" },
            { key = "d", label = "Run diagnostics (:checkhealth qaero)" },
            { key = "q / <Esc>", label = "Close dashboard" },
          },
        },
      })
    end
  end, "Dashboard help")

  map("q", function() close_and_restore(true) end, "Close dashboard")
  map("<Esc>", function() close_and_restore(true) end, "Close dashboard")

  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      active_win = nil
      active_buf = nil
    end,
  })

  render()
  store.sync(function()
    if active_win and vim.api.nvim_win_is_valid(active_win) then
      render()
    end
  end)

  return buf, win
end

return M
