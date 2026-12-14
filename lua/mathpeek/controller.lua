-- Main event orchestrator and 5-state machine: Hidden / Pending / Shown / Stale / ErrorText.
local M = {}

local extract = require('mathpeek.extract')
local cursor = require('mathpeek.cursor')
local macro = require('mathpeek.macro')
local typst = require('mathpeek.typst')
local texlab = require('mathpeek.texlab')
local cache = require('mathpeek.cache')
local rpc = require('mathpeek.rpc')
local measure = require('mathpeek.ui.measure')
local img = require('mathpeek.ui.img')
local window = require('mathpeek.ui.window')

local AUGROUP_NAME = 'mathpeek'
local LIFECYCLE_AUGROUP = 'mathpeek_lifecycle'

-- Supersampling factor fallback: `setup()` always materializes `oversample`, but
-- internally injected configs (tests, `configure()`) may omit it.
local DEFAULT_OVERSAMPLE = 2.0

local ctrl = {
  enabled = false,
  state = 'Hidden', -- 'Hidden' | 'Pending' | 'Shown' | 'Stale' | 'ErrorText'
  config = {},
  seq = 0,
  debounce_timer = nil,
  buf_ticks = {}, -- [bufnr] = last changedtick seen in TextChangedI
  debounce_pos = nil, -- { buf, row, col } cursor position when debounce was armed
  last_render_key = nil,
  last_geom = nil, -- { width, height }
  last_range = nil, -- { sr, sc, er, ec } of the formula backing the current frame
  last_display = nil, -- true for display math, false for inline math
  last_error = nil,
  active_buf = nil,
  active_win = nil,
  pumvisible_fn = nil,
  mode_fn = nil,
  render_fn = nil,
}

--- Clamp a user-provided `oversample` to a positive finite number.
--- Invalid values (nil, non-numeric, <= 0, NaN, inf) fall back to 2.0.
---@param value any
---@return number
function M.sanitize_oversample(value)
  local n = tonumber(value)
  if n == nil or n ~= n or n == math.huge or n <= 0 then
    return DEFAULT_OVERSAMPLE
  end
  return n
end

--- Horizontal alignment for the float: `align` only applies to display math.
--- Inline formulas always anchor to their starting delimiter (`'left'`).
---@param display boolean|nil
---@return string
local function resolve_align(display)
  if display == false then
    return 'left'
  end
  return ctrl.config.align
end

--- Extract the float-placement options for `ui/window.lua`.
---@param opts table|nil
---@return table window_opts
local function window_opts(opts)
  opts = opts or {}
  local display = opts.display
  if display == nil then
    display = ctrl.last_display
  end
  return {
    border = ctrl.config.border,
    position = ctrl.config.position,
    align = resolve_align(display),
    display = display,
    range = opts.range,
    win = opts.win,
    cursor_row = opts.cursor_row,
    cursor_col = opts.cursor_col,
  }
end

local lifecycle_ready = false

-- VimLeavePre must stay registered even while automatic preview is disabled
-- (`:MathpeekDisable` deletes AUGROUP_NAME), so it lives in its own augroup.
local function ensure_lifecycle_autocmds()
  if lifecycle_ready and pcall(vim.api.nvim_get_autocmds, { group = LIFECYCLE_AUGROUP }) then
    return
  end
  pcall(vim.api.nvim_create_augroup, LIFECYCLE_AUGROUP, { clear = true })
  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = LIFECYCLE_AUGROUP,
    callback = function()
      M.hide()
      rpc.shutdown()
    end,
  })
  lifecycle_ready = true
end

local function stop_debounce()
  if ctrl.debounce_timer then
    pcall(ctrl.debounce_timer.stop, ctrl.debounce_timer)
    pcall(ctrl.debounce_timer.close, ctrl.debounce_timer)
    ctrl.debounce_timer = nil
  end
end

local function is_pum_visible()
  if ctrl.pumvisible_fn then
    return ctrl.pumvisible_fn() == 1
  end
  return vim.fn.pumvisible() == 1
end

local function current_mode()
  if ctrl.mode_fn then
    return ctrl.mode_fn()
  end
  return vim.api.nvim_get_mode().mode
