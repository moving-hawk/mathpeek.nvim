-- `:checkhealth mathpeek` implementation.
local M = {}

local EXPECTED_PROTOCOL = 1

local function has_treesitter_parser(lang)
  if type(vim.treesitter) ~= 'table' or type(vim.treesitter.language) ~= 'table' then
    return false
  end
  local ok_add, res_add = pcall(vim.treesitter.language.add, lang)
  if ok_add and res_add == true then
    return true
  end
  local ok_insp, info = pcall(vim.treesitter.language.inspect, lang)
  return ok_insp and type(info) == 'table'
end

local function format_nvim_version()
  local v = vim.version()
  if type(v) == 'table' then
    return string.format('%d.%d.%d', v.major or 0, v.minor or 0, v.patch or 0)
  end
  return 'unknown'
end

local function probe_daemon_hello(bin_path, opts)
  opts = opts or {}
  if type(opts.probe_fn) == 'function' then
    return opts.probe_fn(bin_path)
  end

  local rpc = require('mathpeek.rpc')
  local st = rpc.status()
  if st.running and st.handshake_ok then
    return {
      ok = true,
      protocol = EXPECTED_PROTOCOL,
      version = st.daemon_version or 'unknown',
    }
  end

  local done = false
  local out_res = nil
  local ok_sys, proc = pcall(vim.system, { bin_path }, {
    stdin = true,
    stdout = true,
    stderr = true,
    text = true,
  }, function(res)
    done = true
    out_res = res
  end)

  if not ok_sys or not proc then
    return { ok = false, err = tostring(proc) }
  end

  local hello_line = vim.json.encode({ type = 'hello', protocol = EXPECTED_PROTOCOL }) .. '\n'
  local shutdown_line = vim.json.encode({ type = 'shutdown' }) .. '\n'
  pcall(proc.write, proc, hello_line)
  pcall(proc.write, proc, shutdown_line)
  pcall(proc.write, proc, nil)

  vim.wait(1000, function()
    return done
  end, 10)

  if not done then
    pcall(proc.kill, proc, 'sigterm')
    return { ok = false, err = 'daemon hello handshake timed out' }
  end

  local stdout = out_res and out_res.stdout or ''
  for line in (stdout .. '\n'):gmatch('(.-)\n') do
    local trimmed = vim.trim(line)
    if trimmed ~= '' then
      local ok_dec, msg = pcall(vim.json.decode, trimmed)
      if ok_dec and type(msg) == 'table' and msg.type == 'hello' then
        return {
          ok = msg.protocol == EXPECTED_PROTOCOL,
          protocol = msg.protocol,
          version = msg.version,
          err = msg.protocol ~= EXPECTED_PROTOCOL
              and string.format('protocol mismatch: expected %d, got %s', EXPECTED_PROTOCOL, tostring(msg.protocol))
            or nil,
        }
      end
    end
  end

  local stderr = out_res and vim.trim(out_res.stderr or '') or ''
  return {
    ok = false,
    err = stderr ~= '' and stderr or 'no hello response from daemon',
  }
end

