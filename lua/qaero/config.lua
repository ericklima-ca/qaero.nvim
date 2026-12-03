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
    layout = "horizontal", -- "horizontal" | "vertical" (used in non-studio split mode)
    icons = "nerd", -- "nerd" | "ascii"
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
      width = 34,
      include_system = false,
    },
    results = {
      height = 16,
      width = 64,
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

---Set up default highlight groups linked to native Neovim groups for colorscheme compatibility.
function M.setup_highlights()
  local links = {
    QaeroHeader = "Title",
    QaeroBorder = "FloatBorder",
    QaeroColumnHeader = "Identifier",
    QaeroColumnType = "Type",
    QaeroNull = "Comment",
    QaeroNumber = "Number",
    QaeroBoolean = "Boolean",
    QaeroString = "String",
    QaeroTruncated = "WarningMsg",
    QaeroError = "DiagnosticError",
    QaeroEnvDev = "DiagnosticOk",
    QaeroEnvStaging = "DiagnosticWarn",
    QaeroEnvProd = "DiagnosticError",
    QaeroReadOnly = "WarningMsg",
    QaeroConnected = "DiagnosticOk",
    QaeroDisconnected = "Comment",
    QaeroUncertain = "DiagnosticWarn",
    QaeroTreeFolder = "Directory",
    QaeroTreeTable = "Identifier",
    QaeroTreeView = "Type",
    QaeroTreeColumn = "Normal",
    QaeroKeycap = "Special",
    QaeroButton = "Function",
    QaeroSection = "Title",
    QaeroHint = "Comment",
    QaeroAccent = "DiagnosticInfo",
    QaeroTabActive = "TabLineSel",
    QaeroTabInactive = "Comment",
    QaeroGutter = "DiagnosticInfo",
    QaeroRowNum = "LineNr",
    QaeroNotice = "DiagnosticInfo",
    QaeroWarn = "DiagnosticWarn",
    QaeroBackdrop = "Normal",
  }
  for group, target in pairs(links) do
    vim.api.nvim_set_hl(0, group, { default = true, link = target })
  end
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
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  M._configured = true
  M.setup_highlights()
  M.setup_keymaps()
end

return M
