dofile(arg[1])
dofile(arg[2])

local dir = vim.fn.getcwd() .. "/Test project"
local project = dir .. "/Tests.fsproj"
vim.fn.mkdir(dir)
vim.g.current_sln_path = vim.fn.getcwd() .. "/Tests.slnx"
vim.fn.writefile({ '<Solution><Project Path="Test project/Tests.fsproj" /></Solution>' }, vim.g.current_sln_path)
vim.fn.writefile({ '<PackageReference Include="Microsoft.NET.Test.Sdk" />' }, project)
vim.api.nvim_buf_set_name(0, dir .. "/Tests.fs")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "module Sample", "[<Test>]", "let example () = ()" })
vim.api.nvim_win_set_cursor(0, { 3, 0 })

vim.env.VSTEST_HOST_DEBUG = "0"
vim.env.DOTNET_ROOT = "/project shell/sdk=8"

local function check(debug_tests, filter)
	local requests = {}
	package.loaded.dap = {
		run = function(config)
			table.insert(requests, config)
			vim.fn.writefile({}, dir .. "/attached")
		end,
	}
	debug_tests()
	local done = vim.wait(5000, function()
		return vim.fn.filereadable(dir .. "/done") == 1
	end)
	local expected = { "1", vim.env.DOTNET_ROOT, "test", "--no-build", project }
	if filter then
		vim.list_extend(expected, { "--filter", "FullyQualifiedName~" .. filter })
	end
	assert(vim.fn.filereadable(dir .. "/invocation") == 1, "dotnet test did not start in the project directory")
	local invocation = vim.fn.readfile(dir .. "/invocation")
	assert(vim.deep_equal(invocation, expected), vim.inspect(invocation))
	assert(vim.env.VSTEST_HOST_DEBUG == "0")
	assert(done, "Test host did not receive an attach request while running")
	assert(#requests == 1, vim.inspect(requests))
	local request = requests[1]
	assert(
		request.type == "coreclr" and request.request == "attach" and request.processId == 12345,
		vim.inspect(request)
	)
	for _, name in ipairs({ "attached", "invocation", "done" }) do
		vim.fn.delete(dir .. "/" .. name)
	end
end

check(DebugTestAtCursor, "example")
check(DebugTestFixture, "Sample")
check(DebugAllTestsInProject)
