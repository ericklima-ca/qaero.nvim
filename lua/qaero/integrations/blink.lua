-- Optional blink.cmp source adapter for qaero.nvim (zero hard dependency).
-- Shares the completion logic and metadata cache with nvim-cmp.

local cmp_src = require("qaero.integrations.cmp")

local M = {}

function M.new()
  return setmetatable({}, { __index = M })
end

function M:enabled()
  return cmp_src.is_available(vim.api.nvim_get_current_buf())
end

function M:get_trigger_characters()
  return { ".", " " }
end

function M:get_completions(ctx, callback)
  local buf = ctx.bufnr or vim.api.nvim_get_current_buf()
  cmp_src.complete(buf, ctx.cursor[1] - 1, ctx.line, ctx.cursor[2], function(items, incomplete, filtered)
    callback({
      is_incomplete_forward = incomplete,
      is_incomplete_backward = filtered,
      items = items,
    })
  end)
end

return M
