-- Use the installed selector and real Python, but control pip's completion
-- without downloading anything or depending on the timing of a subprocess.
vim.opt.runtimepath:prepend(arg[1])
package.loaded["which-key"] = { add = function() end }
dofile(arg[2])
local selector = require("venv-selector")
local cache_file = require("venv-selector.config").settings.cache_file
local install
BuildUtils = {
	create_window = function() end,
	run = function(exe, args, _, _, _, complete)
		assert(not install)
		install = { exe = exe, args = args, complete = complete }
	end,
}

local root = vim.fn.getcwd()
local function project(name)
	install = nil
	selector.deactivate_venv()
	local dir = root .. "/" .. name
	vim.fn.mkdir(dir, "p")
	vim.api.nvim_set_current_dir(dir)
	return dir
end

local function check_activation(expected)
	assert(selector.get_active_venv() == expected)
	assert(vim.env.VIRTUAL_ENV == expected)
	local cached
	if vim.fn.filereadable(cache_file) == 1 then
		cached = vim.json.decode(vim.fn.readfile(cache_file)[1])[vim.fn.getcwd()]
	end
	assert((cached and cached.value) == expected)
end

local nested = project("with spaces/inner/src/tests")
local nearest = vim.fs.dirname(vim.fs.dirname(nested))
vim.fn.writefile({}, vim.fs.dirname(nearest) .. "/requirements.txt")
vim.fn.writefile({}, nearest .. "/requirements.txt")
CreateVenv()
assert(install and install.exe == nearest .. "/.venv/bin/python", "missed nearest requirements.txt")
assert(vim.deep_equal(install.args, { "-m", "pip", "install", "-r", nearest .. "/requirements.txt" }))
check_activation(nil)
install.complete(nil, 0, 0)
check_activation(nearest .. "/.venv")

local empty = project("no requirements")
CreateVenv()
assert(not install)
check_activation(empty .. "/.venv")

local broken = project("cannot create")
vim.fn.writefile({}, broken .. "/requirements.txt")
vim.fn.writefile({}, broken .. "/.venv")
CreateVenv()
assert(not install, "tried to install despite failed venv creation")
check_activation(nil)

for _, status in ipairs({ { 1, 0 }, { 0, 15 } }) do
	local dir = project("pip failure " .. status[1])
	vim.fn.writefile({}, dir .. "/requirements.txt")
	CreateVenv()
	assert(install and install.exe == dir .. "/.venv/bin/python")
	install.complete(nil, status[1], status[2])
	check_activation(nil)
end

-- The selector caches under the current directory at completion time.
local original = project("started here")
vim.fn.writefile({}, original .. "/requirements.txt")
CreateVenv()
local complete = install.complete
project("moved here")
complete(nil, 0, 0)
check_activation(nil)

project("no python")
vim.env.PATH = ""
CreateVenv()
assert(not install)
check_activation(nil)
