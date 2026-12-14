-- Floating preview window management, placement, and cursor-line avoidance.
local M = {}

local winid = nil
local bufnr = nil

local function ensure_buf()
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    return bufnr
  end
  bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].buftype = 'nofile'
  vim.bo[bufnr].bufhidden = 'hide'
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].modifiable = true
  return bufnr
end

--- Determine border thickness in cells for top, right, bottom, left edges.
---@param border string|table|boolean|nil
---@return table { top: number, right: number, bottom: number, left: number }
function M.border_offsets(border)
  if border == nil or border == false or border == 'none' then
    return { top = 0, right = 0, bottom = 0, left = 0 }
  end
  if border == 'shadow' then
    return { top = 0, right = 1, bottom = 1, left = 0 }
  end
  if type(border) == 'table' then
    local function edge(idx)
      local item = border[idx]
      if type(item) == 'table' then
        item = item[1]
      end
      return (type(item) == 'string' and item ~= '') and 1 or 0
    end
    return {
      top = edge(2),
      right = edge(4),
      bottom = edge(6),
      left = edge(8),
    }
  end
  -- 'single', 'double', 'rounded', 'solid'
  return { top = 1, right = 1, bottom = 1, left = 1 }
end

local function normalize_border(border)
  if border == nil or border == false then
    return 'none'
  end
  return border
end

local function truncate_footer(msg, max_width)
  local single = tostring(msg or ''):gsub('[\r\n]+', ' '):gsub('%s+', ' ')
  single = vim.trim(single)
  if single == '' then
    single = 'render error'
  end
  local limit = math.max(1, max_width)
  if #single <= limit then
    return single
  end
  if limit <= 3 then
    return single:sub(1, limit)
  end
  return single:sub(1, limit - 1) .. '…'
end

--- Pure geometry calculation for float placement and 1-indexed image coordinates.
--- Guarantees the floating window (including its border) NEVER overlaps cursor_row.
---@param params table { width, height, border, cursor_row, cursor_col, screen_lines, screen_cols, zindex? }
---@return table|nil layout nil when no content row fits without covering the cursor line
function M.compute_layout(params)
  local border = normalize_border(params.border)
  local offsets = M.border_offsets(border)

  local screen_lines = math.max(1, tonumber(params.screen_lines) or 24)
  local screen_cols = math.max(1, tonumber(params.screen_cols) or 80)

  -- cursor_row / cursor_col are 1-indexed screen coordinates; convert to 0-indexed
  local cursor_row_0 = math.max(0, math.min(screen_lines - 1, (tonumber(params.cursor_row) or 1) - 1))
  local cursor_col_0 = math.max(0, math.min(screen_cols - 1, (tonumber(params.cursor_col) or 1) - 1))

  local req_w = math.max(1, math.floor(tonumber(params.width) or 1))
  local req_h = math.max(1, math.floor(tonumber(params.height) or 1))

  local horiz_border = offsets.left + offsets.right
  local vert_border = offsets.top + offsets.bottom

  local space_below = math.max(0, screen_lines - (cursor_row_0 + 1))
  local space_above = math.max(0, cursor_row_0)

  -- Extremely flat splits: a border would consume the last usable row. Degrade
  -- to a borderless float so the preview still fits without covering the cursor.
  if math.max(space_below, space_above) < 1 + vert_border then
    border = 'none'
    offsets = { top = 0, right = 0, bottom = 0, left = 0 }
    horiz_border = 0
    vert_border = 0
  end

  -- Still not a single content row above or below: refuse to open at all.
  if math.max(space_below, space_above) < 1 then
    return nil
  end

  local max_content_w = math.max(1, screen_cols - horiz_border)
  local content_w = math.min(req_w, max_content_w)
  local outer_w = content_w + horiz_border

  local win_row
  local placement
  local content_h = req_h
  local outer_h = content_h + vert_border

  if space_below >= outer_h then
    win_row = cursor_row_0 + 1
    placement = 'below'
  elseif space_above >= outer_h then
    win_row = cursor_row_0 - outer_h
    placement = 'above'
  elseif space_below >= space_above then
    placement = 'below'
    win_row = cursor_row_0 + 1
    content_h = math.max(1, space_below - vert_border)
    outer_h = content_h + vert_border
  else
    placement = 'above'
    content_h = math.max(1, space_above - vert_border)
    outer_h = content_h + vert_border
    win_row = math.max(0, cursor_row_0 - outer_h)
  end

  local win_col = cursor_col_0
  if win_col + outer_w > screen_cols then
    win_col = math.max(0, screen_cols - outer_w)
  end

  local zindex = tonumber(params.zindex) or 50

  return {
    win_row = win_row,
    win_col = win_col,
    width = content_w,
    height = content_h,
    outer_width = outer_w,
    outer_height = outer_h,
    border = border,
    offsets = offsets,
    placement = placement,
    zindex = zindex,
    -- 1-indexed absolute screen coordinates of the float's inner content area
    img = {
      row = win_row + offsets.top + 1,
      col = win_col + offsets.left + 1,
      width = content_w,
      height = content_h,
      zindex = zindex,
    },
  }
end

local function get_cursor_screenpos(target_win)
  local win = (target_win and vim.api.nvim_win_is_valid(target_win)) and target_win or vim.api.nvim_get_current_win()
  local pos = vim.api.nvim_win_get_cursor(win)
  local sp = vim.fn.screenpos(win, pos[1], pos[2] + 1)
  local row = (type(sp) == 'table' and sp.row and sp.row > 0) and sp.row or 1
  local col = (type(sp) == 'table' and sp.col and sp.col > 0) and sp.col or 1
  return row, col
