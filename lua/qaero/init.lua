-- Public Lua API for qaero.nvim.
-- Preserves full backward compatibility with all existing entrypoints while exposing
-- clean, stable structured namespaces (`actions`, `workspace`, `connections`, `results`).

local M = {}

---Configure qaero.nvim. Does NOT spawn the engine subprocess during setup.
---@param opts table|nil
function M.setup(opts)
  local config = require("qaero.config")
  config.setup(opts)

  -- Optionally register schema-aware nvim-cmp source if cmp is already loaded.
  pcall(function()
    if package.loaded["cmp"] then
      require("qaero.integrations.cmp").register()
    end
  end)

  -- Optionally register <leader>d group with which-key when keymaps are enabled and which-key is loaded.
  pcall(function()
    if config.options.ui and config.options.ui.keymaps and package.loaded["which-key"] then
      require("qaero.integrations.which_key").register()
    end
  end)
end

---Return a concise statusline component for the current SQL buffer, or live background query status
---when the SQL Studio is minimized while a query runs.
---@param buf integer|nil
---@return string
function M.statusline(buf)
  local ctx = require("qaero.connections").statusline(buf)
  if ctx ~= "" then
    return ctx
  end
  if package.loaded["qaero.editor.tabs"] then
    local running = require("qaero.editor.tabs").running_status()
    if running ~= "" then
      return running
    end
  end
  return ""
end

---Open the Qaero SQL Studio workspace.
---@param opts table|nil
function M.open(opts)
  require("qaero.ui.workspace").open(opts)
end

---Close / minimize the Qaero SQL Studio workspace (preserving tabs, results, and DB sessions).
function M.close()
  require("qaero.ui.workspace").close()
end

---Toggle / minimize the Qaero SQL Studio (opens Connection Dashboard on initial cold start if enabled).
---@param opts table|nil
function M.toggle(opts)
  require("qaero.ui.workspace").toggle(opts)
end

---Open the compact Connection Dashboard.
---@param opts table|nil
function M.dashboard(opts)
  require("qaero.ui.workspace").dashboard(opts)
end

---Maximize or restore the Floating SQL Studio.
function M.maximize()
  require("qaero.ui.workspace").toggle_maximize()
end

---Zoom the active studio pane.
---@param pane string|nil
function M.zoom(pane)
  require("qaero.ui.workspace").toggle_zoom(pane)
end

---Open the searchable Qaero Contextual Action Palette.
---@param ctx table|nil
function M.menu(ctx)
  return require("qaero.core.actions").open_palette(ctx)
end

---Structured Actions namespace (`qaero.actions.open()`, `qaero.actions.execute(id)`, `qaero.actions.list()`).
M.actions = {
  open = function(ctx)
    return require("qaero.core.actions").open_palette(ctx)
  end,
  execute = function(action_id, ctx)
    return require("qaero.core.actions").execute(action_id, ctx)
  end,
  list = function(ctx, opts)
    return require("qaero.core.actions").list(ctx, opts)
  end,
  register = function(def)
    return require("qaero.core.actions").register(def)
  end,
  help = function(pane, ctx)
    return require("qaero.core.actions").show_help(pane, ctx)
  end,
}

---Structured Workspace namespace (`qaero.workspace.set_layout()`, `focus()`, `toggle_panel()`, `set_presentation()`).
M.workspace = {
  open = function(opts)
    return require("qaero.ui.workspace").open(opts)
  end,
  close = function()
    return require("qaero.ui.workspace").close()
  end,
  toggle = function(opts)
    return require("qaero.ui.workspace").toggle(opts)
  end,
  set_layout = function(layout_name)
    return require("qaero.ui.workspace").set_layout(layout_name)
  end,
  set_presentation = function(pres)
    return require("qaero.ui.workspace").set_presentation(pres)
  end,
  toggle_presentation = function()
    return require("qaero.ui.workspace").toggle_presentation()
  end,
  focus = function(component)
    return require("qaero.ui.workspace").focus(component)
  end,
  toggle_panel = function(component)
    return require("qaero.ui.workspace").toggle_panel(component)
  end,
  open_file = function(buf)
    return require("qaero.ui.workspace").open_current_file(buf)
  end,
  get_state = function()
    return require("qaero.ui.layout").get_state()
  end,
}