end

local function is_mode_enabled(mode_str)
  local modes = ctrl.config.modes
  if type(modes) ~= 'table' or #modes == 0 then
    return true
  end
  local short = tostring(mode_str or 'n'):sub(1, 1)
  for _, m in ipairs(modes) do
    if m == short or m == mode_str then
      return true
    end
  end
  return false
end

local function is_filetype_enabled(ft)
  local fts = ctrl.config.filetypes
  if type(fts) ~= 'table' or #fts == 0 then
    return true
  end
  for _, item in ipairs(fts) do
    if item == ft then
      return true
    end
  end
  return false
end

local function get_normal_fg()
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = 'Normal', link = false })
  if ok and type(hl) == 'table' and type(hl.fg) == 'number' then
    return string.format('#%06x', hl.fg)
  end
  return '#cdd6f4'
end

local function on_texlab_updated(updated_buf)
  if not ctrl.enabled or not updated_buf or not vim.api.nvim_buf_is_valid(updated_buf) then
    return
  end
  if vim.api.nvim_get_current_buf() == updated_buf then
    ctrl.last_render_key = nil
    M.update()
  end
end

local function build_pipeline_payload(bufnr, formula, opts)
  local injected_src = cursor.apply(formula)
  local final_src = injected_src
  local preamble = nil
  local root = nil

  if formula.lang == 'latex' then
    local macros = macro.collect(bufnr, ctrl.config)
    if not (opts and opts.scroll_only) then
      texlab.refresh_dependencies(bufnr, ctrl.config, on_texlab_updated)
      texlab.resolve_unknown_macros(bufnr, formula, macros, ctrl.config, on_texlab_updated)
    end
    local expanded, exp_err = macro.expand(injected_src, macros)
    if not expanded then
      return nil, exp_err
    end
    final_src = expanded
  elseif formula.lang == 'typst' then
    preamble = typst.collect_preamble(bufnr, formula.range[1], formula.range[2])
    root = typst.find_root(bufnr)
  end

  local key = table.concat({
    formula.lang,
    formula.display and '1' or '0',
    final_src,
    preamble or '',
    root or '',
    get_normal_fg(),
  }, '\0')

  return {
    lang = formula.lang,
    display = formula.display == true,
    source = final_src,
    preamble = preamble,
    root = root,
    key = key,
  },
    nil
end

-- Manual renders bypass extraction/macro expansion: the expression is sent as-is.
local function build_manual_payload(expr, opts)
  if type(expr) ~= 'string' or expr == '' then
    return nil, { kind = 'protocol', message = 'expression cannot be empty' }
  end
  local lang = opts.lang or 'latex'
  local display = opts.display == true
  local key = table.concat({
    lang,
    display and '1' or '0',
    expr,
    opts.preamble or '',
    opts.root or '',
    get_normal_fg(),
  }, '\0')
  return {
    lang = lang,
    display = display,
    source = expr,
    preamble = opts.preamble,
    root = opts.root,
    key = key,
  },
    nil
end

local function handle_failure(err, opts)
  opts = opts or {}
  if opts.display ~= nil then
    ctrl.last_display = opts.display == true
  end
  local msg = type(err) == 'table' and err.message or tostring(err or 'render failed')
  ctrl.last_error = msg
  ctrl.last_render_key = nil

  if (ctrl.state == 'Shown' or ctrl.state == 'Stale') and img.current_id() ~= nil and window.is_open() then
    ctrl.state = 'Stale'
    window.set_error_status(msg, { border = ctrl.config.border })
  else
    ctrl.state = 'ErrorText'
    window.show_error(msg, window_opts(opts))
  end
end

