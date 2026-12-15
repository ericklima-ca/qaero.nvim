local config = require("qaero.config")
local rpc = require("qaero.rpc.client")
local connections = require("qaero.connections")
local results = require("qaero.results")
local security = require("qaero.security")
local gutter = require("qaero.editor.gutter")

local M = {}

local diag_ns = vim.api.nvim_create_namespace("qaero_sql_diagnostics")
local scratch_counter = 0
local active_query_id = nil

---Return the most recently started active query_id (if any).
---@return string|nil
function M.active_query_id()
  return active_query_id
end

local function update_sql_winbar(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local layout = require("qaero.ui.layout")
  local editor_win = layout.get_win("editor")
  local ctx = connections.format_context(buf)
  vim.b[buf].qaero_has_winbar = true
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) == buf and win ~= editor_win then
      vim.wo[win].winbar = " SQL · " .. ctx .. " "
    end
  end
  if layout.is_open() then
    require("qaero.editor.tabs").update_chrome()
  end
end

connections.on_change(function()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_valid(buf)
      and (vim.b[buf].qaero_scratch or vim.b[buf].qaero_connection ~= nil or vim.b[buf].qaero_has_winbar)
    then
      update_sql_winbar(buf)
    end
  end
end)

---Open a new SQL scratchpad buffer (or new Studio tab when Floating Studio is open).
---Uses standard `filetype = "sql"` so Copilot, Treesitter, and nvim-cmp work automatically.
---@param opts table|nil { profile?: string, schema?: string, sql?: string, title?: string, force_split?: boolean }
---@return integer
function M.open_scratch(opts)
  opts = opts or {}
  local layout = require("qaero.ui.layout")
  if layout.is_open() then
    if not opts.force_split then
      local tab = require("qaero.editor.tabs").new_tab(opts)
      layout.focus("editor")
      return tab.buf
    end
    -- Minimize SQL Studio before opening a standalone scratchpad split so we never
    -- overwrite a Studio floating pane window with an untracked buffer.
    require("qaero.ui.workspace").hide()
  end

  local profile = opts.profile or connections.get_buffer_profile(0) or connections.get_default_profile()

  scratch_counter = scratch_counter + 1
  local buf = vim.api.nvim_create_buf(true, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "sql"
  vim.b[buf].qaero_scratch = true

  local label = opts.title or string.format("scratch-%d", scratch_counter)
  pcall(vim.api.nvim_buf_set_name, buf, string.format("qaero://%s/%s.sql", profile or "unbound", label))

  if profile then
    connections.bind_buffer(buf, profile, opts.schema)
  end

  local initial_lines = {}
  if opts.sql and opts.sql ~= "" then
    initial_lines = vim.split(opts.sql, "\n", { plain = true })
  else
    local hdr = "-- Qaero SQL Scratchpad (run :QaeroConnect to bind a profile)"
    if profile then
      local entry = connections.get_active(profile)
      local cfg = connections.get_profile_config(profile) or {}
      local drv = (entry and entry.summary and entry.summary.driver) or cfg.driver or ((cfg.path and cfg.path ~= "") and "sqlite" or "postgres")
      local db = (entry and entry.summary and entry.summary.database) or cfg.database or cfg.path
      if drv == "sqlite" or drv == "sqlite3" then
        hdr = string.format("-- Profile: %s | SQLite: %s", profile, db or ":memory:")
      elseif db and db ~= "" then
        hdr = string.format("-- Profile: %s | Database: %s  (use `schema.table`, e.g. `public.table_name`)", profile, db)
      else
        hdr = string.format("-- Profile: %s  (use `schema.table`, e.g. `public.table_name`)", profile)
      end
    end
    initial_lines = {
      hdr,
      "",
    }
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, initial_lines)
  gutter.attach(buf)

  -- Open in a normal editing window (avoid replacing explorer/results windows).
  local cur_ft = vim.bo[vim.api.nvim_get_current_buf()].filetype
  if cur_ft == "qaero-explorer" or cur_ft == "qaero-results" then
    local target_win = nil
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      local b = vim.api.nvim_win_get_buf(w)
      local ft = vim.bo[b].filetype
      if ft ~= "qaero-explorer" and ft ~= "qaero-results" then
        target_win = w
        break
      end
    end
    if target_win then
      vim.api.nvim_set_current_win(target_win)
    else
      vim.cmd("vsplit")
    end
  end

  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { #initial_lines, 0 })
  update_sql_winbar(buf)
  return buf
end

---Extract SQL text for an explicit range (supporting both linewise and charwise visual selections).
---@param buf integer
---@param line1 integer 1-based start line
---@param line2 integer 1-based end line
---@return string, integer
function M.get_range_sql(buf, line1, line2)
  local lines = vim.api.nvim_buf_get_lines(buf, line1 - 1, line2, false)
  if #lines == 0 then
    return "", line1
  end

  local vmode = vim.fn.visualmode()
  local m1 = vim.fn.getpos("'<")
  local m2 = vim.fn.getpos("'>")
  if vmode == "v" and m1[2] == line1 and m2[2] == line2 and m1[3] > 0 and m2[3] > 0 then
    local start_col = m1[3]
    local end_col = m2[3]
    if #lines == 1 then
      lines[1] = lines[1]:sub(start_col, end_col)
    else
      lines[1] = lines[1]:sub(start_col)
      lines[#lines] = lines[#lines]:sub(1, end_col)
    end
  end

  return table.concat(lines, "\n"), line1
end

---Set or clear Neovim inline diagnostics from PostgreSQL error position details.
---@param buf integer
---@param start_line integer 1-based line offset of the executed SQL inside `buf`
---@param err_detail table|nil
local function set_sql_diagnostic(buf, start_line, err_detail)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.diagnostic.reset(diag_ns, buf)
  if not err_detail or not err_detail.message then
    return
  end
  local lnum = math.max(0, (start_line - 1) + math.max(0, (err_detail.line or 1) - 1))
  local col = math.max(0, (err_detail.col or 1) - 1)
  local msg = err_detail.message
  if err_detail.code and err_detail.code ~= "" then
    msg = string.format("[%s] %s", err_detail.code, msg)
  end
  if err_detail.hint and err_detail.hint ~= "" then
    msg = msg .. " (Hint: " .. err_detail.hint .. ")"
  end
  vim.diagnostic.set(diag_ns, buf, {
    {
      lnum = lnum,
      col = col,
      severity = vim.diagnostic.severity.ERROR,
      source = "qaero",
      message = msg,
    },
  })
end

---Ensure the target buffer has an active connected session before running SQL.
---Never silently switches an already-bound buffer to another connection!
---@param buf integer
---@param cb fun(profile_name: string, entry: table)
local function ensure_buffer_session(buf, cb)
  local prof, entry = connections.resolve_for_buffer(buf)
  if prof and entry and entry.state == "connected" then
    cb(prof, entry)
    return
  end

  if prof then
    -- Check that the bound profile still exists (it may have been deleted/renamed externally).
    if not connections.get_profile_config(prof) then
      vim.b[buf].qaero_connection = nil
      update_sql_winbar(buf)
      vim.notify(
        string.format("Qaero: Profile %q no longer exists. Select a connection for this buffer.", prof),
        vim.log.levels.WARN
      )
      connections.pick_and_connect({
        prompt = "Bind SQL buffer to connection:",
        bind_buf = buf,
        on_selected = function(chosen, chosen_entry)
          update_sql_winbar(buf)
          cb(chosen, chosen_entry)
        end,
      })
      return
    end

    -- Buffer is explicitly bound to `prof`, but disconnected or uncertain: reconnect that exact profile!
    connections.connect(prof, { bind_buf = buf }, function(err, new_entry)
      if err then
        vim.notify(
          string.format("Qaero: Could not reconnect %q: %s", prof, security.redact(err.message or "")),
          vim.log.levels.ERROR
        )
        -- Offer a quick 1-key switch if another connection is already active (never silently rebind!).
        local active_list = connections.list_active()
        local options = {}
        for _, active_name in ipairs(active_list) do
          if active_name ~= prof then
            local ae = connections.get_active(active_name)
            local db = ae and ae.summary and ae.summary.database
            local label = db and string.format("Switch tab to %s (%s · connected)", active_name, db)
              or string.format("Switch tab to %s (connected)", active_name)
            options[#options + 1] = { label = label, profile = active_name, entry = ae }
          end
        end
        options[#options + 1] = { label = "Choose / connect another profile...", pick = true }
        options[#options + 1] = { label = "Cancel", cancel = true }

        require("qaero.ui.picker").select_native(options, {
          title = string.format("Could not reconnect %q — Switch database?", prof),
          format_item = function(item)
            return item.label
          end,
        }, function(chosen)
          if not chosen or chosen.cancel then
            return
          end
          if chosen.profile and chosen.entry then
            connections.bind_buffer(buf, chosen.profile)
            update_sql_winbar(buf)
            cb(chosen.profile, chosen.entry)
          elseif chosen.pick then
            connections.pick_and_connect({
              prompt = "Bind SQL buffer to connection:",
              bind_buf = buf,
              on_selected = function(picked, picked_entry)
                update_sql_winbar(buf)
                cb(picked, picked_entry)
              end,
            })
          end
        end)
        return
      end
      update_sql_winbar(buf)
      cb(prof, new_entry)
    end)
    return
  end

  -- Buffer has no binding yet: ask the user explicitly to choose & bind a profile.
  connections.pick_and_connect({
    prompt = "Bind SQL buffer to connection:",
    bind_buf = buf,
    on_selected = function(chosen, chosen_entry)
      update_sql_winbar(buf)
      cb(chosen, chosen_entry)
    end,
  })
end

local function maybe_confirm_execution(sql, profile_name, summary, opts, proceed)
  if opts.skip_confirm then
    proceed()
    return
  end
  local is_mut, kind = security.is_likely_mutation(sql)
  if not is_mut then
    proceed()
    return
  end

  local is_prod = (summary.environment or ""):lower() == "production"
  if not config.options.query.confirm_mutations and not is_prod then
    proceed()
    return
  end

  local env_label = is_prod and " [PRODUCTION]" or ""
  local ro_note = summary.readonly and " (profile is [RO]; server enforces read-only)" or ""
  local prompt = string.format(
    "Qaero: Execute %s statement on %s%s%s?",
    kind or "mutating",
    profile_name,
    env_label,
    ro_note
  )

  require("qaero.ui.components").confirm({
    title = is_prod and "Confirm Production Mutation" or "Confirm Mutating Query",
    message = prompt,
    confirm_label = "Execute",
    cancel_label = "Cancel",
    danger = is_prod,
  }, function(confirmed)
    if confirmed then
      proceed()
    end
  end)
end

---Pull the initial batch of the current statement, and automatically step through multi-statement
---results so no statement's result set is silently discarded.
local function pull_statement_batches(query_id, buf, start_line, advance, target_output, cb)
  local batch_size = config.options.results.batch_size or 100
  rpc.request("query.next", {
    query_id = query_id,
    batch_size = batch_size,
    advance = advance == true,
  }, function(err, res)
    if err then
      vim.notify("Qaero: Query error: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
      if cb then
        cb(err, nil)
      end
      return
    end

    results.apply_batch_response(res, target_output)

    if res.error_detail then
      set_sql_diagnostic(buf, start_line, res.error_detail)
    end

    -- If multi-statement buffer has another statement ready, pull its first batch too
    -- so all result sets are preserved and inspectable via `[` / `]`.
    if res.next_statement_available and res.state ~= "canceled" and res.state ~= "error" then
      pull_statement_batches(query_id, buf, start_line, true, target_output, cb)
      return
    end

    if res.state == "completed" or res.state == "canceled" or res.state == "error" then
      if active_query_id == query_id then
        active_query_id = nil
      end
    end

    if cb then
      cb(nil, res)
    end
  end, { timeout_ms = (config.options.query.timeout_ms or 30000) + 10000 })
end

---Execute explicit SQL against a specific connection entry (used by queries, explorer browse, and tests).
---@param sql string
---@param opts table|nil { buf?: integer, start_line?: integer, profile?: string, split_statements?: boolean, allow_uncertain?: boolean, record_history?: boolean, skip_confirm?: boolean, cb?: fun(err, res) }
function M.execute_sql(sql, opts)
  opts = opts or {}
  local buf = opts.buf or vim.api.nvim_get_current_buf()
  local start_line = opts.start_line or 1

  local trimmed = vim.trim(sql or "")
  if trimmed == "" then
    vim.notify("Qaero: No SQL statement to execute.", vim.log.levels.WARN)
    return
  end

  local tabs = require("qaero.editor.tabs")
  local owning_tab = tabs.find_by_buf(buf)
  local target_output = owning_tab and owning_tab.output or nil
  local max_rows = (owning_tab and owning_tab.limit) or config.options.results.max_rows or 10000

  local run_with_session = function(profile_name, entry)
    maybe_confirm_execution(trimmed, profile_name, entry.summary or {}, opts, function()
      vim.diagnostic.reset(diag_ns, buf)
      local start_params = {
        connection_id = entry.connection_id,
        sql = trimmed,
        timeout_ms = config.options.query.timeout_ms or 30000,
        batch_size = config.options.results.batch_size or 100,
        max_rows = max_rows,
        split_statements = opts.split_statements == true,
        allow_uncertain = opts.allow_uncertain == true,
      }
      if opts.record_history ~= nil then
        start_params.record_history = opts.record_history
      end

      rpc.request("query.start", start_params, function(err, start_res)
        if err then
          vim.notify("Qaero: " .. security.redact(err.message or "failed to start query"), vim.log.levels.ERROR)
          if opts.cb then
            opts.cb(err, nil)
          end
          return
        end

        active_query_id = start_res.query_id
        require("qaero.core.state").patch_status({
          execution_state = "Running…",
          exec_scope = opts.exec_scope or "Current statement",
          duration_ms = vim.NIL,
          fetched_rows = vim.NIL,
          displayed_rows = vim.NIL,
          affected_rows = vim.NIL,
          truncated = false,
          has_more = false,
        })
        results.begin_query({
          query_id = start_res.query_id,
          connection_id = entry.connection_id,
          profile_name = profile_name,
          database = entry.summary and entry.summary.database or "",
          environment = entry.summary and entry.summary.environment or "",
          readonly = entry.summary and entry.summary.readonly == true,
          total_statements = start_res.total_statements or 1,
          source_sql = trimmed,
          source_object = opts.source_object,
          exec_scope = opts.exec_scope or "Current statement",
        }, target_output)
        tabs.update_chrome()

        pull_statement_batches(start_res.query_id, buf, start_line, false, target_output, opts.cb)
      end)
    end)
  end

  if opts.profile then
    local entry = connections.get_active(opts.profile)
    if entry and entry.state == "connected" then
      run_with_session(opts.profile, entry)
    else
      connections.connect(opts.profile, {}, function(err, new_entry)
        if err then
          vim.notify("Qaero: " .. security.redact(err.message or "connection failed"), vim.log.levels.ERROR)
          if opts.cb then
            opts.cb(err, nil)
          end
          return
        end
        run_with_session(opts.profile, new_entry)
      end)
    end
  else
    ensure_buffer_session(buf, run_with_session)
  end
end

---Execute the SQL statement under the cursor (using engine's dialect-aware PostgreSQL tokenizer),
---or the explicit visual/command range if provided.
---@param cmd_args table|nil { buf?: integer, win?: integer, cursor?: integer[], range?: integer, line1?: integer, line2?: integer }
function M.execute_current(cmd_args)
  local buf = (cmd_args and cmd_args.buf and vim.api.nvim_buf_is_valid(cmd_args.buf))
      and cmd_args.buf
    or vim.api.nvim_get_current_buf()
  if cmd_args and cmd_args.range and cmd_args.range > 0 then
    local sql, start_line = M.get_range_sql(buf, cmd_args.line1, cmd_args.line2)
    M.execute_sql(sql, {
      buf = buf,
      start_line = start_line,
      split_statements = true,
      allow_uncertain = true, -- explicit user selection
      exec_scope = "Selected SQL",
    })
    return
  end

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local full_sql = table.concat(lines, "\n")
  if vim.trim(full_sql) == "" then
    vim.notify("Qaero: Current buffer is empty.", vim.log.levels.WARN)
    return
  end

  local pos
  if cmd_args and type(cmd_args.cursor) == "table" and cmd_args.cursor[1] then
    pos = cmd_args.cursor
  elseif cmd_args and cmd_args.win and vim.api.nvim_win_is_valid(cmd_args.win) and vim.api.nvim_win_get_buf(cmd_args.win) == buf then
    pos = vim.api.nvim_win_get_cursor(cmd_args.win)
  elseif vim.api.nvim_get_current_buf() == buf then
    pos = vim.api.nvim_win_get_cursor(0)
  else
    pos = { 1, 0 }
  end
  local line = pos[1]
  local col = (pos[2] or 0) + 1

  rpc.request("sql.statement_at", {
    sql = full_sql,
    line = line,
    col = col,
  }, function(err, res)
    if err then
      vim.notify("Qaero: Failed to locate statement: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
      return
    end
    if res.uncertain then
      vim.notify(
        string.format(
          "Qaero: Statement boundaries are uncertain (%s). Select the SQL visually and run :QaeroQuery.",
          res.reason or "syntax"
        ),
        vim.log.levels.WARN
      )
      return
    end
    local stmt = res.statement
    if not stmt or not stmt.sql or vim.trim(stmt.sql) == "" then
      vim.notify("Qaero: No SQL statement found at cursor.", vim.log.levels.WARN)
      return
    end
    M.execute_sql(stmt.sql, {
      buf = buf,
      start_line = stmt.start_line or 1,
      split_statements = false,
      allow_uncertain = false,
      exec_scope = "Current statement",
    })
  end)
end

---Execute all statements in the current (or specified) SQL buffer without silently discarding result sets.
---@param opts table|nil { buf?: integer }
function M.execute_buffer(opts)
  local buf = (opts and opts.buf and vim.api.nvim_buf_is_valid(opts.buf))
      and opts.buf
    or vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local full_sql = table.concat(lines, "\n")
  M.execute_sql(full_sql, {
    buf = buf,
    start_line = 1,
    split_statements = true,
    allow_uncertain = false,
    exec_scope = "Complete buffer",
  })
end

---Run EXPLAIN (or EXPLAIN ANALYZE with explicit warning/confirmation when bang=true).
---@param cmd_args table|nil { buf?: integer, win?: integer, cursor?: integer[], bang?: boolean, range?: integer, line1?: integer, line2?: integer }
function M.explain(cmd_args)
  local buf = (cmd_args and cmd_args.buf and vim.api.nvim_buf_is_valid(cmd_args.buf))
      and cmd_args.buf
    or vim.api.nvim_get_current_buf()
  local analyze = cmd_args and cmd_args.bang == true

  local owning_tab = require("qaero.editor.tabs").find_by_buf(buf)
  local target_output = owning_tab and owning_tab.output or nil

  local run_explain = function(sql)
    ensure_buffer_session(buf, function(profile_name, entry)
      local caps = entry.capabilities or {}
      local supports_json = caps.explain_json ~= false
      local is_sqlite = entry.summary and entry.summary.driver == "sqlite"
      local do_it = function()
        rpc.request("query.explain", {
          connection_id = entry.connection_id,
          sql = sql,
          analyze = analyze,
          format_json = supports_json,
          timeout_ms = config.options.query.timeout_ms or 30000,
        }, function(err, res)
          if err then
            vim.notify("Qaero EXPLAIN error: " .. security.redact(err.message or ""), vim.log.levels.ERROR)
            return
          end
          results.show_explain(res, profile_name, target_output)
        end)
      end

      if analyze and not is_sqlite then
        require("qaero.ui.components").confirm({
          title = "Confirm EXPLAIN ANALYZE",
          message = string.format("EXPLAIN ANALYZE executes the statement on %s!", profile_name),
          confirm_label = "Run EXPLAIN ANALYZE",
          cancel_label = "Cancel",
          danger = true,
        }, function(confirmed)
          if confirmed then
            do_it()
          end
        end)
      else
        do_it()
      end
    end)
  end

  if cmd_args and cmd_args.range and cmd_args.range > 0 then
    local sql = M.get_range_sql(buf, cmd_args.line1, cmd_args.line2)
    run_explain(sql)
    return
  end

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local pos
  if cmd_args and type(cmd_args.cursor) == "table" and cmd_args.cursor[1] then
    pos = cmd_args.cursor
  elseif cmd_args and cmd_args.win and vim.api.nvim_win_is_valid(cmd_args.win) and vim.api.nvim_win_get_buf(cmd_args.win) == buf then
    pos = vim.api.nvim_win_get_cursor(cmd_args.win)
  elseif vim.api.nvim_get_current_buf() == buf then
    pos = vim.api.nvim_win_get_cursor(0)
  else
    pos = { 1, 0 }
  end
  rpc.request("sql.statement_at", {
    sql = table.concat(lines, "\n"),
    line = pos[1],
    col = (pos[2] or 0) + 1,
  }, function(err, res)
    if err or not res or not res.statement then
      vim.notify("Qaero: Could not determine SQL statement for EXPLAIN.", vim.log.levels.WARN)
      return
    end
    run_explain(res.statement.sql)
  end)
end

---Cancel the active query or streaming export with immediate feedback.
function M.cancel()
  local transfer = require("qaero.transfer")
  local exp_id = transfer.active_export_id()
  if exp_id then
    transfer.cancel_active()
  end

  local qid = active_query_id or (results.get_state().query_id)
  if not qid then
    if not exp_id then
      vim.notify("Qaero: No active query or export to cancel.", vim.log.levels.INFO)
    end
    return
  end

  require("qaero.core.state").patch_status({ execution_state = "Canceling…" })
  vim.notify("Qaero: Canceling query " .. qid .. "...", vim.log.levels.INFO)
  rpc.request("query.cancel", { query_id = qid }, function(err, res)
    if err then
      vim.notify("Qaero: Cancel failed: " .. security.redact(err.message or ""), vim.log.levels.WARN)
      return
    end
    if active_query_id == qid then
      active_query_id = nil
    end
    vim.notify(string.format("Qaero: Query %s state: %s", qid, (res and res.state) or "canceled"), vim.log.levels.INFO)
  end)
end

return M
