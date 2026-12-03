-- Logical workspace state owner for qaero.nvim.
-- Strictly separated from Neovim window/buffer/extmark handles so the user's logical workspace
-- survives layout switches, floating/docked transitions, window recreation, and restarts.
-- Security invariant: NEVER holds raw credentials or persists query result rows.

local config = require("qaero.config")

local M = {}

local VALID_LAYOUTS = {
  studio = true,
  editor = true,
  data = true,
  side_by_side = true,
  compare = true,
}

local VALID_PRESENTATIONS = {
  floating = true,
  docked = true,
}

local function normalize_layout(name)
  if name and VALID_LAYOUTS[name] then
    return name
  end
  return "studio"
end

local function normalize_presentation(name)
  if name and VALID_PRESENTATIONS[name] then
    return name
  end
  return "floating"
end

local function initial_state()
  local ui = config.options.ui or {}
  local studio = ui.studio or {}
  return {
    -- Workspace layout & presentation (logical)
    layout = normalize_layout(ui.layout),
    presentation = normalize_presentation(ui.presentation),
    float_mode = studio.mode or "float", -- "float" | "maximized"
    zoomed_pane = nil,
    sidebar_visible = (ui.explorer and ui.explorer.enabled ~= false) ~= false,
    sidebar_width = (ui.explorer and ui.explorer.width) or studio.sidebar_width or 40,
    drawer_visible = false,
    active_pane = "editor",

    -- Connection UX metadata (non-secret names only)
    recent_connections = {},
    favorite_connections = {}, -- profile_name -> true

    -- Explorer persisted logical expansion state (node_id -> true)
    explorer_expanded = {},

    -- Per-result-context column preferences (sig -> { widths, hidden, order, frozen })
    column_prefs = {},

    -- Session-only pinned result snapshots (bounded, NEVER persisted to disk)
    pinned_results = {},
    pin_seq = 0,
    compare = {
      left_id = nil,
      right_id = nil,
    },

    -- Live statusbar & header state
    status = {
      execution_state = "Ready", -- Ready | Connecting… | Running… | Streaming… | Canceling… | Completed | Canceled | Failed
      duration_ms = nil,
      fetched_rows = nil,
      displayed_rows = nil,
      affected_rows = nil,
      total_rows = nil,
      cell_row = nil,
      cell_col = nil,
      col_name = nil,
      selection_desc = nil,
      filter_text = nil,
      filter_scope = "local",
      sort_desc = nil,
      truncated = false,
      has_more = false,
      pinned_label = nil,
      exec_scope = nil, -- "statement" | "selection" | "buffer" | "saved"
    },
  }
end

local state = initial_state()
local listeners = {} -- event_name -> fun[]

---Subscribe to a logical state event (`"layout"`, `"status"`, `"pins"`, `"connections"`, `"prefs"`, `"*"`).
---@param event string
---@param fn fun(payload: any)
---@return fun() unsubscribe
function M.on(event, fn)
  listeners[event] = listeners[event] or {}
  table.insert(listeners[event], fn)
  return function()
    local list = listeners[event]
    if not list then
      return
    end
    for i = #list, 1, -1 do
      if list[i] == fn then
        table.remove(list, i)
      end
    end
  end
end

---Emit a logical state event to subscribers safely.
---@param event string
---@param payload any
function M.emit(event, payload)
  for _, list in ipairs({ listeners[event], listeners["*"] }) do
    if list then
      for _, fn in ipairs(list) do
        pcall(fn, payload, event)
      end
    end
  end
end

---Get direct reference to logical workspace state (read-oriented; prefer mutators for evented fields).
---@return table
function M.get()
  return state
end

---Set active workspace layout (`studio` | `editor` | `data` | `side_by_side` | `compare`).
---@param name string
---@return boolean
function M.set_layout(name)
  if not VALID_LAYOUTS[name] then
    return false
  end
  if state.layout ~= name then
    state.layout = name
    state.zoomed_pane = nil
    M.emit("layout", { layout = name })
  end
  return true
end

