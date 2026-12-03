-- Nerd Font and ASCII icon registry for qaero.nvim.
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
  query = "󰈔",
  search = "󰍉",
  plus = "+",
  star = "★",
  unstar = "☆",

  -- Status
  connected = "●",
  disconnected = "○",
  uncertain = "⚠",
  ok = "✓",
  err = "✖",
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
  index = "󱐋",
  trigger = "󱐋",
  constraint = "󰌾",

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

local ASCII = {
  catalog = "DB",
  history = "Hist",
  saved = "*",
  data = "Data",
  explain = "Plan",
  messages = "Msg",
  runs = "Runs",
  drawer = "Row",
  query = "SQL",
  search = "/",
  plus = "+",
  star = "*",
  unstar = "-",

  connected = "●",
  disconnected = "○",
  uncertain = "!",
  ok = "✓",
  err = "x",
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
  index = "idx",
  trigger = "trg",
  constraint = "con",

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

local function set()
  local mode = config.options.ui and config.options.ui.icons
  if mode == "ascii" then
    return ASCII
  end
  return NERD
end

---Retrieve a named UI icon (automatically respecting ui.icons = "nerd" | "ascii").
---@param name string
---@return string
function M.get(name)
  return set()[name] or ""
end

---Retrieve a compact type glyph for a cell/column Kind.
---@param kind string|nil
---@return string
function M.for_kind(kind)
  local kinds = set().kind
  return kinds[kind or "other"] or kinds.other
end

---Return spinner frame list.
---@return string[]
function M.spinner_frames()
  return set().spinner
end

return M
