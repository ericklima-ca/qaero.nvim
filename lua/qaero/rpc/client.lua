local config = require("qaero.config")
local security = require("qaero.security")
local Framer = require("qaero.rpc.framer")

local M = {}

local state = {
  job_id = nil,
  initialized = false,
  initializing = false,
  init_waiters = {},
  init_info = nil,
  next_id = 0,
  pending = {},
  notif_handlers = {},
  crash_handlers = {},
  framer = Framer.new(),
  stderr_ring = {},
  stderr_max = 60,
  shutting_down = false,
  leave_autocmd_set = false,
}

local function push_stderr(line)
  if not line or line == "" then
    return
  end
  local clean = security.redact(line)
  state.stderr_ring[#state.stderr_ring + 1] = clean
  if #state.stderr_ring > state.stderr_max then
    table.remove(state.stderr_ring, 1)
  end
end

---Return recent redacted stderr lines from the engine subprocess.
---@return string[]
function M.recent_stderr()
  return vim.deepcopy(state.stderr_ring)
end

---Return whether the engine subprocess is currently running.
---@return boolean
function M.is_running()
  return state.job_id ~= nil
end

---Return cached engine.initialize metadata.
---@return table|nil
function M.engine_info()
  return state.init_info
end

---Subscribe to a JSON-RPC server notification method.
---@param method string
---@param handler fun(params: table)
function M.on_notification(method, handler)
  state.notif_handlers[method] = state.notif_handlers[method] or {}
  table.insert(state.notif_handlers[method], handler)
end

---Subscribe to unexpected engine process exit events.
---@param handler fun(code: integer, stderr: string[])
function M.on_crash(handler)
  table.insert(state.crash_handlers, handler)
end

local function fail_all_pending(err_obj)
  local pending = state.pending
  state.pending = {}
  for _, entry in pairs(pending) do
    if entry.timer then
      entry.timer:stop()
      entry.timer:close()
    end
    if entry.cb then
      vim.schedule(function()
        entry.cb(err_obj, nil)
      end)
    end
  end

  local waiters = state.init_waiters
  state.init_waiters = {}
  state.initializing = false
  for _, w in ipairs(waiters) do
    vim.schedule(function()
      w(err_obj, nil)
    end)
  end
end

local function dispatch_line(line)
  local ok, msg = pcall(vim.json.decode, line)
  if not ok or type(msg) ~= "table" then
    push_stderr("malformed JSON-RPC frame from engine: " .. tostring(line):sub(1, 200))
    return
  end

  -- Response to a request
  if msg.id ~= nil and msg.id ~= vim.NIL then
    local entry = state.pending[msg.id]
    if entry then
      state.pending[msg.id] = nil
      if entry.timer then
        entry.timer:stop()
        entry.timer:close()
      end
      if entry.cb then
        local err_val = (msg.error ~= nil and msg.error ~= vim.NIL) and msg.error or nil
        local res_val = (msg.result ~= nil and msg.result ~= vim.NIL) and msg.result or nil
        entry.cb(err_val, res_val)
      end
    end
    return
  end

  -- Server notification
  if msg.method then
    local handlers = state.notif_handlers[msg.method]
    if handlers then
      local params = (msg.params ~= nil and msg.params ~= vim.NIL) and msg.params or {}
      for _, h in ipairs(handlers) do
        pcall(h, params)
      end
    end
  end
end

local function send_raw_request(method, params, cb, timeout_ms)
  if not state.job_id then
    if cb then
      cb({ code = -32001, message = "qaero-engine is not running" }, nil)
    end
    return nil
  end

  state.next_id = state.next_id + 1
  local id = state.next_id

  local payload = {
    jsonrpc = "2.0",
    id = id,
    method = method,
  }
  if params ~= nil then
    payload.params = params
  end

  local encoded = vim.json.encode(payload) .. "\n"

  local timer = nil
  local tms = timeout_ms or (config.options.engine and config.options.engine.request_timeout_ms) or 35000
  if tms and tms > 0 then
    timer = vim.uv.new_timer()
    timer:start(tms, 0, vim.schedule_wrap(function()
      local entry = state.pending[id]
      if entry then
        state.pending[id] = nil
        if entry.timer then
          entry.timer:stop()
          entry.timer:close()
        end
        if entry.cb then
          entry.cb({ code = -32006, message = string.format("RPC request %s timed out after %d ms", method, tms) }, nil)
        end
      end
    end))
  end

  state.pending[id] = {
    cb = cb,
    timer = timer,
    method = method,
  }

  local ok = pcall(vim.fn.chansend, state.job_id, encoded)
  if not ok then
    local entry = state.pending[id]
    state.pending[id] = nil
    if entry and entry.timer then
      entry.timer:stop()
      entry.timer:close()
    end
    if cb then
      cb({ code = -32001, message = "failed to send request to qaero-engine" }, nil)
    end
    return nil
  end
  return id
end

local function ensure_leave_autocmd()
  if state.leave_autocmd_set then
    return
  end
  state.leave_autocmd_set = true
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("QaeroEngineLifecycle", { clear = true }),
    callback = function()
      M.shutdown(true)
    end,
  })
end

