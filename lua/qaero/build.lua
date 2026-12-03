-- Cross-platform Go builder for qaero-engine (works identically on Windows, macOS, and Linux).
-- Invoked via `:QaeroBuild` or `lazy.nvim`'s `build = ":QaeroBuild"`.

local config = require("qaero.config")

local M = {}

---Build the local `qaero-engine` binary (`qaero-engine.exe` on Windows) with CGO_ENABLED=0.
---@return boolean ok, string message
function M.run()
  if vim.fn.executable("go") ~= 1 then
    local msg = "QaeroBuild: `go` toolchain not found on PATH (install Go 1.24+ from https://go.dev/dl/)."
    vim.notify(msg, vim.log.levels.ERROR)
    return false, msg
  end

  local root = config.plugin_root()
  local engine_dir = root .. "/engine"
  local bin_dir = root .. "/bin"
  vim.fn.mkdir(bin_dir, "p")

  local is_win = vim.fn.has("win32") == 1 or vim.fn.has("win64") == 1
  local out_path = bin_dir .. "/qaero-engine" .. (is_win and ".exe" or "")
  local version = vim.env.QAERO_VERSION or "0.1.0-dev"
  local build_date = os.date("!%Y-%m-%dT%H:%M:%SZ")
  local ldflags = string.format(
    "-s -w -X qaero.nvim/engine/internal/app.Version=%s -X qaero.nvim/engine/internal/app.BuildDate=%s",
    version,
    build_date
  )

  vim.notify("Qaero: Building " .. out_path .. "...", vim.log.levels.INFO)
  local res = vim.system({
    "go",
    "build",
    "-trimpath",
    "-ldflags",
    ldflags,
    "-o",
    out_path,
    "./cmd/qaero-engine",
  }, {
    cwd = engine_dir,
    env = { CGO_ENABLED = "0" },
    text = true,
  }):wait()

  if res.code ~= 0 then
    local err_txt = vim.trim((res.stderr or "") .. "\n" .. (res.stdout or ""))
    local msg = "QaeroBuild failed: " .. err_txt
    vim.notify(msg, vim.log.levels.ERROR)
    return false, msg
  end

  local msg = "Qaero: Built " .. out_path
  vim.notify(msg, vim.log.levels.INFO)
  return true, msg
end

return M
