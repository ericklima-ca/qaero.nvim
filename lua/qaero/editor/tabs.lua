-- Persisted Multi-Tab SQL Editor Manager for the Floating Studio.
-- Stores global workspace state in ~/.local/share/qaero/workspace/ (0700 dir, 0600 files).
-- Security invariant: NEVER persists credentials, result rows, or SQL text for `history = false` profiles!

local config = require("qaero.config")
local connections = require("qaero.connections")
local icons = require("qaero.ui.icons")
local layout = require("qaero.ui.layout")
local gutter = require("qaero.editor.gutter")

local M = {}

local LIMITS = { 100, 1000, 10000 }

local state = {
  loaded = false,
  tabs = {}, -- list of tab tables
  active_idx = 1,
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

---Check whether persisting SQL text to disk is allowed for a given profile.
---Returns false when the profile explicitly disables history (`history = false`, e.g. production).
---@param profile_name string|nil
---@return boolean
function M.allows_sql_persist(profile_name)
  if (config.options.ui.studio or {}).persist_tabs == false then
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
    messages = {}, -- { time, kind, text, code?, detail?, hint?, line?, col? }
    runs = {}, -- { time, sql, duration_ms, rows, status, profile }
    source_sql = nil,
    started_at = nil,
  }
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

---Persist session metadata and allowed scratch tab SQL files atomically (0600 perms).
function M.save_session()
  if (config.options.ui.studio or {}).persist_tabs == false then
    return
  end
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
        -- Never keep on-disk SQL for history=false (production) tabs!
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
    }
  end

  local payload = {
    version = 1,
    active_tab = active_id,
    tabs = serialized,
  }
  local ok, encoded = pcall(vim.json.encode, payload)
  if ok then
    write_private_file(dir .. "/session.json", encoded)
  end
end

local function schedule_save()
  if (config.options.ui.studio or {}).persist_tabs == false then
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
  map("<leader>dW", function() M.close_tab(tab.id) end, "Qaero: Close query tab")
  map("<leader>dR", function() M.rename_tab(tab.id) end, "Qaero: Rename query tab")
  map("<leader>dS", function() M.toggle_star(tab.id) end, "Qaero: Star/save query tab")
  map("<leader>dL", function() M.cycle_limit(tab.id) end, "Qaero: Cycle display row limit")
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
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, initial_lines or { "" })
  end

  vim.b[buf].qaero_scratch = tab.external_path == nil
  vim.b[buf].qaero_tab_id = tab.id
  if tab.profile and tab.profile ~= "" then
    connections.bind_buffer(buf, tab.profile, tab.schema)
  end

  bind_tab_keymaps(buf, tab)
  gutter.attach(buf)

  local aug = vim.api.nvim_create_augroup("QaeroTabBuf_" .. tab.id, { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave", "BufLeave" }, {
    group = aug,
    buffer = buf,
    callback = function()
      schedule_save()
    end,
  })

  return buf
end

