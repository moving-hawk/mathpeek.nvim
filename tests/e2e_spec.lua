-- End-to-end integration tests: Lua <-> real mathpeek-daemon (release binary).
-- Only vim.ui.img is mocked (Neovim 0.12.6 lacks built-in vim.ui.img).
-- Run: nvim --headless -u NONE -i NONE -l tests/e2e_spec.lua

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

local PNG_SIG = '\137PNG\r\n\26\n'

local mathpeek = require('mathpeek')
local rpc = require('mathpeek.rpc')
local controller = require('mathpeek.controller')
local cache = require('mathpeek.cache')
local macro = require('mathpeek.macro')
local measure = require('mathpeek.ui.measure')
local img = require('mathpeek.ui.img')
local window = require('mathpeek.ui.window')

local function make_buf(ft, lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = ft
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

local function setup_e2e_harness(extra)
  extra = extra or {}
  window.close()
  img._reset()
  measure._reset()
  macro._reset()

  local active_imgs = {}
  local set_calls = {}
  local next_img_id = 0
  local rpc_events = {}

  vim.ui = {
    img = {
      set = function(arg1, opts)
        if type(arg1) == 'number' then
          if active_imgs[arg1] then
            active_imgs[arg1].opts = opts
          end
          return arg1
        end
        next_img_id = next_img_id + 1
        active_imgs[next_img_id] = { bytes = arg1, opts = opts }
        table.insert(set_calls, { id = next_img_id, bytes = arg1, opts = opts })
        return next_img_id
      end,
      del = function(id)
        active_imgs[id] = nil
      end,
      get = function(id)
        return active_imgs[id]
      end,
    },
  }

  local orig_rpc_render = rpc.render
  local function spy_rpc_render(req, cb)
    return orig_rpc_render(req, function(err, resp)
      table.insert(rpc_events, { req = req, err = err, resp = resp })
      if cb then
        cb(err, resp)
      end
    end)
  end

  local cfg = mathpeek.setup(vim.tbl_extend('force', {
    enabled = false,
    filetypes = { 'markdown', 'tex', 'plaintex', 'latex', 'typst' },
    modes = { 'n', 'i' },
    debounce_ms = 20,
    scale = 1.0,
    max_size = { 80, 24 },
    border = 'rounded',
    cache_size = 64,
    texlab = 'off',
    macros = {},
    macro_files = {},
    daemon = {
      path = nil,
      timeout_ms = 5000,
    },
    default_cell_px = { 10, 20 },
  }, extra))

  controller._reset({
    pumvisible_fn = function()
      return 0
    end,
    mode_fn = function()
      return 'n'
    end,
    config = cfg,
  })

  return {
    cfg = cfg,
    active_imgs = active_imgs,
    set_calls = set_calls,
    rpc_events = rpc_events,
    spy_rpc_render = spy_rpc_render,
    restore_rpc = function()
      rpc.render = orig_rpc_render
    end,
  }
end

test('rpc.find_binary auto-discovers release mathpeek-daemon', function()
  local bin, tried = rpc.find_binary(nil, ROOT)
  assert_eq(bin, ROOT .. '/daemon/target/release/mathpeek-daemon', 'auto-discovered daemon binary path')
  assert_true(type(tried) == 'table' and #tried >= 3, 'tried candidates list populated')
end)

test('hello handshake and init.render_expr for LaTeX and Typst with real daemon PNG', function()
  rpc._reset({ timeout_ms = 5000 })
  local h = setup_e2e_harness()
  rpc.render = h.spy_rpc_render

  local cell_w, cell_h = 10, 20

  -- 1. LaTeX render_expr with \mathpeekcursor
  local latex_done, latex_ok, latex_res
  mathpeek.render_expr('\\frac{a}{b} + \\mathpeekcursor c', {
    lang = 'latex',
    display = true,
    on_done = function(ok, res)
      latex_done = true
      latex_ok = ok
      latex_res = res
    end,
  })

  local waited = vim.wait(5000, function()
    return latex_done == true
  end, 10)
  assert_true(waited, 'LaTeX render_expr completed within timeout')
  assert_true(latex_ok, 'LaTeX render_expr succeeded: ' .. vim.inspect(latex_res))

  local st = rpc.status()
  assert_true(st.running, 'daemon is running after hello + render')
  assert_true(st.handshake_ok, 'hello protocol=1 handshake succeeded')
  assert_true(type(st.daemon_version) == 'string' and st.daemon_version ~= '', 'daemon_version recorded')

  assert_eq(#h.rpc_events, 1, '1 real RPC call for LaTeX')
  local ev1 = h.rpc_events[1]
  assert_nil(ev1.err, 'LaTeX RPC err is nil')
  assert_eq(ev1.resp.type, 'render')
  assert_eq(ev1.resp.ok, true)

  local img1 = h.set_calls[1]
  assert_true(img1 ~= nil, 'vim.ui.img.set called for LaTeX')
  assert_eq(img1.bytes:sub(1, 8), PNG_SIG, 'LaTeX PNG signature valid')

  local pw1, ph1 = measure.parse_png_ihdr(img1.bytes)
  assert_eq(pw1, ev1.resp.w, 'LaTeX IHDR width matches daemon resp.w')
  assert_eq(ph1, ev1.resp.h, 'LaTeX IHDR height matches daemon resp.h')
  assert_eq(pw1, latex_res.width_px, 'on_done width_px matches IHDR')
  assert_eq(ph1, latex_res.height_px, 'on_done height_px matches IHDR')
  assert_eq(pw1 % cell_w, 0, 'LaTeX PNG width is multiple of cell_w')
  assert_eq(ph1 % cell_h, 0, 'LaTeX PNG height is multiple of cell_h')

  -- 2. Typst render_expr with #let preamble and #mathpeek-cursor;
  local typst_done, typst_ok, typst_res
  mathpeek.render_expr('vb(x) + #mathpeek-cursor; y', {
    lang = 'typst',
    display = false,
    preamble = '#let vb(x) = math.bold(x)',
    on_done = function(ok, res)
      typst_done = true
      typst_ok = ok
      typst_res = res
    end,
  })

  local waited2 = vim.wait(5000, function()
    return typst_done == true
  end, 10)
  assert_true(waited2, 'Typst render_expr completed within timeout')
  assert_true(typst_ok, 'Typst render_expr succeeded: ' .. vim.inspect(typst_res))

  assert_eq(#h.rpc_events, 2, '2 real RPC calls total')
  local ev2 = h.rpc_events[2]
  assert_nil(ev2.err, 'Typst RPC err is nil')
  assert_eq(ev2.resp.type, 'render')
  assert_eq(ev2.resp.ok, true)

  local img2 = h.set_calls[2]
  assert_true(img2 ~= nil, 'vim.ui.img.set called for Typst')
  assert_eq(img2.bytes:sub(1, 8), PNG_SIG, 'Typst PNG signature valid')

  local pw2, ph2 = measure.parse_png_ihdr(img2.bytes)
  assert_eq(pw2, ev2.resp.w, 'Typst IHDR width matches daemon resp.w')
  assert_eq(ph2, ev2.resp.h, 'Typst IHDR height matches daemon resp.h')
  assert_eq(pw2, typst_res.width_px, 'Typst on_done width_px matches IHDR')
  assert_eq(ph2, typst_res.height_px, 'Typst on_done height_px matches IHDR')
  assert_eq(pw2 % cell_w, 0, 'Typst PNG width is multiple of cell_w')
  assert_eq(ph2 % cell_h, 0, 'Typst PNG height is multiple of cell_h')

  h.restore_rpc()
  mathpeek.hide()
end)

test('controller full pipeline on .tex and .typ buffers with LRU cache hit and Stale error preservation', function()
  local h = setup_e2e_harness()
  rpc.render = h.spy_rpc_render

  -- Ensure controller uses the spied rpc.render (since controller captured local rpc table,
  -- mutating rpc.render affects controller's rpc.render(req, cb) lookup).
  controller.enable()

  -- Part A: .tex buffer with \newcommand{\R}{\mathbb{R}}
  local tex_buf = make_buf('tex', {
    '\\newcommand{\\R}{\\mathbb{R}}',
    'Let $x \\in \\R$ be real.',
  })
  vim.api.nvim_win_set_buf(0, tex_buf)

  -- Position 1: inside $x \in \R$ at col 10 (on \R)
  vim.api.nvim_win_set_cursor(0, { 2, 10 })
  controller.update({ cursor_row = 2, cursor_col = 10 })

  local ok1 = vim.wait(5000, function()
    return controller.get_state() == 'Shown'
  end, 10)
  assert_true(ok1, 'controller reached Shown state for .tex buffer')
  assert_eq(#h.rpc_events, 1, '1 RPC call for first .tex render')
  assert_eq(cache.size(), 1, 'LRU cache has 1 entry')

  local tex_req = h.rpc_events[1].req
  assert_eq(tex_req.lang, 'latex')
  assert_true(tex_req.source:find('\\mathpeekcursor ', 1, true) ~= nil, 'cursor placeholder injected in .tex')
  assert_true(tex_req.source:find('\\mathbb{R}', 1, true) ~= nil, 'macro \\R expanded to \\mathbb{R}')
  assert_true(h.set_calls[1].bytes:sub(1, 8) == PNG_SIG, 'ui/img.show received valid PNG for .tex')

  -- Position 2: inside $x \in \R$ at col 6 (after x)
  vim.api.nvim_win_set_cursor(0, { 2, 6 })
  controller.update({ cursor_row = 2, cursor_col = 6 })

  local ok2 = vim.wait(5000, function()
    return cache.size() == 2 and controller.get_state() == 'Shown'
  end, 10)
  assert_true(ok2, 'controller cached second .tex cursor position')
  assert_eq(#h.rpc_events, 2, '2 RPC calls after second .tex position')

  -- Revisit Position 1 -> LRU cache hit, zero new RPC calls, ui/img.show called
  local rpc_before_hit = #h.rpc_events
  local sets_before_hit = #h.set_calls
  vim.api.nvim_win_set_cursor(0, { 2, 10 })
  controller.update({ cursor_row = 2, cursor_col = 10 })
  assert_eq(#h.rpc_events, rpc_before_hit, '.tex LRU cache hit triggers zero RPC calls')
  assert_eq(controller.get_state(), 'Shown', '.tex LRU cache hit stays Shown')
  assert_eq(#h.set_calls, sets_before_hit + 1, '.tex LRU cache hit calls ui/img.show')

  -- Part B: .typ buffer with #let vb(x) = math.bold(x)
  local typ_buf = make_buf('typst', {
    '#let vb(x) = math.bold(x)',
    'Vector $vb(v) + u$ here.',
  })
  vim.api.nvim_win_set_buf(0, typ_buf)

  -- Position 1: col 14 (on +)
  vim.api.nvim_win_set_cursor(0, { 2, 14 })
  controller.update({ cursor_row = 2, cursor_col = 14 })

  local ok3 = vim.wait(5000, function()
    return cache.size() == 3 and controller.get_state() == 'Shown'
  end, 10)
  assert_true(ok3, 'controller reached Shown state for .typ buffer')
  assert_eq(#h.rpc_events, 3, '3 RPC calls after first .typ render')

  local typ_req = h.rpc_events[3].req
  assert_eq(typ_req.lang, 'typst')
  assert_true(typ_req.source:find('#mathpeek-cursor;', 1, true) ~= nil, 'Typst cursor placeholder injected')
  assert_true(
    type(typ_req.preamble) == 'string' and typ_req.preamble:find('#let vb(x) = math.bold(x)', 1, true) ~= nil,
    'Typst preamble collected'
  )
  assert_true(h.set_calls[#h.set_calls].bytes:sub(1, 8) == PNG_SIG, 'ui/img.show received valid PNG for .typ')

  -- Position 2: col 16 (on u)
  vim.api.nvim_win_set_cursor(0, { 2, 16 })
  controller.update({ cursor_row = 2, cursor_col = 16 })

  local ok4 = vim.wait(5000, function()
    return cache.size() == 4 and controller.get_state() == 'Shown'
  end, 10)
  assert_true(ok4, 'controller cached second .typ cursor position')
  assert_eq(#h.rpc_events, 4, '4 RPC calls after second .typ position')

  -- Revisit Position 1 -> LRU cache hit, zero new RPC calls
  local rpc_before_typ_hit = #h.rpc_events
  local sets_before_typ_hit = #h.set_calls
  vim.api.nvim_win_set_cursor(0, { 2, 14 })
  controller.update({ cursor_row = 2, cursor_col = 14 })
  assert_eq(#h.rpc_events, rpc_before_typ_hit, '.typ LRU cache hit triggers zero RPC calls')
  assert_eq(controller.get_state(), 'Shown', '.typ LRU cache hit stays Shown')
  assert_eq(#h.set_calls, sets_before_typ_hit + 1, '.typ LRU cache hit calls ui/img.show')

  -- Part C: Invalid LaTeX triggers Stale state & preserves previous PNG frame
  vim.api.nvim_win_set_buf(0, tex_buf)
  vim.api.nvim_win_set_cursor(0, { 2, 10 })
  controller.update({ cursor_row = 2, cursor_col = 10 })
  assert_eq(controller.get_state(), 'Shown')

  local prev_img_id = img.current_id()
  assert_true(prev_img_id ~= nil, 'active image id present before error')
  local prev_png_bytes = h.active_imgs[prev_img_id] and h.active_imgs[prev_img_id].bytes
  assert_true(type(prev_png_bytes) == 'string' and prev_png_bytes:sub(1, 8) == PNG_SIG, 'previous PNG bytes stored')

  -- Edit line 2 to invalid LaTeX: $\undefinedmacrofoo$
  vim.api.nvim_buf_set_lines(tex_buf, 1, 2, false, { 'Broken $\\undefinedmacrofoo$ here.' })
  vim.api.nvim_win_set_cursor(0, { 2, 12 })
  controller.update({ cursor_row = 2, cursor_col = 12 })

  local ok_stale = vim.wait(5000, function()
    return controller.get_state() == 'Stale'
  end, 10)
  assert_true(ok_stale, 'invalid LaTeX transitioned controller to Stale state')
  assert_eq(img.current_id(), prev_img_id, 'Stale state preserved previous image id')
  assert_true(h.active_imgs[prev_img_id] ~= nil, 'previous image not deleted on Stale')
  assert_eq(h.active_imgs[prev_img_id].bytes, prev_png_bytes, 'previous PNG bytes preserved on Stale')

  h.restore_rpc()
  controller.disable()
  vim.api.nvim_buf_delete(tex_buf, { force = true })
  vim.api.nvim_buf_delete(typ_buf, { force = true })
end)

test('oversample supersamples the raster while keeping the display cell footprint', function()
  local results = {}
  for _, oversample in ipairs({ 1.0, 2.0 }) do
    rpc._reset({ timeout_ms = 5000 })
    local h = setup_e2e_harness({ oversample = oversample, position = 'cursor-above' })
    rpc.render = h.spy_rpc_render

    local done, ok_render, res = false, nil, nil
    mathpeek.render_expr('\\frac{a}{b}', {
      lang = 'latex',
      display = true,
      cursor_row = 8,
      cursor_col = 10,
      on_done = function(ok, r)
        done, ok_render, res = true, ok, r
      end,
    })
    local waited = vim.wait(5000, function()
      return done
    end, 10)
    assert_true(waited, 'render completed at oversample ' .. tostring(oversample))
    assert_true(ok_render, 'render succeeded at oversample ' .. tostring(oversample) .. ': ' .. vim.inspect(res))
    results[oversample] = res

    h.restore_rpc()
    mathpeek.hide()
  end

  local plain, hi = results[1.0], results[2.0]
  -- Same visual size: the terminal cell footprint must not depend on oversample.
  assert_true(
    math.abs(hi.width_cells - plain.width_cells) <= 1,
    string.format('display width preserved: %d vs %d cells', plain.width_cells, hi.width_cells)
  )
  assert_true(
    math.abs(hi.height_cells - plain.height_cells) <= 1,
    string.format('display height preserved: %d vs %d cells', plain.height_cells, hi.height_cells)
  )
  -- More raster pixels behind the same display area: this is what buys the sharpness.
  assert_true(
    hi.width_px >= plain.width_px * 3 / 2,
    string.format('oversample 2.0 renders more pixels: %d vs %d px', plain.width_px, hi.width_px)
  )
  assert_true(
    hi.height_px >= plain.height_px * 3 / 2,
    string.format('oversample 2.0 renders more pixels: %d vs %d px', plain.height_px, hi.height_px)
  )
end)

test('rpc.shutdown() cleanly exits mathpeek-daemon with no leftover process', function()
  assert_true(rpc.status().running, 'daemon should be running before shutdown')
  rpc.shutdown()

  local stopped = vim.wait(2000, function()
    return not rpc.status().running
  end, 10)
  assert_true(stopped, 'rpc.status().running became false after shutdown')

  -- Give OS a brief moment to reap child process, then verify no mathpeek-daemon process remains
  local no_proc = vim.wait(2000, function()
    local res = vim.system({ 'pgrep', '-x', 'mathpeek-daemon' }, { text = true }):wait()
    return res.code ~= 0
  end, 20)
  assert_true(no_proc, 'no mathpeek-daemon process left running after rpc.shutdown()')
end)

print(string.format('\n=== E2E Results: %d passed, %d failed ===', passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
else
  vim.cmd('qall!')
end