local function apply_rendered_png(png_bytes, w, h, cell_w, cell_h, payload_key, opts)
  opts = opts or {}
  if opts.display ~= nil then
    ctrl.last_display = opts.display == true
  end
  local width_cells = math.max(1, math.ceil(w / cell_w))
  local height_cells = math.max(1, math.ceil(h / cell_h))

  local wopts = window_opts(opts)
  wopts.width = width_cells
  wopts.height = height_cells
  local geom = window.open_or_update(wopts)

  -- Extremely flat split: not even one content row is available. Skip the
  -- float entirely rather than covering the cursor line.
  if not geom then
    local err = { kind = 'ui', message = 'insufficient screen space for preview' }
    handle_failure(err, opts)
    return nil, err
  end

  local img_id, img_err = img.show(png_bytes, {
    row = geom.row,
    col = geom.col,
    width = geom.width,
    height = geom.height,
    zindex = geom.zindex,
  })

  if not img_id then
    ctrl.state = 'ErrorText'
    ctrl.last_error = img_err or 'vim.ui.img unavailable'
    window.set_error_status(ctrl.last_error, { border = ctrl.config.border })
    return nil, { kind = 'ui', message = ctrl.last_error }
  end

  ctrl.state = 'Shown'
  ctrl.last_render_key = payload_key
  ctrl.last_geom = { width = width_cells, height = height_cells }
  ctrl.last_error = nil
  if opts.range ~= nil then
    ctrl.last_range = opts.range
  end

  return {
    img_id = img_id,
    winid = geom.winid,
    width_px = w,
    height_px = h,
    width_cells = width_cells,
    height_cells = height_cells,
  }
end

