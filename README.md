# mathpeek.nvim

Neovim 0.13+ 的浮窗数学预览插件：光标进入 Markdown / LaTeX / Typst 公式时，在旁侧浮窗即时渲染，并在渲染结果中实时标出编辑光标位置。

渲染由常驻 Rust daemon 完成（内嵌 `mitex` + `typst` + 数学字体），不依赖 TeXLive / Node / ImageMagick / Typst CLI；LaTeX 先转 Typst、Typst 原生直通，两条语言通路最终统一由 Typst 排版并光栅化为 PNG。

> 状态：MVP，要求 Neovim `>= 0.13.0`。设计取舍与边界见 [DESIGN.md](./DESIGN.md)。

## 核心特性

- **三语言单公式预览**：Markdown（`$…$`、`$$…$$` 与 math 代码围栏）、LaTeX（`inline_formula` / `displayed_equation` / `math_environment`）、Typst（`$…$`）。
- **Treesitter 优先、扫描器兜底**：`markdown_inline` 为 Neovim 自带；`latex` / `typst` parser 缺失或命中半截 `ERROR` 节点时，只在光标附近的有限行窗口扫描，避免整缓冲区扫描。
- **常驻 daemon，无冷启动**：单次渲染目标 1–5 ms；hello 握手校验协议号，单请求超时、崩溃后惰性重启，60 s 内 3 次崩溃熔断停用。
- **失败保帧**：编译错误、超时、崩溃都不清空上一帧有效图像（浮窗边框转为 `DiagnosticWarn` 并在 footer 显示错误），不会闪烁。
- **实时光标标记**：在公式源码中注入唯一零宽占位 token，随宏实参透传；词法安全吸附避免注入改变语法结构。
- **TeX 宏展开**：Token 级展开（支持 `\newcommand` / `\renewcommand` / `\providecommand` / `\DeclareRobustCommand`、简单 `\def`、`\DeclareMathOperator`），来源为缓冲区定义 → `macros` 配置 → `macro_files` → 可选 texlab → 本地自动发现（`.sty` 与 `\input` / `\include` / `\usepackage` 引用的 `.tex`/`.sty`，以及无 `\documentclass` 时同目录/父目录主 `.tex` 的前导）。自定义数学环境的 `\begin` / `\end` 宏对会自动识别并穿透为对应数学环境。
- **Typst 前导**：自动收集公式之前的顶层 `#let` / `#import`，并判定项目 root 作只读解析根。
- **超采样清晰度**：默认按 2× cell 像素光栅化再由终端缩放回显示 cell，字形边缘有真正的抗锯齿，而不是把 1× 位图放大。
- **公式锚定定位**：浮窗默认贴公式块上方（不压正文），可选贴在公式下方、编辑器四角或光标跟随；任何模式都不会覆盖光标行。
- **稳健的 UI 生命周期**：LRU 缓存 + 防抖 + 单飞合并；离开缓冲区 / 窗口、滚动、补全菜单出现、改变配色都会正确隐藏或重排。
- **零外部 Lua 依赖**：只用 Neovim 0.13+ 内置能力（`vim.ui.img`、`vim.tty`、`vim.system`、`vim.treesitter`、`vim.base64`）。
- **安装与诊断开箱可用**：`:MathpeekInstall` 下载预编译二进制并校验 SHA-256，失败回退本地 `cargo build`；`:checkhealth mathpeek` 报告环境与 daemon 状态。

## 环境要求

| 依赖 | 要求 |
| :--- | :--- |
| Neovim | `>= 0.13.0`（依赖 `vim.ui.img`、`vim.tty`、`vim.pack`） |
| 终端 | 仅支持 Kitty Graphics Protocol 的终端：**Kitty**、**Ghostty**、**WezTerm**。tmux / screen 默认不透传图形，不支持 Sixel、iTerm2 协议与 GUI 前端 |
| Rust toolchain | **可选**：仅本地源码构建、或预编译下载失败回退 `cargo build --release --locked` 时需要 |
| `curl` | **可选**：使用预编译 release 下载路径时需要 |
| Treesitter parser | **可选**：`latex` / `typst` parser 未安装时自动回落到局部扫描器（`markdown_inline` 由 Neovim 自带） |

低于 0.13 的 Neovim 上 `plugin/mathpeek.lua` 会静默退出，不定义任何命令。

## 安装

### 1. Neovim 0.13 原生 `vim.pack`（推荐）

