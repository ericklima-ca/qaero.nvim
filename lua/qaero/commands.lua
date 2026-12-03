local M = {}

---Tab completion helper for all configured connection profiles.
---@return string[]
function M.complete_profiles()
  return require("qaero.connections").list_configured()
end

---Tab completion helper for active connection profiles.
---@return string[]
function M.complete_active_profiles()
  return require("qaero.connections").list_active()
end

---Dispatch a :Qaero* user command lazily.
---@param action string
---@param args table
function M.dispatch(action, args)
  args = args or {}
  local arg = vim.trim(args.args or "")

  if action == "toggle" then
    require("qaero.ui.workspace").toggle()
  elseif action == "dashboard" then
    require("qaero.ui.workspace").dashboard()
  elseif action == "actions" then
    require("qaero.core.actions").open_palette()
  elseif action == "layout" then
    if arg == "floating" or arg == "docked" then
      require("qaero.ui.workspace").set_presentation(arg)
    elseif arg ~= "" then
      if not require("qaero.ui.workspace").set_layout(arg) then
        vim.notify("Qaero: Unknown layout '" .. arg .. "'. Use: studio, editor, data, side_by_side, compare, floating, docked.", vim.log.levels.WARN)
      end
    else
      require("qaero.core.actions").execute("workspace.switch_layout")
    end
  elseif action == "pin" then
    require("qaero.results").pin_current()
  elseif action == "compare" then
    require("qaero.results").open_compare()
  elseif action == "inspect" then
    require("qaero.results").toggle_inspector()
  elseif action == "maximize" then
    require("qaero.ui.workspace").toggle_maximize()
  elseif action == "zoom" then
    require("qaero.ui.workspace").toggle_zoom(arg ~= "" and arg or nil)
  elseif action == "sidebar" then
    require("qaero.explorer").toggle()
  elseif action == "open_file" then
    require("qaero.ui.workspace").open_current_file()
  elseif action == "tab_new" then
    require("qaero.editor.tabs").new_tab(arg ~= "" and { title = arg } or nil)
  elseif action == "tab_close" then
    require("qaero.editor.tabs").close_tab()
  elseif action == "tab_rename" then
    require("qaero.editor.tabs").rename_tab(nil, arg ~= "" and arg or nil)
  elseif action == "tab_next" then
    require("qaero.editor.tabs").next_tab()
  elseif action == "tab_prev" then
    require("qaero.editor.tabs").prev_tab()
  elseif action == "tab_star" then
    require("qaero.editor.tabs").toggle_star()
  elseif action == "menu" or action == "help" then
    require("qaero.ui.menu").open_main_menu()
  elseif action == "connections" then
    local cur_buf = vim.api.nvim_get_current_buf()
    local bind_buf = (vim.bo[cur_buf].filetype == "sql") and cur_buf or nil
    require("qaero.connections.manager").open({ bind_buf = bind_buf })
  elseif action == "connect" then
    local connections = require("qaero.connections")
    local cur_buf = vim.api.nvim_get_current_buf()
    local bind_buf = (vim.bo[cur_buf].filetype == "sql") and cur_buf or nil
    if not bind_buf then
      -- If running :QaeroConnect from outside a SQL buffer (e.g. Sidebar or code window),
      -- also bind the active Studio SQL tab if that tab is currently unbound or disconnected.
      local tabs = require("qaero.editor.tabs")
      local cur_tab = tabs.current()
      if cur_tab and cur_tab.buf and vim.api.nvim_buf_is_valid(cur_tab.buf) then
        local tab_prof = connections.get_buffer_profile(cur_tab.buf)
        local tab_entry = tab_prof and connections.get_active(tab_prof) or nil
        if not tab_prof or not tab_entry or tab_entry.state ~= "connected" then
          bind_buf = cur_tab.buf
        end
      end
    end
    if arg ~= "" then
      connections.connect(arg, { bind_buf = bind_buf })
    else
      connections.pick_and_connect({ bind_buf = bind_buf })
    end
  elseif action == "add_connection" then
    local cur_buf = vim.api.nvim_get_current_buf()
    local bind_buf = (vim.bo[cur_buf].filetype == "sql") and cur_buf or nil
    require("qaero.connections").add_interactive({ bind_buf = bind_buf })
  elseif action == "edit_connection" then
    require("qaero.connections").edit_interactive(arg ~= "" and arg or nil)
  elseif action == "delete_connection" then
    require("qaero.connections").delete_interactive(arg ~= "" and arg or nil)
  elseif action == "trust_project" then
    local store = require("qaero.connections.store")
    store.sync(function()
      local ps = store.project_status()
      if not ps or not ps.found then
        vim.notify("Qaero: No .qaero.json found in current directory or parents.", vim.log.levels.INFO)
        return
      end
      if ps.trusted then
        vim.notify("Qaero: Project .qaero.json in " .. (ps.project_dir or ".") .. " is already trusted.", vim.log.levels.INFO)
        return
      end
      store.prompt_trust_project()
    end)
  elseif action == "disconnect" then
    local connections = require("qaero.connections")
    if arg ~= "" then
      connections.disconnect(arg)
    else
      local active = connections.list_active()
      if #active == 0 then
        vim.notify("Qaero: No active connections.", vim.log.levels.INFO)
        return
      end
      require("qaero.ui.picker").select_native(active, { title = "Disconnect Profile" }, function(choice)
        if choice then
          connections.disconnect(choice)
        end
      end)
    end
  elseif action == "test_connection" then
    local connections = require("qaero.connections")
    if arg ~= "" then
      connections.test(arg)
    else
      local names = connections.list_configured()
      if #names == 0 then
        vim.notify("Qaero: No connections configured.", vim.log.levels.WARN)
        return
      end
      require("qaero.ui.picker").select_native(names, { title = "Test Connection Profile" }, function(choice)
        if choice then
          connections.test(choice)
        end
      end)
    end
  elseif action == "query" then
    require("qaero.editor").execute_current(args)
  elseif action == "query_all" then
    require("qaero.editor").execute_buffer()
  elseif action == "scratch" then
    require("qaero.editor").open_scratch({ profile = arg ~= "" and arg or nil })
  elseif action == "explorer" then
    require("qaero.explorer").toggle()
  elseif action == "find_table" then
    require("qaero.explorer").find_table(arg)
  elseif action == "results" then
    require("qaero.results").open(true)
  elseif action == "history" then
    require("qaero.history").search(arg)
  elseif action == "export" then
    require("qaero.transfer").export_interactive(arg ~= "" and arg or nil)
  elseif action == "explain" then
    require("qaero.editor").explain(args)
  elseif action == "cancel" then
    require("qaero.editor").cancel()
  elseif action == "build" then
    require("qaero.build").run()
  else
    vim.notify("Qaero: Unknown command action: " .. tostring(action), vim.log.levels.ERROR)
  end
end

return M
