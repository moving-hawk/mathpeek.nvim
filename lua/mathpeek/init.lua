-- Main plugin entry point: configuration, lifecycle, and preview APIs.
local M = {}

local rpc = require('mathpeek.rpc')
local controller = require('mathpeek.controller')
local cache = require('mathpeek.cache')
local window = require('mathpeek.ui.window')

M.defaults = {
  enabled = true,
  filetypes = { 'markdown', 'tex', 'plaintex', 'latex', 'typst' },
  modes = { 'n', 'i' },
  debounce_ms = 40,
  scale = 1.0,
  oversample = 2.0,
  max_size = { 80, 24 },
  position = 'formula-above',
  align = 'left',
  border = 'rounded',
  cache_size = 64,
  macros = {},
  macro_files = {},
  texlab = 'auto',
  daemon = {
    path = nil,
    timeout_ms = 2000,
  },
  default_cell_px = { 10, 20 },
}

local config = vim.deepcopy(M.defaults)

--- Validate option values that must stay in a usable range.
--- `oversample` must be a positive finite number (invalid values fall back to the
--- 2.0 default); `position` must be one of `require('mathpeek.ui.window').POSITIONS`;
--- `align` must be one of `require('mathpeek.ui.window').ALIGNS`.
---@param cfg table
---@return table cfg
local function sanitize(cfg)
  cfg.oversample = controller.sanitize_oversample(cfg.oversample)
  if not window.is_position(cfg.position) then
    cfg.position = M.defaults.position
  end
  if not window.is_align(cfg.align) then
    cfg.align = M.defaults.align
  end
  return cfg
end

--- Configure mathpeek.nvim with user options merged onto M.defaults.
---@param opts table|nil
---@return table config
function M.setup(opts)
  config = sanitize(vim.tbl_deep_extend('force', vim.deepcopy(M.defaults), opts or {}))
  rpc.configure({ daemon = config.daemon })
  cache.configure({ cache_size = config.cache_size })
  controller.configure(config)
  if config.enabled ~= false then
    controller.enable()
  else
    controller.disable()
  end
  return config
end

--- Enable automatic cursor-driven math preview.
function M.enable()
  controller.configure(config)
  controller.enable()
end

--- Disable automatic cursor-driven math preview and clean up its augroup.
function M.disable()
  controller.disable()
end

--- Toggle automatic cursor-driven math preview.
---@return boolean enabled
function M.toggle()
  controller.configure(config)
  return controller.toggle()
end

--- Return whether automatic preview is currently enabled.
---@return boolean
function M.is_enabled()
  return controller.is_enabled()
end

--- Return active merged configuration.
---@return table
function M.get_config()
  return config
end

--- Manually render a LaTeX or Typst math expression into the floating preview.
--- Delegates to the controller so the 5-state machine, seq guard, and image
--- cleanup stay in one place; forwarding only.
---@param expr string
---@param opts table|nil { lang?, display?, preamble?, root?, win?, on_done? }
function M.render_expr(expr, opts)
  return controller.render_manual(expr, opts)
end

--- Hide the active preview image and floating window.
function M.hide()
  controller.hide()
end

return M
