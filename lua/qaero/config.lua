local M = {}

---@class QaeroConfig
M.defaults = {
  connections = {},
  engine = {
    binary = nil,
    request_timeout_ms = 35000,
    log_level = "warn",
  },
  ui = {
    layout = "studio", -- "studio" | "editor" | "data" | "side_by_side" | "compare" (legacy "horizontal"|"vertical" supported)
    presentation = "floating", -- "floating" | "docked"
    theme = "auto",
    border = "rounded",
    icons = "nerd", -- true | false | "nerd" | "ascii"
    breadcrumbs = true,
    contextual_help = true,
    statusbar = true,
    picker = "auto", -- "auto" | "native" | "snacks" | "telescope" | "fzf"
    dashboard = true, -- show compact Connection Dashboard when opening Studio with no active connection
    studio = {
      mode = "float", -- "float" | "maximized"
      width = 0.90,
      height = 0.88,
      backdrop = true,
      backdrop_blend = 35,
      sidebar_width = 32,
      editor_ratio = 0.48,
      drawer_ratio = 0.34,
      sticky_header = true,
      persist_tabs = true,
    },
    explorer = {
      enabled = true,
      width = 32,
      include_system = false,
      show_column_types = true,
      show_keys = true,
      show_row_counts = false,
    },
    results = {
      height = 16,
      width = 64,
      sticky_header = true,
      alternating_rows = true,
      semantic_highlighting = true,
      highlight_cursor_row = true,
      highlight_cursor_cell = true,
      show_row_numbers = true,
      max_pinned = 6,
    },
    persistence = {
      workspace = true,
      results = false,
    },
    float_border = "rounded",
    keymaps = false, -- opt-in; never silently overwrite user mappings
  },
  results = {
    batch_size = 100,
    max_rows = 10000,
    max_cell_width = 48,
    show_types = false,
    null_display = "NULL",
  },
  query = {
    timeout_ms = 30000,
    confirm_mutations = true,
    auto_commit = true,
  },
  history = {
    enabled = true,
    path = nil,
    max_entries = 1000,
    retain_days = 30,
    store_parameters = false,
  },
  ai = {
    enabled = false,
    provider = "copilotchat",
    context = {
      schema = true,
      relationships = true,
      indexes = false,
      sample_data = false,
    },
  },
}

M.options = vim.deepcopy(M.defaults)
M._configured = false

---Return the root directory of qaero.nvim on disk.
---@return string
function M.plugin_root()
  local src = debug.getinfo(1, "S").source
  if vim.startswith(src, "@") then
    src = src:sub(2)
  end
  -- lua/qaero/config.lua -> ../../..
  return vim.fn.fnamemodify(src, ":p:h:h:h")
end

---Resolve the qaero-engine binary path without performing hidden downloads.
---@return string|nil, string|nil
function M.find_engine_binary()
  local configured = M.options.engine and M.options.engine.binary
  if configured and configured ~= "" then
    local expanded = vim.fn.expand(configured)
    if vim.fn.executable(expanded) == 1 then
      return expanded, nil
    end
    return nil, string.format("Configured engine binary is not executable: %s", expanded)
  end

  local ext = (vim.fn.has("win32") == 1 or vim.fn.has("win64") == 1) and ".exe" or ""
  local local_bin = M.plugin_root() .. "/bin/qaero-engine" .. ext
  if vim.fn.executable(local_bin) == 1 then
    return local_bin, nil
  end

  local on_path = vim.fn.exepath("qaero-engine" .. ext)
  if on_path and on_path ~= "" then
    return on_path, nil
  end

  return nil,
    string.format(
      "qaero-engine binary not found. Run `:QaeroBuild` (or `%s` in %s) or place `qaero-engine%s` on PATH.",
      ext == ".exe" and ".\\scripts\\build.ps1" or "./scripts/build.sh",
      M.plugin_root(),
      ext
    )
end

---Set up semantic highlight groups and ColorScheme adaptation.
function M.setup_highlights()
  require("qaero.ui.theme").setup()
end

local VALID_LAYOUTS = {
  studio = true,
  editor = true,
  data = true,
  side_by_side = true,
  compare = true,
  horizontal = true, -- legacy standalone split layout
  vertical = true, -- legacy standalone split layout
}
local VALID_PRESENTATIONS = { floating = true, docked = true }
local VALID_PICKERS = { auto = true, native = true, snacks = true, telescope = true, fzf = true }

