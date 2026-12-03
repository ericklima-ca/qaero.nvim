-- Optional Which-Key integration for qaero.nvim (zero hard dependency).
local M = {}

function M.is_available()
  local ok, wk = pcall(require, "which-key")
  return ok and type(wk) == "table" and (type(wk.add) == "function" or type(wk.register) == "function")
end

---Register contextual Qaero keymap groups with which-key if installed.
function M.register()
  local ok, wk = pcall(require, "which-key")
  if not ok or type(wk) ~= "table" then
    return false
  end
  if type(wk.add) == "function" then
    pcall(wk.add, {
      { "<leader>d", group = "database (Qaero)" },
    })
    return true
  elseif type(wk.register) == "function" then
    pcall(wk.register, {
      ["<leader>d"] = { name = "+database (Qaero)" },
    })
    return true
  end
  return false
end

return M
