-- Colorscheme-aware semantic highlight system for qaero.nvim.
-- Adapts automatically to dark/light colorschemes and transparent backgrounds,
-- preserves user overrides (`default = true`), and re-syncs on `ColorScheme`.

local M = {}

local augroup = nil

-- Canonical semantic links to native Neovim highlight groups.
local SEMANTIC_LINKS = {
  -- Surfaces & Chrome
  QaeroNormal = "NormalFloat",
  QaeroNormalFloat = "NormalFloat",
  QaeroBorder = "FloatBorder",
  QaeroTitle = "Title",
  QaeroTitleInactive = "Comment",
  QaeroSeparator = "WinSeparator",
  QaeroBackdrop = "Normal",
  QaeroHeader = "Title",
  QaeroSection = "Comment",
  QaeroHint = "Comment",
  QaeroMuted = "Comment",
  QaeroKeycap = "Special",
  QaeroButton = "Function",
  QaeroAccent = "DiagnosticInfo",
  QaeroStructural = "Type",
  QaeroPaneDivider = "WinSeparator",
  QaeroStudioFrame = "QaeroBorder",
  QaeroPickerSelected = "CursorLine",
  QaeroBreadcrumb = "Directory",

  -- Tabs
  QaeroTabActive = "TabLineSel",
  QaeroTabInactive = "Comment",
  QaeroTabModified = "DiagnosticWarn",
  QaeroTabRunning = "DiagnosticInfo",

  -- Workspace Header & StatusBar
  QaeroStatusBar = "StatusLine",
  QaeroStatusSuccess = "DiagnosticOk",
  QaeroStatusWarning = "DiagnosticWarn",
  QaeroStatusError = "DiagnosticError",
  QaeroStatusInfo = "DiagnosticInfo",
  QaeroStatusRunning = "DiagnosticInfo",

  -- Connections & Safety Indicators
  QaeroConnectionActive = "DiagnosticOk",
  QaeroConnectionDisconnected = "Comment",
  QaeroConnectionUncertain = "DiagnosticWarn",
  QaeroConnectionProduction = "DiagnosticError",
  QaeroConnectionReadOnly = "DiagnosticWarn",
  QaeroConnected = "DiagnosticOk",
  QaeroDisconnected = "Comment",
  QaeroUncertain = "DiagnosticWarn",
  QaeroEnvDev = "DiagnosticOk",
  QaeroEnvStaging = "DiagnosticWarn",
  QaeroEnvProd = "DiagnosticError",
  QaeroReadOnly = "WarningMsg",

  -- Data Grid Structure
  QaeroGridHeader = "Normal",
  QaeroGridHeaderSorted = "DiagnosticInfo",
  QaeroGridRow = "Normal",
  QaeroGridCursorRow = "CursorLine",
  QaeroGridCursorColumn = "CursorColumn",
  QaeroGridSelection = "Visual",
  QaeroGridFrozenSep = "DiagnosticInfo",
  QaeroColumnHeader = "Identifier",
  QaeroColumnType = "Type",
  QaeroGridPrimaryKey = "DiagnosticWarn",
  QaeroGridFiltered = "DiagnosticInfo",
  QaeroRowNum = "LineNr",

  -- Semantic Data Values
  QaeroValueNumber = "Number",
  QaeroValueString = "Normal",
  QaeroValueBoolean = "DiagnosticOk",
  QaeroValueBooleanFalse = "Comment",
  QaeroValueDate = "Special",
  QaeroValueNull = "Comment",
  QaeroValueEmptyString = "NonText",
  QaeroValueJSON = "Type",
  QaeroValueBinary = "Constant",
  QaeroValueForeignKey = "DiagnosticInfo",
  QaeroValueTruncated = "WarningMsg",

  -- Legacy value aliases (kept for full backward compatibility)
  QaeroNull = "QaeroValueNull",
  QaeroNumber = "QaeroValueNumber",
  QaeroBoolean = "QaeroValueBoolean",
  QaeroString = "QaeroValueString",
  QaeroTruncated = "QaeroValueTruncated",

  -- Explorer Tree
  QaeroTreeNode = "Normal",
  QaeroTreeSelected = "CursorLine",
  QaeroTreeSchema = "QaeroStructural",
  QaeroTreeFolder = "Comment",
  QaeroTreeTable = "Normal",
  QaeroTreeView = "Normal",
  QaeroTreeColumn = "Normal",
  QaeroTreePrimaryKey = "DiagnosticWarn",
  QaeroTreeForeignKey = "DiagnosticInfo",
  QaeroTreeNullable = "Comment",
  QaeroTreeMeta = "Comment",
  QaeroTreeCount = "Number",

  -- Editor Gutter, Messages & States
  QaeroGutter = "DiagnosticInfo",
  QaeroNotice = "DiagnosticInfo",
  QaeroWarn = "DiagnosticWarn",
  QaeroError = "DiagnosticError",
  QaeroEmptyTitle = "Title",
  QaeroEmptyHint = "Comment",
  QaeroProgress = "DiagnosticInfo",
}