local function dispatch_render(payload, opts)
  opts = opts or {}
  opts = vim.tbl_extend('force', opts, { display = payload.display == true })
  ctrl.last_display = opts.display
  ctrl.seq = ctrl.seq + 1
  local my_seq = ctrl.seq
  local manual = opts.manual == true

  local function outdated()
    if my_seq ~= ctrl.seq or ctrl.state == 'Hidden' then
      return true
    end
    -- Manual renders are explicit user actions: they must still complete while
    -- automatic preview is disabled.
    return not ctrl.enabled and not manual
  end

  -- Never leave an on_done caller hanging when the request is coalesced away,
  -- superseded by a newer seq, or torn down by hide()/disable().
  local function report_superseded()
    if type(opts.on_done) == 'function' then
      opts.on_done(false, { kind = 'superseded', message = 'request superseded' })
    end
  end

  if ctrl.state == 'Hidden' then
    ctrl.state = 'Pending'
  end

  local default_cell_px = ctrl.config.default_cell_px or { 10, 20 }
  measure.ensure_cell_px({ default_cell_px = default_cell_px }, function(cell_px)
    if outdated() then
      report_superseded()
      return
    end

    local cell_w, cell_h = cell_px[1], cell_px[2]
    local scale = tonumber(ctrl.config.scale) or 1.0
    local cfg_max_cols = (type(ctrl.config.max_size) == 'table' and tonumber(ctrl.config.max_size[1])) or 80
    local cfg_max_rows = (type(ctrl.config.max_size) == 'table' and tonumber(ctrl.config.max_size[2])) or 24
    -- Supersampling: rasterize at `oversample` times the real cell size and let the
    -- terminal downscale into display cells, so glyph edges get real antialiasing.
    local oversample = M.sanitize_oversample(ctrl.config.oversample)
    local eff_cell_w = math.max(1, math.floor(cell_w * oversample + 0.5))
    local eff_cell_h = math.max(1, math.floor(cell_h * oversample + 0.5))
    local px_per_pt = (scale * eff_cell_h) / 11.0
    local fg = get_normal_fg()
    -- Size the pixel budget against the space the float can actually occupy, so a
    -- cramped split shrinks the image instead of clipping (re-compressing) it.
    -- The formula range matters for the formula-anchored positions: the budget
    -- then follows the space outside the formula block, so an oversized formula
    -- is scaled down instead of being clipped into the block it previews.
    local wopts = window_opts(opts)
    wopts.position = ctrl.config.position
    wopts.anchor_range = wopts.range
    local avail_cols, avail_rows = window.available_cells(wopts)
    local max_cols = math.max(1, math.min(cfg_max_cols, avail_cols))
    local max_rows = math.max(1, math.min(cfg_max_rows, avail_rows))
    local max_px = { math.floor(max_cols * eff_cell_w), math.floor(max_rows * eff_cell_h) }

    local cache_key = cache.make_key({
      lang = payload.lang,
      display = payload.display,
      source = payload.source,
      preamble = payload.preamble,
      root = payload.root,
      fg = fg,
      px_per_pt = px_per_pt,
      -- Effective (supersampled) cell size: distinct from the real cell size, so
      -- changing `oversample` invalidates cached frames.
      cell_px = { eff_cell_w, eff_cell_h },
      max_px = max_px,
    })

    local cached = cache.get(cache_key)
    if cached then
      local info, apply_err = apply_rendered_png(
        cached.png_bytes,
        cached.width_px,
        cached.height_px,
        eff_cell_w,
        eff_cell_h,
        payload.key,
        opts
      )
      if type(opts.on_done) == 'function' then
        opts.on_done(info ~= nil, info or apply_err)
      end
      return
    end

    local req = {
      lang = payload.lang,
      display = payload.display,
      source = payload.source,
      preamble = payload.preamble,
      root = payload.root,
      style = {
        fg = fg,
        px_per_pt = px_per_pt,
        cell_px = { eff_cell_w, eff_cell_h },
        max_px = max_px,
      },
    }

    local invoker = ctrl.render_fn or rpc.render
    invoker(req, function(err, resp)
      if outdated() then
        report_superseded()
        return
      end

      if err then
        if type(opts.on_done) == 'function' then
          opts.on_done(false, err)
        end
        if err.kind == 'superseded' then
          return
        end
        handle_failure(err, opts)
        return
      end

      if type(resp) ~= 'table' or not resp.ok or type(resp.png) ~= 'string' then
        if type(opts.on_done) == 'function' then
          opts.on_done(false, { kind = 'protocol', message = 'invalid render response' })
        end
        handle_failure({ kind = 'protocol', message = 'invalid render response' }, opts)
        return
      end

      local ok_dec, png_bytes = pcall(vim.base64.decode, resp.png)
      if not ok_dec or type(png_bytes) ~= 'string' then
        if type(opts.on_done) == 'function' then
          opts.on_done(false, { kind = 'protocol', message = 'failed to decode base64 PNG' })
        end
        handle_failure({ kind = 'protocol', message = 'failed to decode base64 PNG' }, opts)
        return
      end

      local w, h_or_err = measure.parse_png_ihdr(png_bytes)
      if not w then
        if type(opts.on_done) == 'function' then
          opts.on_done(false, { kind = 'protocol', message = 'invalid PNG IHDR: ' .. tostring(h_or_err) })
        end
        handle_failure({ kind = 'protocol', message = 'invalid PNG IHDR: ' .. tostring(h_or_err) }, opts)
        return
      end
      local h = h_or_err

      cache.put(cache_key, {
        png_bytes = png_bytes,
        width_px = w,
        height_px = h,
      })

      local info, apply_err = apply_rendered_png(png_bytes, w, h, eff_cell_w, eff_cell_h, payload.key, opts)
      if type(opts.on_done) == 'function' then
        opts.on_done(info ~= nil, info or apply_err)
      end
    end)
  end)
end

local function reposition_current(win, opts)
  opts = opts or {}
  local range = opts.range
  if range == nil then
    range = ctrl.last_range
  end
  if ctrl.state == 'Shown' or ctrl.state == 'Stale' then
    if img.current_id() ~= nil and window.is_open() and ctrl.last_geom then
      local wopts = window_opts({
        range = range,
        win = win or opts.win,
        cursor_row = opts.cursor_row,
        cursor_col = opts.cursor_col,
      })
      wopts.width = ctrl.last_geom.width
      wopts.height = ctrl.last_geom.height
      wopts.error = (ctrl.state == 'Stale') and ctrl.last_error or nil
      local geom = window.open_or_update(wopts)
      if not geom then
        return false
      end
      img.move({
        row = geom.row,
        col = geom.col,
        width = geom.width,
        height = geom.height,
        zindex = geom.zindex,
      })
      return true
    end
  elseif ctrl.state == 'ErrorText' and window.is_open() and ctrl.last_error then
    window.show_error(
      ctrl.last_error,
      window_opts({
        range = range,
        win = win,
        cursor_row = opts.cursor_row,
        cursor_col = opts.cursor_col,
      })
    )
    return true
  end
  return false
