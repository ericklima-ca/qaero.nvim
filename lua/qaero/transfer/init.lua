local rpc = require("qaero.rpc.client")
local results = require("qaero.results")
local security = require("qaero.security")

local M = {}

local active_export = nil

---Return the currently running streaming export_id (if any).
---@return string|nil
function M.active_export_id()
  return active_export
end

rpc.on_notification("export.progress", function(ev)
  if not ev or not ev.export_id then
    return
  end
  vim.schedule(function()
    if ev.state == "completed" then
      if active_export == ev.export_id then
        active_export = nil
      end
      vim.notify(
        string.format(
          "Qaero Export completed: %s (%d rows · %d bytes · %d ms)",
          ev.file_path or "",
          ev.rows_exported or 0,
          ev.bytes_written or 0,
          ev.elapsed_ms or 0
        ),
        vim.log.levels.INFO
      )
    elseif ev.state == "canceled" then
      if active_export == ev.export_id then
        active_export = nil
      end
      vim.notify(
        string.format("Qaero Export canceled after %d rows.", ev.rows_exported or 0),
        vim.log.levels.WARN
      )
    elseif ev.state == "error" then
      if active_export == ev.export_id then
        active_export = nil
      end
      vim.notify("Qaero Export error: " .. security.redact(ev.error or "failed"), vim.log.levels.ERROR)
    end
  end)
end)

---Cancel any active streaming export.
function M.cancel_active()
  if not active_export then
    return
  end
  local id = active_export
  rpc.request("export.cancel", { export_id = id }, function(err)
    if err then
      vim.notify("Qaero: Failed to cancel export: " .. security.redact(err.message or ""), vim.log.levels.WARN)
    else
      active_export = nil
      vim.notify("Qaero: Export cancellation requested.", vim.log.levels.INFO)
    end
  end)
end

local function format_ext(fmt)
  if fmt == "markdown" then
    return "md"
  end
  return fmt
end

---Export currently loaded rows directly to file, clipboard, or new buffer.
---@param format string
---@param destination string "file" | "clipboard" | "buffer"
---@param file_path string|nil
---@param cb fun(err, res)|nil
function M.export_loaded(format, destination, file_path, cb)
  local rs = results.current_result_set()
  if not rs or not rs.columns or #rs.columns == 0 then
    local err = { code = -32010, message = "no tabular results loaded to export" }
    if cb then
      cb(err, nil)
    else
      vim.notify("Qaero: " .. err.message, vim.log.levels.WARN)
    end
    return
  end

  local rpc_dest = destination == "file" and "file" or "content"
  rpc.request("export.start", {
    mode = "loaded",
    format = format,
    destination = rpc_dest,
    file_path = file_path,
    pretty_json = true,
    columns = rs.columns,
    rows = rs.rows or {},
  }, function(err, res)
    if err then
      if cb then
        cb(err, nil)
      else
        vim.notify("Qaero Export failed: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
      end
      return
    end

    if destination == "clipboard" then
      local content = res.content or ""
      vim.fn.setreg('"', content)
      pcall(vim.fn.setreg, "+", content)
      vim.notify(
        string.format("Qaero: Copied %d loaded rows (%s) to clipboard.", res.rows_exported or 0, format:upper()),
        vim.log.levels.INFO
      )
    elseif destination == "buffer" then
      local buf = vim.api.nvim_create_buf(true, true)
      vim.bo[buf].buftype = "nofile"
      vim.bo[buf].swapfile = false
      if format == "json" or format == "markdown" or format == "csv" then
        vim.bo[buf].filetype = format
      end
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(res.content or "", "\n", { plain = true }))
      vim.cmd("vsplit")
      vim.api.nvim_win_set_buf(0, buf)
    else
      vim.notify(
        string.format(
          "Qaero: Exported %d loaded rows to %s (%d bytes).",
          res.rows_exported or 0,
          res.file_path or file_path or "",
          res.bytes_written or 0
        ),
        vim.log.levels.INFO
      )
    end

    if cb then
      cb(nil, res)
    end
  end)
