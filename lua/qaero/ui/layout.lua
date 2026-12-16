-- Adaptive Multi-Layout & Dual-Presentation SQL Studio Layout Engine.
-- Supports:
--   Layouts:       "studio" | "editor" | "data" | "side_by_side" | "compare"
--   Presentations: "floating" (centered / maximized + backdrop) | "docked" (dedicated tabpage splits)
--   Persistent chrome: 1-line Workspace Header + 1-line Workspace StatusBar (responsive to height)
--   Focus indicators: QaeroBorderFocused vs QaeroBorder automatically synced on WinEnter
--   Graceful recovery: safe WinClosed handling, VimResized reflow, horizontal sticky-header scroll sync

local config = require("qaero.config")
local core_state = require("qaero.core.state")
local icons = require("qaero.ui.icons")
local theme = require("qaero.ui.theme")
local ui_comp = require("qaero.ui.components")

local M = {}

local HEADER_BORDER = { "╭", "─", "╮", "│", "", "", "", "│" }
local BODY_STICKY_BORDER = { "", "", "", "│", "╯", "─", "╰", "│" }
local ASCII_FRAME = { "+", "-", "+", "|", "+", "-", "+", "|" }

local ns_header = vim.api.nvim_create_namespace("qaero_ws_header")
local ns_status = vim.api.nvim_create_namespace("qaero_ws_statusbar")

-- Presentation-only handles (logical workspace state lives in `qaero.core.state`).
local ui = {
  open = false,
  sticky_header = true,
  prev_win = nil,
  prev_tabpage = nil,
  docked_tabpage = nil,

  wins = {
    backdrop = nil,
    header = nil,
    statusbar = nil,
    sidebar = nil,
    editor = nil,
    results_header = nil,
    results_body = nil,
    drawer = nil,
    compare_a = nil,
    compare_b = nil,
  },
  bufs = {
    backdrop = nil,
    header = nil,
    statusbar = nil,
    sidebar = nil,
    editor = nil,
    results_header = nil,
    results_body = nil,
    drawer = nil,
    compare_a = nil,
    compare_b = nil,
  },
  chrome = {
    sidebar = { title = " Explorer ", footer = "" },
    editor = { title = " SQL ", footer = "" },
    results = { title = " Results ", footer = "" },
    drawer = { title = " Inspector ", footer = "" },
    compare_a = { title = " Result A ", footer = "" },
    compare_b = { title = " Result B ", footer = "" },
  },

  augroup = nil,
  closing = false,
  on_relayout = {},
}

local ALL_WIN_KEYS = {
  "drawer",
  "compare_b",
  "compare_a",
  "results_header",
  "results_body",
  "editor",
  "sidebar",
  "statusbar",
  "header",
  "frame",
  "backdrop",
}

local FOCUSABLE_PANES = { "sidebar", "editor", "results_body", "drawer", "compare_a", "compare_b" }