end

--- Immediately hide preview image and window, cancel pending timers, and transition to Hidden.
function M.hide()
  stop_debounce()
  ctrl.debounce_pos = nil
  ctrl.seq = ctrl.seq + 1
  ctrl.state = 'Hidden'
  ctrl.last_render_key = nil
  ctrl.last_geom = nil
  ctrl.last_range = nil
  ctrl.last_display = nil
  ctrl.last_error = nil
  ctrl.active_buf = nil
  ctrl.active_win = nil
  img.hide()
  window.close()
end

--- Evaluate formula at cursor and drive state transitions.
---@param opts table|nil { win?, bufnr?, row?, col?, cursor_row?, cursor_col?, scroll_only? }
function M.update(opts)
  opts = opts or {}
  if not ctrl.enabled then
    return
  end

  if is_pum_visible() then
    M.hide()
    return
  end

  if not is_mode_enabled(current_mode()) then
    M.hide()
    return
  end

  local win = opts.win or vim.api.nvim_get_current_win()
  local bufnr = opts.bufnr
  if not bufnr or bufnr == 0 then
    bufnr = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_buf(win) or vim.api.nvim_get_current_buf()
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    M.hide()
    return
  end

  local ft = vim.bo[bufnr].filetype
  if not is_filetype_enabled(ft) then
    M.hide()
    return
  end

  local extract_opts = {
    win = win,
    bufnr = bufnr,
    row = opts.row,
    col = opts.col,
    filetype = ft,
  }
  if ft == 'tex' or ft == 'plaintex' or ft == 'latex' then
    local defs = macro.collect(bufnr, ctrl.config)
    extract_opts.env_macros = macro.extract_env_macros(defs)
  end
  local formula = extract.at_cursor(extract_opts)

  if not formula then
    M.hide()
    return
  end

  -- Empty formulas (`$$`, `$$\n$$`, `\[\]`, `\(\)`, `$ $`) would otherwise
  -- render a lone cursor placeholder as a stray `|` float.
  if vim.trim(formula.src or formula.expr or '') == '' then
    M.hide()
    return
  end

  ctrl.active_buf = bufnr
  ctrl.active_win = win
  ctrl.last_range = formula.range
  ctrl.last_display = formula.display == true

  local payload, prep_err = build_pipeline_payload(bufnr, formula, opts)
  if not payload then
    if ctrl.state == 'Hidden' then
      ctrl.state = 'Pending'
    end
    handle_failure(prep_err, {
      win = win,
      range = formula.range,
      cursor_row = opts.cursor_row,
      cursor_col = opts.cursor_col,
      display = formula.display == true,
    })
    return
  end

  -- Pure movement / unchanged formula+cursor: reposition float & img.move() with zero RPC
  if payload.key == ctrl.last_render_key and (ctrl.state == 'Shown' or ctrl.state == 'Stale') then
    if reposition_current(win, opts) then
      return
    end
  elseif opts.scroll_only and reposition_current(win, opts) then
    return
  end

  dispatch_render(payload, {
    win = win,
    range = formula.range,
    cursor_row = opts.cursor_row,
    cursor_col = opts.cursor_col,
  })
end

--- Manually render an expression through the same state machine and seq guard
--- as cursor-driven updates, so stale responses can never overwrite a newer frame.
---@param expr string
---@param opts table|nil { lang?, display?, preamble?, root?, win?, cursor_row?, cursor_col?, on_done? }
function M.render_manual(expr, opts)
  opts = opts or {}
  ensure_lifecycle_autocmds()

  local payload, payload_err = build_manual_payload(expr, opts)
  if not payload then
    if type(opts.on_done) == 'function' then
      opts.on_done(false, payload_err)
    end
    return
  end

  local win = opts.win or vim.api.nvim_get_current_win()
  ctrl.active_win = win
  ctrl.active_buf = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_buf(win) or nil
  -- Manual renders carry no formula range: the float anchors to the cursor row.
  ctrl.last_range = nil
  ctrl.last_display = payload.display == true

  dispatch_render(payload, {
    manual = true,
    win = opts.win,
    range = opts.range,
    cursor_row = opts.cursor_row,
    cursor_col = opts.cursor_col,
    on_done = opts.on_done,
  })
