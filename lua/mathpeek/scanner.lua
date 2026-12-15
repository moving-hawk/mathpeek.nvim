-- Local bounded-window fallback scanner for LaTeX, Markdown, and Typst math.
local M = {}

M.DEFAULT_WINDOW_LINES = 50

M.ENV_RULES = {
  equation = { mode = 'strip', display = true },
  ['equation*'] = { mode = 'strip', display = true },
  align = { mode = 'rewrite', target = 'aligned', display = true },
  ['align*'] = { mode = 'rewrite', target = 'aligned', display = true },
  flalign = { mode = 'rewrite', target = 'aligned', display = true },
  ['flalign*'] = { mode = 'rewrite', target = 'aligned', display = true },
  eqnarray = { mode = 'rewrite', target = 'aligned', display = true },
  ['eqnarray*'] = { mode = 'rewrite', target = 'aligned', display = true },
  gather = { mode = 'rewrite', target = 'gathered', display = true },
  ['gather*'] = { mode = 'rewrite', target = 'gathered', display = true },
  multline = { mode = 'rewrite', target = 'gathered', display = true },
  ['multline*'] = { mode = 'rewrite', target = 'gathered', display = true },
}

-- MiTeX does not define eqnarray; canonicalize it to a supported AMS top-level
-- display environment when wrapping custom environment macro bodies.
local CUSTOM_ENV_TARGETS = {
  eqnarray = 'align*',
  ['eqnarray*'] = 'align*',
}

