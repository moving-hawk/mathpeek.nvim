-- Headless unit tests for Phase 1B (Neovim Lua rendering pipeline).
-- Run: nvim --headless -u NONE -i NONE -l tests/phase1_spec.lua

local function script_root()
  local src = debug.getinfo(1, 'S').source
  if src:sub(1, 1) == '@' then
    src = src:sub(2)
  end
  return vim.fn.fnamemodify(src, ':p:h:h')
end

local ROOT = script_root()
vim.opt.rtp:prepend(ROOT)
package.path = ROOT .. '/lua/?.lua;' .. ROOT .. '/lua/?/init.lua;' .. package.path

local passed = 0
local failed = 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(string.format('%s: expected %s, got %s', msg or 'assert_eq', vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

local function assert_true(cond, msg)
  if not cond then
    error(msg or 'expected truthy condition', 2)
  end
end

local function assert_nil(val, msg)
  if val ~= nil then
    error(string.format('%s: expected nil, got %s', msg or 'assert_nil', vim.inspect(val)), 2)
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print('[PASS] ' .. name)
  else
    failed = failed + 1
    print('[FAIL] ' .. name .. ' -> ' .. tostring(err))
  end
end

local function drain_loop(ms)
  vim.wait(ms or 50, function()
    return false
  end, 5)
end

local function u32_be(n)
  local b1 = math.floor(n / 16777216) % 256
  local b2 = math.floor(n / 65536) % 256
  local b3 = math.floor(n / 256) % 256
  local b4 = n % 256
  return string.char(b1, b2, b3, b4)
end

local function make_fake_png(w, h)
  -- Valid PNG signature + IHDR chunk length (13) + 'IHDR' + w + h + dummy trailing bytes
  return '\137PNG\r\n\26\n' .. u32_be(13) .. 'IHDR' .. u32_be(w) .. u32_be(h) .. '\8\6\0\0\0'
end

local measure = require('mathpeek.ui.measure')
local img = require('mathpeek.ui.img')
local window = require('mathpeek.ui.window')
local rpc = require('mathpeek.rpc')
local controller = require('mathpeek.controller')
local extract = require('mathpeek.extract')
local macro = require('mathpeek.macro')
local mathpeek = require('mathpeek')

-- ---------------------------------------------------------------------------
-- 1. PNG IHDR parsing
-- ---------------------------------------------------------------------------
test('parse_png_ihdr parses valid big-endian width and height', function()
  local png = make_fake_png(320, 63)
  local w, h = measure.parse_png_ihdr(png)
  assert_eq(w, 320, 'width')
  assert_eq(h, 63, 'height')

  local png_large = make_fake_png(1920, 1080)
  local lw, lh = measure.parse_png_ihdr(png_large)
  assert_eq(lw, 1920, 'large width')
  assert_eq(lh, 1080, 'large height')
end)

test('parse_png_ihdr rejects invalid signatures, short buffers, bad IHDR, zero dims', function()
  local w1, e1 = measure.parse_png_ihdr('not a png at all 1234567890')
  assert_nil(w1)
  assert_true(e1:find('signature', 1, true) ~= nil, 'bad signature')

  local w2, e2 = measure.parse_png_ihdr('\137PNG\r\n\26\nshort')
  assert_nil(w2)
  assert_true(e2:find('shorter', 1, true) ~= nil, 'short data')

  local bad_tag = '\137PNG\r\n\26\n' .. u32_be(13) .. 'PLTE' .. u32_be(100) .. u32_be(50)
  local w3, e3 = measure.parse_png_ihdr(bad_tag)
  assert_nil(w3)
  assert_true(e3:find('IHDR', 1, true) ~= nil, 'bad IHDR tag')

  local zero_dim = make_fake_png(0, 40)
  local w4, e4 = measure.parse_png_ihdr(zero_dim)
  assert_nil(w4)
  assert_true(e4:find('dimensions', 1, true) ~= nil, 'zero dimensions')
end)

-- ---------------------------------------------------------------------------
-- 2. CSI 16 t parsing & fallback
-- ---------------------------------------------------------------------------
test('parse_csi_16t parses height-first ESC[6;h;wt into {w, h}', function()
  local cell = measure.parse_csi_16t('\027[6;21;10t')
  assert_eq(cell[1], 10, 'cell width')
  assert_eq(cell[2], 21, 'cell height')

  local noisy = 'noise\027[6;24;12tmore'
  local cell2 = measure.parse_csi_16t(noisy)
  assert_eq(cell2[1], 12, 'noisy width')
  assert_eq(cell2[2], 24, 'noisy height')

  assert_nil(measure.parse_csi_16t('\027[6;0;10t'), 'zero height rejected')
  assert_nil(measure.parse_csi_16t('garbage'), 'garbage rejected')
  assert_nil(measure.parse_csi_16t(nil), 'nil rejected')
end)

test('measure_cell_px falls back to default_cell_px when vim.tty is unavailable', function()
  measure._reset()
  local orig_tty = vim.tty
  vim.tty = nil
  local got = nil
  measure.measure_cell_px({ default_cell_px = { 9, 18 } }, function(res)
    got = res
  end)
  vim.tty = orig_tty
  assert_eq(got[1], 9)
  assert_eq(got[2], 18)
end)

test('measure_cell_px falls back immediately without an attached UI (headless)', function()
  measure._reset()
  local orig_tty = vim.tty
  local requested = false
  vim.tty = {
    request = function()
      requested = true
    end,
  }
  -- CSI 16 t can only be answered by an attached terminal UI
  assert_eq(#vim.api.nvim_list_uis(), 0, 'headless test harness has no attached UI')
  local got = nil
  measure.measure_cell_px({ default_cell_px = { 7, 14 } }, function(res)
    got = res
  end)
  vim.tty = orig_tty
  assert_eq(requested, false, 'no CSI 16 t request without an attached UI')
  assert_eq(got[1], 7)
  assert_eq(got[2], 14)
  assert_eq(measure.get_cell_px()[1], 7)
end)

test('measure_cell_px parses mocked vim.tty.request async response', function()
  measure._reset()
  local orig_tty = vim.tty
  local orig_list_uis = vim.api.nvim_list_uis
  vim.api.nvim_list_uis = function()
    return { { ui = 1 } }
  end
  local calls = 0
  vim.tty = {
    request = function(seq, opts, cb)
      assert_eq(seq, '\027[16t')
      assert_eq(opts.timeout, 200)
      vim.defer_fn(function()
        cb(nil, '\027[6;22;11t')
      end, 5)
    end,
  }
  local got = nil
  measure.measure_cell_px({ timeout = 200, default_cell_px = { 10, 20 } }, function(res)
    calls = calls + 1
    got = res
  end)
  vim.wait(100, function()
    return got ~= nil
  end, 5)
  -- Wait past the measurement timeout: a successful response must cancel the fallback timer
  drain_loop(250)
  vim.tty = orig_tty
  vim.api.nvim_list_uis = orig_list_uis
  assert_true(got ~= nil, 'callback fired')
  assert_eq(calls, 1, 'timeout fallback does not fire after a successful response')
  assert_eq(got[1], 11)
  assert_eq(got[2], 22)
end)

test('measure_cell_px falls back exactly once when CSI 16 t is never answered', function()
  measure._reset()
  local orig_tty = vim.tty
  local orig_list_uis = vim.api.nvim_list_uis
  vim.api.nvim_list_uis = function()
    return { { ui = 1 } }
  end
  local requests = 0
  vim.tty = {
    request = function()
      requests = requests + 1
      -- Terminal never answers: only the internal timeout may settle the measurement.
    end,
  }
  local calls = {}
  measure.measure_cell_px({ timeout = 40, default_cell_px = { 8, 16 } }, function(res)
    table.insert(calls, res)
  end)
  -- A concurrent caller must join the in-flight measurement instead of starting a new one
  measure.measure_cell_px({ timeout = 40, default_cell_px = { 8, 16 } }, function(res)
    table.insert(calls, res)
  end)
  vim.wait(500, function()
    return #calls == 2
  end, 5)
  assert_eq(requests, 1, 'single in-flight CSI 16 t request')
  assert_eq(#calls, 2, 'both pending callbacks flushed on timeout')
  assert_eq(calls[1][1], 8, 'first callback got fallback width')
  assert_eq(calls[2][2], 16, 'second callback got fallback height')
  assert_eq(measure.get_cell_px()[1], 8, 'fallback cached after timeout')

  -- The timer must not fire a second time after it settled the measurement
  drain_loop(150)
  assert_eq(#calls, 2, 'timeout fallback fires only once')

  measure._reset()
  vim.tty = orig_tty
  vim.api.nvim_list_uis = orig_list_uis
end)

test('measure_cell_px closes its timeout timer when vim.tty.request throws', function()
  measure._reset()
  local orig_tty = vim.tty
  local orig_list_uis = vim.api.nvim_list_uis
  vim.api.nvim_list_uis = function()
    return { { ui = 1 } }
  end
  vim.tty = {
    request = function()
      error('tty exploded')
    end,
  }
  local calls = {}
  measure.measure_cell_px({ timeout = 30, default_cell_px = { 6, 12 } }, function(res)
    table.insert(calls, res)
  end)
  assert_eq(#calls, 1, 'synchronous fallback when vim.tty.request throws')
  assert_eq(calls[1][1], 6)
  -- The armed timer must be stopped and closed, not fire a second time later
  drain_loop(150)
  assert_eq(#calls, 1, 'no duplicate fallback after the timeout would have fired')
  measure._reset()
  vim.tty = orig_tty
  vim.api.nvim_list_uis = orig_list_uis
end)

test('measure_cell_px only depends on vim.uv (never on the deprecated vim.loop)', function()
  measure._reset()
  local orig_tty = vim.tty
  local orig_list_uis = vim.api.nvim_list_uis
  local orig_loop = vim.loop
  vim.api.nvim_list_uis = function()
    return { { ui = 1 } }
  end
  vim.tty = {
    request = function(_, _opts, cb)
      vim.schedule(function()
        cb(nil, '\027[6;24;12t')
      end)
    end,
  }
  vim.loop = nil

  local calls = {}
  measure.measure_cell_px({ timeout = 200, default_cell_px = { 6, 12 } }, function(res)
    table.insert(calls, res)
  end)
  vim.wait(500, function()
    return #calls == 1
  end, 5)

  vim.loop = orig_loop
  vim.tty = orig_tty
  vim.api.nvim_list_uis = orig_list_uis
  measure._reset()

  assert_eq(#calls, 1, 'measurement completed without vim.loop')
  assert_eq(calls[1][1], 12, 'measured width from CSI 16 t')
  assert_eq(calls[1][2], 24, 'measured height from CSI 16 t')
end)

-- ---------------------------------------------------------------------------
-- 3. Mock daemon harness for RPC tests
-- ---------------------------------------------------------------------------
local function create_mock_spawner(opts)
  opts = opts or {}
  local procs = {}
  local spawn_count = 0

  local function spawner(cmd, sys_opts, on_exit)
    spawn_count = spawn_count + 1
    local idx = spawn_count
    local written = {}
    local closed_stdin = false
    local killed = false

    local proc = {
      idx = idx,
      cmd = cmd,
      written = written,
      is_killed = function()
        return killed
      end,
      is_stdin_closed = function()
        return closed_stdin
      end,
      emit_stdout = function(_, chunk)
        sys_opts.stdout(nil, chunk)
      end,
      exit = function(_, code)
        on_exit({ code = code or 0 })
      end,
      write = function(_, data)
        if data == nil then
          closed_stdin = true
          return
        end
        table.insert(written, data)
        if opts.on_write then
          opts.on_write(_, data, sys_opts, on_exit)
        end
      end,
      kill = function(_, _sig)
        killed = true
        if opts.exit_on_kill ~= false then
          on_exit({ code = 143 })
        end
      end,
    }
    table.insert(procs, proc)
    return proc
  end

  return {
    spawner = spawner,
    procs = procs,
    count = function()
      return spawn_count
    end,
  }
end

test('rpc find_binary follows priority order', function()
  rpc._reset({
    stat_fn = function(p)
      return p == '/fake/custom' or p == '/root/daemon/target/release/mathpeek-daemon'
    end,
  })
  local bin1 = rpc.find_binary('/fake/custom', '/root')
  assert_eq(bin1, '/fake/custom', 'custom daemon.path wins')

  local bin2 = rpc.find_binary(nil, '/root')
  assert_eq(bin2, '/root/daemon/target/release/mathpeek-daemon', 'fallback release binary')

  rpc._reset({
    stat_fn = function(p)
      return p == '/root/bin/mathpeek-daemon' or p == '/root/daemon/target/release/mathpeek-daemon'
    end,
  })
  local bin3 = rpc.find_binary(nil, '/root')
  assert_eq(bin3, '/root/bin/mathpeek-daemon', 'plugin bin/ precedes target/release')
end)

test('rpc handles NDJSON coalescing (粘包) and half-line splitting (半行拆包)', function()
  local mock = create_mock_spawner({
    on_write = function(proc, data)
      local msg = vim.json.decode(data)
      if msg.type == 'hello' then
        -- Send hello split across 3 chunks + start of nothing
        local hello = vim.json.encode({ type = 'hello', protocol = 1, version = '0.1.0' }) .. '\n'
        proc:emit_stdout(hello:sub(1, 10))
        proc:emit_stdout(hello:sub(11, 22))
        proc:emit_stdout(hello:sub(23))
      elseif msg.type == 'render' then
        -- Coalesce a dummy extra line + valid render response split mid-JSON
        local r1 = vim.json.encode({ type = 'render', id = 0, ok = true, png = 'AA==', w = 10, h = 20 })
        local r2 = vim.json.encode({ type = 'render', id = msg.id, ok = true, png = 'BBBB', w = 20, h = 40 })
        local combined = r1 .. '\n' .. r2 .. '\n'
        local mid = math.floor(#combined / 2)
        proc:emit_stdout(combined:sub(1, mid))
        proc:emit_stdout(combined:sub(mid + 1))
      end
    end,
  })

  rpc._reset({
    daemon_path = '/mock/daemon',
    stat_fn = function()
      return true
    end,
    spawn_fn = mock.spawner,
  })

  local got_err, got_resp
  rpc.render({ lang = 'latex', source = 'x^2', style = {} }, function(err, resp)
    got_err, got_resp = err, resp
  end)

  vim.wait(200, function()
    return got_resp ~= nil or got_err ~= nil
  end, 5)
  assert_nil(got_err)
  assert_true(got_resp ~= nil, 'response arrived')
  assert_eq(got_resp.png, 'BBBB', 'received matching id response across split/coalesced chunks')
end)

test('rpc single-flight coalescing and stale id discarding', function()
  local sent_ids = {}
  local active_proc = nil
  local mock = create_mock_spawner({
    on_write = function(proc, data)
      active_proc = proc
      local msg = vim.json.decode(data)
      if msg.type == 'hello' then
        proc:emit_stdout(vim.json.encode({ type = 'hello', protocol = 1, version = '0.1.0' }) .. '\n')
      elseif msg.type == 'render' then
        table.insert(sent_ids, msg.id)
      end
    end,
  })

  rpc._reset({
    daemon_path = '/mock/daemon',
    stat_fn = function()
      return true
    end,
    spawn_fn = mock.spawner,
  })

  local results = {}
  -- Submit 1 -> goes into pending during hello, then dispatched as id=1 once hello completes
  local id1 = rpc.render({ lang = 'latex', source = 'a' }, function(e, r)
    table.insert(results, { req = 1, err = e, resp = r })
  end)
  vim.wait(100, function()
    return #sent_ids == 1
  end, 5)
  assert_eq(sent_ids[1], id1, 'first request sent')

  -- While id1 is in-flight, send id2 and id3; id3 must overwrite id2 in pending slot!
  local id2 = rpc.render({ lang = 'latex', source = 'b' }, function(e, r)
    table.insert(results, { req = 2, err = e, resp = r })
  end)
  local id3 = rpc.render({ lang = 'latex', source = 'c' }, function(e, r)
    table.insert(results, { req = 3, err = e, resp = r })
  end)
  assert_eq(#sent_ids, 1, 'still only 1 in-flight while id2/id3 queued')

  -- Daemon replies to id1 (now stale because latest_id == id3)
  active_proc:emit_stdout(vim.json.encode({ type = 'render', id = id1, ok = true, png = 'OLD' }) .. '\n')
  vim.wait(100, function()
    return #sent_ids == 2
  end, 5)

  assert_eq(sent_ids[2], id3, 'id2 was coalesced away; id3 was dispatched next')
  -- Stale id1 and coalesced id2 must BOTH be reported as superseded (never silently dropped)
  for _, item in ipairs(results) do
    if item.req == 1 then
      assert_true(item.err ~= nil, 'stale id1 reported to its callback')
      assert_eq(item.err.kind, 'superseded', 'stale id1 reported as superseded')
      assert_nil(item.resp, 'stale id1 carries no response payload')
    elseif item.req == 2 then
      assert_eq(item.err.kind, 'superseded', 'coalesced id2 reported as superseded')
      assert_nil(item.resp, 'coalesced id2 carries no response payload')
    else
      error('unexpected callback for request ' .. tostring(item.req))
    end
  end

  -- Now reply to id3
  active_proc:emit_stdout(vim.json.encode({ type = 'render', id = id3, ok = true, png = 'NEW' }) .. '\n')
  vim.wait(100, function()
    for _, item in ipairs(results) do
      if item.req == 3 then
        return true
      end
    end
    return false
  end, 5)

  local got3 = nil
  for _, item in ipairs(results) do
    if item.req == 3 then
      got3 = item
    end
  end
  assert_true(got3 ~= nil and got3.resp.png == 'NEW', 'latest request delivered')
  local _ = id2
end)

test('rpc timeout kills daemon and recovers lazily on next request', function()
  local mock = create_mock_spawner({
    on_write = function(proc, data)
      local msg = vim.json.decode(data)
      if msg.type == 'hello' then
        proc:emit_stdout(vim.json.encode({ type = 'hello', protocol = 1, version = '0.1.0' }) .. '\n')
      elseif msg.type == 'render' then
        if msg.source == 'hang' then
          -- Intentionally do not reply so timeout triggers
          return
        end
        proc:emit_stdout(vim.json.encode({ type = 'render', id = msg.id, ok = true, png = 'OK' }) .. '\n')
      end
    end,
  })

  rpc._reset({
    daemon_path = '/mock/daemon',
    timeout_ms = 30,
    stat_fn = function()
      return true
    end,
    spawn_fn = mock.spawner,
  })

  local err1
  rpc.render({ lang = 'latex', source = 'hang' }, function(e)
    err1 = e
  end)
  vim.wait(200, function()
    return err1 ~= nil
  end, 5)
  assert_eq(err1.kind, 'timeout', 'first request timed out')
  assert_true(mock.procs[1]:is_killed(), 'timed-out daemon killed')

  -- Next request lazily respawns daemon #2
  local err2, resp2
  rpc.render({ lang = 'latex', source = 'good' }, function(e, r)
    err2, resp2 = e, r
  end)
  vim.wait(200, function()
    return resp2 ~= nil or err2 ~= nil
  end, 5)
  assert_nil(err2)
  assert_eq(mock.count(), 2, 'daemon lazily respawned')
  assert_eq(resp2.png, 'OK')
end)

test('rpc circuit-breaks after 3 crashes within 60s and notifies once', function()
  local fake_now = 100000
  local notify_count = 0
  local orig_notify = vim.notify
  vim.notify = function(_msg, _level)
    notify_count = notify_count + 1
  end

  local mock = create_mock_spawner({
    on_write = function(proc, data)
      local msg = vim.json.decode(data)
      if msg.type == 'hello' then
        -- Crash immediately on hello!
        proc:exit(1)
      end
    end,
  })

  rpc._reset({
    daemon_path = '/mock/daemon',
    stat_fn = function()
      return true
    end,
    spawn_fn = mock.spawner,
    now_ms_fn = function()
      return fake_now
    end,
  })

  for i = 1, 3 do
    fake_now = fake_now + 5000
    local err
    rpc.render({ lang = 'latex', source = 'x' }, function(e)
      err = e
    end)
    vim.wait(100, function()
      return err ~= nil
    end, 5)
    assert_true(err ~= nil, 'crash ' .. i .. ' reported')
  end

  assert_true(rpc.status().disabled, 'circuit breaker tripped after 3 crashes in 60s')
  assert_eq(notify_count, 1, 'notified exactly once')

  -- 4th call must not spawn another process and must not notify again
  local err4
  rpc.render({ lang = 'latex', source = 'y' }, function(e)
    err4 = e
  end)
  drain_loop(20)
  vim.notify = orig_notify

  assert_eq(mock.count(), 3, 'no spawn after circuit breaker tripped')
  assert_eq(notify_count, 1, 'still only 1 notification')
  assert_true(err4 ~= nil and err4.kind == 'protocol')
end)

test('rpc rejects mismatched protocol version and disables with one notice', function()
  local notify_count = 0
  local orig_notify = vim.notify
  vim.notify = function()
    notify_count = notify_count + 1
  end

  local mock = create_mock_spawner({
    on_write = function(proc, data)
      local msg = vim.json.decode(data)
      if msg.type == 'hello' then
        proc:emit_stdout(vim.json.encode({ type = 'hello', protocol = 99, version = '9.9.9' }) .. '\n')
      end
    end,
  })

  rpc._reset({
    daemon_path = '/mock/daemon',
    stat_fn = function()
      return true
    end,
    spawn_fn = mock.spawner,
  })

  local err
  rpc.render({ lang = 'latex', source = 'x' }, function(e)
    err = e
  end)
  vim.wait(100, function()
    return err ~= nil
  end, 5)
  vim.notify = orig_notify

  assert_true(rpc.status().disabled, 'disabled on protocol mismatch')
  assert_eq(notify_count, 1, 'notified once on protocol mismatch')
  assert_eq(err.kind, 'protocol')
end)

test('rpc shutdown sends shutdown message and closes stdin without counting as crash', function()
  local mock = create_mock_spawner({
    on_write = function(proc, data)
      local msg = vim.json.decode(data)
      if msg.type == 'hello' then
        proc:emit_stdout(vim.json.encode({ type = 'hello', protocol = 1, version = '0.1.0' }) .. '\n')
      end
    end,
  })
  rpc._reset({
    daemon_path = '/mock/daemon',
    stat_fn = function()
      return true
    end,
    spawn_fn = mock.spawner,
  })

  rpc.render({ lang = 'latex', source = 'x' }, function() end)
  vim.wait(100, function()
    return rpc.status().handshake_ok
  end, 5)

  rpc.shutdown()
  local proc = mock.procs[1]
  assert_true(proc:is_stdin_closed(), 'stdin closed on shutdown')
  local last_written = proc.written[#proc.written]
  local decoded = vim.json.decode(last_written)
  assert_eq(decoded.type, 'shutdown', 'sent shutdown message')
  assert_eq(rpc.status().crash_count, 0, 'shutdown does not record crash')
end)

test('rpc fails fast on an id == 0 protocol error during the hello handshake', function()
  local mock = create_mock_spawner({
    on_write = function(proc, data)
      local msg = vim.json.decode(data)
      if msg.type == 'hello' then
        -- Malformed hello: the daemon cannot parse it and answers with an
        -- uncorrelated id == 0 protocol error instead of a hello response.
        proc:emit_stdout(vim.json.encode({
          type = 'render',
          id = 0,
          ok = false,
          error = { kind = 'protocol', message = 'invalid request JSON: expected hello' },
        }) .. '\n')
      end
    end,
  })

  rpc._reset({
    daemon_path = '/mock/daemon',
    timeout_ms = 5000,
    stat_fn = function()
      return true
    end,
    spawn_fn = mock.spawner,
  })

  local started = vim.uv.hrtime()
  local err
  rpc.render({ lang = 'latex', source = 'x' }, function(e)
    err = e
  end)
  local waited = vim.wait(1000, function()
    return err ~= nil
  end, 5)
  local elapsed_ms = (vim.uv.hrtime() - started) / 1e6

  assert_true(waited, 'handshake protocol error reported to the callback')
  assert_true(elapsed_ms < 1000, string.format('failed fast (%.0fms) instead of the 5000ms timeout', elapsed_ms))
  assert_eq(err.kind, 'protocol')
  assert_true(err.message:find('invalid request JSON', 1, true) ~= nil, 'daemon message propagated to callback')
  assert_true(mock.procs[1]:is_killed(), 'unusable daemon process killed')
  assert_eq(rpc.status().running, false, 'process state cleared')
  assert_eq(rpc.status().has_pending, false, 'pending slot drained')
  assert_eq(rpc.status().crash_count, 1, 'handshake failure recorded as a crash')
end)

test('rpc superseded callback fires for an in-flight response that lost the race', function()
  local mock = create_mock_spawner({
    on_write = function(proc, data)
      local msg = vim.json.decode(data)
      if msg.type == 'hello' then
        proc:emit_stdout(vim.json.encode({ type = 'hello', protocol = 1, version = '0.1.0' }) .. '\n')
      end
    end,
  })
  rpc._reset({
    daemon_path = '/mock/daemon',
    stat_fn = function()
      return true
    end,
    spawn_fn = mock.spawner,
  })

  local in_flight
  rpc.render({ lang = 'latex', source = 'first' }, function(e, r)
    in_flight = { err = e, resp = r }
  end)
  vim.wait(100, function()
    return rpc.status().has_in_flight
  end, 5)

  -- Queue a newer request so latest_id moves past the in-flight one
  rpc.render({ lang = 'latex', source = 'second' }, function() end)

  -- Late answer for the in-flight id must be reported, not silently dropped
  mock.procs[1]:emit_stdout(vim.json.encode({ type = 'render', id = 1, ok = true, png = 'LATE' }) .. '\n')
  vim.wait(200, function()
    return in_flight ~= nil
  end, 5)

  assert_true(in_flight ~= nil, 'in-flight callback received a result')
  assert_eq(in_flight.err and in_flight.err.kind, 'superseded', 'reported as superseded')
  assert_nil(in_flight.resp, 'no stale response payload delivered')
end)

-- ---------------------------------------------------------------------------
-- 4. ui/img.lua isolation & anti-flicker ordering
-- ---------------------------------------------------------------------------
test('ui/img calls set(new) before del(old) and supports move & hide', function()
  img._reset()
  local orig_ui = vim.ui
  local calls = {}
  local next_img_id = 100

  vim.ui = {
    img = {
      set = function(data_or_id, opts)
        if type(data_or_id) == 'string' then
          next_img_id = next_img_id + 1
          table.insert(calls, { op = 'set_new', id = next_img_id, opts = opts })
          return next_img_id
        else
          table.insert(calls, { op = 'move', id = data_or_id, opts = opts })
          return data_or_id
        end
      end,
      del = function(id)
        table.insert(calls, { op = 'del', id = id })
      end,
    },
  }

  local id1 = img.show('PNG1', { row = 5, col = 3, width = 10, height = 2, zindex = 50 })
  assert_eq(id1, 101)
  assert_eq(img.current_id(), 101)

  -- Second show must set 102 BEFORE deleting 101
  local id2 = img.show('PNG2', { row = 5, col = 3, width = 12, height = 3, zindex = 50 })
  assert_eq(id2, 102)
  assert_eq(calls[2].op, 'set_new')
  assert_eq(calls[2].id, 102)
  assert_eq(calls[3].op, 'del')
  assert_eq(calls[3].id, 101)

  -- move updates position without sending bytes
  local moved = img.move({ row = 8, col = 4, width = 12, height = 3, zindex = 50 })
  assert_true(moved)
  assert_eq(calls[4].op, 'move')
  assert_eq(calls[4].id, 102)
  assert_eq(calls[4].opts.row, 8)

  -- hide deletes active id
  img.hide()
  assert_nil(img.current_id())
  assert_eq(calls[5].op, 'del')
  assert_eq(calls[5].id, 102)

  vim.ui = orig_ui
end)

test('ui/img preserves old id if set fails and notifies once when unavailable', function()
  img._reset()
  local orig_ui = vim.ui
  local orig_notify = vim.notify
  local notices = 0
  vim.notify = function()
    notices = notices + 1
  end

  vim.ui = {}
  local id_a, err_a = img.show('PNG', { row = 1, col = 1, width = 2, height = 1 })
  local id_b = img.show('PNG', { row = 1, col = 1, width = 2, height = 1 })
  assert_nil(id_a)
  assert_nil(id_b)
  assert_true(err_a ~= nil)
  assert_eq(notices, 1, 'notifies only once when vim.ui.img is missing')

  -- Now simulate failure on second frame: old id must stay active
  img._reset()
  local del_called = false
  local count = 0
  vim.ui = {
    img = {
      set = function()
        count = count + 1
        if count == 1 then
          return 77
        end
        error('boom')
      end,
      del = function()
        del_called = true
      end,
    },
  }
  local ok_id = img.show('PNG1', { row = 2, col = 2, width = 4, height = 2 })
  assert_eq(ok_id, 77)
  local fail_id = img.show('PNG2', { row = 2, col = 2, width = 4, height = 2 })
  assert_nil(fail_id)
  assert_eq(img.current_id(), 77, 'old id preserved when new set fails')
  assert_true(not del_called, 'old id not deleted on failure')

  vim.ui = orig_ui
  vim.notify = orig_notify
end)

-- ---------------------------------------------------------------------------
-- 5. ui/window.lua placement & cursor-line avoidance
-- ---------------------------------------------------------------------------
test('window.compute_layout prefers below cursor and converts border to 1-indexed img coords', function()
  local layout = window.compute_layout({
    width = 18,
    height = 3,
    border = 'rounded',
    cursor_row = 5,
    cursor_col = 10,
    screen_lines = 24,
    screen_cols = 80,
    zindex = 50,
  })
  -- cursor_row=5 (1-indexed) => 0-indexed row 4; float starts at row 5 (below cursor)
  assert_eq(layout.placement, 'below')
  assert_eq(layout.win_row, 5)
  assert_eq(layout.win_col, 9)
  -- rounded border has top=1, left=1 => 0-indexed content (6, 10) => 1-indexed img (7, 11)
  assert_eq(layout.img.row, 7)
  assert_eq(layout.img.col, 11)
  assert_eq(layout.img.width, 18)
  assert_eq(layout.img.height, 3)
  -- Cursor row 0-indexed (4) must be outside [win_row, win_row + outer_height - 1]
  assert_true(layout.win_row > 4, 'does not cover cursor row')
end)

test('window.compute_layout flips above cursor when space below is insufficient and never covers cursor', function()
  local layout = window.compute_layout({
    width = 20,
    height = 4,
    border = 'rounded', -- outer_height = 6
    cursor_row = 22, -- 0-indexed 21; space_below = 24 - 22 = 2 (< 6)
    cursor_col = 75, -- clamps horizontally
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(layout.placement, 'above')
  -- Ends right above cursor row (0-indexed 21): win_row + 6 == 21 => win_row == 15
  assert_eq(layout.win_row, 15)
  assert_true(layout.win_row + layout.outer_height <= 21, 'does not overlap cursor row')
  assert_eq(layout.win_col + layout.outer_width, 80, 'clamped to right edge')
  assert_eq(layout.img.row, 17, '1-indexed content row (15 + 1 border + 1)')
end)

test('window.compute_layout clamps height if neither above nor below fits completely', function()
  local layout = window.compute_layout({
    width = 10,
    height = 20,
    border = 'none',
    cursor_row = 6, -- 0-indexed 5; above=5, below=4
    cursor_col = 1,
    screen_lines = 10,
    screen_cols = 80,
  })
  assert_eq(layout.placement, 'above')
  assert_eq(layout.height, 5)
  assert_eq(layout.win_row, 0)
  assert_true(layout.win_row + layout.outer_height <= 5, 'never overlaps cursor row 5')
end)

test('window.compute_layout degrades to a borderless float on extremely flat splits', function()
  -- 4 usable rows with the cursor on row 2: below=2 rows, above=1 row, but a
  -- rounded border needs 2 rows of chrome. It must degrade instead of covering
  -- the cursor line or being clamped below one row.
  local layout = window.compute_layout({
    width = 12,
    height = 5,
    border = 'rounded',
    cursor_row = 2,
    cursor_col = 1,
    screen_lines = 4,
    screen_cols = 80,
  })
  assert_true(layout ~= nil, 'layout still produced after degradation')
  assert_eq(layout.border, 'none', 'border degraded to none')
  assert_eq(layout.offsets.top, 0, 'no top border offset')
  assert_eq(layout.offsets.bottom, 0, 'no bottom border offset')
  assert_eq(layout.outer_height, layout.height, 'outer height equals content height')
  assert_true(layout.height >= 1, 'at least one content row remains')
  local cursor_row_0 = 1
  assert_true(
    layout.win_row > cursor_row_0 or layout.win_row + layout.outer_height - 1 < cursor_row_0,
    'degraded float never covers the cursor row'
  )
  -- Image coordinates must follow the borderless layout (no +1 border shift)
  assert_eq(layout.img.row, layout.win_row + 1)
  assert_eq(layout.img.col, layout.win_col + 1)
end)

test('window refuses to open when not even one content row fits next to the cursor', function()
  assert_nil(
    window.compute_layout({
      width = 10,
      height = 4,
      border = 'rounded',
      cursor_row = 1,
      cursor_col = 1,
      screen_lines = 1,
      screen_cols = 80,
    }),
    'no layout when the screen has only the cursor row'
  )

  window.close()
  local geom = window.open_or_update({
    width = 10,
    height = 4,
    border = 'rounded',
    cursor_row = 1,
    cursor_col = 1,
    screen_lines = 1,
    screen_cols = 80,
  })
  assert_nil(geom, 'open_or_update returns nil instead of covering the cursor row')
  assert_true(not window.is_open(), 'no float was opened')

  -- An already visible frame must be left untouched by the refused update
  local ok_geom = window.open_or_update({
    width = 16,
    height = 2,
    border = 'rounded',
    cursor_row = 5,
    cursor_col = 3,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_true(ok_geom ~= nil and window.is_open())
  local before = vim.api.nvim_win_get_config(window.winid())
  local refused = window.open_or_update({
    width = 16,
    height = 2,
    border = 'rounded',
    cursor_row = 1,
    cursor_col = 1,
    screen_lines = 1,
    screen_cols = 80,
  })
  assert_nil(refused, 'refused update returns nil')
  assert_true(window.is_open(), 'existing float still open')
  local after = vim.api.nvim_win_get_config(window.winid())
  assert_eq(after.row, before.row, 'existing float row unchanged')
  assert_eq(after.height, before.height, 'existing float height unchanged')
  window.close()
end)

test('window opens real focusable=false float, supports DiagnosticWarn footer and clears footer cleanly', function()
  window.close()
  local geom = window.open_or_update({
    width = 16,
    height = 2,
    border = 'rounded',
    cursor_row = 2,
    cursor_col = 3,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_true(window.is_open())
  local cfg = vim.api.nvim_win_get_config(geom.winid)
  assert_eq(cfg.focusable, false, 'float must not be focusable')

  assert_true(window.set_error_status('compile error: bad token', { border = 'rounded' }))
  assert_eq(vim.wo[geom.winid].winhighlight, 'FloatBorder:DiagnosticWarn')

  -- Transition back to clean frame should clear footer without error
  window.open_or_update({
    width = 16,
    height = 2,
    border = 'rounded',
    cursor_row = 2,
    cursor_col = 3,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(vim.wo[geom.winid].winhighlight, '')
  window.close()
  assert_true(not window.is_open())
end)

-- ---------------------------------------------------------------------------
-- 5b. `position` modes: formula anchoring, corner pinning, space accounting
-- ---------------------------------------------------------------------------
test('window knows the supported position names and normalizes unknown values', function()
  for _, name in ipairs(window.POSITIONS) do
    assert_true(window.is_position(name), 'supported position: ' .. name)
    assert_eq(window.normalize_position(name), name)
  end
  assert_eq(window.is_position('sideways'), false)
  assert_eq(window.is_position(nil), false)
  assert_eq(window.normalize_position('sideways'), 'cursor-below', 'unknown position falls back to cursor-below')
  assert_eq(window.normalize_position(nil), 'cursor-below')
end)

test('window.compute_layout formula-above prefers above the block, then below, then clips outside the block', function()
  local above = window.compute_layout({
    width = 20,
    height = 4,
    border = 'none',
    position = 'formula-above',
    cursor_row = 10,
    cursor_col = 5,
    anchor_top = 10,
    anchor_bottom = 12,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(above.mode, 'formula-above')
  assert_eq(above.placement, 'above')
  assert_true(above.from_anchor, 'anchored to the formula block')
  assert_eq(above.win_row, 5)
  assert_true(above.win_row + above.outer_height <= 9, 'float sits entirely above the formula start row')
  assert_eq(above.img.row, 6, 'borderless image row is win_row + 1')

  -- No room above the block -> below it
  local below = window.compute_layout({
    width = 20,
    height = 4,
    border = 'none',
    position = 'formula-above',
    cursor_row = 2,
    cursor_col = 5,
    anchor_top = 2,
    anchor_bottom = 2,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(below.placement, 'below')
  assert_true(below.from_anchor, 'still anchored to the block, just on the other side')
  -- 0-indexed row right below the block (screen row 2) is 2
  assert_eq(below.win_row, 2)

  -- Neither side fits fully, but the block leaves rows above it -> clip into
  -- that outside strip instead of covering the formula block.
  local clipped = window.compute_layout({
    width = 20,
    height = 8,
    border = 'none',
    position = 'formula-above',
    cursor_row = 8,
    cursor_col = 5,
    anchor_top = 8,
    anchor_bottom = 8,
    screen_lines = 10,
    screen_cols = 80,
  })
  assert_eq(clipped.placement, 'above', 'clipped on the roomier outside side')
  assert_true(clipped.from_anchor, 'still anchored outside the formula block')
  assert_eq(clipped.win_row, 0)
  assert_eq(clipped.height, 7, 'clipped to the 7 rows above the block')
  assert_true(clipped.win_row + clipped.outer_height <= 7, 'never enters the formula block')

  -- The block fills the whole screen vertically: cursor-only avoidance is the
  -- last resort, and it still never covers the cursor row.
  local fallback = window.compute_layout({
    width = 20,
    height = 8,
    border = 'none',
    position = 'formula-above',
    cursor_row = 5,
    cursor_col = 5,
    anchor_top = 1,
    anchor_bottom = 10,
    screen_lines = 10,
    screen_cols = 80,
  })
  assert_eq(fallback.placement, 'below', 'cursor fallback picks the roomier cursor side')
  assert_true(not fallback.from_anchor, 'degraded to cursor-row anchoring')
  assert_eq(fallback.win_row, 5)
  assert_eq(fallback.height, 5, 'shrunk to the space below the cursor row')
  assert_true(fallback.win_row > 4, 'never covers cursor row 5')
end)

test('window.compute_layout formula-below prefers below the block and flips above when needed', function()
  local below = window.compute_layout({
    width = 20,
    height = 4,
    border = 'none',
    position = 'formula-below',
    cursor_row = 11,
    cursor_col = 5,
    anchor_top = 10,
    anchor_bottom = 12,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(below.placement, 'below')
  assert_eq(below.win_row, 12)
  assert_true(below.from_anchor)

  -- Block near the bottom: below does not fit, so go above it instead
  local above = window.compute_layout({
    width = 20,
    height = 4,
    border = 'none',
    position = 'formula-below',
    cursor_row = 21,
    cursor_col = 5,
    anchor_top = 20,
    anchor_bottom = 22,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(above.placement, 'above')
  assert_eq(above.win_row, 15)
  assert_true(above.from_anchor)
end)

test('window.compute_layout never places a tall float inside the formula block', function()
  -- Regression: a display block spanning screen rows 12..22 with a float that
  -- would need 18 rows. Neither side fits fully; the float must be clipped into
  -- the outside space (rows 1..11 above the block) instead of degrading to
  -- cursor-only avoidance, which would cover the block being previewed.
  local above = window.compute_layout({
    width = 40,
    height = 18,
    border = 'none',
    position = 'formula-above',
    cursor_row = 18,
    cursor_col = 1,
    anchor_top = 12,
    anchor_bottom = 22,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_true(above ~= nil, 'layout produced for the tall formula')
  assert_eq(above.mode, 'formula-above')
  assert_eq(above.placement, 'above', 'clipped on the roomier outside side')
  assert_true(above.from_anchor, 'still anchored to the formula block')
  assert_eq(above.win_row, 0)
  assert_eq(above.height, 11, 'clipped to the 11 rows above the block')
  assert_true(above.win_row + above.outer_height <= 12 - 1, 'float stays strictly above row 12')
  assert_true(above.win_row + above.outer_height - 1 < 11, 'never enters the formula block')

  -- formula-below with the same block: below it only 2 rows remain, so the
  -- float flips to the roomier outside side instead of covering the block.
  local below = window.compute_layout({
    width = 40,
    height = 18,
    border = 'none',
    position = 'formula-below',
    cursor_row = 18,
    cursor_col = 1,
    anchor_top = 12,
    anchor_bottom = 22,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(below.placement, 'above')
  assert_true(below.from_anchor)
  assert_true(below.win_row + below.outer_height <= 12 - 1, 'float stays outside the block')

  -- Round border: the outside strip must still be honoured when it is thinner
  -- than the border, by degrading the float to borderless.
  local thin = window.compute_layout({
    width = 40,
    height = 18,
    border = 'rounded',
    position = 'formula-above',
    cursor_row = 20,
    cursor_col = 1,
    anchor_top = 2,
    anchor_bottom = 23,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(thin.border, 'none', 'border degraded to fit the single outside row')
  assert_eq(thin.placement, 'above')
  assert_eq(thin.height, 1)
  assert_eq(thin.win_row + thin.outer_height, 1, 'float ends just above the block')
end)

test('window.available_cells sizes the render against the formula block outside space', function()
  -- Cursor row 18 has 17 rows above it, but the block spanning 12..22 leaves only
  -- 11 rows above it: the render budget must follow the outside space so the
  -- image is scaled down instead of clipped into the formula.
  local cols, rows = window.available_cells({
    border = 'none',
    position = 'formula-above',
    cursor_row = 18,
    cursor_col = 1,
    anchor_top = 12,
    anchor_bottom = 22,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(cols, 80)
  assert_eq(rows, 11, 'outside rows, not the 17 cursor rows above')

  -- With a border, the two border rows are reserved from the outside space.
  local _, bordered = window.available_cells({
    border = 'rounded',
    position = 'formula-below',
    cursor_row = 18,
    cursor_col = 1,
    anchor_top = 12,
    anchor_bottom = 22,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(bordered, 9, 'outside rows minus two border rows')
  assert_true(bordered <= 11, 'never exceeds the space outside the block')

  -- Block fills the screen vertically: placement falls back to cursor avoidance,
  -- so the cursor-side budget applies again.
  local _, fallback = window.available_cells({
    border = 'none',
    position = 'formula-above',
    cursor_row = 18,
    cursor_col = 1,
    anchor_top = 1,
    anchor_bottom = 24,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(fallback, 17, 'no outside space at all: cursor-side budget')
end)

test('window.compute_layout corner positions pin to an edge and never cover the cursor row', function()
  local top_right = window.compute_layout({
    width = 10,
    height = 3,
    border = 'none',
    position = 'top-right',
    cursor_row = 10,
    cursor_col = 5,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(top_right.mode, 'top-right')
  assert_eq(top_right.win_row, 0)
  assert_eq(top_right.win_col, 70)
  assert_eq(top_right.placement, 'above')

  local bottom_left = window.compute_layout({
    width = 10,
    height = 3,
    border = 'none',
    position = 'bottom-left',
    cursor_row = 10,
    cursor_col = 5,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(bottom_left.win_row, 21)
  assert_eq(bottom_left.win_col, 0)
  assert_eq(bottom_left.placement, 'below')

  -- The pinned corner would cover the cursor row -> flip vertically
  local flipped_top = window.compute_layout({
    width = 10,
    height = 3,
    border = 'none',
    position = 'top-right',
    cursor_row = 2,
    cursor_col = 5,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(flipped_top.win_row, 21)
  assert_eq(flipped_top.placement, 'below', 'flipped to the opposite corner')

  local flipped_bottom = window.compute_layout({
    width = 10,
    height = 3,
    border = 'none',
    position = 'bottom-right',
    cursor_row = 23,
    cursor_col = 5,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(flipped_bottom.win_row, 0)
  assert_eq(flipped_bottom.placement, 'above', 'flipped to the opposite corner')

  -- Neither corner avoids the cursor row -> shrink into cursor-only avoidance
  local escaped = window.compute_layout({
    width = 10,
    height = 24,
    border = 'none',
    position = 'top-right',
    cursor_row = 10,
    cursor_col = 5,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(escaped.placement, 'below')
  assert_eq(escaped.win_row, 10)
  assert_eq(escaped.height, 14, 'shrunk below the cursor row')
  assert_true(escaped.win_row > 9, 'cursor row 10 is never covered')
end)

test('window.compute_layout keeps cursor-above/cursor-below semantics', function()
  local above = window.compute_layout({
    width = 10,
    height = 3,
    border = 'none',
    position = 'cursor-above',
    cursor_row = 10,
    cursor_col = 5,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(above.placement, 'above')
  assert_eq(above.win_row, 6)

  local below = window.compute_layout({
    width = 10,
    height = 3,
    border = 'none',
    position = 'cursor-below',
    cursor_row = 10,
    cursor_col = 5,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(below.placement, 'below')
  assert_eq(below.win_row, 10)

  local legacy = window.compute_layout({
    width = 10,
    height = 3,
    border = 'none',
    cursor_row = 10,
    cursor_col = 5,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(legacy.mode, 'cursor-below', 'omitting position keeps cursor-following placement')
  assert_eq(legacy.win_row, 10)
  assert_eq(legacy.win_col, 4, 'cursor-following keeps the cursor column')
end)

test('window.compute_layout degrades to borderless for formula positions on flat splits', function()
  local layout = window.compute_layout({
    width = 12,
    height = 5,
    border = 'rounded',
    position = 'formula-above',
    cursor_row = 2,
    cursor_col = 1,
    anchor_top = 2,
    anchor_bottom = 2,
    screen_lines = 4,
    screen_cols = 80,
  })
  assert_true(layout ~= nil, 'layout still produced after degradation')
  assert_eq(layout.border, 'none')
  assert_eq(layout.outer_height, layout.height)
  assert_eq(layout.placement, 'below')
  assert_eq(layout.win_row, 2)
  assert_eq(layout.height, 2)
  local cursor_row_0 = 1
  assert_true(
    layout.win_row > cursor_row_0 or layout.win_row + layout.outer_height - 1 < cursor_row_0,
    'degraded float never covers the cursor row'
  )
  assert_eq(layout.img.row, layout.win_row + 1)
end)

test("window.border_offsets treats border='' as no border and never shifts img coords", function()
  local offsets = window.border_offsets('')
  assert_eq(offsets.top, 0, 'empty border top offset')
  assert_eq(offsets.right, 0, 'empty border right offset')
  assert_eq(offsets.bottom, 0, 'empty border bottom offset')
  assert_eq(offsets.left, 0, 'empty border left offset')

  local layout = window.compute_layout({
    width = 10,
    height = 2,
    border = '',
    position = 'formula-above',
    cursor_row = 8,
    cursor_col = 5,
    anchor_top = 8,
    anchor_bottom = 8,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_true(layout ~= nil)
  assert_eq(layout.offsets.top, 0)
  assert_eq(layout.offsets.left, 0)
  assert_eq(layout.img.row, layout.win_row + 1, 'empty border image row has no +1 border shift')
  assert_eq(layout.img.col, layout.win_col + 1, 'empty border image col has no +1 border shift')

  window.close()
  local geom = window.open_or_update({
    width = 10,
    height = 2,
    border = '',
    position = 'formula-above',
    cursor_row = 8,
    cursor_col = 5,
    anchor_top = 8,
    anchor_bottom = 8,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_true(geom ~= nil)
  assert_eq(geom.layout.border, '', 'empty border passes through to nvim_open_win')
  assert_eq(geom.row, geom.layout.win_row + 1, 'img row matches win.row + 1')
  assert_eq(geom.col, geom.layout.win_col + 1, 'img col matches win.col + 1')
  local cfg = vim.api.nvim_win_get_config(geom.winid)
  assert_eq(cfg.border, 'none', 'nvim_open_win renders an empty border as none')
  window.close()
end)

test('window.border_offsets cycles 1/2/4-element border tables like nvim_open_win', function()
  for _, border in ipairs({ { ' ' }, { ' ', ' ' }, { ' ', ' ', ' ', ' ' } }) do
    local offsets = window.border_offsets(border)
    assert_eq(offsets.top, 1, 'top offset for #border=' .. #border)
    assert_eq(offsets.right, 1, 'right offset for #border=' .. #border)
    assert_eq(offsets.bottom, 1, 'bottom offset for #border=' .. #border)
    assert_eq(offsets.left, 1, 'left offset for #border=' .. #border)
  end

  -- A 4-element table maps top/bottom to element 2 and right/left to element 4.
  local mixed = window.border_offsets({ '', ' ', '', '' })
  assert_eq(mixed.top, 1, 'top uses border[2]')
  assert_eq(mixed.bottom, 1, 'bottom cycles back to border[2]')
  assert_eq(mixed.right, 0, 'right uses border[4]')
  assert_eq(mixed.left, 0, 'left cycles back to border[4]')

  local layout = window.compute_layout({
    width = 10,
    height = 2,
    border = { ' ' },
    position = 'formula-above',
    cursor_row = 8,
    cursor_col = 5,
    anchor_top = 8,
    anchor_bottom = 8,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_true(layout ~= nil, 'layout produced for a 1-element border table')
  assert_eq(layout.offsets.top, 1, 'layout top offset')
  assert_eq(layout.offsets.bottom, 1, 'layout bottom offset')
  assert_eq(layout.outer_height, layout.height + 2, 'layout reserves top and bottom border rows')
  assert_eq(layout.img.row, layout.win_row + 2, '1-element border shifts img row by top offset')
  assert_eq(layout.img.col, layout.win_col + 2, '1-element border shifts img col by left offset')
end)

test('window.compute_layout applies align=center/right within the editing window', function()
  local function make(align, overrides)
    return window.compute_layout(vim.tbl_extend('force', {
      width = 20,
      height = 2,
      border = 'none',
      position = 'formula-above',
      align = align,
      cursor_row = 10,
      cursor_col = 2,
      anchor_top = 10,
      anchor_bottom = 10,
      screen_lines = 24,
      screen_cols = 80,
      win_col_start = 0,
      win_width = 80,
    }, overrides or {}))
  end

  local center = make('center')
  assert_eq(center.win_col, 30, 'center: (80 - 20) / 2')
  local right = make('right')
  assert_eq(right.win_col, 60, 'right: 80 - 20')

  -- cursor modes share the same horizontal alignment
  local cursor_center = make('center', { position = 'cursor-below' })
  assert_eq(cursor_center.win_col, 30)
  local cursor_right = make('right', { position = 'cursor-below' })
  assert_eq(cursor_right.win_col, 60)

  -- left keeps the existing anchor column (formula start / cursor)
  local left = make('left')
  assert_eq(left.win_col, 1, 'left keeps the formula start column')

  -- corners have explicit horizontal edges and ignore align
  local corner = make('center', { position = 'top-right' })
  assert_eq(corner.win_col, 60, 'top-right ignores align')

  -- alignment is relative to the editing window, clamped to the editor screen
  local split_center = make('center', { win_col_start = 40, win_width = 40 })
  assert_eq(split_center.win_col, 50, 'centered in the right split (40 + (40 - 20) / 2)')
  local split_right = make('right', { win_col_start = 40, win_width = 40 })
  assert_eq(split_right.win_col, 60, 'flush with the right edge of the split')
  local clamped = make('right', { win_col_start = 60, win_width = 30 })
  assert_eq(clamped.win_col, 60, 'clamped to screen_cols - outer_w')
  local clamped_center = make('center', { win_col_start = 60, win_width = 30 })
  assert_eq(clamped_center.win_col, 60, 'center also clamps to screen_cols - outer_w')
end)

test('window.open_or_update derives split window geometry for align', function()
  window.close()
  local buf = vim.api.nvim_create_buf(false, true)
  local lines = {}
  for i = 1, 20 do
    lines[i] = 'align filler ' .. i
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_win_set_buf(0, buf)

  local screen_cols = math.max(1, vim.o.columns or 80)
  local screen_lines = math.max(1, (vim.o.lines or 24) - (vim.o.cmdheight or 1))

  local function expected_col(win, align, outer_w)
    local pos = vim.api.nvim_win_get_position(win)
    local win_col_start = math.max(0, math.floor(pos[2]))
    local win_width = math.max(1, vim.api.nvim_win_get_width(win))
    local value
    if align == 'center' then
      value = win_col_start + math.floor((win_width - outer_w) / 2)
    else
      value = win_col_start + win_width - outer_w
    end
    return math.max(0, math.min(math.max(0, screen_cols - outer_w), value))
  end

  local function check(win, align)
    local geom = window.open_or_update({
      width = 10,
      height = 2,
      border = 'none',
      position = 'formula-below',
      align = align,
      cursor_row = 3,
      cursor_col = 1,
      screen_lines = screen_lines,
      screen_cols = screen_cols,
      win = win,
    })
    assert_true(geom ~= nil, 'float opened for align=' .. align)
    local outer_w = geom.layout.outer_width
    assert_eq(geom.layout.win_col, expected_col(win, align, outer_w), 'win_col for align=' .. align)
    assert_eq(geom.col, geom.layout.win_col + 1, 'img col derived from win_col')
    local cfg = vim.api.nvim_win_get_config(geom.winid)
    assert_eq(cfg.col, geom.layout.win_col, 'float config col matches layout')
  end

  -- Single window: center and right are relative to the whole editing window.
  local ok, err = pcall(function()
    check(0, 'center')
    check(0, 'right')

    -- Vertical split: the right window's own screen column and width drive align.
    vim.cmd('vsplit')
    local left_win = vim.api.nvim_get_current_win()
    local right_win = nil
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if w ~= left_win then
        right_win = w
      end
    end
    assert_true(right_win ~= nil, 'vsplit created a second window')
    vim.api.nvim_win_set_width(left_win, math.max(20, math.floor(screen_cols / 2)))
    local right_pos = vim.api.nvim_win_get_position(right_win)
    assert_true(right_pos[2] > 0, 'right split starts to the right of the editor edge')
    assert_true(vim.api.nvim_win_get_width(right_win) < screen_cols, 'right split is narrower than the screen')

    check(right_win, 'center')
    check(right_win, 'right')
  end)

  window.close()
  local wins = vim.api.nvim_tabpage_list_wins(0)
  if #wins > 1 then
    for _, w in ipairs(wins) do
      if vim.api.nvim_win_get_config(w).relative == '' then
        pcall(vim.api.nvim_win_close, w, true)
        break
      end
    end
  end
  if vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  assert_true(ok, tostring(err))
end)

test('init defaults expose align and setup falls back to left for invalid values', function()
  assert_eq(mathpeek.defaults.align, 'left', 'documented default align')
  local center = mathpeek.setup({ align = 'center', enabled = false })
  assert_eq(center.align, 'center', 'valid align kept')
  assert_eq(mathpeek.get_config().align, 'center')
  local bad = mathpeek.setup({ align = 'middle', enabled = false })
  assert_eq(bad.align, 'left', 'invalid align falls back to the plugin default')
  assert_eq(mathpeek.get_config().align, 'left')
end)

test('window.available_cells reports the content cells a float may use', function()
  local cols, rows = window.available_cells({
    border = 'rounded',
    cursor_row = 12,
    cursor_col = 5,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(cols, 78, 'two border columns are reserved')
  assert_eq(rows, 10, 'best cursor side minus two border rows')

  -- A multi-line block that extends below the cursor keeps the taller side above
  local acols, arows = window.available_cells({
    border = 'rounded',
    cursor_row = 21,
    cursor_col = 5,
    anchor_top = 20,
    anchor_bottom = 22,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(acols, 78)
  assert_eq(arows, 18)

  -- Flat split: the border is dropped, so the full height stays usable
  local fcols, frows = window.available_cells({
    border = 'rounded',
    cursor_row = 2,
    cursor_col = 1,
    screen_lines = 4,
    screen_cols = 80,
  })
  assert_eq(fcols, 80)
  assert_eq(frows, 2)

  -- Not even a content row: still report the 1x1 minimum
  local mcols, mrows = window.available_cells({
    border = 'rounded',
    cursor_row = 1,
    cursor_col = 1,
    screen_lines = 1,
    screen_cols = 80,
  })
  assert_eq(mcols, 1)
  assert_eq(mrows, 1)

  -- `position` changes where the float lands, not how much space it may use
  local tcols, trows = window.available_cells({
    border = 'rounded',
    position = 'top-right',
    cursor_row = 12,
    cursor_col = 5,
    screen_lines = 24,
    screen_cols = 80,
  })
  assert_eq(tcols, cols)
  assert_eq(trows, rows)
end)

test('window.resolve_anchor clamps scrolled-out anchors to the split window bounds', function()
  window.close()
  local buf = vim.api.nvim_create_buf(false, true)
  local lines = {}
  for i = 1, 60 do
    lines[i] = 'split filler ' .. i
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { 50, 0 })

  vim.cmd('split')
  local top_win = vim.api.nvim_get_current_win()
  vim.cmd('wincmd j')
  local bottom_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_cursor(bottom_win, { 50, 0 })

  local function win_top(win)
    return vim.api.nvim_win_get_position(win)[1] + 1
  end
  local function win_bottom(win)
    local pos = vim.api.nvim_win_get_position(win)
    return pos[1] + vim.api.nvim_win_get_height(win)
  end

  local screen_lines = math.max(1, (vim.o.lines or 24) - (vim.o.cmdheight or 1))

  -- Cleanup must survive assertion failures, otherwise later tests inherit the split.
  local function cleanup()
    if vim.api.nvim_win_is_valid(top_win) and #vim.api.nvim_tabpage_list_wins(0) > 1 then
      pcall(vim.api.nvim_win_close, top_win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end

  local ok, err = pcall(function()
    -- A. Block start scrolled above the bottom window: clamp to that window's top row.
    local w0 = vim.api.nvim_win_call(bottom_win, function()
      return vim.fn.line('w0')
    end)
    assert_true(w0 > 5, 'bottom window is scrolled down')
    assert_true(win_top(bottom_win) > 1, 'bottom window does not start at the editor top')
    local cursor_row = vim.fn.screenpos(bottom_win, 50, 1).row
    assert_true(cursor_row > win_top(bottom_win), 'formula line is inside the bottom window')

    local anchor_bottom_win = window.resolve_anchor({
      win = bottom_win,
      -- 0-indexed: block starts above the window and ends on the cursor line
      range = { w0 - 5, 0, 49, 0 },
    })
    assert_eq(anchor_bottom_win.top, win_top(bottom_win), 'clamped to the split window top')
    assert_true(anchor_bottom_win.top > 1)
    assert_eq(anchor_bottom_win.bottom, cursor_row)

    -- B. Block entirely below the top window: clamp to that window's last row.
    vim.api.nvim_win_set_cursor(top_win, { 1, 0 })
    local wlast = vim.api.nvim_win_call(top_win, function()
      return vim.fn.line('w$')
    end)
    assert_true(wlast < 40, 'top window shows the beginning of the buffer')
    assert_true(win_bottom(top_win) < screen_lines, 'top window ends above the editor bottom')

    local anchor_top_win = window.resolve_anchor({
      win = top_win,
      range = { wlast + 4, 0, wlast + 9, 0 },
      cursor_row = win_bottom(top_win),
      cursor_col = 1,
    })
    assert_eq(anchor_top_win.bottom, win_bottom(top_win), 'clamped to the split window bottom')
    assert_true(anchor_top_win.bottom < screen_lines)
  end)

  cleanup()
  assert_true(ok, tostring(err))
end)

test('window.resolve_anchor follows the last wrapped screen row of the formula', function()
  window.close()
  local long_line = '$' .. string.rep('x+', 30) .. 'y$'
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'intro', long_line, 'outro' })
  vim.api.nvim_win_set_buf(0, buf)

  vim.cmd('vsplit')
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_width(win, 20)
  vim.wo[win].wrap = true
  vim.api.nvim_win_set_cursor(win, { 2, 3 })

  local function cleanup()
    if vim.api.nvim_win_is_valid(win) and #vim.api.nvim_tabpage_list_wins(0) > 1 then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end

  local ok, err = pcall(function()
    local first_row = vim.fn.screenpos(win, 2, 1).row
    local last_col = #long_line
    local last_row = vim.fn.screenpos(win, 2, last_col).row
    assert_true(last_row > first_row, 'the formula line wraps over several screen rows')

    -- 0-indexed single-line range covering the whole line (ec = last byte offset)
    local anchor = window.resolve_anchor({
      win = win,
      range = { 1, 0, 1, last_col },
    })
    assert_eq(anchor.top, first_row, 'anchor top is the first screen row of the line')
    assert_eq(anchor.bottom, last_row, 'anchor bottom covers the last wrapped segment')
    assert_true(anchor.bottom > first_row)
  end)

  cleanup()
  assert_true(ok, tostring(err))
end)

test('window.open_or_update anchors to a formula range around the cursor line', function()
  window.close()
  local buf = vim.api.nvim_create_buf(false, true)
  local lines = {}
  for i = 1, 40 do
    lines[i] = 'filler ' .. i
  end
  lines[35] = 'Text $a+b$ end'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { 35, 10 })

  local cursor_sp = vim.fn.screenpos(0, 35, 1).row
  assert_true(cursor_sp > 2, 'formula line is far enough down the screen')

  -- Treesitter range is 0-indexed: line 35 -> row 34, columns 5..10
  local above = window.open_or_update({
    width = 8,
    height = 2,
    border = 'none',
    position = 'formula-above',
    range = { 34, 5, 34, 10 },
    win = 0,
  })
  assert_true(above ~= nil, 'float opened for the anchored frame')
  assert_eq(above.layout.placement, 'above')
  assert_true(above.layout.from_anchor, 'range produced a real anchor band')
  local cfg_above = vim.api.nvim_win_get_config(above.winid)
  assert_true(cfg_above.row + cfg_above.height <= cursor_sp - 1, 'float sits entirely above the formula line')

  -- Small buffer: a formula on line 1 has no room above, so formula-below applies
  local buf2 = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf2, 0, -1, false, { '$a+b$ here', 'second', 'third' })
  vim.api.nvim_win_set_buf(0, buf2)
  vim.api.nvim_win_set_cursor(0, { 1, 3 })
  local below = window.open_or_update({
    width = 8,
    height = 2,
    border = 'none',
    position = 'formula-below',
    range = { 0, 0, 0, 5 },
    win = 0,
  })
  assert_true(below ~= nil)
  assert_eq(below.layout.placement, 'below')
  local cfg_below = vim.api.nvim_win_get_config(below.winid)
  assert_eq(cfg_below.row, 1, 'float starts on the row just below the formula line')
  assert_true(cfg_below.row + cfg_below.height <= vim.o.lines - vim.o.cmdheight, 'float stays on screen')

  window.close()
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.api.nvim_buf_delete(buf2, { force = true })
end)

-- ---------------------------------------------------------------------------
-- 6. End-to-end plugin guard + init.render_expr + frame preservation
-- ---------------------------------------------------------------------------
test('plugin/mathpeek.lua guards < 0.13 and registers commands on 0.13', function()
  -- Simulate < 0.13: sourcing plugin/mathpeek.lua must exit silently without error or commands
  local orig_has = vim.fn.has
  vim.fn.has = function(feat)
    if feat == 'nvim-0.13' then
      return 0
    end
    return orig_has(feat)
  end
  vim.g.loaded_mathpeek = nil
  local ok_guard, err_guard = pcall(dofile, ROOT .. '/plugin/mathpeek.lua')
  assert_true(ok_guard, tostring(err_guard))
  assert_nil(vim.g.loaded_mathpeek, 'not loaded on < 0.13')
  assert_nil(vim.api.nvim_get_commands({})['MathpeekRender'], 'command not registered on < 0.13')

  -- Mock vim.fn.has('nvim-0.13') == 1 to verify command registration and parsing
  vim.fn.has = function(feat)
    if feat == 'nvim-0.13' then
      return 1
    end
    return orig_has(feat)
  end
  local ok_src, err_src = pcall(dofile, ROOT .. '/plugin/mathpeek.lua')
  vim.fn.has = orig_has
  assert_true(ok_src, tostring(err_src))
  assert_true(vim.g.loaded_mathpeek == true, 'loaded on 0.13')
  local cmds = vim.api.nvim_get_commands({})
  assert_true(cmds['MathpeekRender'] ~= nil, ':MathpeekRender registered')
  assert_true(cmds['MathpeekHide'] ~= nil, ':MathpeekHide registered')
end)

test('init.render_expr preserves previous frame with DiagnosticWarn footer on subsequent failure', function()
  window.close()
  img._reset()
  measure._reset()

  local png_b64 = vim.base64.encode(make_fake_png(80, 40))
  local last_req = nil
  local mock = create_mock_spawner({
    on_write = function(proc, data)
      local msg = vim.json.decode(data)
      if msg.type == 'hello' then
        proc:emit_stdout(vim.json.encode({ type = 'hello', protocol = 1, version = '0.1.0' }) .. '\n')
      elseif msg.type == 'render' then
        last_req = msg
        if msg.source == 'bad' then
          proc:emit_stdout(vim.json.encode({
            type = 'render',
            id = msg.id,
            ok = false,
            error = { kind = 'compile', message = 'unclosed delimiter' },
          }) .. '\n')
        else
          proc:emit_stdout(vim.json.encode({
            type = 'render',
            id = msg.id,
            ok = true,
            png = png_b64,
            w = 80,
            h = 40,
          }) .. '\n')
        end
      end
    end,
  })

  rpc._reset({
    daemon_path = '/mock/daemon',
    stat_fn = function()
      return true
    end,
    spawn_fn = mock.spawner,
  })

  local orig_ui = vim.ui
  local seq = 500
  local deleted = {}
  vim.ui = {
    img = {
      set = function()
        seq = seq + 1
        return seq
      end,
      del = function(id)
        table.insert(deleted, id)
      end,
    },
  }

  mathpeek.setup({ default_cell_px = { 10, 20 }, border = 'rounded' })

  local done1 = false
  local ok1 = nil
  mathpeek.render_expr('\\frac{a}{b}', {
    lang = 'latex',
    cursor_row = 3,
    cursor_col = 4,
    on_done = function(ok)
      ok1 = ok
      done1 = true
    end,
  })
  vim.wait(200, function()
    return done1
  end, 5)
  assert_true(ok1, 'first render succeeded')
  assert_eq(img.current_id(), 501)
  assert_true(window.is_open())
  assert_eq(last_req.lang, 'latex')

  -- Second render fails -> must preserve image 501 and switch border to DiagnosticWarn
  local done2 = false
  local ok2 = nil
  mathpeek.render_expr('bad', {
    lang = 'typst',
    cursor_row = 3,
    cursor_col = 4,
    on_done = function(ok)
      ok2 = ok
      done2 = true
    end,
  })
  vim.wait(200, function()
    return done2
  end, 5)
  assert_eq(ok2, false, 'second render reported failure')
  assert_eq(last_req.lang, 'typst')
  assert_eq(img.current_id(), 501, 'old frame preserved on failure')
  assert_eq(#deleted, 0, 'old image NOT deleted on failure')
  assert_eq(vim.wo[window.winid()].winhighlight, 'FloatBorder:DiagnosticWarn')

  -- :MathpeekHide cleans up both image and window
  vim.cmd('MathpeekHide')
  assert_nil(img.current_id())
  assert_true(not window.is_open())
  assert_eq(deleted[1], 501)

  -- :MathpeekRender command parsing (default latex vs explicit typst)
  vim.cmd('MathpeekRender \\alpha + \\beta')
  vim.wait(200, function()
    return img.current_id() == 502
  end, 5)
  assert_eq(last_req.lang, 'latex')
  assert_eq(last_req.source, '\\alpha + \\beta')

  vim.cmd('MathpeekRender typst sum_(i=1)^n x_i')
  vim.wait(200, function()
    return img.current_id() == 503
  end, 5)
  assert_eq(last_req.lang, 'typst')
  assert_eq(last_req.source, 'sum_(i=1)^n x_i')

  vim.cmd('MathpeekHide')
  vim.ui = orig_ui
end)

test('init.render_expr shows text error float when first frame fails', function()
  window.close()
  img._reset()
  measure._reset()

  local mock = create_mock_spawner({
    on_write = function(proc, data)
      local msg = vim.json.decode(data)
      if msg.type == 'hello' then
        proc:emit_stdout(vim.json.encode({ type = 'hello', protocol = 1, version = '0.1.0' }) .. '\n')
      elseif msg.type == 'render' then
        proc:emit_stdout(vim.json.encode({
          type = 'render',
          id = msg.id,
          ok = false,
          error = { kind = 'convert', message = 'unknown macro \\foo' },
        }) .. '\n')
      end
    end,
  })

  rpc._reset({
    daemon_path = '/mock/daemon',
    stat_fn = function()
      return true
    end,
    spawn_fn = mock.spawner,
  })

  local done = false
  local ok_res = nil
  mathpeek.render_expr('\\foo', {
    cursor_row = 4,
    cursor_col = 4,
    on_done = function(ok)
      ok_res = ok
      done = true
    end,
  })
  vim.wait(200, function()
    return done
  end, 5)

  assert_eq(ok_res, false)
  assert_nil(img.current_id())
  assert_true(window.is_open(), 'error text float opened on first-frame failure')
  local win = window.winid()
  assert_eq(vim.wo[win].winhighlight, 'FloatBorder:DiagnosticWarn')
  local buf = vim.api.nvim_win_get_buf(win)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_true(lines[1]:find('unknown macro', 1, true) ~= nil, 'error message displayed in float')

  window.close()
end)

test('init.render_expr forwards to the controller state machine and seq guard', function()
  window.close()
  img._reset()
  measure._reset()

  local png_b64 = vim.base64.encode(make_fake_png(80, 40))
  local calls = {}
  controller._reset({
    render_fn = function(req, cb)
      table.insert(calls, req)
      vim.schedule(function()
        cb(nil, { type = 'render', id = #calls, ok = true, png = png_b64, w = 80, h = 40 })
      end)
    end,
    config = {
      filetypes = { 'markdown', 'tex' },
      modes = { 'n', 'i' },
      debounce_ms = 35,
      scale = 1.0,
      oversample = 2.0,
      max_size = { 80, 24 },
      border = 'rounded',
      cache_size = 64,
      default_cell_px = { 10, 20 },
    },
  })
  assert_eq(controller.get_state(), 'Hidden')
  assert_eq(controller.is_enabled(), false, 'manual render must work without enable()')

  local done1, ok1 = false, nil
  mathpeek.render_expr('\\alpha', {
    lang = 'latex',
    cursor_row = 3,
    cursor_col = 4,
    on_done = function(ok)
      ok1 = ok
      done1 = true
    end,
  })
  assert_eq(controller.get_state(), 'Pending', 'manual render enters the controller Pending state')

  vim.wait(200, function()
    return done1
  end, 5)
  assert_true(ok1, 'manual render succeeded')
  local state1, info1 = controller.get_state()
  assert_eq(state1, 'Shown', 'manual render drives the controller to Shown')
  assert_eq(info1.seq, 1, 'manual render consumes the controller seq')
  assert_eq(info1.active_buf, vim.api.nvim_get_current_buf(), 'active buffer tracked by the controller')
  assert_true(info1.last_render_key ~= nil, 'render key recorded by the controller')
  assert_eq(#calls, 1)
  assert_eq(calls[1].lang, 'latex')
  assert_eq(calls[1].source, '\\alpha', 'manual source forwarded verbatim')

  -- A second manual render bumps seq and its result wins
  local done2, ok2, res2 = false, nil, nil
  mathpeek.render_expr('\\beta', {
    cursor_row = 3,
    cursor_col = 4,
    on_done = function(ok, res)
      ok2 = ok
      res2 = res
      done2 = true
    end,
  })
  vim.wait(200, function()
    return done2
  end, 5)
  assert_true(ok2, 'second manual render succeeded')
  assert_true(type(res2) == 'table' and res2.img_id ~= nil, 'on_done receives the applied image info')
  -- The fake PNG is 80x40 px; with oversample 2.0 the effective cell is 20x40 px,
  -- so the display size is 4x1 terminal cells (the PNG keeps 2x pixels per cell).
  assert_eq(res2.width_cells, 4, 'on_done reports cell-aligned width')
  assert_eq(res2.height_cells, 1, 'on_done reports cell-aligned height')
  local _, info2 = controller.get_state()
  assert_eq(info2.seq, 2, 'seq advanced for the second manual render')

  -- Empty expression fails through the same controller path without touching the daemon
  local empty_err = nil
  mathpeek.render_expr('', {
    on_done = function(ok, err)
      assert_eq(ok, false, 'empty expression reports failure')
      empty_err = err
    end,
  })
  assert_true(empty_err ~= nil and empty_err.kind == 'protocol', 'empty expression rejected as protocol error')
  assert_eq(#calls, 2, 'empty expression never reaches the daemon')

  window.close()
  controller._reset({})
  measure._reset()
  img._reset()
end)

test('init.render_expr reports superseded when hide() interrupts the render', function()
  window.close()
  img._reset()
  measure._reset()

  local fixed_config = {
    filetypes = { 'markdown', 'tex' },
    modes = { 'n', 'i' },
    debounce_ms = 35,
    scale = 1.0,
    max_size = { 80, 24 },
    border = 'rounded',
    cache_size = 64,
    default_cell_px = { 10, 20 },
  }

  -- 1. rpc callback branch: hide() lands before the daemon answers
  local pending_cb = nil
  controller._reset({
    render_fn = function(_req, cb)
      pending_cb = cb
    end,
    config = fixed_config,
  })

  local done1, ok1, err1 = false, nil, nil
  mathpeek.render_expr('\\gamma', {
    cursor_row = 3,
    cursor_col = 4,
    on_done = function(ok, res)
      ok1, err1, done1 = ok, res, true
    end,
  })
  assert_true(pending_cb ~= nil, 'manual render reached the render pipeline')
  assert_eq(controller.get_state(), 'Pending')

  controller.hide()
  pending_cb(nil, { type = 'render', id = 1, ok = true, png = '', w = 80, h = 40 })

  assert_true(done1, 'on_done fired instead of being dropped')
  assert_eq(ok1, false)
  assert_eq(err1.kind, 'superseded')
  assert_eq(controller.get_state(), 'Hidden')
  assert_nil(img.current_id())

  -- 2. measure callback branch: hide() lands before cell measurement settles
  local pending_measure = nil
  local orig_ensure = measure.ensure_cell_px
  measure.ensure_cell_px = function(_opts, cb)
    pending_measure = cb
  end
  controller._reset({ render_fn = function() end, config = fixed_config })

  local done2, ok2, err2 = false, nil, nil
  mathpeek.render_expr('\\delta', {
    on_done = function(ok, res)
      ok2, err2, done2 = ok, res, true
    end,
  })
  assert_true(pending_measure ~= nil, 'render waited on cell measurement')

  controller.hide()
  pending_measure({ 10, 20 })

  measure.ensure_cell_px = orig_ensure
  measure._reset()

  assert_true(done2, 'on_done fired for the measurement branch too')
  assert_eq(ok2, false)
  assert_eq(err2.kind, 'superseded')
  assert_eq(controller.get_state(), 'Hidden')

  controller._reset({})
  window.close()
end)

test('extract ignores an unclosed $$ whose error node swallows \\end{document}', function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = 'latex'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '$$', '\\end{document}' })
  assert_nil(
    extract.at_cursor({ bufnr = buf, row = 0, col = 2 }),
    'unclosed $$ must not extract trailing \\end{document}'
  )
  vim.api.nvim_buf_delete(buf, { force = true })

  -- The tex filetype has no attached latex parser here, so this exercises the
  -- scanner fallback path as well.
  local buf2 = vim.api.nvim_create_buf(false, true)
  vim.bo[buf2].filetype = 'tex'
  vim.api.nvim_buf_set_lines(buf2, 0, -1, false, { '$$', '\\end{document}' })
  assert_nil(
    extract.at_cursor({ bufnr = buf2, row = 0, col = 2 }),
    'scanner fallback must not extract trailing \\end{document}'
  )
  vim.api.nvim_buf_delete(buf2, { force = true })
end)

test('macro strips built-in \\ensuremath directly and inside a \\newcommand expansion', function()
  macro._reset()
  local collected = macro.collect(nil, {})

  local direct, err_direct = macro.expand('\\ensuremath{\\mathbb{C}}', collected)
  assert_nil(err_direct)
  assert_true(direct:find('\\ensuremath', 1, true) == nil, 'direct \\ensuremath is stripped')
  assert_true(direct:find('\\mathbb{C}', 1, true) ~= nil, 'direct \\ensuremath keeps its argument')
  assert_eq(direct, '\\mathbb{C}')

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = 'latex'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    '\\newcommand{\\bC}{\\ensuremath{\\mathbb{C}}}',
  })
  local collected_buf = macro.collect(buf, {})
  local nested, err_nested = macro.expand('\\bC^3', collected_buf)
  assert_nil(err_nested)
  assert_true(nested:find('\\ensuremath', 1, true) == nil, 'nested \\ensuremath is stripped')
  assert_true(nested:find('\\mathbb{C}', 1, true) ~= nil, 'nested \\ensuremath keeps its argument')
  assert_eq(nested, '\\mathbb{C}^3')
  vim.api.nvim_buf_delete(buf, { force = true })

  -- An explicit user definition of \\ensuremath still wins over the built-in.
  local overridden = macro.collect(nil, {
    macros = {
      ['\\ensuremath'] = { nargs = 1, body = '\\mathrm{#1}' },
    },
  })
  local out_override, err_override = macro.expand('\\ensuremath{x}', overridden)
  assert_nil(err_override)
  assert_eq(out_override, '\\mathrm{x}')
end)

test('macro.extract_env_macros pairs begin/end environment macros and sorts by open length', function()
  macro._reset()
  local defs = macro.parse_definitions([[
    \newcommand{\bea}{\begin{eqnarray}}
    \newcommand{\eea}{\end{eqnarray}}
    \def\be{\begin{equation}}
    \def\ee{\end{equation}}
    \newcommand{\swap}[1]{\begin{align}#1\end{align}}
    \newcommand{\notenv}{\mathrm{foo}}
  ]])
  local pairs_list = macro.extract_env_macros(defs)
  assert_eq(#pairs_list, 2, 'only the two environment macro pairs')
  assert_eq(pairs_list[1].open, '\\bea', 'longest open macro first')
  assert_eq(pairs_list[1].close, '\\eea', 'bea closes with eea')
  assert_eq(pairs_list[1].env, 'eqnarray', 'bea environment')
  assert_eq(pairs_list[2].open, '\\be', 'shorter open macro second')
  assert_eq(pairs_list[2].close, '\\ee', 'be closes with ee')
  assert_eq(pairs_list[2].env, 'equation', 'be environment')

  -- Simple string values are accepted too; nargs ~= 0 and non-env bodies are ignored.
  local string_defs = macro.extract_env_macros({
    ['\\be'] = '\\begin{equation}',
    ['\\ee'] = '\\end{equation}',
    ['\\gath'] = { nargs = 0, body = '\\begin{gather}' },
    ['\\ge'] = { nargs = 0, body = '\\end{gather}' },
    ['\\needsarg'] = { nargs = 1, body = '\\begin{align}' },
    ['\\text'] = 'hello',
  })
  assert_eq(#string_defs, 2, 'string definitions are paired')
  assert_eq(string_defs[1].open, '\\gath', 'string/token pairs sorted by open length')
  assert_eq(string_defs[1].env, 'gather')
  assert_eq(string_defs[2].open, '\\be')
  assert_eq(string_defs[2].env, 'equation')
end)

test('extract auto-unwraps custom environment macros from a LaTeX preamble', function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = 'latex'
  local body_line = ' V(\\varphi,\\sigma) &= x \\eea'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    '\\newcommand{\\bea}{\\begin{eqnarray}}',
    '\\newcommand{\\eea}{\\end{eqnarray}}',
    '\\def\\be{\\begin{equation}}',
    '\\def\\ee{\\end{equation}}',
    '',
    '\\bea\\label{eq:1}',
    body_line,
  })
  local env_macros = macro.extract_env_macros(macro.collect(buf, {}))
  local amp_col = body_line:find('&', 1, true) - 1
  local f = extract.at_cursor({ bufnr = buf, row = 6, col = amp_col, env_macros = env_macros })
  assert_true(f ~= nil, 'custom environment formula extracted')
  assert_eq(f.lang, 'latex')
  assert_eq(f.display, true)
  assert_eq(f.custom_env, true, 'marked as custom environment')
  assert_eq(f.range[1], 5, 'range starts on the open macro line')
  assert_eq(f.range[2], 0, 'range starts at the open macro')
  assert_eq(f.range[3], 6, 'range ends on the close macro line')
  assert_eq(f.range[4], #body_line, 'range ends after the close macro')
  assert_true(f.src:find('\\begin{align*}', 1, true) == 1, 'eqnarray canonicalized to align*')
  assert_true(f.src:sub(-12) == '\\end{align*}', 'closing environment canonicalized')
  assert_true(f.src:find('V(\\varphi,\\sigma) &= x', 1, true) ~= nil, 'body preserved')
  assert_eq(f.src:sub(f.cursor + 1, f.cursor + 1), '&', 'cursor offset accurately maps into src')
  assert_eq(f.cursor_offset, f.cursor, 'cursor_offset mirrors cursor')

  -- extract.at_cursor also auto-collects buffer preamble macros when the caller
  -- does not supply opts.env_macros explicitly.
  local f_auto = extract.at_cursor({ bufnr = buf, row = 6, col = amp_col })
  assert_true(f_auto ~= nil, 'env macros auto-collected from the LaTeX buffer preamble')
  assert_eq(f_auto.custom_env, true)
  assert_eq(f_auto.src, f.src)

  -- A short \be macro must not match inside \bea.
  local short_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[short_buf].filetype = 'latex'
  vim.api.nvim_buf_set_lines(short_buf, 0, -1, false, {
    '\\def\\be{\\begin{equation}}',
    '\\def\\ee{\\end{equation}}',
    '\\bea x & y \\ee',
  })
  local short_env_macros = macro.extract_env_macros(macro.collect(short_buf, {}))
  assert_nil(
    extract.at_cursor({ bufnr = short_buf, row = 2, col = 3, env_macros = short_env_macros }),
    '\\be must not match \\bea'
  )

  -- An unclosed custom environment macro yields no formula.
  local open_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[open_buf].filetype = 'latex'
  vim.api.nvim_buf_set_lines(open_buf, 0, -1, false, {
    '\\newcommand{\\bea}{\\begin{eqnarray}}',
    '\\newcommand{\\eea}{\\end{eqnarray}}',
    '\\bea',
    'x & y',
  })
  local open_env_macros = macro.extract_env_macros(macro.collect(open_buf, {}))
  assert_nil(
    extract.at_cursor({ bufnr = open_buf, row = 3, col = 0, env_macros = open_env_macros }),
    'unclosed custom environment macro returns nil'
  )

  vim.api.nvim_buf_delete(buf, { force = true })
  vim.api.nvim_buf_delete(short_buf, { force = true })
  vim.api.nvim_buf_delete(open_buf, { force = true })
end)

test('extract auto-discovers local .sty macro environments without macro_files', function()
  macro._reset()
  local tmp_dir = ROOT .. '/.tmp-test-phase1-macro-sty'
  vim.fn.delete(tmp_dir, 'rf')
  vim.fn.mkdir(tmp_dir, 'p')
  local f = assert(io.open(tmp_dir .. '/mydefs.sty', 'w'))
  f:write(
    '\\newcommand{\\bea}{\\begin{equation}\\begin{aligned}}\n' .. '\\newcommand{\\eea}{\\end{aligned}\\end{equation}}\n'
  )
  f:close()
  local main_f = assert(io.open(tmp_dir .. '/main.tex', 'w'))
  main_f:write('\\documentclass{article}\n')
  main_f:close()

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = 'latex'
  local body_line = 'a &= b \\eea'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    '\\documentclass{article}',
    '\\usepackage{amsmath,mydefs}',
    '\\bea',
    body_line,
  })
  vim.api.nvim_buf_set_name(buf, tmp_dir .. '/main.tex')
  local ok, err = pcall(function()
    local amp_col = body_line:find('&', 1, true) - 1
    local formula = extract.at_cursor({ bufnr = buf, row = 3, col = amp_col })
    assert_true(formula ~= nil, 'custom environment from local .sty extracted')
    assert_eq(formula.lang, 'latex')
    assert_eq(formula.display, true)
    assert_eq(formula.custom_env, true)
    assert_eq(
      formula.src,
      '\\begin{equation}\\begin{aligned}\na &= b \\end{aligned}\\end{equation}',
      'two-level wrapper preserved'
    )
    assert_eq(formula.src:sub(formula.cursor + 1, formula.cursor + 1), '&', 'cursor maps into wrapper')
    assert_eq(formula.cursor_offset, formula.cursor)
    assert_eq(formula.range[1], 2)
    assert_eq(formula.range[3], 3)
    assert_eq(formula.range[4], #body_line)
  end)

  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  vim.fn.delete(tmp_dir, 'rf')
  assert_true(ok, tostring(err))
end)

test('no unexpected global variables leaked by mathpeek modules', function()
  local allowed_new = {
    loaded_mathpeek = true,
  }
  local suspect = {}
  for k, _ in pairs(_G) do
    if type(k) == 'string' and k:lower():find('mathpeek', 1, true) and not allowed_new[k] then
      table.insert(suspect, k)
    end
  end
  assert_eq(#suspect, 0, 'no mathpeek globals leaked into _G')
end)

print(string.format('\nSummary: %d passed, %d failed', passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
else
  vim.cmd('qa!')
end
