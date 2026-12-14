# mathpeek.nvim — MVP 设计方案

面向 Neovim 0.13+ 的 Markdown / LaTeX / Typst 三合一数学公式浮窗实时预览插件：光标进入公式即在旁侧浮窗渲染，并在渲染结果中实时标出编辑光标。

---

## 1. 定位与设计原则

- **单一职责**：只做「光标所在公式」的浮窗预览，不做正文替换渲染、不做整页预览。
- **Lua 侧零外部依赖**：仅用 Neovim 0.13+ 内置能力（`vim.ui.img`、`vim.tty`、`vim.system`、`vim.treesitter`、`vim.base64`）。
- **单一渲染内核**：插件自带一个 Rust 常驻进程，内嵌 `mitex` + `typst` + `typst-render` + 数学字体；不依赖 TeXLive / Node / ImageMagick / Typst CLI。常驻消除冷启动，单次渲染目标 1–5 ms。
- **两条语言通路、一个出口**：LaTeX 系先转 Typst，Typst 原生直通，最终都由 Typst 排版并光栅化为 PNG。
- **隔离易变面**：实验性 `vim.ui.img`、终端测量、daemon 协议各自收敛在唯一模块内，变更只改一处。
- **宁可旧帧、不可闪烁**：任何失败（编译错误、超时、进程崩溃）都不清空已显示的有效帧。

---

## 2. 总体架构与数据流

```text
 Buffer (.md / .tex / .typ)
   │  CursorMoved(I) / TextChanged(I)  ──►  controller：防抖 + 单飞合并
   ▼
 extract     Treesitter 优先 / 局部扫描器兜底  →  Formula{lang, src, cursor, range, display}
   ▼
 cursor      词法安全吸附 → 在「原始源码」中插入唯一占位 token
   ├─ latex（.tex / .md）  macro：Token 级宏预展开（+ 可选 texlab 补全宏来源）
   └─ typst（.typ）        typst：收集公式之前的顶层 #let / #import 作为 preamble
   ▼
 cache       LRU 命中则跳过 RPC
   ▼  stdio NDJSON（rpc：序号、超时、崩溃自恢复）
 ┌────────────────────── mathpeek-daemon (Rust) ──────────────────────┐
 │ latex: mitex::convert_math ─► Typst 数学代码 ─┐                     │
 │ typst: preamble + src ────────────────────────┴► 内存 World 编译     │
 │      ─► typst-render 光栅化 ─► 透明填充至 cell 整数倍 ─► PNG         │
 └────────────────────────────────────────────────────────────────────┘
   ▼  base64 PNG
 ui          IHDR 校验尺寸 → 浮窗避让光标行 → vim.ui.img 先 set 新图后 del 旧图
```

**显示状态机**（`controller.lua` 唯一持有，其余模块无状态或仅持缓存）：

```text
 Hidden ──光标进入公式──► Pending ──响应 ok──► Shown ◄──响应 ok── Stale
   ▲                        │                  │  │                ▲
   │                        └─首帧失败─► ErrorText  └─编译失败(保帧)─┘
   └──────── 光标离开公式 / BufLeave / WinLeave / pum 出现（任意状态）
```

**配置要点**（`setup()`，均有默认值）：`filetypes`、`modes`（默认 normal + insert）、`debounce_ms`、`scale`、`max_size`（cell）、`border`、`macros` / `macro_files`、`texlab`（默认 auto）、`daemon.path`、`daemon.timeout_ms`。

---

## 3. 仓库目录结构