在 `init.lua` 中注册 `PackChanged` 钩子，让插件安装 / 更新后自动执行 `:MathpeekInstall`：

```lua
-- 必须在 vim.pack.add() 之前注册（lockfile 自动安装场景同样生效）
vim.api.nvim_create_autocmd('PackChanged', {
  callback = function(ev)
    local kind = ev.data.kind
    if kind ~= 'install' and kind ~= 'update' then
      return
    end
    -- 钩子里要用插件命令，先显式加载插件
    if not ev.data.active then
      vim.cmd.packadd('mathpeek.nvim')
    end
    vim.cmd('MathpeekInstall')
  end,
})

vim.pack.add({
  { src = 'https://github.com/mathpeek/mathpeek.nvim' },
})

require('mathpeek').setup({})
```

`:MathpeekInstall` 是异步的：下载预编译二进制 → 校验 SHA-256 → 落到插件内 `bin/mathpeek-daemon`；失败时回退 `cargo build --release --locked`，构建产物同样移至 `bin/mathpeek-daemon` 并自动清理 `daemon/target/`。装完可用 `:checkhealth mathpeek` 确认。

### 2. lazy.nvim

```lua
{
  'mathpeek/mathpeek.nvim',
  version = false,
  build = function()
    require('mathpeek.install').install()
  end,
  config = function()
    require('mathpeek').setup({})
  end,
}
```

若你的 lazy 配置在 build 阶段取不到插件模块（`build` 报 module not found），跳过 `build` 字段，安装完成后手动执行一次 `:MathpeekInstall` 即可。

### 3. 本地源码构建

```bash
git clone https://github.com/mathpeek/mathpeek.nvim ~/src/mathpeek.nvim
# 预编译 daemon（供插件内 daemon/target/release 查找）
(cd ~/src/mathpeek.nvim/daemon && cargo build --release --locked)
```

```lua
vim.opt.rtp:prepend(vim.fn.expand('~/src/mathpeek.nvim'))
require('mathpeek').setup({})
```

也可以先 `vim.opt.rtp:prepend(...)` 再执行 `:MathpeekInstall source`（或 `--source`），由插件在 `daemon/` 内构建，编译后把二进制移至 `bin/mathpeek-daemon` 并自动清理 `daemon/target/`。

**daemon 二进制查找顺序**：

1. `daemon.path` 配置的路径；
2. 插件目录 `bin/mathpeek-daemon`（`:MathpeekInstall` 的下载产物）；
3. 插件目录 `daemon/target/release/mathpeek-daemon`；
4. 插件目录 `daemon/target/debug/mathpeek-daemon`。

`:MathpeekInstall` 的预编译产物覆盖 linux / macOS 的 `x86_64` 与 `aarch64`；其它平台（含 Windows）自动回退本地 cargo 构建。

## 快速开始

```lua
require('mathpeek').setup({})
```

打开 `.md` / `.tex` / `.typ` 文件，把光标移进任意公式即可。插件不定义任何默认按键映射；需要手动隐藏时用 `:MathpeekHide`，或 `require('mathpeek').hide()`。

## 配置

`setup()` 会把用户配置深度合并到下面的默认值上；下表与 `lua/mathpeek/init.lua` 的 `M.defaults` 逐项一致。

```lua
require('mathpeek').setup({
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
})
```

