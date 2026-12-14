-- Terminal cell pixel measurement (CSI 16 t) and pure-Lua PNG IHDR parsing.
local M = {}

local PNG_SIG = '\137PNG\r\n\26\n'
local DEFAULT_CELL_PX = { 10, 20 }

local cached_cell_px = nil
-- Whether `cached_cell_px` came from a real CSI 16 t response (as opposed to the
-- `default_cell_px` fallback). Surfaced by `:checkhealth mathpeek`.
local measured_from_terminal = false
local measuring = false
-- Generation counter: bumped whenever a measurement starts or is superseded, so a
-- late CSI 16 t answer from an older generation cannot pollute newer state.
local epoch = 0
local pending_callbacks = {}
local pending_timer = nil

local function read_u32_be(bytes, offset)
  local b1, b2, b3, b4 = bytes:byte(offset, offset + 3)
  if not b4 then
    return nil
  end
  return ((b1 * 256 + b2) * 256 + b3) * 256 + b4
end

local function normalize_default(default_cell_px)
  if type(default_cell_px) == 'table' then
    local w = tonumber(default_cell_px[1])
    local h = tonumber(default_cell_px[2])
    if w and w > 0 and h and h > 0 then
      return { math.floor(w), math.floor(h) }
    end
  end
  return { DEFAULT_CELL_PX[1], DEFAULT_CELL_PX[2] }
end

