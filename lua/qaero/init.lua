local M = {}

---Configure qaero.nvim. Does NOT spawn the engine subprocess during setup.
---@param opts table|nil
function M.setup(opts)
  require("qaero.config").setup(opts)
  -- Optionally register schema-aware nvim-cmp source if cmp is already installed/loaded.
  pcall(function()
    if package.loaded["cmp"] then
      require("qaero.integrations.cmp").register()
    end
  end)
end

---Return a concise statusline component for the current SQL buffer, or live background query status
---when the Floating Studio is minimized while a query runs.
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

---Toggle / minimize the Qaero Floating SQL Studio.
function M.toggle()
  require("qaero.ui.workspace").toggle()
end

---Maximize or restore the Floating SQL Studio.
function M.maximize()
  require("qaero.ui.workspace").toggle_maximize()
end

---Zoom the active studio pane.
function M.zoom()
  require("qaero.ui.workspace").toggle_zoom()
end

---Open the Qaero interactive command menu.
function M.menu()
  require("qaero.ui.menu").open_main_menu()
end

---Open the Connections Manager dashboard.
---@param opts table|nil
function M.connections(opts)
  require("qaero.connections.manager").open(opts)
end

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
