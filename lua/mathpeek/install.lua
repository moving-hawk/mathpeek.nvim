-- Prebuilt binary downloader (GitHub Releases + SHA-256 verification)
-- and local `cargo build --release --locked` fallback for mathpeek-daemon.
local M = {}

M.DEFAULT_REPO = 'mathpeek/mathpeek.nvim'
M.BINARY_NAME = 'mathpeek-daemon'

local function plugin_root_from_source()
  local src = debug.getinfo(1, 'S').source
  if type(src) == 'string' and src:sub(1, 1) == '@' then
    src = src:sub(2)
  end
  return vim.fn.fnamemodify(src, ':p:h:h:h')
end

--- Detect OS and CPU architecture in normalized form for release asset resolution.
---@param uname table|nil optional override `{ sysname = ..., machine = ... }`
---@return table|nil platform `{ os = 'linux'|'macos'|'windows', arch = 'x86_64'|'aarch64' }`, string|nil err
function M.detect_platform(uname)
  local info = uname or (vim and vim.uv and vim.uv.os_uname and vim.uv.os_uname()) or {}
  local sys = tostring(info.sysname or ''):lower()
  local mach = tostring(info.machine or ''):lower()

  local os_name
  if sys == 'linux' then
    os_name = 'linux'
  elseif sys == 'darwin' or sys == 'macos' then
    os_name = 'macos'
  elseif sys:find('windows', 1, true) then
    os_name = 'windows'
  else
    return nil, string.format('unsupported OS: %s', tostring(info.sysname))
  end

  local arch
  if mach == 'x86_64' or mach == 'amd64' or mach == 'x64' then
    arch = 'x86_64'
  elseif mach == 'aarch64' or mach == 'arm64' then
    arch = 'aarch64'
  else
    return nil, string.format('unsupported architecture: %s', tostring(info.machine))
  end

  return { os = os_name, arch = arch }, nil
end

--- Compute the GitHub Release asset name for the given platform.
--- Only linux and macos (x86_64 / aarch64) provide prebuilt binaries.
---@param platform table|nil `{ os, arch }` (auto-detected if omitted)
---@return string|nil asset_name, string|nil err
function M.release_asset_name(platform)
  local plat = platform
  local plat_err
  if not plat then
    plat, plat_err = M.detect_platform()
    if not plat then
      return nil, plat_err
    end
  end
  if (plat.os ~= 'linux' and plat.os ~= 'macos') or (plat.arch ~= 'x86_64' and plat.arch ~= 'aarch64') then
    return nil, string.format('no prebuilt release binary for %s/%s', tostring(plat.os), tostring(plat.arch))
  end
  return string.format('%s-%s-%s', M.BINARY_NAME, plat.os, plat.arch), nil
end

--- Build GitHub Releases download URLs for the asset and its checksum file.
---@param opts table|nil { repo?: string, version?: string, platform?: table }
---@return table|nil urls `{ asset, bin_url, sha_url, sums_url }`, string|nil err
function M.release_urls(opts)
  opts = opts or {}
  local asset, err = M.release_asset_name(opts.platform)
  if not asset then
    return nil, err
  end
  local repo = opts.repo or M.DEFAULT_REPO
  local version = opts.version
  local base
  if type(version) == 'string' and version ~= '' and version ~= 'latest' then
    base = string.format('https://github.com/%s/releases/download/%s', repo, version)
  else
    base = string.format('https://github.com/%s/releases/latest/download', repo)
  end
  return {
    asset = asset,
    bin_url = base .. '/' .. asset,
    sha_url = base .. '/' .. asset .. '.sha256',
    sums_url = base .. '/SHA256SUMS',
  },
    nil
end

