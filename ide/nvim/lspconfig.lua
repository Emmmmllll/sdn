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
  -- Programs that read SDN files with their own schema and libraries:
  -- the server runs `<command> --sdn-describe <dir>` and uses the result
  -- for the matching documents.
  -- init_options = {
  --   runners = { { command = { "zig-out/bin/my-app" }, documents = { "**/package.sdn" } } },
  -- },
})
vim.lsp.enable "sdn"
