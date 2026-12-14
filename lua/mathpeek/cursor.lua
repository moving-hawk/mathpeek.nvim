-- Lexical safety boundary snapping and cursor placeholder injection.
local M = {}

M.LATEX_PLACEHOLDER = '\\mathpeekcursor '
M.TYPST_PLACEHOLDER = '#mathpeek-cursor;'

local function is_ascii_letter(b)
  return b ~= nil and ((b >= 65 and b <= 90) or (b >= 97 and b <= 122))
end

local function is_alnum_or_underscore(b)
  return is_ascii_letter(b) or (b ~= nil and b >= 48 and b <= 57) or b == 95
end

local function skip_ws(src, pos0)
  local n = #src
  while pos0 < n do
    local b = src:byte(pos0 + 1)
    if b == 32 or b == 9 or b == 10 or b == 13 then
      pos0 = pos0 + 1
    else
      break
    end
  end
  return pos0
end

local function skip_braced_group(src, pos0)
  local n = #src
  if pos0 >= n or src:byte(pos0 + 1) ~= 123 then -- '{'
    return nil
  end
  local depth = 0
  local i = pos0
  while i < n do
    local b = src:byte(i + 1)
    if b == 92 then -- '\'
      i = i + 2
    elseif b == 123 then -- '{'
      depth = depth + 1
      i = i + 1
    elseif b == 125 then -- '}'
      depth = depth - 1
      i = i + 1
      if depth == 0 then
        return i
      end
    else
      i = i + 1
    end
  end
  return nil
end

local function skip_bracket_group(src, pos0)
  local n = #src
  if pos0 >= n or src:byte(pos0 + 1) ~= 91 then -- '['
    return nil
  end
  local brace_depth = 0
  local bracket_depth = 0
  local i = pos0
  while i < n do
    local b = src:byte(i + 1)
    if b == 92 then
      i = i + 2
    elseif b == 123 then
      brace_depth = brace_depth + 1
      i = i + 1
    elseif b == 125 then
      if brace_depth > 0 then
        brace_depth = brace_depth - 1
      end
      i = i + 1
    elseif brace_depth == 0 and b == 91 then
      bracket_depth = bracket_depth + 1
      i = i + 1
    elseif brace_depth == 0 and b == 93 then
      bracket_depth = bracket_depth - 1
      i = i + 1
      if bracket_depth == 0 then
        return i
      end
    else
      i = i + 1
    end
  end
  return nil
end

local function skip_paren_group(src, pos0)
  local n = #src
  if pos0 >= n or src:byte(pos0 + 1) ~= 40 then -- '('
    return nil
  end
  local depth = 0
  local in_str = false
  local i = pos0
  while i < n do
    local b = src:byte(i + 1)
    if in_str then
      if b == 92 then
        i = i + 2
      elseif b == 34 then
        in_str = false
        i = i + 1
      else
        i = i + 1
      end
    elseif b == 34 then
      in_str = true
      i = i + 1
    elseif b == 40 then
      depth = depth + 1
      i = i + 1
    elseif b == 41 then
      depth = depth - 1
      i = i + 1
      if depth == 0 then
        return i
      end
    else
      i = i + 1
    end
  end
  return nil
end

local function read_latex_cs(src, pos0)
  local n = #src
  if pos0 >= n or src:byte(pos0 + 1) ~= 92 then -- '\'
    return nil, pos0
  end
  if pos0 + 1 >= n then
    return '\\', pos0 + 1
  end
  local first = src:byte(pos0 + 2)
  if is_ascii_letter(first) then
    local j = pos0 + 2
    while j < n and is_ascii_letter(src:byte(j + 1)) do
      j = j + 1
    end
    return src:sub(pos0 + 1, j), j
  end
  return src:sub(pos0 + 1, pos0 + 2), pos0 + 2
end