```text
mathpeek.nvim/
├── plugin/mathpeek.lua        # 版本守卫（<0.13 静默退出）、:Mathpeek* 命令，惰性加载
├── lua/mathpeek/
│   ├── init.lua               # setup() 与配置合并
│   ├── controller.lua         # autocmd、防抖、单飞合并、显示状态机（唯一编排者）
│   ├── extract.lua            # Treesitter 提取；节点名表集中维护
│   ├── scanner.lua            # 局部 Lua 扫描器（兜底）
│   ├── cursor.lua             # 安全边界吸附与占位 token 注入
│   ├── macro.lua              # TeX 宏表解析、Token 级展开、缓存
│   ├── texlab.lua             # 可选：依赖图与宏定义查询（异步、永不阻塞）
│   ├── typst.lua              # #let / #import 前导收集、项目 root 判定
│   ├── rpc.lua                # daemon 生命周期、NDJSON 编解码、序号与超时
│   ├── cache.lua              # LRU
│   ├── ui/measure.lua         # CSI 16 t cell 像素测量、PNG IHDR 解析
│   ├── ui/img.lua             # 唯一调用 vim.ui.img 的适配层：show / move / hide
│   ├── ui/window.lua          # 浮窗创建、定位与避让
│   ├── install.lua            # 预编译二进制下载 / cargo 本地构建回退
│   └── health.lua             # :checkhealth mathpeek
└── daemon/
    ├── Cargo.toml / Cargo.lock  # 精确锁定 typst、typst-render、mitex 版本
    ├── assets/                # 内嵌字体；与 mitex crate 同版本的 mitex Typst 侧定义
    └── src/
        ├── main.rs            # stdio 循环、hello 握手、请求分发
        ├── protocol.rs        # 请求 / 响应类型（serde）
        ├── latex.rs           # mitex 转换；注册光标占位命令
        ├── world.rs           # 内存 World：字体只加载一次、root 内文件只读解析
        └── render.rs          # 页面模板、编译、光栅化、cell 对齐填充、PNG 编码
```

---

## 4. Neovim ↔ Daemon 通信协议

`vim.system({bin}, { stdin = true, stdout = cb })` 启动常驻进程；一行一个 JSON（NDJSON），UTF-8，所有偏移均为字节偏移。stdout 回调运行在 luv 回调上下文：按 `\n` 切行并保留残片，调用任何 `vim.api` 前必须 `vim.schedule`。

**握手**：启动后先发 `{"type":"hello","protocol":1}`，daemon 回 `{"type":"hello","protocol":1,"version":"0.1.0"}`。协议号不匹配 → 停用并提示重新安装/构建（防二进制与 Lua 版本错配）。

**渲染请求**（两种 `lang` 共享 `id / type / lang / display / source / style`）：

```json
{"type":"render","id":42,"lang":"latex","display":false,"source":"\\frac{a}{b+\\mathpeekcursor }","style":{"fg":"#cdd6f4","px_per_pt":2.6,"cell_px":[10,21],"max_px":[900,420]}}
{"type":"render","id":43,"lang":"typst","display":true,"source":"vb(x) = sum_(i=1)^n #mathpeek-cursor; x_i","preamble":"#import \"defs.typ\": *\n#let vb(x) = math.bold(math.upright(x))","root":"/home/u/notes","style":{"fg":"#cdd6f4","px_per_pt":2.6,"cell_px":[10,21],"max_px":[900,420]}}
```

| 字段 | 说明 |
| :--- | :--- |
| `lang: "latex"` | `.tex` 与 `.md` 公式；`source` 为**已完成宏展开**的纯 LaTeX 数学内容（不含 `$`/环境定界符），无 `preamble` |
| `lang: "typst"` | `source` 为 `$…$` 内部内容；`preamble` 为按原顺序拼接的顶层 `#let`/`#import`；`root` 为相对导入的只读解析根 |
| `display` | 块级 / 行内；由 daemon 统一包裹为 `math.equation(block: …)`，前端不拼定界符 |
| `style` | `fg` 同步 `Normal` 前景；背景恒透明；`px_per_pt` 使 1em ≈ `scale` × cell 高度；`cell_px` 用于填充对齐；`max_px` 超限时 daemon 等比缩小 |

**响应**：

