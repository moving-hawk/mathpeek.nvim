-- Headless unit & integration tests for Phase 3 (cache, texlab, install, health, lifecycle).
-- Run: nvim --headless -u NONE -i NONE -l tests/phase3_spec.lua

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

local function u32_be(n)
  local b1 = math.floor(n / 16777216) % 256
  local b2 = math.floor(n / 65536) % 256
  local b3 = math.floor(n / 256) % 256
  local b4 = n % 256
  return string.char(b1, b2, b3, b4)
end

local function make_fake_png(w, h)
  return '\137PNG\r\n\26\n' .. u32_be(13) .. 'IHDR' .. u32_be(w) .. u32_be(h) .. '\8\6\0\0\0'
end

local function make_buf(ft, lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = ft
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

local cache = require('mathpeek.cache')
local texlab = require('mathpeek.texlab')
local install = require('mathpeek.install')
local health = require('mathpeek.health')
local controller = require('mathpeek.controller')
local macro = require('mathpeek.macro')
local measure = require('mathpeek.ui.measure')
local img = require('mathpeek.ui.img')
local window = require('mathpeek.ui.window')
local rpc = require('mathpeek.rpc')
local mathpeek = require('mathpeek')

local function setup_harness(extra_opts)
  extra_opts = extra_opts or {}
  window.close()
  img._reset()
  measure._reset()
  macro._reset()

  local png_b64 = vim.base64.encode(make_fake_png(80, 40))
  local rpc_calls = {}
  local move_calls = {}
  local active_imgs = {}
  local all_issued_ids = {}
  local next_img_id = 0
  local pum_state = 0
  local mode_state = 'n'

  local orig_ui = vim.ui
  vim.ui = {
    img = {
      set = function(arg1, opts)
        if type(arg1) == 'number' then
          table.insert(move_calls, { id = arg1, opts = opts })
          if active_imgs[arg1] then
            active_imgs[arg1].opts = opts
          end
          return arg1
        end
        next_img_id = next_img_id + 1
        active_imgs[next_img_id] = { bytes = arg1, opts = opts }
        table.insert(all_issued_ids, next_img_id)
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

  local cfg = vim.tbl_deep_extend('force', {
    filetypes = { 'markdown', 'tex', 'plaintex', 'latex', 'typst' },
    modes = { 'n', 'i' },
    debounce_ms = 25,
    scale = 1.0,
    max_size = { 80, 24 },
    border = 'rounded',
    cache_size = 64,
    texlab = 'auto',
    macros = {},
    macro_files = {},
    default_cell_px = { 10, 20 },
  }, extra_opts.config or {})

  controller._reset({
    pumvisible_fn = function()
      return pum_state
    end,
    mode_fn = function()
      return mode_state
    end,
    get_clients_fn = extra_opts.get_clients_fn,
    render_fn = function(req, cb)
      table.insert(rpc_calls, req)
      local fn = function()
        cb(nil, { type = 'render', id = #rpc_calls, ok = true, png = png_b64, w = 80, h = 40 })
      end
      if extra_opts.sync_rpc then
        fn()
      else
        vim.schedule(fn)
      end
    end,
    config = cfg,
  })

  return {
    rpc_calls = rpc_calls,
    move_calls = move_calls,
    active_imgs = active_imgs,
    all_issued_ids = all_issued_ids,
    set_pum = function(v)
      pum_state = v
    end,
    set_mode = function(m)
      mode_state = m
    end,
    live_count = function()
      local c = 0
      for _ in pairs(active_imgs) do
        c = c + 1
      end
      return c
    end,
    teardown = function()
      controller.disable()
      controller._reset({})
      vim.ui = orig_ui
    end,
  }
end

-- ---------------------------------------------------------------------------
-- 1. LRU Cache Unit & Controller Integration
-- ---------------------------------------------------------------------------
test('cache O(1) LRU enforces capacity, refreshes on get, and handles capacity=0', function()
  local c = cache.new(3)
  assert_eq(c:capacity(), 3)
  assert_eq(c:size(), 0)

  c:put('k1', { png_bytes = '1', width_px = 10, height_px = 20 })
  c:put('k2', { png_bytes = '2', width_px = 10, height_px = 20 })
  c:put('k3', { png_bytes = '3', width_px = 10, height_px = 20 })
  assert_eq(c:size(), 3)

  -- Refresh k1 via get() -> order MRU..LRU becomes k1, k3, k2
  assert_eq(c:get('k1').png_bytes, '1')

  -- Insert k4 -> k2 (LRU) should be evicted, k1/k3/k4 remain
  c:put('k4', { png_bytes = '4', width_px = 10, height_px = 20 })
  assert_eq(c:size(), 3)
  assert_nil(c:get('k2'), 'LRU entry k2 evicted')
  assert_eq(c:get('k1').png_bytes, '1')
  assert_eq(c:get('k3').png_bytes, '3')
  assert_eq(c:get('k4').png_bytes, '4')

  -- Shrink capacity dynamically
  c:set_capacity(2)
  assert_eq(c:size(), 2)
  assert_nil(c:peek('k1'), 'oldest k1 evicted on shrink')
  assert_eq(c:peek('k3').png_bytes, '3')
  assert_eq(c:peek('k4').png_bytes, '4')

  -- Capacity 0 disables cache
  c:set_capacity(0)
  assert_eq(c:size(), 0)
  c:put('k5', { png_bytes = '5', width_px = 10, height_px = 20 })
  assert_nil(c:get('k5'))
end)

test('cache.make_key is sensitive to source/cursor, fg, cell_px, px_per_pt, preamble, lang, display', function()
  local base = {
    lang = 'latex',
    display = false,
    source = 'a+\\mathpeekcursor b',
    preamble = '',
    root = '',
    fg = '#cdd6f4',
    px_per_pt = 1.818182,
    cell_px = { 10, 20 },
    max_px = { 800, 480 },
  }
  local k_base = cache.make_key(base)
  assert_eq(#k_base, 64, 'sha256 hex digest length')

  local function copy_with(overrides)
    return vim.tbl_extend('force', vim.deepcopy(base), overrides)
  end

  assert_true(cache.make_key(copy_with({ source = '\\mathpeekcursor a+b' })) ~= k_base, 'cursor shift changes key')
  assert_true(cache.make_key(copy_with({ fg = '#ff0000' })) ~= k_base, 'fg change changes key')
  assert_true(cache.make_key(copy_with({ cell_px = { 12, 24 } })) ~= k_base, 'cell_px change changes key')
  assert_true(cache.make_key(copy_with({ px_per_pt = 2.5 })) ~= k_base, 'px_per_pt change changes key')
  assert_true(cache.make_key(copy_with({ preamble = '#let x = 1' })) ~= k_base, 'preamble change changes key')
  assert_true(cache.make_key(copy_with({ lang = 'typst' })) ~= k_base, 'lang change changes key')
  assert_true(cache.make_key(copy_with({ display = true })) ~= k_base, 'display change changes key')
end)

test('controller hits LRU cache on revisit and clears cache on ColorScheme', function()
  local h = setup_harness()
  local buf = make_buf('markdown', { 'Text $a+b+c$ end' })
  vim.api.nvim_win_set_buf(0, buf)

  local orig_hl = vim.api.nvim_get_hl(0, { name = 'Normal', link = false })
  vim.api.nvim_set_hl(0, 'Normal', { fg = 0xcdd6f4 })

  controller.enable()
  -- Position 1: $a|+b+c$
  vim.api.nvim_win_set_cursor(0, { 1, 7 })
  controller.update({ cursor_row = 1, cursor_col = 7 })
  vim.wait(200, function()
    return controller.get_state() == 'Shown'
  end, 5)
  assert_eq(#h.rpc_calls, 1)
  assert_eq(cache.size(), 1)

  -- Position 2: $a+b|+c$
  vim.api.nvim_win_set_cursor(0, { 1, 9 })
  controller.update({ cursor_row = 1, cursor_col = 9 })
  vim.wait(200, function()
    return cache.size() == 2
  end, 5)
  assert_eq(#h.rpc_calls, 2)
  assert_eq(cache.size(), 2)

  -- Revisit Position 1 -> must hit LRU cache with ZERO new RPC calls!
  local rpc_before = #h.rpc_calls
  vim.api.nvim_win_set_cursor(0, { 1, 7 })
  controller.update({ cursor_row = 1, cursor_col = 7 })
  assert_eq(#h.rpc_calls, rpc_before, 'LRU hit skips rpc.render')
  assert_eq(controller.get_state(), 'Shown')
  assert_eq(h.live_count(), 1)

  -- Change fg -> cache miss -> new RPC call
  vim.api.nvim_set_hl(0, 'Normal', { fg = 0x112233 })
  controller.update({ cursor_row = 1, cursor_col = 7 })
  vim.wait(200, function()
    return cache.size() == 3
  end, 5)
  assert_eq(#h.rpc_calls, rpc_before + 1)
  assert_eq(cache.size(), 3)

  -- ColorScheme autocmd clears cache completely
  vim.api.nvim_exec_autocmds('ColorScheme', {})
  assert_eq(cache.size(), 0, 'ColorScheme clears LRU cache')

  -- After ColorScheme, updating same position must call RPC again
  local rpc_after_cs = #h.rpc_calls
  controller.update({ cursor_row = 1, cursor_col = 7 })
  vim.wait(200, function()
    return cache.size() == 1
  end, 5)
  assert_eq(#h.rpc_calls, rpc_after_cs + 1)
  assert_eq(cache.size(), 1)

  -- Restore Normal hl
  if type(orig_hl) == 'table' and orig_hl.fg then
    vim.api.nvim_set_hl(0, 'Normal', { fg = orig_hl.fg })
  else
    vim.api.nvim_set_hl(0, 'Normal', {})
  end

  vim.api.nvim_buf_delete(buf, { force = true })
  h.teardown()
end)

-- ---------------------------------------------------------------------------
-- 2. 1000 Cursor Moves Leak Test & Full Lifecycle Cleanup
-- ---------------------------------------------------------------------------
test('1000 consecutive cursor moves keep only 1 active id and delete all old ids', function()
  local h = setup_harness({
    sync_rpc = true,
    config = { cache_size = 16 },
  })

  -- Build a formula long enough to exercise many distinct cursor positions + cache hits + evictions
  local terms = {}
  for i = 1, 40 do
    terms[i] = string.format('x_{%d}', i)
  end
  local line = '$' .. table.concat(terms, ' + ') .. '$'
  local buf = make_buf('tex', { line })
  vim.api.nvim_win_set_buf(0, buf)
  controller.enable()

  local max_col = #line - 2
  for step = 1, 1000 do
    local col = 1 + ((step * 3) % max_col)
    vim.api.nvim_win_set_cursor(0, { 1, col })
    controller.update({ cursor_row = 2, cursor_col = 5 })
  end

  local active_id = img.current_id()
  assert_true(active_id ~= nil, 'one active image id remains after 1000 cursor moves')
  assert_true(#h.all_issued_ids > 50, 'multiple image ids were issued across 1000 moves')
  assert_eq(h.live_count(), 1, 'exactly 1 live image in vim.ui.img')
  assert_true(vim.ui.img.get(active_id) ~= nil, 'current id is alive')

  for _, id in ipairs(h.all_issued_ids) do
    if id ~= active_id then
      assert_nil(vim.ui.img.get(id), 'old image id deleted: ' .. tostring(id))
    end
  end

  vim.api.nvim_buf_delete(buf, { force = true })
  h.teardown()
end)

test('lifecycle cleanup leaves zero images on BufLeave, WinLeave, CompleteChanged, VimResized, BufWipeout', function()
  local h = setup_harness({ sync_rpc = true })
  local buf1 = make_buf('markdown', { 'Formula $\\frac{a}{b}$ here' })
  local buf2 = make_buf('markdown', { 'Plain text only' })
  vim.api.nvim_win_set_buf(0, buf1)
  vim.api.nvim_win_set_cursor(0, { 1, 10 })
  controller.enable()

  assert_eq(controller.get_state(), 'Shown')
  assert_eq(h.live_count(), 1)
  assert_true(window.is_open())

  -- 1. CompleteChanged with pumvisible == 1 -> Hidden, 0 images
  h.set_pum(1)
  vim.api.nvim_exec_autocmds('CompleteChanged', {})
  assert_eq(controller.get_state(), 'Hidden')
  assert_eq(h.live_count(), 0)
  assert_true(not window.is_open())

  -- pum disappears -> re-shows
  h.set_pum(0)
  vim.api.nvim_exec_autocmds('CompleteChanged', {})
  assert_eq(controller.get_state(), 'Shown')
  assert_eq(h.live_count(), 1)

  -- 2. WinScrolled -> repositions without leaking ids
  vim.api.nvim_exec_autocmds('WinScrolled', {})
  assert_eq(h.live_count(), 1)

  -- 3. VimResized -> re-measures; if cell_px unchanged, repositions cleanly
  vim.api.nvim_exec_autocmds('VimResized', {})
  assert_eq(h.live_count(), 1)

  -- 4. BufLeave -> Hidden, 0 images
  vim.api.nvim_exec_autocmds('BufLeave', { buffer = buf1 })
  assert_eq(controller.get_state(), 'Hidden')
  assert_eq(h.live_count(), 0)
  assert_true(not window.is_open())

  -- Re-show on buf1, then WinLeave -> Hidden, 0 images
  controller.update({ cursor_row = 2, cursor_col = 10 })
  assert_eq(controller.get_state(), 'Shown')
  assert_eq(h.live_count(), 1)
  vim.api.nvim_exec_autocmds('WinLeave', {})
  assert_eq(controller.get_state(), 'Hidden')
  assert_eq(h.live_count(), 0)

  -- Re-show on buf1, then ModeChanged to Visual ('v') -> Hidden, 0 images
  controller.update({ cursor_row = 2, cursor_col = 10 })
  assert_eq(controller.get_state(), 'Shown')
  h.set_mode('v')
  vim.api.nvim_exec_autocmds('ModeChanged', {})
  assert_eq(controller.get_state(), 'Hidden')
  assert_eq(h.live_count(), 0)

  -- Re-show in normal mode, then BufWipeout clears macro/texlab and hides
  h.set_mode('n')
  controller.update({ cursor_row = 2, cursor_col = 10 })
  assert_eq(controller.get_state(), 'Shown')
  vim.api.nvim_win_set_buf(0, buf2)
  vim.api.nvim_buf_delete(buf1, { force = true })
  assert_eq(controller.get_state(), 'Hidden')
  assert_eq(h.live_count(), 0)

  vim.api.nvim_buf_delete(buf2, { force = true })
  h.teardown()
end)

-- ---------------------------------------------------------------------------
-- 3. Optional Async texlab Integration
-- ---------------------------------------------------------------------------
test(
  'texlab parses dependency graph DOT, resolves unknown macro definitions asynchronously, and never blocks',
  function()
    local tmp_dir = ROOT .. '/.tmp-test-texlab'
    vim.fn.delete(tmp_dir, 'rf')
    vim.fn.mkdir(tmp_dir, 'p')

    local ok_run, run_err = pcall(function()
      local sty_path = tmp_dir .. '/macros.sty'
      local f1 = assert(io.open(sty_path, 'w'))
      f1:write('\\newcommand{\\myvec}[1]{\\mathbf{#1}}\n')
      f1:close()

      local ops_path = tmp_dir .. '/ops.tex'
      local f2 = assert(io.open(ops_path, 'w'))
      f2:write('% operators\n\\DeclareMathOperator{\\Spec}{Spec}\n')
      f2:close()

      -- Verify DOT path parsing
      local dot = table.concat({
        'digraph G {',
        '  v0 [label="main.tex"];',
        '  v1 [label="macros.sty"];',
        '  v2 [label="file://' .. ops_path .. '"];',
        '  v0 -> v1;',
        '}',
      }, '\n')
      local parsed_paths = texlab.parse_dot_paths(dot, {
        base_dir = tmp_dir,
        self_path = tmp_dir .. '/main.tex',
      })
      assert_eq(#parsed_paths, 2)
      assert_eq(parsed_paths[1], vim.fs.normalize(sty_path))
      assert_eq(parsed_paths[2], vim.fs.normalize(ops_path))

      -- Set up .tex buffer with mock texlab client responding asynchronously
      local tex_buf = make_buf('tex', { '$\\myvec{x} + \\Spec(A)$' })
      vim.api.nvim_buf_set_name(tex_buf, tmp_dir .. '/main.tex')
      vim.api.nvim_win_set_buf(0, tex_buf)
      vim.api.nvim_win_set_cursor(0, { 1, 8 })

      local pending_lsp = {}
      local lsp_requests = {}
      local mock_client = {
        name = 'texlab',
        root_dir = tmp_dir,
        request = function(_, method, params, handler)
          table.insert(lsp_requests, { method = method, params = params })
          table.insert(pending_lsp, { method = method, params = params, handler = handler })
        end,
      }

      local h = setup_harness({
        get_clients_fn = function(filter)
          if filter and filter.bufnr == tex_buf then
            return { mock_client }
          end
          return {}
        end,
      })

      controller.enable()
      -- Immediate first render must NOT block on texlab!
      vim.wait(200, function()
        return #h.rpc_calls == 1
      end, 5)
      assert_eq(#h.rpc_calls, 1, 'initial render happens immediately without waiting for texlab')
      assert_eq(h.rpc_calls[1].source, '\\myvec{\\mathpeekcursor x} + \\Spec(A)')
      assert_true(#lsp_requests >= 2, 'dispatched showDependencyGraph and definition requests')

      -- Complete showDependencyGraph async callback (returns macros.sty only)
      for _, req in ipairs(pending_lsp) do
        if req.method == 'workspace/executeCommand' then
          req.handler(nil, 'digraph { v0 [label="main.tex"]; v1 [label="macros.sty"]; }')
        end
      end

      vim.wait(200, function()
        return #h.rpc_calls >= 2
      end, 5)
      assert_eq(
        h.rpc_calls[2].source,
        '\\mathbf{\\mathpeekcursor x} + \\Spec(A)',
        're-rendered with \\myvec from macros.sty'
      )

      -- Complete textDocument/definition for \Spec
      for _, req in ipairs(pending_lsp) do
        if req.method == 'textDocument/definition' then
          req.handler(nil, {
            {
              uri = vim.uri_from_fname(ops_path),
              range = { start = { line = 1, character = 0 }, ['end'] = { line = 1, character = 30 } },
            },
          })
        end
      end

      vim.wait(200, function()
        return #h.rpc_calls >= 3
      end, 5)
      assert_true(
        h.rpc_calls[3].source:find('\\operatorname{Spec}', 1, true) ~= nil,
        're-rendered with \\Spec from textDocument/definition'
      )

      -- Silent when texlab is absent or disabled
      texlab._reset({
        get_clients_fn = function()
          return {}
        end,
      })
      assert_nil(texlab.get_client(tex_buf, { texlab = 'auto' }))
      assert_eq(texlab.refresh_dependencies(tex_buf, { texlab = 'auto' }), false)

      vim.api.nvim_buf_delete(tex_buf, { force = true })
      h.teardown()
    end)

    vim.fn.delete(tmp_dir, 'rf')
    assert_true(ok_run, tostring(run_err))
  end
)

-- ---------------------------------------------------------------------------
-- 4. Install: Platform Detection, SHA-256 Verification, Release + Cargo Fallback
-- ---------------------------------------------------------------------------
test('install detects platforms, verifies SHA-256 on binary files, and falls back to cargo build', function()
  local p1 = install.detect_platform({ sysname = 'Linux', machine = 'x86_64' })
  assert_eq(p1.os, 'linux')
  assert_eq(p1.arch, 'x86_64')
  assert_eq(install.release_asset_name(p1), 'mathpeek-daemon-linux-x86_64')

  local p2 = install.detect_platform({ sysname = 'Darwin', machine = 'arm64' })
  assert_eq(p2.os, 'macos')
  assert_eq(p2.arch, 'aarch64')
  assert_eq(install.release_asset_name(p2), 'mathpeek-daemon-macos-aarch64')

  local p3 = install.detect_platform({ sysname = 'Windows_NT', machine = 'x86_64' })
  assert_eq(p3.os, 'windows')
  local win_asset, win_err = install.release_asset_name(p3)
  assert_nil(win_asset)
  assert_true(win_err:find('no prebuilt', 1, true) ~= nil)

  local tmp_dir = ROOT .. '/.tmp-test-install'
  vim.fn.delete(tmp_dir, 'rf')
  vim.fn.mkdir(tmp_dir .. '/daemon', 'p')
  local ok_run, run_err = pcall(function()
    -- Create dummy Cargo.toml so cargo fallback guard passes
    local ct = assert(io.open(tmp_dir .. '/daemon/Cargo.toml', 'w'))
    ct:write('[package]\nname = "mathpeek-daemon"\nversion = "0.1.0"\n')
    ct:close()

    -- Test sha256 verification on binary content containing NUL bytes
    local bin_payload = 'ELF\0\1\2\3mathpeek-daemon\0test'
    local expected_sha = vim.fn.sha256(bin_payload)
    local sample_file = tmp_dir .. '/sample.bin'
    local sf = assert(io.open(sample_file, 'wb'))
    sf:write(bin_payload)
    sf:close()

    local ok_sha, actual_sha = install.verify_sha256(sample_file, expected_sha .. '  mathpeek-daemon-linux-x86_64\n')
    assert_true(ok_sha, 'matching sha256 passes')
    assert_eq(actual_sha, expected_sha)

    local bad_sha, bad_msg = install.verify_sha256(sample_file, string.rep('0', 64))
    assert_eq(bad_sha, false)
    assert_true(bad_msg:find('mismatch', 1, true) ~= nil)

    -- Test happy-path release install
    local dl_done, dl_res
    install.install({
      root = tmp_dir,
      uname = { sysname = 'Linux', machine = 'x86_64' },
      system_fn = function(cmd, _, on_exit)
        if cmd[1] == 'curl' and cmd[3] == '-o' then
          local dest = cmd[4]
          local f = assert(io.open(dest, 'wb'))
          f:write(bin_payload)
          f:close()
          on_exit({ code = 0, stdout = '', stderr = '' })
        elseif cmd[1] == 'curl' then
          on_exit({ code = 0, stdout = expected_sha .. '  mathpeek-daemon-linux-x86_64\n', stderr = '' })
        end
      end,
    }, function(ok, res)
      dl_done, dl_res = ok, res
    end)

    vim.wait(200, function()
      return dl_done ~= nil
    end, 5)
    assert_eq(dl_done, true, 'release install succeeded')
    assert_eq(dl_res.method, 'release')
    assert_eq(dl_res.path, tmp_dir .. '/bin/mathpeek-daemon')
    assert_true(vim.uv.fs_stat(tmp_dir .. '/bin/mathpeek-daemon') ~= nil, 'installed binary exists')

    -- Test sha256 mismatch fallback to cargo build --release --locked
    os.remove(tmp_dir .. '/bin/mathpeek-daemon')
    local cargo_cmds = {}
    local fb_done, fb_res
    install.install({
      root = tmp_dir,
      uname = { sysname = 'Linux', machine = 'x86_64' },
      system_fn = function(cmd, sys_opts, on_exit)
        if cmd[1] == 'curl' and cmd[3] == '-o' then
          local f = assert(io.open(cmd[4], 'wb'))
          f:write(bin_payload)
          f:close()
          on_exit({ code = 0, stdout = '', stderr = '' })
        elseif cmd[1] == 'curl' then
          on_exit({ code = 0, stdout = string.rep('f', 64) .. '\n', stderr = '' })
        elseif cmd[1] == 'cargo' then
          table.insert(cargo_cmds, { cmd = cmd, cwd = sys_opts.cwd })
          on_exit({ code = 0, stdout = 'Finished', stderr = '' })
        end
      end,
    }, function(ok, res)
      fb_done, fb_res = ok, res
    end)

    vim.wait(200, function()
      return fb_done ~= nil
    end, 5)
    assert_eq(fb_done, true, 'cargo fallback succeeded after sha mismatch')
    assert_eq(fb_res.method, 'cargo')
    assert_eq(#cargo_cmds, 1)
    assert_eq(cargo_cmds[1].cwd, tmp_dir .. '/daemon')
    assert_eq(table.concat(cargo_cmds[1].cmd, ' '), 'cargo build --release --locked')
    assert_nil(vim.uv.fs_stat(tmp_dir .. '/bin/mathpeek-daemon'), 'bad sha binary not installed')
  end)

  vim.fn.delete(tmp_dir, 'rf')
  assert_true(ok_run, tostring(run_err))
end)

test('install from_source moves the built daemon into bin/ and prunes daemon/target', function()
  local tmp_dir = ROOT .. '/.tmp-test-install-src'
  vim.fn.delete(tmp_dir, 'rf')
  vim.fn.mkdir(tmp_dir .. '/daemon', 'p')
  local ct = assert(io.open(tmp_dir .. '/daemon/Cargo.toml', 'w'))
  ct:write('[package]\nname = "mathpeek-daemon"\nversion = "0.1.0"\n')
  ct:close()

  local payload = 'ELF\0fake-daemon-binary\0'
  local dest = tmp_dir .. '/bin/mathpeek-daemon'

  -- Fake `cargo build`: writes the release binary plus build junk that must be pruned.
  local cargo_calls = {}
  local function fake_cargo(cmd, sys_opts, on_exit)
    local rel_dir = tmp_dir .. '/daemon/target/release'
    vim.fn.mkdir(rel_dir, 'p')
    local f = assert(io.open(rel_dir .. '/mathpeek-daemon', 'wb'))
    f:write(payload)
    f:close()
    vim.fn.mkdir(tmp_dir .. '/daemon/target/debug/deps', 'p')
    local junk = assert(io.open(tmp_dir .. '/daemon/target/debug/deps/junk.o', 'wb'))
    junk:write('junk')
    junk:close()
    table.insert(cargo_calls, { cmd = cmd, cwd = sys_opts.cwd })
    on_exit({ code = 0, stdout = 'Finished release', stderr = '' })
  end

  local function run_install()
    local done, res = nil, nil
    install.install({
      root = tmp_dir,
      from_source = true,
      system_fn = fake_cargo,
    }, function(ok, r)
      done, res = ok, r
    end)
    vim.wait(500, function()
      return done ~= nil
    end, 5)
    return done, res
  end

  local ok_run, run_err = pcall(function()
    local done, res = run_install()
    assert_true(done, 'from_source install succeeded: ' .. tostring(res))
    assert_eq(res.method, 'cargo')
    assert_eq(res.path, dest, 'installed next to the release download layout')
    assert_eq(#cargo_calls, 1, 'exactly one cargo invocation')
    assert_eq(table.concat(cargo_calls[1].cmd, ' '), 'cargo build --release --locked')
    assert_eq(cargo_calls[1].cwd, tmp_dir .. '/daemon')
    assert_true(vim.uv.fs_stat(dest) ~= nil, 'bin/mathpeek-daemon exists')
    local f = assert(io.open(dest, 'rb'))
    local got = f:read('*a')
    f:close()
    assert_eq(got, payload, 'artifact content preserved through the move')
    assert_nil(vim.uv.fs_stat(tmp_dir .. '/daemon/target'), 'daemon/target pruned')

    if not (vim.uv.os_uname().sysname or ''):lower():find('windows', 1, true) then
      local st = vim.uv.fs_stat(dest)
      assert_true(st ~= nil)
      assert_eq(bit.band(st.mode, tonumber('777', 8)), tonumber('755', 8), 'binary is executable')
    end

    -- Cross-device rename fallback: copy + remove still installs the binary.
    os.remove(dest)
    local orig_rename = vim.uv.fs_rename
    vim.uv.fs_rename = function()
      return nil, 'EXDEV: cross-device link'
    end
    local ok_fb, fb_res = nil, nil
    local ok_run_fb = pcall(function()
      ok_fb, fb_res = run_install()
    end)
    vim.uv.fs_rename = orig_rename
    assert_true(ok_run_fb, 'copy fallback did not raise')
    assert_true(ok_fb, 'from_source install succeeded via copy: ' .. tostring(fb_res))
    assert_eq(fb_res.path, dest)
    assert_true(vim.uv.fs_stat(dest) ~= nil, 'binary installed by the copy fallback')
    assert_nil(
      vim.uv.fs_stat(tmp_dir .. '/daemon/target/release/mathpeek-daemon'),
      'source artifact removed after copying'
    )
    assert_nil(vim.uv.fs_stat(tmp_dir .. '/daemon/target'), 'daemon/target pruned on the copy path')
  end)

  vim.fn.delete(tmp_dir, 'rf')
  assert_true(ok_run, tostring(run_err))
end)

-- ---------------------------------------------------------------------------
-- 5. :checkhealth mathpeek
-- ---------------------------------------------------------------------------
test('health.check reports Neovim version, img/tty, cell size, parsers, daemon probe, and texlab', function()
  local reports = {}
  local mock_health = {
    start = function(msg)
      table.insert(reports, { kind = 'start', msg = msg })
    end,
    ok = function(msg)
      table.insert(reports, { kind = 'ok', msg = msg })
    end,
    warn = function(msg, advice)
      table.insert(reports, { kind = 'warn', msg = msg, advice = advice })
    end,
    error = function(msg, advice)
      table.insert(reports, { kind = 'error', msg = msg, advice = advice })
    end,
    info = function(msg)
      table.insert(reports, { kind = 'info', msg = msg })
    end,
  }

  local tmp_dir = ROOT .. '/.tmp-test-health'
  vim.fn.delete(tmp_dir, 'rf')
  vim.fn.mkdir(tmp_dir .. '/bin', 'p')
  local fake_bin = tmp_dir .. '/bin/mathpeek-daemon'
  local f = assert(io.open(fake_bin, 'w'))
  f:write('#!/bin/sh\nexit 0\n')
  f:close()
  vim.uv.fs_chmod(fake_bin, tonumber('755', 8))

  local orig_ui = vim.ui
  local orig_tty = vim.tty
  vim.ui = { img = { set = function() end, del = function() end } }
  vim.tty = { request = function() end }

  measure._reset()
  measure.parse_csi_16t('\027[6;22;11t')
  rpc._reset({
    stat_fn = function(p)
      return p == fake_bin
    end,
  })

  local ok_run, run_err = pcall(function()
    health.check({
      health = mock_health,
      root = tmp_dir,
      config = mathpeek.defaults,
      ts_check_fn = function(lang)
        return lang == 'markdown_inline'
      end,
      probe_fn = function()
        return { ok = true, protocol = 1, version = '0.1.0' }
      end,
      texlab_status = { disabled = false, active_clients = 1, executable = true },
    })

    local joined = {}
    for _, r in ipairs(reports) do
      joined[#joined + 1] = r.kind .. ':' .. r.msg
    end
    local dump = table.concat(joined, '\n')

    assert_true(dump:find('start:mathpeek.nvim', 1, true) ~= nil)
    assert_true(dump:find('Neovim ', 1, true) ~= nil)
    assert_true(dump:find('ok:vim.ui.img is available', 1, true) ~= nil)
    assert_true(dump:find('ok:vim.tty.request is available', 1, true) ~= nil)
    assert_true(dump:find('Current cell pixel size:', 1, true) ~= nil)
    assert_true(dump:find("ok:Treesitter parser 'markdown_inline'", 1, true) ~= nil)
    assert_true(dump:find('Daemon handshake ok (protocol=1, version=0.1.0)', 1, true) ~= nil)
    assert_true(dump:find('ok:texlab LSP active', 1, true) ~= nil)
  end)

  vim.ui = orig_ui
  vim.tty = orig_tty
  rpc._reset({})
  vim.fn.delete(tmp_dir, 'rf')
  assert_true(ok_run, tostring(run_err))
end)

-- ---------------------------------------------------------------------------
-- 6. Real cell measurement state (CSI 16 t) and health reporting
-- ---------------------------------------------------------------------------
-- Shared `:checkhealth mathpeek` collector for the cell-measurement tests.
local function health_dump(cfg)
  local reports = {}
  local mock_health = {
    start = function(msg)
      table.insert(reports, 'start:' .. msg)
    end,
    ok = function(msg)
      table.insert(reports, 'ok:' .. msg)
    end,
    warn = function(msg)
      table.insert(reports, 'warn:' .. msg)
    end,
    error = function(msg)
      table.insert(reports, 'error:' .. msg)
    end,
    info = function(msg)
      table.insert(reports, 'info:' .. msg)
    end,
  }
  health.check({
    health = mock_health,
    config = cfg,
    ts_check_fn = function()
      return true
    end,
    probe_fn = function()
      return { ok = true, protocol = 1, version = '0.1.0' }
    end,
    texlab_status = { disabled = true },
  })
  return table.concat(reports, '\n')
end

test('measure.is_measured only reports a real CSI 16 t result', function()
  measure._reset()
  assert_eq(measure.is_measured(), false, 'nothing measured yet')
  assert_eq(measure.get_cell_px({ 10, 20 })[1], 10, 'fallback reported while unmeasured')

  -- Fake terminal answering CSI 16 t: ESC [ 6 ; <height> ; <width> t
  local measured = nil
  measure.measure_cell_px({
    tty = {
      request = function(_payload, _opts, cb)
        cb(nil, '\027[6;22;11t')
      end,
    },
    timeout = 50,
    default_cell_px = { 10, 20 },
  }, function(px)
    measured = px
  end)
  vim.wait(500, function()
    return measured ~= nil
  end, 5)
  assert_true(measured ~= nil, 'measurement callback fired')
  assert_eq(measured[1], 11)
  assert_eq(measured[2], 22)
  assert_eq(measure.is_measured(), true, 'real measurement recorded')

  -- An unparseable answer must fall back without claiming a measurement
  measure._reset()
  local fallback_px = nil
  measure.measure_cell_px({
    tty = {
      request = function(_payload, _opts, cb)
        cb(nil, 'not-a-csi-response')
      end,
    },
    timeout = 50,
    default_cell_px = { 12, 24 },
  }, function(px)
    fallback_px = px
  end)
  vim.wait(500, function()
    return fallback_px ~= nil
  end, 5)
  assert_true(fallback_px ~= nil)
  assert_eq(fallback_px[1], 12)
  assert_eq(fallback_px[2], 24)
  assert_eq(measure.is_measured(), false, 'fallback is not a measurement')

  measure._reset()
  assert_eq(measure.is_measured(), false, '_reset clears the measured flag')
end)

test('measure rejects a CSI 16 t timeout and a raising request as unmeasured', function()
  local orig_ui = vim.ui
  vim.ui = { img = { set = function() end, del = function() end } }
  local cfg = vim.tbl_extend('force', mathpeek.defaults, { default_cell_px = { 10, 20 } })

  -- 1. A terminal that never answers: the safety-net timer settles the request.
  measure._reset()
  local timeout_px = nil
  measure.measure_cell_px({
    tty = { request = function() end },
    timeout = 20,
    default_cell_px = { 10, 20 },
  }, function(px)
    timeout_px = px
  end)
  vim.wait(1000, function()
    return timeout_px ~= nil
  end, 5)
  assert_true(timeout_px ~= nil, 'timeout still delivers a cell size to callers')
  assert_eq(timeout_px[1], 10)
  assert_eq(timeout_px[2], 20)
  assert_eq(measure.is_measured(), false, 'a CSI 16 t timeout must not count as a measurement')
  assert_eq(measure.get_cell_px(nil)[1], 10, 'fallback stays active after a timeout')

  local after_timeout = health_dump(cfg)
  assert_true(
    after_timeout:find('warn:Cell pixel size not measured yet', 1, true) ~= nil,
    'health warns about the fallback after a timeout'
  )
  assert_nil(
    after_timeout:find('Cell pixel size measured from the terminal', 1, true),
    'timeout must not be reported as a measurement'
  )

  -- 2. vim.tty.request raises: nothing was measured either.
  measure._reset()
  local error_px = nil
  measure.measure_cell_px({
    tty = {
      request = function()
        error('boom')
      end,
    },
    timeout = 20,
    default_cell_px = { 12, 24 },
  }, function(px)
    error_px = px
  end)
  vim.wait(1000, function()
    return error_px ~= nil
  end, 5)
  assert_true(error_px ~= nil, 'a raising request still delivers a cell size')
  assert_eq(error_px[1], 12)
  assert_eq(error_px[2], 24)
  assert_eq(measure.is_measured(), false, 'a raising tty.request must not count as a measurement')

  local after_error = health_dump(vim.tbl_extend('force', mathpeek.defaults, { default_cell_px = { 12, 24 } }))
  assert_true(
    after_error:find('warn:Cell pixel size not measured yet', 1, true) ~= nil,
    'health warns about the fallback after a request error'
  )
  assert_true(after_error:find('info:Current cell pixel size: 12x24 px', 1, true) ~= nil)
  assert_nil(
    after_error:find('Cell pixel size measured from the terminal', 1, true),
    'request error must not be reported as a measurement'
  )

  -- 3. A genuine answer right afterwards must flip the flag back to measured.
  measure._reset()
  local good_px = nil
  measure.measure_cell_px({
    tty = {
      request = function(_payload, _opts, cb)
        cb(nil, '\027[6;22;11t')
      end,
    },
    timeout = 50,
    default_cell_px = { 10, 20 },
  }, function(px)
    good_px = px
  end)
  vim.wait(1000, function()
    return good_px ~= nil
  end, 5)
  assert_true(good_px ~= nil)
  assert_eq(measure.is_measured(), true, 'a real CSI 16 t answer is still recorded as measured')

  measure._reset()
  vim.ui = orig_ui
end)

test('measure drops a late CSI 16 t answer from a superseded generation', function()
  -- 1. refresh() supersedes an in-flight request (e.g. VimResized)
  measure._reset()
  local stale_cb = nil
  measure.measure_cell_px({
    tty = {
      request = function(_payload, _opts, cb)
        stale_cb = cb
      end,
    },
    timeout = 1000,
    default_cell_px = { 10, 20 },
  }, function() end)
  assert_true(stale_cb ~= nil, 'in-flight request captured')

  local refreshed = nil
  measure.refresh({
    tty = {
      request = function(_payload, _opts, cb)
        cb(nil, '\027[6;44;22t')
      end,
    },
    timeout = 50,
    default_cell_px = { 10, 20 },
  }, function(px)
    refreshed = px
  end)
  vim.wait(1000, function()
    return refreshed ~= nil
  end, 5)
  assert_true(refreshed ~= nil, 'the fresh measurement settles despite the in-flight one')
  assert_eq(refreshed[1], 22)
  assert_eq(refreshed[2], 44)
  assert_eq(measure.is_measured(), true)

  -- The superseded request finally answers with different pixels: it must be dropped.
  stale_cb(nil, '\027[6;20;10t')
  vim.wait(50, function()
    return false
  end, 5)
  assert_eq(measure.get_cell_px(nil)[1], 22, 'stale answer did not overwrite the newer measurement')
  assert_eq(measure.get_cell_px(nil)[2], 44)
  assert_eq(measure.is_measured(), true)

  -- 2. _reset() supersedes as well
  measure._reset()
  local late_cb = nil
  measure.measure_cell_px({
    tty = {
      request = function(_payload, _opts, cb)
        late_cb = cb
      end,
    },
    timeout = 1000,
    default_cell_px = { 10, 20 },
  }, function() end)
  assert_true(late_cb ~= nil)
  measure._reset()
  assert_eq(measure.is_measured(), false)
  late_cb(nil, '\027[6;20;10t')
  vim.wait(50, function()
    return false
  end, 5)
  assert_eq(measure.is_measured(), false, 'late answer after _reset is dropped')
  assert_eq(measure.get_cell_px({ 10, 20 })[1], 10, 'fallback still reported')

  -- 3. A superseded generation must not leave the module stuck in `measuring`
  measure._reset()
  measure.measure_cell_px({
    tty = { request = function() end },
    timeout = 1000,
  }, function() end)
  local fresh = nil
  measure.refresh({
    tty = {
      request = function(_payload, _opts, cb)
        cb(nil, '\027[6;26;13t')
      end,
    },
    timeout = 50,
    default_cell_px = { 10, 20 },
  }, function(px)
    fresh = px
  end)
  vim.wait(1000, function()
    return fresh ~= nil
  end, 5)
  assert_true(fresh ~= nil, 'a new measurement can start after a superseded one')
  assert_eq(fresh[1], 13)
  assert_eq(fresh[2], 26)
  assert_eq(measure.is_measured(), true)

  measure._reset()
end)

test('health.check distinguishes a measured cell size from the unmeasured fallback', function()
  local orig_ui = vim.ui
  vim.ui = { img = { set = function() end, del = function() end } }
  local cfg = vim.tbl_extend('force', mathpeek.defaults, { default_cell_px = { 10, 20 } })

  -- 1. Never measured: report the fallback value and say so explicitly
  measure._reset()
  local unmeasured = health_dump(cfg)
  assert_true(unmeasured:find('info:Current cell pixel size: 10x20 px', 1, true) ~= nil)
  assert_true(unmeasured:find('not measured yet', 1, true) ~= nil, 'unmeasured state reported')
  assert_true(
    unmeasured:find('warn:Cell pixel size not measured yet', 1, true) ~= nil,
    'unmeasured state is a warning, not a success'
  )
  assert_nil(
    unmeasured:find('Cell pixel size measured from the terminal', 1, true),
    'measured success line absent while unmeasured'
  )

  -- 2. Measured from the terminal: report the real value and the ok line
  local cell = nil
  measure.measure_cell_px({
    tty = {
      request = function(_payload, _opts, cb)
        cb(nil, '\027[6;22;11t')
      end,
    },
    timeout = 50,
    default_cell_px = { 10, 20 },
  }, function(px)
    cell = px
  end)
  vim.wait(500, function()
    return cell ~= nil
  end, 5)
  assert_eq(measure.is_measured(), true)
  local measured = health_dump(cfg)
  assert_true(measured:find('info:Current cell pixel size: 11x22 px', 1, true) ~= nil)
  assert_true(measured:find('ok:Cell pixel size measured from the terminal', 1, true) ~= nil)
  assert_nil(measured:find('not measured yet', 1, true), 'no unmeasured warning once measured')

  measure._reset()
  vim.ui = orig_ui
end)

-- ---------------------------------------------------------------------------
-- 7. Global variable leak check
-- ---------------------------------------------------------------------------
test('no unexpected global variables leaked by Phase 3 modules', function()
  local allowed = {
    loaded_mathpeek = true,
  }
  local suspect = {}
  for k, _ in pairs(_G) do
    if type(k) == 'string' and k:lower():find('mathpeek', 1, true) and not allowed[k] then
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