local LATEX_UNBRACED_ARG_CMDS = {
  ['\\frac'] = 2,
  ['\\dfrac'] = 2,
  ['\\tfrac'] = 2,
  ['\\binom'] = 2,
  ['\\dbinom'] = 2,
  ['\\tbinom'] = 2,
  ['\\overset'] = 2,
  ['\\underset'] = 2,
  ['\\stackrel'] = 2,
  ['\\sqrt'] = 1,
  ['\\hat'] = 1,
  ['\\bar'] = 1,
  ['\\tilde'] = 1,
  ['\\vec'] = 1,
  ['\\dot'] = 1,
  ['\\ddot'] = 1,
  ['\\overline'] = 1,
  ['\\underline'] = 1,
  ['\\widehat'] = 1,
  ['\\widetilde'] = 1,
  ['\\mathbf'] = 1,
  ['\\mathrm'] = 1,
  ['\\mathit'] = 1,
  ['\\mathcal'] = 1,
  ['\\mathbb'] = 1,
  ['\\mathsf'] = 1,
  ['\\mathtt'] = 1,
  ['\\boldsymbol'] = 1,
  ['\\text'] = 1,
}

local function skip_latex_single_atom(src, pos0)
  local n = #src
  if pos0 >= n then
    return nil
  end
  local b = src:byte(pos0 + 1)
  if b == 123 then
    return skip_braced_group(src, pos0)
  elseif b == 92 then
    local _, end_pos = read_latex_cs(src, pos0)
    return end_pos
  elseif b == 125 or b == 94 or b == 95 then -- '}' '^' '_'
    return nil
  end
  return pos0 + 1
end

