-- Load the same initLua as Home Manager, without starting the UI plugins.
package.loaded["which-key"] = { add = function() end }
for _, name in ipairs({ "pickers", "actions.state", "actions", "finders", "config" }) do
	package.loaded["telescope." .. name] = {}
end
dofile(arg[1])

local function contents()
	return vim.api.nvim_buf_get_lines(0, 0, -1, true)
end

local error_message
vim.notify = function(message, level)
	if level == vim.log.levels.ERROR then
		error_message = message
	end
end

for _, input in ipairs({ { "" }, { "{" }, { '{"key":', "  42,}" }, { "true false" } }) do
	vim.api.nvim_buf_set_lines(0, 0, -1, true, input)
	local tick = vim.b.changedtick
	error_message = nil
	FormatJson()
	assert(vim.b.changedtick == tick and vim.deep_equal(contents(), input), "overwrote " .. vim.inspect(input))
	assert(error_message and #error_message > 0, "missing diagnostic")
end

-- Formatting must work outside a project shell, even with no Python on PATH.
vim.env.PATH = ""
vim.env.LC_ALL = "en_US.ISO8859-1"
vim.env.PYTHONUTF8 = "1"
for _, value in ipairs({ false, 0, vim.NIL, "café\nβ", { 1, true, vim.NIL }, { name = "value" } }) do
	vim.api.nvim_buf_set_lines(0, 0, -1, true, { vim.json.encode(value) })
	FormatJson()
	local formatted = contents()
	assert(vim.deep_equal(vim.json.decode(table.concat(formatted, "\n")), value))
	assert(formatted[#formatted] ~= "")
	FormatJson()
	assert(vim.deep_equal(contents(), formatted))
end
assert(vim.deep_equal(contents(), { "{", '    "name": "value"', "}" }))

-- Keep marks on surviving lines when the buffer shrinks, grows or stays the same size.
local changes, byte_changes = 0, 0
vim.api.nvim_buf_attach(0, false, {
	on_lines = function()
		changes = changes + 1
	end,
	on_bytes = function()
		byte_changes = byte_changes + 1
	end,
})
for _, tail in ipairs({ { "2", "]" }, { "2]" }, { "2", "", "]" } }) do
	vim.api.nvim_buf_set_lines(0, 0, -1, true, vim.list_extend({ "[", "    1," }, tail))
	local marks = { "a", "A", "<", ">" }
	for _, mark in ipairs(marks) do
		vim.api.nvim_buf_set_mark(0, mark, 2, 4, {})
	end
	vim.api.nvim_win_set_cursor(0, { 2, 4 })
	vim.cmd("normal! gg")
	local jumps = vim.fn.getjumplist()
	local previous = vim.fn.getpos("''")
	changes = 0
	FormatJson()
	assert(changes <= 4, "expected bounded change notifications, got " .. changes)
	assert(vim.deep_equal(contents(), { "[", "    1,", "    2", "]" }))
	for _, mark in ipairs(marks) do
		assert(vim.deep_equal(vim.api.nvim_buf_get_mark(0, mark), { 2, 4 }), "moved mark " .. mark)
	end
	assert(vim.deep_equal(jumps, vim.fn.getjumplist()), "moved jump history")
	assert(vim.deep_equal(previous, vim.fn.getpos("''")), "lost previous context")
end

-- Tree-sitter receives byte changes, while LSP clients receive line changes.
local many = { "[" }
for i = 1, 1000 do
	many[#many + 1] = "{"
	many[#many + 1] = i == 1000 and "}" or "},"
end
many[#many + 1] = "]"
vim.api.nvim_buf_set_lines(0, 0, -1, true, many)
changes, byte_changes = 0, 0
FormatJson()
assert(vim.api.nvim_buf_line_count(0) == 1002)
assert(changes <= 4 and byte_changes <= 4, ("got %d line and %d byte changes"):format(changes, byte_changes))

vim.api.nvim_buf_set_lines(0, 0, -1, true, { "[", "    1,", "    2,", "3,4]" })
vim.cmd("2,3fold")
FormatJson()
assert(vim.api.nvim_buf_line_count(0) == 6)
assert(vim.fn.foldclosed(2) == 2 and vim.fn.foldclosedend(2) == 3, "lost fold")
vim.cmd("normal! zE")

-- Positions on removed lines need normal editor adjustment, not lockmarks.
vim.api.nvim_buf_set_lines(0, 0, -1, true, { "[", "1", "", "]" })
vim.cmd("clearjumps")
vim.api.nvim_buf_set_mark(0, "b", 3, 0, {})
vim.cmd("normal! GmAgg")
FormatJson()
local last = vim.api.nvim_buf_line_count(0)
assert(last == 3)
assert(vim.fn.line("'[") == 1 and vim.fn.line("']") == last, "incorrect change marks")
assert(vim.api.nvim_buf_get_mark(0, "b")[1] == last, "lost mark on new last line")
assert(vim.api.nvim_buf_get_mark(0, "A")[1] <= last, "mark beyond end of buffer")
for _, jump in ipairs(vim.fn.getjumplist()[1]) do
	assert(jump.lnum <= last, "jump beyond end of buffer")
end

vim.api.nvim_buf_set_lines(0, 0, -1, true, { "[", "1", "]", "" })
vim.cmd("normal! 3Gi \027gg")
local insert = vim.fn.getpos("'^")
FormatJson()
assert(vim.deep_equal(insert, vim.fn.getpos("'^")), "lost last insert position")

vim.env.NO_COLOR = nil
vim.env.FORCE_COLOR = "1"
vim.env.PYTHON_COLORS = "0"
vim.api.nvim_buf_set_lines(0, 0, -1, true, { '{"a":1}' })
FormatJson()
assert(vim.deep_equal(contents(), { "{", '    "a": 1', "}" }), "unexpected colour escapes")
