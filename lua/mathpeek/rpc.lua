-- Daemon lifecycle, NDJSON RPC transport, single-flight coalescing,
-- timeout handling, and 60s/3-crash circuit breaker.
local M = {}

local PROTOCOL_VERSION = 1
local CRASH_WINDOW_MS = 60000
local CRASH_LIMIT = 3

local state = {
  daemon_path = nil,
  timeout_ms = 2000,
  proc = nil,
  stdout_buf = '',
  handshake_ok = false,
  handshake_in_flight = false,
  daemon_version = nil,
  next_id = 0,
  latest_id = 0,
  in_flight = nil,
  pending = nil,
  timer = nil,
  crash_timestamps = {},
  disabled = false,
  disabled_reason = nil,
  notified_disabled = false,
  notified_protocol = false,
  shutting_down = false,
  spawn_fn = nil,
  now_ms_fn = nil,
  stat_fn = nil,
}

local function now_ms()
  if state.now_ms_fn then
    return state.now_ms_fn()
  end
  return math.floor(vim.uv.hrtime() / 1e6)
end

local function plugin_root_from_source()
  local src = debug.getinfo(1, 'S').source
  if type(src) == 'string' and src:sub(1, 1) == '@' then
    src = src:sub(2)
  end
  return vim.fn.fnamemodify(src, ':p:h:h:h')
end

local function is_executable_file(path)
  if type(path) ~= 'string' or path == '' then
    return false
  end
  if state.stat_fn then
    return state.stat_fn(path) == true
  end
  local st = vim.uv.fs_stat(path)
  return st ~= nil and st.type == 'file' and vim.fn.executable(path) == 1
end

--- Locate the mathpeek-daemon binary in priority order:
--- 1. configured daemon.path
--- 2. <root>/bin/mathpeek-daemon
--- 3. <root>/daemon/target/release/mathpeek-daemon
--- 4. <root>/daemon/target/debug/mathpeek-daemon
---@param custom_path string|nil
---@param root string|nil
---@return string|nil path, string[] tried
function M.find_binary(custom_path, root)
  root = root or plugin_root_from_source()
  local candidates = {}
  if type(custom_path) == 'string' and custom_path ~= '' then
    table.insert(candidates, custom_path)
  end
  table.insert(candidates, root .. '/bin/mathpeek-daemon')
  table.insert(candidates, root .. '/daemon/target/release/mathpeek-daemon')
  table.insert(candidates, root .. '/daemon/target/debug/mathpeek-daemon')

  for _, path in ipairs(candidates) do
    if is_executable_file(path) then
      return path, candidates
    end
  end
  return nil, candidates
end

local function stop_timer()
  if state.timer then
    pcall(state.timer.stop, state.timer)
    pcall(state.timer.close, state.timer)
    state.timer = nil
  end
end

local function notify_disabled_once(msg)
  if state.notified_disabled then
    return
  end
  state.notified_disabled = true
  vim.notify(msg, vim.log.levels.ERROR)
end

local function notify_protocol_once(msg)
  if state.notified_protocol then
    return
  end
  state.notified_protocol = true
  vim.notify(msg, vim.log.levels.ERROR)
end

local function record_crash()
  local t = now_ms()
  local kept = {}
  for _, ts in ipairs(state.crash_timestamps) do
    if (t - ts) <= CRASH_WINDOW_MS then
      table.insert(kept, ts)
    end
  end
  table.insert(kept, t)
  state.crash_timestamps = kept

  if #state.crash_timestamps >= CRASH_LIMIT then
    state.disabled = true
    state.disabled_reason = 'daemon crashed 3 times within 60s'
    notify_disabled_once('mathpeek: daemon crashed 3 times within 60s; disabling daemon until restart')
  end
end

local function fail_slot(slot, err)
  if slot and type(slot.cb) == 'function' then
    slot.cb(err, nil)
  end
end

local function clear_process_state()
  stop_timer()
  state.proc = nil
  state.stdout_buf = ''
  state.handshake_ok = false
  state.handshake_in_flight = false
