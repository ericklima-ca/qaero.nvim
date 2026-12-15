-- Lazy entry point for qaero.nvim.
-- Registers the 7 global user commands without loading engine code or spawning subprocesses on startup.
if vim.g.loaded_qaero then
  return
end
vim.g.loaded_qaero = 1

if vim.fn.has("nvim-0.11") == 0 then
  vim.notify("qaero.nvim requires Neovim 0.11 or newer", vim.log.levels.WARN)
  return
end

local function cmd(name, action, opts)
  opts = opts or {}
  vim.api.nvim_create_user_command(name, function(args)
    require("qaero.commands").dispatch(action, args)
  end, opts)
end

cmd("Qaero", "toggle", { desc = "Open or toggle Qaero SQL Studio workspace" })
cmd("QaeroActions", "actions", { desc = "Open searchable Qaero Contextual Action Palette" })
cmd("QaeroConnect", "connect", {
  nargs = "?",
  complete = function()
    return require("qaero.commands").complete_profiles()
  end,
  desc = "Connect a profile or quick-connect postgres://, sqlite://, .db path, or :memory:",
})
cmd("QaeroQuery", "query", {
  nargs = "?",
  range = true,
  complete = function()
    return { "all" }
  end,
  desc = "Execute current SQL statement, visual selection, or full buffer (:QaeroQuery all)",
})
cmd("QaeroExplain", "explain", {
  bang = true,
  range = true,
  desc = "Explain current query (use :QaeroExplain! for EXPLAIN ANALYZE)",
})
cmd("QaeroCancel", "cancel", { desc = "Cancel active query or streaming export" })
cmd("QaeroBuild", "build", { desc = "Build qaero-engine binary cross-platform (Windows/macOS/Linux)" })
