-- Persisted Multi-Tab SQL Editor Manager for Qaero SQL Studio.
-- Stores global workspace state in ~/.local/share/qaero/workspace/ (0700 dir, 0600 files).
-- Features:
--   - Active/inactive tabs, modified indicator (`●`), saved-file vs scratch icons
--   - Unsaved-changes confirmation before closing modified tabs
--   - Tab reordering (`move_tab`), recent-tab toggle (`switch_recent`), narrow-terminal overflow windowing
--   - Cursor & scroll position preservation across tab switches & restarts
--   - Persists logical workspace state (layout, presentation, explorer expansion, recent/favorite connections, column prefs)
-- Security invariant: NEVER persists credentials, result rows, or SQL text for `history = false` profiles,
-- and NEVER auto-executes restored SQL!

local config = require("qaero.config")
local core_state = require("qaero.core.state")
local connections = require("qaero.connections")
local icons = require("qaero.ui.icons")
local layout = require("qaero.ui.layout")
local gutter = require("qaero.editor.gutter")
local ui_comp = require("qaero.ui.components")

local M = {}

local LIMITS = { 100, 1000, 10000 }

local state = {
  loaded = false,
  tabs = {},
  active_idx = 1,
  prev_active_id = nil,
  seq = 0,
  save_timer = nil,
  leave_au_set = false,
  listeners = {},
}

local function notify_change()
  for _, fn in ipairs(state.listeners) do
    pcall(fn)
  end
end

---Subscribe to tab add/switch/rename/state updates.
---@param fn fun()
function M.on_change(fn)
  table.insert(state.listeners, fn)
end

---Return workspace persistence directory (`~/.local/share/qaero/workspace` or engine.data_dir/workspace).
---@return string
function M.workspace_dir()
  local data_dir = config.options.engine and config.options.engine.data_dir
  if data_dir and data_dir ~= "" then
    return vim.fn.expand(data_dir) .. "/workspace"
  end
  local xdg = vim.env.XDG_DATA_HOME
  if xdg and xdg ~= "" then
    return xdg .. "/qaero/workspace"
  end
  local home = (vim.uv and vim.uv.os_homedir and vim.uv.os_homedir()) or vim.fn.expand("~")
  return home .. "/.local/share/qaero/workspace"
end

local function persistence_enabled()
  local ui_cfg = config.options.ui or {}
  if ui_cfg.persistence and ui_cfg.persistence.workspace == false then
    return false
  end
  if ui_cfg.studio and ui_cfg.studio.persist_tabs == false then
    return false
  end
  return true
end

---Check whether persisting SQL text to disk is allowed for a given profile.
---Returns false when persistence is disabled or the profile sets `history = false` (e.g. production).
---@param profile_name string|nil
---@return boolean
function M.allows_sql_persist(profile_name)
  if not persistence_enabled() then
    return false
  end
  if not profile_name or profile_name == "" then
    return true
  end
  local cfg = connections.get_profile_config(profile_name)
  if cfg and cfg.history == false then
    return false
  end
  return true
end

---Create a fresh isolated output state object owned by a single query tab.
---@return table
function M.new_output_state()
  return {
    active_view = "data", -- "data" | "explain" | "messages" | "runs"
    query_id = nil,
    connection_id = nil,
    profile_name = nil,
    database = nil,
    environment = nil,
    readonly = false,
    status = "idle", -- idle | running | streaming | completed | canceled | error
    status_msg = "",
    total_statements = 0,
    result_sets = {},
    active_set = 1,
    show_types = config.options.results.show_types == true,
    explain = nil,
    messages = {},
    runs = {},
    source_sql = nil,
    started_at = nil,
  }
end

---Determine whether a tab currently has unsaved modifications.
---@param tab table|nil
---@return boolean
function M.is_modified(tab)
  if not tab or not tab.buf or not vim.api.nvim_buf_is_valid(tab.buf) then
    return false
  end
  if tab.external_path then
    return vim.bo[tab.buf].modified == true
  end
  if tab.clean_tick == nil then
    return false
  end
  return vim.api.nvim_buf_get_changedtick(tab.buf) ~= tab.clean_tick
end

---Mark a scratch tab as clean (e.g., after saving or initial creation).
---@param tab table|nil
function M.mark_clean(tab)
  if tab and tab.buf and vim.api.nvim_buf_is_valid(tab.buf) then
    tab.clean_tick = vim.api.nvim_buf_get_changedtick(tab.buf)
  end
