-- Floating Multi-Pane SQL Studio Layout Engine.
-- Manages:
--   - Backdrop float (zindex 40)
--   - Left Sidebar float (zindex 50, toggleable with <C-b>)
--   - Top-Right SQL Editor float (zindex 50)
--   - Bottom-Right Results pair: Sticky Header float (focusable=false) + Scrollable Body float (zindex 50)
--   - Optional Right Record Inspector Drawer float (zindex 50)
--   - Minimize (hide windows preserving buffers/tabs/sessions), Maximize (~98%x95%), Pane Zoom, VimResized reflow
--   - Trapped spatial focus navigation (<C-h>/<C-j>/<C-k>/<C-l>)

local config = require("qaero.config")

local M = {}

local HEADER_BORDER = { "╭", "─", "╮", "│", "", "", "", "│" }
local BODY_STICKY_BORDER = { "", "", "", "│", "╯", "─", "╰", "│" }

local state = {
  open = false,
  mode = "float", -- "float" | "maximized"
  zoomed_pane = nil, -- nil | "sidebar" | "editor" | "results"
  sidebar_visible = true,
  drawer_visible = false,
  sticky_header = true,
  active_pane = "editor", -- "sidebar" | "editor" | "results" | "drawer"
  prev_win = nil,

  -- Window handles
  wins = {
    backdrop = nil,
    sidebar = nil,
    editor = nil,
    results_header = nil,
    results_body = nil,
    drawer = nil,
  },
  -- Buffer handles attached to panes
  bufs = {
    backdrop = nil,
    sidebar = nil,
    editor = nil,
    results_header = nil,
    results_body = nil,
    drawer = nil,
  },
  -- Border title/footer specs
  chrome = {
    sidebar = { title = " Catalog ", footer = " a:Add d:Del /:Filter ?:Help " },
    editor = { title = " SQL ", footer = " <leader>dq Run · <M-h/l> Tabs · <M-d> Hide " },
    results = { title = " Data ", footer = " 1-4 Tabs · v Drawer · z Max · ?:Help " },
    drawer = { title = " Record ", footer = " yy Copy · q Close " },
  },

  augroup = nil,
  closing = false,
  on_relayout = {},
}

---Compute exact floating window geometries for a given terminal size and layout state.
---Pure function so unit tests can verify layout invariants cleanly across screen sizes!
---@param screen_cols integer
---@param screen_lines integer
---@param opts table { mode, zoomed_pane, sidebar_visible, drawer_visible, sticky_header, sidebar_width, editor_ratio, drawer_ratio, width_ratio, height_ratio }
---@return table
function M.compute_geometry(screen_cols, screen_lines, opts)
  opts = opts or {}
  local cols = math.max(60, screen_cols or vim.o.columns)
  local lines = math.max(18, (screen_lines or vim.o.lines) - 2) -- reserve cmdline/statusline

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

  local zoomed = opts.zoomed_pane
  local sticky = opts.sticky_header ~= false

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
        border = "rounded",
      }
    end

    -- Sticky header uses 2 inner lines + 1 top border = 3 outer rows;
    -- body uses body_inner + 1 bottom border = rh - 3 outer rows -> body_inner = rh - 4.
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
        border = "rounded",
        sticky = false,
      }
    end
  end

  if zoomed == "sidebar" then
    geom.sidebar = {
      row = oy,
      col = ox,
      width = math.max(16, ow - 2),
      height = math.max(6, oh - 2),
      border = "rounded",
    }
    return geom
  elseif zoomed == "editor" then
    geom.editor = {
      row = oy,
      col = ox,
      width = math.max(20, ow - 2),
      height = math.max(6, oh - 2),
      border = "rounded",
    }
    return geom
  elseif zoomed == "results" then
    place_results(ox, oy, ow, oh)
    return geom
  end

  -- Standard 3-pane (Sidebar | Editor / Results)
  local show_sidebar = opts.sidebar_visible ~= false and ow >= 72
  local right_x = ox
  local right_w = ow
  if show_sidebar then
    local sb_w = math.max(24, math.min(opts.sidebar_width or 32, math.floor(ow * 0.34)))
    geom.sidebar = {
      row = oy,
      col = ox,
      width = sb_w - 2,
      height = math.max(6, oh - 2),
      border = "rounded",
    }
    right_x = ox + sb_w + 1
    right_w = ow - sb_w - 1
  end

  local ed_ratio = opts.editor_ratio or 0.46
  local ed_outer_h = math.max(6, math.min(oh - 7, math.floor(oh * ed_ratio)))
  local res_outer_h = oh - ed_outer_h

  geom.editor = {
    row = oy,
    col = right_x,
    width = math.max(16, right_w - 2),
    height = math.max(4, ed_outer_h - 2),
    border = "rounded",
  }

  place_results(right_x, oy + ed_outer_h, right_w, res_outer_h)
  return geom