local function build_latex_guards(src)
  local guards = {}
  local n = #src

  local function add(lo, hi, left_safe, right_safe)
    if lo <= hi then
      guards[#guards + 1] = { lo = lo, hi = hi, left = left_safe, right = right_safe }
    end
  end

  local i = 0
  while i < n do
    local b = src:byte(i + 1)
    if b == 92 then -- '\'
      local cs, cs_end = read_latex_cs(src, i)

      if cs == '\\begin' or cs == '\\end' then
        local ws_end = skip_ws(src, cs_end)
        local grp_end = skip_braced_group(src, ws_end)
        if grp_end then
          add(i + 1, grp_end - 1, i, grp_end)
          i = grp_end
        else
          add(i + 1, cs_end - 1, i, cs_end)
          i = cs_end
        end
      elseif cs == '\\left' or cs == '\\right' or cs == '\\middle' then
        local delim_start = skip_ws(src, cs_end)
        local delim_end = nil
        if delim_start < n then
          if src:byte(delim_start + 1) == 92 then
            local _, d_end = read_latex_cs(src, delim_start)
            delim_end = d_end
          else
            delim_end = delim_start + 1
          end
        end
        if delim_end then
          add(i + 1, delim_end - 1, i, delim_end)
          i = delim_end
        else
          add(i + 1, cs_end - 1, i, cs_end)
          i = cs_end
        end
      else
        -- Command followed by optional [..] and braced {..} arguments
        local cur = cs_end
        local arg_gaps = {}
        local consumed_args = 0

        while true do
          local after_ws = skip_ws(src, cur)
          local next_b = after_ws < n and src:byte(after_ws + 1) or nil
          if next_b == 91 then -- '['
            local br_end = skip_bracket_group(src, after_ws)
            if br_end then
              arg_gaps[#arg_gaps + 1] = { lo = cur, hi = after_ws }
              cur = br_end
            else
              break
            end
          elseif next_b == 123 then -- '{'
            local grp_end = skip_braced_group(src, after_ws)
            if grp_end then
              arg_gaps[#arg_gaps + 1] = { lo = cur, hi = after_ws }
              cur = grp_end
              consumed_args = consumed_args + 1
            else
              break
            end
          else
            local expected = LATEX_UNBRACED_ARG_CMDS[cs]
            if expected and consumed_args < expected then
              local atom_end = skip_latex_single_atom(src, after_ws)
              if atom_end then
                arg_gaps[#arg_gaps + 1] = { lo = cur, hi = after_ws }
                cur = atom_end
                consumed_args = consumed_args + 1
              else
                break
              end
            else
              break
            end
          end
        end

        if #arg_gaps > 0 then
          for _, g in ipairs(arg_gaps) do
            add(g.lo, g.hi, i, cur)
          end
          if cs_end > i + 1 then
            add(i + 1, cs_end - 1, i, cur)
          end
        elseif cs_end > i + 1 then
          add(i + 1, cs_end - 1, i, cs_end)
        end

        i = cs_end
      end
    elseif b == 94 or b == 95 then -- '^' or '_'
      -- Find base atom immediately before i (skipping preceding whitespace)
      local base_end = i
      while base_end > 0 do
        local pb = src:byte(base_end)
        if pb == 32 or pb == 9 or pb == 10 or pb == 13 then
          base_end = base_end - 1
        else
          break
        end
      end

      local base_start = base_end
      if base_end > 0 then
        local function walk_back_atom(pos)
          if pos <= 0 then
            return 0
          end
          local lb = src:byte(pos)
          if lb == 125 then -- '}'
            local depth = 0
            local j = pos - 1
            while j >= 0 do
              local jb = src:byte(j + 1)
              local bs = 0
              local k = j - 1
              while k >= 0 and src:byte(k + 1) == 92 do
                bs = bs + 1
                k = k - 1
              end
              if (bs % 2) == 0 then
                if jb == 125 then
                  depth = depth + 1
                elseif jb == 123 then
                  depth = depth - 1
                  if depth == 0 then
                    return j
                  end
                end
              end
              j = j - 1
            end
            return pos - 1
          end
          local j = pos - 1
          while j >= 0 and is_ascii_letter(src:byte(j + 1)) do
            j = j - 1
          end
          if j >= 0 and src:byte(j + 1) == 92 then
            return j
          end
          return pos - 1
        end

        base_start = walk_back_atom(base_end)
        -- If base ended in '}', walk back across chained {...}/[...] args to a preceding \cmd
        if src:byte(base_end) == 125 then
          local cur_s = base_start
          while cur_s > 0 do
            local prev = cur_s
            while prev > 0 do
              local pb = src:byte(prev)
              if pb == 32 or pb == 9 or pb == 10 or pb == 13 then
                prev = prev - 1
              else
                break
              end
            end
            if prev > 0 and (src:byte(prev) == 125 or src:byte(prev) == 93) then
              if src:byte(prev) == 125 then
                cur_s = walk_back_atom(prev)
              else
                local bd = 0
                local j = prev - 1
                while j >= 0 do
                  if src:byte(j + 1) == 93 then
                    bd = bd + 1
                  elseif src:byte(j + 1) == 91 then
                    bd = bd - 1
                    if bd == 0 then
                      cur_s = j
                      break
                    end
                  end
                  j = j - 1
                end
                if bd ~= 0 then
                  break
                end
              end
            elseif prev > 0 and is_ascii_letter(src:byte(prev)) then
              local j = prev - 1
              while j >= 0 and is_ascii_letter(src:byte(j + 1)) do
                j = j - 1
              end
              if j >= 0 and src:byte(j + 1) == 92 then
                base_start = j
              end
              break
            else
              break
            end
          end
        end
      end

      -- Walk all chained scripts (^ / _) starting at i
      local script_cur = i
      local script_gaps = {}
      local final_end = i + 1
      while script_cur < n do
        local sb = src:byte(script_cur + 1)
        if sb ~= 94 and sb ~= 95 then
          break
        end
        local pre_op = script_cur
        local after_op = skip_ws(src, script_cur + 1)
        local atom_end = skip_latex_single_atom(src, after_op)
        if atom_end then
          -- Gap from end of previous base/script to operator, and operator to script atom
          script_gaps[#script_gaps + 1] = { lo = base_end, hi = after_op }
          if pre_op > base_end then
            script_gaps[#script_gaps + 1] = { lo = pre_op, hi = after_op }
          end
          final_end = atom_end
          base_end = atom_end
          script_cur = skip_ws(src, atom_end)
        else
          -- Half-typed script like `a^|`: protect gap between base and `^`
          script_gaps[#script_gaps + 1] = { lo = base_end, hi = script_cur }
          final_end = script_cur + 1
          break
        end
      end

      for _, g in ipairs(script_gaps) do
        add(g.lo, g.hi, base_start, final_end)
      end

      i = i + 1
    else
      i = i + 1
    end
  end

  return guards
end

local function build_typst_guards(src)
  local guards = {}
  local n = #src

  local function add(lo, hi, left_safe, right_safe)
    if lo <= hi then
      guards[#guards + 1] = { lo = lo, hi = hi, left = left_safe, right = right_safe }
    end
  end

  local i = 0
  while i < n do
    local b = src:byte(i + 1)
    if b == 34 then -- '"' string literal
      local j = i + 1
      while j < n do
        local sb = src:byte(j + 1)
        if sb == 92 then
          j = j + 2
        elseif sb == 34 then
          j = j + 1
          break
        else
          j = j + 1
        end
      end
      add(i + 1, j - 1, i, j)
      i = j
    elseif b == 47 and src:byte(i + 2) == 47 then -- '//'
      local j = i + 2
      while j < n and src:byte(j + 1) ~= 10 do
        j = j + 1
      end
      add(i + 1, j, i, j)
      i = j
    elseif b == 47 and src:byte(i + 2) == 42 then -- '/*'
      local depth = 1
      local j = i + 2
      while j < n and depth > 0 do
        if src:byte(j + 1) == 47 and src:byte(j + 2) == 42 then
          depth = depth + 1
          j = j + 2
        elseif src:byte(j + 1) == 42 and src:byte(j + 2) == 47 then
          depth = depth - 1
          j = j + 2
        else
          j = j + 1
        end
      end
      add(i + 1, j - 1, i, j)
      i = j
    elseif b == 35 then -- '#'
      local j = i + 1
      if j < n and (is_ascii_letter(src:byte(j + 1)) or src:byte(j + 1) == 95) then
        while j < n do
          local jb = src:byte(j + 1)
          if is_alnum_or_underscore(jb) or jb == 45 or jb == 46 then
            j = j + 1
          else
            break
          end
        end
        add(i + 1, j - 1, i, j)
      end
      i = j
    elseif is_alnum_or_underscore(b) then
      -- Identifier, number, or dotted field access (e.g. math.bold)
      local j = i + 1
      while j < n do
        local jb = src:byte(j + 1)
        if is_alnum_or_underscore(jb) then
          j = j + 1
        elseif jb == 46 and j + 1 < n and is_ascii_letter(src:byte(j + 2)) then
          j = j + 1
        else
          break
        end
      end
      -- Function call `ident(...)`
      if j < n and src:byte(j + 1) == 40 then
        local p_end = skip_paren_group(src, j)
        local right = p_end or (j + 1)
        add(j, j, i, right)
        if j > i + 1 then
          add(i + 1, j - 1, i, right)
        end
      elseif j > i + 1 then
        add(i + 1, j - 1, i, j)
      end
      i = j
    elseif b == 94 or b == 95 then -- '^' or '_'
      local base_end = i
      while base_end > 0 do
        local pb = src:byte(base_end)
        if pb == 32 or pb == 9 or pb == 10 or pb == 13 then
          base_end = base_end - 1
        else
          break
        end
      end
      local base_start = base_end
      if base_end > 0 then
        local lb = src:byte(base_end)
        if lb == 41 then -- ')'
          local depth = 0
          local j = base_end - 1
          while j >= 0 do
            local jb = src:byte(j + 1)
            if jb == 41 then
              depth = depth + 1
            elseif jb == 40 then
              depth = depth - 1
              if depth == 0 then
                base_start = j
                break
              end
            end
            j = j - 1
          end
        elseif is_alnum_or_underscore(lb) then
          local j = base_end - 1
          while j >= 0 and is_alnum_or_underscore(src:byte(j + 1)) do
            j = j - 1
          end
          base_start = j + 1
        else
          base_start = base_end - 1
        end
      end

      local after_op = skip_ws(src, i + 1)
      local atom_end = nil
      if after_op < n then
        local ab = src:byte(after_op + 1)
        if ab == 40 then
          atom_end = skip_paren_group(src, after_op)
        elseif is_alnum_or_underscore(ab) then
          local k = after_op + 1
          while k < n and is_alnum_or_underscore(src:byte(k + 1)) do
            k = k + 1
          end
          atom_end = k
        else
          atom_end = after_op + 1
        end
      end

      if atom_end then
        add(base_end, after_op, base_start, atom_end)
      else
        add(base_end, i, base_start, i + 1)
      end
      i = i + 1
    else
      i = i + 1
    end
  end

  return guards
end

local function snap_utf8(src, pos0)
  local n = #src
  if pos0 <= 0 or pos0 >= n then
    return math.max(0, math.min(n, pos0))
  end
  local b = src:byte(pos0 + 1)
  if b >= 128 and b <= 191 then
    local left = pos0
    while left > 0 do
      local lb = src:byte(left + 1)
      if lb < 128 or lb > 191 then
        break
      end
      left = left - 1
    end
    local right = pos0
    while right < n do
      local rb = src:byte(right + 1)
      if rb < 128 or rb > 191 then
        break
      end
      right = right + 1
    end
    if (pos0 - left) <= (right - pos0) then
      return left
    end
    return right
  end
  return pos0
end

--- Snap `cursor` (0-indexed byte offset in `src`) to the nearest lexically safe boundary.
---@param src string
---@param cursor number 0-indexed byte offset
---@param lang string 'latex'|'typst'
---@return number safe_cursor
function M.snap_offset(src, cursor, lang)
  if type(src) ~= 'string' or src == '' then
    return 0
  end
  local pos = snap_utf8(src, math.max(0, math.min(#src, math.floor(tonumber(cursor) or 0))))
  local guards = (lang == 'typst') and build_typst_guards(src) or build_latex_guards(src)

  local visited = {}
  for _ = 1, 16 do
    if visited[pos] then
      break
    end
    visited[pos] = true

    local best_target = nil
    local best_dist = math.huge
    local matched = false
    for _, g in ipairs(guards) do
      if pos >= g.lo and pos <= g.hi then
        matched = true
        local dl = math.abs(pos - g.left)
        local dr = math.abs(g.right - pos)
        local cand = (dl <= dr) and g.left or g.right
        local dist = math.min(dl, dr)
        if dist < best_dist then
          best_dist = dist
          best_target = cand
        end
      end
    end

    if not matched or best_target == nil or best_target == pos then
      break
    end
    pos = snap_utf8(src, best_target)
  end

  return math.max(0, math.min(#src, pos))
end

--- Snap `cursor` to a safe boundary and insert the language-specific cursor placeholder.
---@param src string
---@param cursor number 0-indexed byte offset
---@param lang string 'latex'|'typst'
---@return string injected_src, number safe_cursor
function M.inject(src, cursor, lang)
  src = tostring(src or '')
  local safe = M.snap_offset(src, cursor, lang)
  local placeholder = (lang == 'typst') and M.TYPST_PLACEHOLDER or M.LATEX_PLACEHOLDER
  local out = src:sub(1, safe) .. placeholder .. src:sub(safe + 1)
  return out, safe
end

--- Convenience wrapper accepting a Formula table { lang, src, cursor }.
---@param formula table
---@return string injected_src, number safe_cursor
function M.apply(formula)
  return M.inject(formula.src, formula.cursor, formula.lang)
end

return M