---Safely resolve a highlight group's concrete attributes (following links).
---@param name string
---@return table
local function resolve_hl(name)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  if ok and type(hl) == "table" then
    return hl
  end
  return {}
end

---Blend two 24-bit RGB colors (`0xRRGGBB`) by factor `alpha` (0..1 towards `target`).
---@param base integer
---@param target integer
---@param alpha number
---@return integer
local function blend_rgb(base, target, alpha)
  local br = math.floor(base / 65536) % 256
  local bg = math.floor(base / 256) % 256
  local bb = base % 256
  local tr = math.floor(target / 65536) % 256
  local tg = math.floor(target / 256) % 256
  local tb = target % 256
  local r = math.floor(br + (tr - br) * alpha + 0.5)
  local g = math.floor(bg + (tg - bg) * alpha + 0.5)
  local b = math.floor(bb + (tb - bb) * alpha + 0.5)
  r = math.max(0, math.min(255, r))
  g = math.max(0, math.min(255, g))
  b = math.max(0, math.min(255, b))
  return r * 65536 + g * 256 + b
end

local function rgb_luma(c)
  local r = math.floor(c / 65536) % 256
  local g = math.floor(c / 256) % 256
  local b = c % 256
  return 0.299 * r + 0.587 * g + 0.114 * b
end

---Apply all semantic highlight groups cleanly while preserving user overrides (`default = true`).
---Handles dark themes, light themes, and transparent backgrounds without hardcoding a palette.
function M.apply()
  local is_light = vim.o.background == "light"
  local normal = resolve_hl("Normal")
  local float_norm = resolve_hl("NormalFloat")
  local cursorline = resolve_hl("CursorLine")
  local visual = resolve_hl("Visual")
  local diag_info = resolve_hl("DiagnosticInfo")
  local diag_err = resolve_hl("DiagnosticError")
  local diag_warn = resolve_hl("DiagnosticWarn")
  local diag_ok = resolve_hl("DiagnosticOk")
  local comment = resolve_hl("Comment")
  local border = resolve_hl("FloatBorder")
  local title = resolve_hl("Title")
  local directory = resolve_hl("Directory")

  local base_bg = float_norm.bg or normal.bg -- nil when terminal background is transparent

  -- Focused border: distinct high-contrast accent foreground, respecting transparent bg & light themes
  local focus_fg = diag_info.fg
  if is_light and focus_fg and rgb_luma(focus_fg) > 175 then
    focus_fg = (directory.fg and rgb_luma(directory.fg) < 160 and directory.fg)
      or (title.fg and rgb_luma(title.fg) < 160 and title.fg)
      or focus_fg
  end
  if focus_fg then
    vim.api.nvim_set_hl(0, "QaeroBorderFocused", {
      default = true,
      fg = focus_fg,
      bg = border.bg,
      bold = true,
    })
  else
    vim.api.nvim_set_hl(0, "QaeroBorderFocused", { default = true, link = "DiagnosticInfo" })
  end

  local function surface(group, fg, bg, attrs)
    vim.api.nvim_set_hl(0, group, vim.tbl_extend("force", {
      default = true, fg = fg, bg = bg,
    }, attrs or {}))
  end
  if base_bg and normal.fg then
    local selected = blend_rgb(base_bg, focus_fg or normal.fg, 0.22)
    local cursor_row = blend_rgb(base_bg, focus_fg or normal.fg, 0.12)
    surface("QaeroPaneDivider", blend_rgb(base_bg, normal.fg, 0.24), base_bg)
    surface("QaeroStudioFrame", blend_rgb(base_bg, normal.fg, 0.42), base_bg)
    surface("QaeroPickerSelected", nil, selected)
    surface("QaeroTreeSelected", nil, selected)
    surface("QaeroGridCursorRow", nil, cursor_row)
    surface("QaeroGridHeader", normal.fg, blend_rgb(base_bg, normal.fg, 0.09), { bold = true })
    surface("QaeroTabActive", normal.fg, selected, { bold = true, underline = true, sp = focus_fg })
  else
    surface("QaeroTabActive", focus_fg or normal.fg, nil, { bold = true, underline = true, sp = focus_fg })
  end

  -- Active title: bold & crisp
  if title.fg then
    vim.api.nvim_set_hl(0, "QaeroTitle", {
      default = true,
      fg = title.fg,
      bg = border.bg,
      bold = true,
    })
  end

  -- Alternating grid row: very gentle tint derived from Normal/CursorLine bg; no-op if transparent
  if base_bg and cursorline.bg and base_bg ~= cursorline.bg then
    local alt_bg = blend_rgb(base_bg, cursorline.bg, is_light and 0.45 or 0.42)
    vim.api.nvim_set_hl(0, "QaeroGridAlternateRow", { default = true, bg = alt_bg })
  elseif base_bg then
    local alt_target = is_light and 0x000000 or 0xFFFFFF
    local alt_bg = blend_rgb(base_bg, alt_target, is_light and 0.04 or 0.035)
    vim.api.nvim_set_hl(0, "QaeroGridAlternateRow", { default = true, bg = alt_bg })
  else
    -- Transparent terminal background: keep QaeroGridAlternateRow transparent (no opaque block!)
    vim.api.nvim_set_hl(0, "QaeroGridAlternateRow", { default = true })
  end

  -- Active cursor cell: clearly distinguishable from cursor row across dark/light/transparent themes
  if visual.bg then
    vim.api.nvim_set_hl(0, "QaeroGridCursorCell", {
      default = true,
      bg = visual.bg,
      fg = visual.fg,
      bold = true,
    })
  else
    vim.api.nvim_set_hl(0, "QaeroGridCursorCell", {
      default = true,
      reverse = true,
      bold = true,
    })
  end

  -- NULL values: italic + muted so NULL is unmistakably distinct from empty string / "NULL" string
  if comment.fg then
    vim.api.nvim_set_hl(0, "QaeroValueNull", {
      default = true,
      fg = comment.fg,
      italic = true,
    })
  end

  -- Empty string placeholder: subtle dim styling
  if comment.fg then
    vim.api.nvim_set_hl(0, "QaeroValueEmptyString", {
      default = true,
      fg = comment.fg,
    })
  end

  -- Production & Read-Only badges: bold & unmistakable even alongside text badges [PROD] / [RO]
  if diag_err.fg then
    vim.api.nvim_set_hl(0, "QaeroConnectionProduction", {
      default = true,
      fg = diag_err.fg,
      bold = true,
    })
    vim.api.nvim_set_hl(0, "QaeroEnvProd", {
      default = true,
      fg = diag_err.fg,
      bold = true,
    })
  end
  if diag_warn.fg then
    vim.api.nvim_set_hl(0, "QaeroConnectionReadOnly", {
      default = true,
      fg = diag_warn.fg,
      bold = true,
    })
    vim.api.nvim_set_hl(0, "QaeroReadOnly", {
      default = true,
      fg = diag_warn.fg,
      bold = true,
    })
  end
  if diag_ok.fg then
    vim.api.nvim_set_hl(0, "QaeroConnectionActive", {
      default = true,
      fg = diag_ok.fg,
      bold = true,
    })
  end
  for group, target in pairs(SEMANTIC_LINKS) do
    vim.api.nvim_set_hl(0, group, { default = true, link = target })
  end