--- Run all `:checkhealth mathpeek` diagnostics.
---@param opts table|nil optional dependency overrides for unit testing
function M.check(opts)
  opts = opts or {}
  local health = opts.health or vim.health
  local img = require('mathpeek.ui.img')
  local measure = require('mathpeek.ui.measure')
  local rpc = require('mathpeek.rpc')
  local cache = require('mathpeek.cache')
  local texlab = require('mathpeek.texlab')
  local mathpeek = require('mathpeek')

  local cfg = opts.config or mathpeek.get_config() or {}

  health.start('mathpeek.nvim')

  -- 1. Neovim version (>= 0.13)
  local ver_str = format_nvim_version()
  if vim.fn.has('nvim-0.13') == 1 then
    health.ok(string.format('Neovim %s (>= 0.13)', ver_str))
  else
    health.error(
      string.format('Neovim %s is below minimum required 0.13', ver_str),
      'Upgrade to Neovim 0.13+ for vim.ui.img and vim.tty support'
    )
  end

  -- 2. vim.ui.img availability
  if img.is_available() then
    health.ok('vim.ui.img is available')
  else
    health.error(
      'vim.ui.img is unavailable',
      'Ensure Neovim 0.13+ is running in a terminal supporting the Kitty graphics protocol'
    )
  end

  -- 3. vim.tty & current cell pixel dimensions
  local tty_ok = type(vim.tty) == 'table' and type(vim.tty.request) == 'function'
  if tty_ok then
    health.ok('vim.tty.request is available')
  else
    health.warn('vim.tty.request is unavailable; using default_cell_px fallback')
  end
  local cell_px = measure.get_cell_px(cfg.default_cell_px)
  health.info(string.format('Current cell pixel size: %dx%d px', cell_px[1], cell_px[2]))
  if measure.is_measured() then
    health.ok('Cell pixel size measured from the terminal (CSI 16 t)')
  else
    health.warn(
      string.format(
        'Cell pixel size not measured yet: showing the default_cell_px fallback %dx%d px',
        cell_px[1],
        cell_px[2]
      ),
      'CSI 16 t measurement runs automatically on the first render; override default_cell_px if the fallback is wrong'
    )
  end

  -- 4. Treesitter parsers
  local parsers = {
    { name = 'markdown_inline', required = false, note = 'built-in markdown math block parser' },
    { name = 'latex', required = false, note = 'optional; local scanner fallback active when absent' },
    { name = 'typst', required = false, note = 'optional; local scanner fallback active when absent' },
  }
  for _, p in ipairs(parsers) do
    local parser_ok = opts.ts_check_fn and opts.ts_check_fn(p.name) or has_treesitter_parser(p.name)
    if parser_ok then
      health.ok(string.format("Treesitter parser '%s' installed", p.name))
    else
      health.info(string.format("Treesitter parser '%s' not found (%s)", p.name, p.note))
    end
  end

  -- 5. Daemon binary path & protocol/version probe
  local custom_path = type(cfg.daemon) == 'table' and cfg.daemon.path or nil
  local bin_path = rpc.find_binary(custom_path, opts.root)
  if not bin_path then
    health.error(
      'mathpeek-daemon binary not found',
      'Run :MathpeekInstall or build locally with `cargo build --release --locked` in daemon/'
    )
  else
    health.ok('mathpeek-daemon binary: ' .. bin_path)
    local probe = probe_daemon_hello(bin_path, opts)
    if probe and probe.ok then
      health.ok(
        string.format(
          'Daemon handshake ok (protocol=%s, version=%s)',
          tostring(probe.protocol),
          tostring(probe.version)
        )
      )
    elseif probe and probe.protocol ~= nil and probe.protocol ~= EXPECTED_PROTOCOL then
      health.error(probe.err or 'Daemon protocol mismatch', 'Run :MathpeekInstall to update mathpeek-daemon')
    else
      health.warn(
        'Daemon hello probe did not succeed: ' .. tostring(probe and probe.err or 'unknown error'),
        'Ensure mathpeek-daemon is built from the matching plugin version (:MathpeekInstall)'
      )
    end
  end

  -- 6. Optional texlab status
  local tl_status = opts.texlab_status or texlab.status(cfg)
  if tl_status.disabled then
    health.info('texlab integration disabled by config (texlab = false)')
  elseif (tl_status.active_clients or 0) > 0 then
    health.ok(
      string.format(
        'texlab LSP active (%d client%s)',
        tl_status.active_clients,
        tl_status.active_clients == 1 and '' or 's'
      )
    )
  elseif tl_status.executable then
    health.ok('texlab executable found on PATH (optional external macro discovery ready)')
  else
    health.info('texlab not found (optional; only used for external TeX macro discovery)')
  end

  -- 7. Cache summary
  local stats = cache.stats()
  health.info(
    string.format('LRU cache: %d/%d entries (hits=%d, misses=%d)', stats.size, stats.capacity, stats.hits, stats.misses)
  )
end

return M