end

---Capture current editor cursor & topline for `tab` (or active tab).
---@param tab table|nil
function M.capture_cursor(tab)
  tab = tab or state.tabs[state.active_idx]
  if not tab or not tab.buf or not vim.api.nvim_buf_is_valid(tab.buf) then
    return
  end
  local ed_win = layout.get_win("editor")
  if ed_win and vim.api.nvim_win_is_valid(ed_win) and vim.api.nvim_win_get_buf(ed_win) == tab.buf then
    local ok, view = pcall(vim.api.nvim_win_call, ed_win, function()
      return vim.fn.winsaveview()
    end)
    if ok and type(view) == "table" then
      tab.cursor = { view.lnum or 1, view.col or 0 }
      tab.topline = view.topline or 1
    end
  end
end

---Restore saved cursor & topline for `tab` inside the active editor window.
---@param tab table|nil
function M.restore_cursor(tab)
  tab = tab or state.tabs[state.active_idx]
  if not tab or not tab.buf or not vim.api.nvim_buf_is_valid(tab.buf) then
    return
  end
  local ed_win = layout.get_win("editor")
  if not ed_win or not vim.api.nvim_win_is_valid(ed_win) or vim.api.nvim_win_get_buf(ed_win) ~= tab.buf then
    return
  end
  if tab.cursor then
    local line_count = math.max(1, vim.api.nvim_buf_line_count(tab.buf))
    local lnum = math.max(1, math.min(line_count, tab.cursor[1] or 1))
    local col = math.max(0, tab.cursor[2] or 0)
    local topline = math.max(1, math.min(line_count, tab.topline or 1))
    pcall(vim.api.nvim_win_call, ed_win, function()
      vim.fn.winrestview({ lnum = lnum, col = col, topline = topline })
    end)
  end
end

local function write_private_file(path, content)
  local dir = vim.fn.fnamemodify(path, ":h")
  vim.fn.mkdir(dir, "p", tonumber("700", 8))
  pcall(vim.uv.fs_chmod, dir, tonumber("700", 8))
  local ok = pcall(vim.fn.writefile, vim.split(content, "\n", { plain = true }), path)
  if ok then
    pcall(vim.uv.fs_chmod, path, tonumber("600", 8))
  end
end

---Persist session metadata, logical workspace preferences, and allowed scratch SQL files (0600 perms).
---Security invariant: never persists credentials, result rows, or `history = false` SQL!
function M.save_session()
  if not persistence_enabled() then
    return
  end
  M.capture_cursor()

  local dir = M.workspace_dir()
  local tabs_dir = dir .. "/tabs"
  vim.fn.mkdir(tabs_dir, "p", tonumber("700", 8))
  pcall(vim.uv.fs_chmod, dir, tonumber("700", 8))
  pcall(vim.uv.fs_chmod, tabs_dir, tonumber("700", 8))

  local serialized = {}
  local active_id = nil
  for i, tab in ipairs(state.tabs) do
    if i == state.active_idx then
      active_id = tab.id
    end
    local prof = (tab.buf and vim.api.nvim_buf_is_valid(tab.buf) and vim.b[tab.buf].qaero_connection) or tab.profile
    tab.profile = prof

    local can_persist_sql = M.allows_sql_persist(prof)
    local sql_file = tabs_dir .. "/" .. tab.id .. ".sql"

    if not tab.external_path then
      if can_persist_sql and tab.buf and vim.api.nvim_buf_is_valid(tab.buf) then
        local lines = vim.api.nvim_buf_get_lines(tab.buf, 0, -1, false)
        write_private_file(sql_file, table.concat(lines, "\n"))
      elseif not can_persist_sql then
        pcall(os.remove, sql_file)
      end
    end

    serialized[#serialized + 1] = {
      id = tab.id,
      title = tab.title,
      external_path = tab.external_path,
      profile = prof,
      schema = tab.schema,
      limit = tab.limit,
      starred = tab.starred == true,
      sql_persisted = (not tab.external_path) and can_persist_sql,
      cursor = tab.cursor,
      topline = tab.topline,
      active_view = tab.output and tab.output.active_view or "data",
    }
  end

  local payload = {
    version = 2,
    active_tab = active_id,
    workspace = core_state.export_persisted(),
    tabs = serialized,
  }
  local ok, encoded = pcall(vim.json.encode, payload)
  if ok then
    write_private_file(dir .. "/session.json", encoded)
  end
