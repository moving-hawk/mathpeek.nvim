-- Luacheck configuration for mathpeek.nvim (LuaJIT 2.1 on Neovim 0.13+).
--
-- The plugin ships no third-party Lua dependencies: besides the LuaJIT standard
-- library, the only implicit global every module touches is Neovim's `vim`.

std = 'luajit'

-- Neovim API entry point (vim.api, vim.fn, vim.uv, vim.ui.img, ...).
globals = { 'vim' }

-- Same 120-column budget as `.stylua.toml`, so both tools agree on the limit.
max_line_length = 120

-- `lua/mathpeek/cache.lua` builds its API with colon-style methods whose state
-- lives in the enclosing closure, so an unused `self` there is intentional.
ignore = { '212/self' }