end

local function write_line(obj)
  if not state.proc then
    return false
  end
  local ok_enc, encoded = pcall(vim.json.encode, obj)
  if not ok_enc or type(encoded) ~= 'string' then
    return false
  end
  local ok_wr = pcall(state.proc.write, state.proc, encoded .. '\n')
  return ok_wr
end

local dispatch_next

local function handle_timeout(expected_proc, kind)
  if state.proc ~= expected_proc then
    return
  end
  stop_timer()

  local active_proc = state.proc
  local timed_out_slot = state.in_flight
  local waiting_slot = state.pending
  state.in_flight = nil
  state.pending = nil

  -- Mark as expected termination from timeout so on_exit doesn't double-count crash
  state.shutting_down = true
  clear_process_state()
  if active_proc then
    pcall(active_proc.kill, active_proc, 'sigterm')
  end
  state.shutting_down = false

  record_crash()

  local err = {
    kind = 'timeout',
    message = kind == 'hello' and 'daemon hello handshake timed out' or 'daemon render request timed out',
  }
  fail_slot(timed_out_slot, err)
  fail_slot(waiting_slot, err)
end

local function arm_timeout(kind)
  stop_timer()
  local expected_proc = state.proc
  local timer = vim.uv.new_timer()
  state.timer = timer
  timer:start(state.timeout_ms, 0, function()
    vim.schedule(function()
      handle_timeout(expected_proc, kind)
    end)
  end)
end

local function handle_line(line)
  local ok_dec, resp = pcall(vim.json.decode, line)
  if not ok_dec or type(resp) ~= 'table' then
    return
  end

  if resp.type == 'hello' then
    if not state.handshake_in_flight then
      return
    end
    stop_timer()
    state.handshake_in_flight = false
    if resp.protocol ~= PROTOCOL_VERSION then
      local proc = state.proc
      state.disabled = true
      state.disabled_reason = string.format(
        'protocol mismatch: expected %d, got %s (rebuild or reinstall mathpeek-daemon)',
        PROTOCOL_VERSION,
        tostring(resp.protocol)
      )
      state.shutting_down = true
      clear_process_state()
      if proc then
        pcall(proc.kill, proc, 'sigterm')
      end
      state.shutting_down = false

      notify_protocol_once('mathpeek: ' .. state.disabled_reason)
      local waiting = state.pending
      state.pending = nil
      fail_slot(waiting, { kind = 'protocol', message = state.disabled_reason })
      return
    end

    state.handshake_ok = true
    state.daemon_version = resp.version
    dispatch_next()
    return
  end

  if resp.type == 'render' then
    if resp.id == nil then
      return
    end

    -- During the hello handshake an id == 0 protocol error means the daemon
    -- could not even parse our request line. Fail fast instead of waiting for
    -- the 2s handshake timeout.
    if resp.id == 0 and not state.handshake_ok and type(resp.error) == 'table' and resp.error.kind == 'protocol' then
      stop_timer()
      local proc = state.proc
      local waiting_slot = state.pending
      state.pending = nil
      state.shutting_down = true
      clear_process_state()
      if proc then
        pcall(proc.kill, proc, 'sigterm')
      end
      state.shutting_down = false
      record_crash()
      fail_slot(waiting_slot, {
        kind = 'protocol',
        message = resp.error.message or 'daemon rejected the handshake',
      })
      return
    end

    local slot = state.in_flight
    if not slot or resp.id ~= slot.id then
      return
    end

    state.in_flight = nil
    stop_timer()

    -- Discard stale responses whose id is behind latest_id
    if resp.id < state.latest_id then
      fail_slot(slot, { kind = 'superseded', message = 'response superseded by newer request' })
      dispatch_next()
      return
    end

    -- Reset consecutive crash counter after a valid response
    state.crash_timestamps = {}

    if type(slot.cb) == 'function' then
      if resp.ok then
        slot.cb(nil, resp)
      else
        local err = type(resp.error) == 'table' and resp.error or { kind = 'compile', message = 'render failed' }
        slot.cb(err, resp)
      end
    end

    dispatch_next()
  end
