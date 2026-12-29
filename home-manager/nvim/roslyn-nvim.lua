-- The shared daemon keeps the first flake's SDK when another editor starts.
vim.lsp.config("roslyn", {
	cmd = { "roslyn-language-server", "--stdio" },
})
