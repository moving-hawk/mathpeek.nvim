-- Optional, strictly asynchronous texlab integration for external TeX macro discovery.
-- Never blocks formula extraction or rendering; silently no-ops when texlab is absent.
local M = {}

local macro = require('mathpeek.macro')

local TEX_FILETYPES = {
  tex = true,
  latex = true,
  plaintex = true,
}

-- Common standard LaTeX math commands that should not trigger textDocument/definition probes.
local COMMON_LATEX_COMMANDS = {
  ['\\alpha'] = true,
  ['\\beta'] = true,
  ['\\gamma'] = true,
  ['\\delta'] = true,
  ['\\epsilon'] = true,
  ['\\varepsilon'] = true,
  ['\\zeta'] = true,
  ['\\eta'] = true,
  ['\\theta'] = true,
  ['\\vartheta'] = true,
  ['\\iota'] = true,
  ['\\kappa'] = true,
  ['\\lambda'] = true,
  ['\\mu'] = true,
  ['\\nu'] = true,
  ['\\xi'] = true,
  ['\\pi'] = true,
  ['\\varpi'] = true,
  ['\\rho'] = true,
  ['\\varrho'] = true,
  ['\\sigma'] = true,
  ['\\varsigma'] = true,
  ['\\tau'] = true,
  ['\\upsilon'] = true,
  ['\\phi'] = true,
  ['\\varphi'] = true,
  ['\\chi'] = true,
  ['\\psi'] = true,
  ['\\omega'] = true,
  ['\\Gamma'] = true,
  ['\\Delta'] = true,
  ['\\Theta'] = true,
  ['\\Lambda'] = true,
  ['\\Xi'] = true,
  ['\\Pi'] = true,
  ['\\Sigma'] = true,
  ['\\Upsilon'] = true,
  ['\\Phi'] = true,
  ['\\Psi'] = true,
  ['\\Omega'] = true,
  ['\\frac'] = true,
  ['\\dfrac'] = true,
  ['\\tfrac'] = true,
  ['\\cfrac'] = true,
  ['\\sqrt'] = true,
  ['\\sum'] = true,
  ['\\prod'] = true,
  ['\\coprod'] = true,
  ['\\int'] = true,
  ['\\iint'] = true,
  ['\\iiint'] = true,
  ['\\oint'] = true,
  ['\\lim'] = true,
  ['\\limsup'] = true,
  ['\\liminf'] = true,
  ['\\sup'] = true,
  ['\\inf'] = true,
  ['\\max'] = true,
  ['\\min'] = true,
  ['\\arg'] = true,
  ['\\det'] = true,
  ['\\dim'] = true,
  ['\\gcd'] = true,
  ['\\hom'] = true,
  ['\\ker'] = true,
  ['\\deg'] = true,
  ['\\exp'] = true,
  ['\\log'] = true,
  ['\\ln'] = true,
  ['\\lg'] = true,
  ['\\sin'] = true,
  ['\\cos'] = true,
  ['\\tan'] = true,
  ['\\cot'] = true,
  ['\\sec'] = true,
  ['\\csc'] = true,
  ['\\arcsin'] = true,
  ['\\arccos'] = true,
  ['\\arctan'] = true,
  ['\\sinh'] = true,
  ['\\cosh'] = true,
  ['\\tanh'] = true,
  ['\\left'] = true,
  ['\\right'] = true,
  ['\\bigl'] = true,
  ['\\bigr'] = true,
  ['\\Bigl'] = true,
  ['\\Bigr'] = true,
  ['\\biggl'] = true,
  ['\\biggr'] = true,
  ['\\begin'] = true,
  ['\\end'] = true,
  ['\\text'] = true,
  ['\\textrm'] = true,
  ['\\textbf'] = true,
  ['\\textit'] = true,
  ['\\mathrm'] = true,
  ['\\mathbf'] = true,
  ['\\mathit'] = true,
  ['\\mathsf'] = true,
  ['\\mathtt'] = true,
  ['\\mathcal'] = true,
  ['\\mathbb'] = true,
  ['\\mathfrak'] = true,
  ['\\mathscr'] = true,
  ['\\boldsymbol'] = true,
  ['\\bm'] = true,
  ['\\hat'] = true,
  ['\\widehat'] = true,
  ['\\bar'] = true,
  ['\\overline'] = true,
  ['\\vec'] = true,
  ['\\tilde'] = true,
  ['\\widetilde'] = true,
  ['\\dot'] = true,
  ['\\ddot'] = true,
  ['\\underline'] = true,
  ['\\overbrace'] = true,
  ['\\underbrace'] = true,
  ['\\overset'] = true,
  ['\\underset'] = true,
  ['\\stackrel'] = true,
  ['\\binom'] = true,
  ['\\dbinom'] = true,
  ['\\tbinom'] = true,
  ['\\cdot'] = true,
  ['\\cdots'] = true,
  ['\\ldots'] = true,
  ['\\vdots'] = true,
  ['\\ddots'] = true,
  ['\\times'] = true,
  ['\\div'] = true,
  ['\\pm'] = true,
  ['\\mp'] = true,
  ['\\leq'] = true,
  ['\\le'] = true,
  ['\\geq'] = true,
  ['\\ge'] = true,
  ['\\neq'] = true,
  ['\\ne'] = true,
  ['\\approx'] = true,
  ['\\equiv'] = true,
  ['\\cong'] = true,
  ['\\simeq'] = true,
  ['\\sim'] = true,
  ['\\propto'] = true,
  ['\\ll'] = true,
  ['\\gg'] = true,
  ['\\prec'] = true,
  ['\\succ'] = true,
  ['\\subset'] = true,
  ['\\subseteq'] = true,
  ['\\supset'] = true,
  ['\\supseteq'] = true,
  ['\\in'] = true,
  ['\\notin'] = true,
  ['\\ni'] = true,
  ['\\cup'] = true,
  ['\\cap'] = true,
  ['\\bigcup'] = true,
  ['\\bigcap'] = true,
  ['\\setminus'] = true,
  ['\\emptyset'] = true,
  ['\\varnothing'] = true,
  ['\\forall'] = true,
  ['\\exists'] = true,
  ['\\nexists'] = true,
  ['\\neg'] = true,
  ['\\land'] = true,
  ['\\lor'] = true,
  ['\\infty'] = true,
  ['\\partial'] = true,
  ['\\nabla'] = true,
  ['\\prime'] = true,
  ['\\to'] = true,
  ['\\rightarrow'] = true,
  ['\\leftarrow'] = true,
  ['\\leftrightarrow'] = true,
  ['\\Rightarrow'] = true,
  ['\\Leftarrow'] = true,
  ['\\Leftrightarrow'] = true,
  ['\\implies'] = true,
  ['\\impliedby'] = true,
  ['\\iff'] = true,
  ['\\mapsto'] = true,
  ['\\quad'] = true,
  ['\\qquad'] = true,
  ['\\hspace'] = true,
  ['\\vspace'] = true,
  ['\\label'] = true,
  ['\\tag'] = true,
  ['\\nonumber'] = true,
  ['\\notag'] = true,
  ['\\mathpeekcursor'] = true,
}

