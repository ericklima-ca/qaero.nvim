-- Optional blink.cmp source adapter for qaero.nvim (zero hard dependency).
-- Reuses qaero's existing cached schema candidate builder (`qaero.integrations.cmp`).

local cmp_src = require("qaero.integrations.cmp")

local M = {}

function M.new()
  return setmetatable({}, { __index = M })
end

function M:enabled()
  local buf = vim.api.nvim_get_current_buf()
  return vim.bo[buf].filetype == "sql"
end

function M:get_trigger_characters()
  return { ".", " " }
end

function M:get_completions(ctx, callback)
  local buf = ctx.bufnr or vim.api.nvim_get_current_buf()
  local line = ctx.line or ""
  local col = (ctx.cursor and ctx.cursor[2]) or #line
  local before = line:sub(1, col)
  local all_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local full_sql = table.concat(all_lines, "\n")

  local connections = require("qaero.connections")
  local prof = connections.get_buffer_profile(buf)
  if not prof then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = {} })
    return
  end
  local entry = connections.get_active(prof)
  if not entry or entry.state ~= "connected" then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = {} })
    return
  end

  local src = cmp_src.new()
  src:complete({
    context = {
      bufnr = buf,
      cursor_before_line = before,
    },
  }, function(res)
    local items = (res and res.items) or {}
    callback({
      is_incomplete_forward = false,
      is_incomplete_backward = false,
      items = items,
    })
  end)
  local _ = full_sql
end

return M