end

---Register `ColorScheme` autocmd so highlights automatically re-adapt on theme switches.
function M.setup()
  M.apply()
  if augroup then
    pcall(vim.api.nvim_del_augroup_by_id, augroup)
  end
  augroup = vim.api.nvim_create_augroup("QaeroThemeSync", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = augroup,
    callback = function()
      M.apply()
    end,
  })
end

---Build a standardized `winhighlight` string for focused vs inactive Qaero windows.
---@param focused boolean
---@param opts table|nil { normal?: string, cursorline?: string }
---@return string
function M.winhighlight(focused, opts)
  opts = opts or {}
  local norm = opts.normal or "QaeroNormal"
  local border = opts.quiet and "QaeroPaneDivider" or (focused and "QaeroBorderFocused" or "QaeroBorder")
  local title = focused and "QaeroTitle" or "QaeroTitleInactive"
  local parts = {
    "Normal:" .. norm,
    "NormalFloat:" .. norm,
    "FloatBorder:" .. border,
    "FloatTitle:" .. title,
    "FloatFooter:QaeroHint",
  }
  if opts.cursorline then
    parts[#parts + 1] = "CursorLine:" .. opts.cursorline
  end
  return table.concat(parts, ",")
end

---Resolve the configured border style (supports `ui.border` with fallback to legacy `ui.float_border`).
---@return string|table
function M.border_style()
  local config = require("qaero.config")
  local ui = config.options.ui or {}
  return ui.border or ui.float_border or "rounded"
end

---Return list of all semantic highlight group names managed by qaero.nvim.
---@return string[]
function M.group_names()
  local names = {}
  local seen = {}
  for k, _ in pairs(SEMANTIC_LINKS) do
    names[#names + 1] = k
    seen[k] = true
  end
  for _, extra in ipairs({ "QaeroBorderFocused", "QaeroGridAlternateRow", "QaeroGridCursorCell" }) do
    if not seen[extra] then
      names[#names + 1] = extra
    end
  end
  table.sort(names)
  return names
end

return M
