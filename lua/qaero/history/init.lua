local rpc = require("qaero.rpc.client")
local editor = require("qaero.editor")
local security = require("qaero.security")
local picker = require("qaero.ui.picker")
local summary = require("qaero.history.summary")

local M = {}

---Search local query history and reopen the selected entry in a bound SQL scratchpad.
---@param query string|nil
---@param opts table|nil { profile_name?: string, favorites_only?: boolean, limit?: integer }
function M.search(query, opts)
  opts = opts or {}
  rpc.request("history.search", {
    query = query or "",
    profile_name = opts.profile_name or "",
    favorites_only = opts.favorites_only == true,
    limit = opts.limit or 100,
  }, function(err, res)
    if err then
      vim.notify("Qaero history error: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
      return
    end
    if not res.enabled then
      vim.notify("Qaero: Local query history is disabled.", vim.log.levels.INFO)
      return
    end
    local entries = res.entries or {}
    if #entries == 0 then
      vim.notify("Qaero: No matching history entries.", vim.log.levels.INFO)
      return
    end

    local items = {}
    for _, entry in ipairs(entries) do
      local title, preview = summary.sql(entry.sql)
      items[#items + 1] = {
        entry = entry,
        title = entry.title and entry.title ~= "" and entry.title or title,
        category = entry.profile_name or "",
        description = entry.status == "error" and entry.error_summary or preview,
        meta = summary.execution(entry),
      }
    end
    picker.select(items, {
      title = "Qaero Query History",
      rich = true,
      initial_query = query or "",
      placeholder = "Search history...",
      format_icon = function(it) return summary.status(it.entry.status, it.entry.is_favorite) end,
    }, function(chosen)
      if not chosen then
        return
      end
      if opts.before_open then opts.before_open() end
      local entry = chosen.entry
      editor.open_scratch({ profile = entry.profile_name, sql = entry.sql, title = "History · " .. chosen.title })
    end)
  end)
end

---Toggle favorite flag on a history entry.
---@param id integer
---@param favorite boolean
---@param title string|nil
---@param tags string|nil
---@param cb fun(err, res)|nil
function M.set_favorite(id, favorite, title, tags, cb)
  rpc.request("history.favorite", {
    id = id,
    favorite = favorite == true,
    title = title or "",
    tags = tags or "",
  }, function(err, res)
    if cb then
      cb(err, res)
    elseif err then
      vim.notify("Qaero: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
    else
      vim.notify("Qaero: Updated favorite status.", vim.log.levels.INFO)
    end
  end)
end

---Clear local history (optionally keeping favorites).
---@param opts table|nil { profile_name?: string, keep_favorites?: boolean }
---@param cb fun(err, res)|nil
function M.clear(opts, cb)
  opts = opts or {}
  rpc.request("history.clear", {
    profile_name = opts.profile_name or "",
    keep_favorites = opts.keep_favorites ~= false,
  }, function(err, res)
    if cb then
      cb(err, res)
    elseif err then
      vim.notify("Qaero: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
    else
      vim.notify(string.format("Qaero: Cleared %d history entries.", (res and res.deleted) or 0), vim.log.levels.INFO)
    end
  end)
end

return M
