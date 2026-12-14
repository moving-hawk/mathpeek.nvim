-- Isolated adapter for Neovim's experimental vim.ui.img API.
-- No other module in mathpeek.nvim may reference vim.ui.img directly.
local M = {}

local current_id = nil
local unavailable_notified = false

local function notify_unavailable_once(msg)
  if unavailable_notified then
    return
  end
  unavailable_notified = true
  vim.notify(msg or 'mathpeek: vim.ui.img is unavailable in this environment', vim.log.levels.WARN)
end

local function build_img_opts(opts)
  return {
    row = opts.row,
    col = opts.col,
    width = opts.width,
    height = opts.height,
    zindex = opts.zindex,
  }
end

--- Check whether vim.ui.img is available in the current runtime.
---@return boolean
function M.is_available()
  local ui = vim.ui
  if type(ui) ~= 'table' then
    return false
  end
  local img = ui.img
  return type(img) == 'table' and type(img.set) == 'function' and type(img.del) == 'function'
end

--- Display new PNG bytes at the given 1-indexed screen coordinates.
--- Anti-flicker: sets the new image first, then deletes the previous id.
---@param png_bytes string
---@param opts table { row: number, col: number, width: number, height: number, zindex?: number }
---@return any|nil id, string|nil err
function M.show(png_bytes, opts)
  if type(png_bytes) ~= 'string' or png_bytes == '' then
    return nil, 'empty png bytes'
  end
  if type(opts) ~= 'table' then
    return nil, 'invalid img opts'
  end
  if not M.is_available() then
    notify_unavailable_once()
    return nil, 'vim.ui.img unavailable'
  end

  local img_opts = build_img_opts(opts)
  local ok, new_id = pcall(vim.ui.img.set, png_bytes, img_opts)
  if not ok or new_id == nil then
    local err_msg = ok and 'vim.ui.img.set returned nil' or tostring(new_id)
    notify_unavailable_once('mathpeek: vim.ui.img.set failed: ' .. err_msg)
    return nil, err_msg
  end

  local old_id = current_id
  current_id = new_id

  if old_id ~= nil and old_id ~= new_id then
    pcall(vim.ui.img.del, old_id)
  end

  return new_id, nil
end

--- Reposition/resize the currently displayed image without re-transmitting PNG bytes.
---@param opts table { row: number, col: number, width?: number, height?: number, zindex?: number }
---@return boolean ok, string|nil err
function M.move(opts)
  if current_id == nil then
    return false, 'no active image'
  end
  if type(opts) ~= 'table' then
    return false, 'invalid img opts'
  end
  if not M.is_available() then
    return false, 'vim.ui.img unavailable'
  end

  local img_opts = build_img_opts(opts)
  local ok, res = pcall(vim.ui.img.set, current_id, img_opts)
  if not ok then
    return false, tostring(res)
  end
  if res ~= nil then
    current_id = res
  end
  return true, nil
end

--- Delete the currently active image if any.
function M.hide()
  if current_id == nil then
    return
  end
  local old_id = current_id
  current_id = nil
  if M.is_available() then
    pcall(vim.ui.img.del, old_id)
  end
end

--- Return the currently active image id, or nil.
---@return any|nil
function M.current_id()
  return current_id
end

--- Reset internal state (for unit tests).
function M._reset()
  current_id = nil
  unavailable_notified = false
end

return M
