local M = {}

---Tab completion helper for all configured connection profiles.
---@return string[]
function M.complete_profiles()
  return require("qaero.connections").list_configured()
end

---Dispatch one of the 7 public :Qaero* user commands lazily.
---@param action string
---@param args table|nil
function M.dispatch(action, args)
  args = args or {}
  local arg = vim.trim(args.args or "")

  if action == "toggle" then
    require("qaero.ui.workspace").toggle()
  elseif action == "actions" then
    require("qaero.core.actions").open_palette()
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
  elseif action == "query" then
    if arg == "" then
      require("qaero.editor").execute_current(args)
    elseif arg == "all" then
      if args.range and args.range > 0 then
        vim.notify(
          "Qaero: Cannot combine a visual range with ':QaeroQuery all'. Use either :'<,'>QaeroQuery or :QaeroQuery all.",
          vim.log.levels.WARN
        )
        return
      end
      require("qaero.editor").execute_buffer()
    else
      vim.notify(
        string.format("Qaero: Unknown argument %q for :QaeroQuery. Use ':QaeroQuery' or ':QaeroQuery all'.", arg),
        vim.log.levels.WARN
      )
    end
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