end

---Register a callback invoked after layout geometry updates.
---@param fn fun()
function M.on_relayout(fn)
  table.insert(state.on_relayout, fn)
end

local function close_win_safe(name)
  local w = state.wins[name]
  if w and vim.api.nvim_win_is_valid(w) then
    pcall(vim.api.nvim_win_close, w, true)
  end
  state.wins[name] = nil
end

local function is_studio_win(win)
  if not win then
    return false
  end
  for _, w in pairs(state.wins) do
    if w == win then
      return true
    end
  end
  return false
end

---Check whether the floating studio is currently visible.
---@return boolean
function M.is_open()
  return state.open
end

---Return window handle for a named studio pane (`sidebar`, `editor`, `results_header`, `results_body`, `drawer`).
---@param pane string
---@return integer|nil
function M.get_win(pane)
  local w = state.wins[pane]
  if w and vim.api.nvim_win_is_valid(w) then
    return w
  end
  return nil
end

---Return current layout state snapshot.
---@return table
function M.get_state()
  return {
    open = state.open,
    mode = state.mode,
    zoomed_pane = state.zoomed_pane,
    sidebar_visible = state.sidebar_visible,
    drawer_visible = state.drawer_visible,
    sticky_header = state.sticky_header,
    active_pane = state.active_pane,
  }
end

---Attach a buffer to a studio pane (replaces buffer live if studio is open).
---@param pane string
---@param buf integer
function M.set_buf(pane, buf)
  state.bufs[pane] = buf
  local w = M.get_win(pane)
  if w and buf and vim.api.nvim_buf_is_valid(buf) then
    if vim.api.nvim_win_get_buf(w) ~= buf then
      pcall(vim.api.nvim_win_set_buf, w, buf)
    end
  end
end

---Update border title / footer for a studio pane (`sidebar`, `editor`, `results`, `drawer`).
---@param pane string
---@param title string|table|nil
---@param footer string|table|nil
function M.set_chrome(pane, title, footer)
  local entry = state.chrome[pane]
  if not entry then
    return
  end
  if title ~= nil then
    entry.title = title
  end
  if footer ~= nil then
    entry.footer = footer
  end
  if not state.open then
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

---Enable or disable the sticky header on the Results pane (e.g., true on Data tab, false on Explain/Messages/Runs).
---@param enabled boolean
function M.set_sticky_header(enabled)
  local want = enabled == true and ((config.options.ui.studio or {}).sticky_header ~= false)
  if state.sticky_header == want then
    return
  end
  state.sticky_header = want
  if state.open then
    M.relayout()
  end
end

---Show or hide the right-side Record Inspector Drawer.
---@param visible boolean
function M.set_drawer_visible(visible)
  local want = visible == true
  if state.drawer_visible == want then
    return
  end
  state.drawer_visible = want
  if state.open then
    M.relayout()
  end
end

---Ensure a placeholder scratch buffer exists if a pane has none yet.
local function ensure_buf(pane)
  local b = state.bufs[pane]
  if b and vim.api.nvim_buf_is_valid(b) then
    return b
  end
  b = vim.api.nvim_create_buf(false, true)
  vim.bo[b].buftype = "nofile"
  vim.bo[b].bufhidden = "hide"
  vim.bo[b].swapfile = false
  state.bufs[pane] = b
  return b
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
    border = spec.border or "rounded",
    style = "minimal",
    zindex = 50,
  }, win_opts or {})

  local w = M.get_win(pane)
  if w then
    if vim.api.nvim_win_get_buf(w) ~= buf then
      pcall(vim.api.nvim_win_set_buf, w, buf)
    end
    pcall(vim.api.nvim_win_set_config, w, cfg)
  else
    w = vim.api.nvim_open_win(buf, false, cfg)
    state.wins[pane] = w
  end
  return w
end

local function update_backdrop()
  local studio_cfg = config.options.ui.studio or {}
  local want = state.open and state.mode == "float" and studio_cfg.backdrop ~= false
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
    zindex = 40,
    noautocmd = true,
  }
  local w = M.get_win("backdrop")
  if w then
    pcall(vim.api.nvim_win_set_config, w, cfg)
  else
    w = vim.api.nvim_open_win(buf, false, cfg)
    state.wins.backdrop = w
    vim.wo[w].winblend = studio_cfg.backdrop_blend or 35
    vim.wo[w].winhighlight = "Normal:QaeroBackdrop"
  end