| 选项 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `enabled` | `true` | `setup()` 后是否立即启用光标驱动预览；`false` 等价于启动即停用 |
| `filetypes` | `{ 'markdown', 'tex', 'plaintex', 'latex', 'typst' }` | 生效的 filetype；空表表示全部启用 |
| `modes` | `{ 'n', 'i' }` | 生效的模式（按模式名首字符匹配）；空表表示全部启用 |
| `debounce_ms` | `40` | `TextChangedI` 尾沿防抖毫秒数；首次进入公式立即渲染 |
| `scale` | `1.0` | 渲染缩放，1em ≈ `scale` × 终端 cell 高度 |
| `oversample` | `2.0` | 超采样倍率：按 `oversample` × 终端 cell 像素光栅化，再由终端缩放回显示 cell，从而得到真正的抗锯齿边缘；`1.0` 关闭超采样。非法值（非正数、非数字、`inf`/`NaN`）回退 `2.0` |
| `max_size` | `{ 80, 24 }` | 预览最大尺寸（cell 列、行）。实际像素预算还会与当前浮窗可用空间取 `math.min`，超限时 daemon 等比缩小，避免浮窗裁剪造成二次压缩 |
| `position` | `'formula-above'` | 浮窗定位模式，见下文「浮窗定位」 |
| `align` | `'left'` | 行间公式的水平对齐：`'left'` / `'center'` / `'right'`，相对当前编辑窗口，见下文「浮窗定位」；行内公式（`$...$` 等）始终左对齐到起始分隔符，不受此选项影响；非法值回退 `'left'` |
| `border` | `'rounded'` | 浮窗边框，取值同 `nvim_open_win()` 的 `border`（`'rounded'`、`'single'`、`'double'`、`'shadow'`、`'none'`、表等） |
| `cache_size` | `64` | PNG 结果 LRU 条目上限，键含语言、注入后源码、前导、前景色与像素参数 |
| `macros` | `{}` | 额外 TeX 宏表：`name = 'body'`，或 `name = { body = '...', nargs = 1, default = '...' }` |
| `macro_files` | `{}` | 额外宏文件路径列表（按 mtime 缓存解析结果） |
| `texlab` | `'auto'` | `'auto'` 时自动检测已附着的 texlab 客户端用于外部宏发现；`false` 完全禁用 |
| `daemon.path` | `nil` | 显式指定 daemon 可执行文件；`nil` 时按上文查找顺序自动定位 |
| `daemon.timeout_ms` | `2000` | 单请求超时（毫秒）；超时后杀进程并保留旧帧 |
| `default_cell_px` | `{ 10, 20 }` | `vim.tty` 的 CSI 16 t 终端测量失败时的 cell 像素尺寸回退值；无连接 UI（headless）时直接回退到该值 |

宏来源优先级：当前缓冲区定义 > `macros` > `macro_files` > texlab 补充 > 本地自动发现（`.sty`、`\input` / `\include` / `\usepackage`、主 `.tex` 前导）。自定义数学环境的 `\begin` / `\end` 宏对会自动穿透为对应数学环境。

### 浮窗定位

`position` 决定浮窗落在哪里；任何模式下浮窗（**含边框**）都不会覆盖光标所在行。

| 取值 | 行为 |
| :--- | :--- |
| `'formula-above'`（默认） | 锚定在当前公式块起止行**上方** + 公式起始列；上方放不下则尝试公式块下方；两侧都放不下时在公式块外侧更宽敞的一侧裁剪显示，仅当公式块占满整个屏幕高度时才回退为仅避让光标行（先上后下） |
| `'formula-below'` | 优先公式块下方 → 公式块上方 → 在公式块外侧更宽敞的一侧裁剪 → 仅当公式块占满整个屏幕高度时回退光标行 |
| `'top-right'` / `'bottom-right'` / `'top-left'` / `'bottom-left'` | 固定贴当前编辑器四角；若浮窗会覆盖光标行则自动上下翻转到对侧，仍不行则避让光标行 |
| `'cursor-above'` / `'cursor-below'` | 保留光标跟随模式（优先上 / 下，空间不足翻转） |

未知取值会回退到 `'formula-above'`（`ui/window.lua` 内部的 `compute_layout()` 在未传 `position` 时保持旧的光标跟随行为）。

`align` 控制水平对齐，只在 `'formula-above'` / `'formula-below'` / `'cursor-above'` /
`'cursor-below'` 模式下生效，并且以当前编辑窗口为参照（`win_col_start` 为其屏幕起始列，
`win_width` 为其宽度）：`'left'` 保持原有锚定列（公式起始列或光标列），`'center'` 在编辑窗口内
居中，`'right'` 贴编辑窗口右侧；后两者最终都会 clamp 到编辑器屏幕范围内。
`align` 仅作用于行间/块级公式（如 `$$...$$`、`\[...\]`、`\begin{equation}`、Typst 块级公式）；
行内公式（如 `$...$`、`\(...\)`、Typst 行内 `$...$`）始终按 `'left'` 处理，锚定在公式起始
分隔符处。
四角模式（`'top-left'` / `'top-right'` / `'bottom-left'` / `'bottom-right'`）已有明确的水平边，
不受 `align` 影响。

## 命令速查