end

local function schedule_save()
  if not persistence_enabled() then
    return
  end
  if not state.save_timer then
    state.save_timer = vim.uv.new_timer()
  end
  if state.save_timer:is_closing() then
    return
  end
  state.save_timer:stop()
  state.save_timer:start(700, 0, vim.schedule_wrap(function()
    M.save_session()
  end))
end

local function ensure_leave_save()
  if state.leave_au_set then
    return
  end
  state.leave_au_set = true
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("QaeroTabsPersist", { clear = true }),
    callback = function()
      M.save_session()
    end,
  })
end

local function bind_tab_keymaps(buf, tab)
  layout.bind_studio_nav(buf, { is_editor = true })
  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
  end
  map("<M-l>", function() M.next_tab() end, "Qaero: Next query tab")
  map("<M-h>", function() M.prev_tab() end, "Qaero: Previous query tab")
  map("<leader>d]", function() M.next_tab() end, "Qaero: Next query tab")
  map("<leader>d[", function() M.prev_tab() end, "Qaero: Previous query tab")
  map("<leader>d<Tab>", function() M.switch_recent() end, "Qaero: Switch to recent query tab")
  map("<leader>d>", function() M.move_tab(1) end, "Qaero: Move query tab right")
  map("<leader>d<", function() M.move_tab(-1) end, "Qaero: Move query tab left")
  map("<leader>dW", function() M.close_tab(tab.id) end, "Qaero: Close query tab")
  map("<leader>dR", function() M.rename_tab(tab.id) end, "Qaero: Rename query tab")
  map("<leader>dS", function() M.toggle_star(tab.id) end, "Qaero: Star/save query tab")
  map("<leader>dL", function() M.cycle_limit(tab.id) end, "Qaero: Cycle display row limit")
  map("<leader>d:", function()
    local ok_act, actions = pcall(require, "qaero.core.actions")
    if ok_act then
      actions.open_palette({ pane = "editor", buf = buf })
    end
  end, "Qaero: Open contextual actions palette")
end

local function create_tab_buffer(tab, initial_lines)
  local buf
  if tab.external_path and vim.fn.filereadable(tab.external_path) == 1 then
    buf = vim.fn.bufadd(tab.external_path)
    vim.fn.bufload(buf)
  else
    buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "sql"
    pcall(vim.api.nvim_buf_set_name, buf, string.format("qaero://tab/%s/%s.sql", tab.id, tab.title:gsub("[^%w_-]", "_")))
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, ui_comp.sanitize_lines(initial_lines or { "" }))
  end

  vim.b[buf].qaero_scratch = tab.external_path == nil
  vim.b[buf].qaero_tab_id = tab.id
  if tab.profile and tab.profile ~= "" then
    connections.bind_buffer(buf, tab.profile, tab.schema)
  end

  tab.clean_tick = vim.api.nvim_buf_get_changedtick(buf)

  bind_tab_keymaps(buf, tab)
  gutter.attach(buf)

  local aug = vim.api.nvim_create_augroup("QaeroTabBuf_" .. tab.id, { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave" }, {
    group = aug,
    buffer = buf,
    callback = function()
      schedule_save()
      M.update_chrome()
    end,
  })
  vim.api.nvim_create_autocmd("BufLeave", {
    group = aug,
    buffer = buf,
    callback = function()
      M.capture_cursor(tab)
      schedule_save()
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = aug,
    buffer = buf,
    callback = function()
      M.mark_clean(tab)
      M.update_chrome()
    end,
  })

  return buf
end