```json
{"type":"render","id":42,"ok":true,"png":"iVBORw0KGgo...","w":180,"h":42}
{"type":"render","id":43,"ok":false,"error":{"kind":"compile","message":"unclosed delimiter"}}
```

`error.kind ∈ {convert, compile, import, timeout, protocol}`。`w/h` 为 PNG 像素尺寸，Lua 仍以 IHDR 为准做一致性校验。

**序号防过期**：`id` 单调递增；Lua 记录 `latest_id`，`resp.id < latest_id` 直接丢弃。Lua 侧**单飞合并**：在途请求 ≤ 1，等待槽 ≤ 1（新请求覆盖旧等待），收到响应后再发等待槽——daemon 因此可保持简单的顺序处理，不会积压。

**超时与崩溃自恢复**：单请求超时（默认 2 s）→ kill 并标记失效；进程退出 → 下次请求时惰性重启并重发 hello；60 s 内连续 3 次崩溃 → 熔断停用并 `vim.notify` 一次。期间浮窗保留旧帧。`VimLeavePre` 发送 `{"type":"shutdown"}` 后关闭 stdin。

**daemon 内部约定**：字体与 World 只初始化一次；每次请求仅替换 main 源；定期调用 `comemo::evict` 防止常驻进程记忆化缓存无限增长。

---

## 5. 四大关键设计决策与避坑点

### 5.1 公式提取：Treesitter 优先，扫描器兜底，统一输出

- **Treesitter**：`markdown_inline` 的 `latex_block`（Neovim 自带 markdown parser）、`latex` 的 `inline_formula` / `displayed_equation` / `math_environment`、`typst` 的 `math`。天然跳过代码块、注释与 `\$` 转义。latex / typst parser 需用户自行安装。
- **扫描器兜底**：parser 缺失，或光标处命中 `ERROR` 节点（半截输入常见）时，仅在光标附近有限行窗口内扫描 `$…$`、`$$…$$`、`\(…\)`、`\[…\]`、Markdown ```` ```math ```` 围栏、Typst `$…$`；遇空行或窗口上限即停止，避免整缓冲区扫描。
- **环境归一**：`equation(*)` 去壳；`align(*)` / `gather(*)` 等文本级环境改写为 `aligned` / `gathered` 再交给 mitex。
- **统一输出**：`{ lang, src, cursor, range, display }`，`cursor` 为相对 `src` 的字节偏移，光标不在公式内则返回 `nil`（触发隐藏）。

### 5.2 自定义宏与前导

- **TeX Token 级展开**（`macro.lua`）：先把源码切成控制序列 / 花括号组 / 字符 token，再按 token 匹配宏与实参，**禁止正则替换**，从根本上避免嵌套花括号截断。支持 `\newcommand` / `\renewcommand` / `\providecommand`（含 `[n][default]`）、简单参数文本的 `\def`、`\DeclareMathOperator`（→ `\operatorname`）。
- **展开安全**：递归深度上限 16 + 单公式输出 token 预算（如 20k），超限返回 `convert` 错误而非卡死；宏表按 `changedtick` 与外部宏文件 mtime 缓存。
- **宏来源**：当前缓冲区定义 → 用户配置 `macros` 表 / 宏文件 → 可选 texlab。`.md` 同样扫描公式块内的 `\newcommand`。
- **可选 texlab 增强**：检测到已附着的 texlab 客户端时，通过 `workspace/executeCommand` 调用 `texlab.showDependencyGraph` 定位项目内被引用的宏文件；遇未知宏按需发 `textDocument/definition` 抓取定义。全部异步，结果入缓存后触发一次重渲染；无 texlab 时仅缺少该补充来源，其余功能不受影响。
- **Typst 前导**（`typst.lua`）：收集公式位置**之前**的顶层 `#let` / `#import`（括号配平以支持多行函数体），保持原顺序；mitex 不参与。`#import "@preview/…"` 仅从本地 Typst 包缓存只读解析，不联网；导入失败时 daemon 剔除该行降级重试一次并返回提示。