---Structured Connections namespace (callable as `qaero.connections(opts)` for legacy compatibility AND `qaero.connections.select()`).
M.connections = setmetatable({
  select = function(opts)
    return require("qaero.connections.manager").open(opts)
  end,
  dashboard = function(opts)
    return require("qaero.connections.dashboard").open(opts)
  end,
  connect = function(profile_name, opts, cb)
    return M.connect(profile_name, opts, cb)
  end,
  disconnect = function(profile_name, cb)
    return require("qaero.connections").disconnect(profile_name, cb)
  end,
  test = function(profile_name, cb)
    return require("qaero.connections").test(profile_name, cb)
  end,
  add = function(opts)
    return require("qaero.connections").add_interactive(opts)
  end,
  edit = function(profile_name)
    return require("qaero.connections").edit_interactive(profile_name)
  end,
  delete = function(profile_name)
    return require("qaero.connections").delete_interactive(profile_name)
  end,
  trust_project = function(cb)
    return require("qaero.connections.store").trust_project_interactive(cb)
  end,
  list = function()
    return require("qaero.connections").list_configured()
  end,
  active = function()
    return require("qaero.connections").list_active()
  end,
}, {
  __call = function(_, opts)
    return require("qaero.connections.manager").open(opts)
  end,
})

---Structured Results namespace (`qaero.results.inspect()`, `pin()`, `compare()`, `copy_menu()`, `export()`).
M.results = {
  inspect = function()
    return require("qaero.results").inspect_current()
  end,
  toggle_inspector = function()
    return require("qaero.results").toggle_inspector()
  end,
  pin = function(label)
    return require("qaero.results").pin_current(label)
  end,
  compare = function(left_id, right_id)
    return require("qaero.results").open_compare(left_id, right_id)
  end,
  copy_menu = function()
    return require("qaero.results").open_copy_menu()
  end,
  filter = function()
    return require("qaero.results").prompt_filter()
  end,
  export = function(fmt)
    return require("qaero.transfer").export_interactive(fmt)
  end,
  get_state = function()
    return require("qaero.results").get_state()
  end,
}

---Connect to a configured profile (or open picker when profile_name is nil).
---@param profile_name string|nil
---@param opts table|nil
---@param cb fun(err, entry)|nil
function M.connect(profile_name, opts, cb)
  local connections = require("qaero.connections")
  if profile_name then
    connections.connect(profile_name, opts, cb)
  else
    connections.pick_and_connect(opts)
  end
end

---Disconnect a profile.
---@param profile_name string
---@param cb fun(err)|nil
function M.disconnect(profile_name, cb)
  require("qaero.connections").disconnect(profile_name, cb)
end

---Open the interactive modal to add a new database connection.
---@param opts table|nil
function M.add_connection(opts)
  require("qaero.connections").add_interactive(opts)
end

---Open the interactive modal to edit an existing database connection.
---@param profile_name string|nil
function M.edit_connection(profile_name)
  require("qaero.connections").edit_interactive(profile_name)
end

---Delete a saved/project/session database connection.
---@param profile_name string|nil
function M.delete_connection(profile_name)
  require("qaero.connections").delete_interactive(profile_name)
end

---Open a new SQL scratchpad bound to a profile.
---@param opts table|nil
---@return integer
function M.scratch(opts)
  return require("qaero.editor").open_scratch(opts)
end

---Execute SQL programmatically.
---@param sql string
---@param opts table|nil
function M.query(sql, opts)
  require("qaero.editor").execute_sql(sql, opts)
end

---Cancel the active query or streaming export.
function M.cancel()
  require("qaero.editor").cancel()
end

---Gracefully stop the background engine subprocess.
---@param sync boolean|nil
function M.shutdown(sync)
  require("qaero.rpc.client").shutdown(sync)
end

return M
