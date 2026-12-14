if vim.g.loaded_mathpeek then
  return
end

if vim.fn.has('nvim-0.13') ~= 1 then
  return
end

vim.g.loaded_mathpeek = true

local function parse_render_args(raw)
  local trimmed = vim.trim(raw or '')
  if trimmed == '' then
    return nil, nil
  end
  local lang, rest = trimmed:match('^(typst)%s+(.+)$')
  if lang then
    return lang, rest
  end
  lang, rest = trimmed:match('^(latex)%s+(.+)$')
  if lang then
    return lang, rest
  end
  return 'latex', trimmed
end

vim.api.nvim_create_user_command('MathpeekRender', function(opts)
  local lang, expr = parse_render_args(opts.args)
  if not expr or expr == '' then
    vim.notify('mathpeek: usage :MathpeekRender [typst|latex] <expr>', vim.log.levels.WARN)
    return
  end
  require('mathpeek').render_expr(expr, { lang = lang })
end, {
  nargs = '*',
  desc = 'Render a LaTeX or Typst math expression in a floating preview',
  complete = function(arg_lead, cmd_line)
    local before = cmd_line:sub(1, #cmd_line - #arg_lead)
    if before:match('^%s*MathpeekRender%s*$') then
      return vim.tbl_filter(function(item)
        return vim.startswith(item, arg_lead)
      end, { 'latex', 'typst' })
    end
    return {}
  end,
})

vim.api.nvim_create_user_command('MathpeekHide', function()
  require('mathpeek').hide()
end, {
  nargs = 0,
  desc = 'Hide the mathpeek preview window and image',
})

vim.api.nvim_create_user_command('MathpeekEnable', function()
  require('mathpeek').enable()
end, {
  nargs = 0,
  desc = 'Enable automatic mathpeek formula preview',
})

vim.api.nvim_create_user_command('MathpeekDisable', function()
  require('mathpeek').disable()
end, {
  nargs = 0,
  desc = 'Disable automatic mathpeek formula preview',
})

vim.api.nvim_create_user_command('MathpeekToggle', function()
  require('mathpeek').toggle()
end, {
  nargs = 0,
  desc = 'Toggle automatic mathpeek formula preview',
})

vim.api.nvim_create_user_command('MathpeekInstall', function(opts)
  local arg = vim.trim(opts.args or '')
  local from_source = (arg == 'source' or arg == '--source')
  require('mathpeek.install').install({ from_source = from_source })
end, {
  nargs = '?',
  desc = 'Install prebuilt mathpeek-daemon or build locally with cargo',
  complete = function(arg_lead)
    return vim.tbl_filter(function(item)
      return vim.startswith(item, arg_lead)
    end, { 'source', '--source' })
  end,
})
