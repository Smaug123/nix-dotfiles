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
	run = function(exe, args, _, _, _, complete, cwd)
		assert(not install)
		install = { exe = exe, args = args, complete = complete, cwd = cwd }
	end,
}

local root = vim.fn.getcwd()
local function project(name)
	install = nil
	selector.deactivate_venv()
	local dir = root .. "/" .. name
	vim.fn.mkdir(dir, "p")
	assert(vim.uv.chdir(dir))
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

vim.env.PROJECT = "expanded"
local nested = project("with spaces/$PROJECT/src/tests")
local nearest = vim.fs.dirname(vim.fs.dirname(nested))
local function pyright(dir)
	return { root_dir = dir, attached_buffers = {}, settings = {}, notify = function() end }
end
local unrelated = pyright(root .. "/other")
local target = pyright(nearest)
local get_clients = vim.lsp.get_clients
vim.lsp.get_clients = function(filter)
	if filter and filter.name == "pyright" then
		return { unrelated, target }
	end
	return get_clients(filter)
end
vim.fn.writefile({}, vim.fs.dirname(nearest) .. "/requirements.txt")
vim.fn.writefile({}, nearest .. "/requirements.txt")
CreateVenv()
assert(install and install.exe == nearest .. "/.venv/bin/python", "missed nearest requirements.txt")
assert(install.cwd == nearest and vim.fn.getcwd() == nested, "only pip should run in the project root")
assert(vim.deep_equal(install.args, { "-I", "-m", "pip", "install", "-r", nearest .. "/requirements.txt" }))
check_activation(nil)
install.complete(nil, 0, 0)
check_activation(nearest .. "/.venv")
assert(not unrelated.settings.python)
assert(target.settings.python.pythonPath == install.exe)

local empty = project("no requirements")
target = pyright(nil)
target.attached_buffers[vim.api.nvim_get_current_buf()] = true
CreateVenv()
assert(not install)
check_activation(empty .. "/.venv")
assert(not unrelated.settings.python)
assert(target.settings.python.pythonPath == empty .. "/.venv/bin/python")

-- A file in a nested workspace takes precedence over a client rooted at cwd.
unrelated = pyright(empty)
target = pyright(empty .. "/pkg")
target.attached_buffers[vim.api.nvim_get_current_buf()] = true
selector.retrieve_from_cache()
assert(not unrelated.settings.python and target.settings.python.pythonPath == empty .. "/.venv/bin/python")

-- The selector calls the hook before Telescope closes its prompt.
local origin = vim.api.nvim_get_current_win()
target = pyright(nil)
target.attached_buffers[vim.api.nvim_get_current_buf()] = true
vim.cmd("new")
vim.bo.filetype = "TelescopePrompt"
package.loaded["telescope.actions.state"] = {
	get_current_picker = function()
		return { original_win_id = origin }
	end,
}
require("venv-selector.venv").set_venv_and_system_paths({ value = empty .. "/.venv" })
assert(not unrelated.settings.python and target.settings.python.pythonPath == empty .. "/.venv/bin/python")
vim.cmd("close")
vim.lsp.get_clients = get_clients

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

-- A manual choice wins even if pip completes in the same directory.
local manual = project("manual")
vim.fn.writefile({}, manual .. "/requirements.txt")
CreateVenv()
local entry = { value = empty .. "/.venv" }
local venv = require("venv-selector.venv")
venv.set_venv_and_system_paths(entry)
venv.cache_venv(entry)
install.complete(nil, 0, 0)
check_activation(entry.value)

-- Explicitly choosing the already active environment is also a selection.
install = nil
CreateVenv()
selector.retrieve_from_cache()
install.complete(nil, 0, 0)
check_activation(entry.value)

install = nil
CreateVenv()
selector.deactivate_venv()
install.complete(nil, 0, 0)
assert(not selector.get_active_venv(), "overrode a manual deactivation")
selector.retrieve_from_cache()
check_activation(entry.value)

project("no python")
vim.env.PATH = ""
CreateVenv()
assert(not install)
check_activation(nil)