### 5.3 实时光标：占位注入，吸附安全边界，失败保帧

- **注入时机**：在宏展开**之前**向原始源码插入唯一占位，使其随宏实参自然透传。LaTeX 用 `\mathpeekcursor␣`（尾随空格终止控制词，数学模式中被忽略）；Typst 用 `#mathpeek-cursor;`（分号显式终止嵌入表达式，防止与后续 `(`、`.` 粘连）。
- **零宽光标盒**：daemon 在 mitex 命令表与 Typst 作用域中把占位定义为宽度 0 的 `box`，内部用 `place` 画竖线，不改变周围度量与公式包围盒，光标移动时公式不抖动。
- **词法安全吸附**（`cursor.lua`）：光标位于控制词 / 标识符中间、命令与其参数之间（`\frac|{a}`）、基底与 `^`/`_` 之间（`a|^2`，否则脚标会挂到光标盒上）或 `^`/`_` 与其脚标之间、`\begin{…}` 环境名内、`\left`/`\right` 与定界符之间时，吸附到最近的安全边界（命令之前或参数组之后），保证注入不改变语法结构。
- **失败保帧**：半截公式编译失败时保留上一帧，浮窗边框切换为 `DiagnosticWarn` 并在 footer 显示截断的错误信息；首帧即失败则显示纯文本错误浮窗。
- **已知局限与演进**：零宽盒在少数位置会影响数学原子类别间距（如行首 `-b` 前插入光标盒会使 `-` 由一元变二元）。后续演进为基于 Typst `Frame` 中 Span 的原生坐标映射，零注入定位光标。

### 5.4 浮窗与 `vim.ui.img` 同步

- **API 事实**：`vim.ui.img.set(bytes, opts)` 返回 id；`set(id, opts)` 仅更新位置/尺寸，不重传图像；`del(id)`；`opts = { row, col, width, height, zindex }`，**坐标为 1-indexed 屏幕绝对 cell**，与窗口无关。`ui/img.lua` 对外只暴露 `show / move / hide`，其余模块不得直接调用。
- **测量**：`vim.tty.request('\027[16t', { timeout = 200 }, cb)` 异步解析 `ESC[6;h;wt` 得 cell 像素；无响应则回退配置默认值。启动时与 `VimResized` 时刷新。PNG 尺寸由纯 Lua 读取 IHDR（偏移 16–23 的大端 宽/高）。
- **尺寸换算无形变**：daemon 已将画布透明填充到 `cell_px` 整数倍，故 `width = w / cell_w`、`height = h / cell_h` 精确整除，Kitty 无需拉伸。
- **浮窗作画布**：创建 `focusable = false`、`style = "minimal"` 的空白浮窗占位（承载边框、footer 与遮挡语义），优先放在光标行下方、空间不足放上方，**永不覆盖光标行**；图像放到浮窗内容区的屏幕坐标（换算边框偏移与 1-indexed）。
- **消闪烁**：内容变化时先 `set` 新图，再 `del` 旧 id；仅位移（`WinScrolled`、浮窗重定位且内容未变）时 `set(id, { row, col })`，零 RPC、零重传。
- **缓存与防抖**：LRU（默认 64 项）键 = `hash(lang, 注入后 source, preamble, fg, px_per_pt, cell_px)`，值为 PNG 字节与尺寸；同一时刻仅保留一个活动图像 id（切换瞬间两个）。`TextChangedI` 尾沿防抖 30–50 ms；首次进入公式立即渲染。
- **严格清理**：`BufLeave` / `WinLeave` / 光标离开公式 / `CompleteChanged`（补全菜单出现，图像会遮盖 pum）时 `hide`；`VimResized` 重测后重排；`ColorScheme` 清空缓存；`BufWipeout` 清理该缓冲区宏表与状态。所有 autocmd 归属同一 augroup，停用时整组删除。

---

## 6. 关键技术风险与缓解