| 命令 | 参数 | 说明 |
| :--- | :--- | :--- |
| `:MathpeekRender [typst\|latex] <expr>` | `nargs = *` | 手动渲染单条公式到浮窗；省略语言时按 LaTeX 处理，支持 `<Tab>` 补全语言名 |
| `:MathpeekHide` | 无 | 隐藏浮窗并释放图像 id |
| `:MathpeekEnable` | 无 | 启用光标驱动自动预览 |
| `:MathpeekDisable` | 无 | 停用自动预览并删除 autocmd augroup |
| `:MathpeekToggle` | 无 | 切换自动预览开关 |
| `:MathpeekInstall [source\|--source]` | `nargs = ?` | 安装 daemon：默认下载预编译二进制并校验 SHA-256；`source` / `--source` 强制本地 cargo 构建，编译后二进制移至 `bin/mathpeek-daemon` 并自动清理 `daemon/target/` |

公开 Lua API（`require('mathpeek')`）：

| API | 返回 | 说明 |
| :--- | :--- | :--- |
| `setup(opts)` | `table` | 合并配置并启用预览，返回生效配置 |
| `enable()` / `disable()` | 无 | 启用 / 停用自动预览 |
| `toggle()` | `boolean` | 切换自动预览，返回切换后的状态 |
| `is_enabled()` | `boolean` | 当前是否启用自动预览 |
| `get_config()` | `table` | 当前生效配置 |
| `render_expr(expr, opts)` | 无 | 手动渲染单条公式；`opts = { lang, display, preamble, root, win, on_done }` |
| `hide()` | 无 | 隐藏浮窗并释放图像 |

`render_expr` 成功时 `on_done(true, res)`，`res = { img_id, winid, width_px, height_px, width_cells, height_cells }`（`width_px` / `height_px` 是超采样后的像素尺寸，`width_cells` / `height_cells` 是实际占用的终端 cell 数）；失败时 `on_done(false, err)`，`err.kind` 为 `'convert'` / `'compile'` / `'import'` / `'timeout'` / `'protocol'` / `'ui'` 之一；请求被更新的渲染或 `hide()` 取代时回调仍会被调用，`err.kind` 为 `'superseded'`。

## 健康检查与故障排查

```vim
:checkhealth mathpeek
```

会逐项报告：

- Neovim 版本是否 `>= 0.13`；
- `vim.ui.img` 是否可用（不可用说明终端不支持 Kitty 图形协议，或不是图形会话）；
- `vim.tty.request` 是否可用、当前 cell 像素尺寸，并明确区分「已通过 CSI 16 t 测得真实 cell_px」与「尚未测量（当前显示 `default_cell_px` 回退值，首次渲染时自动测量）」；
- `markdown_inline` / `latex` / `typst` Treesitter parser（缺失只影响提取精度，自动回落到扫描器）；
- daemon 二进制路径、hello 握手（协议号与版本）；
- texlab 是否存在 / 已附着（可选增强，缺失不影响基本功能）；
- LRU 缓存条目与命中统计。

常见问题：

| 现象 | 排查 |
| :--- | :--- |
| 完全没有浮窗 | `:checkhealth mathpeek` 看 `vim.ui.img is available`；只有 Kitty / Ghostty / WezTerm 可用，tmux / screen 默认不透传 |
| 提示 `mathpeek-daemon binary not found` | 执行 `:MathpeekInstall`，或在 `daemon/` 内 `cargo build --release --locked` |
| 提示协议不匹配（protocol mismatch） | 二进制与插件版本错配，重新 `:MathpeekInstall` 或重新构建 |
| 公式编译失败但浮窗仍在 | 属预期行为（失败保帧，状态变为 `Stale`），看浮窗 footer 的错误信息；真正的语法错误才会保帧，未知 LaTeX 命令会自动渲染为红色原文占位符（单公式最多 16 个） |
| 首次渲染有延迟 | 首次请求需启动 daemon 并握手；之后为常驻进程 |
| 预览跟着搬动但内容不刷新 | 滚动只重定位；内容变化才走 RPC，属预期优化 |

## 更多文档

- 架构、状态机与设计取舍：[DESIGN.md](./DESIGN.md)
- 内置帮助（安装、配置、命令、已知限制）：`:help mathpeek`
- 面向编码 agent 的仓库约定：[AGENTS.md](./AGENTS.md)

## License

本项目采用 `MIT OR Apache-2.0` 双许可，可任选其一使用。许可全文见
[LICENSE-MIT](./LICENSE-MIT) 与 [LICENSE-APACHE](./LICENSE-APACHE)。

内嵌的第三方组件（包括内嵌自 `mitex` 0.2.4 的 Typst 侧定义）及其上游归属与许可声明见
[THIRD_PARTY_NOTICES.md](./THIRD_PARTY_NOTICES.md)。
