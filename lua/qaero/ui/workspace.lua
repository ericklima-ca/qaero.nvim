-- Floating SQL Studio Workspace Orchestrator.
-- Coordinates Layout Engine, 3-Mode Sidebar, Persisted Multi-Tab Editor, Sticky Results, and Record Drawer.

local layout = require("qaero.ui.layout")
local explorer = require("qaero.explorer")
local tabs = require("qaero.editor.tabs")
local results = require("qaero.results")
local store = require("qaero.connections.store")
local rpc = require("qaero.rpc.client")

local M = {}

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

---Open (or restore from minimized) the Floating SQL Studio over your current coding window.
---@param opts table|nil { focus?: "sidebar"|"editor"|"results", open_file?: string }
function M.open(opts)
  opts = opts or {}
  prepare_studio_buffers()

  if opts.open_file and opts.open_file ~= "" then
    tabs.new_tab({ external_path = opts.open_file })
  end

  layout.show({ focus = opts.focus or "editor" })

  local cur_tab = tabs.current()
  if cur_tab then
    layout.set_buf("editor", cur_tab.buf)
    tabs.update_chrome()
    results.bind_output(cur_tab.output)
  end
  explorer.render()

  -- Lazily sync user store & project .qaero.json in background
  if rpc.is_running() or vim.fn.filereadable(vim.fn.getcwd() .. "/.qaero.json") == 1 then
    store.sync()
  end
end

---Minimize the Floating Studio (hides float windows cleanly, preserving all tabs, results, and DB sessions).
function M.hide()
  tabs.save_session()
  layout.hide()
end

---Toggle Floating Studio open / minimized.
function M.toggle()
  if layout.is_open() then
    M.hide()
  else
    M.open()
  end
end

---Toggle Floating Studio maximized (~98%x95%) vs centered floating (~90%x88%).
function M.toggle_maximize()
  if not layout.is_open() then
    M.open()
  end
  layout.toggle_maximize()
end

---Zoom only the active pane (Editor / Results / Sidebar) or restore 3-pane layout.
---@param pane string|nil
function M.toggle_zoom(pane)
  if not layout.is_open() then
    M.open()
  end
  layout.toggle_zoom_pane(pane)
end

---Open the currently edited `.sql` file directly inside a Studio tab.
function M.open_current_file()
  local path = vim.api.nvim_buf_get_name(0)
  if path == "" or vim.startswith(path, "qaero://") then
    M.open()
    return
  end
  M.open({ open_file = path, focus = "editor" })
end

return M
