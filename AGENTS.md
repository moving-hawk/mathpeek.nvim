# AGENTS.md

Coding-agent guide for `mathpeek.nvim` — a Neovim 0.13+ floating-window live math preview plugin for Markdown, LaTeX, and Typst backed by a persistent Rust daemon.

For architecture rationale, state machine diagrams, and MVP boundaries, see `DESIGN.md`. For user-facing installation and configuration, see `README.md` and `doc/mathpeek.txt`.

## Tech Stack & Runtime Contract

- **Neovim**: `>= 0.13.0` (LuaJIT 2.1). Zero external Lua plugin dependencies; use only Neovim 0.13+ built-ins (`vim.ui.img`, `vim.tty`, `vim.system`, `vim.treesitter`, `vim.base64`, `vim.uv`, `vim.pack`).
- **Rust daemon**: `daemon/` (`mathpeek-daemon`, Rust edition 2024). Embeds `mitex` + `typst` + `typst-render` + math fonts. No TeXLive / Node / ImageMagick / Typst CLI dependency.
- **Terminal**: Kitty Graphics Protocol terminals only (Kitty, Ghostty, WezTerm). No tmux/screen passthrough, Sixel, iTerm2, or GUI frontends.

## Commands

Run from repository root unless noted.

```bash
# Lua tests (headless Neovim; set NVIM_LOG_FILE to avoid writing ./nvim.log)
NVIM_LOG_FILE=/tmp/nvim.log nvim --headless -u NONE -i NONE -l tests/phase1_spec.lua
NVIM_LOG_FILE=/tmp/nvim.log nvim --headless -u NONE -i NONE -l tests/phase2_spec.lua
NVIM_LOG_FILE=/tmp/nvim.log nvim --headless -u NONE -i NONE -l tests/phase3_spec.lua
NVIM_LOG_FILE=/tmp/nvim.log nvim --headless -u NONE -i NONE -l tests/e2e_spec.lua

# Lua formatting & linting
stylua --check lua/ plugin/ tests/
luacheck lua/ plugin/ tests/

# Rust daemon format, lint, test, build (add --offline in restricted/offline environments)
(cd daemon && cargo fmt --check)
(cd daemon && cargo clippy --all-targets -- -D warnings)
(cd daemon && cargo test)
(cd daemon && cargo build --release --locked)

# Validate vimdoc helptags (Neovim 0.13 uses vimdoc Treesitter parser)
NVIM_LOG_FILE=/tmp/nvim.log nvim --headless -u NONE -i NONE -c "helptags doc" -c "qa"
```

### Verification Workflow

- **Lua changes**: run `stylua --check` → `luacheck` → all 4 headless `tests/*_spec.lua` suites.
- **Rust changes**: run `cargo fmt --check` → `cargo clippy --all-targets -- -D warnings` → `cargo test` → `cargo build --release --locked` (rebuild the release binary before running Lua E2E tests).
- **Docs/config changes**: verify `:helptags doc` and keep `README.md`, `doc/mathpeek.txt`, and `lua/mathpeek/init.lua` (`M.defaults`) in sync.

## Where to Look

| Area | Path | Ownership |
| :--- | :--- | :--- |
| Plugin entry & commands | `plugin/mathpeek.lua` | `< 0.13` version guard, lazy `:Mathpeek*` commands |
| Public API & config | `lua/mathpeek/init.lua` | `defaults`, `setup()`, `enable()`/`disable()`/`toggle()`, `render_expr()`, `hide()` |
| Orchestration & state | `lua/mathpeek/controller.lua` | **Sole owner** of autocmds, debounce, in-flight coalescing, 5-state UI FSM (`Hidden`/`Pending`/`Shown`/`Stale`/`ErrorText`) |
| Formula extraction | `lua/mathpeek/extract.lua`, `lua/mathpeek/scanner.lua` | Treesitter-first extraction; bounded local scanner fallback |
| Cursor injection | `lua/mathpeek/cursor.lua` | Lexically safe boundary snapping and placeholder token injection |
| LaTeX macros | `lua/mathpeek/macro.lua`, `lua/mathpeek/texlab.lua` | Token-level TeX macro expansion (no regex); optional async `texlab` lookup |
| Typst preamble | `lua/mathpeek/typst.lua` | Top-level `#let`/`#import` collection and project root detection |
| Daemon RPC & cache | `lua/mathpeek/rpc.lua`, `lua/mathpeek/cache.lua` | NDJSON stdio lifecycle, seq/timeout/crash breaker; O(1) LRU cache |
| UI & image backend | `lua/mathpeek/ui/img.lua`, `ui/measure.lua`, `ui/window.lua` | `vim.ui.img` adapter, CSI 16 t cell measurement + PNG IHDR check, cursor-avoiding float |
| Install & diagnostics | `lua/mathpeek/install.lua`, `lua/mathpeek/health.lua` | Release download + SHA-256 + `cargo` fallback; `:checkhealth mathpeek` |
| Rust daemon | `daemon/src/{main,protocol,latex,world,render}.rs` | Stdio loop, `PROTOCOL_VERSION`, `mitex` conversion, in-memory Typst `World`, rasterization & cell-aligned PNG |
| Embedded MiTeX specs | `daemon/assets/mitex/specs/` | Typst-side MiTeX definitions pinned to `mitex` crate tag |