end

local function configure_pane_win_options()
  local sw = M.get_win("sidebar")
  if sw then
    vim.wo[sw].wrap = false
    vim.wo[sw].number = false
    vim.wo[sw].relativenumber = false
    vim.wo[sw].signcolumn = "no"
    vim.wo[sw].cursorline = true
    vim.wo[sw].winbar = ""
  end

  local ew = M.get_win("editor")
  if ew then
    vim.wo[ew].number = true
    vim.wo[ew].relativenumber = false
    vim.wo[ew].signcolumn = "yes:1"
    vim.wo[ew].wrap = false
    vim.wo[ew].cursorline = true
    vim.wo[ew].winbar = ""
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
    vim.wo[bw].cursorline = true
    vim.wo[bw].winbar = ""
  end

  local dw = M.get_win("drawer")
  if dw then
    vim.wo[dw].wrap = true
    vim.wo[dw].number = false
    vim.wo[dw].relativenumber = false
    vim.wo[dw].signcolumn = "no"
    vim.wo[dw].cursorline = true
    vim.wo[dw].winbar = ""
  end
end

---Recalculate and apply floating window positions for all active studio panes.
function M.relayout()
  if not state.open then
    return
  end
  state.closing = true

  update_backdrop()

  local studio_cfg = config.options.ui.studio or {}
  local geom = M.compute_geometry(vim.o.columns, vim.o.lines, {
    mode = state.mode,
    zoomed_pane = state.zoomed_pane,
    sidebar_visible = state.sidebar_visible,
    drawer_visible = state.drawer_visible,
    sticky_header = state.sticky_header,
    sidebar_width = studio_cfg.sidebar_width or 32,
    editor_ratio = studio_cfg.editor_ratio or 0.46,
    drawer_ratio = studio_cfg.drawer_ratio or 0.34,
    width_ratio = studio_cfg.width or 0.90,
    height_ratio = studio_cfg.height or 0.88,
  })

  open_or_update_win("sidebar", geom.sidebar, {
    title = state.chrome.sidebar.title,
    title_pos = "left",
    footer = state.chrome.sidebar.footer,
    footer_pos = "center",
  })

  open_or_update_win("editor", geom.editor, {
    title = state.chrome.editor.title,
    title_pos = "left",
    footer = state.chrome.editor.footer,
    footer_pos = "left",
  })

  if geom.results_header then
    open_or_update_win("results_header", geom.results_header, {
      focusable = false,
      title = state.chrome.results.title,
      title_pos = "left",
    })
    open_or_update_win("results_body", geom.results_body, {
      footer = state.chrome.results.footer,
      footer_pos = "left",
    })
  else
    close_win_safe("results_header")
    open_or_update_win("results_body", geom.results_body, {
      title = state.chrome.results.title,
      title_pos = "left",
      footer = state.chrome.results.footer,
      footer_pos = "left",
    })
  end

  open_or_update_win("drawer", geom.drawer, {
    title = state.chrome.drawer.title,
    title_pos = "left",
    footer = state.chrome.drawer.footer,
    footer_pos = "center",
  })

  configure_pane_win_options()
  state.closing = false

  for _, fn in ipairs(state.on_relayout) do
    pcall(fn)
  end
end

---Focus a specific studio pane (`sidebar`, `editor`, `results`, `drawer`).
---@param pane string
function M.focus(pane)
  if not state.open then
    return
  end
  local win_key = pane == "results" and "results_body" or pane
  local w = M.get_win(win_key)
  if w then
    state.active_pane = pane
    pcall(vim.api.nvim_set_current_win, w)
  end
end

---Move focus spatially between visible studio panes (trapped cleanly inside the floating studio).
---@param dir "h"|"j"|"k"|"l"
function M.focus_dir(dir)
  if not state.open then
    return
  end
  local cur_win = vim.api.nvim_get_current_win()
  local cur_pane = state.active_pane
  for k, w in pairs(state.wins) do
    if w == cur_win then
      cur_pane = (k == "results_body") and "results" or k
      break
    end
  end

  local target = nil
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

  if target then
    M.focus(target)
  end
end

---Bind trapped navigation & studio hotkeys on any buffer shown inside the floating studio.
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
  map("<C-b>", function() M.toggle_sidebar() end, "Qaero: Toggle sidebar")

  if not opts.is_editor then
    map("z", function() M.toggle_maximize() end, "Qaero: Maximize/restore studio")
    map("Z", function() M.toggle_zoom_pane() end, "Qaero: Zoom active pane")
  end