end

---Start a full streaming export directly from the database (bypasses display limit).
---@param format string
---@param file_path string
---@param cb fun(err, res)|nil
function M.export_stream(format, file_path, cb)
  local st = results.get_state()
  local rs = results.current_result_set()
  local sql = (rs and rs.statement_sql and rs.statement_sql ~= "") and rs.statement_sql or st.source_sql
  if not st.connection_id or not sql or sql == "" then
    local err = { code = -32010, message = "no active query/connection available for streaming export" }
    if cb then
      cb(err, nil)
    else
      vim.notify("Qaero: " .. err.message, vim.log.levels.WARN)
    end
    return
  end

  rpc.request("export.start", {
    mode = "stream",
    format = format,
    destination = "file",
    file_path = file_path,
    pretty_json = false,
    connection_id = st.connection_id,
    sql = sql,
  }, function(err, res)
    if err then
      if cb then
        cb(err, nil)
      else
        vim.notify("Qaero Stream Export failed: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
      end
      return
    end
    active_export = res.export_id
    vim.notify(
      string.format("Qaero: Streaming full %s export to %s (cancel with :QaeroCancel)...", format:upper(), file_path),
      vim.log.levels.INFO
    )
    if cb then
      cb(nil, res)
    end
  end)
end

---Interactive :QaeroExport flow that distinguishes loaded rows vs full streaming export.
---@param format_arg string|nil
function M.export_interactive(format_arg)
  local rs = results.current_result_set()
  if not rs or not rs.columns or #rs.columns == 0 then
    vim.notify("Qaero: No query results available to export.", vim.log.levels.WARN)
    return
  end

  local pick_scope = function(fmt)
    local loaded_count = #(rs.rows or {})
    local partial_note = (rs.truncated or rs.has_more) and " (INCOMPLETE / partial)" or " (complete)"
    local scopes = {
      {
        id = "loaded_file",
        label = string.format("Loaded rows (%d)%s -> File", loaded_count, partial_note),
      },
      {
        id = "loaded_clipboard",
        label = string.format("Loaded rows (%d)%s -> Clipboard", loaded_count, partial_note),
      },
      {
        id = "loaded_buffer",
        label = string.format("Loaded rows (%d)%s -> New buffer", loaded_count, partial_note),
      },
      {
        id = "stream_file",
        label = "Full streaming export (re-runs query, bypasses display limit) -> File",
      },
    }

    require("qaero.ui.picker").select_native(scopes, {
      title = string.format("Export (%s)", fmt:upper()),
      format_item = function(item)
        return item.label
      end,
    }, function(chosen)
      if not chosen then
        return
      end
      if chosen.id == "loaded_clipboard" then
        M.export_loaded(fmt, "clipboard")
        return
      end
      if chosen.id == "loaded_buffer" then
        M.export_loaded(fmt, "buffer")
        return
      end
      local default_name = string.format("qaero_export_%s.%s", os.date("%Y%m%d_%H%M%S"), format_ext(fmt))
      require("qaero.ui.components").input({ title = "Export file path", default = default_name }, function(path)
        if not path or vim.trim(path) == "" then
          return
        end
        local expanded = vim.fn.expand(vim.trim(path))
        if chosen.id == "stream_file" then
          M.export_stream(fmt, expanded)
        else
          M.export_loaded(fmt, "file", expanded)
        end
      end)
    end)
  end

  if format_arg and format_arg ~= "" then
    pick_scope(format_arg:lower())
    return
  end

  require("qaero.ui.picker").select_native({ "csv", "tsv", "json", "markdown" }, {
    title = "Select Export Format",
  }, function(fmt)
    if fmt then
      pick_scope(fmt)
    end
  end)
end

return M
