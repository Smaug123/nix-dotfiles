vim.opt.runtimepath:prepend(arg[1])
dofile(arg[2])
vim.cmd("runtime plugin/roslyn.lua")
vim.cmd("filetype on")
local exe = vim.lsp.config.roslyn.cmd[1]
assert(vim.fn.executable(exe) == 1, "Missing Roslyn executable: " .. exe)
vim.cmd("edit Library.cs")

-- The error is inside a project-defined #if, so a standalone file cannot pass.
local ok = vim.wait(60000, function()
	for _, diagnostic in ipairs(vim.diagnostic.get(0)) do
		if diagnostic.code == "CS0029" and diagnostic.lnum == 1 then
			return true
		end
	end
end, 100)
assert(ok, "Expected CS0029 from the loaded project, got " .. vim.inspect(vim.diagnostic.get(0)))
