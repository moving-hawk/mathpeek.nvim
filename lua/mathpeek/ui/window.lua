-- Floating preview window management, placement, and cursor-line avoidance.
local M = {}

local winid = nil
local bufnr = nil

-- Placement modes accepted by the `position` option. 'cursor-below' is the
-- legacy cursor-following behaviour and the implicit fallback for unknown values.
M.POSITIONS = {
  'formula-above',
  'formula-below',
  'top-right',
  'bottom-right',
  'top-left',
  'bottom-left',
  'cursor-above',
  'cursor-below',
}

local POSITION_SET = {}
for _, name in ipairs(M.POSITIONS) do
  POSITION_SET[name] = true
end

-- Horizontal alignment values accepted by the `align` option.
M.ALIGNS = {
  'left',
  'center',
  'right',
}

local ALIGN_SET = {}
for _, name in ipairs(M.ALIGNS) do
  ALIGN_SET[name] = true
end

--- Whether `value` is a supported `position` name.
---@param value any
---@return boolean
function M.is_position(value)
  return type(value) == 'string' and POSITION_SET[value] == true
end

--- Whether `value` is a supported `align` name.
---@param value any
---@return boolean
function M.is_align(value)
  return type(value) == 'string' and ALIGN_SET[value] == true
end

--- Normalize an `align` for layout math; unknown or nil values fall back to
--- 'left' so direct compute_layout() callers keep the historical anchor column.
---@param value any
---@return string
function M.normalize_align(value)
  if M.is_align(value) then
    return value
  end
  return 'left'
end

--- Normalize a `position` for layout math; unknown or nil values fall back to
--- cursor-following 'cursor-below' so direct compute_layout() callers keep the
--- historical placement.
---@param value any
---@return string
function M.normalize_position(value)
  if M.is_position(value) then
    return value
  end
  return 'cursor-below'
end

local function clamp(value, lo, hi)
  if value < lo then
    return lo
  end
  if value > hi then
    return hi
  end
  return value
