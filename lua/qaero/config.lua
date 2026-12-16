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
    editor_question_palette = false, -- opt in to using ? for Qaero Commands inside SQL tabs
    statusbar = true,
    picker = "auto", -- "auto" | "native" | "snacks" | "telescope" | "fzf"
    dashboard = true, -- show compact Connection Dashboard when opening Studio with no active connection
    studio = {
      mode = "float", -- "float" | "maximized"
      width = 0.90,
      height = 0.88,
      backdrop = true,
      backdrop_blend = 35,
      sidebar_width = 40,
      editor_ratio = 0.48,
      drawer_ratio = 0.34,
      sticky_header = true,
      persist_tabs = true,
    },
    explorer = {
      enabled = true,
      width = 40,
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
M._effective_keymaps = {}
M._installed_keymaps = {}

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

---Declarative specifications for opt-in global keymaps (`ui.keymaps = true` or table).
M.KEYMAP_SPECS = {
  toggle = {
    lhs = "<leader>dd",
    rhs = "<cmd>Qaero<cr>",
    desc = "Qaero: Toggle workspace",
    cmd = "qaero",
  },
  actions = {
    lhs = "<leader>d:",
    rhs = "<cmd>QaeroActions<cr>",
    desc = "Qaero: Action palette",
    cmd = "qaeroactions",
  },
  connect = {
    lhs = "<leader>dc",
    rhs = "<cmd>QaeroConnect<cr>",
    desc = "Qaero: Connect profile",
    cmd = "qaeroconnect",
  },
  query = {
    lhs = "<leader>dq",
    rhs = "<cmd>QaeroQuery<cr>",
    v_rhs = ":QaeroQuery<cr>",
    desc = "Qaero: Run query",
    cmd = "qaeroquery",
  },
  query_all = {
    lhs = "<leader>da",
    rhs = "<cmd>QaeroQuery all<cr>",
    desc = "Qaero: Run complete SQL buffer",
    cmd = "qaeroquery all",
  },
  scratch = {
    lhs = "<leader>dn",
    rhs = function()
      require("qaero.core.actions").execute("editor.open_scratch")
    end,
    desc = "Qaero: Open standalone SQL scratchpad",
  },
  explorer = {
    lhs = "<leader>ds",
    rhs = function()
      require("qaero.core.actions").execute("workspace.toggle_explorer")
    end,
    desc = "Qaero: Toggle database explorer",
  },
  find_table = {
    lhs = "<leader>dt",
    rhs = function()
      require("qaero.core.actions").execute("explorer.search")
    end,
    desc = "Qaero: Find table",
  },
  results = {
    lhs = "<leader>dr",
    rhs = function()
      require("qaero.core.actions").execute("results.open")
    end,
    desc = "Qaero: Focus results",
  },
  history = {
    lhs = "<leader>dh",
    rhs = function()
      require("qaero.core.actions").execute("app.history")
    end,
    desc = "Qaero: Search history",
  },
  export = {
    lhs = "<leader>de",
    rhs = function()
      require("qaero.core.actions").execute("results.export")
    end,
    desc = "Qaero: Export results",
  },
  explain = {
    lhs = "<leader>dp",
    rhs = "<cmd>QaeroExplain<cr>",
    v_rhs = ":QaeroExplain<cr>",
    desc = "Qaero: Explain query",
    cmd = "qaeroexplain",
  },
  cancel = {
    lhs = "<leader>dx",
    rhs = "<cmd>QaeroCancel<cr>",
    desc = "Qaero: Cancel active operation",
    cmd = "qaerocancel",
  },
}

local function normalize_ex_rhs(rhs)
  if type(rhs) ~= "string" then
    return nil
  end
  local s = rhs:lower()
  s = s:gsub("^<cmd>", ""):gsub("^:", "")
  s = s:gsub("<cr>$", "")
  s = vim.trim(s):gsub("%s+", " ")
  return s
end

local function is_qaero_mapping(map_dict)
  if type(map_dict) ~= "table" or vim.tbl_isempty(map_dict) then
    return false
  end
  local desc = type(map_dict.desc) == "string" and map_dict.desc:lower() or ""
  if vim.startswith(desc, "qaero") then
    return true
  end
  local norm = normalize_ex_rhs(map_dict.rhs)
  if norm and vim.startswith(norm, "qaero") then
    return true
  end
  return false
end

local function format_display_lhs(lhs)
  if type(lhs) ~= "string" then
    return lhs
  end
  local leader = vim.g.mapleader
  if leader == nil then
    leader = "\\"
  end
  if type(leader) == "string" and leader ~= "" then
    if leader == " " and vim.startswith(lhs, "<Space>") then
      return "<leader>" .. lhs:sub(8)
    elseif vim.startswith(lhs, leader) then
      return "<leader>" .. lhs:sub(#leader + 1)
    end
  end
  return lhs
end

---Resolve the effective normal-mode keymap for a logical Qaero keymap name (or Ex command).
---Respects disabled mappings (`false`/`""`), user-customized `ui.keymaps`, and user-defined global keymaps.
---@param name string
---@param cmd_override string|nil
---@param buf_keymaps table|nil live normal-mode mappings for the current buffer
---@return string|nil
function M.get_effective_keymap(name, cmd_override, buf_keymaps)
  local spec = M.KEYMAP_SPECS[name]
  local want_cmd = cmd_override and cmd_override:lower() or (spec and spec.cmd)
  if buf_keymaps and want_cmd then
    for _, km in pairs(buf_keymaps) do
      if normalize_ex_rhs(km.rhs) == want_cmd then
        return format_display_lhs(km.lhs)
      end
    end
  end

  local eff = M._effective_keymaps[name]
  if eff == false then
    return nil
  end
  if type(eff) == "string" and eff ~= "" then
    local existing = vim.fn.maparg(eff, "n", false, true)
    if type(existing) == "table" and not vim.tbl_isempty(existing) then
      return eff
    end
  end

  if not want_cmd then
    return nil
  end

  for _, km in ipairs(vim.api.nvim_get_keymap("n")) do
    if normalize_ex_rhs(km.rhs) == want_cmd then
      return format_display_lhs(km.lhs)
    end
  end
  return nil
end

---Apply optional opt-in global keymaps only when explicitly enabled.
---Preserves user-defined mappings on default keys and honors disabled (`false`/`""`) entries.
function M.setup_keymaps()
  M._effective_keymaps = {}
  local km = M.options.ui and M.options.ui.keymaps
  if not km then
    return
  end

  local custom = type(km) == "table" and km or {}
  for name, spec in pairs(M.KEYMAP_SPECS) do
    local custom_val = custom[name]
    if custom_val == false or custom_val == "" then
      M._effective_keymaps[name] = false
    else
      local is_explicit = type(custom_val) == "string" and custom_val ~= ""
      local lhs = is_explicit and custom_val or spec.lhs

      local existing_n = vim.fn.maparg(lhs, "n", false, true)
      local can_bind_n = is_explicit
        or vim.tbl_isempty(existing_n)
        or M._installed_keymaps["n:" .. lhs]
        or is_qaero_mapping(existing_n)

      if can_bind_n then
        vim.keymap.set("n", lhs, spec.rhs, { silent = true, desc = spec.desc })
        M._installed_keymaps["n:" .. lhs] = true
        M._effective_keymaps[name] = lhs
      end

      if spec.v_rhs then
        local existing_v = vim.fn.maparg(lhs, "v", false, true)
        local can_bind_v = is_explicit
          or vim.tbl_isempty(existing_v)
          or M._installed_keymaps["v:" .. lhs]
          or is_qaero_mapping(existing_v)
        if can_bind_v then
          vim.keymap.set("v", lhs, spec.v_rhs, { silent = true, desc = spec.desc })
          M._installed_keymaps["v:" .. lhs] = true
        end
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
