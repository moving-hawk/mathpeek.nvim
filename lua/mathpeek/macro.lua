-- TeX Token-level macro table parser, cache, and safe expander.
-- Zero regex replacement: all macro parsing & expansion operates strictly on tokens.
local M = {}

M.MAX_DEPTH = 16
M.MAX_TOKENS = 20000

local buf_cache = {} -- [bufnr] = { tick = number, macros = table }
local file_cache = {} -- [path] = { mtime_sec = number, mtime_nsec = number, size = number, macros = table }
local extra_cache = {} -- [bufnr] = table (injected asynchronously by texlab.lua in Phase 3)

local function is_ascii_letter(b)
  return b ~= nil and ((b >= 65 and b <= 90) or (b >= 97 and b <= 122))
end

local function is_ws_byte(b)
  return b == 32 or b == 9 or b == 10 or b == 13
end

local function utf8_char_len(b)
  if b < 128 then
    return 1
  elseif b >= 192 and b < 224 then
    return 2
  elseif b >= 224 and b < 240 then
    return 3
  elseif b >= 240 and b < 248 then
    return 4
  end
  return 1
end

--- Tokenize TeX source into a structured token stream:
---   { type = 'cs', value = '\\name' }
---   { type = 'group', tokens = { ... } }
---   { type = 'ws', value = ' ' }
---   { type = 'char', value = 'x' }
---@param src string
---@return table[] tokens
function M.tokenize(src)
  local n = #src
  local i = 1

  local function parse_tokens(stop_on_rbrace)
    local out = {}
    while i <= n do
      local b = src:byte(i)
      if b == 92 then -- '\'
        if i + 1 <= n then
          local nb = src:byte(i + 1)
          if is_ascii_letter(nb) then
            local j = i + 2
            while j <= n and is_ascii_letter(src:byte(j)) do
              j = j + 1
            end
            out[#out + 1] = { type = 'cs', value = src:sub(i, j - 1) }
            i = j
          else
            local clen = utf8_char_len(nb)
            local end_idx = math.min(n, i + clen)
            out[#out + 1] = { type = 'cs', value = src:sub(i, end_idx) }
            i = end_idx + 1
          end
        else
          out[#out + 1] = { type = 'char', value = '\\' }
          i = i + 1
        end
      elseif b == 37 then -- '%' comment to EOL
        while i <= n and src:byte(i) ~= 10 do
          i = i + 1
        end
        if i <= n and src:byte(i) == 10 then
          out[#out + 1] = { type = 'ws', value = '\n' }
          i = i + 1
        end
      elseif b == 123 then -- '{'
        local open_pos = i
        i = i + 1
        local inner, closed = parse_tokens(true)
        if closed then
          out[#out + 1] = { type = 'group', tokens = inner }
        else
          -- Half-typed unclosed brace: preserve literal '{' and flat inner tokens
          out[#out + 1] = { type = 'char', value = '{' }
          for _, t in ipairs(inner) do
            out[#out + 1] = t
          end
          local _ = open_pos
        end
      elseif b == 125 then -- '}'
        if stop_on_rbrace then
          i = i + 1
          return out, true
        end
        out[#out + 1] = { type = 'char', value = '}' }
        i = i + 1
      elseif is_ws_byte(b) then
        local j = i + 1
        while j <= n and is_ws_byte(src:byte(j)) do
          j = j + 1
        end
        out[#out + 1] = { type = 'ws', value = src:sub(i, j - 1) }
        i = j
      else
        local clen = utf8_char_len(b)
        local end_idx = math.min(n, i + clen - 1)
        out[#out + 1] = { type = 'char', value = src:sub(i, end_idx) }
        i = end_idx + 1
      end
    end
    return out, false
  end

  local tokens = parse_tokens(false)
  return tokens
end

--- Convert `#1`..`#9` and `##` inside a macro body token list into `param` / literal `#` tokens.
local function compile_body_tokens(tokens)
  local out = {}
  local idx = 1
  local len = #tokens
  while idx <= len do
    local tok = tokens[idx]
    if tok.type == 'group' then
      out[#out + 1] = { type = 'group', tokens = compile_body_tokens(tok.tokens) }
      idx = idx + 1
    elseif tok.type == 'char' and tok.value == '#' and idx + 1 <= len then
      local nxt = tokens[idx + 1]
      if nxt.type == 'char' and nxt.value == '#' then
        out[#out + 1] = { type = 'char', value = '#' }
        idx = idx + 2
      elseif nxt.type == 'char' and nxt.value:match('^[1-9]$') then
        out[#out + 1] = { type = 'param', index = tonumber(nxt.value) }
        idx = idx + 2
      else
        out[#out + 1] = tok
        idx = idx + 1
      end
    else
      out[#out + 1] = tok
      idx = idx + 1
    end
  end
  return out
end

local function skip_ws_tokens(tokens, idx)
  local n = #tokens
  while idx <= n and tokens[idx].type == 'ws' do
    idx = idx + 1
  end
  return idx
end

local function read_macro_name_token(tokens, idx)
  idx = skip_ws_tokens(tokens, idx)
  local tok = tokens[idx]
  if not tok then
    return nil, idx
  end
  if tok.type == 'cs' then
    return tok.value, idx + 1
  end
  if tok.type == 'group' then
    local inner_idx = skip_ws_tokens(tok.tokens, 1)
    local inner = tok.tokens[inner_idx]
    if inner and inner.type == 'cs' then
      return inner.value, idx + 1
    end
  end
  return nil, idx
end

local function read_bracket_group(tokens, idx)
  local start_idx = skip_ws_tokens(tokens, idx)
  local first = tokens[start_idx]
  if not first or first.type ~= 'char' or first.value ~= '[' then
    return nil, idx
  end
  local inner = {}
  local j = start_idx + 1
  local depth = 1
  local n = #tokens
  while j <= n do
    local t = tokens[j]
    if t.type == 'char' and t.value == '[' then
      depth = depth + 1
      inner[#inner + 1] = t
    elseif t.type == 'char' and t.value == ']' then
      depth = depth - 1
      if depth == 0 then
        return inner, j + 1
      end
      inner[#inner + 1] = t
    else
      inner[#inner + 1] = t
    end
    j = j + 1
  end
  return nil, idx
end

local function parse_int_from_tokens(tokens)
  local buf = {}
  for _, t in ipairs(tokens) do
    if t.type == 'char' then
      buf[#buf + 1] = t.value
    elseif t.type ~= 'ws' then
      return nil
    end
  end
  local s = table.concat(buf)
  if s:match('^%d+$') then
    return tonumber(s)
  end
  return nil
end

--- Parse macro definitions (`\newcommand`, `\renewcommand`, `\providecommand`, `\def`, `\DeclareMathOperator`)
--- from `src` into `defs` (mutating `defs` or creating a new table).
---@param src string
---@param defs table|nil
---@return table defs
function M.parse_definitions(src, defs)
  defs = defs or {}
  if type(src) ~= 'string' or src == '' then
    return defs
  end

  local tokens = M.tokenize(src)

  local function walk_tokens(list)
    local ln = #list
    local k = 1
    while k <= ln do
      local tok = list[k]
      if tok.type == 'group' then
        walk_tokens(tok.tokens)
        k = k + 1
      elseif tok.type == 'cs' then
        local cs = tok.value
        if cs == '\\newcommand' or cs == '\\renewcommand' or cs == '\\providecommand' then
          local pos = k + 1
          local peek = skip_ws_tokens(list, pos)
          if list[peek] and list[peek].type == 'char' and list[peek].value == '*' then
            pos = peek + 1
          end
          local name, after_name = read_macro_name_token(list, pos)
          if name then
            pos = after_name
            local nargs = 0
            local default_tokens = nil
            local opt1, after_opt1 = read_bracket_group(list, pos)
            if opt1 then
              local parsed_n = parse_int_from_tokens(opt1)
              if parsed_n ~= nil and parsed_n >= 0 and parsed_n <= 9 then
                nargs = parsed_n
                pos = after_opt1
                if nargs >= 1 then
                  local opt2, after_opt2 = read_bracket_group(list, pos)
                  if opt2 then
                    default_tokens = opt2
                    pos = after_opt2
                  end
                end
              end
            end
            pos = skip_ws_tokens(list, pos)
            local body_tok = list[pos]
            if body_tok and body_tok.type == 'group' then
              if cs ~= '\\providecommand' or defs[name] == nil then
                defs[name] = {
                  nargs = nargs,
                  default = default_tokens,
                  body = compile_body_tokens(body_tok.tokens),
                }
              end
              k = pos + 1
            else
              k = k + 1
            end
          else
            k = k + 1
          end
        elseif cs == '\\def' or cs == '\\gdef' or cs == '\\edef' or cs == '\\xdef' then
          local name, pos = read_macro_name_token(list, k + 1)
          if name then
            local expected_idx = 1
            local valid_spec = true
            local body_pos = nil
            local j = pos
            while j <= ln do
              local pt = list[j]
              if pt.type == 'group' then
                body_pos = j
                break
              elseif pt.type == 'ws' then
                j = j + 1
              elseif
                pt.type == 'char'
                and pt.value == '#'
                and j + 1 <= ln
                and list[j + 1].type == 'char'
                and list[j + 1].value == tostring(expected_idx)
              then
                expected_idx = expected_idx + 1
                j = j + 2
              else
                valid_spec = false
                break
              end
            end
            if valid_spec and body_pos then
              defs[name] = {
                nargs = expected_idx - 1,
                default = nil,
                body = compile_body_tokens(list[body_pos].tokens),
              }
              k = body_pos + 1
            else
              k = k + 1
            end
          else
            k = k + 1
          end
        elseif cs == '\\DeclareMathOperator' then
          local pos = k + 1
          local star = false
          local peek = skip_ws_tokens(list, pos)
          if list[peek] and list[peek].type == 'char' and list[peek].value == '*' then
            star = true
            pos = peek + 1
          end
          local name, after_name = read_macro_name_token(list, pos)
          if name then
            local bpos = skip_ws_tokens(list, after_name)
            local body_tok = list[bpos]
            if body_tok and body_tok.type == 'group' then
              local op_body = {
                { type = 'cs', value = '\\operatorname' },
              }
              if star then
                op_body[#op_body + 1] = { type = 'char', value = '*' }
              end
              op_body[#op_body + 1] = { type = 'group', tokens = body_tok.tokens }
              defs[name] = {
                nargs = 0,
                default = nil,
                body = op_body,
              }
              k = bpos + 1
            else
              k = k + 1
            end
          else
            k = k + 1
          end
        else
          k = k + 1
        end
      else
        k = k + 1
      end
    end
  end

  walk_tokens(tokens)
  return defs
end

local function normalize_macro_name(name)
  if type(name) ~= 'string' or name == '' then
    return nil
  end
  if name:sub(1, 1) ~= '\\' then
    return '\\' .. name
  end
  return name
end

--- Parse user `config.macros` table into normalized macro definitions.
function M.parse_config_macros(macros_tbl)
  local defs = {}
  if type(macros_tbl) ~= 'table' then
    return defs
  end
  for raw_name, spec in pairs(macros_tbl) do
    local name = normalize_macro_name(raw_name)
    if name then
      if type(spec) == 'string' then
        defs[name] = {
          nargs = 0,
          default = nil,
          body = compile_body_tokens(M.tokenize(spec)),
        }
      elseif type(spec) == 'table' then
        local body_str = spec.body or spec[1]
        if type(body_str) == 'string' then
          local nargs = tonumber(spec.nargs or spec[2]) or 0
          local default_str = spec.default or spec[3]
          defs[name] = {
            nargs = math.max(0, math.min(9, math.floor(nargs))),
            default = type(default_str) == 'string' and M.tokenize(default_str) or nil,
            body = compile_body_tokens(M.tokenize(body_str)),
          }
        end
      end
    end
  end
  return defs
end

--- Extract macro definitions from Markdown math blocks ($...$, $$...$$, ```math).
local function extract_markdown_math_sources(lines)
  local parts = {}
  local text = table.concat(lines, '\n')
  -- Scan fenced ```math blocks and $/$$ blocks without regex macro replacement
  local in_fence = false
  local fence_char = nil
  local fence_len = 0
  local fence_is_math = false
  local non_fence_lines = {}

  for _, line in ipairs(lines) do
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
          fence_is_math = (info:match('^(%S+)') == 'math')
        else
          non_fence_lines[#non_fence_lines + 1] = line
        end
      else
        non_fence_lines[#non_fence_lines + 1] = line
      end
    else
      local closing = line:match('^%s*(' .. fence_char .. '+)%s*$')
      if closing and #closing >= fence_len then
        in_fence = false
        fence_is_math = false
      elseif fence_is_math then
        parts[#parts + 1] = line
      end
    end
  end

  local body = table.concat(non_fence_lines, '\n')
  local i = 1
  local n = #body
  local delim = nil
  local start_pos = nil
  while i <= n do
    local ch = body:sub(i, i)
    if not delim then
      if ch == '`' then
        local j = i
        while j <= n and body:sub(j, j) == '`' do
          j = j + 1
        end
        local pat = string.rep('`', j - i)
        local _, ce = body:find(pat, j, true)
        if ce then
          i = ce + 1
        else
          i = j
        end
      elseif ch == '\\' then
        i = i + 2
      elseif ch == '$' then
        if body:sub(i + 1, i + 1) == '$' then
          delim = '$$'
          i = i + 2
          start_pos = i
        else
          delim = '$'
          i = i + 1
          start_pos = i
        end
      else
        i = i + 1
      end
    else
      if ch == '\\' then
        i = i + 2
      elseif delim == '$$' and body:sub(i, i + 1) == '$$' then
        parts[#parts + 1] = body:sub(start_pos, i - 1)
        delim = nil
        i = i + 2
      elseif delim == '$' and ch == '$' then
        parts[#parts + 1] = body:sub(start_pos, i - 1)
        delim = nil
        i = i + 1
      else
        i = i + 1
      end
    end
  end

  local _ = text
  return table.concat(parts, '\n')
end

--- Get cached macro definitions parsed from `bufnr` (keyed by changedtick).
function M.get_buffer_macros(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return {}
  end
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local cached = buf_cache[bufnr]
  if cached and cached.tick == tick then
    return cached.macros
  end

  local ft = vim.bo[bufnr].filetype
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local src
  if ft == 'markdown' or ft == 'rmd' or ft == 'quarto' then
    src = extract_markdown_math_sources(lines)
  else
    src = table.concat(lines, '\n')
  end

  local defs = M.parse_definitions(src)
  buf_cache[bufnr] = { tick = tick, macros = defs }
  return defs
end

--- Get cached macro definitions from a file path (keyed by mtime & size).
function M.get_file_macros(path)
  if type(path) ~= 'string' or path == '' then
    return {}
  end
  local expanded = vim.fn.expand(path)
  local st = vim.uv.fs_stat(expanded)
  if not st or st.type ~= 'file' then
    file_cache[expanded] = nil
    return {}
  end
  local msec = st.mtime and st.mtime.sec or 0
  local mnsec = st.mtime and st.mtime.nsec or 0
  local cached = file_cache[expanded]
  if cached and cached.mtime_sec == msec and cached.mtime_nsec == mnsec and cached.size == st.size then
    return cached.macros
  end

  local f = io.open(expanded, 'r')
  if not f then
    return {}
  end
  local content = f:read('*a')
  f:close()

  local defs = M.parse_definitions(content or '')
  file_cache[expanded] = {
    mtime_sec = msec,
    mtime_nsec = mnsec,
    size = st.size,
    macros = defs,
  }
  return defs
end

--- Pre-reserved interface for Phase 3 texlab.lua asynchronous macro injection.
---@param bufnr number
---@param macros table|nil map of macro_name -> definition string/table/parsed spec
function M.set_extra_macros(bufnr, macros)
  if not bufnr then
    return
  end
  if macros == nil then
    extra_cache[bufnr] = nil
    return
  end
  local normalized = {}
  for k, v in pairs(macros) do
    local name = normalize_macro_name(k)
    if name then
      if type(v) == 'table' and type(v.body) == 'table' then
        normalized[name] = v
      elseif type(v) == 'string' then
        normalized[name] = {
          nargs = 0,
          default = nil,
          body = compile_body_tokens(M.tokenize(v)),
        }
      elseif type(v) == 'table' and type(v.body) == 'string' then
        normalized[name] = {
          nargs = math.max(0, math.min(9, math.floor(tonumber(v.nargs) or 0))),
          default = type(v.default) == 'string' and M.tokenize(v.default) or nil,
          body = compile_body_tokens(M.tokenize(v.body)),
        }
      end
    end
  end
  extra_cache[bufnr] = normalized
end

--- Clear cached macros for a wiped buffer.
function M.clear_buffer(bufnr)
  if bufnr then
    buf_cache[bufnr] = nil
    extra_cache[bufnr] = nil
  end
end

--- Collect and merge macros for `bufnr` following priority:
---   buffer definitions > config.macros > config.macro_files > extra_macros (texlab).
---@param bufnr number|nil
---@param config table|nil { macros?: table, macro_files?: string[] }
---@return table merged_macros
function M.collect(bufnr, config)
  config = config or {}
  local merged = {}

  local function merge_into(src_tbl)
    if type(src_tbl) ~= 'table' then
      return
    end
    for k, v in pairs(src_tbl) do
      merged[k] = v
    end
  end

  if bufnr and extra_cache[bufnr] then
    merge_into(extra_cache[bufnr])
  end
  if type(config.macro_files) == 'table' then
    for _, path in ipairs(config.macro_files) do
      merge_into(M.get_file_macros(path))
    end
  end
  if type(config.macros) == 'table' then
    merge_into(M.parse_config_macros(config.macros))
  end
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    merge_into(M.get_buffer_macros(bufnr))
  end

  return merged
end

local MATH_ENV_NAMES = {
  'equation',
  'equation*',
  'align',
  'align*',
  'alignat',
  'alignat*',
  'gather',
  'gather*',
  'multline',
  'multline*',
  'flalign',
  'flalign*',
  'eqnarray',
  'eqnarray*',
  'displaymath',
  'math',
  'split',
}

local MATH_ENV_SET = {}
for _, env in ipairs(MATH_ENV_NAMES) do
  MATH_ENV_SET[env] = true
end

local function env_macro_body(value)
  if type(value) == 'string' then
    return value
  end
  if type(value) ~= 'table' then
    return nil
  end
  if (tonumber(value.nargs) or 0) ~= 0 then
    return nil
  end
  local body = value.body
  if type(body) == 'string' then
    return body
  elseif type(body) == 'table' then
    return M.serialize(body)
  end
  return nil
end

--- Extract zero-argument macros whose body is a single math environment
--- opener/closer (`\begin{env}` / `\end{env}`), paired per environment.
--- Returns entries sorted by descending `open` length so shorter macros never
--- shadow longer ones.
---@param defs table|nil map of macro name -> { nargs?, body? } or string
---@return table[] pairs { open = string, close = string, env = string }
function M.extract_env_macros(defs)
  local result = {}
  if type(defs) ~= 'table' then
    return result
  end

  local opens_by_env = {}
  local closes_by_env = {}
  local names = {}
  for key in pairs(defs) do
    names[#names + 1] = key
  end
  table.sort(names, function(a, b)
    return tostring(a) < tostring(b)
  end)

  for _, key in ipairs(names) do
    local name = normalize_macro_name(key)
    local body_src = name and env_macro_body(defs[key]) or nil
    if body_src then
      body_src = vim.trim(body_src)
      local env = body_src:match('^\\begin%s*%{([%w%*]+)%}$')
      if env and MATH_ENV_SET[env] then
        opens_by_env[env] = opens_by_env[env] or {}
        table.insert(opens_by_env[env], name)
      else
        env = body_src:match('^\\end%s*%{([%w%*]+)%}$')
        if env and MATH_ENV_SET[env] then
          closes_by_env[env] = closes_by_env[env] or {}
          table.insert(closes_by_env[env], name)
        end
      end
    end
  end

  local envs = {}
  for env in pairs(opens_by_env) do
    if closes_by_env[env] and #closes_by_env[env] > 0 then
      envs[#envs + 1] = env
    end
  end
  table.sort(envs)

  for _, env in ipairs(envs) do
    local opens = opens_by_env[env]
    local closes = closes_by_env[env]
    for i = 1, math.min(#opens, #closes) do
      result[#result + 1] = {
        open = opens[i],
        close = closes[i],
        env = env,
      }
    end
  end

  table.sort(result, function(a, b)
    if #a.open ~= #b.open then
      return #a.open > #b.open
    end
    if a.open ~= b.open then
      return a.open < b.open
    end
    return a.env < b.env
  end)
  return result
end

local function substitute_params(body_tokens, args)
  local out = {}
  for _, tok in ipairs(body_tokens) do
    if tok.type == 'group' then
      out[#out + 1] = { type = 'group', tokens = substitute_params(tok.tokens, args) }
    elseif tok.type == 'param' then
      local arg_tokens = args[tok.index]
      if arg_tokens then
        for _, at in ipairs(arg_tokens) do
          out[#out + 1] = at
        end
      end
    else
      out[#out + 1] = tok
    end
  end
  return out
end

--- Serialize a token stream back to LaTeX source, inserting separating space
--- only when a control word ending in a letter would otherwise merge with a letter.
function M.serialize(tokens)
  local parts = {}
  local prev_was_cs_word = false
  local prev_was_ws = false

  local function emit(list)
    for _, tok in ipairs(list) do
      if tok.type == 'group' then
        prev_was_cs_word = false
        prev_was_ws = false
        parts[#parts + 1] = '{'
        emit(tok.tokens)
        parts[#parts + 1] = '}'
        prev_was_cs_word = false
        prev_was_ws = false
      elseif tok.type == 'cs' then
        parts[#parts + 1] = tok.value
        local last_b = tok.value:byte(#tok.value)
        prev_was_cs_word = is_ascii_letter(last_b)
        prev_was_ws = false
      elseif tok.type == 'ws' then
        parts[#parts + 1] = tok.value
        prev_was_cs_word = false
        prev_was_ws = true
      else
        local first_b = tok.value:byte(1)
        if prev_was_cs_word and not prev_was_ws and is_ascii_letter(first_b) then
          parts[#parts + 1] = ' '
        end
        parts[#parts + 1] = tok.value
        prev_was_cs_word = false
        prev_was_ws = false
      end
    end
  end

  emit(tokens)
  return table.concat(parts)
end

--- Expand TeX macros in `src` using token-level expansion with depth & budget guards.
---@param src string
---@param macros table|nil
---@param opts table|nil { max_depth?: number, max_tokens?: number }
---@return string|nil expanded, table|nil err
function M.expand(src, macros, opts)
  if type(src) ~= 'string' then
    return nil, { kind = 'convert', message = 'macro.expand: source must be a string' }
  end
  if type(macros) ~= 'table' or next(macros) == nil then
    return src, nil
  end

  opts = opts or {}
  local max_depth = tonumber(opts.max_depth) or M.MAX_DEPTH
  local max_tokens = tonumber(opts.max_tokens) or M.MAX_TOKENS
  local token_count = 0

  local function bump_tokens(n)
    token_count = token_count + (n or 1)
    if token_count > max_tokens then
      error({ kind = 'convert', message = string.format('macro expansion token budget (%d) exceeded', max_tokens) })
    end
  end

  local function read_call_args(tokens, start_idx, def)
    local args = {}
    local idx = start_idx
    local arg_i = 1
    local n = #tokens

    if def.default ~= nil and def.nargs >= 1 then
      local opt, after_opt = read_bracket_group(tokens, idx)
      if opt then
        args[1] = opt
        idx = after_opt
      else
        args[1] = def.default
      end
      arg_i = 2
    end

    while arg_i <= def.nargs do
      idx = skip_ws_tokens(tokens, idx)
      if idx > n then
        return nil, start_idx
      end
      local tok = tokens[idx]
      if tok.type == 'group' then
        args[arg_i] = tok.tokens
        idx = idx + 1
      else
        args[arg_i] = { tok }
        idx = idx + 1
      end
      arg_i = arg_i + 1
    end

    return args, idx
  end

  local function expand_list(tokens, depth, out)
    if depth > max_depth then
      error({ kind = 'convert', message = string.format('macro recursion depth limit (%d) exceeded', max_depth) })
    end

    local n = #tokens
    local i = 1
    while i <= n do
      local tok = tokens[i]
      if tok.type == 'group' then
        bump_tokens(2)
        local inner_out = {}
        expand_list(tok.tokens, depth, inner_out)
        out[#out + 1] = { type = 'group', tokens = inner_out }
        i = i + 1
      elseif tok.type == 'cs' and tok.value ~= '\\mathpeekcursor' and macros[tok.value] then
        local def = macros[tok.value]
        local args, next_idx = read_call_args(tokens, i + 1, def)
        if not args then
          -- Incomplete trailing macro call (e.g. user still typing arguments): keep literal
          bump_tokens(1)
          out[#out + 1] = tok
          i = i + 1
        else
          local expanded_args = {}
          for k, a in pairs(args) do
            local ea = {}
            expand_list(a, depth + 1, ea)
            expanded_args[k] = ea
          end
          local subbed = substitute_params(def.body, expanded_args)
          expand_list(subbed, depth + 1, out)
          i = next_idx
        end
      else
        bump_tokens(1)
        out[#out + 1] = tok
        i = i + 1
      end
    end
  end

  local top_tokens = M.tokenize(src)
  local out_tokens = {}
  local ok, err = pcall(expand_list, top_tokens, 0, out_tokens)
  if not ok then
    if type(err) == 'table' and err.kind then
      return nil, err
    end
    return nil, { kind = 'convert', message = tostring(err) }
  end

  return M.serialize(out_tokens), nil
end

--- Reset all internal macro caches (for unit tests).
function M._reset()
  buf_cache = {}
  file_cache = {}
  extra_cache = {}
end

return M
