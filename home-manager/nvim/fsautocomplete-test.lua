vim.opt.runtimepath:prepend(arg[1])
vim.opt.runtimepath:prepend(arg[2])
dofile(arg[3])
vim.cmd("filetype on")
vim.cmd("edit Library.fs")

-- Checking --version alone misses failures in project SDK discovery.
local ok = vim.wait(30000, function()
	for _, diagnostic in ipairs(vim.diagnostic.get(0)) do
		if diagnostic.source == "F# Compiler" and diagnostic.code == 1 and diagnostic.lnum == 1 then
			return true
		end
	end
end, 100)
assert(ok, "Expected FS0001 for the string assigned to an int, got " .. vim.inspect(vim.diagnostic.get(0)))