---Build rich highlighted border title chunks for the Studio Editor pane.
---@return table, string
function M.build_editor_chrome()
  local chunks = { { " ", "Normal" } }
  local spin_frames = icons.spinner_frames()
  local frame_idx = (math.floor(vim.uv.hrtime() / 1e8) % #spin_frames) + 1

  for i, tab in ipairs(state.tabs) do
    local is_active = (i == state.active_idx)
    local hl = is_active and "QaeroTabActive" or "QaeroTabInactive"
    local prefix = ""
    if tab.output.status == "running" or tab.output.status == "streaming" then
      prefix = spin_frames[frame_idx] .. " "
    elseif tab.starred then
      prefix = icons.get("star") .. " "
    elseif is_active then
      prefix = icons.get("query") .. " "
    end

    local lock = (not M.allows_sql_persist(tab.profile)) and (" " .. icons.get("lock")) or ""
    local label = string.format(" %s%s%s ", prefix, tab.title, lock)
    chunks[#chunks + 1] = { label, hl }
    if i < #state.tabs then
      chunks[#chunks + 1] = { "│", "QaeroBorder" }
    end
  end
  chunks[#chunks + 1] = { " " .. icons.get("plus") .. " ", "QaeroHint" }

  local active = M.current()
  local ctx = active and connections.format_context(active.buf) or "[No DB]"
  local lim = active and active.limit or (config.options.results.max_rows or 10000)
  local ed_win = layout.get_win("editor")
  local max_w = (ed_win and vim.api.nvim_win_is_valid(ed_win)) and math.max(24, vim.api.nvim_win_get_width(ed_win) - 2) or 90

  local parts = { icons.get("connection") .. " " .. ctx }
  local extras = {
    string.format("limit:%d", lim),
    "<leader>dc DB",
    "<leader>dq Run",
    "<M-h/l> Tabs",
    "<M-d> Hide",
  }
  local cur_len = vim.fn.strdisplaywidth(parts[1]) + 2
  for _, ex in ipairs(extras) do
    local add_len = 3 + vim.fn.strdisplaywidth(ex)
    if cur_len + add_len <= max_w then
      parts[#parts + 1] = ex
      cur_len = cur_len + add_len
    end
  end
  local footer = " " .. table.concat(parts, " · ") .. " "
  return chunks, footer
end

---Refresh the Studio Editor border title/footer chrome.
function M.update_chrome()
  if not layout.is_open() then
    return
  end
  local title_chunks, footer = M.build_editor_chrome()
  layout.set_chrome("editor", title_chunks, footer)
end

connections.on_change(function()
  M.update_chrome()
end)

---Restore persisted tabs from ~/.local/share/qaero/workspace/session.json (once per session).
function M.ensure_loaded()
  if state.loaded then
    return
  end
  state.loaded = true
  ensure_leave_save()

  local dir = M.workspace_dir()
  local sess_path = dir .. "/session.json"
  if (config.options.ui.studio or {}).persist_tabs ~= false and vim.fn.filereadable(sess_path) == 1 then
    local ok, lines = pcall(vim.fn.readfile, sess_path)
    if ok and lines and #lines > 0 then
      local dok, data = pcall(vim.json.decode, table.concat(lines, "\n"))
      if dok and type(data) == "table" and type(data.tabs) == "table" and #data.tabs > 0 then
        local active_idx = 1
        for i, item in ipairs(data.tabs) do
          local id = item.id or string.format("tab-%d", i)
          local num = tonumber(id:match("(%d+)$")) or i
          if num > state.seq then
            state.seq = num
          end

          local tab = {
            id = id,
            title = item.title or ("Query " .. i),
            external_path = item.external_path,
            profile = item.profile,
            schema = item.schema,
            limit = item.limit or 1000,
            starred = item.starred == true,
            output = M.new_output_state(),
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
---@param opts table|nil { title?: string, sql?: string, profile?: string, schema?: string, external_path?: string, limit?: integer, silent?: boolean }
---@return table
function M.new_tab(opts)
  opts = opts or {}
  state.loaded = true
  ensure_leave_save()

  -- If opening an external file already open in a tab, reuse that tab cleanly!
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

  state.seq = state.seq + 1
  local id = string.format("tab-%d", state.seq)
  local prev_tab = state.tabs[state.active_idx]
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
    local hdr = "-- Qaero SQL Tab (press <leader>dc to connect, <leader>dq to execute)"
    if profile then
      local entry = connections.get_active(profile)
      local cfg = connections.get_profile_config(profile) or {}
      local db = (entry and entry.summary and entry.summary.database) or cfg.database
      if db and db ~= "" then
        hdr = string.format("-- Profile: %s | Database: %s  (query e.g. `public.table_name`)", profile, db)
      else
        hdr = string.format("-- Profile: %s  (query e.g. `public.table_name`)", profile)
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

---Switch active studio tab by 1-based index and swap Editor + Results panes cleanly.
---@param idx integer
function M.select_index(idx)
  M.ensure_loaded()
  if #state.tabs == 0 then
    return
  end
  local clamped = ((idx - 1) % #state.tabs) + 1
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

---Close a query tab (and delete its persisted scratch SQL file).
---@param id string|nil
function M.close_tab(id)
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

  -- Close any active query stream held by this tab
  if tab.output and tab.output.query_id then
    local rpc = require("qaero.rpc.client")
    if rpc.is_running() then
      rpc.request("query.close", { query_id = tab.output.query_id }, function() end)
    end
  end

  -- Remove persisted scratch file for closed tab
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
  vim.ui.input({ prompt = "Rename query tab: ", default = tab.title }, function(val)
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
  vim.ui.input({ prompt = "Save query title: ", default = tab.title }, function(title)
    if not title or vim.trim(title) == "" then
      return
    end
    tab.title = vim.trim(title)
    tab.starred = true
    M.update_chrome()
    M.save_session()

    -- Record as a starred favorite entry in local history DB so it immediately appears in Sidebar `Saved`.
    rpc.request("history.save_favorite", {
      profile_name = tab.profile or "",
      title = tab.title,
      sql = sql,
      tags = "",
    }, function(err)
      if err then
        vim.notify("Qaero: Could not save favorite: " .. tostring(err.message or ""), vim.log.levels.WARN)
      else
        vim.notify(string.format("Qaero: Saved %q to ★ Saved queries.", tab.title), vim.log.levels.INFO)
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
  state.seq = 0
  state.loaded = false
end

return M