---Validate and normalize configuration options, returning a list of warning strings (if any).
---@param opts table
---@return string[]
function M.validate(opts)
  local warnings = {}
  local ui = opts.ui or {}

  if ui.layout ~= nil and not VALID_LAYOUTS[ui.layout] then
    warnings[#warnings + 1] = string.format("Invalid ui.layout %q; falling back to 'studio'", tostring(ui.layout))
    ui.layout = "studio"
  end
  if ui.presentation ~= nil and not VALID_PRESENTATIONS[ui.presentation] then
    warnings[#warnings + 1] = string.format("Invalid ui.presentation %q; falling back to 'floating'", tostring(ui.presentation))
    ui.presentation = "floating"
  end
  if ui.picker ~= nil and not VALID_PICKERS[ui.picker] then
    warnings[#warnings + 1] = string.format("Invalid ui.picker %q; falling back to 'auto'", tostring(ui.picker))
    ui.picker = "auto"
  end
  if ui.icons ~= nil and type(ui.icons) ~= "boolean" and ui.icons ~= "nerd" and ui.icons ~= "ascii" and ui.icons ~= "none" then
    warnings[#warnings + 1] = string.format("Invalid ui.icons %q; falling back to 'nerd'", tostring(ui.icons))
    ui.icons = "nerd"
  end

  -- Reconcile legacy options with newer unified options without contradictions.
  if ui.border == nil and ui.float_border ~= nil then
    ui.border = ui.float_border
  elseif ui.border ~= nil then
    ui.float_border = ui.border
  end

  ui.studio = ui.studio or {}
  ui.results = ui.results or {}
  ui.persistence = ui.persistence or {}
  ui.explorer = ui.explorer or {}

  if ui.studio.sticky_header == false then
    ui.results.sticky_header = false
  elseif ui.results.sticky_header == false then
    ui.studio.sticky_header = false
  end

  if ui.studio.persist_tabs == false or ui.persistence.workspace == false then
    ui.studio.persist_tabs = false
    ui.persistence.workspace = false
  end

  if ui.explorer.width and (type(ui.explorer.width) ~= "number" or ui.explorer.width < 18) then
    warnings[#warnings + 1] = "ui.explorer.width must be >= 18; clamped to 18"
    ui.explorer.width = 18
  end
  if ui.explorer.width and ui.studio.sidebar_width == M.defaults.ui.studio.sidebar_width then
    ui.studio.sidebar_width = ui.explorer.width
  end

  if opts.results then
    if type(opts.results.batch_size) ~= "number" or opts.results.batch_size < 1 then
      warnings[#warnings + 1] = "results.batch_size must be >= 1; reset to 100"
      opts.results.batch_size = 100
    end
    if type(opts.results.max_rows) ~= "number" or opts.results.max_rows < 1 then
      warnings[#warnings + 1] = "results.max_rows must be >= 1; reset to 10000"
      opts.results.max_rows = 10000
    end
    if type(opts.results.max_cell_width) ~= "number" or opts.results.max_cell_width < 4 then
      warnings[#warnings + 1] = "results.max_cell_width must be >= 4; reset to 48"
      opts.results.max_cell_width = 48
    end
  end

  return warnings
end

---Apply optional opt-in global keymaps only when explicitly enabled.
function M.setup_keymaps()
  local km = M.options.ui and M.options.ui.keymaps
  if not km then
    return
  end

  local defaults = {
    toggle = { "<leader>dd", "<cmd>Qaero<cr>", "Qaero: Toggle workspace" },
    connect = { "<leader>dc", "<cmd>QaeroConnect<cr>", "Qaero: Connect profile" },
    query = { "<leader>dq", "<cmd>QaeroQuery<cr>", "Qaero: Run query", "n", ":QaeroQuery<cr>" },
    query_all = { "<leader>da", "<cmd>QaeroQueryAll<cr>", "Qaero: Run buffer" },
    scratch = { "<leader>dn", "<cmd>QaeroScratch<cr>", "Qaero: New SQL scratchpad" },
    explorer = { "<leader>ds", "<cmd>QaeroExplorer<cr>", "Qaero: Schema explorer" },
    find_table = { "<leader>dt", "<cmd>QaeroFindTable<cr>", "Qaero: Find table" },
    results = { "<leader>dr", "<cmd>QaeroResults<cr>", "Qaero: Open results" },
    history = { "<leader>dh", "<cmd>QaeroHistory<cr>", "Qaero: Search history" },
    export = { "<leader>de", "<cmd>QaeroExport<cr>", "Qaero: Export results" },
    explain = { "<leader>dp", "<cmd>QaeroExplain<cr>", "Qaero: Explain query", "n", ":QaeroExplain<cr>" },
    cancel = { "<leader>dx", "<cmd>QaeroCancel<cr>", "Qaero: Cancel active operation" },
  }

  local custom = type(km) == "table" and km or {}
  for name, spec in pairs(defaults) do
    local lhs = custom[name]
    if lhs == nil then
      lhs = spec[1]
    end
    if lhs and lhs ~= false and lhs ~= "" then
      local modes = spec[4] or "n"
      vim.keymap.set(modes, lhs, spec[2], { silent = true, desc = spec[3] })
      if spec[5] then
        vim.keymap.set("v", lhs, spec[5], { silent = true, desc = spec[3] })
      end
    end
  end
end

---Configure qaero.nvim options.
---@param opts table|nil
function M.setup(opts)
  local user = opts or {}
  local merged = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), user)
  -- Respect explicit legacy border override if user passed float_border without border
  if user.ui and user.ui.float_border ~= nil and user.ui.border == nil then
    merged.ui.border = user.ui.float_border
  end
  -- Respect explicit legacy sidebar_width if user passed studio.sidebar_width without explorer.width
  if user.ui and user.ui.studio and user.ui.studio.sidebar_width and not (user.ui.explorer and user.ui.explorer.width) then
    merged.ui.explorer.width = user.ui.studio.sidebar_width
  end
  local warnings = M.validate(merged)
  M.options = merged
  M._configured = true
  M._warnings = warnings
  M.setup_highlights()
  M.setup_keymaps()
  for _, w in ipairs(warnings) do
    vim.notify("Qaero config: " .. w, vim.log.levels.WARN)
  end
end

return M