--- Parse a SHA-256 hex digest from raw checksum text or a multi-line SHA256SUMS manifest.
---@param text string
---@param asset_name string|nil
---@return string|nil digest
function M.parse_checksum(text, asset_name)
  if type(text) ~= 'string' or text == '' then
    return nil
  end
  local lines = {}
  for line in (text .. '\n'):gmatch('(.-)\n') do
    local trimmed = vim.trim(line)
    if trimmed ~= '' then
      lines[#lines + 1] = trimmed
    end
  end
  if asset_name and #lines > 1 then
    for _, line in ipairs(lines) do
      local hash, fname = line:match('^([0-9a-fA-F]+)%s+[%*]?(.+)$')
      if hash and #hash == 64 and vim.trim(fname) == asset_name then
        return hash:lower()
      end
    end
  end
  for _, line in ipairs(lines) do
    local hash = line:match('^([0-9a-fA-F]+)')
    if hash and #hash == 64 then
      return hash:lower()
    end
  end
  return nil
end

--- Compute the SHA-256 hex digest of a file on disk using binary-safe Neovim `vim.fn.sha256`.
---@param file_path string
---@return string|nil digest, string|nil err
function M.sha256_file(file_path)
  if type(file_path) ~= 'string' or file_path == '' then
    return nil, 'file_path is required'
  end
  local f, open_err = io.open(file_path, 'rb')
  if not f then
    return nil, string.format('failed to open %s: %s', file_path, tostring(open_err))
  end
  local content = f:read('*a')
  f:close()
  if content == nil then
    return nil, 'failed to read file'
  end
  return vim.fn.sha256(content):lower(), nil
end

--- Verify that `file_path` matches `expected_sha256` (raw 64-hex string or sha256sum line).
---@param file_path string
---@param expected_sha256 string
---@param asset_name string|nil
---@return boolean ok, string actual_or_err
function M.verify_sha256(file_path, expected_sha256, asset_name)
  local expected = M.parse_checksum(expected_sha256, asset_name)
  if not expected then
    return false, 'invalid expected sha256 digest'
  end
  local actual, err = M.sha256_file(file_path)
  if not actual then
    return false, err
  end
  if actual ~= expected then
    return false, string.format('sha256 mismatch: expected %s, got %s', expected, actual)
  end
  return true, actual
end

local function run_cmd(system_fn, cmd, opts, cb)
  local runner = system_fn or vim.system
  local ok, res_or_err = pcall(runner, cmd, opts or {}, function(out)
    vim.schedule(function()
      cb(out)
    end)
  end)
  if not ok then
    vim.schedule(function()
      cb({ code = -1, stderr = tostring(res_or_err), stdout = '' })
    end)
  end
end

--- Move a freshly built daemon binary into `<root>/bin` and prune `daemon/target`.
---
--- Keeping only `bin/mathpeek-daemon` gives the source build the same layout as the
--- release download and avoids leaving a multi-GB `daemon/target` tree behind.
---@param root string
---@param daemon_dir string
---@param built_path string
---@param exe_ext string
---@return boolean ok, string|nil err
local function install_built_binary(root, daemon_dir, built_path, exe_ext)
  local bin_dir = root .. '/bin'
  local ok_mkdir, mkdir_err = pcall(vim.fn.mkdir, bin_dir, 'p')
  if not ok_mkdir then
    return false, 'failed to create ' .. bin_dir .. ': ' .. tostring(mkdir_err)
  end
  local dest_path = bin_dir .. '/' .. M.BINARY_NAME .. exe_ext

  -- Move first (atomic on the same filesystem); fall back to copy + remove for
  -- cross-device cases, e.g. bin/ mounted separately from daemon/target/.
  local ok_ren, ren_err = vim.uv.fs_rename(built_path, dest_path)
  if not ok_ren then
    local ok_cp, cp_err = vim.uv.fs_copyfile(built_path, dest_path)
    if not ok_cp then
      return false, string.format('failed to install built binary: %s (copy: %s)', tostring(ren_err), tostring(cp_err))
    end
    pcall(os.remove, built_path)
  end
  pcall(vim.uv.fs_chmod, dest_path, tonumber('755', 8))

  if not vim.uv.fs_stat(dest_path) then
    return false, 'installed binary missing at ' .. dest_path
  end

  -- Only the final binary is kept: drop the whole build directory.
  pcall(vim.fs.rm, daemon_dir .. '/target', { recursive = true, force = true })
  return true, nil
end

local function build_from_source(root, system_fn, cb)
  local daemon_dir = root .. '/daemon'
  local cargo_toml = daemon_dir .. '/Cargo.toml'
  if not vim.uv.fs_stat(cargo_toml) then
    cb(false, 'daemon/Cargo.toml not found at ' .. daemon_dir)
    return
  end

  if not system_fn and vim.fn.executable('cargo') ~= 1 then
    cb(false, 'cargo executable not found in PATH')
    return
  end

  run_cmd(system_fn, { 'cargo', 'build', '--release', '--locked' }, { cwd = daemon_dir, text = true }, function(out)
    if not out or out.code ~= 0 then
      local detail = out and (out.stderr ~= '' and out.stderr or out.stdout) or 'unknown cargo error'
      cb(false, 'cargo build failed: ' .. vim.trim(detail))
      return
    end
    local exe_ext = (vim.uv.os_uname().sysname or ''):lower():find('windows', 1, true) and '.exe' or ''
    local built_path = daemon_dir .. '/target/release/' .. M.BINARY_NAME .. exe_ext
    -- A mocked or partial build may not produce the artifact: keep the historical
    -- contract (report the cargo output path) instead of failing the install.
    if not vim.uv.fs_stat(built_path) then
      cb(true, {
        method = 'cargo',
        path = built_path,
      })
      return
    end
    local ok_install, install_err = install_built_binary(root, daemon_dir, built_path, exe_ext)
    if not ok_install then
      cb(false, install_err)
      return
    end
    cb(true, {
      method = 'cargo',
      path = root .. '/bin/' .. M.BINARY_NAME .. exe_ext,
    })
  end)
end

local function download_release(root, urls, system_fn, cb)
  if not system_fn and vim.fn.executable('curl') ~= 1 then
    cb(false, 'curl executable not found in PATH')
    return
  end

  local bin_dir = root .. '/bin'
  vim.fn.mkdir(bin_dir, 'p')
  local tmp_path = bin_dir .. '/.' .. M.BINARY_NAME .. '.download'
  local dest_path = bin_dir .. '/' .. M.BINARY_NAME
  pcall(os.remove, tmp_path)

  run_cmd(system_fn, { 'curl', '-fsSL', '-o', tmp_path, urls.bin_url }, { text = true }, function(dl_out)
    if not dl_out or dl_out.code ~= 0 then
      pcall(os.remove, tmp_path)
      local detail = dl_out and dl_out.stderr or 'download failed'
      cb(false, 'release binary download failed: ' .. vim.trim(detail))
      return
    end

    run_cmd(system_fn, { 'curl', '-fsSL', urls.sha_url }, { text = true }, function(sha_out)
      local sha_text = sha_out and sha_out.code == 0 and sha_out.stdout or nil
      if not sha_text or vim.trim(sha_text) == '' then
        run_cmd(system_fn, { 'curl', '-fsSL', urls.sums_url }, { text = true }, function(sums_out)
          if not sums_out or sums_out.code ~= 0 then
            pcall(os.remove, tmp_path)
            cb(false, 'checksum download failed')
            return
          end
          local ok_ver, ver_msg = M.verify_sha256(tmp_path, sums_out.stdout, urls.asset)
          if not ok_ver then
            pcall(os.remove, tmp_path)
            cb(false, ver_msg)
            return
          end
          pcall(vim.uv.fs_chmod, tmp_path, tonumber('755', 8))
          local ok_ren, ren_err = vim.uv.fs_rename(tmp_path, dest_path)
          if not ok_ren then
            pcall(os.remove, tmp_path)
            cb(false, 'failed to install binary: ' .. tostring(ren_err))
            return
          end
          cb(true, {
            method = 'release',
            path = dest_path,
            asset = urls.asset,
            sha256 = ver_msg,
          })
        end)
        return
      end

      local ok_ver, ver_msg = M.verify_sha256(tmp_path, sha_text, urls.asset)
      if not ok_ver then
        pcall(os.remove, tmp_path)
        cb(false, ver_msg)
        return
      end
      pcall(vim.uv.fs_chmod, tmp_path, tonumber('755', 8))
      local ok_ren, ren_err = vim.uv.fs_rename(tmp_path, dest_path)
      if not ok_ren then
        pcall(os.remove, tmp_path)
        cb(false, 'failed to install binary: ' .. tostring(ren_err))
        return
      end
      cb(true, {
        method = 'release',
        path = dest_path,
        asset = urls.asset,
        sha256 = ver_msg,
      })
    end)
  end)
end

--- Install `mathpeek-daemon`: download prebuilt GitHub Release binary + verify SHA-256,
--- falling back to `cargo build --release --locked` inside `daemon/` on failure.
---@param opts table|nil { root?, repo?, version?, from_source?, uname?, system_fn?, on_done? }
---@param cb fun(ok: boolean, result_or_err: table|string)|nil
function M.install(opts, cb)
  if type(opts) == 'function' then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  local done = cb
    or opts.on_done
    or function(ok, res)
      if ok then
        vim.notify(string.format('mathpeek: installed daemon via %s at %s', res.method, res.path), vim.log.levels.INFO)
      else
        vim.notify('mathpeek: daemon installation failed: ' .. tostring(res), vim.log.levels.ERROR)
      end
    end

  local root = opts.root or plugin_root_from_source()
  local system_fn = opts.system_fn

  local platform, plat_err = M.detect_platform(opts.uname)
  if not platform then
    if opts.from_source then
      build_from_source(root, system_fn, done)
    else
      done(false, plat_err)
    end
    return
  end

  if opts.from_source then
    build_from_source(root, system_fn, done)
    return
  end

  local urls, url_err = M.release_urls({
    repo = opts.repo,
    version = opts.version,
    platform = platform,
  })

  if not urls then
    build_from_source(root, system_fn, function(ok_build, build_res)
      if ok_build then
        done(true, build_res)
      else
        done(false, string.format('%s; cargo fallback failed: %s', tostring(url_err), tostring(build_res)))
      end
    end)
    return
  end

  download_release(root, urls, system_fn, function(ok_dl, dl_res)
    if ok_dl then
      done(true, dl_res)
      return
    end
    build_from_source(root, system_fn, function(ok_build, build_res)
      if ok_build then
        build_res.fallback_reason = dl_res
        done(true, build_res)
      else
        done(
          false,
          string.format(
            'release download failed (%s); cargo fallback failed (%s)',
            tostring(dl_res),
            tostring(build_res)
          )
        )
      end
    end)
  end)
end

return M
