-- Nerd Font and pure-ASCII icon registry for qaero.nvim.
-- Supports `ui.icons = true | false | "nerd" | "ascii"`.
-- Every meaningful icon has an explicit, pure-ASCII fallback so Qaero works without Nerd Fonts.

local config = require("qaero.config")

local M = {}

local NERD = {
  -- Panes & Tabs
  catalog = "󰆼",
  history = "󰋚",
  saved = "󰓎",
  data = "󰓫",
  explain = "󰙅",
  messages = "󰍡",
  runs = "󱎫",
  drawer = "󰠵",
  inspector = "󰠵",
  query = "󰈔",
  file = "󰈙",
  search = "󰍉",
  plus = "+",
  star = "★",
  unstar = "☆",
  pin = "󰐃",
  compare = "󰕮",
  layout = "󰕰",
  dashboard = "󰕮",
  actions = "󰌌",
  run = "󰐊",
  format = "󰷈",
  settings = "󰒓",
  help = "?",
  refresh = "󰑐",
  copy = "󰆏",
  export = "󰈇",
  filter = "󰈲",
  freeze = "󰐃",
  hidden = "󰈉",

  -- Tree arrows & separators
  chevron_down = "▾",
  chevron_right = "▸",
  sort_asc = "▲",
  sort_desc = "▼",
  modified = "●",
  ellipsis = "…",
  sep = "│",
  arrow_right = "→",

  -- Status
  connected = "●",
  disconnected = "○",
  uncertain = "⚠",
  ok = "✓",
  err = "✖",
  warn = "⚠",
  info = "ℹ",
  canceled = "⊘",
  clock = "󱎫",
  lock = "󰌾",
  spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },

  -- Tree objects
  connection = "󰆼",
  database = "󰆼",
  schema = "󰠵",
  folder = "󰉋",
  table = "󰓫",
  view = "󰈈",
  materialized_view = "󰈈",
  ["function"] = "󰊕",
  procedure = "󰊕",
  sequence = "󰎠",
  type = "󰜁",
  column = "󰠵",
  pk = "󰌆",
  fk = "󰌹",
  index = "󱐋",
  trigger = "󱐋",
  constraint = "󰌾",

  -- Inspector modes
  record = "󰠵",
  json = "󰘦",
  sql = "󰆼",

  -- Column data kinds
  kind = {
    integer = "󰎠",
    float = ".00",
    decimal = ".00",
    string = "󰬴",
    boolean = "󰨙",
    timestamp = "󰃭",
    date = "󰃭",
    time = "󰥔",
    json = "󰘦",
    uuid = "󰌆",
    binary = "󰆦",
    array = "󰅪",
    null = "∅",
    other = "•",
  },
}

-- Pure 7-bit ASCII fallbacks for terminals without Nerd Fonts or Unicode glyphs.
local ASCII = {
  catalog = "DB",
  history = "Hist",
  saved = "*",
  data = "Data",
  explain = "Plan",
  messages = "Msg",
  runs = "Runs",
  drawer = "Row",
  inspector = "Row",
  query = "SQL",
  file = "File",
  search = "/",
  plus = "+",
  star = "*",
  unstar = "-",
  pin = "PIN",
  compare = "CMP",
  layout = "LAY",
  dashboard = "HOME",
  actions = ":",
  run = ">",
  format = "FMT",
  settings = "CFG",
  help = "?",
  refresh = "R",
  copy = "CP",
  export = "EXP",
  filter = "FLT",
  freeze = "FRZ",
  hidden = "HID",

  chevron_down = "v",
  chevron_right = ">",
  sort_asc = "^",
  sort_desc = "v",
  modified = "*",
  ellipsis = "...",
  sep = "|",
  arrow_right = "->",

  connected = "*",
  disconnected = "o",
  uncertain = "!",
  ok = "OK",
  err = "x",
  warn = "!",
  info = "i",
  canceled = "-",
  clock = "@",
  lock = "RO",
  spinner = { "|", "/", "-", "\\" },

  connection = "DB",
  database = "db",
  schema = "sch",
  folder = "+",
  table = "tbl",
  view = "vw",
  materialized_view = "mvw",
  ["function"] = "fn",
  procedure = "pr",
  sequence = "seq",
  type = "typ",
  column = "col",
  pk = "PK",
  fk = "FK",
  index = "idx",
  trigger = "trg",
  constraint = "con",

  record = "REC",
  json = "JSON",
  sql = "SQL",

  kind = {
    integer = "#",
    float = ".00",
    decimal = ".00",
    string = "Aa",
    boolean = "?",
    timestamp = "@",
    date = "@",
    time = "@",
    json = "{}",
    uuid = "id",
    binary = "0x",
    array = "[]",
    null = "NULL",
    other = ".",
  },
}

---Return true when ASCII fallback icons are active.
---@return boolean
function M.is_ascii()
  local mode = config.options.ui and config.options.ui.icons
  return mode == false or mode == "ascii" or mode == "none"
end

local function active_set()
  if M.is_ascii() then
    return ASCII
  end
  return NERD
end

---Retrieve a named UI icon (respecting `ui.icons = true | false | "nerd" | "ascii"`).
---@param name string
---@return string
function M.get(name)
  local val = active_set()[name]
  if type(val) == "string" then
    return val
  end
  return ""
end

---Retrieve a compact type glyph for a cell/column Kind.
---@param kind string|nil
---@return string
function M.for_kind(kind)
  local kinds = active_set().kind
  return kinds[kind or "other"] or kinds.other
end

local action_icons = {
  ["query.execute_statement"] = { "run", "QaeroStatusSuccess" },
  ["query.execute_buffer"] = { "run", "QaeroStatusSuccess" },
  ["query.explain"] = { "explain", "QaeroAccent" },
  ["query.explain_analyze"] = { "explain", "QaeroAccent" },
  ["query.format"] = { "format", "QaeroStructural" },
  ["query.cancel"] = { "canceled", "QaeroStatusWarning" },
  ["connection.add"] = { "plus", "QaeroAccent" },
  ["connection.delete"] = { "err", "QaeroStatusError" },
  ["connection.manager"] = { "settings", "QaeroStructural" },
  ["explorer.search"] = { "search", "QaeroAccent" },
  ["explorer.refresh"] = { "refresh", "QaeroAccent" },
  ["results.filter"] = { "filter", "QaeroAccent" },
  ["results.export"] = { "export", "QaeroAccent" },
  ["results.pin"] = { "pin", "QaeroStructural" },
  ["results.copy_menu"] = { "copy", "QaeroAccent" },
  ["tab.new"] = { "plus", "QaeroAccent" },
  ["app.history"] = { "history", "QaeroAccent" },
  ["app.help"] = { "help", "QaeroAccent" },
}

local category_icons = {
  Query = "query", Tabs = "file", Connections = "connection", Explorer = "catalog",
  Results = "data", Workspace = "layout", Inspector = "inspector", History = "history", Help = "help",
}

function M.for_action(action)
  local spec = action_icons[action.id]
  local name = action.icon or (spec and spec[1]) or category_icons[action.category]
  return name and M.get(name) or "", spec and spec[2] or "QaeroAccent"
end

---Return spinner frame list.
---@return string[]
function M.spinner_frames()
  return active_set().spinner
end

---Return all icon keys defined in NERD and ASCII sets (used by tests to verify 100% fallback parity).
---@return table, table
function M._sets()
  return NERD, ASCII
end

return M
