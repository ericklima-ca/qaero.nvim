local rpc = require("qaero.rpc.client")
local editor = require("qaero.editor")
local security = require("qaero.security")
local picker = require("qaero.ui.picker")
local icons = require("qaero.ui.icons")

local M = {}

local function one_line_preview(sql, max_len)
  max_len = max_len or 72
  local s = (sql or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #s > max_len then
    return s:sub(1, max_len - 1) .. "…"
  end
  return s
end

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

    picker.select(entries, {
      title = "Qaero Query History",
      initial_query = query or "",
      format_category = function(e)
        return e.profile_name or "?"
      end,
      format_item = function(e)
        local fav = e.is_favorite and (icons.get("star") .. " ") or ""
        local status = e.status == "ok" and icons.get("ok") or (e.status == "canceled" and icons.get("canceled") or icons.get("err"))
        local label = (e.title and e.title ~= "") and ("[" .. e.title .. "] ") or ""
        return string.format("%s%s %s%s", fav, status, label, one_line_preview(e.sql, 60))
      end,
      format_meta = function(e)
        local ts = (e.created_at or ""):sub(1, 16):gsub("T", " ")
        return string.format("%dms · %s", e.duration_ms or 0, ts)
      end,
    }, function(chosen)
      if not chosen then
        return
      end
      editor.open_scratch({
        profile = chosen.profile_name,
        sql = chosen.sql,
        title = (chosen.title and chosen.title ~= "") and chosen.title or string.format("history-%d", chosen.id or 0),
      })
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