end

--- Schedule a trailing-edge debounced update (used by TextChangedI).
---@param opts table|nil
function M.schedule_debounced_update(opts)
  if not ctrl.enabled then
    return
  end

  -- First entry into a formula renders immediately without waiting for debounce
  if ctrl.state == 'Hidden' then
    stop_debounce()
    M.update(opts)
    return
  end

  stop_debounce()
  local delay = tonumber(ctrl.config.debounce_ms) or 40
  if delay <= 0 then
    M.update(opts)
    return
  end

  local timer = vim.uv.new_timer()
  ctrl.debounce_timer = timer
  timer:start(delay, 0, function()
    pcall(timer.stop, timer)
    pcall(timer.close, timer)
    if ctrl.debounce_timer == timer then
      ctrl.debounce_timer = nil
    end
    ctrl.debounce_pos = nil
    vim.schedule(function()
      if ctrl.enabled then
        M.update(opts)
      end
    end)
  end)
end

--- Handle WinScrolled without redundant RPC if content has not changed.
function M.on_win_scrolled(opts)
  if not ctrl.enabled or ctrl.state == 'Hidden' then
    return
  end
  local win = (opts and opts.win) or vim.api.nvim_get_current_win()
  if win ~= ctrl.active_win then
    M.update(opts)
    return
  end
  M.update(vim.tbl_extend('force', opts or {}, { scroll_only = true }))
end

local function register_autocmds()
  local group = vim.api.nvim_create_augroup(AUGROUP_NAME, { clear = true })

  vim.api.nvim_create_autocmd('CursorMoved', {
    group = group,
    callback = function()
      M.update()
    end,
  })

  vim.api.nvim_create_autocmd('TextChanged', {
    group = group,
    callback = function()
      M.update()
    end,
  })

  vim.api.nvim_create_autocmd('TextChangedI', {
    group = group,
    callback = function(ev)
      if ev and ev.buf then
        ctrl.buf_ticks[ev.buf] = vim.api.nvim_buf_get_changedtick(ev.buf)
        local ok_pos, pos = pcall(vim.api.nvim_win_get_cursor, 0)
        if ok_pos and type(pos) == 'table' then
          ctrl.debounce_pos = { buf = ev.buf, row = pos[1], col = pos[2] }
        else
          ctrl.debounce_pos = nil
        end
      end
      M.schedule_debounced_update()
    end,
  })

  vim.api.nvim_create_autocmd('CursorMovedI', {
    group = group,
    callback = function(ev)
      if ctrl.state == 'Hidden' then
        M.update()
        return
      end
      local bufnr = (ev and ev.buf) or vim.api.nvim_get_current_buf()
      local tick = vim.api.nvim_buf_get_changedtick(bufnr)
      local ok_pos, pos = pcall(vim.api.nvim_win_get_cursor, 0)
      local row = ok_pos and type(pos) == 'table' and pos[1] or nil
      local col = ok_pos and type(pos) == 'table' and pos[2] or nil
      local same_pos = ctrl.debounce_pos ~= nil
        and ctrl.debounce_pos.buf == bufnr
        and ctrl.debounce_pos.row == row
        and ctrl.debounce_pos.col == col
      -- Only the cursor drift that came with the edit itself (same changedtick
      -- AND unchanged position) is already covered by the pending debounce.
      -- Arrow-key moves in insert mode keep the changedtick but move the
      -- cursor, so they must update immediately instead of being swallowed.
      if ctrl.debounce_timer ~= nil and ctrl.buf_ticks[bufnr] == tick and same_pos then
        return
      end
      M.update()
    end,
  })

  vim.api.nvim_create_autocmd({ 'InsertEnter', 'InsertLeave' }, {
    group = group,
    callback = function()
      M.update()
    end,
  })

  vim.api.nvim_create_autocmd({ 'BufLeave', 'WinLeave' }, {
    group = group,
    callback = function()
      M.hide()
    end,
  })

  vim.api.nvim_create_autocmd('WinScrolled', {
    group = group,
    callback = function()
      M.on_win_scrolled()
    end,
  })

  vim.api.nvim_create_autocmd('CompleteChanged', {
    group = group,
    callback = function()
      if is_pum_visible() then
        M.hide()
      else
        M.update()
      end
    end,
  })

  vim.api.nvim_create_autocmd('VimResized', {
    group = group,
    callback = function()
      local prev_cell = measure.get_cell_px(ctrl.config.default_cell_px)
      measure.refresh({ default_cell_px = ctrl.config.default_cell_px }, function(new_cell)
        if not ctrl.enabled or ctrl.state == 'Hidden' then
          return
        end
        if new_cell and (new_cell[1] ~= prev_cell[1] or new_cell[2] ~= prev_cell[2]) then
          ctrl.last_render_key = nil
          M.update()
        else
          reposition_current(ctrl.active_win)
        end
      end)
    end,
  })

  vim.api.nvim_create_autocmd('ColorScheme', {
    group = group,
    callback = function()
      cache.clear()
      ctrl.last_render_key = nil
      -- Stale colors: redraw immediately when a frame is already on screen.
      if ctrl.state ~= 'Hidden' then
        M.update()
      end
    end,
  })

  vim.api.nvim_create_autocmd('ModeChanged', {
    group = group,
    callback = function()
      M.update()
    end,
  })

  vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    callback = function(ev)
      local closed_win = tonumber(ev and ev.match)
      if not closed_win then
        return
      end
      if ctrl.active_win == closed_win then
        M.hide()
      elseif window.winid() == closed_win then
        img.hide()
        window.close()
        ctrl.state = 'Hidden'
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufWipeout', {
    group = group,
    callback = function(ev)
      local b = ev and ev.buf
      if b then
        macro.clear_buffer(b)
        texlab.clear_buffer(b)
        ctrl.buf_ticks[b] = nil
        if ctrl.active_buf == b then
          M.hide()
        end
      end
    end,
  })