## Hard Constraints & Invariants

1. **Isolate `vim.ui.img`**: All `vim.ui.img` calls must stay inside `lua/mathpeek/ui/img.lua`, wrapped with `pcall`. Never call `vim.ui.img` or its private helpers from other modules.
2. **Single state owner**: Only `lua/mathpeek/controller.lua` may manage the display state machine and autocmd augroup. Other Lua modules must remain stateless or hold only local caches.
3. **Never flicker on failure**: Compile errors, RPC timeouts, or daemon crashes must preserve the last valid rendered frame (`Shown` -> `Stale`), never clear it.
4. **Never cover the cursor line**: Floating window placement in `ui/window.lua` must avoid the active cursor row; content updates must `set` the new image before `del`eting the old image id.
5. **Cross-layer RPC contract**: `lua/mathpeek/rpc.lua` and `daemon/src/protocol.rs` must stay in sync. Any wire-format change must bump `PROTOCOL_VERSION` (verified during `hello` handshake) and update both sides plus tests in the same change.
6. **Pinned Rust rendering stack**: `typst`, `typst-layout`, `typst-render`, and `typst-assets` must share the exact same version. `daemon/Cargo.lock` must be committed. `daemon/assets/mitex/specs/` must match the `mitex` crate version.
7. **No blocking I/O on the editor loop**: `texlab.lua` and `rpc.lua` must remain asynchronous; never block Neovim's main loop waiting for LSP or daemon startup.
8. **Strict cleanup**: Leaving buffer/window, cursor leaving formula, or popup menu (`CompleteChanged`) must hide and release active image ids; `BufWipeout` must drop per-buffer state.

## Neovim 0.13 API Notes

- **Treesitter ranges**: Use `vim.treesitter.get_range()` rather than reading `metadata[capture_id].range` directly; do not pass the removed `all` option to `Query:iter_matches()`.
- **Autocmds**: Prefer `buf` over `buffer` in `nvim_*_autocmds()`. Do not pass empty tables `{}` for `event` or empty non-nil `pattern` expecting `nil` semantics (breaking in 0.13).
- **Subprocesses & RPC**: `vim.system()` `SystemObj:close()` sends `SIGTERM` then `SIGKILL` after 2s; `ChanClose` fires before channel removal; `vim.async` is available for structured concurrency.
- **Logs**: `stdpath("log")` moved to `stdpath("state")/logs` in 0.13; pass `NVIM_LOG_FILE=/tmp/nvim.log` in headless/sandboxed test runs.
- **Docs**: `:helptags` uses the `vimdoc` Treesitter parser in 0.13; keep `doc/mathpeek.txt` valid vimdoc and verify with `:helptags doc`.

## Boundaries

- Do **not** add third-party Lua plugin dependencies (no `plenary.nvim`, `image.nvim`, etc.).
- Do **not** implement out-of-scope MVP features listed in `DESIGN.md` (inline extmark/conceal rendering, multi-formula/full-page preview, tmux/Sixel/iTerm2, TeX macro programming like `\catcode`/`\expandafter`, TikZ, or Neovim `< 0.13` shims).
- Do **not** hand-edit `doc/tags` (generated by `:helptags`) or commit `nvim.log` / `daemon/target/`.
- Keep `README.md`, `doc/mathpeek.txt`, and `lua/mathpeek/init.lua` (`M.defaults`) consistent whenever configuration options or commands change.
