-- Lazy entry point for qaero.nvim.
-- Registers user commands without loading engine code or spawning subprocesses on startup.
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

cmd("Qaero", "toggle", { desc = "Toggle / minimize Qaero SQL Studio" })
cmd("QaeroDashboard", "dashboard", { desc = "Open Qaero Connection Dashboard" })
cmd("QaeroActions", "actions", { desc = "Open searchable Qaero Contextual Action Palette" })
cmd("QaeroLayout", "layout", {
  nargs = "?",
  complete = function()
    return { "studio", "editor", "data", "side_by_side", "compare", "floating", "docked" }
  end,
  desc = "Switch Qaero Studio layout or presentation (floating/docked)",
})
cmd("QaeroPin", "pin", { desc = "Pin current query result snapshot in memory" })
cmd("QaeroCompare", "compare", { desc = "Compare two pinned result snapshots side by side" })
cmd("QaeroInspect", "inspect", { desc = "Inspect selected result record in Record Inspector" })
cmd("QaeroMaximize", "maximize", { desc = "Maximize / restore Qaero Floating Studio" })
cmd("QaeroZoom", "zoom", {
  nargs = "?",
  complete = function()
    return { "editor", "results", "sidebar" }
  end,
  desc = "Zoom active or specified Qaero studio pane",
})
cmd("QaeroSidebar", "sidebar", { desc = "Toggle Qaero sidebar inside studio" })
cmd("QaeroOpenFile", "open_file", { desc = "Open current SQL file inside a Qaero studio tab" })
cmd("QaeroTabNew", "tab_new", { nargs = "?", desc = "Create a new persisted SQL query tab" })
cmd("QaeroTabClose", "tab_close", { desc = "Close the current SQL query tab" })
cmd("QaeroTabRename", "tab_rename", { nargs = "?", desc = "Rename the current SQL query tab" })
cmd("QaeroTabNext", "tab_next", { desc = "Switch to next SQL query tab" })
cmd("QaeroTabPrev", "tab_prev", { desc = "Switch to previous SQL query tab" })
cmd("QaeroTabStar", "tab_star", { desc = "Star / save current SQL query tab to Saved" })
cmd("QaeroMenu", "menu", { desc = "Open Qaero interactive command menu" })
cmd("QaeroHelp", "help", { desc = "Open Qaero interactive command menu & help" })
cmd("QaeroConnections", "connections", { desc = "Open Qaero Connections Manager Dashboard" })
cmd("QaeroConnect", "connect", {
  nargs = "?",
  complete = function()
    return require("qaero.commands").complete_profiles()
  end,
  desc = "Select/connect a profile or quick-connect a postgres://, sqlite://, or .db path",
})
cmd("QaeroAddConnection", "add_connection", {
  desc = "Open interactive connection modal to register a new database",
})
cmd("QaeroEditConnection", "edit_connection", {
  nargs = "?",
  complete = function()
    return require("qaero.commands").complete_profiles()
  end,
  desc = "Edit a saved database connection profile",
})
cmd("QaeroDeleteConnection", "delete_connection", {
  nargs = "?",
  complete = function()
    return require("qaero.commands").complete_profiles()
  end,
  desc = "Delete a saved database connection profile",
})
cmd("QaeroTrustProject", "trust_project", {
  desc = "Inspect and approve project-local .qaero.json profiles",
})
cmd("QaeroDisconnect", "disconnect", {
  nargs = "?",
  complete = function()
    return require("qaero.commands").complete_active_profiles()
  end,
  desc = "Disconnect a database profile",
})
cmd("QaeroTestConnection", "test_connection", {
  nargs = "?",
  complete = function()
    return require("qaero.commands").complete_profiles()
  end,
  desc = "Test connectivity for a database profile",
})
cmd("QaeroQuery", "query", {
  range = true,
  desc = "Execute current SQL statement or visual selection",
})
cmd("QaeroQueryAll", "query_all", { desc = "Execute all statements in the current SQL buffer" })
cmd("QaeroScratch", "scratch", {
  nargs = "?",
  complete = function()
    return require("qaero.commands").complete_profiles()
  end,
  desc = "Open an SQL scratchpad bound to a connection",
})
cmd("QaeroExplorer", "explorer", { desc = "Toggle Qaero schema explorer" })
cmd("QaeroFindTable", "find_table", { nargs = "?", desc = "Find and browse a table or view" })
cmd("QaeroResults", "results", { desc = "Open or focus Qaero results buffer" })
cmd("QaeroHistory", "history", { nargs = "?", desc = "Search local query history" })
cmd("QaeroExport", "export", {
  nargs = "?",
  complete = function()
    return { "csv", "tsv", "json", "markdown" }
  end,
  desc = "Export query results (CSV, TSV, JSON, Markdown)",
})
cmd("QaeroExplain", "explain", {
  bang = true,
  range = true,
  desc = "Explain current query (use :QaeroExplain! for EXPLAIN ANALYZE)",
})
cmd("QaeroCancel", "cancel", { desc = "Cancel active query or export" })
cmd("QaeroBuild", "build", { desc = "Build qaero-engine binary cross-platform (Windows/macOS/Linux)" })