end

local function process_stdout_chunk(expected_proc, data)
  if not data or data == '' then
    return
  end
  -- Accumulate in luv callback context; only call vim.api / callbacks after vim.schedule
  if state.proc ~= expected_proc then
    return
  end
  state.stdout_buf = state.stdout_buf .. data
  while true do
    local nl = state.stdout_buf:find('\n', 1, true)
    if not nl then
      break
    end
    local line = state.stdout_buf:sub(1, nl - 1)
    state.stdout_buf = state.stdout_buf:sub(nl + 1)
    if line:sub(-1) == '\r' then
      line = line:sub(1, -2)
    end
    if line ~= '' then
      vim.schedule(function()
        if state.proc == expected_proc then
          handle_line(line)
        end
      end)
    end
  end
end

local function handle_exit(expected_proc, code)
  if state.proc ~= expected_proc then
    return
  end
  local was_shutdown = state.shutting_down
  local active_slot = state.in_flight
  local waiting_slot = state.pending
  state.in_flight = nil
  state.pending = nil
  clear_process_state()

  if was_shutdown then
    return
  end

  record_crash()
  local err = {
    kind = 'protocol',
    message = string.format('daemon exited unexpectedly (code=%s)', tostring(code)),
  }
  fail_slot(active_slot, err)
  fail_slot(waiting_slot, err)
end

local function spawn_daemon()
  if state.disabled then
    return false, state.disabled_reason or 'daemon is disabled'
  end
  if state.proc then
    return true, nil
  end

  local bin = M.find_binary(state.daemon_path)
  if not bin then
    return false, 'mathpeek-daemon binary not found'
  end

  local spawner = state.spawn_fn or vim.system
  state.stdout_buf = ''
  state.handshake_ok = false
  state.handshake_in_flight = true

  local proc_ref
  local ok, proc = pcall(spawner, { bin }, {
    stdin = true,
    stdout = function(err, data)
      if not err and data then
        process_stdout_chunk(proc_ref, data)
      end
    end,
    stderr = function(_err, _data)
      -- Drain stderr to prevent pipe backpressure; never call vim.api directly here.
    end,
  }, function(res)
    local code = type(res) == 'table' and res.code or nil
    vim.schedule(function()
      handle_exit(proc_ref, code)
    end)
  end)

  if not ok or not proc then
    clear_process_state()
    record_crash()
    return false, 'failed to spawn mathpeek-daemon: ' .. tostring(proc)
  end

  proc_ref = proc
  state.proc = proc

  arm_timeout('hello')
  if not write_line({ type = 'hello', protocol = PROTOCOL_VERSION }) then
    local p = state.proc
    state.shutting_down = true
    clear_process_state()
    if p then
      pcall(p.kill, p, 'sigterm')
    end
    state.shutting_down = false
    record_crash()
    return false, 'failed to send hello handshake'
  end

  return true, nil
end

dispatch_next = function()
  if state.in_flight ~= nil then
    return
  end
  if not state.pending then
    return
  end

  if not state.proc then
    local ok, err = spawn_daemon()
    if not ok then
      local waiting = state.pending
      state.pending = nil
      fail_slot(waiting, { kind = 'protocol', message = err })
    end
    return
  end

  if not state.handshake_ok then
    return
  end

  local slot = state.pending
  state.pending = nil
  state.in_flight = slot

  local payload = {
    type = 'render',
    id = slot.id,
    lang = slot.params.lang or 'latex',
    display = slot.params.display == true,
    source = slot.params.source,
    style = slot.params.style,
  }
  if slot.params.preamble ~= nil then
    payload.preamble = slot.params.preamble
  end
  if slot.params.root ~= nil then
    payload.root = slot.params.root
  end

  arm_timeout('render')
  if not write_line(payload) then
    stop_timer()
    state.in_flight = nil
    local p = state.proc
    state.shutting_down = true
    clear_process_state()
    if p then
      pcall(p.kill, p, 'sigterm')
    end
    state.shutting_down = false
    record_crash()
    fail_slot(slot, { kind = 'protocol', message = 'failed to write render request to daemon' })
  end