end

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
  -- nvim_open_win() treats an empty-string border as 'none'; keep the offsets
  -- identical so img coordinates never gain a phantom border shift.
  if border == nil or border == false or border == '' or border == 'none' then
    return { top = 0, right = 0, bottom = 0, left = 0 }
  end
  if border == 'shadow' then
    return { top = 0, right = 1, bottom = 1, left = 0 }
  end
  if type(border) == 'table' then
    local function edge(idx)
      local item = nil
      if #border > 0 then
        -- nvim_open_win() repeats short border tables; mirror that mapping so
        -- 1/2/4/8-element tables (e.g. { ' ' }) get the same offsets.
        item = border[((idx - 1) % #border) + 1]
      end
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

--- Usable editor screen size in cells (command line excluded).
---@return integer lines, integer cols
local function usable_screen()
  local lines = math.max(1, (vim.o.lines or 24) - (vim.o.cmdheight or 1))
  local cols = math.max(1, vim.o.columns or 80)
  return lines, cols
end

local function resolve_win(target_win)
  if target_win and vim.api.nvim_win_is_valid(target_win) then
    return target_win
  end
  return vim.api.nvim_get_current_win()
end

local function get_cursor_screenpos(target_win)
  local win = resolve_win(target_win)
  local pos = vim.api.nvim_win_get_cursor(win)
  local sp = vim.fn.screenpos(win, pos[1], pos[2] + 1)
  local row = (type(sp) == 'table' and sp.row and sp.row > 0) and sp.row or 1
  local col = (type(sp) == 'table' and sp.col and sp.col > 0) and sp.col or 1
  return row, col
end

--- First and last buffer line currently visible in `target_win`.
---@param target_win number|nil
---@return integer|nil w0, integer|nil wlast
local function window_line_bounds(target_win)
  local win = resolve_win(target_win)
  if not vim.api.nvim_win_is_valid(win) then
    return nil, nil
  end
  local ok, res = pcall(vim.api.nvim_win_call, win, function()
    return { vim.fn.line('w0'), vim.fn.line('w$') }
  end)
  if not ok or type(res) ~= 'table' then
    return nil, nil
  end
  return tonumber(res[1]), tonumber(res[2])
end

--- First and last 1-indexed screen row covered by `target_win`.
--- Split windows share the editor screen, so an anchor scrolled out of a split
--- must clamp to that window's own edges instead of the editor's top/bottom.
---@param target_win number|nil
---@param screen_lines integer
---@return integer|nil top, integer|nil bottom
local function window_screen_bounds(target_win, screen_lines)
  local win = resolve_win(target_win)
  if not vim.api.nvim_win_is_valid(win) then
    return nil, nil
  end
  local ok_pos, pos = pcall(vim.api.nvim_win_get_position, win)
  if not ok_pos or type(pos) ~= 'table' then
    return nil, nil
  end
  local top_0 = math.floor(tonumber(pos[1]) or 0)
  local ok_h, height = pcall(vim.api.nvim_win_get_height, win)
  if not ok_h or type(height) ~= 'number' then
    height = 1
  end
  height = math.max(1, math.floor(height))
  -- pos[1] is 0-indexed: the window's first row is pos[1] + 1, its last is
  -- pos[1] + height (statusline excluded).
  return clamp(top_0 + 1, 1, screen_lines), clamp(top_0 + height, 1, screen_lines)
end

--- Buffer displayed in `target_win` (nil when the window is invalid).
---@param target_win number|nil
---@return number|nil bufnr
local function window_buf(target_win)
  local win = resolve_win(target_win)
  if not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  return vim.api.nvim_win_get_buf(win)
end

--- Convert a 1-indexed buffer line into a 1-indexed screen row.
--- Lines scrolled partly out of the window make `screenpos()` return row 0; such
--- lines are clamped to the split window edge they lie beyond instead of being lost.
---@param target_win number|nil
---@param line integer 1-indexed buffer line
---@param screen_lines integer
---@param col integer|nil 1-indexed byte column to resolve (default 1); with 'wrap'
---  a later column reports the last visual row the line occupies
---@return integer|nil
local function line_to_screen_row(target_win, line, screen_lines, col)
  local win = resolve_win(target_win)
  if not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  local want_col = math.max(1, math.floor(tonumber(col) or 1))
  local ok, sp = pcall(vim.fn.screenpos, win, line, want_col)
  local row = (ok and type(sp) == 'table' and tonumber(sp.row)) or 0
  if row and row > 0 then
    return clamp(row, 1, screen_lines)
  end

  -- A long line in a narrow window with 'nowrap' clips the requested column:
  -- fall back to the first column so the row is not lost.
  if want_col > 1 then
    local ok1, sp1 = pcall(vim.fn.screenpos, win, line, 1)
    local row1 = (ok1 and type(sp1) == 'table' and tonumber(sp1.row)) or 0
    if row1 and row1 > 0 then
      return clamp(row1, 1, screen_lines)
    end
  end

  local w0, wlast = window_line_bounds(win)
  local win_top, win_bottom = window_screen_bounds(win, screen_lines)
  if w0 and line < w0 then
    return win_top or 1
  end
  if wlast and line > wlast then
    return win_bottom or screen_lines
  end
  return nil
end

--- Convert a 1-indexed buffer line + 0-based byte column into a 1-indexed screen column.
---@param target_win number|nil
---@param line integer
---@param col integer 1-indexed byte column
---@param screen_cols integer
---@return integer|nil
local function line_to_screen_col(target_win, line, col, screen_cols)
  local win = resolve_win(target_win)
  if not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  local ok, sp = pcall(vim.fn.screenpos, win, line, math.max(1, col))
  local scol = (ok and type(sp) == 'table' and tonumber(sp.col)) or 0
  if scol and scol > 0 then
    return clamp(scol, 1, screen_cols)
  end
  return nil
end

--- Resolve the 1-indexed screen geometry the float is anchored to.
---
--- `range` is the formula's 0-indexed `{ sr, sc, er, ec }` range. The returned
--- band always contains the cursor row, so anchoring "above" or "below" the
--- formula block can never cover the cursor line (Hard Constraint #4).
---@param opts table|nil { win?, range?, cursor_row?, cursor_col?, anchor_top?, anchor_bottom?,
---  anchor_col?, screen_lines?, screen_cols? }
---@return table anchor { top, bottom, col, cursor_row, cursor_col, screen_lines, screen_cols }
function M.resolve_anchor(opts)
  opts = opts or {}
  local screen_lines, screen_cols = usable_screen()
  local opt_lines = tonumber(opts.screen_lines)
  local opt_cols = tonumber(opts.screen_cols)
  if opt_lines then
    screen_lines = math.max(1, math.floor(opt_lines))
  end
  if opt_cols then
    screen_cols = math.max(1, math.floor(opt_cols))
  end

  local cursor_row, cursor_col = opts.cursor_row, opts.cursor_col
  if not cursor_row or not cursor_col then
    cursor_row, cursor_col = get_cursor_screenpos(opts.win)
  end
  cursor_row = clamp(math.floor(tonumber(cursor_row) or 1), 1, screen_lines)
  cursor_col = clamp(math.floor(tonumber(cursor_col) or 1), 1, screen_cols)

  local top, bottom, col
  local range = opts.range
  if type(range) == 'table' and tonumber(range[1]) and tonumber(range[3]) then
    local sr = math.max(0, math.floor(tonumber(range[1])))
    local er = math.max(sr, math.floor(tonumber(range[3])))
    top = line_to_screen_row(opts.win, sr + 1, screen_lines)
    -- Resolve the block's end from its last column: with 'wrap' one buffer line
    -- spans several screen rows and the formula tail lives on the last segment.
    local end_col = 1
    if tonumber(range[4]) then
      local line_len = 0
      local src_buf = window_buf(opts.win)
      if src_buf and vim.api.nvim_buf_is_valid(src_buf) then
        local text = vim.api.nvim_buf_get_lines(src_buf, er, er + 1, false)[1]
        line_len = (type(text) == 'string') and #text or 0
      end
      end_col = clamp(math.floor(tonumber(range[4])) + 1, 1, math.max(1, line_len))
    end
    bottom = line_to_screen_row(opts.win, er + 1, screen_lines, end_col)
    col = line_to_screen_col(opts.win, sr + 1, (tonumber(range[2]) or 0) + 1, screen_cols)
  end

  -- Explicit overrides (used by tests and by callers that already resolved the
  -- anchor themselves) win over the range-derived values.
  if tonumber(opts.anchor_top) then
    top = math.floor(tonumber(opts.anchor_top))
  end
  if tonumber(opts.anchor_bottom) then
    bottom = math.floor(tonumber(opts.anchor_bottom))
  end
  if tonumber(opts.anchor_col) then
    col = math.floor(tonumber(opts.anchor_col))
  end

  if top and bottom and top > bottom then
    top, bottom = bottom, top
  end
  -- The anchor band must always cover the cursor row: the float may never hide it.
  top = math.min(top or cursor_row, cursor_row)
  bottom = math.max(bottom or cursor_row, cursor_row)

  return {
    top = clamp(top, 1, screen_lines),
    bottom = clamp(bottom, 1, screen_lines),
    col = clamp(col or cursor_col, 1, screen_cols),
    cursor_row = cursor_row,
    cursor_col = cursor_col,
    screen_lines = screen_lines,
    screen_cols = screen_cols,
  }
end

--- Shared geometry context for placement and space accounting.
---
--- `screen_lines`/`screen_cols`/`screen_*` below are 1-indexed where noted and
--- 0-indexed (`*_0`) when they describe float rows/columns.
---@param params table { border?, position?, cursor_row?, cursor_col?, anchor_top?,
---  anchor_bottom?, anchor_col?, screen_lines?, screen_cols? }
---@return table|nil ctx nil when not even one content row is available
local function layout_context(params)
  local border = normalize_border(params.border)
  local offsets = M.border_offsets(border)

  local screen_lines = math.max(1, tonumber(params.screen_lines) or 24)
  local screen_cols = math.max(1, tonumber(params.screen_cols) or 80)

  local cursor_row_0 = clamp(math.floor(tonumber(params.cursor_row) or 1) - 1, 0, screen_lines - 1)
  local cursor_col_0 = clamp(math.floor(tonumber(params.cursor_col) or 1) - 1, 0, screen_cols - 1)

  local anchor_top_0 = clamp(math.floor(tonumber(params.anchor_top) or cursor_row_0 + 1) - 1, 0, screen_lines - 1)
  local anchor_bottom_0 = clamp(math.floor(tonumber(params.anchor_bottom) or cursor_row_0 + 1) - 1, 0, screen_lines - 1)
  if anchor_top_0 > anchor_bottom_0 then
    anchor_top_0, anchor_bottom_0 = anchor_bottom_0, anchor_top_0
  end
  anchor_top_0 = math.min(anchor_top_0, cursor_row_0)
  anchor_bottom_0 = math.max(anchor_bottom_0, cursor_row_0)
  local anchor_col_0 = clamp(math.floor(tonumber(params.anchor_col) or cursor_col_0 + 1) - 1, 0, screen_cols - 1)

  local space = {
    above_cursor = cursor_row_0,
    below_cursor = screen_lines - (cursor_row_0 + 1),
    above_anchor = anchor_top_0,
    below_anchor = screen_lines - (anchor_bottom_0 + 1),
  }
  local max_space = math.max(space.above_anchor, space.below_anchor, space.above_cursor, space.below_cursor)

  -- Extremely flat splits: a border would consume the last usable row. Degrade
  -- to a borderless float so the preview still fits without covering the cursor.
  local vert = offsets.top + offsets.bottom
  -- Formula-anchored modes must stay outside the formula block: when the block
  -- leaves only a borderless-thin strip (1..vert rows) beside it, degrade the
  -- border so that strip still renders instead of covering the formula block.
  local formula_mode = params.position == 'formula-above' or params.position == 'formula-below'
  local outside_space = math.max(space.above_anchor, space.below_anchor)
  if max_space < 1 + vert or (formula_mode and outside_space >= 1 and outside_space < 1 + vert) then
    border = 'none'
    offsets = { top = 0, right = 0, bottom = 0, left = 0 }
  end

  -- Still not a single content row anywhere: refuse to open at all.
  if max_space < 1 then
    return nil
  end

  return {
    border = border,
    offsets = offsets,
    screen_lines = screen_lines,
    screen_cols = screen_cols,
    cursor_row_0 = cursor_row_0,
    cursor_col_0 = cursor_col_0,
    anchor_top_0 = anchor_top_0,
    anchor_bottom_0 = anchor_bottom_0,
    anchor_col_0 = anchor_col_0,
    space = space,
    max_space = max_space,
    horiz_border = offsets.left + offsets.right,
    vert_border = offsets.top + offsets.bottom,
  }
end

--- Maximum number of content cells the float may occupy for the given position.
---
--- The render is sized against this so a cramped split produces a smaller image
--- instead of a float that has to clip (and therefore re-compress) it.
---
--- For the formula-anchored positions the budget follows the space left outside
--- the formula block, so an oversized formula is rendered smaller instead of
--- being clipped (squeezed) into the block it previews.
---@param opts table|nil { position?, border?, win?, range?, anchor_range?, anchor_top?,
---  anchor_bottom?, anchor_col?, cursor_row?, cursor_col?, screen_lines?, screen_cols? }
---@return integer cols, integer rows available content columns and rows (>= 1)
function M.available_cells(opts)
  opts = opts or {}
  local anchor = M.resolve_anchor({
    win = opts.win,
    -- `anchor_range` is the explicit name; `range` is accepted for the callers
    -- that forward their whole `open_or_update()` option table.
    range = opts.anchor_range or opts.range,
    cursor_row = opts.cursor_row,
    cursor_col = opts.cursor_col,
    anchor_top = opts.anchor_top,
    anchor_bottom = opts.anchor_bottom,
    anchor_col = opts.anchor_col,
    screen_lines = opts.screen_lines,
    screen_cols = opts.screen_cols,
  })
  local position = M.normalize_position(opts.position)
  local ctx = layout_context({
    border = opts.border,
    position = position,
    cursor_row = anchor.cursor_row,
    cursor_col = anchor.cursor_col,
    anchor_top = anchor.top,
    anchor_bottom = anchor.bottom,
    anchor_col = anchor.col,
    screen_lines = anchor.screen_lines,
    screen_cols = anchor.screen_cols,
  })
  if not ctx then
    return 1, 1
  end
  -- Corner and cursor modes can reach both sides of the cursor row (corner modes
  -- flip vertically), so the reachable space is the best side. Formula-anchored
  -- modes stay outside the formula block, so their budget is the outside space.
  local max_space = ctx.max_space
  if position == 'formula-above' or position == 'formula-below' then
    -- The float is kept outside the block, so the outside space is the budget;
    -- only when the block leaves no usable row beside it does placement fall
    -- back to cursor avoidance and the cursor-side budget apply.
    local outside_space = math.max(ctx.space.above_anchor, ctx.space.below_anchor)
    if outside_space >= 1 + ctx.vert_border then
      max_space = outside_space
    end
  end
  local rows = math.max(1, max_space - ctx.vert_border)
  local cols = math.max(1, ctx.screen_cols - ctx.horiz_border)
  return cols, rows
end

--- Pure geometry calculation for float placement and 1-indexed image coordinates.
---
--- Guarantees the floating window (including its border) NEVER overlaps the
--- cursor row. `placement` reports the side the float ended up on ('above' or
--- 'below'); `mode` reports the requested `position`.
---@param params table { width, height, border?, position?, cursor_row?, cursor_col?, anchor_top?,
---  anchor_bottom?, anchor_col?, screen_lines?, screen_cols?, zindex?, align?,
---  win_col_start?, win_width? }
---@return table|nil layout nil when no content row fits without covering the cursor line
function M.compute_layout(params)
  params = params or {}
  local position = M.normalize_position(params.position)
  local align = M.normalize_align(params.align)
  local ctx = layout_context(params)
  if not ctx then
    return nil
  end

  local offsets = ctx.offsets
  local vert_border = ctx.vert_border
  local screen_lines = ctx.screen_lines
  local screen_cols = ctx.screen_cols
  local cursor_row_0 = ctx.cursor_row_0
  local cursor_col_0 = ctx.cursor_col_0
  local space = ctx.space
  -- 0-indexed screen column and width of the editing window the float anchors
  -- to; alignment is relative to that window, clamped to the editor screen.
  local win_col_start = math.max(0, math.floor(tonumber(params.win_col_start) or 0))
  local win_width = math.max(1, math.floor(tonumber(params.win_width) or screen_cols))

  local req_w = math.max(1, math.floor(tonumber(params.width) or 1))
  local req_h = math.max(1, math.floor(tonumber(params.height) or 1))

  local full_outer_h = req_h + vert_border

  -- Full-size placement with the float's bottom edge just above `bottom_0`.
  local function place_above(budget, bottom_0)
    if budget < full_outer_h then
      return nil
    end
    return { row = bottom_0 - full_outer_h }
  end

  -- Full-size placement with the float's top edge just below `top_0`.
  local function place_below(budget, top_0)
    if budget < full_outer_h then
      return nil
    end
    return { row = top_0 + 1 }
  end

  -- Shrunk placement that still honours the cursor-row exclusion.
  local function clamp_above(budget, bottom_0)
    if budget < 1 + vert_border then
      return nil
    end
    local h = math.min(req_h, budget - vert_border)
    return { row = bottom_0 - (h + vert_border), height = h }
  end

  local function clamp_below(budget, top_0)
    if budget < 1 + vert_border then
      return nil
    end
    local h = math.min(req_h, budget - vert_border)
    return { row = top_0 + 1, height = h }
  end

  -- Last resort for every mode: only avoid the cursor row, preferring `first_side`.
  local function cursor_pick(first_side)
    local second_side = (first_side == 'below') and 'above' or 'below'
    local function full(side)
      if side == 'above' then
        return place_above(space.above_cursor, cursor_row_0)
      end
      return place_below(space.below_cursor, cursor_row_0)
    end
    local function clamped(side)
      if side == 'above' then
        return clamp_above(space.above_cursor, cursor_row_0)
      end
      return clamp_below(space.below_cursor, cursor_row_0)
    end

    local fit = full(first_side)
    if fit then
      return fit, first_side
    end
    fit = full(second_side)
    if fit then
      return fit, second_side
    end
    local first_budget = (first_side == 'above') and space.above_cursor or space.below_cursor
    local second_budget = (second_side == 'above') and space.above_cursor or space.below_cursor
    local roomier = (first_budget >= second_budget) and first_side or second_side
    fit = clamped(roomier)
    if fit then
      return fit, roomier
    end
    fit = clamped(second_side)
    if fit then
      return fit, second_side
    end
    return nil, nil
  end

  local chosen, side, corner_horizontal
  local from_anchor = false

  if position == 'formula-above' or position == 'formula-below' then
    local first = (position == 'formula-above') and 'above' or 'below'
    local second = (first == 'above') and 'below' or 'above'
    -- Place against the formula block's outside space, never inside it: the
    -- float must not hide the very formula it previews.
    local function place(candidate, clipped)
      if candidate == 'above' then
        if clipped then
          return clamp_above(space.above_anchor, ctx.anchor_top_0)
        end
        return place_above(space.above_anchor, ctx.anchor_top_0)
      end
      if clipped then
        return clamp_below(space.below_anchor, ctx.anchor_bottom_0)
      end
      return place_below(space.below_anchor, ctx.anchor_bottom_0)
    end
    local function try(candidates, clipped)
      for _, candidate in ipairs(candidates) do
        local fit = place(candidate, clipped)
        if fit then
          return fit, candidate
        end
      end
      return nil, nil
    end

    -- Full-size placement on the preferred side, then on the opposite side.
    chosen, side = try({ first, second }, false)
    if chosen then
      from_anchor = true
    else
      -- Neither side fits fully: clip into the roomier side *outside* the block
      -- instead of degrading to cursor-only avoidance, which would cover the
      -- formula block itself. The roomier side has at least as much budget as
      -- the other, so a failed clip there means neither side can hold a row.
      local roomier = (space.above_anchor >= space.below_anchor) and 'above' or 'below'
      chosen, side = try({ roomier }, true)
      from_anchor = chosen ~= nil
    end
    -- The block fills the screen vertically: only then is cursor-only avoidance
    -- (or refusing to open at all) acceptable.
    if not chosen then
      chosen, side = cursor_pick(first)
    end
  elseif position == 'cursor-above' or position == 'cursor-below' then
    chosen, side = cursor_pick(position == 'cursor-above' and 'above' or 'below')
  else
    local vertical = position:match('^(%a+)%-')
    local horizontal = position:match('%-(%a+)$')
    local is_top = vertical == 'top'
    corner_horizontal = horizontal

    -- A corner float must also stay on screen, so cap its height first.
    local corner_h = math.min(req_h, math.max(1, screen_lines - vert_border))
    local corner_outer_h = corner_h + vert_border
    local function corner_row(at_top)
      if at_top then
        return 0
      end
      return math.max(0, screen_lines - corner_outer_h)
    end
    local function covers_cursor(row)
      return row <= cursor_row_0 and cursor_row_0 <= row + corner_outer_h - 1
    end

    local primary_row = corner_row(is_top)
    local flip_row = corner_row(not is_top)
    if not covers_cursor(primary_row) then
      chosen, side = { row = primary_row, height = corner_h }, (is_top and 'above' or 'below')
    elseif not covers_cursor(flip_row) then
      -- Auto-flip to the opposite corner: it must never cover the cursor line.
      chosen, side = { row = flip_row, height = corner_h }, (is_top and 'below' or 'above')
    else
      -- Both corners would hide the cursor row: shrink into cursor-only avoidance.
      chosen, side = cursor_pick(is_top and 'below' or 'above')
    end
  end

  if not chosen or not side then
    return nil
  end

  local content_w = math.min(req_w, math.max(1, screen_cols - ctx.horiz_border))
  local outer_w = content_w + ctx.horiz_border
  local content_h = math.max(1, math.min(chosen.height or req_h, screen_lines - vert_border))
  local outer_h = content_h + vert_border

  -- Horizontal anchor: corners pin to an edge and ignore `align`; formula and
  -- cursor modes honour `align` within the editing window, defaulting to the
  -- formula start column (falling back to the cursor when not usable) or cursor.
  local win_col
  if corner_horizontal then
    if corner_horizontal == 'right' then
      win_col = math.max(0, screen_cols - outer_w)
    else
      win_col = 0
    end
  else
    local max_col = math.max(0, screen_cols - outer_w)
    if align == 'center' then
      win_col = win_col_start + math.floor((win_width - outer_w) / 2)
      win_col = clamp(win_col, 0, max_col)
    elseif align == 'right' then
      win_col = win_col_start + win_width - outer_w
      win_col = clamp(win_col, 0, max_col)
    else
      win_col = from_anchor and ctx.anchor_col_0 or cursor_col_0
      if win_col + outer_w > screen_cols then
        win_col = max_col
      end
    end
  end

  local win_row = clamp(chosen.row, 0, math.max(0, screen_lines - outer_h))
  local zindex = tonumber(params.zindex) or 50

  return {
    win_row = win_row,
    win_col = win_col,
    width = content_w,
    height = content_h,
    outer_width = outer_w,
    outer_height = outer_h,
    border = ctx.border,
    offsets = offsets,
    placement = side,
    mode = position,
    from_anchor = from_anchor,
    anchor = {
      top = ctx.anchor_top_0 + 1,
      bottom = ctx.anchor_bottom_0 + 1,
      col = ctx.anchor_col_0 + 1,
    },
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

local function apply_win_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

--- Open or update the placeholder floating window for an image or error message.
---@param opts table { width, height, border?, position?, align?, range?, error?, win?, zindex?,
---  cursor_row?, cursor_col?, anchor_top?, anchor_bottom?, anchor_col?, screen_lines?, screen_cols? }
---@return table|nil geom { winid, row, col, width, height, zindex, layout }
function M.open_or_update(opts)
  opts = opts or {}
  local anchor = M.resolve_anchor({
    win = opts.win,
    range = opts.range,
    cursor_row = opts.cursor_row,
    cursor_col = opts.cursor_col,
    anchor_top = opts.anchor_top,
    anchor_bottom = opts.anchor_bottom,
    anchor_col = opts.anchor_col,
    screen_lines = opts.screen_lines,
    screen_cols = opts.screen_cols,
  })

  local source_win = resolve_win(opts.win)
  local win_col_start = 0
  local win_width = anchor.screen_cols
  if vim.api.nvim_win_is_valid(source_win) then
    local ok_pos, pos = pcall(vim.api.nvim_win_get_position, source_win)
    if ok_pos and type(pos) == 'table' and tonumber(pos[2]) then
      win_col_start = math.max(0, math.floor(tonumber(pos[2])))
    end
    local ok_width, width = pcall(vim.api.nvim_win_get_width, source_win)
    if ok_width and tonumber(width) then
      win_width = math.max(1, math.floor(tonumber(width)))
    end
  end

  local layout = M.compute_layout({
    width = opts.width,
    height = opts.height,
    border = opts.border,
    position = opts.position,
    align = opts.align,
    cursor_row = anchor.cursor_row,
    cursor_col = anchor.cursor_col,
    anchor_top = anchor.top,
    anchor_bottom = anchor.bottom,
    anchor_col = anchor.col,
    screen_lines = anchor.screen_lines,
    screen_cols = anchor.screen_cols,
    win_col_start = win_col_start,
    win_width = win_width,
    zindex = opts.zindex,
  })

  -- No row fits anywhere without covering the cursor: leave any existing float untouched.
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
---@param opts table|nil { border?, position?, align?, range?, win?, max_width?, zindex? }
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
    position = opts.position,
    align = opts.align,
    range = opts.range,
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