---Set active workspace presentation (`floating` | `docked`).
---@param name string
---@return boolean
function M.set_presentation(name)
  if not VALID_PRESENTATIONS[name] then
    return false
  end
  if state.presentation ~= name then
    state.presentation = name
    M.emit("layout", { presentation = name })
  end
  return true
end

---Update live statusbar fields (partial patch).
---@param patch table
function M.patch_status(patch)
  if type(patch) ~= "table" then
    return
  end
  for k, v in pairs(patch) do
    if v == vim.NIL then
      state.status[k] = nil
    else
      state.status[k] = v
    end
  end
  M.emit("status", state.status)
end

---Record a recently used connection profile name (non-secret, deduplicated, capped at 12).
---@param profile_name string
function M.touch_recent_connection(profile_name)
  if not profile_name or profile_name == "" then
    return
  end
  local out = { profile_name }
  for _, n in ipairs(state.recent_connections) do
    if n ~= profile_name and #out < 12 then
      out[#out + 1] = n
    end
  end
  state.recent_connections = out
  M.emit("connections", { recent = out })
end

---Toggle favorite flag on a connection profile name.
---@param profile_name string
---@return boolean is_favorite
function M.toggle_favorite_connection(profile_name)
  if not profile_name or profile_name == "" then
    return false
  end
  if state.favorite_connections[profile_name] then
    state.favorite_connections[profile_name] = nil
  else
    state.favorite_connections[profile_name] = true
  end
  M.emit("connections", { favorites = state.favorite_connections })
  return state.favorite_connections[profile_name] == true
end

---Check whether a connection profile is favorited.
---@param profile_name string
---@return boolean
function M.is_favorite_connection(profile_name)
  return state.favorite_connections[profile_name] == true
end

---Pin a result set snapshot in memory (respecting configurable `ui.results.max_pinned` limit).
---Explicitly tags snapshot metadata so pinned data is never confused with live database state.
---@param snapshot table
---@return table pinned
function M.pin_result(snapshot)
  local max_pins = (config.options.ui and config.options.ui.results and config.options.ui.results.max_pinned) or 6
  if max_pins < 1 then
    max_pins = 6
  end
  state.pin_seq = state.pin_seq + 1
  local pin = {
    id = string.format("pin-%d", state.pin_seq),
    label = snapshot.label or string.format("Pin #%d", state.pin_seq),
    profile_name = snapshot.profile_name or "?",
    database = snapshot.database or "",
    environment = snapshot.environment or "",
    readonly = snapshot.readonly == true,
    sql = snapshot.sql or "",
    timestamp = snapshot.timestamp or os.date("%Y-%m-%d %H:%M:%S"),
    columns = vim.deepcopy(snapshot.columns or {}),
    rows = vim.deepcopy(snapshot.rows or {}),
    row_count = #(snapshot.rows or {}),
    elapsed_ms = snapshot.elapsed_ms or 0,
    truncated = snapshot.truncated == true,
    has_more = snapshot.has_more == true,
    historical = true,
  }
  table.insert(state.pinned_results, 1, pin)
  while #state.pinned_results > max_pins do
    local removed = table.remove(state.pinned_results)
    if state.compare.left_id == removed.id then
      state.compare.left_id = nil
    end
    if state.compare.right_id == removed.id then
      state.compare.right_id = nil
    end
  end
  M.emit("pins", state.pinned_results)
  return pin
end

---Return all currently pinned result snapshots (newest first).
---@return table[]
function M.list_pins()
  return state.pinned_results
end

---Find a pinned result snapshot by ID.
---@param id string|nil
---@return table|nil
function M.get_pin(id)
  if not id then
    return nil
  end
  for _, p in ipairs(state.pinned_results) do
    if p.id == id then
      return p
    end
  end
  return nil
end

---Unpin a single snapshot by ID.
---@param id string
---@return boolean
function M.unpin_result(id)
  for i, p in ipairs(state.pinned_results) do
    if p.id == id then
      table.remove(state.pinned_results, i)
      if state.compare.left_id == id then
        state.compare.left_id = nil
      end
      if state.compare.right_id == id then
        state.compare.right_id = nil
      end
      M.emit("pins", state.pinned_results)
      return true
    end
  end
  return false
end

---Clear all pinned snapshots from memory.
function M.clear_pins()
  state.pinned_results = {}
  state.compare.left_id = nil
  state.compare.right_id = nil
  M.emit("pins", state.pinned_results)
end

---Set comparison pair by pin IDs.
---@param left_id string|nil
---@param right_id string|nil
function M.set_compare_pair(left_id, right_id)
  state.compare.left_id = left_id
  state.compare.right_id = right_id
  M.emit("pins", state.pinned_results)
end

---Get or update column preferences for a specific result schema signature.
---@param sig string
---@return table|nil
function M.get_column_prefs(sig)
  if not sig or sig == "" then
    return nil
  end
  return state.column_prefs[sig]
end

---Store column preferences for a specific result schema signature (capped at 64 entries).
---@param sig string
---@param prefs table|nil
function M.set_column_prefs(sig, prefs)
  if not sig or sig == "" then
    return
  end
  state.column_prefs[sig] = prefs
  -- Keep bounded
  local count = 0
  local first_key = nil
  for k, _ in pairs(state.column_prefs) do
    count = count + 1
    if not first_key and k ~= sig then
      first_key = k
    end
  end
  if count > 64 and first_key then
    state.column_prefs[first_key] = nil
  end
  M.emit("prefs", { sig = sig })
end

---Export strictly safe, non-secret logical workspace metadata for disk persistence.
---Never includes credentials, tokens, or query result rows.
---@return table
function M.export_persisted()
  local favs = {}
  for k, v in pairs(state.favorite_connections) do
    if v then
      favs[#favs + 1] = k
    end
  end
  table.sort(favs)

  local expanded = {}
  for k, v in pairs(state.explorer_expanded) do
    if v then
      expanded[#expanded + 1] = k
    end
  end
  table.sort(expanded)

  return {
    layout = state.layout,
    presentation = state.presentation,
    float_mode = state.float_mode,
    sidebar_visible = state.sidebar_visible,
    sidebar_width = state.sidebar_width,
    recent_connections = vim.deepcopy(state.recent_connections),
    favorite_connections = favs,
    explorer_expanded = expanded,
    column_prefs = vim.deepcopy(state.column_prefs),
  }
end

---Restore previously persisted non-secret workspace metadata safely.
---@param data table|nil
function M.import_persisted(data)
  if type(data) ~= "table" then
    return
  end
  if data.layout and VALID_LAYOUTS[data.layout] then
    -- Do not restore directly into empty compare layout (pins are session-only)
    state.layout = (data.layout == "compare") and "studio" or data.layout
  end
  if data.presentation and VALID_PRESENTATIONS[data.presentation] then
    state.presentation = data.presentation
  end
  if data.float_mode == "float" or data.float_mode == "maximized" then
    state.float_mode = data.float_mode
  end
  if type(data.sidebar_visible) == "boolean" then
    state.sidebar_visible = data.sidebar_visible
  end
  if type(data.sidebar_width) == "number" and data.sidebar_width >= 24 then
    state.sidebar_width = data.sidebar_width
  end
  if type(data.recent_connections) == "table" then
    state.recent_connections = {}
    for _, n in ipairs(data.recent_connections) do
      if type(n) == "string" and n ~= "" and #state.recent_connections < 12 then
        state.recent_connections[#state.recent_connections + 1] = n
      end
    end
  end
  if type(data.favorite_connections) == "table" then
    state.favorite_connections = {}
    for _, n in ipairs(data.favorite_connections) do
      if type(n) == "string" and n ~= "" then
        state.favorite_connections[n] = true
      end
    end
  end
  if type(data.explorer_expanded) == "table" then
    state.explorer_expanded = {}
    for _, id in ipairs(data.explorer_expanded) do
      if type(id) == "string" and id ~= "" then
        state.explorer_expanded[id] = true
      end
    end
  end
  if type(data.column_prefs) == "table" then
    state.column_prefs = vim.deepcopy(data.column_prefs)
  end
end

---Reset logical state (primarily for unit tests).
function M._reset_for_test()
  state = initial_state()
end

return M