---Compute exact floating window geometries for any terminal size and layout configuration.
---Pure function so unit tests can verify layout invariants cleanly across 80x24..200x60!
---@param screen_cols integer
---@param screen_lines integer
---@param opts table|nil
---@return table
function M.compute_geometry(screen_cols, screen_lines, opts)
  opts = opts or {}
  local cols = math.max(60, screen_cols or vim.o.columns)
  local available_lines = (screen_lines or vim.o.lines) - 2
  local lines = math.max(18, available_lines)

  local is_max = opts.mode == "maximized"
  local ow, oh, ox, oy
  if is_max then
    ow = cols
    oh = lines
    ox = 0
    oy = 0
  else
    local wr = opts.width_ratio or 0.90
    local hr = opts.height_ratio or 0.88
    ow = math.max(60, math.min(cols - 2, math.floor(cols * wr)))
    oh = math.max(16, math.min(lines - 1, math.floor(lines * hr)))
    ox = math.max(0, math.floor((cols - ow) / 2))
    oy = math.max(0, math.floor((lines - oh) / 2))
  end

  local geom = {
    outer = { row = oy, col = ox, width = ow, height = oh },
  }

  local layout_name = opts.layout or "studio"
  local zoomed = opts.zoomed_pane
  local sticky = opts.sticky_header ~= false
  local border = opts.border or "rounded"

  -- Workspace Header & StatusBar appear cleanly when outer height has room (>= 22 rows)
  -- and are opt-out via opts.show_header == false / opts.show_statusbar == false.
  local show_header = opts.show_header == true and oh >= 22
  local show_statusbar = opts.show_statusbar == true and oh >= 22

  local inner_y = oy
  local inner_h = oh
  if show_header then
    geom.header = {
      row = oy,
      col = ox,
      width = ow,
      height = 1,
      border = "none",
    }
    inner_y = oy + 1
    inner_h = inner_h - 1
  end
  if show_statusbar then
    geom.statusbar = {
      row = oy + oh - 1,
      col = ox,
      width = ow,
      height = 1,
      border = "none",
    }
    inner_h = inner_h - 1
  end

  local function place_results(rx, ry, rw, rh)
    local drawer_vis = opts.drawer_visible == true and rw >= 56
    local res_w = rw
    if drawer_vis then
      local dr_w = math.max(24, math.min(math.floor(rw * (opts.drawer_ratio or 0.34)), rw - 30))
      res_w = rw - dr_w - 1
      geom.drawer = {
        row = ry,
        col = rx + res_w + 1,
        width = math.max(10, dr_w - 2),
        height = math.max(3, rh - 2),
        border = border,
      }
    end

    if sticky and rh >= 7 then
      geom.results_header = {
        row = ry,
        col = rx,
        width = math.max(10, res_w - 2),
        height = 2,
        border = HEADER_BORDER,
      }
      geom.results_body = {
        row = ry + 3,
        col = rx,
        width = math.max(10, res_w - 2),
        height = math.max(2, rh - 4),
        border = BODY_STICKY_BORDER,
        sticky = true,
      }
    else
      geom.results_body = {
        row = ry,
        col = rx,
        width = math.max(10, res_w - 2),
        height = math.max(3, rh - 2),
        border = border,
        sticky = false,
      }
    end
  end

  -- Pane zoom overrides multi-pane layout cleanly
  if zoomed == "sidebar" then
    geom.sidebar = {
      row = inner_y,
      col = ox,
      width = math.max(16, ow - 2),
      height = math.max(6, inner_h - 2),
      border = border,
    }
    return geom
  elseif zoomed == "editor" then
    geom.editor = {
      row = inner_y,
      col = ox,
      width = math.max(20, ow - 2),
      height = math.max(6, inner_h - 2),
      border = border,
    }
    return geom
  elseif zoomed == "results" then
    place_results(ox, inner_y, ow, inner_h)
    return geom
  elseif zoomed == "compare_a" then
    geom.compare_a = {
      row = inner_y,
      col = ox,
      width = math.max(20, ow - 2),
      height = math.max(6, inner_h - 2),
      border = border,
    }
    return geom
  elseif zoomed == "compare_b" then
    geom.compare_b = {
      row = inner_y,
      col = ox,
      width = math.max(20, ow - 2),
      height = math.max(6, inner_h - 2),
      border = border,
    }
    return geom
  end

  -- Layout: "editor" (Editor focus)
  if layout_name == "editor" then
    geom.editor = {
      row = inner_y,
      col = ox,
      width = math.max(20, ow - 2),
      height = math.max(6, inner_h - 2),
      border = border,
    }
    return geom
  end

  -- Layout: "data" (Compact query context + maximized Results)
  if layout_name == "data" then
    if inner_h >= 14 then
      local ed_outer_h = 4 -- 2 lines compact query context + border
      geom.editor = {
        row = inner_y,
        col = ox,
        width = math.max(20, ow - 2),
        height = ed_outer_h - 2,
        border = border,
      }
      place_results(ox, inner_y + ed_outer_h, ow, inner_h - ed_outer_h)
    else
      place_results(ox, inner_y, ow, inner_h)
    end
    return geom
  end

  -- Layout: "compare" (Side-by-side Pinned Result A & Result B)
  if layout_name == "compare" then
    local top_y = inner_y
    local cmp_h = inner_h
    if inner_h >= 16 then
      local ed_h = 4
      geom.editor = {
        row = inner_y,
        col = ox,
        width = math.max(20, ow - 2),
        height = ed_h - 2,
        border = border,
      }
      top_y = inner_y + ed_h
      cmp_h = inner_h - ed_h
    end
    if ow >= 76 then
      local left_w = math.floor((ow - 1) / 2)
      local right_w = ow - left_w - 1
      geom.compare_a = {
        row = top_y,
        col = ox,
        width = math.max(12, left_w - 2),
        height = math.max(4, cmp_h - 2),
        border = border,
      }
      geom.compare_b = {
        row = top_y,
        col = ox + left_w + 1,
        width = math.max(12, right_w - 2),
        height = math.max(4, cmp_h - 2),
        border = border,
      }
    else
      local top_h = math.floor(cmp_h / 2)
      local bot_h = cmp_h - top_h
      geom.compare_a = {
        row = top_y,
        col = ox,
        width = math.max(16, ow - 2),
        height = math.max(3, top_h - 2),
        border = border,
      }
      geom.compare_b = {
        row = top_y + top_h,
        col = ox,
        width = math.max(16, ow - 2),
        height = math.max(3, bot_h - 2),
        border = border,
      }
    end
    return geom
  end

  -- Layout: "side_by_side" (SQL Editor left | Results right; degrades cleanly on narrow terminals)
  if layout_name == "side_by_side" and ow >= 88 then
    local work_x = ox
    local work_w = ow
    if opts.sidebar_visible == true and ow >= 136 then
      local sb_w = math.max(24, math.min(opts.sidebar_width or 36, math.floor(ow * 0.28)))
      geom.sidebar = {
        row = inner_y,
        col = ox,
        width = sb_w - 2,
        height = math.max(6, inner_h - 2),
        border = border,
      }
      work_x = ox + sb_w + 1
      work_w = ow - sb_w - 1
    end
    local ed_w = math.max(28, math.floor(work_w * 0.44))
    local res_w = work_w - ed_w - 1
    geom.editor = {
      row = inner_y,
      col = work_x,
      width = math.max(16, ed_w - 2),
      height = math.max(6, inner_h - 2),
      border = border,
    }
    place_results(work_x + ed_w + 1, inner_y, res_w, inner_h)
    return geom
  end

  -- Default Layout: "studio" (Explorer | Editor / Results)
  local show_sidebar = opts.sidebar_visible ~= false and ow >= 72
  local right_x = ox
  local right_w = ow
  if show_sidebar then
    local sb_w = math.max(24, math.min(opts.sidebar_width or 40, math.floor(ow * 0.48)))
    geom.sidebar = {
      row = oy,
      col = ox,
      width = sb_w - 2,
      height = math.max(6, inner_h - 2),
      border = border,
    }
    geom.sidebar.row = inner_y
    right_x = ox + sb_w + 1
    right_w = ow - sb_w - 1
  end

  local ed_ratio = opts.editor_ratio or 0.46
  local ed_outer_h = math.max(5, math.min(inner_h - 6, math.floor(inner_h * ed_ratio)))
  local res_outer_h = inner_h - ed_outer_h

  geom.editor = {
    row = inner_y,
    col = right_x,
    width = math.max(16, right_w - 2),
    height = math.max(3, ed_outer_h - 2),
    border = border,
  }

  place_results(right_x, inner_y + ed_outer_h, right_w, res_outer_h)
  if layout_name == "studio" and border == "rounded" then
    -- The frame uses the surrounding margin so the panes keep their full size.
    if not is_max and ox > 0 and oy > 0 and ox + ow < cols and oy + oh < available_lines then
      geom.frame = {
        row = oy - 1,
        col = ox - 1,
        width = ow,
        height = oh,
        border = opts.ascii and ASCII_FRAME or border,
      }
    end
    local vertical = opts.ascii and "|" or "│"
    local horizontal = opts.ascii and "-" or "─"
    if geom.sidebar then
      geom.sidebar.border = { " ", " ", " ", vertical, " ", " ", " ", " " }
    end
    geom.editor.border = { " ", " ", " ", " ", " ", horizontal, " ", " " }
    if geom.results_header then
      geom.results_header.border = { " ", " ", " ", " ", "", "", "", " " }
      geom.results_body.border = { "", "", "", " ", " ", " ", " ", " " }
    else
      geom.results_body.border = { " ", " ", " ", " ", " ", " ", " ", " " }
    end
  end
  return geom
end

---Register a callback invoked after layout geometry updates.
---@param fn fun()
function M.on_relayout(fn)
  table.insert(ui.on_relayout, fn)
end

local function close_win_safe(name)
  local w = ui.wins[name]
  if w and vim.api.nvim_win_is_valid(w) then
    pcall(vim.api.nvim_win_close, w, true)
  end
  ui.wins[name] = nil
end

local function is_studio_win(win)
  if not win then
    return false
  end
  for _, w in pairs(ui.wins) do
    if w == win then
      return true
    end
  end
  return false
end

---Check whether the SQL Studio is currently visible.
---@return boolean
function M.is_open()
  return ui.open
end

---Return window handle for a named studio pane.
---@param pane string
---@return integer|nil
function M.get_win(pane)
  local w = ui.wins[pane]
  if w and vim.api.nvim_win_is_valid(w) then
    return w
  end
  return nil
end

---Return current combined layout state snapshot.
---@return table
function M.get_state()
  local st = core_state.get()
  return {
    open = ui.open,
    layout = st.layout,
    presentation = st.presentation,
    mode = st.float_mode,
    zoomed_pane = st.zoomed_pane,
    sidebar_visible = st.sidebar_visible,
    drawer_visible = st.drawer_visible,
    sticky_header = ui.sticky_header,
    active_pane = st.active_pane,
  }
end

---Attach a buffer to a studio pane (replaces buffer live if studio is open).
---@param pane string
---@param buf integer
function M.set_buf(pane, buf)
  ui.bufs[pane] = buf
  local w = M.get_win(pane)
  if w and buf and vim.api.nvim_buf_is_valid(buf) then
    if vim.api.nvim_win_get_buf(w) ~= buf then
      pcall(vim.api.nvim_win_set_buf, w, buf)
    end
  end
end