end

local function setup_autocmds()
  if state.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, state.augroup)
  end
  state.augroup = vim.api.nvim_create_augroup("QaeroStudioLayout", { clear = true })

  vim.api.nvim_create_autocmd("VimResized", {
    group = state.augroup,
    callback = function()
      if state.open then
        M.relayout()
      end
    end,
  })

  -- Sync horizontal scroll from scrollable Results Body -> Sticky Header!
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = state.augroup,
    callback = function()
      if not state.open then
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

  -- Track which studio pane is focused
  vim.api.nvim_create_autocmd("WinEnter", {
    group = state.augroup,
    callback = function()
      if not state.open then
        return
      end
      local cur = vim.api.nvim_get_current_win()
      for k, w in pairs(state.wins) do
        if w == cur then
          state.active_pane = (k == "results_body") and "results" or k
          return
        end
      end
    end,
  })

  -- If user manually closes a primary pane via `:q`, cleanly hide studio instead of leaving orphan floats.
  vim.api.nvim_create_autocmd("WinClosed", {
    group = state.augroup,
    callback = function(ev)
      if not state.open or state.closing then
        return
      end
      local closed_id = tonumber(ev.match)
      if closed_id == state.wins.editor or closed_id == state.wins.results_body then
        vim.schedule(function()
          if state.open then
            M.hide()
          end
        end)
      elseif closed_id == state.wins.sidebar then
        state.wins.sidebar = nil
        state.sidebar_visible = false
        vim.schedule(function()
          if state.open then
            M.relayout()
          end
        end)
      elseif closed_id == state.wins.drawer then
        state.wins.drawer = nil
        state.drawer_visible = false
        vim.schedule(function()
          if state.open then
            M.relayout()
          end
        end)
      end
    end,
  })
end

---Open (or restore from minimized) the Floating Studio without disturbing background coding windows.
---@param opts table|nil { focus?: string }
function M.show(opts)
  opts = opts or {}
  local cur_win = vim.api.nvim_get_current_win()
  if not is_studio_win(cur_win) then
    state.prev_win = cur_win
  end

  if not state.open then
    local studio_cfg = config.options.ui.studio or {}
    if state.mode == nil then
      state.mode = studio_cfg.mode or "float"
    end
    state.open = true
    setup_autocmds()
  end

  M.relayout()

  local target = opts.focus or state.active_pane or "editor"
  if not M.get_win(target == "results" and "results_body" or target) then
    target = M.get_win("editor") and "editor" or (M.get_win("results_body") and "results" or "sidebar")
  end
  M.focus(target)
end

---Minimize the Floating Studio: closes ONLY float handles, preserving all buffers, tabs, results, and DB sessions.
function M.hide()
  if not state.open then
    return
  end
  state.closing = true
  state.open = false

  if state.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, state.augroup)
    state.augroup = nil
  end

  for _, name in ipairs({ "drawer", "results_header", "results_body", "editor", "sidebar", "backdrop" }) do
    close_win_safe(name)
  end

  state.closing = false

  if state.prev_win and vim.api.nvim_win_is_valid(state.prev_win) then
    pcall(vim.api.nvim_set_current_win, state.prev_win)
  end
end

---Toggle Floating Studio minimize / restore.
function M.toggle()
  if state.open then
    M.hide()
  else
    M.show()
  end
end

---Toggle between floating (~90%x88%) and maximized (~100%x96%) studio dimensions.
function M.toggle_maximize()
  if not state.open then
    M.show()
  end
  state.mode = (state.mode == "maximized") and "float" or "maximized"
  M.relayout()
end

---Zoom only the currently focused pane (e.g. full-screen Results or Editor) or restore 3-pane layout.
---@param pane string|nil
function M.toggle_zoom_pane(pane)
  if not state.open then
    return
  end
  local target = pane or state.active_pane
  if target == "drawer" then
    target = "results"
  end
  if state.zoomed_pane == target then
    state.zoomed_pane = nil
  else
    state.zoomed_pane = target
  end
  M.relayout()
  M.focus(target)
end

---Toggle left sidebar visibility inside the studio (<C-b>).
function M.toggle_sidebar()
  state.sidebar_visible = not state.sidebar_visible
  if state.zoomed_pane == "sidebar" and not state.sidebar_visible then
    state.zoomed_pane = nil
  end
  if state.open then
    M.relayout()
    if state.sidebar_visible then
      M.focus("sidebar")
    else
      M.focus("editor")
    end
  end
end

return M