end

local function apply_win_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

--- Open or update the placeholder floating window for an image or error message.
---@param opts table { width, height, border?, error?, win?, zindex? }
---@return table|nil geom { winid, row, col, width, height, zindex, layout }
function M.open_or_update(opts)
  opts = opts or {}
  local cursor_row = opts.cursor_row
  local cursor_col = opts.cursor_col
  if not cursor_row or not cursor_col then
    cursor_row, cursor_col = get_cursor_screenpos(opts.win)
  end

  local usable_lines = math.max(1, (vim.o.lines or 24) - (vim.o.cmdheight or 1))
  local screen_cols = math.max(1, vim.o.columns or 80)

  local layout = M.compute_layout({
    width = opts.width,
    height = opts.height,
    border = opts.border,
    cursor_row = cursor_row,
    cursor_col = cursor_col,
    screen_lines = opts.screen_lines or usable_lines,
    screen_cols = opts.screen_cols or screen_cols,
    zindex = opts.zindex,
  })

  -- No row fits above or below the cursor: leave any existing float untouched.
  if not layout then
    return nil
  end

  local buf = ensure_buf()
  if type(opts.lines) == 'table' then
    apply_win_lines(buf, opts.lines)
  else
    local blanks = {}
    for i = 1, layout.height do
      blanks[i] = ''
    end
    apply_win_lines(buf, blanks)
  end

  local win_cfg = {
    relative = 'editor',
    row = layout.win_row,
    col = layout.win_col,
    width = layout.width,
    height = layout.height,
    border = layout.border,
    zindex = layout.zindex,
  }

  local has_bottom_border = layout.offsets.bottom > 0
  if opts.error and opts.error ~= '' then
    if has_bottom_border then
      win_cfg.footer = { { truncate_footer(opts.error, layout.width), 'DiagnosticWarn' } }
      win_cfg.footer_pos = 'left'
    end
  elseif winid and vim.api.nvim_win_is_valid(winid) then
    if has_bottom_border then
      win_cfg.footer = ''
    end
  end

  if winid and vim.api.nvim_win_is_valid(winid) then
    vim.api.nvim_win_set_config(winid, win_cfg)
  else
    win_cfg.style = 'minimal'
    win_cfg.focusable = false
    winid = vim.api.nvim_open_win(buf, false, win_cfg)
  end

  if opts.error and opts.error ~= '' then
    vim.wo[winid].winhighlight = 'FloatBorder:DiagnosticWarn'
  else
    vim.wo[winid].winhighlight = ''
  end

  return {
    winid = winid,
    row = layout.img.row,
    col = layout.img.col,
    width = layout.img.width,
    height = layout.img.height,
    zindex = layout.img.zindex,
    layout = layout,
  }
end

--- Update an already-open window to show DiagnosticWarn border + footer error
--- without altering the underlying image dimensions or position.
---@param message string
---@param opts table|nil
---@return boolean updated
function M.set_error_status(message, opts)
  if not (winid and vim.api.nvim_win_is_valid(winid)) then
    return false
  end
  opts = opts or {}
  local cfg = vim.api.nvim_win_get_config(winid)
  local border = opts.border ~= nil and normalize_border(opts.border) or cfg.border
  local offsets = M.border_offsets(border)
  local width = cfg.width or 20

  local update_cfg = {
    border = border,
  }
  if offsets.bottom > 0 then
    update_cfg.footer = { { truncate_footer(message, width), 'DiagnosticWarn' } }
    update_cfg.footer_pos = 'left'
  end

  local ok = pcall(vim.api.nvim_win_set_config, winid, update_cfg)
  if ok then
    vim.wo[winid].winhighlight = 'FloatBorder:DiagnosticWarn'
  end
  return ok
end

--- Show a plain-text error float (used when the first frame fails).
---@param message string
---@param opts table|nil { border?, win?, max_width?, zindex? }
---@return table|nil geom nil when the screen has no free row next to the cursor
function M.show_error(message, opts)
  opts = opts or {}
  local raw = tostring(message or 'render error')
  local max_w = tonumber(opts.max_width) or 60
  local lines = {}
  for line in (raw .. '\n'):gmatch('(.-)\n') do
    if #line <= max_w then
      table.insert(lines, line)
    else
      local idx = 1
      while idx <= #line do
        table.insert(lines, line:sub(idx, idx + max_w - 1))
        idx = idx + max_w
      end
    end
  end
  if #lines == 0 then
    lines = { 'render error' }
  end

  local width = 1
  for _, l in ipairs(lines) do
    width = math.max(width, #l)
  end
  width = math.min(max_w, math.max(12, width))
  local height = math.min(10, #lines)

  local border = opts.border
  if border == nil or border == false or border == 'none' then
    border = 'rounded'
  end

  return M.open_or_update({
    width = width,
    height = height,
    border = border,
    error = 'mathpeek error',
    lines = lines,
    win = opts.win,
    zindex = opts.zindex,
    cursor_row = opts.cursor_row,
    cursor_col = opts.cursor_col,
    screen_lines = opts.screen_lines,
    screen_cols = opts.screen_cols,
  })
end

--- Return whether the preview floating window is currently open.
---@return boolean
function M.is_open()
  return winid ~= nil and vim.api.nvim_win_is_valid(winid)
end

--- Return the active window id or nil.
---@return number|nil
function M.winid()
  if M.is_open() then
    return winid
  end
  return nil
end

--- Close the floating window if open.
function M.close()
  if winid and vim.api.nvim_win_is_valid(winid) then
    pcall(vim.api.nvim_win_close, winid, true)
  end
  winid = nil
end

return M