local function flatten_title_text(title)
  if type(title) == "string" then
    return title
  end
  if type(title) == "table" then
    local parts = {}
    for _, chunk in ipairs(title) do
      if type(chunk) == "table" and chunk[1] then
        parts[#parts + 1] = tostring(chunk[1])
      elseif type(chunk) == "string" then
        parts[#parts + 1] = chunk
      end
    end
    return table.concat(parts)
  end
  return ""
end

local function apply_docked_winbar(pane)
  local w = M.get_win(pane == "results" and "results_body" or pane)
  local entry = ui.chrome[pane]
  if not w or not entry then
    return
  end
  local txt = flatten_title_text(entry.title):gsub("%%", "%%%%")
  pcall(function()
    vim.wo[w].winbar = txt
  end)
end

---Update border title / footer for a studio pane.
---@param pane string
---@param title string|table|nil
---@param footer string|table|nil
function M.set_chrome(pane, title, footer)
  local entry = ui.chrome[pane]
  if not entry then
    return
  end
  if title ~= nil then
    entry.title = title
  end
  if footer ~= nil then
    entry.footer = footer
  end
  if not ui.open then
    return
  end
  if core_state.get().presentation == "docked" then
    apply_docked_winbar(pane)
    return
  end
  if pane == "results" then
    local hw = M.get_win("results_header")
    local bw = M.get_win("results_body")
    if hw then
      pcall(vim.api.nvim_win_set_config, hw, { title = entry.title, title_pos = "left" })
      if bw then
        pcall(vim.api.nvim_win_set_config, bw, { footer = entry.footer, footer_pos = "left" })
      end
    elseif bw then
      pcall(vim.api.nvim_win_set_config, bw, {
        title = entry.title,
        title_pos = "left",
        footer = entry.footer,
        footer_pos = "left",
      })
    end
  else
    local w = M.get_win(pane)
    if w then
      local fpos = (pane == "editor") and "left" or "center"
      pcall(vim.api.nvim_win_set_config, w, {
        title = entry.title,
        title_pos = "left",
        footer = entry.footer,
        footer_pos = fpos,
      })
    end
  end
end

---Enable or disable the sticky header on the Results pane.
---@param enabled boolean
function M.set_sticky_header(enabled)
  local ui_cfg = config.options.ui or {}
  local allowed = ((ui_cfg.studio or {}).sticky_header ~= false) and ((ui_cfg.results or {}).sticky_header ~= false)
  local want = enabled == true and allowed and core_state.get().presentation == "floating"
  if ui.sticky_header == want then
    return
  end
  ui.sticky_header = want
  if ui.open then
    M.relayout()
  end
end

---Show or hide the right-side Record Inspector Drawer.
---@param visible boolean
function M.set_drawer_visible(visible)
  local st = core_state.get()
  local want = visible == true
  if st.drawer_visible == want then
    return
  end
  st.drawer_visible = want
  if ui.open then
    M.relayout()
  end
end

local function ensure_buf(pane)
  local b = ui.bufs[pane]
  if b and vim.api.nvim_buf_is_valid(b) then
    return b
  end
  b = vim.api.nvim_create_buf(false, true)
  vim.bo[b].buftype = "nofile"
  vim.bo[b].bufhidden = "hide"
  vim.bo[b].swapfile = false
  ui.bufs[pane] = b
  return b
end

---Render the persistent 1-line Workspace Header (connection, driver, db, schema, state, RO/PROD, exec status).
function M.update_header()
  local hw = M.get_win("header")
  local hb = ui.bufs.header
  if not hw or not hb or not vim.api.nvim_buf_is_valid(hb) then
    return
  end

  local connections = require("qaero.connections")
  local tabs_mod = package.loaded["qaero.editor.tabs"]
  local cur_tab = tabs_mod and tabs_mod.current and tabs_mod.current() or nil
  local prof = (cur_tab and cur_tab.buf and vim.api.nvim_buf_is_valid(cur_tab.buf) and connections.get_buffer_profile(cur_tab.buf))
    or (cur_tab and cur_tab.profile)
    or connections.get_default_profile()
  local cfg = prof and connections.get_profile_config(prof) or nil
  local entry = prof and connections.get_active(prof) or nil
  local st = core_state.get()
  local win_w = math.max(30, vim.api.nvim_win_get_width(hw))

  local left_chunks = {}
  local function push_left(text, hl)
    left_chunks[#left_chunks + 1] = { text, hl }
  end

  push_left(" ", "QaeroStatusBar")
  if not prof then
    push_left(icons.get("disconnected") .. " No connection", "QaeroConnectionDisconnected")
  else
    local dot, dot_hl = icons.get("disconnected"), "QaeroConnectionDisconnected"
    local conn_word = "disconnected"
    if entry and entry.state == "connected" then
      dot, dot_hl = icons.get("connected"), "QaeroConnectionActive"
      conn_word = nil
    elseif entry and entry.state == "uncertain" then
      dot, dot_hl = icons.get("uncertain"), "QaeroConnectionUncertain"
      conn_word = "uncertain"
    end
    push_left(dot .. " ", dot_hl)
    push_left(prof, "QaeroTitle")

    local drv = (entry and entry.summary and entry.summary.driver)
      or (cfg and cfg.driver)
      or (cfg and cfg.path and cfg.path ~= "" and "sqlite")
      or nil
    if drv and drv ~= "" then
      local drv_lbl = (drv == "postgres" or drv == "postgresql") and "PostgreSQL" or (drv == "sqlite" and "SQLite" or (drv == "databricks" and "Databricks SQL" or drv))
      push_left(" / " .. drv_lbl, "QaeroHint")
    end

    local db_name = (entry and entry.summary and entry.summary.catalog)
      or (cfg and cfg.catalog and cfg.catalog ~= "" and cfg.catalog)
      or (entry and entry.summary and entry.summary.database and entry.summary.database ~= "") and entry.summary.database
      or (cfg and cfg.database and cfg.database ~= "" and cfg.database)
      or (cfg and cfg.path and cfg.path ~= "" and ((cfg.path == ":memory:") and ":memory:" or vim.fn.fnamemodify(cfg.path, ":t")))
      or nil
    if db_name then
      push_left(" / " .. db_name, "QaeroBreadcrumb")
    end

    local schema = (cur_tab and cur_tab.buf and vim.api.nvim_buf_is_valid(cur_tab.buf) and vim.b[cur_tab.buf].qaero_schema)
      or (cur_tab and cur_tab.schema)
      or (entry and entry.summary and entry.summary.schema)
      or (cfg and cfg.schema)
      or (drv == "sqlite" and "main" or nil)
    if schema and schema ~= "" then
      push_left(" / " .. schema, "QaeroTreeSchema")
    end

    if conn_word then
      push_left(" (" .. conn_word .. ")", dot_hl)
    end
  end

  -- Right-hand badges: surface only safety-critical / non-default context (no idle "Ready" or "[DEVELOPMENT]" noise)
  local right_chunks = {}
  local function push_right(text, hl)
    right_chunks[#right_chunks + 1] = { text, hl }
  end

  local env = (entry and entry.summary and entry.summary.environment) or (cfg and cfg.environment) or ""
  local ro = (entry and entry.summary and entry.summary.readonly) or (cfg and cfg.readonly == true) or false
  if env:lower() == "production" then
    push_right(" [PROD] ", "QaeroConnectionProduction")
  elseif env:lower() == "staging" then
    push_right(" STAGE ", "QaeroEnvStaging")
  elseif env:lower() == "development" then
    push_right(" DEV ", "QaeroEnvDev")
  end
  if ro then
    push_right(" [RO] ", "QaeroConnectionReadOnly")
  end

  local exec_st = not M.get_win("statusbar") and st.status and st.status.execution_state
  if exec_st == "Running…" or exec_st == "Streaming…" or exec_st == "Connecting…" then
    push_right(" " .. exec_st .. " ", "QaeroStatusRunning")
  elseif exec_st == "Failed" then
    push_right(" Failed ", "QaeroStatusError")
  elseif exec_st == "Canceled" or exec_st == "Canceling…" then
    push_right(" " .. exec_st .. " ", "QaeroStatusWarning")
  end
  if st.layout and st.layout ~= "studio" then
    push_right("[" .. st.layout .. "] ", "QaeroMuted")
  end

  local left_str_parts = {}
  for _, c in ipairs(left_chunks) do
    left_str_parts[#left_str_parts + 1] = c[1]
  end
  local right_str_parts = {}
  for _, c in ipairs(right_chunks) do
    right_str_parts[#right_str_parts + 1] = c[1]
  end

  local left_text = table.concat(left_str_parts)
  local right_text = table.concat(right_str_parts)
  local left_w = ui_comp.display_width(left_text)
  local right_w = ui_comp.display_width(right_text)

  local full_line
  local hls = {}
  if left_w + right_w + 1 <= win_w then
    local gap = string.rep(" ", win_w - left_w - right_w)
    full_line = left_text .. gap .. right_text
    local pos = 0
    for _, c in ipairs(left_chunks) do
      hls[#hls + 1] = { col_start = pos, col_end = pos + #c[1], hl = c[2] }
      pos = pos + #c[1]
    end
    pos = pos + #gap
    for _, c in ipairs(right_chunks) do
      hls[#hls + 1] = { col_start = pos, col_end = pos + #c[1], hl = c[2] }
      pos = pos + #c[1]
    end
  else
    local avail = math.max(10, win_w - right_w - 1)
    local trunc_left = ui_comp.truncate_display(left_text, avail)
    local gap = string.rep(" ", math.max(1, win_w - ui_comp.display_width(trunc_left) - right_w))
    full_line = trunc_left .. gap .. right_text
    hls[#hls + 1] = { col_start = 0, col_end = #trunc_left, hl = "QaeroTitle" }
    local pos = #trunc_left + #gap
    for _, c in ipairs(right_chunks) do
      hls[#hls + 1] = { col_start = pos, col_end = pos + #c[1], hl = c[2] }
      pos = pos + #c[1]
    end
  end

  vim.bo[hb].modifiable = true
  vim.api.nvim_buf_set_lines(hb, 0, -1, false, { ui_comp.sanitize_line(full_line) })
  vim.bo[hb].modifiable = false
  vim.api.nvim_buf_clear_namespace(hb, ns_header, 0, -1)
  vim.api.nvim_buf_add_highlight(hb, ns_header, "QaeroStatusBar", 0, 0, -1)
  for _, h in ipairs(hls) do
    if h.hl and h.hl ~= "QaeroStatusBar" then
      pcall(vim.api.nvim_buf_add_highlight, hb, ns_header, h.hl, 0, h.col_start, h.col_end)
    end
  end
end

---Render the persistent 1-line contextual Workspace StatusBar.
function M.update_statusbar()
  local sw = M.get_win("statusbar")
  local sb = ui.bufs.statusbar
  if not sw or not sb or not vim.api.nvim_buf_is_valid(sb) then
    return
  end

  local st = core_state.get()
  local s = st.status or {}
  local win_w = math.max(30, vim.api.nvim_win_get_width(sw))
  local sep = icons.is_ascii() and " | " or " · "

  local left_chunks = { { " ", "QaeroStatusBar" } }
  local function add(text, hl)
    if #left_chunks > 1 then
      left_chunks[#left_chunks + 1] = { sep, "QaeroMuted" }
    end
    left_chunks[#left_chunks + 1] = { text, hl or "QaeroStatusBar" }
  end

  -- Execution status + metrics (quiet when idle; omit redundant "Ready" / "Scope:" filler)
  local exec_st = s.execution_state or "Ready"
  local pinned = s.pinned_label and s.pinned_label ~= ""
  if pinned then add("Snapshot " .. s.pinned_label, "QaeroStatusWarning") end
  if exec_st == "Running…" or exec_st == "Streaming…" or exec_st == "Connecting…" then
    local frames = icons.spinner_frames()
    local fidx = (math.floor(vim.uv.hrtime() / 1e8) % #frames) + 1
    add(frames[fidx] .. " " .. exec_st, "QaeroStatusRunning")
  elseif exec_st == "Failed" then
    add(icons.get("err") .. " Failed", "QaeroStatusError")
  elseif exec_st == "Canceled" or exec_st == "Canceling…" then
    add(icons.get("canceled") .. " " .. exec_st, "QaeroStatusWarning")
  elseif s.fetched_rows ~= nil then
    local check = pinned and "" or (icons.get("ok") .. " ")
    local row_txt
    if s.displayed_rows ~= nil and s.displayed_rows ~= s.fetched_rows then
      row_txt = string.format("%s%d/%d rows", check, s.displayed_rows, s.fetched_rows)
    else
      row_txt = string.format("%s%d rows", check, s.fetched_rows)
    end
    add(row_txt, pinned and "QaeroHint" or "QaeroStatusSuccess")
  elseif s.affected_rows ~= nil then
    add(string.format("%s %d affected", icons.get("ok"), s.affected_rows), "QaeroStatusSuccess")
  end

  if s.duration_ms ~= nil then
    add(string.format("%d ms", s.duration_ms), "QaeroHint")
  end
  if s.truncated then
    add("TRUNCATED", "QaeroStatusWarning")
  elseif s.has_more then
    add("n:more", "QaeroAccent")
  end
  if s.filter_text and s.filter_text ~= "" then
    local tag = ui_comp.truncate_display(s.filter_text, 22)
    add("Filter: " .. tag, "QaeroStatusWarning")
  end
  if s.sort_desc and s.sort_desc ~= "" then
    add("Sort: " .. s.sort_desc, "QaeroAccent")
  end
  if st.active_pane == "results" and s.cell_row and s.cell_col then
    local cell_lbl = string.format("%d:%d", s.cell_row, s.cell_col)
    if s.col_name and s.col_name ~= "" then
      cell_lbl = cell_lbl .. " " .. ui_comp.truncate_display(s.col_name, 16)
    end
    add(cell_lbl, "QaeroTitle")
  end
  if s.selection_desc and s.selection_desc ~= "" then
    add(s.selection_desc, "QaeroKeycap")
  end
  if st.active_pane == "editor" or st.active_pane == "results" or #left_chunks == 1 then
    local tabs_mod = package.loaded["qaero.editor.tabs"]
    local cur_tab = tabs_mod and tabs_mod.current() or nil
    local lim = cur_tab and cur_tab.limit or (config.options.results and config.options.results.max_rows) or 1000
    add(string.format("Limit %d", lim), "QaeroHint")
  end

  local right_str
  if st.active_pane == "editor" then
    right_str = config.options.ui.editor_question_palette and " ? Commands " or " <leader>d: Commands "
  elseif st.active_pane == "sidebar" then
    right_str = " Enter Open · ? Commands "
  elseif st.active_pane == "results" then
    right_str = " Enter Inspect · ? Commands "
  elseif st.active_pane == "drawer" then
    right_str = " y Copy · ? Commands "
  elseif st.active_pane == "compare_a" or st.active_pane == "compare_b" then
    right_str = " <C-h/l> Switch · P Pins · q Exit "
  else
    right_str = " ? Commands "
  end

  local left_parts = {}
  for _, c in ipairs(left_chunks) do
    left_parts[#left_parts + 1] = c[1]
  end
  local left_text = table.concat(left_parts)
  local left_w = ui_comp.display_width(left_text)
  local right_w = ui_comp.display_width(right_str)

  local full_line
  local hls = {}
  if left_w + right_w + 1 <= win_w then
    local gap = string.rep(" ", win_w - left_w - right_w)
    full_line = left_text .. gap .. right_str
    local pos = 0
    for _, c in ipairs(left_chunks) do
      hls[#hls + 1] = { col_start = pos, col_end = pos + #c[1], hl = c[2] }
      pos = pos + #c[1]
    end
    hls[#hls + 1] = { col_start = pos + #gap, col_end = #full_line, hl = "QaeroHint" }
  else
    local avail = math.max(12, win_w - 1)
    full_line = ui_comp.truncate_display(left_text, avail)
    hls[#hls + 1] = { col_start = 0, col_end = #full_line, hl = "QaeroHint" }
  end

  vim.bo[sb].modifiable = true
  vim.api.nvim_buf_set_lines(sb, 0, -1, false, { ui_comp.sanitize_line(full_line) })
  vim.bo[sb].modifiable = false
  vim.api.nvim_buf_clear_namespace(sb, ns_status, 0, -1)
  vim.api.nvim_buf_add_highlight(sb, ns_status, "QaeroStatusBar", 0, 0, -1)
  for _, h in ipairs(hls) do
    if h.hl and h.hl ~= "QaeroStatusBar" then
      pcall(vim.api.nvim_buf_add_highlight, sb, ns_status, h.hl, 0, h.col_start, h.col_end)
    end
  end
end

---Update focused vs inactive border & title highlights across all open floating studio windows.
local function update_focus_highlights()
  if not ui.open or core_state.get().presentation ~= "floating" then
    return
  end
  local active = core_state.get().active_pane
  local map = {
    sidebar = active == "sidebar",
    editor = active == "editor",
    results_header = active == "results",
    results_body = active == "results",
    drawer = active == "drawer",
    compare_a = active == "compare_a",
    compare_b = active == "compare_b",
  }
  for pane, focused in pairs(map) do
    local w = M.get_win(pane)
    if w then
      local cursorline_hl = pane == "results_body" and "QaeroGridCursorRow" or pane == "sidebar" and "QaeroTreeSelected" or nil
      local shared = active ~= nil and core_state.get().layout == "studio" and not core_state.get().zoomed_pane
        and theme.border_style() == "rounded" and pane ~= "drawer" and pane ~= "compare_a" and pane ~= "compare_b"
      vim.wo[w].winhighlight = theme.winhighlight(focused, { cursorline = cursorline_hl, quiet = shared })
    end
  end
  for _, bar in ipairs({ "header", "statusbar" }) do
    local w = M.get_win(bar)
    if w then
      vim.wo[w].winhighlight = "Normal:QaeroStatusBar,NormalFloat:QaeroStatusBar"
    end
  end
end

local function open_or_update_win(pane, spec, win_opts)
  if not spec then
    close_win_safe(pane)
    return nil
  end
  local buf = ensure_buf(pane)
  local cfg = vim.tbl_extend("force", {
    relative = "editor",
    row = spec.row,
    col = spec.col,
    width = spec.width,
    height = spec.height,
    border = spec.border or theme.border_style(),
    style = "minimal",
    zindex = 53,
  }, win_opts or {})

  local w = M.get_win(pane)
  if w then
    if vim.api.nvim_win_get_buf(w) ~= buf then
      pcall(vim.api.nvim_win_set_buf, w, buf)
    end
    pcall(vim.api.nvim_win_set_config, w, cfg)
  else
    w = vim.api.nvim_open_win(buf, false, cfg)
    ui.wins[pane] = w
  end
  return w
end

local function update_backdrop()
  local st = core_state.get()
  local studio_cfg = config.options.ui.studio or {}
  local want = ui.open and st.presentation == "floating" and st.float_mode == "float" and studio_cfg.backdrop ~= false
  if not want then
    close_win_safe("backdrop")
    return
  end
  local buf = ensure_buf("backdrop")
  local cfg = {
    relative = "editor",
    row = 0,
    col = 0,
    width = vim.o.columns,
    height = math.max(1, vim.o.lines - 1),
    style = "minimal",
    focusable = false,
    zindex = 51,
    noautocmd = true,
  }
  local w = M.get_win("backdrop")
  if w then
    pcall(vim.api.nvim_win_set_config, w, cfg)
  else
    w = vim.api.nvim_open_win(buf, false, cfg)
    ui.wins.backdrop = w
    vim.wo[w].winblend = studio_cfg.backdrop_blend or 35
    vim.wo[w].winhighlight = "Normal:QaeroBackdrop"
  end
end

local function configure_pane_win_options()
  local is_docked = core_state.get().presentation == "docked"
  local sw = M.get_win("sidebar")
  if sw then
    vim.wo[sw].wrap = false
    vim.wo[sw].number = false
    vim.wo[sw].relativenumber = false
    vim.wo[sw].signcolumn = "no"
    vim.wo[sw].cursorline = true
    if not is_docked then
      vim.wo[sw].winbar = ""
    end
  end

  local ew = M.get_win("editor")
  if ew then
    vim.wo[ew].number = true
    vim.wo[ew].relativenumber = false
    vim.wo[ew].signcolumn = "yes:1"
    vim.wo[ew].wrap = false
    vim.wo[ew].cursorline = true
    if not is_docked then
      vim.wo[ew].winbar = ""
    end
  end

  local hw = M.get_win("results_header")
  if hw then
    vim.wo[hw].wrap = false
    vim.wo[hw].number = false
    vim.wo[hw].relativenumber = false
    vim.wo[hw].signcolumn = "no"
    vim.wo[hw].cursorline = false
    vim.wo[hw].winbar = ""
  end

  local bw = M.get_win("results_body")
  if bw then
    vim.wo[bw].wrap = false
    vim.wo[bw].number = false
    vim.wo[bw].relativenumber = false
    vim.wo[bw].signcolumn = "no"
    vim.wo[bw].cursorline = (config.options.ui.results or {}).highlight_cursor_row ~= false
    if not is_docked then
      vim.wo[bw].winbar = ""
    end
  end

  local dw = M.get_win("drawer")
  if dw then
    vim.wo[dw].wrap = true
    vim.wo[dw].number = false
    vim.wo[dw].relativenumber = false
    vim.wo[dw].signcolumn = "no"
    vim.wo[dw].cursorline = true
    if not is_docked then
      vim.wo[dw].winbar = ""
    end
  end

  for _, ck in ipairs({ "compare_a", "compare_b" }) do
    local cw = M.get_win(ck)
    if cw then
      vim.wo[cw].wrap = false
      vim.wo[cw].number = false
      vim.wo[cw].relativenumber = false
      vim.wo[cw].signcolumn = "no"
      vim.wo[cw].cursorline = true
      if not is_docked then
        vim.wo[cw].winbar = ""
      end
    end
  end

  for _, bar in ipairs({ "header", "statusbar" }) do
    local w = M.get_win(bar)
    if w then
      vim.wo[w].wrap = false
      vim.wo[w].number = false
      vim.wo[w].relativenumber = false
      vim.wo[w].signcolumn = "no"
      vim.wo[w].cursorline = false
      vim.wo[w].winbar = ""
    end
  end
end

local function close_all_floating_wins()
  for _, name in ipairs(ALL_WIN_KEYS) do
    close_win_safe(name)
  end
end

local function close_docked_tabpage()
  if ui.docked_tabpage and vim.api.nvim_tabpage_is_valid(ui.docked_tabpage) then
    local wins = vim.api.nvim_tabpage_list_wins(ui.docked_tabpage)
    local all_tabs = vim.api.nvim_list_tabpages()
    if #all_tabs > 1 then
      pcall(function()
        vim.api.nvim_set_current_tabpage(ui.docked_tabpage)
        vim.cmd("tabclose!")
      end)
    else
      -- Last remaining tabpage: keep one clean buffer instead of closing Neovim
      for i = #wins, 2, -1 do
        pcall(vim.api.nvim_win_close, wins[i], true)
      end
    end
  end
  ui.docked_tabpage = nil
  for _, name in ipairs(ALL_WIN_KEYS) do
    ui.wins[name] = nil
  end
end

local function layout_docked()
  local st = core_state.get()
  -- Reuse existing docked tabpage or create a fresh dedicated tabpage
  if not ui.docked_tabpage or not vim.api.nvim_tabpage_is_valid(ui.docked_tabpage) then
    ui.prev_tabpage = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    ui.docked_tabpage = vim.api.nvim_get_current_tabpage()
  else
    vim.api.nvim_set_current_tabpage(ui.docked_tabpage)
  end

  -- Clear all extra splits in the docked tabpage to rebuild cleanly around the exact same buffers
  local tab_wins = vim.api.nvim_tabpage_list_wins(ui.docked_tabpage)
  local root_win = tab_wins[1]
  for i = #tab_wins, 2, -1 do
    pcall(vim.api.nvim_win_close, tab_wins[i], true)
  end
  for _, name in ipairs(ALL_WIN_KEYS) do
    ui.wins[name] = nil
  end

  vim.api.nvim_set_current_win(root_win)

  local lname = st.layout
  local zoomed = st.zoomed_pane
  local ui_cfg = config.options.ui or {}
  local pref_sb = st.sidebar_width or (ui_cfg.explorer and ui_cfg.explorer.width) or (ui_cfg.studio and ui_cfg.studio.sidebar_width) or 40
  local sb_w = math.max(24, math.min(pref_sb, math.floor(vim.o.columns * 0.48)))

  if zoomed == "sidebar" then
    ui.wins.sidebar = root_win
    vim.api.nvim_win_set_buf(root_win, ensure_buf("sidebar"))
  elseif zoomed == "editor" or lname == "editor" then
    ui.wins.editor = root_win
    vim.api.nvim_win_set_buf(root_win, ensure_buf("editor"))
  elseif zoomed == "results" then
    ui.wins.results_body = root_win
    vim.api.nvim_win_set_buf(root_win, ensure_buf("results_body"))
    if st.drawer_visible and vim.o.columns >= 64 then
      vim.cmd("belowright vsplit")
      ui.wins.drawer = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(ui.wins.drawer, ensure_buf("drawer"))
    end
  elseif lname == "compare" then
    ui.wins.compare_a = root_win
    vim.api.nvim_win_set_buf(root_win, ensure_buf("compare_a"))
    vim.cmd("belowright vsplit")
    ui.wins.compare_b = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(ui.wins.compare_b, ensure_buf("compare_b"))
  elseif lname == "data" then
    ui.wins.editor = root_win
    vim.api.nvim_win_set_buf(root_win, ensure_buf("editor"))
    vim.cmd("belowright split")
    ui.wins.results_body = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(ui.wins.results_body, ensure_buf("results_body"))
    pcall(vim.api.nvim_win_set_height, ui.wins.editor, 3)
    if st.drawer_visible and vim.o.columns >= 64 then
      vim.cmd("belowright vsplit")
      ui.wins.drawer = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(ui.wins.drawer, ensure_buf("drawer"))
    end
  elseif lname == "side_by_side" and vim.o.columns >= 88 then
    ui.wins.editor = root_win
    vim.api.nvim_win_set_buf(root_win, ensure_buf("editor"))
    vim.cmd("belowright vsplit")
    ui.wins.results_body = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(ui.wins.results_body, ensure_buf("results_body"))
    if st.sidebar_visible and vim.o.columns >= 136 then
      vim.api.nvim_set_current_win(ui.wins.editor)
      vim.cmd(string.format("topleft vertical %dsplit", sb_w))
      ui.wins.sidebar = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(ui.wins.sidebar, ensure_buf("sidebar"))
      vim.wo[ui.wins.sidebar].winfixwidth = true
    end
  else
    -- Standard studio layout in docked tabpage
    ui.wins.editor = root_win
    vim.api.nvim_win_set_buf(root_win, ensure_buf("editor"))
    vim.cmd("belowright split")
    ui.wins.results_body = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(ui.wins.results_body, ensure_buf("results_body"))
    if st.drawer_visible and vim.o.columns >= 72 then
      vim.cmd("belowright vsplit")
      ui.wins.drawer = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(ui.wins.drawer, ensure_buf("drawer"))
    end
    if st.sidebar_visible and vim.o.columns >= 82 then
      vim.api.nvim_set_current_win(ui.wins.editor)
      vim.cmd(string.format("topleft vertical %dsplit", sb_w))
      ui.wins.sidebar = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(ui.wins.sidebar, ensure_buf("sidebar"))
      vim.wo[ui.wins.sidebar].winfixwidth = true
    end
  end

  configure_pane_win_options()
  for _, p in ipairs({ "sidebar", "editor", "results", "drawer", "compare_a", "compare_b" }) do
    apply_docked_winbar(p)
  end
end

---Recalculate and apply window layout for all active studio panes (floating or docked).
function M.relayout()
  if not ui.open then
    return
  end
  ui.closing = true

  local st = core_state.get()
  if st.presentation == "docked" then
    -- Close any lingering floating windows when switching to docked
    if ui.wins.backdrop or ui.wins.frame or ui.wins.header or ui.wins.statusbar or ui.wins.results_header then
      close_all_floating_wins()
    end
    layout_docked()
    ui.closing = false
    for _, fn in ipairs(ui.on_relayout) do
      pcall(fn)
    end
    return
  end

  -- Floating presentation
  if ui.docked_tabpage then
    close_docked_tabpage()
  end

  update_backdrop()

  local ui_cfg = config.options.ui or {}
  local studio_cfg = ui_cfg.studio or {}
  local show_bars = ui_cfg.statusbar ~= false
  local geom = M.compute_geometry(vim.o.columns, vim.o.lines, {
    layout = st.layout,
    mode = st.float_mode,
    zoomed_pane = st.zoomed_pane,
    sidebar_visible = st.sidebar_visible,
    drawer_visible = st.drawer_visible,
    sticky_header = ui.sticky_header,
    show_header = show_bars and (ui_cfg.breadcrumbs ~= false),
    show_statusbar = show_bars,
    sidebar_width = st.sidebar_width or (ui_cfg.explorer and ui_cfg.explorer.width) or studio_cfg.sidebar_width or 40,
    editor_ratio = studio_cfg.editor_ratio or 0.46,
    drawer_ratio = studio_cfg.drawer_ratio or 0.34,
    width_ratio = studio_cfg.width or 0.90,
    height_ratio = studio_cfg.height or 0.88,
    border = theme.border_style(),
    ascii = icons.is_ascii(),
  })

  local frame = open_or_update_win("frame", geom.frame, { focusable = false, zindex = 52 })
  if frame then
    vim.wo[frame].winhighlight = "Normal:QaeroNormal,NormalFloat:QaeroNormal,FloatBorder:QaeroStudioFrame"
    vim.wo[frame].winbar = ""
  end
  open_or_update_win("header", geom.header, { focusable = false, border = "none", zindex = 54 })
  open_or_update_win("statusbar", geom.statusbar, { focusable = false, border = "none", zindex = 54 })

  open_or_update_win("sidebar", geom.sidebar, {
    title = ui.chrome.sidebar.title,
    title_pos = "left",
    footer = ui.chrome.sidebar.footer,
    footer_pos = "center",
  })

  open_or_update_win("editor", geom.editor, {
    title = ui.chrome.editor.title,
    title_pos = "left",
    footer = ui.chrome.editor.footer,
    footer_pos = "left",
  })

  if geom.results_header then
    open_or_update_win("results_header", geom.results_header, {
      focusable = false,
      title = ui.chrome.results.title,
      title_pos = "left",
    })
    open_or_update_win("results_body", geom.results_body, {
      footer = ui.chrome.results.footer,
      footer_pos = "left",
    })
  else
    close_win_safe("results_header")
    open_or_update_win("results_body", geom.results_body, {
      title = ui.chrome.results.title,
      title_pos = "left",
      footer = ui.chrome.results.footer,
      footer_pos = "left",
    })
  end

  open_or_update_win("drawer", geom.drawer, {
    title = ui.chrome.drawer.title,
    title_pos = "left",
    footer = ui.chrome.drawer.footer,
    footer_pos = "center",
  })

  open_or_update_win("compare_a", geom.compare_a, {
    title = ui.chrome.compare_a.title,
    title_pos = "left",
    footer = ui.chrome.compare_a.footer,
    footer_pos = "left",
  })

  open_or_update_win("compare_b", geom.compare_b, {
    title = ui.chrome.compare_b.title,
    title_pos = "left",
    footer = ui.chrome.compare_b.footer,
    footer_pos = "left",
  })

  configure_pane_win_options()
  update_focus_highlights()
  M.update_header()
  M.update_statusbar()
  ui.closing = false

  for _, fn in ipairs(ui.on_relayout) do
    pcall(fn)
  end
end

---Focus a specific studio pane (`sidebar`, `editor`, `results`, `drawer`, `compare_a`, `compare_b`).
---@param pane string
function M.focus(pane)
  if not ui.open then
    return
  end
  local win_key = pane == "results" and "results_body" or pane
  local w = M.get_win(win_key)
  if w then
    core_state.get().active_pane = pane
    pcall(vim.api.nvim_set_current_win, w)
    update_focus_highlights()
    M.update_statusbar()
  end
end

---Move focus spatially between visible studio panes cleanly across all layouts.
---@param dir "h"|"j"|"k"|"l"
function M.focus_dir(dir)
  if not ui.open then
    return
  end
  local st = core_state.get()
  local cur_win = vim.api.nvim_get_current_win()
  local cur_pane = st.active_pane
  for k, w in pairs(ui.wins) do
    if w == cur_win then
      cur_pane = (k == "results_body") and "results" or k
      break
    end
  end

  local target = nil
  if st.layout == "side_by_side" then
    if cur_pane == "sidebar" and dir == "l" then
      target = M.get_win("editor") and "editor" or "results"
    elseif cur_pane == "editor" then
      if dir == "h" and M.get_win("sidebar") then
        target = "sidebar"
      elseif dir == "l" and M.get_win("results_body") then
        target = "results"
      elseif dir == "j" and M.get_win("results_body") then
        target = "results"
      end
    elseif cur_pane == "results" then
      if dir == "h" and M.get_win("editor") then
        target = "editor"
      elseif dir == "l" and M.get_win("drawer") then
        target = "drawer"
      elseif dir == "k" and M.get_win("editor") then
        target = "editor"
      end
    elseif cur_pane == "drawer" and dir == "h" and M.get_win("results_body") then
      target = "results"
    end
  elseif st.layout == "compare" then
    if cur_pane == "editor" and dir == "j" then
      target = M.get_win("compare_a") and "compare_a" or "compare_b"
    elseif cur_pane == "compare_a" then
      if dir == "l" and M.get_win("compare_b") then
        target = "compare_b"
      elseif dir == "k" and M.get_win("editor") then
        target = "editor"
      elseif dir == "j" and M.get_win("compare_b") then
        target = "compare_b"
      end
    elseif cur_pane == "compare_b" then
      if dir == "h" and M.get_win("compare_a") then
        target = "compare_a"
      elseif dir == "k" and (M.get_win("editor") or M.get_win("compare_a")) then
        target = M.get_win("editor") and "editor" or "compare_a"
      end
    end
  else
    -- studio / data / editor
    if cur_pane == "sidebar" then
      if dir == "l" then
        target = M.get_win("editor") and "editor" or "results"
      end
    elseif cur_pane == "editor" then
      if dir == "h" and M.get_win("sidebar") then
        target = "sidebar"
      elseif dir == "j" and M.get_win("results_body") then
        target = "results"
      end
    elseif cur_pane == "results" then
      if dir == "k" and M.get_win("editor") then
        target = "editor"
      elseif dir == "h" and M.get_win("sidebar") then
        target = "sidebar"
      elseif dir == "l" and M.get_win("drawer") then
        target = "drawer"
      end
    elseif cur_pane == "drawer" then
      if dir == "h" and M.get_win("results_body") then
        target = "results"
      elseif dir == "k" and M.get_win("editor") then
        target = "editor"
      end
    end
  end

  if target then
    M.focus(target)
  end
end

---Bind trapped navigation & studio hotkeys on any buffer shown inside the SQL Studio.
---@param buf integer
---@param opts table|nil { is_editor?: boolean }
function M.bind_studio_nav(buf, opts)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  opts = opts or {}
  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
  end

  map("<C-h>", function() M.focus_dir("h") end, "Qaero: Focus left pane")
  map("<C-j>", function() M.focus_dir("j") end, "Qaero: Focus lower pane")
  map("<C-k>", function() M.focus_dir("k") end, "Qaero: Focus upper pane")
  map("<C-l>", function() M.focus_dir("l") end, "Qaero: Focus right pane")
  map("<C-b>", function() M.toggle_sidebar() end, "Qaero: Toggle explorer")

  if not opts.is_editor then
    map("?", function() require("qaero.core.actions").open_palette() end, "Qaero: Open commands")
    map("z", function() M.toggle_maximize() end, "Qaero: Maximize/restore studio")
    map("Z", function() M.toggle_zoom_pane() end, "Qaero: Zoom active pane")
  end
end

local function setup_autocmds()
  if ui.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, ui.augroup)
  end
  ui.augroup = vim.api.nvim_create_augroup("QaeroStudioLayout", { clear = true })

  vim.api.nvim_create_autocmd("VimResized", {
    group = ui.augroup,
    callback = function()
      if ui.open then
        M.relayout()
      end
    end,
  })

  vim.api.nvim_create_autocmd("ColorScheme", {
    group = ui.augroup,
    callback = function()
      if ui.open then
        update_focus_highlights()
        M.update_header()
        M.update_statusbar()
      end
    end,
  })

  -- Sync horizontal scroll from scrollable Results Body -> Sticky Header!
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = ui.augroup,
    callback = function()
      if not ui.open then
        return
      end
      local bw = M.get_win("results_body")
      local hw = M.get_win("results_header")
      if not bw or not hw then
        return
      end
      local bview = vim.api.nvim_win_call(bw, function()
        return vim.fn.winsaveview()
      end)
      vim.api.nvim_win_call(hw, function()
        local hview = vim.fn.winsaveview()
        if hview.leftcol ~= bview.leftcol then
          vim.fn.winrestview({ leftcol = bview.leftcol, topline = 1, lnum = 1 })
        end
      end)
    end,
  })

  -- Track which studio pane is focused and update border highlights + statusbar
  vim.api.nvim_create_autocmd("WinEnter", {
    group = ui.augroup,
    callback = function()
      if not ui.open or ui.closing then
        return
      end
      local cur = vim.api.nvim_get_current_win()
      for k, w in pairs(ui.wins) do
        if w == cur then
          core_state.get().active_pane = (k == "results_body") and "results" or k
          update_focus_highlights()
          M.update_statusbar()
          return
        end
      end
    end,
  })

  -- Gracefully recover when a user manually closes any studio pane via `:q`
  vim.api.nvim_create_autocmd("WinClosed", {
    group = ui.augroup,
    callback = function(ev)
      if not ui.open or ui.closing then
        return
      end
      local closed_id = tonumber(ev.match)
      if not closed_id then
        return
      end
      if closed_id == ui.wins.sidebar then
        ui.wins.sidebar = nil
        core_state.get().sidebar_visible = false
        vim.schedule(function()
          if ui.open then M.relayout() end
        end)
      elseif closed_id == ui.wins.drawer then
        ui.wins.drawer = nil
        core_state.get().drawer_visible = false
        vim.schedule(function()
          if ui.open then M.relayout() end
        end)
      elseif closed_id == ui.wins.editor or closed_id == ui.wins.results_body or closed_id == ui.wins.compare_a or closed_id == ui.wins.compare_b then
        vim.schedule(function()
          if ui.open then M.hide() end
        end)
      end
    end,
  })
end

-- Subscribe to logical state events so Workspace Header & StatusBar refresh automatically.
core_state.on("status", function()
  if ui.open then
    M.update_header()
    M.update_statusbar()
  end
end)
core_state.on("connections", function()
  if ui.open then
    M.update_header()
  end
end)

---Open (or restore from minimized) the SQL Studio without disturbing background coding windows.
---@param opts table|nil { focus?: string }
function M.show(opts)
  opts = opts or {}
  local cur_win = vim.api.nvim_get_current_win()
  if not is_studio_win(cur_win) then
    ui.prev_win = cur_win
  end

  if not ui.open then
    ui.open = true
    setup_autocmds()
  end

  M.relayout()

  local target = opts.focus or core_state.get().active_pane or "editor"
  local target_win_key = (target == "results") and "results_body" or target
  if not M.get_win(target_win_key) then
    for _, k in ipairs(FOCUSABLE_PANES) do
      if M.get_win(k) then
        target = (k == "results_body") and "results" or k
        break
      end
    end
  end
  M.focus(target)
end

---Minimize the SQL Studio: closes ONLY window handles, preserving all buffers, tabs, results, and DB sessions.
function M.hide()
  if not ui.open then
    return
  end
  ui.closing = true
  ui.open = false

  if ui.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, ui.augroup)
    ui.augroup = nil
  end

  if core_state.get().presentation == "docked" or ui.docked_tabpage then
    close_docked_tabpage()
    if ui.prev_tabpage and vim.api.nvim_tabpage_is_valid(ui.prev_tabpage) then
      pcall(vim.api.nvim_set_current_tabpage, ui.prev_tabpage)
    end
  end
  close_all_floating_wins()

  ui.closing = false

  if ui.prev_win and vim.api.nvim_win_is_valid(ui.prev_win) then
    pcall(vim.api.nvim_set_current_win, ui.prev_win)
  end
end

---Toggle SQL Studio minimize / restore.
function M.toggle()
  if ui.open then
    M.hide()
  else
    M.show()
  end
end

---Switch active workspace layout (`studio` | `editor` | `data` | `side_by_side` | `compare`).
---@param layout_name string
---@return boolean
function M.set_layout(layout_name)
  if not core_state.set_layout(layout_name) then
    return false
  end
  if ui.open then
    M.relayout()
    local fallback = (layout_name == "compare") and "compare_a"
      or ((layout_name == "data") and "results" or "editor")
    if not M.get_win((core_state.get().active_pane == "results") and "results_body" or core_state.get().active_pane) then
      M.focus(fallback)
    end
  end
  return true
end

---Switch workspace presentation (`floating` | `docked`) while preserving all buffers & state.
---@param pres "floating"|"docked"
---@return boolean
function M.set_presentation(pres)
  local st = core_state.get()
  if st.presentation == pres then
    return true
  end
  if not core_state.set_presentation(pres) then
    return false
  end
  if ui.open then
    local prev_focus = st.active_pane
    ui.closing = true
    if pres == "docked" then
      close_all_floating_wins()
    else
      close_docked_tabpage()
      if ui.prev_tabpage and vim.api.nvim_tabpage_is_valid(ui.prev_tabpage) then
        pcall(vim.api.nvim_set_current_tabpage, ui.prev_tabpage)
      end
    end
    ui.closing = false
    M.relayout()
    M.focus(prev_focus)
  end
  return true
end

---Toggle between floating and docked tabpage presentation.
function M.toggle_presentation()
  local cur = core_state.get().presentation
  M.set_presentation(cur == "floating" and "docked" or "floating")
end

---Toggle between floating (~90%x88%) and maximized (~100%x96%) studio dimensions.
function M.toggle_maximize()
  if not ui.open then
    M.show()
  end
  local st = core_state.get()
  st.float_mode = (st.float_mode == "maximized") and "float" or "maximized"
  M.relayout()
end

---Zoom only the currently focused pane or restore multi-pane layout.
---@param pane string|nil
function M.toggle_zoom_pane(pane)
  if not ui.open then
    return
  end
  local st = core_state.get()
  local target = pane or st.active_pane
  if target == "drawer" then
    target = "results"
  end
  if st.zoomed_pane == target then
    st.zoomed_pane = nil
  else
    st.zoomed_pane = target
  end
  M.relayout()
  M.focus(target)
end

---Toggle left Explorer sidebar visibility inside the studio (<C-b>).
function M.toggle_sidebar()
  local st = core_state.get()
  st.sidebar_visible = not st.sidebar_visible
  if ui.open then
    if st.zoomed_pane == "sidebar" and not st.sidebar_visible then
      st.zoomed_pane = nil
    end
    M.relayout()
    if not st.sidebar_visible and st.active_pane == "sidebar" then
      M.focus("editor")
    end
  end
end

---Resize the Explorer sidebar width interactively (`delta` e.g. +4 or -4 cols).
---@param delta integer
---@param screen_cols integer|nil optional override (primarily for tests)
function M.resize_sidebar(delta, screen_cols)
  local st = core_state.get()
  local ui_cfg = config.options.ui or {}
  local cur = st.sidebar_width or (ui_cfg.explorer and ui_cfg.explorer.width) or (ui_cfg.studio and ui_cfg.studio.sidebar_width) or 40
  if ui.open and ui.wins.sidebar and vim.api.nvim_win_is_valid(ui.wins.sidebar) then
    local rendered = vim.api.nvim_win_get_width(ui.wins.sidebar) + (st.presentation == "floating" and 2 or 0)
    if (delta or 0) < 0 and rendered < cur then
      cur = rendered
    end
  end
  local cols = screen_cols or vim.o.columns
  local max_w = math.max(40, math.floor(cols * 0.48))
  local target = cur + (delta or 0)
  if (delta or 0) > 0 then
    max_w = math.max(max_w, cur)
  end
  st.sidebar_width = math.max(24, math.min(max_w, target))
  if ui.open then
    M.relayout()
  end
end

return M
