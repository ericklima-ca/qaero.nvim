-- Compact, keyboard- and mouse-accessible Connection Dashboard for qaero.nvim.
-- Shown when opening Qaero with no active connection (configurable via `ui.dashboard`)
-- or via the Action Palette / `qaero.dashboard()`.

local config = require("qaero.config")
local connections = require("qaero.connections")
local store = require("qaero.connections.store")
local core_state = require("qaero.core.state")
local icons = require("qaero.ui.icons")
local theme = require("qaero.ui.theme")
local ui_comp = require("qaero.ui.components")
local picker = require("qaero.ui.picker")

local M = {}

local ns = vim.api.nvim_create_namespace("qaero_dashboard")

local active_buf = nil
local active_win = nil

local environment_badges = {
  development = { "DEV", "QaeroEnvDev" },
  staging = { "STAGE", "QaeroEnvStaging" },
  production = { "PROD", "QaeroEnvProd" },
}

local function format_driver(prof, entry)
  local drv = (entry and entry.summary and entry.summary.driver)
    or prof.driver
    or ((prof.path and prof.path ~= "") and "sqlite" or "postgres")
  drv = tostring(drv):lower()
  if drv == "postgres" or drv == "postgresql" or drv == "pg" then
    return "PostgreSQL"
  elseif drv == "sqlite" or drv == "sqlite3" then
    return "SQLite"
  elseif drv == "databricks" then
    return "Databricks SQL"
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
  local over_studio = require("qaero.ui.layout").is_open()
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
    local closing_win = win
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if active_win == closing_win then
      active_win = nil
      active_buf = nil
    end
    win = nil
    if restore_prev and prev_win and vim.api.nvim_win_is_valid(prev_win) then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
  end

  local function compute_width()
    return math.min(vim.o.columns - 4, math.max(46, math.min(68, math.floor(vim.o.columns * 0.78))))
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

  local function finish_connection(name, entry)
    if opts.on_connected then
      close_and_restore(false)
      opts.on_connected(name, entry)
    else
      open_studio_with_profile(name)
    end
  end

  local function connect_profile(name)
    if not name then
      return
    end
    status_line = string.format("%s Connecting to %s...", icons.spinner_frames()[1], name)
    status_hl = "QaeroProgress"
    render()

    connections.connect(name, {}, function(err, entry)
      if not win or not vim.api.nvim_win_is_valid(win) then return end
      if err then
        local info = connections.classify_error(err.message)
        status_line = string.format("%s %s [%s]: %s", icons.get("err"), name, info.category, info.message)
        status_hl = "QaeroStatusError"
        render()
        return
      end
      finish_connection(name, entry)
    end)
  end

  local function search_profiles()
    local names, profiles = ordered_profiles()
    local items = {}
    for _, name in ipairs(names) do
      local profile = profiles[name]
      items[#items + 1] = {
        name = name,
        label = name,
        meta = table.concat(vim.tbl_filter(function(s) return s ~= "" end, {
          format_driver(profile, connections.get_active(name)), profile.environment or "", profile.readonly and "RO" or "",
        }), " · "),
      }
    end
    picker.select(items, { title = "Search connections", placeholder = "Name, driver, or environment..." }, function(item)
      if item and win and vim.api.nvim_win_is_valid(win) then connect_profile(item.name) end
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
    local prev_target = prev_line and row_targets[prev_line]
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

    push("  " .. icons.get("search") .. " Search connections", "QaeroAccent")
    row_targets[#lines] = { kind = "search" }
    nav_lines[#nav_lines + 1] = #lines
    virt_texts[#virt_texts + 1] = { line = #lines - 1, text = "/  ", hl = "QaeroKeycap" }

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
    if #names == 0 then
      push("    No connections registered yet.", "QaeroMuted")
      push("    Press [n] to add a PostgreSQL or SQLite connection.", "QaeroHint")
    else
      local recent = {}
      for _, name in ipairs(core_state.get().recent_connections or {}) do recent[name] = true end
      local previous_section
      for i = 1, #names do
        local name = names[i]
        local prof = all[name] or {}
        local entry = connections.get_active(name)
        local is_fav = core_state.is_favorite_connection(name)
        local section = is_fav and "FAVORITES" or recent[name] and "RECENT CONNECTIONS" or "CONNECTIONS"
        if section ~= previous_section then
          push("  " .. section, "QaeroSection")
          previous_section = section
        end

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
        local summary = entry and entry.summary or prof
        local env = (summary.environment or ""):lower()
        local badge = environment_badges[env]
        local meta = { { drv, "QaeroHint" } }
        if badge then meta[#meta + 1] = { "  " .. badge[1], badge[2] } end
        if summary.readonly then meta[#meta + 1] = { "  RO", "QaeroConnectionReadOnly" } end
        meta[#meta + 1] = { "  " }

        local num_str = i <= 9 and tostring(i) or " "
        local display_name = ui_comp.truncate_display(name, math.max(14, width - 34))
        local line = string.format("    %s  %s%s %s", num_str, fav_mark, dot, display_name)
        local lnum = #lines
        lines[#lines + 1] = line
        row_targets[#lines] = { kind = "profile", name = name }
        nav_lines[#nav_lines + 1] = #lines
        if i <= 9 then number_targets[num_str] = name end

        hls[#hls + 1] = { line = lnum, col_start = 4, col_end = 5, hl = "QaeroKeycap" }
        local fav_start = 7
        if is_fav then
          hls[#hls + 1] = { line = lnum, col_start = fav_start, col_end = fav_start + #icons.get("star"), hl = "QaeroAccent" }
        end
        local dot_start = fav_start + #fav_mark
        hls[#hls + 1] = { line = lnum, col_start = dot_start, col_end = dot_start + #dot, hl = dot_hl }

        virt_texts[#virt_texts + 1] = { line = lnum, text = meta }
      end
    end

    push("")
    push("  ACTIONS", "QaeroSection")
    local quick_actions = {
      { key = "n", label = "New connection", kind = "new", icon = "plus" },
      { key = "w", label = "Restore workspace", kind = "workspace", icon = "layout" },
      { key = "c", label = "Manage connections", kind = "manage", icon = "settings" },
      { key = "h", label = "Query history", kind = "history", icon = "history" },
      { key = "d", label = "Diagnostics", kind = "diagnostics", icon = "info" },
    }
    for _, qa in ipairs(quick_actions) do
      local lnum = #lines
      local glyph = icons.get(qa.icon)
      local line = string.format("  %s %s", glyph, qa.label)
      lines[#lines + 1] = line
      row_targets[#lines] = { kind = qa.kind }
      nav_lines[#nav_lines + 1] = #lines
      hls[#hls + 1] = { line = lnum, col_start = 2, col_end = 2 + #glyph, hl = "QaeroAccent" }
      virt_texts[#virt_texts + 1] = { line = lnum, text = qa.key .. "  ", hl = "QaeroKeycap" }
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
      ui_comp.set_right_virt_text(buf, ns, vt.line, lines[vt.line + 1] or "", vt.text, vt.hl or "QaeroHint", width, 2)
    end

    if win and vim.api.nvim_win_is_valid(win) then
      local max_h = math.max(6, math.floor(vim.o.lines * 0.82))
      local height = math.min(max_h, #lines)
      pcall(vim.api.nvim_win_set_config, win, {
        relative = "editor",
        width = width,
        height = height,
        row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
        col = math.max(0, math.floor((vim.o.columns - width) / 2)),
      })
      local target_line
      for _, line in ipairs(nav_lines) do
        local target = row_targets[line]
        if prev_target and target.kind == prev_target.kind and target.name == prev_target.name then
          target_line = line
          break
        elseif not target_line and target.kind == "profile" then
          target_line = line
        end
      end
      pcall(vim.api.nvim_win_set_cursor, win, { target_line or nav_lines[1] or 1, 2 })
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
    elseif t.kind == "search" then
      search_profiles()
    elseif t.kind == "trust_project" then
      store.prompt_trust_project(function() render() end)
    elseif t.kind == "new" then
      require("qaero.connections.modal").open({
        connect_after = true,
        on_saved = connect_profile,
      })
    elseif t.kind == "workspace" then
      open_studio_with_profile(nil)
    elseif t.kind == "manage" then
      require("qaero.connections.manager").open({
        on_selected = finish_connection,
      })
    elseif t.kind == "history" then
      require("qaero.history").search("", { before_open = function() close_and_restore(false) end })
    elseif t.kind == "diagnostics" then
      close_and_restore(false)
      vim.cmd("checkhealth qaero")
    end
  end

  local width = compute_width()
  local init_h = math.min(math.max(12, math.floor(vim.o.lines * 0.78)), 22)
  local footer = {
    { key = "<CR>/1-9", label = "Connect" },
    { key = "q", label = "Close" },
    { key = "?", label = "Commands" },
    { key = "f", label = "Star" },
  }
  if over_studio then
    table.insert(footer, 2, { key = "Esc", label = "Back" })
  end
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
    title_pos = "left",
    footer = ui_comp.format_key_hints(footer, width - 2),
    footer_pos = "center",
  })
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.wo[win].winhighlight = theme.winhighlight(true, { cursorline = "QaeroPickerSelected" })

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
  map("/", search_profiles, "Search all connections")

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
      connections.edit_interactive(name)
    end
  end, "Edit selected connection")

  local function commands()
    require("qaero.core.actions").open_palette({ pane = "dashboard", profile = selected_profile() })
  end
  map("a", commands, "Open commands")
  map("?", commands, "Open commands")

  map("q", function() close_and_restore(true) end, "Close dashboard")
  map("<Esc>", function()
    if over_studio then
      close_and_restore(true)
    end
  end, "Back to Studio")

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
    if win and vim.api.nvim_win_is_valid(win) then
      render()
    end
  end)

  return buf, win
end

return M