local buf_state = {} -- [bufnr] = { tick, inflight, dep_macros, def_macros, queried_defs, def_inflight }
local get_clients_fn = nil

local function get_state(bufnr)
  local st = buf_state[bufnr]
  if not st then
    st = {
      tick = nil,
      inflight = false,
      dep_macros = {},
      def_macros = {},
      queried_defs = {},
      def_inflight = {},
    }
    buf_state[bufnr] = st
  end
  return st
end

local function is_tex_filetype(ft)
  return TEX_FILETYPES[ft] == true
end

local function normalize_path(path)
  if type(path) ~= 'string' or path == '' then
    return nil
  end
  return vim.fs.normalize(vim.fn.fnamemodify(path, ':p'))
end

local function is_abs_path(path)
  return path:sub(1, 1) == '/' or path:match('^%a:[/\\]') ~= nil
end

local function uri_to_path(uri)
  if type(uri) ~= 'string' or uri == '' then
    return nil
  end
  if uri:sub(1, 7) == 'file://' then
    local ok, fname = pcall(vim.uri_to_fname, uri)
    if ok and type(fname) == 'string' and fname ~= '' then
      return fname
    end
    return uri:sub(8)
  end
  return uri
end

local function extract_dot_candidates(dot_text)
  local candidates = {}
  local i = 1
  local n = #dot_text
  while i <= n do
    local q = dot_text:find('"', i, true)
    if not q then
      break
    end
    local j = q + 1
    local buf = {}
    while j <= n do
      local ch = dot_text:sub(j, j)
      if ch == '\\' and j + 1 <= n then
        buf[#buf + 1] = dot_text:sub(j + 1, j + 1)
        j = j + 2
      elseif ch == '"' then
        j = j + 1
        break
      else
        buf[#buf + 1] = ch
        j = j + 1
      end
    end
    candidates[#candidates + 1] = table.concat(buf)
    i = j
  end
  return candidates
end

--- Parse a Graphviz DOT string returned by `texlab.showDependencyGraph`
--- and extract unique `.tex` / `.sty` dependency file paths.
---@param dot_text string
---@param opts table|nil { base_dir?: string, self_path?: string }
---@return string[] paths
function M.parse_dot_paths(dot_text, opts)
  if type(dot_text) ~= 'string' or dot_text == '' then
    return {}
  end
  opts = opts or {}
  local base_dir = opts.base_dir
  local self_norm = opts.self_path and normalize_path(opts.self_path) or nil

  local raw_candidates = extract_dot_candidates(dot_text)
  local seen = {}
  local out = {}

  for _, raw in ipairs(raw_candidates) do
    local candidate = vim.trim(raw:match('^([^\r\n]+)') or raw)
    local path = uri_to_path(candidate)
    if path then
      local ext = path:match('%.([%a%d]+)$')
      ext = ext and ext:lower() or nil
      if ext == 'tex' or ext == 'sty' then
        local resolved = path
        if not is_abs_path(resolved) and type(base_dir) == 'string' and base_dir ~= '' then
          resolved = base_dir .. '/' .. resolved
        end
        local norm = normalize_path(resolved)
        if norm and norm ~= self_norm and not seen[norm] then
          seen[norm] = true
          out[#out + 1] = norm
        end
      end
    end
  end

  return out
end

--- Probe an attached `texlab` LSP client for `bufnr`.
--- Returns nil when disabled, non-TeX filetype, or no texlab client is attached.
---@param bufnr number
---@param config table|nil
---@return table|nil client
function M.get_client(bufnr, config)
  if type(config) == 'table' and config.texlab == false then
    return nil
  end
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local ft = vim.bo[bufnr].filetype
  if not is_tex_filetype(ft) then
    return nil
  end

  local getter = get_clients_fn
  if not getter then
    if type(vim.lsp) ~= 'table' or type(vim.lsp.get_clients) ~= 'function' then
      return nil
    end
    getter = vim.lsp.get_clients
  end

  local ok, clients = pcall(getter, { bufnr = bufnr, name = 'texlab' })
  if not ok or type(clients) ~= 'table' or #clients == 0 then
    return nil
  end
  local client = clients[1]
  if type(client) ~= 'table' or type(client.request) ~= 'function' then
    return nil
  end
  return client
end

local function macro_def_equal(a, b)
  if a == b then
    return true
  end
  if type(a) ~= 'table' or type(b) ~= 'table' then
    return false
  end
  if a.nargs ~= b.nargs then
    return false
  end
  return macro.serialize(a.body or {}) == macro.serialize(b.body or {})
end

local function macros_equal(a, b)
  if a == b then
    return true
  end
  if type(a) ~= 'table' or type(b) ~= 'table' then
    return false
  end
  for k, v in pairs(a) do
    if not macro_def_equal(v, b[k]) then
      return false
    end
  end
  for k, _ in pairs(b) do
    if a[k] == nil then
      return false
    end
  end
  return true
end

local function sync_extra_macros(bufnr)
  local st = buf_state[bufnr]
  if not st then
    return
  end
  local merged = {}
  for k, v in pairs(st.dep_macros) do
    merged[k] = v
  end
  for k, v in pairs(st.def_macros) do
    merged[k] = v
  end
  macro.set_extra_macros(bufnr, merged)
end

--- Asynchronously query `texlab.showDependencyGraph`, parse `.tex`/`.sty` files,
--- inject discovered macros via `macro.set_extra_macros`, and invoke `on_updated(bufnr)`.
---@param bufnr number
---@param config table|nil
---@param on_updated fun(bufnr: number)|nil
---@return boolean started
function M.refresh_dependencies(bufnr, config, on_updated)
  local client = M.get_client(bufnr, config)
  if not client then
    return false
  end

  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local st = get_state(bufnr)
  if st.inflight or st.tick == tick then
    return false
  end

  st.inflight = true
  local req_tick = tick
  local buf_name = vim.api.nvim_buf_get_name(bufnr)
  local buf_dir = (buf_name ~= '') and vim.fn.fnamemodify(buf_name, ':p:h') or nil
  local base_dir = (type(client.root_dir) == 'string' and client.root_dir ~= '') and client.root_dir or buf_dir

  local ok_req = pcall(function()
    client:request('workspace/executeCommand', {
      command = 'texlab.showDependencyGraph',
      arguments = {},
    }, function(err, result)
      vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(bufnr) then
          return
        end
        local cur = buf_state[bufnr]
        if not cur then
          return
        end
        cur.inflight = false
        cur.tick = req_tick

        if err or result == nil then
          return
        end

        local dot_text = nil
        if type(result) == 'string' then
          dot_text = result
        elseif type(result) == 'table' then
          dot_text = result.dot or result.graph or result.result
        end
        if type(dot_text) ~= 'string' or dot_text == '' then
          return
        end

        local paths = M.parse_dot_paths(dot_text, {
          base_dir = base_dir,
          self_path = buf_name ~= '' and buf_name or nil,
        })

        local new_dep_macros = {}
        for _, p in ipairs(paths) do
          local file_defs = macro.get_file_macros(p)
          for k, v in pairs(file_defs) do
            new_dep_macros[k] = v
          end
        end

        if not macros_equal(cur.dep_macros, new_dep_macros) then
          cur.dep_macros = new_dep_macros
          sync_extra_macros(bufnr)
          if type(on_updated) == 'function' then
            on_updated(bufnr)
          end
        end
      end)
    end, bufnr)
  end)

  if not ok_req then
    st.inflight = false
    return false
  end
  return true
end

local function read_definition_snippet(uri, start_line)
  local path = uri_to_path(uri)
  if not path then
    return nil
  end
  local norm = normalize_path(path)
  local lines = nil

  -- Check if already open in a loaded Neovim buffer first
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) then
      local bname = vim.api.nvim_buf_get_name(b)
      if bname ~= '' and normalize_path(bname) == norm then
        lines = vim.api.nvim_buf_get_lines(b, start_line, start_line + 8, false)
        break
      end
    end
  end

  if not lines then
    local f = io.open(path, 'r')
    if not f then
      return nil
    end
    lines = {}
    local idx = 0
    for line in f:lines() do
      if idx >= start_line and idx < start_line + 8 then
        lines[#lines + 1] = line
      elseif idx >= start_line + 8 then
        break
      end
      idx = idx + 1
    end
    f:close()
  end

  if #lines == 0 then
    return nil
  end
  return table.concat(lines, '\n')
end

local function extract_location(result)
  if type(result) ~= 'table' then
    return nil, nil
  end
  local item = result
  if result[1] ~= nil then
    item = result[1]
  end
  if type(item) ~= 'table' then
    return nil, nil
  end
  local uri = item.targetUri or item.uri
  local range = item.targetRange or item.range
  if type(uri) ~= 'string' or type(range) ~= 'table' or type(range.start) ~= 'table' then
    return nil, nil
  end
  local line = tonumber(range.start.line) or 0
  return uri, math.max(0, math.floor(line))
end

local function find_command_occurrences(bufnr, formula, known_macros)
  if type(formula) ~= 'table' or type(formula.range) ~= 'table' then
    return {}
  end
  local sr = tonumber(formula.range[1]) or 0
  local sc = tonumber(formula.range[2]) or 0
  local er = tonumber(formula.range[3]) or sr
  local ec = tonumber(formula.range[4]) or 0

  local lines = vim.api.nvim_buf_get_lines(bufnr, sr, er + 1, false)
  local found = {}
  local seen_cmds = {}

  for idx, line in ipairs(lines) do
    local row_0 = sr + idx - 1
    local start_col = (idx == 1) and (sc + 1) or 1
    local end_col = (idx == #lines and ec > 0) and math.min(#line, ec) or #line
    local pos = start_col
    while pos <= end_col do
      local b = line:byte(pos)
      if b == 92 then -- '\'
        local nb = pos < end_col and line:byte(pos + 1) or nil
        if nb and ((nb >= 65 and nb <= 90) or (nb >= 97 and nb <= 122)) then
          local j = pos + 2
          while j <= end_col do
            local cb = line:byte(j)
            if (cb >= 65 and cb <= 90) or (cb >= 97 and cb <= 122) then
              j = j + 1
            else
              break
            end
          end
          local cmd = line:sub(pos, j - 1)
          if not seen_cmds[cmd] and not COMMON_LATEX_COMMANDS[cmd] and not known_macros[cmd] then
            seen_cmds[cmd] = true
            found[#found + 1] = { cmd = cmd, line = row_0, character = pos - 1 }
          end
          pos = j
        else
          pos = pos + 2
        end
      else
        pos = pos + 1
      end
    end
  end

  return found
end

--- Asynchronously query `textDocument/definition` for unknown macros in `formula`,
--- parse their definitions, cache them via `macro.set_extra_macros`, and invoke `on_updated(bufnr)`.
---@param bufnr number
---@param formula table
---@param known_macros table|nil
---@param config table|nil
---@param on_updated fun(bufnr: number)|nil
---@return number count_dispatched
function M.resolve_unknown_macros(bufnr, formula, known_macros, config, on_updated)
  local client = M.get_client(bufnr, config)
  if not client then
    return 0
  end

  local st = get_state(bufnr)
  local candidates = find_command_occurrences(bufnr, formula, known_macros or {})
  if #candidates == 0 then
    return 0
  end

  local ok_uri, buf_uri = pcall(vim.uri_from_bufnr, bufnr)
  if not ok_uri or type(buf_uri) ~= 'string' or buf_uri == '' then
    return 0
  end

  local dispatched = 0
  for _, item in ipairs(candidates) do
    local cmd = item.cmd
    if not st.queried_defs[cmd] and not st.def_inflight[cmd] then
      st.def_inflight[cmd] = true
      dispatched = dispatched + 1

      local ok_req = pcall(function()
        client:request('textDocument/definition', {
          textDocument = { uri = buf_uri },
          position = { line = item.line, character = item.character },
        }, function(err, result)
          vim.schedule(function()
            local cur = buf_state[bufnr]
            if not cur then
              return
            end
            cur.def_inflight[cmd] = nil
            cur.queried_defs[cmd] = true

            if err or not result or not vim.api.nvim_buf_is_valid(bufnr) then
              return
            end

            local target_uri, start_line = extract_location(result)
            if not target_uri then
              return
            end

            local snippet = read_definition_snippet(target_uri, start_line)
            if not snippet then
              return
            end

            local parsed = macro.parse_definitions(snippet)
            local added = false
            for k, v in pairs(parsed) do
              if not macro_def_equal(cur.def_macros[k], v) then
                cur.def_macros[k] = v
                added = true
              end
            end

            if added then
              sync_extra_macros(bufnr)
              if type(on_updated) == 'function' then
                on_updated(bufnr)
              end
            end
          end)
        end, bufnr)
      end)

      if not ok_req then
        st.def_inflight[cmd] = nil
      end
    end
  end

  return dispatched
end

--- Clear cached texlab state for a buffer (called on BufWipeout).
---@param bufnr number
function M.clear_buffer(bufnr)
  if bufnr then
    buf_state[bufnr] = nil
  end
end

--- Return status summary for `:checkhealth mathpeek` and diagnostics.
---@param config table|nil
---@return table
function M.status(config)
  if type(config) == 'table' and config.texlab == false then
    return { disabled = true, active_clients = 0, executable = false }
  end
  local active = 0
  local getter = get_clients_fn
  if not getter and type(vim.lsp) == 'table' and type(vim.lsp.get_clients) == 'function' then
    getter = vim.lsp.get_clients
  end
  if getter then
    local ok, clients = pcall(getter, { name = 'texlab' })
    if ok and type(clients) == 'table' then
      active = #clients
    end
  end
  local exe = vim.fn.executable('texlab') == 1
  return {
    disabled = false,
    active_clients = active,
    executable = exe,
  }
end

--- Reset internal state and optionally inject a custom LSP client getter for tests.
function M._reset(test_opts)
  test_opts = test_opts or {}
  buf_state = {}
  get_clients_fn = test_opts.get_clients_fn
end

return M
