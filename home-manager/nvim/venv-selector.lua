local venv_selector = require("venv-selector")

-- Include the starting directory, without expanding literal '$' in paths.
local function ancestors(cwd)
	return vim.fs.parents(vim.fs.joinpath(cwd, "."))
end

-- The pinned selector's Pyright hook changes the first client globally.
-- Match the nearest workspace containing the directory we are activating in.
local function configure_pyright(_, python)
	local clients = vim.lsp.get_clients({ name = "pyright" })
	for dir in ancestors(vim.fn.getcwd()) do
		for _, client in ipairs(clients) do
			if client.root_dir == dir then
				client.settings = vim.tbl_deep_extend("force", client.settings, { python = { pythonPath = python } })
				client:notify("workspace/didChangeConfiguration", { settings = nil })
				return
			end
		end
	end
end

venv_selector.setup({
	changed_venv_hooks = { configure_pyright },
	name = { "venv", ".venv" },
	search_venv_managers = true,
})

vim.api.nvim_create_autocmd("VimEnter", {
	desc = "Auto select virtualenv Nvim open",
	pattern = "*",
	callback = function()
		-- Mystery: this seems to be being called twice whenever we open nvim
		local venv = vim.fn.findfile("pyproject.toml", vim.fn.getcwd() .. ";")
		if venv ~= "" then
			require("venv-selector").retrieve_from_cache()
		end
	end,
	once = true,
})

function SelectVenv()
	local old_path = vim.fn.getenv("PATH")
	vim.cmd("VenvSelectCached")
	local new_path = vim.fn.getenv("PATH")
	if old_path == new_path then
		-- Failed to source venv. Get the user to choose one.
		vim.cmd("VenvSelect")
	end
end

local function load_venv(venv_dir)
	local venv = require("venv-selector.venv")
	local entry = { value = venv_dir }
	venv.set_venv_and_system_paths(entry)
	if venv_selector.get_active_venv() == venv_dir then
		venv.cache_venv(entry)
	end
end

local function find_requirements(cwd)
	for dir in ancestors(cwd) do
		local path = vim.fs.joinpath(dir, "requirements.txt")
		local stat = vim.uv.fs_stat(path)
		if stat and stat.type == "file" then
			return path
		end
	end
end

function CreateVenv()
	local cwd = vim.fn.getcwd()
	local requirements_path = find_requirements(cwd)
	local project = requirements_path and vim.fs.dirname(requirements_path) or cwd
	local venv_dir = vim.fs.joinpath(project, ".venv")

	print("Creating virtual environment in " .. venv_dir)

	-- Use the project's interpreter from PATH.
	local ok, process = pcall(vim.system, { "python", "-m", "venv", venv_dir }, { text = true })
	if not ok then
		vim.notify("Could not start Python: " .. tostring(process), vim.log.levels.ERROR)
		return
	end
	local result = process:wait()
	if result.code ~= 0 or result.signal ~= 0 then
		vim.notify(
			"Could not create " .. venv_dir .. ": " .. vim.trim(result.stderr .. result.stdout),
			vim.log.levels.ERROR
		)
		return
	end

	-- Install requirements
	if requirements_path then
		print("Installing requirements from " .. requirements_path)
		local previous = venv_selector.get_active_venv()
		local context = BuildUtils.create_window()
		BuildUtils.run(
			venv_dir .. "/bin/python",
			{ "-m", "pip", "install", "-r", requirements_path },
			"pip install",
			context,
			function(_, _, _) end,
			function(_, code, signal)
				if code ~= 0 or signal ~= 0 then
					return
				end
				-- The selector uses the current working directory as the cache key.
				if vim.fn.getcwd() ~= cwd or venv_selector.get_active_venv() ~= previous then
					vim.notify(
						"Directory or environment changed. Skipping activation of " .. venv_dir,
						vim.log.levels.WARN
					)
					return
				end
				load_venv(venv_dir)
			end,
			project
		)
	else
		load_venv(venv_dir)
	end
end

do
	local whichkey = require("which-key")
	whichkey.add({
		{ "<localleader>pv", desc = "Python virtual environment-related commands" },
		{ "<localleader>pvc", CreateVenv, desc = "Create virtual environment" },
		{ "<localleader>pvl", SelectVenv, desc = "Load virtual environment" },
		{
			"<localleader>pvo",
			function()
				vim.cmd("VenvSelect")
			end,
			desc = "Choose (override) new virtual environment",
		},
	})
end