1. **crate 版本耦合**：`typst` 与 `typst-render` 必须同版本，Typst 小版本间常有 API 破坏；`mitex` 输出依赖其 Typst 侧作用域定义。→ `Cargo.lock` 精确锁定并提交；mitex Typst 定义从与 crate 相同的 tag 内嵌；以 fixture 公式的渲染快照测试作为升级闸门，三者整体升级。
2. **daemon 分发**：→ GitHub Releases 提供 linux / macOS 的 x86_64 与 aarch64 预编译产物并校验 sha256；失败回退 `cargo build --release --locked`；查找顺序：配置路径 → 插件内 `bin/` → `daemon/target/release/`；hello 握手校验协议号；`:checkhealth` 报告二进制路径与版本。
3. **`vim.ui.img` 实验 API 波动**：签名或行为可能变化，且受终端实现差异影响（仅 Kitty 图形协议，tmux 默认不透传）。→ 全部收敛于 `ui/img.lua` 并 `pcall` 包裹；首次使用时探测可用性，失败即停用并提示一次；不依赖其私有函数。
4. **LaTeX 覆盖率与光标保真**：mitex 对冷门命令 / 包的覆盖有限，宏展开后也可能产出其不支持的语法。→ 支持清单以 fixture 固化；不支持时返回 `convert` 错误并保帧；用户可用 `macros` 配置把冷门命令改写为已支持形式。

---

## 7. MVP 边界与里程碑

**做**：Neovim 0.13+ 且终端支持 Kitty 图形协议（Kitty / Ghostty / WezTerm）；三语言单公式浮窗实时预览；Rust 常驻 daemon；TeX Token 级宏展开与可选 texlab 增强；Typst `#let` / `#import` 前导；实时光标与失败保帧；LRU + 防抖；预编译分发 + 本地构建回退；`:checkhealth`。

**明确不做**：正文内 conceal / extmark 替换渲染；整页或多公式同时预览；tmux / screen 透传、Sixel / iTerm2 协议、GUI 前端；TeX 宏编程（`\catcode`、`\expandafter`、`\if…`）及 TikZ / pgfplots 等绘图包；Typst `#set` / `#show` 规则收集与联网下载包；Neovim 0.12 及以下；Windows 预编译产物（仅源码构建，不保证）。

| 阶段 | 内容 | 验收标准 |
| :--- | :--- | :--- |
| **Phase 1 — 渲染通路** | daemon（hello / render / shutdown、两种 lang、cell 对齐填充）；`rpc.lua`；`ui/measure`、`ui/img`、`ui/window`；`:MathpeekRender {expr}` | 管道输入单行 JSON 得到合法 PNG；热渲染 `\frac{a}{b}` 级公式 p50 ≤ 5 ms；Kitty / Ghostty / WezTerm 中浮窗显示且无形变；手动 kill daemon 后下次请求自动恢复 |
| **Phase 2 — 提取、宏与光标** | `extract` + `scanner`、`macro`、`typst`、`cursor`、`controller` 事件闭环 | `nvim --headless` fixture 测试覆盖：三语言提取（含代码块跳过、`\$` 转义、半截输入）、嵌套花括号宏展开、递归宏命中上限报错不卡死、各类光标吸附；逐字符输入公式全程无空白帧与闪烁，光标移动时公式不抖动 |
| **Phase 3 — 稳健性与分发** | `cache`、防抖调优、`texlab`、全量生命周期清理、`install`、`health` | 离开缓冲区 / 窗口、滚动、缩放、补全菜单出现后屏幕无残留图像；连续 1000 次光标移动后旧 id 均 `vim.ui.img.get(id) == nil`；无 texlab 时其余功能完整可用，有 texlab 时可额外解析外部文件中的宏且不阻塞渲染；Release 安装与 `cargo` 回退均可用；`:checkhealth mathpeek` 报告 Neovim 版本、图像支持、cell 尺寸、daemon 版本 |
