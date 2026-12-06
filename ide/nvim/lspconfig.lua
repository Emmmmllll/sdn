-- Library and schema options (`--lib`, `--set`, `--cmd`, `--schema`) can be
-- appended to `cmd`.
vim.lsp.config("sdn", {
  cmd = { vim.fn.expand "~/Projects/sdn/zig-out/bin/sdn", "lsp" },
  filetypes = { "sdn" },
  root_markers = { ".git" },
  on_init = function() end,
  -- Let the server watch schema and library files (off by default on Linux),
  -- so documents are re-checked when those files change on disk.
  capabilities = { workspace = { didChangeWatchedFiles = { dynamicRegistration = true } } },
})
vim.lsp.enable "sdn"