---Start the engine subprocess lazily and perform engine.initialize handshake.
---@param cb fun(err: table|nil, info: table|nil)
function M.ensure_started(cb)
  if state.job_id and state.initialized then
    if cb then
      cb(nil, state.init_info)
    end
    return
  end

  if state.initializing then
    if cb then
      table.insert(state.init_waiters, cb)
    end
    return
  end

  local bin, berr = config.find_engine_binary()
  if not bin then
    if cb then
      cb({ code = -32001, message = berr }, nil)
    end
    return
  end

  ensure_leave_autocmd()
  state.initializing = true
  state.shutting_down = false
  state.framer = Framer.new()
  state.stderr_ring = {}
  if cb then
    table.insert(state.init_waiters, cb)
  end

  local job_id = vim.fn.jobstart({ bin }, {
    stdout_buffered = false,
    stderr_buffered = false,
    pty = false,
    on_stdout = function(_, data)
      local lines = state.framer:push_chunks(data)
      for _, line in ipairs(lines) do
        dispatch_line(line)
      end
    end,
    on_stderr = function(_, data)
      if type(data) ~= "table" then
        return
      end
      for _, line in ipairs(data) do
        if line ~= "" then
          push_stderr(line)
        end
      end
    end,
    on_exit = function(exited_id, exit_code)
      if state.job_id ~= exited_id then
        return
      end
      local rem = state.framer:flush()
      if rem then
        dispatch_line(rem)
      end
      local was_expected = state.shutting_down
      state.job_id = nil
      state.initialized = false
      state.initializing = false
      state.init_info = nil
      state.shutting_down = false

      fail_all_pending({
        code = -32001,
        message = string.format("qaero-engine exited (code %d)", exit_code),
      })

      if not was_expected then
        local recent = M.recent_stderr()
        for _, h in ipairs(state.crash_handlers) do
          pcall(h, exit_code, recent)
        end
      end
    end,
  })

  if job_id <= 0 then
    state.initializing = false
    fail_all_pending({ code = -32001, message = "failed to spawn qaero-engine: " .. bin })
    return
  end

  state.job_id = job_id

  local hist_cfg = config.options.history or {}
  local eng_cfg = config.options.engine or {}
  local init_params = {
    client_name = "qaero.nvim",
    client_version = "0.2.1",
    protocol_version = "1.0",
    data_dir = eng_cfg.data_dir,
    history = {
      enabled = hist_cfg.enabled ~= false,
      path = hist_cfg.path,
      max_entries = hist_cfg.max_entries or 1000,
      retain_days = hist_cfg.retain_days or 30,
      store_parameters = hist_cfg.store_parameters == true,
    },
  }

  send_raw_request("engine.initialize", init_params, function(err, res)
    state.initializing = false
    local waiters = state.init_waiters
    state.init_waiters = {}
    if err then
      state.initialized = false
      for _, w in ipairs(waiters) do
        w(err, nil)
      end
      return
    end
    state.initialized = true
    state.init_info = res
    for _, w in ipairs(waiters) do
      w(nil, res)
    end
  end, 10000)
end

---Send an asynchronous JSON-RPC request, starting the engine lazily if needed.
---@param method string
---@param params table|nil
---@param cb fun(err: table|nil, result: table|nil)
---@param opts table|nil
function M.request(method, params, cb, opts)
  opts = opts or {}
  M.ensure_started(function(init_err)
    if init_err then
      if cb then
        cb(init_err, nil)
      end
      return
    end
    send_raw_request(method, params, cb, opts.timeout_ms)
  end)
end

---Synchronous helper using vim.wait — reserved for :checkhealth and headless tests.
---@param method string
---@param params table|nil
---@param timeout_ms integer|nil
---@return table|nil, table|nil
function M.request_sync(method, params, timeout_ms)
  local done = false
  local out_err, out_res = nil, nil
  local wait_ms = timeout_ms or 10000

  M.request(method, params, function(err, res)
    out_err = err
    out_res = res
    done = true
  end, { timeout_ms = wait_ms })

  local ok = vim.wait(wait_ms + 500, function()
    return done
  end, 10)
  if not ok then
    return { code = -32006, message = "timed out waiting for " .. method }, nil
  end
  return out_err, out_res
end

---Gracefully shut down the engine subprocess and release resources.
---@param sync boolean|nil
function M.shutdown(sync)
  if not state.job_id then
    return
  end
  local jid = state.job_id
  state.shutting_down = true
  send_raw_request("engine.shutdown", {}, function()
    pcall(vim.fn.chanclose, jid, "stdin")
  end, 1500)

  if sync then
    vim.wait(1500, function()
      return state.job_id == nil
    end, 10)
    if state.job_id == jid then
      pcall(vim.fn.jobstop, jid)
      vim.wait(500, function()
        return state.job_id == nil
      end, 10)
    end
  else
    vim.defer_fn(function()
      if state.job_id == jid then
        pcall(vim.fn.jobstop, jid)
      end
    end, 1500)
  end
end

---Reset internal client state (primarily for tests).
function M._reset_for_test()
  if state.job_id then
    M.shutdown(true)
  end
  state.job_id = nil
  state.initialized = false
  state.initializing = false
  state.init_waiters = {}
  state.init_info = nil
  state.pending = {}
  state.framer = Framer.new()
  state.stderr_ring = {}
  state.shutting_down = false
end

return M
