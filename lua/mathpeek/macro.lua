-- TeX Token-level macro table parser, cache, and safe expander.
-- Zero regex replacement: all macro parsing & expansion operates strictly on tokens.
local M = {}

M.MAX_DEPTH = 16
M.MAX_TOKENS = 20000
M.MAX_FILE_BYTES = 256 * 1024

local MAX_INCLUDE_DEPTH = 3
local MAX_LOCAL_STY_FILES = 10
local MAX_MAIN_CANDIDATES = 5
local LOCAL_DISCOVERY_TTL_MS = 2000

local buf_cache = {} -- [bufnr] = { tick = number, macros = table }
local file_cache = {} -- [path] = { mtime_sec = number, mtime_nsec = number, size = number, macros = table }
local extra_cache = {} -- [bufnr] = table (injected asynchronously by texlab.lua in Phase 3)
-- [bufnr] = { tick, name, dirs_key, expires_at, defs }
-- Short-lived cache for the project-wide local discovery pass. Keyed by
-- changedtick + buffer name + resolved search directories so CursorMoved can
-- reuse the discovered table without re-reading the buffer or rescanning dirs.
local local_discovery_cache = {}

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

--- Parse macro definitions (`\newcommand`, `\renewcommand`, `\providecommand`,
--- `\DeclareRobustCommand`, `\def`, `\DeclareMathOperator`) from `src` into `defs`
--- (mutating `defs` or creating a new table).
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
        if
          cs == '\\newcommand'
          or cs == '\\renewcommand'
          or cs == '\\providecommand'
          or cs == '\\DeclareRobustCommand'
        then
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

--- Built-in macro definitions. This is the lowest-priority layer: any
--- user-configured, buffer, local-file, or texlab definition overrides it.
local BUILTIN_MACROS = {
  ['\\ensuremath'] = {
    nargs = 1,
    default = nil,
    body = {
      { type = 'param', index = 1 },
    },
  },
}

local function merge_builtins(target)
  for name, def in pairs(BUILTIN_MACROS) do
    target[name] = def
  end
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

--- Normalize a user supplied path to an absolute path without a trailing slash.
local function normalize_path(path)
  if type(path) ~= 'string' or path == '' then
    return nil
  end
  local expanded = vim.fn.expand(path)
  if type(expanded) ~= 'string' or expanded == '' then
    return nil
  end
  local abs = vim.fn.fnamemodify(expanded, ':p')
  if #abs > 1 and abs:sub(-1) == '/' then
    abs = abs:sub(1, -2)
  end
  return abs
end

--- Read a file through the shared mtime/size cache. Oversized files are never
--- read into memory, but their empty result is still cached to avoid repeated stats.
local function load_cached_file(path)
  local expanded = normalize_path(path)
  if not expanded then
    return nil
  end
  local st = vim.uv.fs_stat(expanded)
  if not st or st.type ~= 'file' then
    file_cache[expanded] = nil
    return nil
  end
  local msec = st.mtime and st.mtime.sec or 0
  local mnsec = st.mtime and st.mtime.nsec or 0
  local cached = file_cache[expanded]
  if cached and cached.mtime_sec == msec and cached.mtime_nsec == mnsec and cached.size == st.size then
    return cached
  end

  local content = nil
  if type(st.size) ~= 'number' or st.size <= M.MAX_FILE_BYTES then
    local f = io.open(expanded, 'r')
    if f then
      content = f:read('*a')
      f:close()
    end
  end

  local defs = {}
  if type(content) == 'string' and content ~= '' then
    defs = M.parse_definitions(content)
  end
  local entry = {
    mtime_sec = msec,
    mtime_nsec = mnsec,
    size = st.size,
    macros = defs,
    content = content,
  }
  file_cache[expanded] = entry
  return entry
end

--- Get cached macro definitions from a file path (keyed by mtime & size).
function M.get_file_macros(path)
  local entry = load_cached_file(path)
  return entry and entry.macros or {}
