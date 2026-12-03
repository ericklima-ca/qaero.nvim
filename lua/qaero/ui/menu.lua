-- Styled, keyboard-first interactive menus, contextual action popups, and executable cheat-sheets.
local config = require("qaero.config")
local theme = require("qaero.ui.theme")

local M = {}

local ns = vim.api.nvim_create_namespace("qaero_menu")

---@class QaeroMenuItem
---@field key string|nil        Display keycap / optional accelerator hotkey
---@field hotkey string|nil     Explicit single-key hotkey inside menu (defaults to single-char `key` when `bind_hotkeys` is true)
---@field label string          Action title
---@field desc string|nil       Optional right-hand description or shortcut note
---@field hl string|nil         Optional highlight group for label
---@field action fun()|nil      Callback executed when user presses <CR> or hotkey

---@class QaeroMenuSection
---@field title string
---@field items QaeroMenuItem[]

local function is_simple_hotkey(k)
  return type(k) == "string" and #k == 1 and k:match("^[%w%?%[%]]$") ~= nil
end

---Open a styled interactive menu or executable help cheat-sheet.
---Users can move with j/k/<Tab>, filter with `/`, press `<CR>` on any row to execute it,
---or press the item's highlighted accelerator key directly.
---@param opts table { title: string, subtitle?: string, footer?: string, sections: QaeroMenuSection[], bind_hotkeys?: boolean, width?: integer }
---@return integer, integer
function M.open(opts)
  opts = opts or {}
  local sections = opts.sections or {}
  local bind_hotkeys = opts.bind_hotkeys ~= false

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "qaero-menu"

  local win = nil
  local filter_text = ""
  local row_items = {} -- 1-based line -> QaeroMenuItem
  local selectable_lines = {}
  local active_hotkeys = {} -- lhs -> QaeroMenuItem

  local function close_win()
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
      win = nil
    end
  end

  local function run_item(item)
    if not item or not item.action then
      return
    end
    close_win()
    vim.schedule(function()
      item.action()
    end)
  end

  local function matches_filter(item, sec_title)
    if filter_text == "" then
      return true
    end
    local q = filter_text:lower()
    local hay = table.concat({
      sec_title or "",
      item.key or "",
      item.label or "",
      item.desc or "",
    }, " "):lower()
    return hay:find(q, 1, true) ~= nil
  end

  local function compute_lines()
    local lines = {}
    local hls = {}
    local virt_texts = {}
    row_items = {}
    selectable_lines = {}
    active_hotkeys = {}

    local function push(text, hl)
      local lnum = #lines
      lines[#lines + 1] = text
      if hl then
        hls[#hls + 1] = { line = lnum, col_start = 0, col_end = #text, hl = hl }
      end
      return lnum
    end

    if opts.subtitle and opts.subtitle ~= "" then
      push("  " .. opts.subtitle, "QaeroHint")
    end
    if filter_text ~= "" then
      push(string.format("  Filter: %q  (press / to edit, <BS> to clear)", filter_text), "QaeroTruncated")
    end

    -- Measure widest keycap for clean alignment
    local key_w = 4
    for _, sec in ipairs(sections) do
      for _, item in ipairs(sec.items or {}) do
        if item.key and #item.key > key_w then
          key_w = #item.key
        end
      end
    end
    key_w = math.min(key_w, 10)

    local total_shown = 0
    for sidx, sec in ipairs(sections) do
      local matched = {}
      for _, item in ipairs(sec.items or {}) do
        if matches_filter(item, sec.title) then
          matched[#matched + 1] = item
        end
      end
      if #matched > 0 then
        if #lines > 0 then
          push("")
        end
        local title_line = "  " .. (sec.title or "Actions")
        push(title_line, "QaeroSection")

        for _, item in ipairs(matched) do
          total_shown = total_shown + 1
          local key_str = item.key or "•"
          local pad_key = key_str .. string.rep(" ", math.max(0, key_w - #key_str))
          local keycap = string.format("[%s]", pad_key)
          local label = item.label or ""
          local line = string.format("    %s  %s", keycap, label)
          local lnum = #lines
          lines[#lines + 1] = line

          -- Highlight keycap and label distinctly
          hls[#hls + 1] = {
            line = lnum,
            col_start = 4,
            col_end = 4 + #keycap,
            hl = "QaeroKeycap",
          }
          if item.hl then
            local ls = 4 + #keycap + 2
            hls[#hls + 1] = {
              line = lnum,
              col_start = ls,
              col_end = ls + #label,
              hl = item.hl,
            }
          end
          if item.desc and item.desc ~= "" then
            virt_texts[#virt_texts + 1] = {
              line = lnum,
              text = item.desc,
            }
          end

          row_items[#lines] = item
          selectable_lines[#selectable_lines + 1] = #lines

          if bind_hotkeys and item.action then
            local hk = item.hotkey
            if hk == nil and is_simple_hotkey(item.key) then
              hk = item.key
            end
            if hk and hk ~= "j" and hk ~= "k" and hk ~= "q" and hk ~= "/" and hk ~= "?" and not active_hotkeys[hk] then
              active_hotkeys[hk] = item
            end
          end
        end
      end
      local _ = sidx
    end

    if total_shown == 0 then
      push("")
      push("  No matching actions. Press <BS> to clear filter.", "Comment")
    end

    push("")
    return lines, hls, virt_texts
  end

  local width = opts.width or 66
  width = math.min(math.floor(vim.o.columns * 0.85), math.max(48, width))

  local bound_hotkeys = {}

  local function rebind_hotkeys()
    for lhs, _ in pairs(bound_hotkeys) do
      pcall(vim.keymap.del, "n", lhs, { buffer = buf })
    end
    bound_hotkeys = {}
    for lhs, item in pairs(active_hotkeys) do
      bound_hotkeys[lhs] = true
      vim.keymap.set("n", lhs, function()
        run_item(item)
      end, { buffer = buf, silent = true, nowait = true, desc = item.label })
    end
  end

  local function render()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local lines, hls, virt_texts = compute_lines()

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false

    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, h in ipairs(hls) do
      pcall(vim.api.nvim_buf_add_highlight, buf, ns, h.hl, h.line, h.col_start, h.col_end)
    end
    for _, vt in ipairs(virt_texts) do
      pcall(vim.api.nvim_buf_set_extmark, buf, ns, vt.line, 0, {
        virt_text = { { "  " .. vt.text, "QaeroHint" } },
        virt_text_pos = "right_align",
      })
    end

    rebind_hotkeys()

    if win and vim.api.nvim_win_is_valid(win) then
      local max_h = math.floor(vim.o.lines * 0.78)
      local height = math.min(max_h, math.max(8, #lines))
      pcall(vim.api.nvim_win_set_height, win, height)
      pcall(vim.api.nvim_win_set_config, win, {
        relative = "editor",
        width = width,
        height = height,
        row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1),
        col = math.max(1, math.floor((vim.o.columns - width) / 2)),
      })
      if #selectable_lines > 0 then
        local cur = vim.api.nvim_win_get_cursor(win)[1]
        if not row_items[cur] then
          pcall(vim.api.nvim_win_set_cursor, win, { selectable_lines[1], 4 })
        end
      end
    end
  end

  local function move_selection(delta)
    if #selectable_lines == 0 or not win or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local cur = vim.api.nvim_win_get_cursor(win)[1]
    local idx = 1
    for i, l in ipairs(selectable_lines) do
      if l == cur then
        idx = i
        break
      elseif l > cur then
        idx = delta > 0 and i or math.max(1, i - 1)
        vim.api.nvim_win_set_cursor(win, { selectable_lines[idx], 4 })
        return
      end
    end
    local next_idx = ((idx - 1 + delta) % #selectable_lines) + 1
    vim.api.nvim_win_set_cursor(win, { selectable_lines[next_idx], 4 })
  end

  local initial_lines = compute_lines()
  local init_h = math.min(math.floor(vim.o.lines * 0.78), math.max(8, #initial_lines))

  local win_opts = {
    relative = "editor",
    width = width,
    height = init_h,
    row = math.max(1, math.floor((vim.o.lines - init_h) / 2) - 1),
    col = math.max(1, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = theme.border_style(),
    zindex = 60,
    title = " " .. (opts.title or "Qaero") .. " ",
    title_pos = "center",
    footer = " " .. (opts.footer or "<CR> Run  ·  j/k Move  ·  / Filter  ·  q Close") .. " ",
    footer_pos = "center",
  }

  win = vim.api.nvim_open_win(buf, true, win_opts)
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.wo[win].winhighlight = theme.winhighlight(true)

  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
  end

  map("<CR>", function()
    local line = vim.api.nvim_win_get_cursor(win)[1]
    run_item(row_items[line])
  end, "Execute selected action")
  map("j", function()
    move_selection(1)
  end, "Next action")
  map("<Down>", function()
    move_selection(1)
  end, "Next action")
  map("<Tab>", function()
    move_selection(1)
  end, "Next action")
  map("k", function()
    move_selection(-1)
  end, "Previous action")
  map("<Up>", function()
    move_selection(-1)
  end, "Previous action")
  map("<S-Tab>", function()
    move_selection(-1)
  end, "Previous action")
  map("/", function()
    vim.ui.input({ prompt = "Filter menu: ", default = filter_text }, function(val)
      if val ~= nil then
        filter_text = val
        render()
      end
    end)
  end, "Filter menu items")
  map("<BS>", function()
    if filter_text ~= "" then
      filter_text = ""
      render()
    end
  end, "Clear filter")
  map("q", close_win, "Close menu")
  map("<Esc>", close_win, "Close menu")
  map("<LeftMouse>", function()
    local m = vim.fn.getmousepos()
    if m and m.winid == win and m.line and row_items[m.line] then
      pcall(vim.api.nvim_win_set_cursor, win, { m.line, 4 })
    end
  end, "Select menu item")
  map("<2-LeftMouse>", function()
    local m = vim.fn.getmousepos()
    if m and m.winid == win and m.line and row_items[m.line] then
      run_item(row_items[m.line])
    end
  end, "Run menu item")

  render()
  return buf, win
end

---Open a compact contextual action popup for a specific item (table, connection, result cell, etc.).
---@param title string
---@param items QaeroMenuItem[]
---@param subtitle string|nil
function M.open_actions(title, items, subtitle)
  return M.open({
    title = title,
    subtitle = subtitle,
    width = 58,
    bind_hotkeys = true,
    footer = "<CR> or hotkey to run  ·  q Close",
    sections = {
      { title = "Actions", items = items },
    },
  })
end

---Open a styled interactive help cheat-sheet where pressing <CR> (or hotkey) executes the action.
---@param title string
---@param sections QaeroMenuSection[]
---@param subtitle string|nil
function M.show_help(title, sections, subtitle)
  return M.open({
    title = title,
    subtitle = subtitle or "Press <CR> on any action to execute it, or press its key directly.",
    width = 68,
    bind_hotkeys = true,
    footer = "<CR> Run action  ·  / Filter  ·  q / <Esc> Close",
    sections = sections,
  })
end

---Open the main global Qaero Command Menu (:QaeroMenu / <leader>dm).
function M.open_main_menu()
  local connections = require("qaero.connections")
  local store = require("qaero.connections.store")
  local cur_buf = vim.api.nvim_get_current_buf()
  local cur_ctx = connections.format_context(cur_buf)
  local active_cnt = #connections.list_active()
  local total_cnt = #connections.list_configured()

  local subtitle = string.format(
    "Active: %d/%d profiles  ·  Current buffer: %s",
    active_cnt,
    total_cnt,
    cur_ctx
  )

  local conn_items = {
    {
      key = "c",
      label = "Manage Connections Dashboard",
      desc = ":QaeroConnections",
      hl = "QaeroConnected",
      action = function()
        require("qaero.connections.manager").open({ bind_buf = cur_buf })
      end,
    },
    {
      key = "a",
      label = "Add New Connection (Modal / URL / .env)",
      desc = ":QaeroAddConnection",
      action = function()
        connections.add_interactive({ bind_buf = (vim.bo[cur_buf].filetype == "sql") and cur_buf or nil })
      end,
    },
    {
      key = "e",
      label = "Edit Existing Connection",
      desc = ":QaeroEditConnection",
      action = function()
        connections.edit_interactive()
      end,
    },
    {
      key = "u",
      label = "Quick-Connect URL / SQLite File (Session Only)",
      desc = "Ephemeral",
      action = function()
        require("qaero.connections.manager").quick_connect_prompt(cur_buf)
      end,
    },
  }

  local ps = store.project_status()
  if ps and ps.found and not ps.trusted then
    conn_items[#conn_items + 1] = {
      key = "T",
      label = string.format("Trust Project .qaero.json (%d profile(s))", #(ps.profile_names or {})),
      desc = ":QaeroTrustProject",
      hl = "QaeroUncertain",
      action = function()
        store.prompt_trust_project()
      end,
    }
  end

  return M.open({
    title = "Qaero Command Menu",
    subtitle = subtitle,
    width = 70,
    bind_hotkeys = true,
    sections = {
      { title = "Connections", items = conn_items },
      {
        title = "Floating Studio & Tabs",
        items = {
          {
            key = "w",
            label = "Toggle / Minimize Floating SQL Studio",
            desc = ":Qaero / <M-d>",
            hl = "QaeroConnected",
            action = function()
              require("qaero.ui.workspace").toggle()
            end,
          },
          {
            key = "z",
            label = "Maximize / Restore Floating Studio",
            desc = ":QaeroMaximize",
            action = function()
              require("qaero.ui.workspace").toggle_maximize()
            end,
          },
          {
            key = "Z",
            label = "Zoom Active Studio Pane",
            desc = ":QaeroZoom",
            action = function()
              require("qaero.ui.workspace").toggle_zoom()
            end,
          },
          {
            key = "n",
            label = "New SQL Query Tab",
            desc = ":QaeroTabNew",
            action = function()
              require("qaero.editor").open_scratch()
            end,
          },
          {
            key = "R",
            label = "Rename Current Query Tab",
            desc = ":QaeroTabRename",
            action = function()
              require("qaero.editor.tabs").rename_tab()
            end,
          },
          {
            key = "S",
            label = "Star / Save Current Tab to Saved Queries",
            desc = ":QaeroTabStar",
            action = function()
              require("qaero.editor.tabs").toggle_star()
            end,
          },
          {
            key = "s",
            label = "Toggle Sidebar (Catalog / History / Saved)",
            desc = ":QaeroExplorer",
            action = function()
              require("qaero.explorer").toggle()
            end,
          },
          {
            key = "t",
            label = "Find Table / View",
            desc = ":QaeroFindTable",
            action = function()
              require("qaero.explorer").find_table("")
            end,
          },
          {
            key = "r",
            label = "Focus Output / Results Pane",
            desc = ":QaeroResults",
            action = function()
              require("qaero.results").open(true)
            end,
          },
        },
      },
      {
        title = "Query, History & Export",
        items = {
          {
            key = "f",
            label = "Run Current SQL Statement",
            desc = ":QaeroQuery",
            action = function()
              require("qaero.editor").execute_current({})
            end,
          },
          {
            key = "h",
            label = "Search Local Query History",
            desc = ":QaeroHistory",
            action = function()
              require("qaero.history").search("")
            end,
          },
          {
            key = "p",
            label = "Explain Current Query",
            desc = ":QaeroExplain",
            action = function()
              require("qaero.editor").explain({})
            end,
          },
          {
            key = "o",
            label = "Export Results (CSV / TSV / JSON / Markdown)",
            desc = ":QaeroExport",
            action = function()
              require("qaero.transfer").export_interactive()
            end,
          },
          {
            key = "x",
            label = "Cancel Active Query or Export",
            desc = ":QaeroCancel",
            hl = "QaeroTruncated",
            action = function()
              require("qaero.editor").cancel()
            end,
          },
          {
            key = "H",
            label = "Run Health Diagnostics",
            desc = ":checkhealth qaero",
            action = function()
              vim.cmd("checkhealth qaero")
            end,
          },
        },
      },
    },
  })
end

return M
