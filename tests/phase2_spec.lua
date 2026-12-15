-- Headless unit & integration tests for Phase 2 (extract, scanner, cursor, macro, typst, controller).
-- Run: nvim --headless -u NONE -i NONE -l tests/phase2_spec.lua

local function script_root()
  local src = debug.getinfo(1, 'S').source
  if src:sub(1, 1) == '@' then
    src = src:sub(2)
  end
  return vim.fn.fnamemodify(src, ':p:h:h')
end

local ROOT = script_root()
vim.opt.rtp:prepend(ROOT)
package.path = ROOT .. '/lua/?.lua;' .. ROOT .. '/lua/?/init.lua;' .. package.path

local passed = 0
local failed = 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(string.format('%s: expected %s, got %s', msg or 'assert_eq', vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

local function assert_true(cond, msg)
  if not cond then
    error(msg or 'expected truthy condition', 2)
  end
end

local function assert_nil(val, msg)
  if val ~= nil then
    error(string.format('%s: expected nil, got %s', msg or 'assert_nil', vim.inspect(val)), 2)
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print('[PASS] ' .. name)
  else
    failed = failed + 1
    print('[FAIL] ' .. name .. ' -> ' .. tostring(err))
  end
end

local function u32_be(n)
  local b1 = math.floor(n / 16777216) % 256
  local b2 = math.floor(n / 65536) % 256
  local b3 = math.floor(n / 256) % 256
  local b4 = n % 256
  return string.char(b1, b2, b3, b4)
end

local function make_fake_png(w, h)
  return '\137PNG\r\n\26\n' .. u32_be(13) .. 'IHDR' .. u32_be(w) .. u32_be(h) .. '\8\6\0\0\0'
end

local function make_buf(ft, lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = ft
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

local scanner = require('mathpeek.scanner')
local extract = require('mathpeek.extract')
local cursor = require('mathpeek.cursor')
local macro = require('mathpeek.macro')
local typst = require('mathpeek.typst')
local controller = require('mathpeek.controller')
local measure = require('mathpeek.ui.measure')
local img = require('mathpeek.ui.img')
local window = require('mathpeek.ui.window')
local mathpeek = require('mathpeek')

-- ---------------------------------------------------------------------------
-- 1. Formula Extraction: Treesitter + Scanner (Markdown, LaTeX, Typst)
-- ---------------------------------------------------------------------------
test('extract handles markdown inline, display, fenced math, and skips code & escaped dollar', function()
  local buf = make_buf('markdown', {
    'Price is \\$5 and $a+b$ here',
    '',
    '$$',
    '\\frac{x}{y}',
    '$$',
    '',
    '```math',
    '\\alpha + \\beta',
    '```',
    '',
    '```python',
    'x = "$not_math$"',
    '```',
    '',
    'Inline `code $nope$` end',
  })

  -- On $a+b$ at 'b' (row 0, col 20)
  local f1 = extract.at_cursor({ bufnr = buf, row = 0, col = 20 })
  assert_true(f1 ~= nil, 'inline markdown extracted')
  assert_eq(f1.lang, 'latex')
  assert_eq(f1.display, false)
  assert_eq(f1.src, 'a+b')
  assert_eq(f1.cursor, 2)

  -- On \$5 (row 0, col 11) -> nil
  assert_nil(extract.at_cursor({ bufnr = buf, row = 0, col = 11 }), 'escaped \\$5 skipped')

  -- Inside $$ ... $$ (row 3, col 5)
  local f2 = extract.at_cursor({ bufnr = buf, row = 3, col = 5 })
  assert_true(f2 ~= nil, 'display markdown extracted')
  assert_eq(f2.display, true)
  assert_true(f2.src:find('\\frac{x}{y}', 1, true) ~= nil)

  -- Inside ```math (row 7, col 3)
  local f3 = extract.at_cursor({ bufnr = buf, row = 7, col = 3 })
  assert_true(f3 ~= nil, 'fenced ```math extracted')
  assert_eq(f3.display, true)
  assert_eq(f3.src, '\\alpha + \\beta')
  assert_eq(f3.cursor, 3)

  -- Inside ```python (row 11, col 8) -> nil
  assert_nil(extract.at_cursor({ bufnr = buf, row = 11, col = 8 }), 'fenced python code skipped')

  -- Inside `code $nope$` (row 14, col 14) -> nil
  assert_nil(extract.at_cursor({ bufnr = buf, row = 14, col = 14 }), 'inline backtick span skipped')

  vim.api.nvim_buf_delete(buf, { force = true })
end)

test('scanner handles LaTeX delimiters, comments, escapes, align/gather normalization, and unclosed math', function()
  local lines = {
    '% $commented_out$',
    'Inline \\(u+v\\) and \\\\$w^2$ and \\$9',
    '\\[',
    '  a + % \\] ignored in comment',
    '  b',
    '\\]',
    '\\begin{equation*}',
    '  E = mc^2',
    '\\end{equation*}',
    '\\begin{align}',
    '  x &= 1 \\\\',
    '  y &= 2',
    '\\end{align}',
    '\\begin{gather*}',
    '  p = q',
    '\\end{gather*}',
    '',
    'Half-typed $z + \\frac{1}{',
  }

  assert_nil(scanner.scan_lines(lines, 0, 5, { filetype = 'tex' }), 'LaTeX % comment skipped')

  local fp = scanner.scan_lines(lines, 1, 10, { filetype = 'tex' })
  assert_true(fp ~= nil, '\\(...\\) extracted')
  assert_eq(fp.display, false)
  assert_eq(fp.src, 'u+v')

  -- \\$w^2$ has even backslashes before $, so it IS real math!
  local fe = scanner.scan_lines(lines, 1, 24, { filetype = 'tex' })
  assert_true(fe ~= nil, 'even-backslash \\\\$w^2$ extracted')
  assert_eq(fe.src, 'w^2')

  -- \$9 has odd backslash, skipped
  assert_nil(scanner.scan_lines(lines, 1, 33, { filetype = 'tex' }), 'escaped \\$9 skipped')

  -- \[ ... \] ignoring % \] inside comment
  local fb = scanner.scan_lines(lines, 4, 2, { filetype = 'tex' })
  assert_true(fb ~= nil, '\\[...\\] extracted despite % \\] inside')
  assert_eq(fb.display, true)
  assert_true(fb.src:find('b', 1, true) ~= nil)

  -- equation* stripped
  local feq = scanner.scan_lines(lines, 7, 4, { filetype = 'tex' })
  assert_true(feq ~= nil, 'equation* extracted')
  assert_eq(feq.display, true)
  assert_true(feq.src:find('\\begin', 1, true) == nil, 'equation* wrapper stripped')
  assert_true(feq.src:find('E = mc^2', 1, true) ~= nil)

  -- align -> aligned, cursor offset preserved
  local fal = scanner.scan_lines(lines, 10, 4, { filetype = 'tex' })
  assert_true(fal ~= nil, 'align extracted')
  assert_eq(fal.display, true)
  assert_true(fal.src:sub(1, 15) == '\\begin{aligned}', 'align rewritten to aligned')
  assert_true(fal.src:sub(-13) == '\\end{aligned}', 'end align rewritten to aligned')
  assert_eq(fal.src:sub(fal.cursor + 1, fal.cursor + 1), '&', 'cursor offset accurately adjusted after align->aligned')

  -- gather* -> gathered
  local fga = scanner.scan_lines(lines, 14, 2, { filetype = 'tex' })
  assert_true(fga ~= nil, 'gather* extracted')
  assert_true(fga.src:find('\\begin{gathered}', 1, true) == 1)
  assert_true(fga.src:find('\\end{gathered}', 1, true) ~= nil)

  -- Half-typed unclosed $z + \frac{1}{
  local fun = scanner.scan_lines(lines, 17, 25, { filetype = 'tex' })
  assert_true(fun ~= nil, 'half-typed unclosed formula tolerated')
  assert_eq(fun.display, false)
  assert_eq(fun.src, 'z + \\frac{1}{')
  assert_eq(fun.cursor, 13)
end)

test('scanner extracts custom environment macros with TeX boundaries, comments, and escapes', function()
  local env_macros = {
    { open = '\\bea', close = '\\eea', env = 'eqnarray' },
    { open = '\\be', close = '\\ee', env = 'equation' },
  }
  local lines = {
    '\\bea\\label{eq:1}',
    ' V(\\varphi,\\sigma) &= x \\eea',
    '\\bea y',
    '% \\eea in comment ignored',
    'z \\eea',
    '% \\bea ignored \\eea',
    '\\\\bea escaped \\eea',
    '\\bea unclosed',
  }

  local amp_col = lines[2]:find('&', 1, true) - 1
  local f = scanner.scan_lines(lines, 1, amp_col, { filetype = 'tex', env_macros = env_macros })
  assert_true(f ~= nil, 'custom environment macro extracted')
  assert_eq(f.lang, 'latex')
  assert_eq(f.display, true)
  assert_eq(f.custom_env, true, 'custom_env marker set')
  assert_eq(f.src, '\\begin{align*}\\label{eq:1}\n V(\\varphi,\\sigma) &= x \\end{align*}')
  assert_eq(f.src:sub(f.cursor + 1, f.cursor + 1), '&', 'cursor offset lands on & in rewritten src')
  assert_eq(f.range[1], 0)
  assert_eq(f.range[2], 0)
  assert_eq(f.range[3], 1)
  assert_eq(f.range[4], #lines[2], 'range covers through the close macro')

  -- A close macro inside a % comment does not close the environment.
  local f_comment = scanner.scan_lines(lines, 4, 1, { filetype = 'tex', env_macros = env_macros })
  assert_true(f_comment ~= nil, 'commented-out close macro ignored')
  assert_eq(f_comment.src, '\\begin{align*} y\n% \\eea in comment ignored\nz \\end{align*}')

  -- Macros in comment-only lines never start an environment.
  assert_nil(scanner.scan_lines(lines, 5, 2, { filetype = 'tex', env_macros = env_macros }))
  assert_nil(scanner.scan_lines(lines, 6, 8, { filetype = 'tex', env_macros = env_macros }))

  -- Escaped \\bea is not a macro; an unclosed \bea is never returned.
  assert_nil(scanner.scan_lines(lines, 6, 12, { filetype = 'tex', env_macros = env_macros }))
  assert_nil(scanner.scan_lines(lines, 7, 6, { filetype = 'tex', env_macros = env_macros }))

  -- The short \be does not match the \bea inside the escaped line either, and a
  -- valid \be ... \ee pair uses the equation wrapper.
  local lines2 = { '\\be x \\ee' }
  local feq = scanner.scan_lines(lines2, 0, 4, { filetype = 'tex', env_macros = env_macros })
  assert_true(feq ~= nil)
  assert_eq(feq.src, '\\begin{equation} x \\end{equation}')
  assert_eq(feq.src:sub(feq.cursor + 1, feq.cursor + 1), 'x')
end)

test('scanner wraps two-level custom environment macros with an accurate cursor offset', function()
  local env_macros = {
    { open = '\\bea', close = '\\eea', env = 'equation', envs = { 'equation', 'aligned' } },
  }
  local lines = {
    '\\bea',
    ' a &= b \\eea',
  }
  local amp_col = lines[2]:find('&', 1, true) - 1
  local f = scanner.scan_lines(lines, 1, amp_col, { filetype = 'tex', env_macros = env_macros })
  assert_true(f ~= nil, 'two-level custom environment extracted')
  assert_eq(f.custom_env, true)
  assert_eq(f.src, '\\begin{equation}\\begin{aligned}\n a &= b \\end{aligned}\\end{equation}')
  assert_eq(f.src:sub(f.cursor + 1, f.cursor + 1), '&', 'cursor maps into the nested wrapper')
  assert_eq(f.cursor_offset, f.cursor)
  assert_eq(f.range[1], 0)
  assert_eq(f.range[3], 1)
  assert_eq(f.range[4], #lines[2])
end)

test('scanner handles Typst inline/display, comments, strings, raw spans, and unclosed math', function()
  local lines = {
    '// $in_line_comment$',
    '/* outer /* $nested_comment$ */ still comment $x$ */',
    'let s = "$in_string$"',
    'raw `$in_raw$` and escaped \\$5',
    'inline $a+b$ and block $ x + y $ end',
    '',
    'typing $ f(x) + ',
  }

  assert_nil(scanner.scan_lines(lines, 0, 6, { filetype = 'typst' }), 'Typst // comment skipped')
  assert_nil(scanner.scan_lines(lines, 1, 15, { filetype = 'typst' }), 'Typst nested /* */ comment skipped')
  assert_nil(scanner.scan_lines(lines, 1, 47, { filetype = 'typst' }), 'Typst outer /* */ comment skipped')
  assert_nil(scanner.scan_lines(lines, 2, 12, { filetype = 'typst' }), 'Typst string literal skipped')
  assert_nil(scanner.scan_lines(lines, 3, 8, { filetype = 'typst' }), 'Typst raw span skipped')
  assert_nil(scanner.scan_lines(lines, 3, 28, { filetype = 'typst' }), 'Typst escaped \\$ skipped')

  local ti = scanner.scan_lines(lines, 4, 9, { filetype = 'typst' })
  assert_true(ti ~= nil, 'Typst inline $a+b$ extracted')
  assert_eq(ti.lang, 'typst')
  assert_eq(ti.display, false)
  assert_eq(ti.src, 'a+b')
  assert_eq(ti.cursor, 1)

  local td = scanner.scan_lines(lines, 4, 26, { filetype = 'typst' })
  assert_true(td ~= nil, 'Typst display $ x + y $ extracted')
  assert_eq(td.lang, 'typst')
  assert_eq(td.display, true)
  assert_eq(td.src, ' x + y ')

  local tu = scanner.scan_lines(lines, 6, 15, { filetype = 'typst' })
  assert_true(tu ~= nil, 'Typst unclosed display math tolerated')
  assert_eq(tu.display, true)
  assert_eq(tu.src, ' f(x) + ')
end)

-- ---------------------------------------------------------------------------
-- 2. Cursor Snapping & Placeholder Injection
-- ---------------------------------------------------------------------------
test('cursor snaps safely in LaTeX across all lexical hazards and injects \\mathpeekcursor ', function()
  -- Middle of control word \alpha -> before \alpha or after \alpha
  local s1 = cursor.inject('\\alpha + b', 3, 'latex')
  assert_true(
    s1 == '\\mathpeekcursor \\alpha + b' or s1 == '\\alpha\\mathpeekcursor  + b',
    'control word snapped: ' .. s1
  )

  -- Between command and argument \frac|{a}{b} -> must NOT break \frac
  local s2 = cursor.inject('\\frac{a}{b}', 5, 'latex')
  assert_eq(s2, '\\mathpeekcursor \\frac{a}{b}', '\\frac|{a}{b} snaps before \\frac')

  -- Between args \frac{a}|{b} -> snaps after {b}
  local s3 = cursor.inject('\\frac{a}{b}', 8, 'latex')
  assert_eq(s3, '\\frac{a}{b}\\mathpeekcursor ', '\\frac{a}|{b} snaps after {b}')

  -- Inside arg \frac{|a}{b} -> safe inside {a}!
  local s4 = cursor.inject('\\frac{a}{b}', 6, 'latex')
  assert_eq(s4, '\\frac{\\mathpeekcursor a}{b}', 'inside {a} remains inside')

  -- Base vs ^/_ : a|^2 must NOT put cursor between a and ^2
  local s5 = cursor.inject('a^2', 1, 'latex')
  assert_eq(s5, '\\mathpeekcursor a^2', 'a|^2 snaps before a')

  -- ^/_ vs script : a^|2 must NOT put cursor between ^ and 2
  local s6 = cursor.inject('a^2', 2, 'latex')
  assert_eq(s6, 'a^2\\mathpeekcursor ', 'a^|2 snaps after 2')

  -- \begin{aligned}...\end{aligned} env name interior
  local s7 = cursor.inject('\\begin{aligned}x\\end{aligned}', 10, 'latex')
  assert_true(s7:find('\\begin{aligned}', 1, true) ~= nil, '\\begin{aligned} env name intact: ' .. s7)

  -- \left|( and \right|)
  local s8 = cursor.inject('\\left( x \\right)', 5, 'latex')
  assert_eq(s8, '\\left(\\mathpeekcursor  x \\right)', '\\left|( snaps after (')

  local s9 = cursor.inject('\\left( x \\right)', 15, 'latex')
  assert_eq(s9, '\\left( x \\right)\\mathpeekcursor ', '\\right|) snaps after )')

  -- UTF-8 multi-byte safety: 'α' is 2 bytes (0xCE 0xB1); offset 1 is mid-char
  local _, safe_utf = cursor.inject('α+b', 1, 'latex')
  assert_true(safe_utf == 0 or safe_utf == 2, 'never splits UTF-8 codepoint')
end)

test('cursor snaps safely in Typst and injects #mathpeek-cursor;', function()
  local s1 = cursor.inject('alpha + b', 2, 'typst')
  assert_eq(s1, '#mathpeek-cursor;alpha + b', 'Typst ident middle snaps')

  local s2 = cursor.inject('frac(a, b)', 4, 'typst')
  assert_eq(s2, '#mathpeek-cursor;frac(a, b)', 'Typst func|(args) snaps before func')

  local s3 = cursor.inject('math.bold(x)', 5, 'typst')
  assert_eq(s3, '#mathpeek-cursor;math.bold(x)', 'Typst dotted field access snaps')

  local s4 = cursor.inject('a^2', 1, 'typst')
  assert_eq(s4, '#mathpeek-cursor;a^2', 'Typst a|^2 snaps before a')

  local s5 = cursor.inject('a^2', 2, 'typst')
  assert_eq(s5, 'a^2#mathpeek-cursor;', 'Typst a^|2 snaps after 2')

  local s6 = cursor.inject('"hello"', 3, 'typst')
  assert_true(s6 == '#mathpeek-cursor;"hello"' or s6 == '"hello"#mathpeek-cursor;', 'Typst string literal snaps')
end)

-- ---------------------------------------------------------------------------
-- 3. TeX Token-level Macro Expander & Caching
-- ---------------------------------------------------------------------------
test(
  'macro expands nested braces, optional default args, \\def, \\DeclareMathOperator, and preserves cursor',
  function()
    macro._reset()
    local preamble_tex = [[
    \newcommand{\R}{\mathbb{R}}
    \newcommand{\vb}[1]{\mathbf{#1}}
    \newcommand{\deriv}[2][x]{\frac{d #2}{d #1}}
    \providecommand{\R}{\mathcal{R}}
    \renewcommand{\vec}[1]{\overrightarrow{#1}}
    \def\pair#1#2{\langle #1, #2 \rangle}
    \DeclareMathOperator{\argmax}{arg\,max}
    \DeclareMathOperator*{\argmin}{arg\,min}
  ]]
    local defs = macro.parse_definitions(preamble_tex)

    -- Nested braces must NOT be truncated (impossible with naive regex)
    local injected1 = cursor.inject('\\vb{\\frac{a}{b} + {c}}', 11, 'latex') -- cursor inside {a} -> after 'a'
    local out1, err1 = macro.expand(injected1, defs)
    assert_nil(err1)
    assert_eq(out1, '\\mathbf{\\frac{a\\mathpeekcursor }{b} + {c}}', 'nested braces + cursor passthrough')

    -- Optional default parameter omitted vs provided (including nested braces inside [...])
    local out2, err2 = macro.expand('\\deriv{y}', defs)
    assert_nil(err2)
    assert_eq(out2, '\\frac{d y}{d x}')

    local out3, err3 = macro.expand('\\deriv[\\frac{1}{t}]{y}', defs)
    assert_nil(err3)
    assert_eq(out3, '\\frac{d y}{d \\frac{1}{t}}')

    -- \providecommand did NOT overwrite \R; \renewcommand overwrote \vec
    local out4, err4 = macro.expand('\\R + \\vec{u}', defs)
    assert_nil(err4)
    assert_eq(out4, '\\mathbb{R} + \\overrightarrow{u}')

    -- \def with #1#2
    local out5, err5 = macro.expand('\\pair{x}{y}', defs)
    assert_nil(err5)
    assert_eq(out5, '\\langle x, y \\rangle')

    -- \DeclareMathOperator and * variant
    local out6, err6 = macro.expand('\\argmax_x + \\argmin_y', defs)
    assert_nil(err6)
    assert_eq(out6, '\\operatorname{arg\\,max}_x + \\operatorname*{arg\\,min}_y')
  end
)

test('macro recursion depth (16) and token budget (20000) abort safely with convert error', function()
  local defs_rec = macro.parse_definitions([[
    \newcommand{\ping}{\pong}
    \newcommand{\pong}{\ping}
  ]])
  local out_rec, err_rec = macro.expand('\\ping', defs_rec)
  assert_nil(out_rec)
  assert_true(err_rec ~= nil and err_rec.kind == 'convert', 'mutual recursion returns convert error')

  local defs_blowup = macro.parse_definitions([[
    \newcommand{\dup}[1]{#1#1}
  ]])
  -- 2^15 = 32768 > 20000 tokens within depth <= 16
  local expr =
    '\\dup{\\dup{\\dup{\\dup{\\dup{\\dup{\\dup{\\dup{\\dup{\\dup{\\dup{\\dup{\\dup{\\dup{\\dup{x}}}}}}}}}}}}}}}'
  local out_tok, err_tok = macro.expand(expr, defs_blowup)
  assert_nil(out_tok)
  assert_true(err_tok ~= nil and err_tok.kind == 'convert', 'token budget exceeded returns convert error')
end)

test('macro collects from markdown math blocks, config.macros, macro_files (mtime cached), and extra_macros', function()
  macro._reset()
  local tmp_dir = ROOT .. '/.tmp-test-phase2'
  vim.fn.mkdir(tmp_dir, 'p')
  local macro_file = tmp_dir .. '/defs.tex'
  local f = assert(io.open(macro_file, 'w'))
  f:write('\\newcommand{\\FromFile}{\\mathcal{F}}\n\\newcommand{\\OverrideMe}{old}\n')
  f:close()

  local md_buf = make_buf('markdown', {
    '$$',
    '\\newcommand{\\LocalMd}{\\mathbb{M}}',
    '$$',
    '',
    'Use $\\LocalMd + \\FromFile + \\FromCfg + \\FromTexlab + \\OverrideMe$',
  })

  macro.set_extra_macros(md_buf, {
    ['\\FromTexlab'] = '\\mathbb{T}',
    ['\\OverrideMe'] = 'from_texlab',
  })

  local ok_run, run_err = pcall(function()
    local collected = macro.collect(md_buf, {
      macro_files = { macro_file },
      macros = {
        ['\\FromCfg'] = '\\mathbb{C}',
        ['\\OverrideMe'] = 'from_cfg',
      },
    })
    local out, exp_err = macro.expand('\\LocalMd + \\FromFile + \\FromCfg + \\FromTexlab + \\OverrideMe', collected)
    assert_nil(exp_err)
    assert_eq(out, '\\mathbb{M} + \\mathcal{F} + \\mathbb{C} + \\mathbb{T} + from_cfg')

    -- Clear buffer removes extra + buf cache
    macro.clear_buffer(md_buf)
    local after_clear = macro.collect(md_buf, {})
    assert_nil(after_clear['\\FromTexlab'])
  end)

  vim.api.nvim_buf_delete(md_buf, { force = true })
  vim.fn.delete(tmp_dir, 'rf')
  assert_true(ok_run, tostring(run_err))
end)

test('macro auto-discovers same-dir .sty fallback without macro_files', function()
  macro._reset()
  local tmp_dir = ROOT .. '/.tmp-test-macro-sty'
  vim.fn.delete(tmp_dir, 'rf')
  vim.fn.mkdir(tmp_dir, 'p')
  local f = assert(io.open(tmp_dir .. '/local.sty', 'w'))
  f:write(
    '\\newcommand{\\FromSty}{\\mathbb{S}}\n'
      .. '\\newcommand{\\bea}{\\begin{equation}\\begin{aligned}}\n'
      .. '\\newcommand{\\eea}{\\end{aligned}\\end{equation}}\n'
  )
  f:close()
  local main_f = assert(io.open(tmp_dir .. '/main.tex', 'w'))
  main_f:write('\\documentclass{article}\n')
  main_f:close()

  local buf = make_buf('tex', {
    '\\documentclass{article}',
    '\\bea',
    ' a &= b \\eea',
  })
  vim.api.nvim_buf_set_name(buf, tmp_dir .. '/main.tex')
  local ok, err = pcall(function()
    local collected = macro.collect(buf, {})
    local out, exp_err = macro.expand('\\FromSty', collected)
    assert_nil(exp_err)
    assert_eq(out, '\\mathbb{S}', 'same-dir .sty fallback macro discovered')

    local found = nil
    for _, spec in ipairs(macro.extract_env_macros(collected)) do
      if spec.open == '\\bea' then
        found = spec
      end
    end
    assert_true(found ~= nil, 'two-level env pair extracted from .sty')
    assert_eq(found.close, '\\eea')
    assert_eq(found.env, 'equation')
    assert_eq(found.envs[2], 'aligned')
  end)

  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  vim.fn.delete(tmp_dir, 'rf')
  assert_true(ok, tostring(err))
end)

test('macro discovery cache reuses defs on the same changedtick and clear_buffer drops it', function()
  macro._reset()
  local tmp_dir = ROOT .. '/.tmp-test-macro-discovery-cache'
  vim.fn.delete(tmp_dir, 'rf')
  vim.fn.mkdir(tmp_dir, 'p')
  local f = assert(io.open(tmp_dir .. '/local.sty', 'w'))
  f:write('\\newcommand{\\FromSty}{\\mathbb{S}}\n')
  f:close()
  local main_f = assert(io.open(tmp_dir .. '/main.tex', 'w'))
  main_f:write('\\documentclass{article}\n')
  main_f:close()

  local buf = make_buf('tex', {
    '\\documentclass{article}',
    '$\\FromSty$',
  })
  vim.api.nvim_buf_set_name(buf, tmp_dir .. '/main.tex')

  local orig_scandir = vim.uv.fs_scandir
  local scans = 0
  vim.uv.fs_scandir = function(...)
    scans = scans + 1
    return orig_scandir(...)
  end

  local ok, err = pcall(function()
    local collected1 = macro.collect(buf, {})
    local out1, exp_err1 = macro.expand('\\FromSty', collected1)
    assert_nil(exp_err1)
    assert_eq(out1, '\\mathbb{S}', 'first discovery reads the .sty file')
    local scans_after_first = scans
    assert_true(scans_after_first > 0, 'first discovery scans directories')

    -- Same changedtick + buffer name + dirs: the second collect must hit the
    -- short-lived discovery cache without calling fs_scandir again.
    local collected2 = macro.collect(buf, {})
    local out2, exp_err2 = macro.expand('\\FromSty', collected2)
    assert_nil(exp_err2)
    assert_eq(out2, '\\mathbb{S}', 'cached discovery still expands the macro')
    assert_eq(scans, scans_after_first, 'same changedtick reuses cached local discovery')

    -- Editing the buffer bumps changedtick and must trigger a fresh scan.
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '\\documentclass{article}', '$\\FromSty$', 'edited' })
    macro.collect(buf, {})
    assert_true(scans > scans_after_first, 'changedtick invalidates the discovery cache')

    -- clear_buffer must drop the discovery cache so the next collect rescans.
    local scans_before_clear = scans
    macro.clear_buffer(buf)
    macro.collect(buf, {})
    assert_true(scans > scans_before_clear, 'clear_buffer drops the discovery cache')
  end)

  vim.uv.fs_scandir = orig_scandir
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  vim.fn.delete(tmp_dir, 'rf')
  assert_true(ok, tostring(err))
end)

test('macro preamble \\usepackage skips missing system packages and reads local .sty', function()
  macro._reset()
  local tmp_dir = ROOT .. '/.tmp-test-macro-usepackage'
  vim.fn.delete(tmp_dir, 'rf')
  vim.fn.mkdir(tmp_dir, 'p')
  -- Saturate the same-dir .sty fallback cap with alphabetically earlier files so
  -- only preamble \usepackage resolution can load mydefs.sty.
  for i = 1, 10 do
    local filler = assert(io.open(string.format('%s/a%02d.sty', tmp_dir, i), 'w'))
    filler:write('% filler\n')
    filler:close()
  end
  local f = assert(io.open(tmp_dir .. '/mydefs.sty', 'w'))
  f:write('\\newcommand{\\FromPkg}{\\mathfrak{g}}\n')
  f:close()
  local main_f = assert(io.open(tmp_dir .. '/main.tex', 'w'))
  main_f:write('\\documentclass{article}\n')
  main_f:close()

  local buf = make_buf('tex', {
    '\\documentclass{article}',
    '\\usepackage{amsmath,mydefs}',
    '\\begin{document}',
    '\\end{document}',
  })
  vim.api.nvim_buf_set_name(buf, tmp_dir .. '/main.tex')
  local ok, err = pcall(function()
    local collected = macro.collect(buf, {})
    local out, exp_err = macro.expand('\\FromPkg', collected)
    assert_nil(exp_err)
    assert_eq(out, '\\mathfrak{g}', 'local package .sty loaded via \\usepackage')
    assert_nil(collected['\\amsmath'], 'missing system package is skipped')
  end)

  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  vim.fn.delete(tmp_dir, 'rf')
  assert_true(ok, tostring(err))
end)

test('macro follows recursive \\input references and breaks include cycles', function()
  macro._reset()
  local tmp_dir = ROOT .. '/.tmp-test-macro-input'
  vim.fn.delete(tmp_dir, 'rf')
  vim.fn.mkdir(tmp_dir .. '/defs', 'p')
  local function write(path, content)
    local f = assert(io.open(path, 'w'))
    f:write(content)
    f:close()
  end
  write(tmp_dir .. '/defs/a.tex', '\\newcommand{\\FromA}{\\alpha}\n\\input{defs/b}\n')
  write(tmp_dir .. '/defs/b.tex', '\\newcommand{\\FromB}{\\beta}\n\\input{defs/a}\n')
  write(tmp_dir .. '/main.tex', '\\documentclass{article}\n')

  local buf = make_buf('tex', {
    '\\documentclass{article}',
    '\\input{defs/a}',
    '\\begin{document}',
    '\\end{document}',
  })
  vim.api.nvim_buf_set_name(buf, tmp_dir .. '/main.tex')
  local ok, err = pcall(function()
    local collected = macro.collect(buf, {})
    local out, exp_err = macro.expand('\\FromA + \\FromB', collected)
    assert_nil(exp_err)
    assert_eq(out, '\\alpha + \\beta', 'recursive \\input definitions loaded once')
  end)

  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  vim.fn.delete(tmp_dir, 'rf')
  assert_true(ok, tostring(err))
end)

test('macro discovers a parent main file preamble when the buffer has no documentclass', function()
  macro._reset()
  local tmp_dir = ROOT .. '/.tmp-test-macro-main'
  vim.fn.delete(tmp_dir, 'rf')
  vim.fn.mkdir(tmp_dir .. '/chapters', 'p')
  local function write(path, content)
    local f = assert(io.open(path, 'w'))
    f:write(content)
    f:close()
  end
  write(tmp_dir .. '/main.tex', '\\documentclass{article}\n\\usepackage{amsmath,pkgs/myshared}\n')
  vim.fn.mkdir(tmp_dir .. '/pkgs', 'p')
  write(tmp_dir .. '/pkgs/myshared.sty', '\\newcommand{\\FromMainPkg}{\\mathcal{M}}\n')
  write(tmp_dir .. '/chapters/body.tex', '\\newcommand{\\FromBufInput}{\\eta}\n')
  write(tmp_dir .. '/chapters/ch.tex', 'text\n')

  local buf = make_buf('tex', {
    '\\input{chapters/body}',
    'text',
  })
  vim.api.nvim_buf_set_name(buf, tmp_dir .. '/chapters/ch.tex')
  local ok, err = pcall(function()
    local collected = macro.collect(buf, {})
    local out, exp_err = macro.expand('\\FromMainPkg + \\FromBufInput', collected)
    assert_nil(exp_err)
    assert_eq(out, '\\mathcal{M} + \\eta', 'main preamble package and buffer input discovered')
  end)

  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  vim.fn.delete(tmp_dir, 'rf')
  assert_true(ok, tostring(err))
end)

test('macro extracts outer-braced, two-level, and \\DeclareRobustCommand environment macros', function()
  macro._reset()
  local defs = macro.parse_definitions([[
    \newcommand{\bea}{\begin{equation}\begin{aligned}}
    \newcommand{\eea}{\end{aligned}\end{equation}}
    \newcommand{\bal}{{\begin{align}}}
    \newcommand{\eal}{{\end{align}}}
    \DeclareRobustCommand{\bga}{\begin{gather}}
    \DeclareRobustCommand*{\ega}{\end{gather}}
    \DeclareRobustCommand*{\robust}[1]{\mathbf{#1}}
  ]])
  local out, exp_err = macro.expand('\\robust{x}', defs)
  assert_nil(exp_err)
  assert_eq(out, '\\mathbf{x}', '\\DeclareRobustCommand* definition reused by expander')

  local by_open = {}
  for _, spec in ipairs(macro.extract_env_macros(defs)) do
    by_open[spec.open] = spec
  end
  assert_true(by_open['\\bea'] ~= nil, 'two-level opener extracted')
  assert_eq(by_open['\\bea'].close, '\\eea')
  assert_eq(by_open['\\bea'].env, 'equation')
  assert_eq(by_open['\\bea'].envs[1], 'equation')
  assert_eq(by_open['\\bea'].envs[2], 'aligned')
  assert_true(by_open['\\bal'] ~= nil, 'outer-braced env body extracted')
  assert_eq(by_open['\\bal'].close, '\\eal')
  assert_eq(by_open['\\bal'].env, 'align')
  assert_true(by_open['\\bga'] ~= nil, '\\DeclareRobustCommand env pair extracted')
  assert_eq(by_open['\\bga'].close, '\\ega')
  assert_eq(by_open['\\bga'].env, 'gather')

  local mismatched = macro.extract_env_macros({
    ['\\b'] = '\\begin{equation}\\begin{aligned}',
    ['\\e'] = '\\end{equation}\\end{aligned}',
  })
  assert_eq(#mismatched, 0, 'reversed two-level end chain is not paired')
  local nonmath = macro.extract_env_macros({
    ['\\b'] = '\\begin{equation}\\begin{pmatrix}',
    ['\\e'] = '\\end{pmatrix}\\end{equation}',
  })
  assert_eq(#nonmath, 0, 'both environments must be in the math whitelist')
end)

-- ---------------------------------------------------------------------------
-- 4. Typst Preamble & Root Detection
-- ---------------------------------------------------------------------------
test('typst collects top-level #let/#import before formula in order and finds root', function()
  local lines = {
    '#import "defs.typ": *',
    '// #let ignored_comment = 1',
    '/* #let ignored_block = 2 */',
    '#let vb(x) = math.bold(',
    '  math.upright(x)',
    ')',
    '#let f(a, b) = {',
    '  let inner = a + b',
    '  inner',
    '}',
    'Text with $#let not_top_level = 1$ inline',
    '',
    '$ vb(x) + f(1, 2) $',
    '',
    '#let after_formula = 99',
  }

  local pre = typst.collect_preamble_from_lines(lines, 12, 0)
  local expected = table.concat({
    '#import "defs.typ": *',
    '#let vb(x) = math.bold(\n  math.upright(x)\n)',
    '#let f(a, b) = {\n  let inner = a + b\n  inner\n}',
  }, '\n')
  assert_eq(pre, expected)

  -- Root detection with real directory inside workspace
  local tmp_root = ROOT .. '/.tmp-test-typst'
  local sub_dir = tmp_root .. '/chapters/sec1'
  vim.fn.mkdir(sub_dir, 'p')
  local toml = assert(io.open(tmp_root .. '/typst.toml', 'w'))
  toml:write('[package]\nname = "notes"\n')
  toml:close()

  local found = typst.find_root(nil, { path = sub_dir .. '/note.typ' })
  assert_eq(found, tmp_root)

  vim.fn.delete(tmp_root, 'rf')
end)

-- ---------------------------------------------------------------------------
-- 5. Controller 5-State Machine, Commands, Debounce, WinScrolled, PUM
-- ---------------------------------------------------------------------------
local function setup_controller_harness(extra)
  extra = extra or {}
  window.close()
  img._reset()
  measure._reset()
  macro._reset()

  local png_b64 = vim.base64.encode(make_fake_png(80, 40))
  local rpc_calls = {}
  local move_calls = {}
  local deleted_ids = {}
  local next_img_id = 100
  local pum_state = 0
  local mode_state = 'n'
  local force_error = nil

  local orig_ui = vim.ui
  vim.ui = {
    img = {
      set = function(arg1, opts)
        if type(arg1) == 'number' then
          table.insert(move_calls, { id = arg1, opts = opts })
          return arg1
        end
        next_img_id = next_img_id + 1
        return next_img_id
      end,
      del = function(id)
        table.insert(deleted_ids, id)
      end,
    },
  }

  local cfg = vim.tbl_deep_extend('force', {
    filetypes = { 'markdown', 'tex', 'plaintex', 'latex', 'typst' },
    modes = { 'n', 'i' },
    debounce_ms = 35,
    scale = 1.0,
    max_size = { 80, 24 },
    border = 'rounded',
    macros = {},
    macro_files = {},
    default_cell_px = { 10, 20 },
  }, extra.config or {})

  controller._reset({
    pumvisible_fn = function()
      return pum_state
    end,
    mode_fn = function()
      return mode_state
    end,
    render_fn = function(req, cb)
      table.insert(rpc_calls, req)
      vim.schedule(function()
        if force_error then
          cb(force_error, nil)
        else
          cb(nil, { type = 'render', id = #rpc_calls, ok = true, png = png_b64, w = 80, h = 40 })
        end
      end)
    end,
    config = cfg,
  })

  return {
    rpc_calls = rpc_calls,
    move_calls = move_calls,
    deleted_ids = deleted_ids,
    set_pum = function(v)
      pum_state = v
    end,
    set_mode = function(m)
      mode_state = m
    end,
    set_error = function(e)
      force_error = e
    end,
    teardown = function()
      controller.disable()
      controller._reset({})
      vim.ui = orig_ui
    end,
  }
end

test('controller state machine: Hidden -> Pending -> Shown -> Stale -> Shown -> Hidden, plus ErrorText', function()
  local h = setup_controller_harness()
  local buf = make_buf('tex', {
    '\\newcommand{\\vb}[1]{\\mathbf{#1}}',
    'Outside text',
    'Formula $\\vb{x+y}$ end',
  })
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { 2, 0 }) -- Outside text

  controller.enable()
  assert_eq(controller.get_state(), 'Hidden', 'starts Hidden outside formula')

  -- Enter formula -> immediate Pending -> Shown
  vim.api.nvim_win_set_cursor(0, { 3, 15 }) -- inside \vb{x+|y}
  controller.update({ cursor_row = 3, cursor_col = 15 })
  assert_eq(controller.get_state(), 'Pending', 'transitions to Pending while RPC in-flight')

  vim.wait(200, function()
    return controller.get_state() == 'Shown'
  end, 5)
  assert_eq(controller.get_state(), 'Shown', 'transitions to Shown on ok response')
  assert_eq(#h.rpc_calls, 1)
  assert_eq(h.rpc_calls[1].source, '\\mathbf{x+\\mathpeekcursor y}', 'cursor injected before macro expansion')
  local first_img_id = img.current_id()
  assert_true(first_img_id ~= nil and window.is_open())

  -- Subsequent compile error -> Shown -> Stale (preserves existing image + DiagnosticWarn)
  h.set_error({ kind = 'compile', message = 'unexpected token' })
  vim.api.nvim_win_set_cursor(0, { 3, 16 })
  controller.update({ cursor_row = 3, cursor_col = 16 })
  vim.wait(200, function()
    return controller.get_state() == 'Stale'
  end, 5)
  assert_eq(controller.get_state(), 'Stale', 'transitions to Stale on failure with existing frame')
  assert_eq(img.current_id(), first_img_id, 'image preserved in Stale state')
  assert_eq(#h.deleted_ids, 0, 'old image NOT deleted in Stale')
  assert_eq(vim.wo[window.winid()].winhighlight, 'FloatBorder:DiagnosticWarn')

  -- Recover -> Stale -> Shown
  h.set_error(nil)
  vim.api.nvim_win_set_cursor(0, { 3, 13 })
  controller.update({ cursor_row = 3, cursor_col = 14 })
  vim.wait(200, function()
    return controller.get_state() == 'Shown'
  end, 5)
  assert_eq(controller.get_state(), 'Shown', 'recovers from Stale to Shown')
  assert_eq(vim.wo[window.winid()].winhighlight, '', 'DiagnosticWarn cleared')

  -- WinScrolled with unchanged formula/cursor -> img.move() with ZERO additional RPC!
  local rpc_before_scroll = #h.rpc_calls
  controller.on_win_scrolled({ cursor_row = 6, cursor_col = 14 })
  assert_eq(#h.rpc_calls, rpc_before_scroll, 'WinScrolled pure move makes zero RPC calls')
  assert_eq(#h.move_calls, 1, 'WinScrolled calls img.move()')

  -- PUM appears -> immediately Hidden
  h.set_pum(1)
  controller.update()
  assert_eq(controller.get_state(), 'Hidden', 'pumvisible() == 1 hides preview')
  assert_nil(img.current_id())
  assert_true(not window.is_open())

  -- First-frame failure -> Hidden -> Pending -> ErrorText -> Shown
  -- Move to an uncached position ({3, 16}, previously failed so not in LRU cache)
  h.set_pum(0)
  h.set_error({ kind = 'compile', message = 'first frame broken' })
  vim.api.nvim_win_set_cursor(0, { 3, 16 })
  controller.update({ cursor_row = 3, cursor_col = 17 })
  vim.wait(200, function()
    return controller.get_state() == 'ErrorText'
  end, 5)
  assert_eq(controller.get_state(), 'ErrorText', 'first-frame error opens ErrorText float')
  assert_nil(img.current_id())
  assert_true(window.is_open())

  h.set_error(nil)
  controller.update({ cursor_row = 3, cursor_col = 14 })
  vim.wait(200, function()
    return controller.get_state() == 'Shown'
  end, 5)
  assert_eq(controller.get_state(), 'Shown', 'recovers from ErrorText to Shown')

  -- Leaving formula -> Hidden
  vim.api.nvim_win_set_cursor(0, { 2, 2 })
  controller.update()
  assert_eq(controller.get_state(), 'Hidden')

  vim.api.nvim_buf_delete(buf, { force = true })
  h.teardown()
end)

test(
  'controller TextChangedI debounces trailing edge and :MathpeekEnable/:MathpeekDisable/:MathpeekToggle manage augroup',
  function()
    local h = setup_controller_harness()
    local buf = make_buf('markdown', { 'Inline $x+1$ here' })
    vim.api.nvim_win_set_buf(0, buf)
    vim.api.nvim_win_set_cursor(0, { 1, 8 })

    controller.enable()
    -- Wait for first-entry immediate render
    vim.wait(200, function()
      return controller.get_state() == 'Shown'
    end, 5)
    assert_eq(#h.rpc_calls, 1)

    -- Rapid debounced edits should coalesce into 1 RPC call
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { 'Inline $x+12$ here' })
    controller.schedule_debounced_update({ cursor_row = 1, cursor_col = 9 })
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { 'Inline $x+123$ here' })
    controller.schedule_debounced_update({ cursor_row = 1, cursor_col = 10 })
    assert_eq(#h.rpc_calls, 1, 'debounced calls did not fire immediately')

    vim.wait(200, function()
      return #h.rpc_calls == 2
    end, 5)
    assert_eq(#h.rpc_calls, 2, 'coalesced into single RPC after debounce_ms')
    assert_true(h.rpc_calls[2].source:find('x%+123', 1, false) ~= nil)

    h.teardown()

    -- Verify plugin commands :MathpeekEnable / :MathpeekDisable / :MathpeekToggle
    local orig_has = vim.fn.has
    vim.fn.has = function(feat)
      if feat == 'nvim-0.13' then
        return 1
      end
      return orig_has(feat)
    end
    vim.g.loaded_mathpeek = nil
    dofile(ROOT .. '/plugin/mathpeek.lua')
    vim.fn.has = orig_has

    mathpeek.setup({ enabled = false, default_cell_px = { 10, 20 } })
    assert_eq(mathpeek.is_enabled(), false)

    vim.cmd('MathpeekEnable')
    assert_eq(mathpeek.is_enabled(), true)
    local aus = vim.api.nvim_get_autocmds({ group = 'mathpeek' })
    assert_true(#aus >= 5, 'mathpeek augroup registered on :MathpeekEnable')

    vim.cmd('MathpeekDisable')
    assert_eq(mathpeek.is_enabled(), false)
    local ok_au = pcall(vim.api.nvim_get_autocmds, { group = 'mathpeek' })
    assert_eq(ok_au, false, 'mathpeek augroup deleted on :MathpeekDisable')

    vim.cmd('MathpeekToggle')
    assert_eq(mathpeek.is_enabled(), true)
    vim.cmd('MathpeekToggle')
    assert_eq(mathpeek.is_enabled(), false)

    vim.api.nvim_buf_delete(buf, { force = true })
  end
)

test('controller keeps Hidden and skips render for an empty formula', function()
  local h = setup_controller_harness()
  local buf = make_buf('markdown', { '$$', '$$' })
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { 1, 2 })

  controller.enable()
  controller.update({ cursor_row = 1, cursor_col = 2 })
  vim.wait(100, function()
    return false
  end, 5)

  assert_eq(controller.get_state(), 'Hidden', 'empty formula stays Hidden')
  assert_eq(#h.rpc_calls, 0, 'empty formula never triggers a render request')
  assert_nil(img.current_id(), 'no image is shown for an empty formula')

  h.teardown()
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test('controller passes custom environment macros from the LaTeX preamble to extraction', function()
  local h = setup_controller_harness()
  local buf = make_buf('latex', {
    '\\newcommand{\\bea}{\\begin{eqnarray}}',
    '\\newcommand{\\eea}{\\end{eqnarray}}',
    '\\bea\\label{eq:1}',
    ' V(\\varphi,\\sigma) &= x \\eea',
  })
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { 4, 10 })

  controller.enable()
  vim.wait(200, function()
    return controller.get_state() == 'Shown'
  end, 5)
  assert_eq(controller.get_state(), 'Shown', 'custom environment formula renders')
  assert_eq(#h.rpc_calls, 1)
  local req_src = h.rpc_calls[1].source
  assert_true(req_src:find('\\begin{align*}', 1, true) == 1, 'request source uses canonical align* wrapper')
  assert_true(req_src:find('\\label{eq:1}', 1, true) ~= nil, 'label preserved in request source')
  assert_true(req_src:find('\\mathpeekcursor', 1, true) ~= nil, 'cursor placeholder preserved')

  h.teardown()
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test('controller ColorScheme clears cache and immediately redraws a visible frame', function()
  local h = setup_controller_harness()
  local buf = make_buf('markdown', { 'Text $a+b$ end' })
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { 1, 7 })

  controller.enable()
  vim.wait(200, function()
    return controller.get_state() == 'Shown'
  end, 5)
  assert_eq(controller.get_state(), 'Shown')
  assert_eq(#h.rpc_calls, 1)

  -- A visible frame must be repainted with the new colors right away:
  -- waiting for the next CursorMoved would leave stale fg in the terminal.
  vim.api.nvim_exec_autocmds('ColorScheme', {})
  assert_eq(#h.rpc_calls, 2, 'ColorScheme triggers an immediate redraw')
  vim.wait(200, function()
    return controller.get_state() == 'Shown'
  end, 5)
  assert_eq(controller.get_state(), 'Shown')

  -- While Hidden there is nothing to repaint and no RPC may be issued
  controller.hide()
  assert_eq(controller.get_state(), 'Hidden')
  local before = #h.rpc_calls
  vim.api.nvim_exec_autocmds('ColorScheme', {})
  vim.wait(100, function()
    return false
  end, 5)
  assert_eq(#h.rpc_calls, before, 'no redraw while Hidden')
  assert_eq(controller.get_state(), 'Hidden')

  controller.disable()
  vim.api.nvim_buf_delete(buf, { force = true })
  h.teardown()
end)

test('controller CursorMovedI does not swallow insert-mode arrow moves during debounce', function()
  local h = setup_controller_harness()
  local buf = make_buf('markdown', { 'Inline $x+12$ here' })
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { 1, 9 })

  controller.enable()
  vim.wait(200, function()
    return controller.get_state() == 'Shown'
  end, 5)
  local base = #h.rpc_calls

  -- A typed character arms the debounce and records the post-insert position
  vim.api.nvim_buf_set_lines(buf, 0, 1, false, { 'Inline $x+123$ here' })
  vim.api.nvim_exec_autocmds('TextChangedI', { buffer = buf })
  -- Same changedtick AND same position: the edit itself moved the cursor, so
  -- this CursorMovedI is fully covered by the pending debounce.
  vim.api.nvim_exec_autocmds('CursorMovedI', { buffer = buf })
  assert_eq(#h.rpc_calls, base, 'same-position CursorMovedI stays coalesced into the debounce')

  -- Arrow key: the changedtick is unchanged but the cursor really moved
  vim.api.nvim_win_set_cursor(0, { 1, 11 })
  vim.api.nvim_exec_autocmds('CursorMovedI', { buffer = buf })
  assert_eq(#h.rpc_calls, base + 1, 'arrow-key move triggers an immediate update')
  assert_true(
    h.rpc_calls[base + 1].source ~= h.rpc_calls[base].source,
    'redraw re-extracted the formula at the moved cursor position'
  )
  vim.wait(200, function()
    return controller.get_state() == 'Shown'
  end, 5)
  assert_eq(controller.get_state(), 'Shown')

  controller.disable()
  vim.api.nvim_buf_delete(buf, { force = true })
  h.teardown()
end)

test('controller keeps a VimLeavePre daemon shutdown registered even when disabled', function()
  local h = setup_controller_harness()
  controller.enable()
  controller.disable()

  local ok_au = pcall(vim.api.nvim_get_autocmds, { group = 'mathpeek' })
  assert_eq(ok_au, false, 'toggleable mathpeek augroup is removed on disable')
  local lifecycle = vim.api.nvim_get_autocmds({ group = 'mathpeek_lifecycle', event = 'VimLeavePre' })
  assert_true(#lifecycle >= 1, 'VimLeavePre survives :MathpeekDisable in its own augroup')

  local ok_exec, exec_err = pcall(vim.api.nvim_exec_autocmds, 'VimLeavePre', {})
  assert_true(ok_exec, 'VimLeavePre handler is safe without enable(): ' .. tostring(exec_err))
  assert_eq(controller.get_state(), 'Hidden')

  h.teardown()
end)

-- ---------------------------------------------------------------------------
-- 6. Supersampling (`oversample`) and space-aware render budget
-- ---------------------------------------------------------------------------
test('init defaults expose oversample/position and setup sanitizes invalid values', function()
  assert_eq(mathpeek.defaults.oversample, 2.0, 'documented default oversample')
  assert_eq(mathpeek.defaults.position, 'formula-above', 'documented default position')

  assert_eq(controller.sanitize_oversample(3), 3)
  assert_eq(controller.sanitize_oversample(0), 2.0, 'zero falls back to the default')
  assert_eq(controller.sanitize_oversample(-1.5), 2.0, 'negative falls back to the default')
  assert_eq(controller.sanitize_oversample('abc'), 2.0, 'non-numeric falls back to the default')
  assert_eq(controller.sanitize_oversample(math.huge), 2.0, 'infinity falls back to the default')
  assert_eq(controller.sanitize_oversample(0 / 0), 2.0, 'NaN falls back to the default')

  local cfg = mathpeek.setup({
    enabled = false,
    oversample = 1.5,
    position = 'bottom-left',
    default_cell_px = { 10, 20 },
  })
  assert_eq(cfg.oversample, 1.5, 'valid oversample kept')
  assert_eq(cfg.position, 'bottom-left', 'valid position kept')
  assert_eq(mathpeek.get_config().position, 'bottom-left')

  local bad = mathpeek.setup({
    enabled = false,
    oversample = 0,
    position = 'sideways',
    default_cell_px = { 10, 20 },
  })
  assert_eq(bad.oversample, 2.0, 'invalid oversample falls back to 2.0')
  assert_eq(bad.position, 'formula-above', 'invalid position falls back to the plugin default')

  controller._reset({})
end)

test('controller supersamples render requests and converts pixels back to display cells', function()
  local h = setup_controller_harness({ config = { oversample = 2.0, scale = 1.0 } })
  local done, ok_render, res = false, nil, nil
  controller.render_manual('x+1', {
    cursor_row = 3,
    cursor_col = 5,
    on_done = function(ok, r)
      ok_render, res, done = ok, r, true
    end,
  })
  vim.wait(200, function()
    return done
  end, 5)
  assert_true(ok_render, 'manual render succeeded')

  local req = h.rpc_calls[1]
  assert_eq(req.style.cell_px[1], 20, 'render cell width is 2x the real cell')
  assert_eq(req.style.cell_px[2], 40, 'render cell height is 2x the real cell')
  assert_true(
    math.abs(req.style.px_per_pt - 40 / 11) < 1e-9,
    'px_per_pt follows the effective cell height, got ' .. tostring(req.style.px_per_pt)
  )
  assert_eq(req.style.max_px[1], 78 * 20, 'pixel budget uses the effective cell width')
  assert_eq(req.style.max_px[2], 18 * 40, 'pixel budget uses the available float rows')
  assert_eq(res.width_px, 80)
  assert_eq(res.height_px, 40)
  assert_eq(res.width_cells, 4, '80 px / 20 px per display cell')
  assert_eq(res.height_cells, 1, '40 px / 40 px per display cell')

  controller.hide()
  h.teardown()

  -- oversample = 1.0 must stay pixel-identical to the unsupersampled path
  local h1 = setup_controller_harness({ config = { oversample = 1.0, scale = 1.0 } })
  local done1, res1 = false, nil
  controller.render_manual('x+1', {
    cursor_row = 3,
    cursor_col = 5,
    on_done = function(ok, r)
      done1, res1 = ok, r
    end,
  })
  vim.wait(200, function()
    return done1 ~= false
  end, 5)
  assert_true(done1, 'manual render succeeded with oversample 1.0')
  assert_eq(h1.rpc_calls[1].style.cell_px[1], 10)
  assert_eq(h1.rpc_calls[1].style.cell_px[2], 20)
  assert_true(math.abs(h1.rpc_calls[1].style.px_per_pt - 20 / 11) < 1e-9, 'px_per_pt uses the real cell height')
  assert_eq(h1.rpc_calls[1].style.max_px[1], 78 * 10)
  assert_eq(h1.rpc_calls[1].style.max_px[2], 18 * 20)
  assert_eq(res1.width_cells, 8, 'no supersampling -> one cell per real cell')
  assert_eq(res1.height_cells, 2)

  controller.hide()
  h1.teardown()
end)

test('controller tightens the render budget to the space the float can use', function()
  local h = setup_controller_harness({ config = { oversample = 2.0 } })
  local orig_lines = vim.o.lines
  vim.o.lines = 10
  local done = false
  controller.render_manual('y', {
    cursor_row = 6,
    cursor_col = 5,
    on_done = function()
      done = true
    end,
  })
  vim.wait(200, function()
    return done
  end, 5)
  vim.o.lines = orig_lines

  -- 9 usable rows with the cursor on row 6: 5 rows above -> 3 content rows after
  -- the two border rows. The daemon must be told about that smaller budget.
  assert_eq(h.rpc_calls[1].style.max_px[2], 3 * 40, 'height budget tightened to the available rows')
  assert_eq(h.rpc_calls[1].style.max_px[1], 78 * 20, 'width budget unchanged on a tall-enough screen')

  controller.hide()
  h.teardown()
end)

test('controller sizes the render budget against the formula block outside space', function()
  local orig_lines = vim.o.lines
  vim.o.lines = 10

  local h = setup_controller_harness({ config = { position = 'formula-above', oversample = 2.0 } })
  local buf = make_buf('markdown', {
    'head',
    '$$',
    'x',
    'y',
    'z',
    '$$',
    'tail',
  })
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { 4, 0 })

  local orig_available = window.available_cells
  local seen = nil
  window.available_cells = function(cell_opts)
    seen = { position = cell_opts.position, anchor_range = cell_opts.anchor_range }
    return orig_available(cell_opts)
  end

  local ok, err = pcall(function()
    controller.enable()
    vim.wait(200, function()
      return controller.get_state() == 'Shown'
    end, 5)
    assert_eq(controller.get_state(), 'Shown')

    -- The controller must size the render against the formula block's outside
    -- space, so it has to pass both the position and the formula range.
    assert_eq(seen.position, 'formula-above', 'position forwarded to available_cells')
    assert_true(type(seen.anchor_range) == 'table', 'formula range forwarded as anchor_range')
    assert_eq(seen.anchor_range[1], 1, '0-indexed start line of the $$ block')
    assert_eq(seen.anchor_range[3], 5, '0-indexed end line of the $$ block')

    -- 9 usable rows, block on screen rows 2..6: 3 rows below it (2 border rows
    -- reserved) and only 1 row above it. The budget follows the 3-row outside
    -- strip, i.e. 1 content row, not the 3 rows the cursor side would allow.
    assert_eq(h.rpc_calls[1].style.max_px[2], 1 * 40, 'height budget follows the outside space')
    assert_eq(h.rpc_calls[1].style.max_px[1], 78 * 20, 'width budget unchanged')

    local cfg = vim.api.nvim_win_get_config(window.winid())
    assert_true(cfg.row >= 6, 'float starts at or below the block bottom row')
    assert_true(cfg.row + cfg.height + 2 <= 9, 'float stays on screen')
  end)

  window.available_cells = orig_available
  controller.hide()
  h.teardown()
  vim.o.lines = orig_lines
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  assert_true(ok, tostring(err))
end)

test('controller position=formula-above anchors the float above the formula block', function()
  local buf = make_buf('tex', { 'line one', 'line two', 'line three', '$a+b$ here', 'line five' })
  local formula_row = 4

  local h = setup_controller_harness({ config = { position = 'formula-above' } })
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { formula_row, 3 })
  controller.enable()
  vim.wait(200, function()
    return controller.get_state() == 'Shown'
  end, 5)
  assert_eq(controller.get_state(), 'Shown')

  local cursor_sp = vim.fn.screenpos(0, formula_row, 1).row
  local cfg = vim.api.nvim_win_get_config(window.winid())
  -- Fake PNG 80x40 px with oversample 2.0 -> 4x1 display cells, rounded border.
  assert_eq(cfg.height, 1)
  assert_true(cfg.row + cfg.height + 2 <= cursor_sp - 1, 'float chrome stays above the formula line')
  local above_row = cfg.row
  controller.hide()
  h.teardown()

  -- Cursor-following placement below the same formula must land lower down.
  local h2 = setup_controller_harness({ config = { position = 'cursor-below' } })
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { formula_row, 3 })
  controller.enable()
  vim.wait(200, function()
    return controller.get_state() == 'Shown'
  end, 5)
  assert_eq(controller.get_state(), 'Shown')
  local cfg2 = vim.api.nvim_win_get_config(window.winid())
  assert_eq(cfg2.row, cursor_sp, 'cursor-below starts on the row below the cursor line')
  assert_true(cfg2.row > above_row, 'formula-above and cursor-below disagree on placement')

  controller.hide()
  h2.teardown()
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test('controller applies align only to display formulas; inline formulas anchor left at $', function()
  local h = setup_controller_harness({ config = { align = 'center', position = 'formula-above' } })
  local orig_open = window.open_or_update
  local open_calls = {}
  window.open_or_update = function(opts)
    table.insert(open_calls, { align = opts.align, range = opts.range })
    return orig_open(opts)
  end

  local ok, err = pcall(function()
    local buf = make_buf('markdown', {
      'Text $a+b$ end',
      '',
      '$$',
      'x+y',
      '$$',
    })
    vim.api.nvim_win_set_buf(0, buf)
    vim.api.nvim_win_set_cursor(0, { 1, 8 })

    controller.enable()
    vim.wait(200, function()
      return controller.get_state() == 'Shown'
    end, 5)
    assert_eq(controller.get_state(), 'Shown')
    assert_eq(#open_calls, 1, 'inline formula opened the float once')
    assert_eq(open_calls[1].align, 'left', 'inline formula forces align=left despite config center')

    -- The float must be anchored at the starting '$' of the inline formula
    -- (1-based screen column 6 -> 0-based float column 5).
    local cfg = vim.api.nvim_win_get_config(window.winid())
    assert_eq(cfg.col, 5, 'inline float anchors at the starting $ column')

    -- Pure reposition (same formula) must keep the inline left alignment.
    local before_reposition = #open_calls
    controller.on_win_scrolled({ cursor_row = 1, cursor_col = 9 })
    assert_true(#open_calls > before_reposition, 'scroll reposition updates the float')
    assert_eq(open_calls[#open_calls].align, 'left', 'reposition keeps inline align=left')

    -- Display math honours the configured align.
    vim.api.nvim_win_set_cursor(0, { 4, 1 })
    controller.update({ cursor_row = 4, cursor_col = 2 })
    vim.wait(200, function()
      return controller.get_state() == 'Shown' and open_calls[#open_calls].align == 'center'
    end, 5)
    assert_eq(controller.get_state(), 'Shown')
    assert_eq(open_calls[#open_calls].align, 'center', 'display formula uses configured align=center')
    local display_cfg = vim.api.nvim_win_get_config(window.winid())
    assert_true(display_cfg.col ~= 5, 'display float is not anchored at the inline start column')

    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  window.open_or_update = orig_open
  controller.hide()
  h.teardown()
  assert_true(ok, tostring(err))
end)

test('no unexpected global variables leaked by Phase 2 modules', function()
  local allowed_new = {
    loaded_mathpeek = true,
  }
  local suspect = {}
  for k, _ in pairs(_G) do
    if type(k) == 'string' and k:lower():find('mathpeek', 1, true) and not allowed_new[k] then
      table.insert(suspect, k)
    end
  end
  assert_eq(#suspect, 0, 'no mathpeek globals leaked into _G')
end)

print(string.format('\nSummary: %d passed, %d failed', passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
else
  vim.cmd('qa!')
end
