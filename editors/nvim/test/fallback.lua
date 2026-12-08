local repo = assert(vim.env.TWO_TEST_REPO)
vim.opt.runtimepath:prepend(repo .. '/editors/nvim')
vim.cmd('filetype plugin on')
vim.cmd('syntax on')
vim.cmd.edit(repo .. '/examples/hello.two')

assert(vim.bo.filetype == 'two', 'expected Two filetype')
assert(vim.bo.commentstring == '/// "%s"', 'expected Two comments')
assert(not vim.treesitter.highlighter.active[vim.api.nvim_get_current_buf()], 'parser unexpectedly loaded')
assert(vim.fn.synIDattr(vim.fn.synID(7, 16, 1), 'name') == 'twoString', 'expected Vim syntax fallback')
vim.api.nvim_buf_set_lines(0, 0, -1, false, {
  [[.a { (set 0 ; /// [?'x .f "doc"] ) get ?'y }]],
  [[.b { /// max(1 2) +]],
  [[         3 }]],
  [[.c { /// mod/a.f///!end }]],
})
local function group(line, text, offset)
  local column = assert(vim.fn.getline(line):find(text, 1, true))
  local id = vim.fn.synID(line, column + (offset or 0), 1)
  return vim.fn.synIDattr(vim.fn.synIDtrans(id), 'name')
end
assert(group(1, '///') == 'Comment')
assert(group(1, ".f") == 'Comment')
assert(group(1, ') get') ~= 'Comment')
assert(group(1, "?'y") == 'Identifier')
assert(group(2, 'max') == 'Comment')
assert(group(3, '3') == 'Comment')
assert(group(4, '!end') == 'Comment')
print('Passed Vim syntax fallback without parser')
