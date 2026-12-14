-- Formula extraction at cursor: Treesitter-first with bounded local scanner fallback.
local M = {}

local scanner = require('mathpeek.scanner')
local macro = require('mathpeek.macro')

-- Centralized Treesitter node type table per injected/root language.
M.TS_NODE_TYPES = {
  markdown_inline = {
    latex_block = { lang = 'latex' },
  },
  latex = {
    inline_formula = { lang = 'latex', display = false },
    displayed_equation = { lang = 'latex', display = true },
    math_environment = { lang = 'latex', display = true },
  },
  typst = {
    math = { lang = 'typst' },
  },
}

M.FILETYPE_TO_LANG = {
  markdown = 'latex',
  rmd = 'latex',
  quarto = 'latex',
  tex = 'latex',
  plaintex = 'latex',
  latex = 'latex',
  typst = 'typst',
}

local SKIP_NODE_TYPES = {
  markdown_inline = { code_span = true },
  latex = { comment = true, line_comment = true, verbatim_environment = true, comment_environment = true },
  typst = { comment = true, raw_span = true, raw_blck = true, string = true },
}

local function cmp_pos(ar, ac, br, bc)
  if ar < br then
    return -1
  elseif ar > br then
    return 1
  elseif ac < bc then
    return -1
  elseif ac > bc then
    return 1
  end
  return 0
end

local function has_ancestor_type(node, type_map)
  local cur = node
  while cur do
    if type_map[cur:type()] then
      return cur
    end
    cur = cur:parent()
  end
  return nil
end

local function node_contains_error(node)
  if not node then
    return false
  end
  local t = node:type()
  if t == 'ERROR' or t == 'MISSING' then
    return true
  end
  if type(node.has_error) == 'function' and node:has_error() then
    return true
  end
  return false
end

-- True when `text` carries the matching closing delimiter for its opening
-- LaTeX math delimiter. Error-recovering Treesitter nodes can swallow
-- following document text (e.g. an unclosed `$$` swallowing `\end{document}`),
-- so extraction must verify the closer before trusting the node range.
local function has_closing_delimiter(text, custom_env)
  if custom_env == true then
    return true
  end
  if type(text) ~= 'string' or text == '' then
    return false
  end
  if text:sub(1, 2) == '$$' then
    return #text >= 4 and text:sub(-2) == '$$'
  elseif text:sub(1, 2) == '\\[' then
    return #text >= 4 and text:sub(-2) == '\\]'
  elseif text:sub(1, 2) == '\\(' then
    return #text >= 4 and text:sub(-2) == '\\)'
  elseif text:sub(1, 1) == '$' then
    return #text >= 2 and text:sub(-1) == '$'
  end
  local env = text:match('^\\begin%{([%w%*]+)%}')
  if env then
    local close = '\\end{' .. env .. '}'
    return #text >= #close and text:sub(-#close) == close
  end
  return false
end

