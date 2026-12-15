-- Integrated SQL Studio Workspace Orchestrator.
-- Coordinates Adaptive Layout Engine (floating & docked), Explorer Sidebar,
-- Persisted Multi-Tab Editor, Sticky Results, Record Inspector, Comparison View, and Connection Dashboard.

local config = require("qaero.config")
local core_state = require("qaero.core.state")
local layout = require("qaero.ui.layout")
local explorer = require("qaero.explorer")
local tabs = require("qaero.editor.tabs")
local results = require("qaero.results")
local connections = require("qaero.connections")
local store = require("qaero.connections.store")
local rpc = require("qaero.rpc.client")

local M = {}

local opened_once = false

local function prepare_studio_buffers()
  tabs.ensure_loaded()
  local cur_tab = tabs.current()

  explorer.ensure_buffer()
  results.ensure_buffers()

  if cur_tab then
    layout.set_buf("editor", cur_tab.buf)
    results.bind_output(cur_tab.output)
  end
end

---Open (or restore from minimized) the SQL Studio workspace.
---@param opts table|nil { focus?: string, open_file?: string, layout?: string, presentation?: string, skip_dashboard?: boolean }
function M.open(opts)
  opts = opts or {}
  opened_once = true
  prepare_studio_buffers()

  if opts.presentation then
    layout.set_presentation(opts.presentation)
  end
  if opts.layout then
    layout.set_layout(opts.layout)
  end

  if opts.open_file and opts.open_file ~= "" then
    tabs.new_tab({ external_path = opts.open_file })
  end

  layout.show({ focus = opts.focus or "editor" })

  local cur_tab = tabs.current()
  if cur_tab then
    layout.set_buf("editor", cur_tab.buf)
    tabs.restore_cursor(cur_tab)
    tabs.update_chrome()
    results.bind_output(cur_tab.output)
  end
  explorer.render()
  layout.update_header()
  layout.update_statusbar()

  -- Lazily sync user store & project .qaero.json in background
  if rpc.is_running() or vim.fn.filereadable(vim.fn.getcwd() .. "/.qaero.json") == 1 then
    store.sync()
  end
end

---Minimize/hide the SQL Studio (preserves all tabs, results, logical state, and DB sessions).
function M.hide()
  tabs.capture_cursor()
  tabs.save_session()
  layout.hide()
end

---Close alias for `M.hide()` (matches public API `qaero.close()`).
function M.close()
  M.hide()
end

---Toggle SQL Studio open / minimized.
---On initial open with no active connections (and `ui.dashboard ~= false`), shows the compact Connection Dashboard.
---@param opts table|nil
function M.toggle(opts)
  opts = opts or {}
  local dashboard = require("qaero.connections.dashboard")
  if dashboard.is_open() then
    dashboard.close()
    return
  end
  if layout.is_open() then
    M.hide()
    return
  end

  local want_dash = (config.options.ui and config.options.ui.dashboard ~= false)
    and not opts.skip_dashboard
    and not opened_once
    and #connections.list_active() == 0
  if want_dash then
    tabs.ensure_loaded()
    dashboard.open()
    return
  end

  M.open(opts)
end

---Open the compact Connection Dashboard explicitly.
---@param opts table|nil
function M.dashboard(opts)
  require("qaero.connections.dashboard").open(opts)
end

---Switch active workspace layout (`studio` | `editor` | `data` | `side_by_side` | `compare`).
---@param layout_name string
---@return boolean
function M.set_layout(layout_name)
  if not layout.is_open() then
    M.open({ layout = layout_name })
    return true
  end
  local ok = layout.set_layout(layout_name)
  if ok then
    if layout_name == "compare" and results.render_compare then
      results.render_compare()
    else
      results.render()
    end
    tabs.update_chrome()
    explorer.render()
    tabs.save_session()
  end
  return ok
end

---Switch workspace presentation (`floating` | `docked`).
---@param pres "floating"|"docked"
---@return boolean
function M.set_presentation(pres)
  local ok = layout.set_presentation(pres)
  if ok and layout.is_open() then
    results.render()
    tabs.update_chrome()
    explorer.render()
    tabs.save_session()
  end
  return ok
end

---Toggle between floating and docked tabpage presentation.
function M.toggle_presentation()
  local cur = core_state.get().presentation
  M.set_presentation(cur == "floating" and "docked" or "floating")
end

---Focus a specific studio panel (`sidebar` | `explorer` | `editor` | `results` | `drawer` | `inspector`).
---@param panel string
function M.focus(panel)
  local target = panel
  if target == "explorer" then
    target = "sidebar"
  elseif target == "inspector" then
    target = "drawer"
  end
  if not layout.is_open() then
    M.open({ focus = target })
    return
  end
  if target == "sidebar" and not layout.get_state().sidebar_visible then
    layout.toggle_sidebar()
  elseif target == "drawer" and not layout.get_state().drawer_visible then
    layout.set_drawer_visible(true)
  end
  layout.focus(target)
end

---Toggle a workspace panel (`explorer` | `sidebar` | `inspector` | `drawer`).
---@param panel string
function M.toggle_panel(panel)
  if panel == "explorer" or panel == "sidebar" then
    if not layout.is_open() then
      M.open()
    end
    layout.toggle_sidebar()
    explorer.render()
    tabs.save_session()
  elseif panel == "inspector" or panel == "drawer" then
    if not layout.is_open() then
      M.open()
    end
    require("qaero.results.drawer").toggle()
  end
end

---Toggle Studio maximized (~100%x96%) vs centered floating (~90%x88%).
function M.toggle_maximize()
  if not layout.is_open() then
    M.open()
  end
  layout.toggle_maximize()
end

---Zoom only the active pane (Editor / Results / Sidebar) or restore multi-pane layout.
---@param pane string|nil
function M.toggle_zoom(pane)
  if not layout.is_open() then
    M.open()
  end
  layout.toggle_zoom_pane(pane)
end

---Check whether `buf` is a real file-backed SQL file or SQL buffer eligible to open in Studio.
---@param buf integer|nil
---@return boolean
function M.is_sql_file_buffer(buf)
  local target = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  if not target or not vim.api.nvim_buf_is_valid(target) then
    return false
  end
  if vim.bo[target].buftype ~= "" then
    return false
  end
  local path = vim.api.nvim_buf_get_name(target)
  if path == "" or vim.startswith(path, "qaero://") then
    return false
  end
  if vim.bo[target].filetype == "sql" then
    return true
  end
  return path:lower():match("%.sql$") ~= nil
end

---Open the currently edited (or specified) file-backed SQL buffer directly inside a Studio tab.
---@param buf integer|nil
---@return boolean
function M.open_current_file(buf)
  local target = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  if not M.is_sql_file_buffer(target) then
    vim.notify("Qaero: Focus a file-backed SQL buffer (.sql) to open it in Studio.", vim.log.levels.WARN)
    return false
  end
  local path = vim.api.nvim_buf_get_name(target)
  M.open({ open_file = path, focus = "editor" })
  return true
end

---Reset workspace orchestrator flag (for unit tests).
function M._reset_for_test()
  opened_once = false
end

return M
