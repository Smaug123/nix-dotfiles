package.loaded["which-key"] = { add = function() end }
dofile(arg[1])
vim.bo.filetype = "xml"

-- An unversioned reference has nothing to edit locally. Don't even query NuGet.
vim.system = function()
	error("unexpected request")
end
for _, attribute in ipairs({ "Include", "Update" }) do
	for _, after in ipairs({
		"/>",
		'/><PackageReference Include="Other" Version="1.0.0" />',
		[[Label='Previously Version="1.0.2"' />]],
	}) do
		local line = "<PackageReference " .. attribute .. '="Central" ' .. after
		vim.api.nvim_set_current_line(line)
		UpdateNuGetVersion()
		assert(vim.api.nvim_get_current_line() == line)
	end
end

-- Exercise a cold cache for each package, with a long list of published versions.
local versions = {}
for i = 1, 250 do
	versions[i] = "1.0." .. i
end
vim.system = function(cmd)
	local result = { versions = versions }
	if cmd[#cmd] == "https://api.nuget.org/v3/index.json" then
		result = {
			resources = {
				{ ["@type"] = "PackageBaseAddress/3.0.0", ["@id"] = "https://example.org/packages/" },
				{ ["@type"] = "RegistrationsBaseUrl/3.6.0", ["@id"] = "https://example.org/registrations/" },
			},
		}
	else
		assert(cmd[#cmd]:match("/packages/test%d+/index%.json$"), cmd[#cmd])
	end
	return {
		wait = function()
			return { code = 0, signal = 0, stdout = vim.json.encode(result) }
		end,
	}
end

local displayed, select_version
package.loaded["telescope.finders"] = {
	new_table = function(opts)
		return vim.tbl_map(function(v)
			return opts.entry_maker(v)
		end, opts.results)
	end,
}
package.loaded["telescope.previewers"] = { new_buffer_previewer = function() end }
package.loaded["telescope.actions"] = { close = function() end }
package.loaded["telescope.actions.state"] = {
	get_selected_entry = function()
		return displayed[1]
	end,
}
package.loaded["telescope.pickers"] = {
	new = function(_, opts)
		return {
			find = function()
				displayed = opts.finder
				opts.attach_mappings(0, function(_, _, action)
					select_version = action
				end)
			end,
		}
	end,
}

local scans = 0
local get_lines = vim.api.nvim_buf_get_lines
vim.api.nvim_buf_get_lines = function(...)
	scans = scans + 1
	return get_lines(...)
end

local other = '<PackageReference Include="Other" Version="2.0.0" />'
local formats = {
	[[<PackageReference Include="Test%d" Version="%%s" />]],
	[[<PackageReference Include="Test%d" Condition="'$(TargetFrameworkVersion)' >= '8.0'" Version="%%s" />]],
	[[<PackageReference Update="Test%d" Label='See Include="OtherPackage"' Version="%%s" />]],
	[[<PackageReference Version = '%%s' Include='Test%d' />]],
	[[<PackageReference Include="Test%d" Label='Previously Version="1.0.2"' Version="%%s" />]],
}
for i, version in ipairs({ "1.0.2", "$(A)", "$(B)", "$(Missing)", "$(Cycle)" }) do
	local reference = formats[i]:format(i)
	vim.api.nvim_buf_set_lines(0, 0, -1, true, {
		reference:format(version) .. other,
		"<A>1.0.2</A>",
		"<B>$(A)</B>",
		"<Cycle>$(Cycle)</Cycle>",
	})
	scans, displayed = 0, nil
	UpdateNuGetVersion()
	assert(scans == (i == 1 and 0 or 1), version .. " caused " .. scans .. " buffer scans")
	assert(#displayed == #versions)
	for j, entry in ipairs(displayed) do
		local v = versions[#versions - j + 1]
		local current = i <= 3 and v == "1.0.2"
		assert(entry.display == (current and "[CURRENT] " or "") .. v, entry.display)
	end
	select_version(0)
	assert(vim.api.nvim_get_current_line() == reference:format("1.0.250") .. other)
end

-- A selection made after the original line changed must not overwrite it.
UpdateNuGetVersion()
vim.api.nvim_set_current_line(other)
select_version(0)
assert(vim.api.nvim_get_current_line() == other)