local function extract_markdown_fence(bufnr, fence_node, row, col)
  local info_lang = nil
  local content_node = nil
  for child in fence_node:iter_children() do
    local ct = child:type()
    if ct == 'info_string' then
      local txt = vim.trim(vim.treesitter.get_node_text(child, bufnr) or '')
      info_lang = txt:match('^(%S+)') or ''
    elseif ct == 'code_fence_content' then
      content_node = child
    end
  end
  if info_lang ~= 'math' or not content_node then
    return nil, true -- handled as non-math code block -> skip!
  end

  local sr, sc, er, ec = content_node:range()
  -- code_fence_content often ends at (closing_fence_row, 0); trim trailing newline position
  local lines = vim.api.nvim_buf_get_lines(bufnr, sr, er + 1, false)
  local inner_er = er
  local inner_ec = ec
  if ec == 0 and er > sr then
    inner_er = er - 1
    local prev_line = vim.api.nvim_buf_get_lines(bufnr, inner_er, inner_er + 1, false)[1] or ''
    inner_ec = #prev_line
    lines = vim.api.nvim_buf_get_lines(bufnr, sr, inner_er + 1, false)
  end

  if cmp_pos(row, col, sr, sc) < 0 or cmp_pos(row, col, inner_er, inner_ec) > 0 then
    return nil, true
  end

  local src = scanner.slice_lines(lines, 0, sc, inner_er - sr, inner_ec)
  local cursor = scanner.offset_in_lines(lines, 0, sc, row - sr, col)
  cursor = math.max(0, math.min(#src, cursor))
  local fsr, fsc, fer, fec = fence_node:range()
  return {
    lang = 'latex',
    src = src,
    cursor = cursor,
    range = { fsr, fsc, fer, fec },
    display = true,
  },
    true
end

local function strip_latex_delimiters(text, raw_cursor, hint_display)
  local src = text
  local cursor = raw_cursor
  local display = hint_display == true

  if text:sub(1, 2) == '$$' and text:sub(-2) == '$$' and #text >= 4 then
    src = text:sub(3, -3)
    cursor = math.max(0, math.min(#src, raw_cursor - 2))
    display = true
  elseif text:sub(1, 1) == '$' and text:sub(-1) == '$' and #text >= 2 then
    src = text:sub(2, -2)
    cursor = math.max(0, math.min(#src, raw_cursor - 1))
    display = false
  elseif text:sub(1, 2) == '\\[' and text:sub(-2) == '\\]' and #text >= 4 then
    src = text:sub(3, -3)
    cursor = math.max(0, math.min(#src, raw_cursor - 2))
    display = true
  elseif text:sub(1, 2) == '\\(' and text:sub(-2) == '\\)' and #text >= 4 then
    src = text:sub(3, -3)
    cursor = math.max(0, math.min(#src, raw_cursor - 2))
    display = false
  else
    local normalized, adj, changed = scanner.normalize_latex_env(text, raw_cursor)
    if changed then
      src = normalized
      cursor = adj
      display = true
    end
  end

  return src, cursor, display
end

local function extract_from_ts(bufnr, ft, row, col)
  local ok_parser, parser = pcall(vim.treesitter.get_parser, bufnr)
  if not ok_parser or not parser then
    return nil, false -- fallback to scanner
  end

  local ok_parse = pcall(parser.parse, parser, true)
  if not ok_parse then
    return nil, false
  end

  local ok_lt, ltree = pcall(parser.language_for_range, parser, { row, col, row, col })
  if not ok_lt or not ltree then
    return nil, false
  end

  local ts_lang = ltree:lang()
  local ok_node, node = pcall(ltree.named_node_for_range, ltree, { row, col, row, col }, { ignore_injections = true })
  if not ok_node then
    return nil, false
  end

  -- Check skip zones first (code spans, non-math fenced code blocks, comments)
  if ts_lang == 'markdown' and node then
    local fence = has_ancestor_type(node, { fenced_code_block = true })
    if fence then
      if node_contains_error(fence) then
        return nil, false
      end
      local formula, handled = extract_markdown_fence(bufnr, fence, row, col)
      return formula, handled
    end
  end

  local skip_map = SKIP_NODE_TYPES[ts_lang]
  if skip_map and node and has_ancestor_type(node, skip_map) then
    return nil, true -- explicitly non-math, do not fallback
  end

  local target_map = M.TS_NODE_TYPES[ts_lang]
  if not target_map or not node then
    return nil, false
  end

  local math_node = has_ancestor_type(node, target_map)
  if not math_node then
    return nil, false
  end

  local spec = target_map[math_node:type()]
  local sr, sc, er, ec = math_node:range()
  local lines = vim.api.nvim_buf_get_lines(bufnr, sr, er + 1, false)
  local raw_text = scanner.slice_lines(lines, 0, sc, er - sr, ec)

  if node_contains_error(math_node) then
    if spec.lang == 'latex' and not has_closing_delimiter(raw_text) then
      -- Unclosed math node: extract nothing and do NOT fall back to the
      -- scanner, which would otherwise take the swallowed trailing text.
      return nil, true
    end
    return nil, false
  end

  if cmp_pos(row, col, sr, sc) < 0 or cmp_pos(row, col, er, ec) >= 0 then
    return nil, false
  end

  local raw_cursor = scanner.offset_in_lines(lines, 0, sc, row - sr, col)

  if spec.lang == 'typst' then
    if raw_text:sub(1, 1) ~= '$' or raw_text:sub(-1) ~= '$' or #raw_text < 2 then
      return nil, false
    end
    local src = raw_text:sub(2, -2)
    local cursor = math.max(0, math.min(#src, raw_cursor - 1))
    local display = (src:match('^%s') ~= nil) and (src:match('%s$') ~= nil)
    return {
      lang = 'typst',
      src = src,
      cursor = cursor,
      range = { sr, sc, er, ec },
      display = display,
    },
      true
  end

  -- LaTeX (from markdown_inline or latex parser)
  if not has_closing_delimiter(raw_text) then
    return nil, true
  end
  local src, cursor, display = strip_latex_delimiters(raw_text, raw_cursor, spec.display)
  local _ = ft
  return {
    lang = 'latex',
    src = src,
    cursor = cursor,
    range = { sr, sc, er, ec },
    display = display,
  },
    true
end

local function formula_raw_text(bufnr, formula)
  local range = formula and formula.range
  if type(range) ~= 'table' or #range < 4 then
    return nil
  end
  local sr, sc, er, ec = range[1], range[2], range[3], range[4]
  if sr < 0 or er < sr or er >= vim.api.nvim_buf_line_count(bufnr) then
    return nil
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, sr, er + 1, false)
  return scanner.slice_lines(lines, 0, sc, er - sr, ec)
end

-- The scanner tolerates half-typed math on purpose, but the extraction entry
-- point must not surface unclosed delimiters (which would include trailing
-- document text when Treesitter falls back).
local function scanner_formula_is_closed(bufnr, formula)
  local raw = formula_raw_text(bufnr, formula)
  if not raw or raw == '' then
    return false
  end
  -- Markdown fenced math blocks carry their fence inside the returned range.
  if raw:match('^%s*```') or raw:match('^%s*~~~') then
    return true
  end
  return has_closing_delimiter(raw, formula.custom_env == true)
end

--- Extract the math formula at the cursor in `bufnr` (or current buffer).
---@param opts table|nil { bufnr?, win?, row?, col?, filetype?, use_scanner? }
---@return table|nil Formula { lang, src, cursor, range, display }
function M.at_cursor(opts)
  opts = opts or {}
  local win = opts.win or vim.api.nvim_get_current_win()
  local bufnr = opts.bufnr
  if not bufnr or bufnr == 0 then
    bufnr = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_buf(win) or vim.api.nvim_get_current_buf()
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end

  local ft = opts.filetype or vim.bo[bufnr].filetype
  if not M.FILETYPE_TO_LANG[ft] then
    return nil
  end

  local row, col = opts.row, opts.col
  if row == nil or col == nil then
    if not (win and vim.api.nvim_win_is_valid(win)) then
      return nil
    end
    local pos = vim.api.nvim_win_get_cursor(win)
    row = pos[1] - 1
    col = pos[2]
  end

  if not opts.use_scanner then
    local formula, handled = extract_from_ts(bufnr, ft, row, col)
    if handled then
      return formula
    end
  end

  local env_macros = opts.env_macros
  if env_macros == nil and (ft == 'tex' or ft == 'plaintex' or ft == 'latex') then
    env_macros = macro.extract_env_macros(macro.collect(bufnr))
  end
  local scanned = scanner.scan_buffer(bufnr, row, col, {
    filetype = ft,
    window_lines = opts.window_lines,
    env_macros = env_macros,
  })
  if scanned and scanned.lang == 'latex' and not scanner_formula_is_closed(bufnr, scanned) then
    return nil
  end
  return scanned
end

return M