end

--- Configure RPC options.
---@param opts table|nil { daemon?: { path?: string, timeout_ms?: number } }
function M.configure(opts)
  opts = opts or {}
  local daemon_opts = type(opts.daemon) == 'table' and opts.daemon or opts
  if daemon_opts.path ~= nil then
    state.daemon_path = daemon_opts.path
  end
  if tonumber(daemon_opts.timeout_ms) and tonumber(daemon_opts.timeout_ms) > 0 then
    state.timeout_ms = math.floor(tonumber(daemon_opts.timeout_ms))
  end
end

--- Submit a render request using single-flight coalescing.
--- At most 1 request is in-flight and at most 1 waits in the pending slot.
---@param params table { lang, display?, source, preamble?, root?, style }
---@param cb fun(err: table|nil, resp: table|nil)
---@return number id
function M.render(params, cb)
  if state.disabled then
    if type(cb) == 'function' then
      cb({ kind = 'protocol', message = state.disabled_reason or 'daemon is disabled' }, nil)
    end
    return state.latest_id
  end

  state.next_id = state.next_id + 1
  local id = state.next_id
  state.latest_id = id

  if state.pending and type(state.pending.cb) == 'function' then
    state.pending.cb({ kind = 'superseded', message = 'superseded by newer request' }, nil)
  end

  state.pending = {
    id = id,
    params = params,
    cb = cb,
  }

  dispatch_next()
  return id
end

--- Gracefully shut down the daemon process (called on VimLeavePre).
function M.shutdown()
  local proc = state.proc
  state.shutting_down = true
  stop_timer()

  local active_slot = state.in_flight
  local waiting_slot = state.pending
  state.in_flight = nil
  state.pending = nil

  if proc then
    write_line({ type = 'shutdown' })
    pcall(proc.write, proc, nil)
    pcall(proc.close, proc)
  end

  clear_process_state()
  state.shutting_down = false

  if active_slot then
    fail_slot(active_slot, { kind = 'protocol', message = 'daemon shut down' })
  end
  if waiting_slot then
    fail_slot(waiting_slot, { kind = 'protocol', message = 'daemon shut down' })
  end
end

--- Return diagnostic status for health checks and tests.
function M.status()
  return {
    running = state.proc ~= nil,
    handshake_ok = state.handshake_ok,
    daemon_version = state.daemon_version,
    disabled = state.disabled,
    disabled_reason = state.disabled_reason,
    latest_id = state.latest_id,
    has_in_flight = state.in_flight ~= nil,
    has_pending = state.pending ~= nil,
    crash_count = #state.crash_timestamps,
  }
end

--- Inject mock spawner/clock/stat functions and reset state for unit tests.
function M._reset(test_opts)
  test_opts = test_opts or {}
  stop_timer()
  if state.proc then
    state.shutting_down = true
    pcall(state.proc.kill, state.proc, 'sigterm')
  end
  state.daemon_path = test_opts.daemon_path
  state.timeout_ms = test_opts.timeout_ms or 2000
  state.proc = nil
  state.stdout_buf = ''
  state.handshake_ok = false
  state.handshake_in_flight = false
  state.daemon_version = nil
  state.next_id = 0
  state.latest_id = 0
  state.in_flight = nil
  state.pending = nil
  state.crash_timestamps = {}
  state.disabled = false
  state.disabled_reason = nil
  state.notified_disabled = false
  state.notified_protocol = false
  state.shutting_down = false
  state.spawn_fn = test_opts.spawn_fn
  state.now_ms_fn = test_opts.now_ms_fn
  state.stat_fn = test_opts.stat_fn
end

return M