---Build rich highlighted border title chunks (with narrow-terminal overflow handling & modified badges)
---and responsive footer for the Studio Editor pane.
---@return table, string
function M.build_editor_chrome()
  local spin_frames = icons.spinner_frames()
  local frame_idx = (math.floor(vim.uv.hrtime() / 1e8) % #spin_frames) + 1
  local ed_win = layout.get_win("editor")
  local max_w = (ed_win and vim.api.nvim_win_is_valid(ed_win)) and math.max(24, vim.api.nvim_win_get_width(ed_win) - 2) or 90
  local sep_ch = icons.get("sep")

  -- Precompute each tab's rendered chunks and width so we can window gracefully on narrow terminals.
  local tab_entries = {}
  for i, tab in ipairs(state.tabs) do
    local is_active = (i == state.active_idx)
    local hl = is_active and "QaeroTabActive" or "QaeroTabInactive"
    local prefix = ""
    if tab.output.status == "running" or tab.output.status == "streaming" then
      prefix = spin_frames[frame_idx] .. " "
    elseif tab.starred then
      prefix = icons.get("star") .. " "
    elseif tab.external_path then
      prefix = icons.get("file") .. " "
    elseif is_active then
      prefix = icons.get("query") .. " "
    end

    local is_mod = M.is_modified(tab)
    local lock = (not M.allows_sql_persist(tab.profile)) and (" " .. icons.get("lock")) or ""
    local title_txt = ui_comp.truncate_display(tab.title, math.max(10, math.floor(max_w * 0.45)))
    local base_lbl = string.format(" %s%s%s", prefix, title_txt, lock)
    local mod_str = is_mod and (" " .. icons.get("modified")) or ""
    local width = ui_comp.display_width(base_lbl) + ui_comp.display_width(mod_str) + 1

    tab_entries[i] = {
      is_active = is_active,
      hl = hl,
      base_lbl = base_lbl,
      mod_str = mod_str,
      width = width,
    }
  end

  -- Determine visible window [first_i..last_i] centered around active_idx when tabs overflow max_w
  local budget = math.max(16, max_w - 8)
  local first_i, last_i = state.active_idx, state.active_idx
  local used_w = (tab_entries[state.active_idx] and tab_entries[state.active_idx].width) or 0
  while true do
    local expanded = false
    if last_i < #tab_entries then
      local next_w = tab_entries[last_i + 1].width + 1
      if used_w + next_w <= budget then
        last_i = last_i + 1
        used_w = used_w + next_w
        expanded = true
      end
    end
    if first_i > 1 then
      local prev_w = tab_entries[first_i - 1].width + 1
      if used_w + prev_w <= budget then
        first_i = first_i - 1
        used_w = used_w + prev_w
        expanded = true
      end
    end
    if not expanded then
      break
    end
  end

  local chunks = { { " ", "Normal" } }
  if first_i > 1 then
    chunks[#chunks + 1] = { "« ", "QaeroHint" }
  end
  for i = first_i, last_i do
    local e = tab_entries[i]
    chunks[#chunks + 1] = { e.base_lbl, e.hl }
    if e.mod_str ~= "" then
      chunks[#chunks + 1] = { e.mod_str, "QaeroTabModified" }
    end
    chunks[#chunks + 1] = { " ", e.hl }
    if i < last_i then
      chunks[#chunks + 1] = { sep_ch, "QaeroBorder" }
    end
  end
  if last_i < #tab_entries then
    chunks[#chunks + 1] = { " »", "QaeroHint" }
  end
  chunks[#chunks + 1] = { " " .. icons.get("plus") .. " ", "QaeroHint" }

  local active = M.current()
  local ctx = active and connections.format_context(active.buf) or "[No DB]"
  local lim = active and active.limit or (config.options.results.max_rows or 10000)

  local footer = ui_comp.format_key_hints({
    icons.get("connection") .. " " .. ctx,
    string.format("limit:%d", lim),
    "<leader>dq Run",
    "<leader>dp Explain",
    "<M-h/l> Tabs",
    "<leader>d: Actions",
  }, max_w)
  return chunks, footer
end

---Refresh the Studio Editor border title/footer chrome and Workspace Header.
function M.update_chrome()
  if not layout.is_open() then
    return
  end
  local title_chunks, footer = M.build_editor_chrome()
  layout.set_chrome("editor", title_chunks, footer)
  layout.update_header()
end

connections.on_change(function()
  M.update_chrome()
end)

---Restore persisted tabs and safe logical workspace state from session.json (once per session).
---Never auto-executes restored SQL and never restores SQL for `history = false` profiles.
function M.ensure_loaded()
  if state.loaded then
    return
  end
  state.loaded = true
  ensure_leave_save()

  local dir = M.workspace_dir()
  local sess_path = dir .. "/session.json"
  if persistence_enabled() and vim.fn.filereadable(sess_path) == 1 then
    local ok, lines = pcall(vim.fn.readfile, sess_path)
    if ok and lines and #lines > 0 then
      local dok, data = pcall(vim.json.decode, table.concat(lines, "\n"))
      if dok and type(data) == "table" then
        if type(data.workspace) == "table" then
          core_state.import_persisted(data.workspace)
        end
        if type(data.tabs) == "table" and #data.tabs > 0 then
          local active_idx = 1
          for i, item in ipairs(data.tabs) do
            local id = item.id or string.format("tab-%d", i)
            local num = tonumber(id:match("(%d+)$")) or i
            if num > state.seq then
              state.seq = num
            end

            local out_state = M.new_output_state()
            if item.active_view == "data" or item.active_view == "explain" or item.active_view == "messages" or item.active_view == "runs" then
              out_state.active_view = item.active_view
            end

            local tab = {
              id = id,
              title = item.title or ("Query " .. i),
              external_path = item.external_path,
              profile = item.profile,
              schema = item.schema,
              limit = item.limit or 1000,
              starred = item.starred == true,
              cursor = type(item.cursor) == "table" and item.cursor or nil,
              topline = type(item.topline) == "number" and item.topline or nil,
              output = out_state,
            }

            local init_lines = { "" }
            if not tab.external_path and item.sql_persisted ~= false and M.allows_sql_persist(tab.profile) then
              local sql_path = dir .. "/tabs/" .. id .. ".sql"
              if vim.fn.filereadable(sql_path) == 1 then
                local rok, rlines = pcall(vim.fn.readfile, sql_path)
                if rok and rlines and #rlines > 0 then
                  init_lines = rlines
                end
              end
            elseif not tab.external_path then
              init_lines = {
                string.format("-- Session-only tab (%s has history=false; SQL not persisted to disk)", tab.profile or "profile"),
                "",
              }
            end

            tab.buf = create_tab_buffer(tab, init_lines)
            state.tabs[#state.tabs + 1] = tab
            if data.active_tab and data.active_tab == id then
              active_idx = #state.tabs
            end
          end
          state.active_idx = active_idx
        end
      end
    end
  end

  if #state.tabs == 0 then
    M.new_tab({ silent = true })
  end
end

---Return all open studio tabs.
---@return table[]
function M.list()
  M.ensure_loaded()
  return state.tabs
end

---Return currently active studio tab.
---@return table|nil
function M.current()
  M.ensure_loaded()
  return state.tabs[state.active_idx]
end

---Find a studio tab by its buffer number.
---@param buf integer|nil
---@return table|nil, integer|nil
function M.find_by_buf(buf)
  if not buf then
    return nil, nil
  end
  for i, tab in ipairs(state.tabs) do
    if tab.buf == buf then
      return tab, i
    end
  end
  return nil, nil
end

---Find a studio tab by its tab ID.
---@param id string|nil
---@return table|nil, integer|nil
function M.find_by_id(id)
  if not id then
    return nil, nil
  end
  for i, tab in ipairs(state.tabs) do
    if tab.id == id then
      return tab, i
    end
  end
  return nil, nil
end

---Find a studio tab currently executing `query_id`.
---@param query_id string|nil
---@return table|nil
function M.find_by_query_id(query_id)
  if not query_id then
    return nil
  end
  for _, tab in ipairs(state.tabs) do
    if tab.output and tab.output.query_id == query_id then
      return tab
    end
  end
  return nil
end

---Create a new query tab and make it active.
---@param opts table|nil
---@return table
function M.new_tab(opts)
  opts = opts or {}
  state.loaded = true
  ensure_leave_save()
  M.capture_cursor()

  if opts.external_path then
    local abs = vim.fn.fnamemodify(opts.external_path, ":p")
    for i, t in ipairs(state.tabs) do
      if t.external_path == abs then
        M.select_index(i)
        return t
      end
    end
    opts.external_path = abs
  end

  local prev_tab = state.tabs[state.active_idx]
  if prev_tab then
    state.prev_active_id = prev_tab.id
  end

  state.seq = state.seq + 1
  local id = string.format("tab-%d", state.seq)
  local profile = opts.profile or (prev_tab and prev_tab.profile) or connections.get_default_profile() or connections.list_configured()[1]
  local title = opts.title
  if not title or title == "" then
    if opts.external_path then
      title = vim.fn.fnamemodify(opts.external_path, ":t")
    else
      title = string.format("Query %d", state.seq)
    end
  end

  local init_lines
  if opts.sql and opts.sql ~= "" then
    init_lines = vim.split(opts.sql, "\n", { plain = true })
  else
    local hdr = "-- Qaero SQL Tab (<leader>dc Connect · <leader>dq Run · <leader>d: Actions)"
    if profile then
      local entry = connections.get_active(profile)
      local cfg = connections.get_profile_config(profile) or {}
      local db = (entry and entry.summary and entry.summary.database) or cfg.database
      if db and db ~= "" then
        hdr = string.format("-- Profile: %s | Database: %s", profile, db)
      else
        hdr = string.format("-- Profile: %s", profile)
      end
    end
    init_lines = { hdr, "" }
  end

  local tab = {
    id = id,
    title = title,
    external_path = opts.external_path,
    profile = profile,
    schema = opts.schema,
    limit = opts.limit or 1000,
    starred = false,
    output = M.new_output_state(),
  }
  tab.buf = create_tab_buffer(tab, init_lines)

  state.tabs[#state.tabs + 1] = tab
  state.active_idx = #state.tabs

  if layout.is_open() then
    layout.set_buf("editor", tab.buf)
    M.update_chrome()
    require("qaero.results").bind_output(tab.output)
    gutter.update(tab.buf)
  end

  schedule_save()
  notify_change()
  return tab
end

---Switch active studio tab by 1-based index, preserving & restoring cursor/scroll state.
---@param idx integer
function M.select_index(idx)
  M.ensure_loaded()
  if #state.tabs == 0 then
    return
  end
  local clamped = ((idx - 1) % #state.tabs) + 1
  local prev = state.tabs[state.active_idx]
  if prev and clamped ~= state.active_idx then
    M.capture_cursor(prev)
    state.prev_active_id = prev.id
  end
  state.active_idx = clamped
  local tab = state.tabs[clamped]
  if not tab then
    return
  end
  if not tab.buf or not vim.api.nvim_buf_is_valid(tab.buf) then
    tab.buf = create_tab_buffer(tab, { "" })
  end

  if layout.is_open() then
    layout.set_buf("editor", tab.buf)
    M.restore_cursor(tab)
    M.update_chrome()
    require("qaero.results").bind_output(tab.output)
    gutter.update(tab.buf)
  end

  schedule_save()
  notify_change()
end

function M.next_tab()
  M.select_index(state.active_idx + 1)
end

function M.prev_tab()
  M.select_index(state.active_idx - 1)
end

---Switch directly to the most recently active tab.
function M.switch_recent()
  M.ensure_loaded()
  if not state.prev_active_id then
    return
  end
  local _, idx = M.find_by_id(state.prev_active_id)
  if idx then
    M.select_index(idx)
  end
end

---Reorder the active query tab left (`-1`) or right (`+1`).
---@param delta integer
function M.move_tab(delta)
  M.ensure_loaded()
  local n = #state.tabs
  if n <= 1 then
    return
  end
  local cur = state.active_idx
  local target = ((cur - 1 + delta) % n) + 1
  local tab = table.remove(state.tabs, cur)
  table.insert(state.tabs, target, tab)
  state.active_idx = target
  M.update_chrome()
  schedule_save()
  notify_change()
end

local function perform_close_tab(tab, idx)
  if tab.output and tab.output.query_id then
    local rpc = require("qaero.rpc.client")
    if rpc.is_running() then
      rpc.request("query.close", { query_id = tab.output.query_id }, function() end)
    end
  end

  if not tab.external_path then
    pcall(os.remove, M.workspace_dir() .. "/tabs/" .. tab.id .. ".sql")
  end

  table.remove(state.tabs, idx)
  if tab.buf and vim.api.nvim_buf_is_valid(tab.buf) and not tab.external_path then
    pcall(vim.api.nvim_buf_delete, tab.buf, { force = true })
  end

  if #state.tabs == 0 then
    M.new_tab({ silent = true })
  else
    state.active_idx = math.min(idx, #state.tabs)
    M.select_index(state.active_idx)
  end
  M.save_session()
end

---Close a query tab (prompts before discarding unsaved changes unless `opts.force == true`).
---@param id string|nil
---@param opts table|nil { force?: boolean }
function M.close_tab(id, opts)
  opts = opts or {}
  M.ensure_loaded()
  local tab, idx
  if id then
    tab, idx = M.find_by_id(id)
  else
    idx = state.active_idx
    tab = state.tabs[idx]
  end
  if not tab or not idx then
    return
  end

  if not opts.force and M.is_modified(tab) then
    ui_comp.confirm({
      title = "Unsaved Changes",
      message = string.format("Tab %q has unsaved modifications. Close anyway?", tab.title),
      detail = tab.external_path and ("File: " .. tab.external_path) or "Closing a scratch tab permanently removes its SQL buffer.",
      confirm_label = "Discard & Close",
      cancel_label = "Keep Open",
      danger = true,
    }, function(ok)
      if ok then
        local cur_tab, cur_idx = M.find_by_id(tab.id)
        if cur_tab and cur_idx then
          perform_close_tab(cur_tab, cur_idx)
        end
      end
    end)
    return
  end

  perform_close_tab(tab, idx)
end

---Rename a query tab interactively (or directly when `new_title` is provided).
---@param id string|nil
---@param new_title string|nil
function M.rename_tab(id, new_title)
  local tab = id and M.find_by_id(id) or M.current()
  if not tab then
    return
  end
  local apply = function(name)
    local trimmed = vim.trim(name or "")
    if trimmed == "" then
      return
    end
    tab.title = trimmed
    M.update_chrome()
    M.save_session()
    notify_change()
  end

  if new_title then
    apply(new_title)
    return
  end
  require("qaero.ui.components").input({ title = "Rename query tab", default = tab.title }, function(val)
    if val then
      apply(val)
    end
  end)
end

---Cycle display row limit for the active tab (100 -> 1000 -> 10000).
---@param id string|nil
function M.cycle_limit(id)
  local tab = id and M.find_by_id(id) or M.current()
  if not tab then
    return
  end
  local next_lim = LIMITS[1]
  for i, v in ipairs(LIMITS) do
    if v == tab.limit then
      next_lim = LIMITS[(i % #LIMITS) + 1]
      break
    end
  end
  tab.limit = next_lim
  M.update_chrome()
  M.save_session()
  vim.notify(string.format("Qaero: Tab display limit set to %d rows", next_lim), vim.log.levels.INFO)
end

---Star / save the active tab's SQL query into SQLite Favorites (shows in Sidebar `Saved`).
---@param id string|nil
function M.toggle_star(id)
  local tab = id and M.find_by_id(id) or M.current()
  if not tab or not tab.buf or not vim.api.nvim_buf_is_valid(tab.buf) then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(tab.buf, 0, -1, false)
  local sql = vim.trim(table.concat(lines, "\n"))
  if sql == "" then
    vim.notify("Qaero: Query tab is empty.", vim.log.levels.WARN)
    return
  end

  local rpc = require("qaero.rpc.client")
  require("qaero.ui.components").input({ title = "Save query title", default = tab.title }, function(title)
    if not title or vim.trim(title) == "" then
      return
    end
    tab.title = vim.trim(title)
    tab.starred = true
    M.mark_clean(tab)
    M.update_chrome()
    M.save_session()

    rpc.request("history.save_favorite", {
      profile_name = tab.profile or "",
      title = tab.title,
      sql = sql,
      tags = "",
    }, function(err)
      if err then
        vim.notify("Qaero: Could not save favorite: " .. tostring(err.message or ""), vim.log.levels.WARN)
      else
        vim.notify(string.format("Qaero: Saved %q to Saved queries.", tab.title), vim.log.levels.INFO)
        notify_change()
      end
    end)
  end)
end

---Return concise background status string for lualine when queries are running while minimized.
---@return string
function M.running_status()
  for _, tab in ipairs(state.tabs) do
    if tab.output and (tab.output.status == "running" or tab.output.status == "streaming") then
      local frames = icons.spinner_frames()
      local idx = (math.floor(vim.uv.hrtime() / 1e8) % #frames) + 1
      local elapsed = tab.output.started_at and math.floor((vim.uv.hrtime() - tab.output.started_at) / 1e9) or 0
      return string.format("%s %s %s (%ds)", icons.get("catalog"), frames[idx], tab.profile or "db", elapsed)
    end
  end
  return ""
end

---Reset tab manager state (for unit tests).
function M._reset_for_test()
  for _, t in ipairs(state.tabs) do
    if t.buf and vim.api.nvim_buf_is_valid(t.buf) and not t.external_path then
      pcall(vim.api.nvim_buf_delete, t.buf, { force = true })
    end
  end
  state.tabs = {}
  state.active_idx = 1
  state.prev_active_id = nil
  state.seq = 0
  state.loaded = false
end

return M