--- Parse a terminal CSI 16 t response: ESC [ 6 ; <height> ; <width> t.
--- Note: height comes BEFORE width in the terminal response.
---@param data string|nil
---@return table|nil cell_px { width, height }
function M.parse_csi_16t(data)
  if type(data) ~= 'string' or data == '' then
    return nil
  end
  local h_str, w_str = data:match('\027%[6;(%d+);(%d+)t')
  if not h_str or not w_str then
    return nil
  end
  local h = tonumber(h_str)
  local w = tonumber(w_str)
  if not w or not h or w <= 0 or h <= 0 then
    return nil
  end
  return { w, h }
end

--- Parse width and height from a PNG byte string's IHDR chunk.
---@param bytes string
---@return number|nil width, number|string height_or_err
function M.parse_png_ihdr(bytes)
  if type(bytes) ~= 'string' then
    return nil, 'png bytes must be a string'
  end
  if #bytes < 24 then
    return nil, 'png data shorter than 24 bytes'
  end
  if bytes:sub(1, 8) ~= PNG_SIG then
    return nil, 'invalid png signature'
  end
  local chunk_len = read_u32_be(bytes, 9)
  local chunk_type = bytes:sub(13, 16)
  if chunk_type ~= 'IHDR' or chunk_len ~= 13 then
    return nil, 'invalid png IHDR chunk'
  end
  -- 0-indexed bytes 16..23 correspond to 1-indexed Lua positions 17..24
  local w = read_u32_be(bytes, 17)
  local h = read_u32_be(bytes, 21)
  if not w or not h or w <= 0 or h <= 0 then
    return nil, 'invalid png dimensions'
  end
  return w, h
end

local function flush_callbacks(cell_px)
  local cbs = pending_callbacks
  pending_callbacks = {}
  measuring = false
  for _, cb in ipairs(cbs) do
    cb({ cell_px[1], cell_px[2] })
  end
end

local function close_timer(timer)
  if not timer then
    return
  end
  -- Both calls are safe to repeat and may race with a pending firing.
  pcall(timer.stop, timer)
  pcall(timer.close, timer)
end

--- Invalidate any in-flight measurement and release its timer.
--- Waiters stay queued and are served by the next generation.
local function supersede_generation()
  epoch = epoch + 1
  measuring = false
  close_timer(pending_timer)
  pending_timer = nil
end

--- Whether any terminal UI is attached. CSI 16 t responses can only be produced
--- by an attached UI, so headless sessions (CI, `nvim --headless -l`) must not
--- request terminal geometry.
local function has_attached_ui()
  local ok, uis = pcall(vim.api.nvim_list_uis)
  if not ok or type(uis) ~= 'table' then
    return false
  end
  return #uis > 0
end

--- Measure cell pixel size asynchronously via vim.tty.request('\027[16t', ...).
--- Falls back to default_cell_px if vim.tty is unavailable, errors, or times out.
---@param opts table|nil { timeout?: number, default_cell_px?: number[], tty?: table }
---@param cb fun(cell_px: number[])
function M.measure_cell_px(opts, cb)
  if type(opts) == 'function' then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  local fallback = normalize_default(opts.default_cell_px)
  local timeout = tonumber(opts.timeout) or 200

  if type(cb) == 'function' then
    table.insert(pending_callbacks, cb)
  end

  if measuring then
    return
  end

  -- An injected `tty` (tests) also stands in for an attached UI.
  local tty = opts.tty or vim.tty
  local injected = opts.tty ~= nil
  if type(tty) ~= 'table' or type(tty.request) ~= 'function' or not (injected or has_attached_ui()) then
    cached_cell_px = fallback
    measured_from_terminal = false
    flush_callbacks(fallback)
    return
  end

  measuring = true
  -- New generation: any late answer from an older one is dropped by `finish`.
  epoch = epoch + 1
  local my_epoch = epoch
  local settled = false
  local my_timer = nil

  local function finish(result)
    if settled then
      return
    end
    settled = true
    close_timer(my_timer)
    if my_epoch ~= epoch then
      -- Superseded by refresh()/_reset()/a newer measurement: drop the late answer
      -- instead of overwriting the newer generation's state.
      return
    end
    if pending_timer == my_timer then
      pending_timer = nil
    end
    cached_cell_px = result or fallback
    measured_from_terminal = result ~= nil
    flush_callbacks(cached_cell_px)
  end

  -- Safety net: a terminal may never answer CSI 16 t. Without this the pending
  -- callbacks would be stranded and `measuring` would stay true forever.
  local uv = vim.uv
  if timeout > 0 and type(uv) == 'table' and type(uv.new_timer) == 'function' then
    pending_timer = uv.new_timer()
  end
  my_timer = pending_timer
  if my_timer == nil then
    -- No timer available: this is a fallback, not a terminal measurement.
    finish(nil)
    return
  end
  my_timer:start(
    timeout,
    0,
    vim.schedule_wrap(function()
      -- The terminal never answered CSI 16 t within the timeout.
      finish(nil)
    end)
  )

  local ok, err = pcall(tty.request, '\027[16t', { timeout = timeout }, function(arg1, arg2)
    -- Handle either (err, data) or (data) callback signatures across 0.13 builds
    local raw = nil
    if type(arg2) == 'string' then
      raw = arg2
    elseif type(arg1) == 'string' then
      raw = arg1
    end
    vim.schedule(function()
      finish(M.parse_csi_16t(raw))
    end)
  end)

  if not ok then
    local _ = err
    -- vim.tty.request itself raised: nothing was measured.
    finish(nil)
  end
end

--- Return cached cell pixel dimensions, or trigger measurement if not yet cached.
---@param opts table|nil { timeout?: number, default_cell_px?: number[], force?: boolean }
---@param cb fun(cell_px: number[])
function M.ensure_cell_px(opts, cb)
  opts = opts or {}
  if cached_cell_px and not opts.force then
    if type(cb) == 'function' then
      cb({ cached_cell_px[1], cached_cell_px[2] })
    end
    return
  end
  M.measure_cell_px(opts, cb)
end

--- Return currently cached cell_px or the provided fallback without performing I/O.
---@param default_cell_px number[]|nil
---@return number[]
function M.get_cell_px(default_cell_px)
  if cached_cell_px then
    return { cached_cell_px[1], cached_cell_px[2] }
  end
  return normalize_default(default_cell_px)
end

--- Whether cell_px was measured from the terminal via CSI 16 t.
--- When false, `get_cell_px()` is reporting the `default_cell_px` fallback and a
--- real measurement still has to happen on the first render.
---@return boolean
function M.is_measured()
  return measured_from_terminal == true and cached_cell_px ~= nil
end

--- Invalidate cached measurement and re-measure (e.g. on VimResized).
---@param opts table|nil
---@param cb fun(cell_px: number[])|nil
function M.refresh(opts, cb)
  cached_cell_px = nil
  measured_from_terminal = false
  -- Cancel the in-flight generation first: its late answer must not land on the
  -- state produced by the fresh measurement started below.
  supersede_generation()
  M.measure_cell_px(opts, cb)
end

--- Reset cached state (for unit tests).
function M._reset()
  cached_cell_px = nil
  measured_from_terminal = false
  pending_callbacks = {}
  supersede_generation()
end

return M