end

--- Update controller configuration.
---@param cfg table
function M.configure(cfg)
  ctrl.config = cfg or {}
  cache.configure({ cache_size = ctrl.config.cache_size })
  ensure_lifecycle_autocmds()
end

--- Enable automatic cursor-driven preview and register the `mathpeek` augroup.
function M.enable()
  if ctrl.enabled then
    return
  end
  ensure_lifecycle_autocmds()
  ctrl.enabled = true
  register_autocmds()
  M.update()
end

--- Disable automatic preview, hide any active float/image, and delete the `mathpeek` augroup.
function M.disable()
  ctrl.enabled = false
  M.hide()
  pcall(vim.api.nvim_del_augroup_by_name, AUGROUP_NAME)
end

--- Toggle automatic preview enabled state.
---@return boolean enabled
function M.toggle()
  if ctrl.enabled then
    M.disable()
  else
    M.enable()
  end
  return ctrl.enabled
end

--- Return whether the controller is currently enabled.
---@return boolean
function M.is_enabled()
  return ctrl.enabled
end

--- Return current state machine snapshot for diagnostics and unit tests.
---@return string state, table info
function M.get_state()
  return ctrl.state,
    {
      enabled = ctrl.enabled,
      seq = ctrl.seq,
      active_buf = ctrl.active_buf,
      active_win = ctrl.active_win,
      last_render_key = ctrl.last_render_key,
      last_error = ctrl.last_error,
      has_debounce = ctrl.debounce_timer ~= nil,
    }
end

--- Reset internal state and optionally inject test doubles.
function M._reset(test_opts)
  test_opts = test_opts or {}
  M.disable()
  ctrl.last_display = nil
  ctrl.buf_ticks = {}
  ctrl.debounce_pos = nil
  ctrl.seq = 0
  ctrl.pumvisible_fn = test_opts.pumvisible_fn
  ctrl.mode_fn = test_opts.mode_fn
  ctrl.render_fn = test_opts.render_fn
  if test_opts.config then
    ctrl.config = test_opts.config
  end
  cache._reset(ctrl.config.cache_size)
  texlab._reset({ get_clients_fn = test_opts.get_clients_fn })
end

return M