end

local function dir_of(path)
  if type(path) ~= 'string' or path == '' then
    return ''
  end
  local dir = vim.fn.fnamemodify(path, ':h')
  if dir == '.' then
    return ''
  end
  return dir
end

local function join_path(dir, name)
  if dir == '' or dir == '.' then
    return name
  end
  if dir:sub(-1) == '/' then
    return dir .. name
  end
  return dir .. '/' .. name
end

--- Normalize, de-duplicate, and retain only existing directories.
local function existing_dirs(dirs)
  local out = {}
  local seen = {}
  for _, dir in ipairs(dirs) do
    local norm = normalize_path(dir)
    if norm and norm ~= '' and not seen[norm] then
      seen[norm] = true
      local st = vim.uv.fs_stat(norm)
      if st and st.type == 'directory' then
        out[#out + 1] = norm
      end
    end
  end
  return out
end

local function list_files_by_ext(dir, ext, limit)
  local out = {}
  if type(dir) ~= 'string' or dir == '' then
    return out
  end
  local ok, handle = pcall(vim.uv.fs_scandir, dir)
  if not ok or not handle then
    return out
  end
  local suffix = '.' .. ext
  local names = {}
  while true do
    local name, typ = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if
      type(name) == 'string'
      and #name > #suffix
      and name:sub(-#suffix):lower() == suffix
      and (typ == nil or typ == 'file' or typ == 'link')
    then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  local max_count = limit or #names
  for i = 1, math.min(#names, max_count) do
    local full = join_path(dir, names[i])
    local st = vim.uv.fs_stat(full)
    if st and st.type == 'file' then
      out[#out + 1] = full
    end
  end
  return out
end

--- Strip an unescaped `%` comment from a single TeX line.
local function strip_tex_comment(line)
  local i = 1
  while true do
    local pos = line:find('%%', i)
    if not pos then
      return line
    end
    local backslashes = 0
    local k = pos - 1
    while k >= 1 and line:sub(k, k) == '\\' do
      backslashes = backslashes + 1
      k = k - 1
    end
    if backslashes % 2 == 0 then
      return line:sub(1, pos - 1)
    end
    i = pos + 1
  end
end

--- Extract the preamble (before `\begin{document}`) with `%` comments removed.
local function preamble_text(content)
  if type(content) ~= 'string' or content == '' then
    return ''
  end
  local out = {}
  for line in (content .. '\n'):gmatch('(.-)\n') do
    local clean = strip_tex_comment(line)
    local begin_doc = clean:find('\\begin%s*%{document%}')
    if begin_doc then
      out[#out + 1] = clean:sub(1, begin_doc - 1)
      break
    end
    out[#out + 1] = clean
  end
  return table.concat(out, '\n')
end

local function trim_text(value)
  return (value:match('^%s*(.-)%s*$')) or ''
end

local function extract_preamble_refs(preamble)
  local refs = {}
  if type(preamble) ~= 'string' or preamble == '' then
    return refs
  end
  for name in preamble:gmatch('\\input%s*%{([^}]+)%}') do
    refs[#refs + 1] = { name = trim_text(name), kind = 'input' }
  end
  for name in preamble:gmatch('\\include%s*%{([^}]+)%}') do
    refs[#refs + 1] = { name = trim_text(name), kind = 'input' }
  end
  local function add_packages(list)
    for part in list:gmatch('[^,]+') do
      local name = trim_text(part)
      if name ~= '' then
        refs[#refs + 1] = { name = name, kind = 'package' }
      end
    end
  end
  for option_list in preamble:gmatch('\\usepackage%s*%[[^%]]*%]%s*%{([^}]+)%}') do
    add_packages(option_list)
  end
  for list in preamble:gmatch('\\usepackage%s*%{([^}]+)%}') do
    add_packages(list)
  end
  return refs
end

--- Resolve a referenced file name to a local relative `.tex` / `.sty` name.
local function resolve_ref_filename(name, kind)
  if type(name) ~= 'string' or name == '' then
    return nil
  end
  if name:sub(1, 1) == '/' or name:sub(1, 1) == '~' or name:match('^%a:[/\\]') then
    return nil
  end
  if kind == 'package' then
    if not name:lower():match('%.sty$') then
      name = name .. '.sty'
    end
  elseif not name:lower():match('%.tex$') and not name:lower():match('%.sty$') then
    if name:match('%.%a[%w]*$') then
      return nil
    end
    name = name .. '.tex'
  end
  if not (name:lower():match('%.tex$') or name:lower():match('%.sty$')) then
    return nil
  end
  return name
end

--- Find a `.tex` main file containing `\documentclass` next to the buffer or
--- in its parent directory. Only a small number of candidates are inspected.
local function find_main_tex_file(base_dirs, skip_path)
  for _, dir in ipairs(base_dirs) do
    local files = list_files_by_ext(dir, 'tex', MAX_MAIN_CANDIDATES)
    for _, path in ipairs(files) do
      local norm = normalize_path(path)
      if norm and norm ~= skip_path then
        local entry = load_cached_file(norm)
        local content = entry and entry.content
        if content and content:find('\\documentclass', 1, true) then
          return norm, content
        end
      end
    end
  end
  return nil
end

--- Auto-discover local project macro files for a TeX buffer:
---   preamble `\input` / `\include` / `\usepackage` references (recursive, bounded)
---   then same-dir/parent-dir `.sty` files as a fallback.
--- All reads go through the same mtime/size cache as `get_file_macros`.
local function discover_local_macros(bufnr)
  local defs = {}
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return defs
  end
  local buf_name = vim.api.nvim_buf_get_name(bufnr)
  local buf_path = normalize_path(buf_name)
  if not buf_path then
    return defs
  end
  local buf_stat = vim.uv.fs_stat(buf_path)
  local buf_is_file = buf_stat ~= nil and buf_stat.type == 'file'
  -- A scratch/no-file buffer whose path does not exist on disk has no project
  -- context to auto-discover from; normal file buffers (including new unsaved
  -- files) still scan their directory.
  if not buf_is_file and vim.bo[bufnr].buftype ~= '' then
    return defs
  end
  local buf_dir = dir_of(buf_path)
  local dir_stat = buf_dir ~= '' and vim.uv.fs_stat(buf_dir) or nil
  if not dir_stat or dir_stat.type ~= 'directory' then
    return defs
  end
  local base_dirs = existing_dirs({ buf_dir, dir_of(buf_dir) })
  if #base_dirs == 0 then
    return defs
  end

  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local dirs_key = table.concat(base_dirs, '\0')
  local now = vim.uv.now()
  local cached = local_discovery_cache[bufnr]
  if
    cached
    and cached.tick == tick
    and cached.name == buf_name
    and cached.dirs_key == dirs_key
    and cached.expires_at > now
  then
    return cached.defs
  end

  local visited = {}

  local function merge_defs(src)
    if type(src) ~= 'table' then
      return
    end
    for k, v in pairs(src) do
      defs[k] = v
    end
  end

  local visit_file
  local follow_refs

  visit_file = function(path, depth)
    local norm = normalize_path(path)
    if not norm or visited[norm] then
      return
    end
    local lower = norm:lower()
    local is_tex = lower:sub(-4) == '.tex'
    local is_sty = lower:sub(-4) == '.sty'
    if not (is_tex or is_sty) then
      return
    end
    visited[norm] = true
    local entry = load_cached_file(norm)
    if not entry then
      return
    end
    merge_defs(entry.macros)
    if is_tex and type(entry.content) == 'string' and depth < MAX_INCLUDE_DEPTH then
      local refs = extract_preamble_refs(preamble_text(entry.content))
      follow_refs(refs, dir_of(norm), depth + 1)
    end
  end

  follow_refs = function(refs, referrer_dir, depth)
    if depth > MAX_INCLUDE_DEPTH then
      return
    end
    if #refs == 0 then
      return
    end
    -- Resolve each reference from the referrer directory first, then the
    -- project roots (buffer directory and its parent).
    local base_list = { referrer_dir }
    for _, dir in ipairs(base_dirs) do
      base_list[#base_list + 1] = dir
    end
    local bases = existing_dirs(base_list)
    for _, ref in ipairs(refs) do
      local filename = resolve_ref_filename(ref.name, ref.kind)
      if filename then
        for _, base in ipairs(bases) do
          local candidate = join_path(base, filename)
          local st = vim.uv.fs_stat(candidate)
          if st and st.type == 'file' then
            visit_file(candidate, depth)
            break
          end
        end
      end
    end
  end

  local buf_content = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n')
  local has_documentclass = buf_content:find('\\documentclass', 1, true) ~= nil

  if not has_documentclass then
    local main_path, main_content = find_main_tex_file(base_dirs, buf_path)
    if main_path and main_content then
      if not visited[main_path] then
        visited[main_path] = true
        local entry = load_cached_file(main_path)
        if entry then
          merge_defs(entry.macros)
        end
        follow_refs(extract_preamble_refs(preamble_text(main_content)), dir_of(main_path), 1)
      end
    end
  end

  follow_refs(extract_preamble_refs(preamble_text(buf_content)), buf_dir, 1)

  local sty_files = {}
  for _, dir in ipairs(base_dirs) do
    for _, path in ipairs(list_files_by_ext(dir, 'sty', MAX_LOCAL_STY_FILES)) do
      sty_files[#sty_files + 1] = path
    end
  end
  table.sort(sty_files, function(a, b)
    local an = vim.fn.fnamemodify(a, ':t')
    local bn = vim.fn.fnamemodify(b, ':t')
    if an ~= bn then
      return an < bn
    end
    return a < b
  end)
  for i = 1, math.min(#sty_files, MAX_LOCAL_STY_FILES) do
    visit_file(sty_files[i], 1)
  end

  local_discovery_cache[bufnr] = {
    tick = tick,
    name = buf_name,
    dirs_key = dirs_key,
    expires_at = now + LOCAL_DISCOVERY_TTL_MS,
    defs = defs,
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
    local_discovery_cache[bufnr] = nil
  end
end

--- Collect and merge macros for `bufnr` following priority:
---   buffer definitions > config.macros > config.macro_files
---   > extra_macros (texlab) > auto-discovered local files.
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

  merge_builtins(merged)

  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    local ft = vim.bo[bufnr].filetype
    local buf_name = vim.api.nvim_buf_get_name(bufnr)
    local is_tex = ft == 'tex'
      or ft == 'latex'
      or ft == 'plaintex'
      or ((ft == '' or ft == nil) and buf_name:lower():match('%.tex$') ~= nil)
    if is_tex and buf_name ~= '' then
      merge_into(discover_local_macros(bufnr))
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
  'aligned',
  'gathered',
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

--- Strip balanced outer `{ ... }` groups (repeatedly) from a macro body string.
local function strip_outer_braces(src)
  local s = vim.trim(src)
  while #s >= 2 and s:sub(1, 1) == '{' and s:sub(-1) == '}' do
    local depth = 0
    local closes_at_end = false
    local balanced = true
    local i = 1
    local n = #s
    while i <= n do
      local ch = s:sub(i, i)
      if ch == '\\' then
        i = i + 2
      elseif ch == '%' then
        local nl = s:find('\n', i, true)
        i = nl and (nl + 1) or (n + 1)
      elseif ch == '{' then
        depth = depth + 1
        i = i + 1
      elseif ch == '}' then
        depth = depth - 1
        if depth == 0 then
          closes_at_end = (i == n)
          break
        elseif depth < 0 then
          balanced = false
          break
        end
        i = i + 1
      else
        i = i + 1
      end
    end
    if balanced and closes_at_end and depth == 0 then
      s = vim.trim(s:sub(2, -2))
    else
      break
    end
  end
  return s
end

--- Match a chain of one or two `\begin{env}` / `\end{env}` commands that spans
--- the whole string. Returns the environment names in source order.
local function parse_env_chain(src, command)
  local envs = {}
  local pos = 1
  local n = #src
  while true do
    local rest = src:sub(pos)
    local env, next_pos = rest:match('^\\' .. command .. '%s*%{([%w%*]+)%}()')
    if not env then
      break
    end
    envs[#envs + 1] = env
    pos = pos + next_pos - 1
    while pos <= n and src:sub(pos, pos):match('^%s$') do
      pos = pos + 1
    end
    if #envs >= 2 then
      break
    end
  end
  if #envs == 0 or pos <= n then
    return nil
  end
  return envs
end

local function env_chain_is_math(envs)
  if type(envs) ~= 'table' or #envs == 0 then
    return false
  end
  for _, env in ipairs(envs) do
    if not MATH_ENV_SET[env] then
      return false
    end
  end
  return true
end

--- Extract zero-argument macros whose body is a math environment opener/closer
--- (`\begin{env}` / `\end{env}`), paired per environment. Also supports
--- two-level math environments such as `\begin{equation}\begin{aligned}` paired
--- with `\end{aligned}\end{equation}`, and outer `{ ... }` wrappers.
--- Returns entries sorted by descending `open` length so shorter macros never
--- shadow longer ones.
---@param defs table|nil map of macro name -> { nargs?, body? } or string
---@return table[] pairs { open = string, close = string, env = string, envs?: string[] }
function M.extract_env_macros(defs)
  local result = {}
  if type(defs) ~= 'table' then
    return result
  end

  local opens_by_env = {}
  local closes_by_env = {}
  local envs_by_key = {}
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
      body_src = strip_outer_braces(body_src)
      local opens = parse_env_chain(body_src, 'begin')
      if opens and env_chain_is_math(opens) then
        local key_env = table.concat(opens, '|')
        envs_by_key[key_env] = opens
        opens_by_env[key_env] = opens_by_env[key_env] or {}
        table.insert(opens_by_env[key_env], name)
      else
        local closes = parse_env_chain(body_src, 'end')
        if closes and env_chain_is_math(closes) then
          -- Close commands appear inner-to-outer; key them outer-to-inner to
          -- match the corresponding begin chain.
          local ordered = {}
          for i = #closes, 1, -1 do
            ordered[#ordered + 1] = closes[i]
          end
          local key_env = table.concat(ordered, '|')
          closes_by_env[key_env] = closes_by_env[key_env] or {}
          table.insert(closes_by_env[key_env], name)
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
    local chain = envs_by_key[env] or {}
    for i = 1, math.min(#opens, #closes) do
      local entry = {
        open = opens[i],
        close = closes[i],
        env = chain[1] or env,
      }
      if #chain > 1 then
        local chain_copy = {}
        for j, e in ipairs(chain) do
          chain_copy[j] = e
        end
        entry.envs = chain_copy
      end
      result[#result + 1] = entry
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
  if type(macros) ~= 'table' then
    macros = {}
  end
  if next(macros) == nil and not src:find('\\ensuremath', 1, true) then
    return src, nil
  end
  -- Built-in macros are the lowest-priority layer and are overridden by any
  -- caller-supplied definition of the same name.
  local merged_macros = {}
  merge_builtins(merged_macros)
  for k, v in pairs(macros) do
    merged_macros[k] = v
  end
  macros = merged_macros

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
  local_discovery_cache = {}
end

return M
