-- Typst preamble collector (top-level #let / #import before cursor) and project root detection.
local M = {}

local function exists(path, stat_fn)
  if stat_fn then
    return stat_fn(path) == true
  end
  return vim.uv.fs_stat(path) ~= nil
end

--- Determine the Typst project root for `bufnr`:
--- walks upward from buffer directory looking for `typst.toml` or `.git`,
--- falling back to the buffer directory (or cwd if buffer is unnamed).
---@param bufnr number|nil
---@param opts table|nil { path?: string, stat_fn?: fun(path: string): boolean }
---@return string root
function M.find_root(bufnr, opts)
  opts = opts or {}
  local buf_path = opts.path
  if not buf_path and bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    buf_path = vim.api.nvim_buf_get_name(bufnr)
  end

  local start_dir
  if type(buf_path) == 'string' and buf_path ~= '' then
    start_dir = vim.fs.dirname(vim.fs.normalize(buf_path))
  else
    start_dir = vim.uv.cwd() or '.'
  end

  local cur = start_dir
  while cur and cur ~= '' do
    if exists(cur .. '/typst.toml', opts.stat_fn) or exists(cur .. '/.git', opts.stat_fn) then
      return cur
    end
    local parent = vim.fs.dirname(cur)
    if not parent or parent == cur then
      break
    end
    cur = parent
  end

  return start_dir
end

--- Collect top-level `#let` and `#import` statements strictly preceding (before_row, before_col)
--- in `lines`, preserving original order and balancing (), [], {} across multi-line bodies.
---@param lines string[]
---@param before_row number 0-indexed row of formula start
---@param before_col number|nil 0-indexed col of formula start
---@return string preamble
function M.collect_preamble_from_lines(lines, before_row, before_col)
  if type(lines) ~= 'table' or #lines == 0 then
    return ''
  end

  local max_row = math.min(#lines - 1, math.max(0, tonumber(before_row) or (#lines - 1)))
  local stop_col = tonumber(before_col)

  -- Slice text strictly before (before_row, before_col)
  local pre_lines = {}
  for r = 0, max_row do
    local line = lines[r + 1] or ''
    if r == max_row and stop_col ~= nil then
      pre_lines[#pre_lines + 1] = line:sub(1, math.max(0, stop_col))
    elseif r < max_row or stop_col == nil then
      pre_lines[#pre_lines + 1] = line
    end
  end
  local text = table.concat(pre_lines, '\n')
  if text == '' then
    return ''
  end

  local statements = {}
  local n = #text
  local i = 1
  local depth = 0 -- combined (), [], {} depth
  local in_math = false
  local in_string = false
  local comment_depth = 0
  local cur_stmt = nil -- { start_idx, paren_d, bracket_d, brace_d, seen_eq_or_colon, ended_line }

  local function is_escaped_at(pos)
    local bs = 0
    local k = pos - 1
    while k >= 1 and text:sub(k, k) == '\\' do
      bs = bs + 1
      k = k - 1
    end
    return (bs % 2) == 1
  end

  while i <= n do
    local ch = text:sub(i, i)
    local two = text:sub(i, i + 1)

    if comment_depth > 0 then
      if two == '/*' then
        comment_depth = comment_depth + 1
        i = i + 2
      elseif two == '*/' then
        comment_depth = comment_depth - 1
        i = i + 2
      else
        i = i + 1
      end
    elseif in_string then
      if ch == '\\' then
        i = i + 2
      elseif ch == '"' then
        in_string = false
        i = i + 1
      else
        i = i + 1
      end
    elseif two == '//' then
      local nl = text:find('\n', i, true)
      if cur_stmt and depth == 0 then
        statements[#statements + 1] = vim.trim(text:sub(cur_stmt.start_idx, (nl and nl - 1 or n)))
        cur_stmt = nil
      end
      i = nl and (nl + 1) or (n + 1)
    elseif two == '/*' then
      comment_depth = 1
      i = i + 2
    elseif ch == '"' then
      in_string = true
      i = i + 1
    elseif ch == '`' then
      local j = i
      while j <= n and text:sub(j, j) == '`' do
        j = j + 1
      end
      local pat = string.rep('`', j - i)
      local _, ce = text:find(pat, j, true)
      i = ce and (ce + 1) or (n + 1)
    elseif ch == '$' and not is_escaped_at(i) then
      in_math = not in_math
      i = i + 1
    elseif not in_math then
      if not cur_stmt and depth == 0 and ch == '#' then
        local kw = text:match('^#(let)%f[^%w_]', i) or text:match('^#(import)%f[^%w_]', i)
        if kw then
          cur_stmt = {
            start_idx = i,
            kw = kw,
          }
          i = i + 1 + #kw
        else
          i = i + 1
        end
      elseif ch == '(' or ch == '[' or ch == '{' then
        depth = depth + 1
        i = i + 1
      elseif ch == ')' or ch == ']' or ch == '}' then
        if depth > 0 then
          depth = depth - 1
        end
        i = i + 1
      elseif ch == ';' and depth == 0 then
        if cur_stmt then
          statements[#statements + 1] = vim.trim(text:sub(cur_stmt.start_idx, i - 1))
          cur_stmt = nil
        end
        i = i + 1
      elseif ch == '\n' then
        if cur_stmt and depth == 0 then
          -- Check if previous non-space character was `=` (continuation on next line) or closed statement
          local slice = vim.trim(text:sub(cur_stmt.start_idx, i - 1))
          if slice:sub(-1) == '=' or slice:sub(-1) == ',' or slice:sub(-1) == ':' then
            i = i + 1
          else
            statements[#statements + 1] = slice
            cur_stmt = nil
            i = i + 1
          end
        else
          i = i + 1
        end
      else
        i = i + 1
      end
    else
      i = i + 1
    end
  end

  if cur_stmt and depth == 0 and not in_string and comment_depth == 0 then
    local slice = vim.trim(text:sub(cur_stmt.start_idx, n))
    if slice ~= '' and slice ~= '#let' and slice ~= '#import' then
      statements[#statements + 1] = slice
    end
  end

  return table.concat(statements, '\n')
end

--- Collect preamble `#let` / `#import` statements before `before_row` (0-indexed) in `bufnr`.
---@param bufnr number
---@param before_row number 0-indexed row
---@param before_col number|nil 0-indexed col
---@return string preamble
function M.collect_preamble(bufnr, before_row, before_col)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return ''
  end
  local max_r = math.max(0, tonumber(before_row) or 0)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, max_r + 1, false)
  return M.collect_preamble_from_lines(lines, max_r, before_col)
end

return M