--- Build the wrapper for a custom environment macro pair. Single-level specs
--- use `spec.env`; two-level specs (e.g. equation + aligned) preserve their
--- nested begin/end order with each environment canonicalized for MiTeX.
local function custom_env_wrapper(spec)
  local envs = spec.envs
  if type(envs) ~= 'table' or #envs == 0 then
    envs = { spec.env }
  end
  local prefix_parts = {}
  local suffix_parts = {}
  for _, env in ipairs(envs) do
    local target = CUSTOM_ENV_TARGETS[env] or env
    prefix_parts[#prefix_parts + 1] = '\\begin{' .. target .. '}'
    suffix_parts[#suffix_parts + 1] = '\\end{' .. target .. '}'
  end
  local suffix_reversed = {}
  for i = #suffix_parts, 1, -1 do
    suffix_reversed[#suffix_reversed + 1] = suffix_parts[i]
  end
  return table.concat(prefix_parts), table.concat(suffix_reversed)
end

local function is_blank_line(line)
  return line == nil or line:match('^%s*$') ~= nil
end

local function is_escaped(str, idx)
  local bs = 0
  local i = idx - 1
  while i >= 1 and str:sub(i, i) == '\\' do
    bs = bs + 1
    i = i - 1
  end
  return (bs % 2) == 1
end

--- Compute 0-indexed byte offset of (cur_row, cur_col) relative to (start_row, start_col)
--- within `lines` (0-indexed rows and cols).
function M.offset_in_lines(lines, start_row, start_col, cur_row, cur_col)
  if cur_row < start_row or (cur_row == start_row and cur_col <= start_col) then
    return 0
  end
  local offset = 0
  for r = start_row, cur_row - 1 do
    local line = lines[r + 1] or ''
    if r == start_row then
      offset = offset + math.max(0, #line - start_col) + 1
    else
      offset = offset + #line + 1
    end
  end
  local cur_line = lines[cur_row + 1] or ''
  local clamped_col = math.max(0, math.min(#cur_line, cur_col))
  if cur_row == start_row then
    return math.max(0, clamped_col - start_col)
  end
  return offset + clamped_col
end

--- Extract substring from `lines` covering [s_row, s_col) to [e_row, e_col) (0-indexed).
function M.slice_lines(lines, s_row, s_col, e_row, e_col)
  if s_row > e_row or (s_row == e_row and s_col >= e_col) then
    return ''
  end
  if s_row == e_row then
    local line = lines[s_row + 1] or ''
    return line:sub(s_col + 1, e_col)
  end
  local parts = {}
  local first = lines[s_row + 1] or ''
  parts[1] = first:sub(s_col + 1)
  for r = s_row + 1, e_row - 1 do
    parts[#parts + 1] = lines[r + 1] or ''
  end
  local last = lines[e_row + 1] or ''
  parts[#parts + 1] = last:sub(1, e_col)
  return table.concat(parts, '\n')
end

--- Compare two 0-indexed (row, col) positions: -1 if a < b, 0 if a == b, 1 if a > b.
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

local function pos_in_range(row, col, sr, sc, er, ec, inclusive_end)
  if cmp_pos(row, col, sr, sc) < 0 then
    return false
  end
  local c = cmp_pos(row, col, er, ec)
  if inclusive_end then
    return c <= 0
  end
  return c < 0
end

--- Normalize a LaTeX math environment string (e.g. equation -> stripped, align -> aligned).
--- Adjusts 0-indexed cursor offset accordingly.
function M.normalize_latex_env(raw_text, raw_cursor)
  local env, open_end = raw_text:match('^\\begin%{([%w%*]+)%}()')
  if not env then
    return raw_text, raw_cursor, false
  end
  local rule = M.ENV_RULES[env]
  if not rule then
    return raw_text, raw_cursor, false
  end

  local open_len = open_end - 1
  local close_pat = '\\end{' .. env:gsub('%*', '%%*') .. '}%s*$'
  local close_start = raw_text:find(close_pat)
  local has_close = close_start ~= nil
  local body_end = has_close and (close_start - 1) or #raw_text
  local body = raw_text:sub(open_len + 1, body_end)

  if rule.mode == 'strip' then
    local adj = math.max(0, math.min(#body, raw_cursor - open_len))
    return body, adj, true
  end

  local new_open = '\\begin{' .. rule.target .. '}'
  local new_close = has_close and ('\\end{' .. rule.target .. '}') or ''
  local out = new_open .. body .. new_close
  local adj
  if raw_cursor < open_len then
    adj = 0
  elseif raw_cursor > body_end then
    adj = #out
  else
    adj = #new_open + (raw_cursor - open_len)
  end
  adj = math.max(0, math.min(#out, adj))
  return out, adj, true
end

--- Scan Markdown lines up to `target_row` (0-indexed) to check if `target_row` is inside a fenced code block.
--- Returns: in_fence (boolean), fence_lang (string|nil), open_row (0-indexed), close_row (0-indexed or nil)
local function find_markdown_fence_state(lines, target_row, max_lookback)
  local start_idx = math.max(1, (target_row + 1) - (max_lookback or 400))
  local in_fence = false
  local fence_char = nil
  local fence_len = 0
  local fence_lang = nil
  local open_row = nil

  local limit = math.min(#lines, target_row + 1 + 200)
  for idx = 1, limit do
    if idx >= start_idx then
      local line = lines[idx] or ''
      if not in_fence then
        local indent, ticks, rest = line:match('^(%s*)(```+)(.*)$')
        if not ticks then
          indent, ticks, rest = line:match('^(%s*)(~~~+)(.*)$')
        end
        if ticks and #indent <= 3 then
          local ch = ticks:sub(1, 1)
          local info = vim.trim(rest or '')
          if ch ~= '`' or not info:find('`', 1, true) then
            in_fence = true
            fence_char = ch
            fence_len = #ticks
            fence_lang = info:match('^(%S+)') or ''
            open_row = idx - 1
          end
        end
      else
        local pat = '^%s*(' .. fence_char .. '+)%s*$'
        local closing = line:match(pat)
        local r0 = idx - 1
        if closing and #closing >= fence_len then
          if r0 == target_row then
            return true, fence_lang, open_row, r0, true
          end
          if r0 > target_row and open_row ~= nil and target_row >= open_row then
            return true, fence_lang, open_row, r0, false
          end
          in_fence = false
          fence_char = nil
          fence_len = 0
          fence_lang = nil
          open_row = nil
        elseif r0 == target_row and open_row == target_row then
          return true, fence_lang, open_row, nil, true
        end
      end
    end
  end

  if in_fence and open_row ~= nil and target_row >= open_row then
    return true, fence_lang, open_row, nil, (target_row == open_row)
  end
  return false, nil, nil, nil, false
end

--- Scan the bounded window for custom math-environment macros (`\bea` / `\eea`).
--- Matches require TeX macro-name boundaries and ignore escaped or commented-out
--- occurrences. An environment is only returned when the matching open/close
--- pair is complete and the cursor lies within its span.
local function scan_custom_envs(lines, row, col, win_start, win_end, opts)
  local env_macros = opts and opts.env_macros
  if type(env_macros) ~= 'table' or #env_macros == 0 then
    return nil
  end

  local patterns = {}
  for _, spec in ipairs(env_macros) do
    if
      type(spec) == 'table'
      and type(spec.open) == 'string'
      and #spec.open > 0
      and type(spec.close) == 'string'
      and #spec.close > 0
    then
      patterns[#patterns + 1] = { text = spec.open, kind = 'open', spec = spec }
      patterns[#patterns + 1] = { text = spec.close, kind = 'close', spec = spec }
    end
  end
  if #patterns == 0 then
    return nil
  end
  table.sort(patterns, function(a, b)
    if #a.text ~= #b.text then
      return #a.text > #b.text
    end
    if a.text ~= b.text then
      return a.text < b.text
    end
    return a.kind < b.kind
  end)

  local stack = {} -- open events: { spec = spec, sr = row0, sc = col0 }

  local function build_formula(open_ev, close_r, close_start_col, close_text)
    local sr, sc = open_ev.sr, open_ev.sc
    local open_text = open_ev.spec.open
    local body = M.slice_lines(lines, sr, sc + #open_text, close_r, close_start_col)
    local prefix, suffix = custom_env_wrapper(open_ev.spec)
    local src = prefix .. body .. suffix
    local raw_cursor = M.offset_in_lines(lines, sr, sc, row, col)
    local cursor
    if raw_cursor < #open_text then
      cursor = 0
    elseif raw_cursor <= #open_text + #body then
      cursor = #prefix + (raw_cursor - #open_text)
    else
      cursor = #prefix + #body
    end
    cursor = math.max(0, math.min(#src, cursor))
    return {
      lang = 'latex',
      src = src,
      expr = src,
      cursor = cursor,
      cursor_offset = cursor,
      range = { sr, sc, close_r, close_start_col + #close_text },
      display = true,
      custom_env = true,
    }
  end

  for r = win_start, win_end do
    local line = lines[r + 1] or ''
    local len = #line
    local limit = len
    for j = 1, len do
      if line:sub(j, j) == '%' and not is_escaped(line, j) then
        limit = j - 1
        break
      end
    end

    local i = 1
    while i <= limit do
      if line:sub(i, i) == '\\' and not is_escaped(line, i) then
        local matched = nil
        for _, pat in ipairs(patterns) do
          local text = pat.text
          local end_i = i + #text - 1
          if end_i <= limit and line:sub(i, end_i) == text then
            local after = line:sub(end_i + 1, end_i + 1)
            if after == '' or not after:match('^[A-Za-z]$') then
              matched = pat
              break
            end
          end
        end
        if matched then
          if matched.kind == 'open' then
            stack[#stack + 1] = { spec = matched.spec, sr = r, sc = i - 1 }
          else
            local open_ev = stack[#stack]
            if open_ev and open_ev.spec == matched.spec then
              stack[#stack] = nil
              local close_start_col = i - 1
              local close_end_col = close_start_col + #matched.text
              if pos_in_range(row, col, open_ev.sr, open_ev.sc, r, close_end_col, true) then
                return build_formula(open_ev, r, close_start_col, matched.text)
              end
            end
          end
          i = i + #matched.text
        else
          i = i + 1
        end
      else
        i = i + 1
      end
    end
  end

  return nil
end

--- Build byte-skip ranges on a single line for Markdown inline backtick spans or LaTeX comments.
--- For Markdown, tracks multi-backtick spans across lines within the window.
local function scan_latex_or_markdown(lines, row, col, opts)
  local is_md = opts.is_markdown == true
  local window_lines = opts.window_lines or M.DEFAULT_WINDOW_LINES
  local total = #lines
  if row < 0 or row >= total then
    return nil
  end

  -- 1. Check Markdown fenced code block at target row
  if is_md then
    local in_fence, fence_lang, open_row, close_row, on_delim_line = find_markdown_fence_state(lines, row)
    if in_fence then
      if fence_lang ~= 'math' then
        return nil
      end
      if on_delim_line then
        return nil
      end
      local inner_s_row = open_row + 1
      local inner_e_row = close_row and (close_row - 1) or math.min(total - 1, row + window_lines)
      if inner_e_row < inner_s_row then
        return {
          lang = 'latex',
          src = '',
          cursor = 0,
          range = { open_row, 0, (close_row or inner_s_row), #(lines[(close_row or inner_s_row) + 1] or '') },
          display = true,
        }
      end
      local end_col = #(lines[inner_e_row + 1] or '')
      local src = M.slice_lines(lines, inner_s_row, 0, inner_e_row, end_col)
      local cursor = M.offset_in_lines(lines, inner_s_row, 0, row, col)
      cursor = math.max(0, math.min(#src, cursor))
      local rng_e_row = close_row or inner_e_row
      local rng_e_col = #(lines[rng_e_row + 1] or '')
      return {
        lang = 'latex',
        src = src,
        cursor = cursor,
        range = { open_row, 0, rng_e_row, rng_e_col },
        display = true,
      }
    end
  end

  -- 2. Determine bounded scan window [win_start_0, win_end_0], stopping at blank lines outside open blocks
  local win_start = math.max(0, row - window_lines)
  for r = row - 1, win_start, -1 do
    if is_blank_line(lines[r + 1]) then
      -- Allow scanning slightly past a single blank line in case display math spans one,
      -- but stop at two consecutive blank lines or if we don't need more
      if r == 0 or is_blank_line(lines[r]) then
        win_start = r + 1
        break
      end
    end
  end
  local win_end = math.min(total - 1, row + window_lines)
  for r = row + 1, win_end do
    if is_blank_line(lines[r + 1]) then
      if r == total - 1 or is_blank_line(lines[r + 2]) then
        win_end = r - 1
        break
      end
    end
  end
  if win_end < row then
    win_end = row
  end

  -- Build fence map inside window for Markdown so we never scan into code fences above/below
  local fence_lines = {}
  if is_md then
    local f_open = false
    local f_char = nil
    local f_len = 0
    for r = win_start, win_end do
      local line = lines[r + 1] or ''
      if not f_open then
        local indent, ticks, rest = line:match('^(%s*)(```+)(.*)$')
        if not ticks then
          indent, ticks, rest = line:match('^(%s*)(~~~+)(.*)$')
        end
        if ticks and #indent <= 3 then
          local ch = ticks:sub(1, 1)
          local info = vim.trim(rest or '')
          if ch ~= '`' or not info:find('`', 1, true) then
            f_open = true
            f_char = ch
            f_len = #ticks
            fence_lines[r] = true
          end
        end
      else
        fence_lines[r] = true
        local closing = line:match('^%s*(' .. f_char .. '+)%s*$')
        if closing and #closing >= f_len then
          f_open = false
          f_char = nil
          f_len = 0
        end
      end
    end
  end

  -- State machine scanning characters in [win_start, win_end]
  local active = nil -- { kind, env, display, sr, sc, isr, isc }

  local function finish_match(er, ec, ier, iec, unclosed)
    local raw_src = M.slice_lines(lines, active.isr, active.isc, ier, iec)
    local raw_cur = M.offset_in_lines(lines, active.isr, active.isc, row, col)
    local src = raw_src
    local cursor = math.max(0, math.min(#src, raw_cur))

    if active.kind == 'env' then
      local rule = M.ENV_RULES[active.env]
      if rule then
        if rule.mode == 'rewrite' then
          local new_open = '\\begin{' .. rule.target .. '}'
          local new_close = unclosed and '' or ('\\end{' .. rule.target .. '}')
          src = new_open .. raw_src .. new_close
          if cmp_pos(row, col, active.isr, active.isc) < 0 then
            cursor = 0
          elseif cmp_pos(row, col, ier, iec) > 0 then
            cursor = #src
          else
            cursor = #new_open + raw_cur
          end
          cursor = math.max(0, math.min(#src, cursor))
        else
          -- equation(*) stripped
          if cmp_pos(row, col, active.isr, active.isc) < 0 then
            cursor = 0
          elseif cmp_pos(row, col, ier, iec) > 0 then
            cursor = #src
          else
            cursor = raw_cur
          end
          cursor = math.max(0, math.min(#src, cursor))
        end
      end
    end

    return {
      lang = 'latex',
      src = src,
      cursor = cursor,
      range = { active.sr, active.sc, er, ec },
      display = active.display,
    }
  end

  -- Check if an inline backtick span starting at (r, idx, count) closes before blank line / win_end
  local function find_closing_backticks(start_r, start_idx_after, tick_count)
    local pat = string.rep('`', tick_count)
    for rr = start_r, win_end do
      if fence_lines[rr] then
        return nil
      end
      local l = lines[rr + 1] or ''
      if rr > start_r and is_blank_line(l) then
        return nil
      end
      local pos = (rr == start_r) and start_idx_after or 1
      while pos <= #l do
        local s, e = l:find(pat, pos, true)
        if not s then
          break
        end
        -- Must be exact tick_count (not preceded or followed by '`')
        local prev_ok = (s == 1) or (l:sub(s - 1, s - 1) ~= '`')
        local next_ok = (e == #l) or (l:sub(e + 1, e + 1) ~= '`')
        if prev_ok and next_ok then
          return rr, e + 1
        end
        pos = e + 1
      end
    end
    return nil
  end

  local r = win_start
  while r <= win_end do
    local line = lines[r + 1] or ''
    if is_md and fence_lines[r] then
      if active then
        -- Fence interrupts unclosed math
        if active.display or r > active.sr then
          active = nil
        end
      end
      r = r + 1
    elseif is_blank_line(line) then
      if active then
        if active.kind == 'dollar' or active.kind == 'paren' then
          -- Inline math stops at blank line; check if cursor was before this blank line
          local prev_r = r - 1
          local prev_len = #(lines[prev_r + 1] or '')
          if pos_in_range(row, col, active.sr, active.sc, prev_r, prev_len, true) then
            return finish_match(prev_r, prev_len, prev_r, prev_len, true)
          end
          active = nil
        elseif row < r then
          -- Cursor was before this blank line inside unclosed display math
          local prev_r = r - 1
          local prev_len = #(lines[prev_r + 1] or '')
          return finish_match(prev_r, prev_len, prev_r, prev_len, true)
        end
      end
      r = r + 1
    else
      local i = 1
      local len = #line
      while i <= len do
        local ch = line:sub(i, i)

        if not active then
          -- Skip Markdown inline backtick code spans
          if is_md and ch == '`' then
            local j = i
            while j <= len and line:sub(j, j) == '`' do
              j = j + 1
            end
            local count = j - i
            local cr, c_after = find_closing_backticks(r, j, count)
            if cr then
              -- If cursor is inside the code span, return nil immediately
              if pos_in_range(row, col, r, i - 1, cr, c_after - 1, false) then
                return nil
              end
              if cr == r then
                i = c_after
              else
                r = cr
                line = lines[r + 1] or ''
                len = #line
                i = c_after
              end
            else
              i = j
            end
          -- Skip LaTeX % comments (when not Markdown)
          elseif (not is_md) and ch == '%' and not is_escaped(line, i) then
            if r == row and col >= (i - 1) then
              return nil
            end
            break
          elseif ch == '$' and not is_escaped(line, i) then
            if line:sub(i + 1, i + 1) == '$' then
              active = {
                kind = 'ddollar',
                display = true,
                sr = r,
                sc = i - 1,
                isr = r,
                isc = i + 1,
              }
              i = i + 2
            else
              active = {
                kind = 'dollar',
                display = false,
                sr = r,
                sc = i - 1,
                isr = r,
                isc = i,
              }
              i = i + 1
            end
          elseif ch == '\\' and not is_escaped(line, i) then
            local next_ch = line:sub(i + 1, i + 1)
            if next_ch == '[' then
              active = {
                kind = 'bracket',
                display = true,
                sr = r,
                sc = i - 1,
                isr = r,
                isc = i + 1,
              }
              i = i + 2
            elseif next_ch == '(' then
              active = {
                kind = 'paren',
                display = false,
                sr = r,
                sc = i - 1,
                isr = r,
                isc = i + 1,
              }
              i = i + 2
            else
              local env, after_env = line:match('^\\begin%{([%w%*]+)%}()', i)
              if env and M.ENV_RULES[env] then
                active = {
                  kind = 'env',
                  env = env,
                  display = M.ENV_RULES[env].display,
                  sr = r,
                  sc = i - 1,
                  isr = r,
                  isc = after_env - 1,
                }
                i = after_env
              else
                i = i + 1
              end
            end
          else
            i = i + 1
          end
        else
          -- Inside an active math block
          if (not is_md) and ch == '%' and not is_escaped(line, i) then
            break
          elseif
            active.kind == 'ddollar'
            and ch == '$'
            and line:sub(i + 1, i + 1) == '$'
            and not is_escaped(line, i)
          then
            local er, ec = r, i + 1
            if pos_in_range(row, col, active.sr, active.sc, er, ec, false) then
              return finish_match(er, ec, r, i - 1, false)
            end
            active = nil
            i = i + 2
          elseif active.kind == 'dollar' and ch == '$' and not is_escaped(line, i) then
            -- If immediately followed by another '$', still treat single '$' as closing inline math
            local er, ec = r, i
            if pos_in_range(row, col, active.sr, active.sc, er, ec, false) then
              return finish_match(er, ec, r, i - 1, false)
            end
            active = nil
            i = i + 1
          elseif
            active.kind == 'bracket'
            and ch == '\\'
            and line:sub(i + 1, i + 1) == ']'
            and not is_escaped(line, i)
          then
            local er, ec = r, i + 1
            if pos_in_range(row, col, active.sr, active.sc, er, ec, false) then
              return finish_match(er, ec, r, i - 1, false)
            end
            active = nil
            i = i + 2
          elseif
            active.kind == 'paren'
            and ch == '\\'
            and line:sub(i + 1, i + 1) == ')'
            and not is_escaped(line, i)
          then
            local er, ec = r, i + 1
            if pos_in_range(row, col, active.sr, active.sc, er, ec, false) then
              return finish_match(er, ec, r, i - 1, false)
            end
            active = nil
            i = i + 2
          elseif active.kind == 'env' and ch == '\\' and not is_escaped(line, i) then
            local pat = '^\\end%{' .. active.env:gsub('%*', '%%*') .. '%}()'
            local after_end = line:match(pat, i)
            if after_end then
              local er, ec = r, after_end - 1
              if pos_in_range(row, col, active.sr, active.sc, er, ec, false) then
                return finish_match(er, ec, r, i - 1, false)
              end
              active = nil
              i = after_end
            else
              i = i + 1
            end
          else
            i = i + 1
          end
        end
      end
      r = r + 1
    end
  end

  -- Unclosed math still active at end of window
  if active then
    local end_r = math.min(win_end, row)
    -- Allow trailing text on win_end if cursor is on or before win_end
    local end_line = lines[win_end + 1] or ''
    local _ = end_r
    if pos_in_range(row, col, active.sr, active.sc, win_end, #end_line, true) then
      -- Don't match if cursor is right at opening delimiter before anything? Actually even `$|` has col == isc
      return finish_match(win_end, #end_line, win_end, #end_line, true)
    end
  end

  local custom = scan_custom_envs(lines, row, col, win_start, win_end, opts)
  if custom then
    return custom
  end
  return nil
end

local function scan_typst(lines, row, col, opts)
  local window_lines = opts.window_lines or M.DEFAULT_WINDOW_LINES
  local total = #lines
  if row < 0 or row >= total then
    return nil
  end

  local win_start = math.max(0, row - window_lines)
  for r = row - 1, win_start, -1 do
    if is_blank_line(lines[r + 1]) then
      win_start = r + 1
      break
    end
  end
  local win_end = math.min(total - 1, row + window_lines)
  for r = row + 1, win_end do
    if is_blank_line(lines[r + 1]) then
      win_end = r - 1
      break
    end
  end
  if win_end < row then
    win_end = row
  end

  local active = nil -- { sr, sc, isr, isc }
  local comment_depth = 0
  local in_string = false

  local function is_typst_display(src, unclosed)
    if src == '' then
      return false
    end
    local starts_ws = src:match('^%s') ~= nil
    if unclosed then
      return starts_ws
    end
    return starts_ws and (src:match('%s$') ~= nil)
  end

  local function find_closing_raw(start_r, start_idx_after, tick_count)
    local pat = string.rep('`', tick_count)
    for rr = start_r, win_end do
      local l = lines[rr + 1] or ''
      local pos = (rr == start_r) and start_idx_after or 1
      while pos <= #l do
        local s, e = l:find(pat, pos, true)
        if not s then
          break
        end
        local prev_ok = (s == 1) or (l:sub(s - 1, s - 1) ~= '`')
        local next_ok = (e == #l) or (l:sub(e + 1, e + 1) ~= '`')
        if prev_ok and next_ok then
          return rr, e + 1
        end
        pos = e + 1
      end
    end
    return nil
  end

  local r = win_start
  while r <= win_end do
    local line = lines[r + 1] or ''
    local len = #line
    local i = 1
    while i <= len do
      local ch = line:sub(i, i)
      local two = line:sub(i, i + 1)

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
        if (not active) and r == row and col >= (i - 1) then
          return nil
        end
        break
      elseif two == '/*' then
        comment_depth = 1
        i = i + 2
      elseif ch == '"' then
        in_string = true
        i = i + 1
      elseif (not active) and ch == '`' then
        local j = i
        while j <= len and line:sub(j, j) == '`' do
          j = j + 1
        end
        local count = j - i
        local cr, c_after = find_closing_raw(r, j, count)
        if cr then
          if pos_in_range(row, col, r, i - 1, cr, c_after - 1, false) then
            return nil
          end
          if cr == r then
            i = c_after
          else
            r = cr
            line = lines[r + 1] or ''
            len = #line
            i = c_after
          end
        else
          i = j
        end
      elseif ch == '$' and not is_escaped(line, i) then
        if not active then
          active = {
            sr = r,
            sc = i - 1,
            isr = r,
            isc = i,
          }
          i = i + 1
        else
          local er, ec = r, i
          if pos_in_range(row, col, active.sr, active.sc, er, ec, false) then
            local src = M.slice_lines(lines, active.isr, active.isc, r, i - 1)
            local cursor = M.offset_in_lines(lines, active.isr, active.isc, row, col)
            cursor = math.max(0, math.min(#src, cursor))
            return {
              lang = 'typst',
              src = src,
              cursor = cursor,
              range = { active.sr, active.sc, er, ec },
              display = is_typst_display(src, false),
            }
          end
          active = nil
          i = i + 1
        end
      else
        i = i + 1
      end
    end
    r = r + 1
  end

  if active and comment_depth == 0 and not in_string then
    local end_line = lines[win_end + 1] or ''
    if pos_in_range(row, col, active.sr, active.sc, win_end, #end_line, true) then
      local src = M.slice_lines(lines, active.isr, active.isc, win_end, #end_line)
      local cursor = M.offset_in_lines(lines, active.isr, active.isc, row, col)
      cursor = math.max(0, math.min(#src, cursor))
      return {
        lang = 'typst',
        src = src,
        cursor = cursor,
        range = { active.sr, active.sc, win_end, #end_line },
        display = is_typst_display(src, true),
      }
    end
  end

  return nil
end

--- Scan lines around (row, col) (0-indexed) for a math formula.
---@param lines string[]
---@param row number 0-indexed row
---@param col number 0-indexed byte col
---@param opts table|nil { lang?: 'latex'|'typst', filetype?: string, is_markdown?: boolean, window_lines?: number }
---@return table|nil Formula
function M.scan_lines(lines, row, col, opts)
  opts = opts or {}
  local ft = opts.filetype
  local lang = opts.lang
  local is_md = opts.is_markdown

  if not lang then
    if ft == 'typst' then
      lang = 'typst'
    elseif ft == 'markdown' or ft == 'rmd' or ft == 'quarto' then
      lang = 'latex'
      is_md = true
    elseif ft == 'tex' or ft == 'plaintex' or ft == 'latex' then
      lang = 'latex'
    else
      return nil
    end
  end

  if lang == 'typst' then
    return scan_typst(lines, row, col, opts)
  end
  return scan_latex_or_markdown(lines, row, col, {
    is_markdown = is_md == true or ft == 'markdown' or ft == 'rmd' or ft == 'quarto',
    window_lines = opts.window_lines,
    env_macros = opts.env_macros,
  })
end

--- Scan a Neovim buffer around (row, col) (0-indexed).
--- Accepts either `(bufnr, row, col, opts)` or the legacy positional
--- `(bufnr, row, col, filetype, opts)` form.
---@param bufnr number
---@param row number 0-indexed
---@param col number 0-indexed byte col
---@param filetype_or_opts string|table|nil
---@param opts table|nil
---@return table|nil Formula
function M.scan_buffer(bufnr, row, col, filetype_or_opts, opts)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  if type(filetype_or_opts) == 'string' then
    opts = vim.tbl_extend('force', {}, opts or {})
    opts.filetype = opts.filetype or filetype_or_opts
  else
    opts = vim.tbl_extend('force', {}, filetype_or_opts or {})
  end
  opts.filetype = opts.filetype or vim.bo[bufnr].filetype
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  return M.scan_lines(lines, row, col, opts)
end

return M
