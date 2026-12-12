local repo = assert(vim.env.TWO_TEST_REPO)
local scratch = assert(vim.env.TWO_TEST_TMP)
local api = vim.api

vim.opt.runtimepath:prepend(repo .. '/editors/nvim')
vim.opt.runtimepath:prepend(scratch .. '/runtime')
vim.cmd('filetype plugin on')
vim.cmd('syntax on')
require('two').setup()

local function wait_for(predicate, message)
  assert(vim.wait(5000, predicate, 20), message)
end

local function attached(bufnr)
  return vim.lsp.get_clients({ name = 'two', bufnr = bufnr })[1]
end

local function edit(path)
  vim.cmd.edit(path)
  local bufnr = api.nvim_get_current_buf()
  assert(vim.bo[bufnr].filetype == 'two', 'expected Two filetype for ' .. path)
  return bufnr
end

vim.cmd('checkhealth two')
local health = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
for _, expected in ipairs({ 'two on PATH', 'Tree-sitter parser installed', 'Language server answered initialize' }) do
  assert(health:find(expected, 1, true), health)
end
print('Passed health check')

local example = edit(repo .. '/examples/hello.two')
assert(vim.bo.commentstring == '/// "%s"')
assert(vim.treesitter.highlighter.active[example], 'Tree-sitter highlighter did not start')
assert(vim.wo.foldmethod == 'expr' and vim.wo.foldexpr == 'v:lua.vim.treesitter.foldexpr()')
vim.cmd('normal! zM')
wait_for(function() return vim.fn.foldclosed(3) == 3 end, 'expected the example word to fold')
wait_for(function() return attached(example) end, 'language server did not attach to example')
assert(attached(example).config.root_dir == repo .. '/examples', 'expected file directory as root')

local function check_captures(bufnr, expected)
  local query = assert(vim.treesitter.query.get('two', 'highlights'))
  local root = vim.treesitter.get_parser(bufnr, 'two'):parse()[1]:root()
  assert(not root:has_error(), 'example has a Tree-sitter parse error')
  for id, node in query:iter_captures(root, bufnr) do
    local capture = query.captures[id]
    if expected[capture] == vim.treesitter.get_node_text(node, bufnr) then
      expected[capture] = nil
    end
  end
  assert(next(expected) == nil, 'missing highlights: ' .. vim.inspect(expected))
end

check_captures(example, {
  keyword = 'exe',
  ['keyword.import'] = 'req',
  ['function'] = '!main',
  ['function.call'] = 'std/io!stdout',
  string = [["hello, world\n"]],
  variable = '?\'out',
})
check_captures(example, { ['function.call'] = 'std/io.ok' })
local nl = edit(repo .. '/examples/nl.two')
check_captures(nl, { constant = 'std/io:read' })
local comments = edit(repo .. '/interp/test/comments.two')
check_captures(comments, { comment = [=[/// "Adds one."]=] })
check_captures(comments, { comment = [=[/// [?'unbound missing@!kind'v !each-line .f]]=] })
assert(vim.treesitter.query.get('two', 'locals'))
print('Passed filetype, comments, highlights, folding and example LSP attachment')

local project = scratch .. '/project'
vim.fn.mkdir(project .. '/nested', 'p')
vim.fn.writefile({ '{}' }, project .. '/two.ton')
vim.fn.writefile({ '.value { get 1 }' }, project .. '/a.two')
local target = project .. '/nested/main.two'
local source = { 'req a', '.main {  exe a.value   get "é" }' }
vim.fn.writefile(source, target)
local bufnr = edit(target)
wait_for(function() return attached(bufnr) end, 'language server did not attach to nested file')
local client = attached(bufnr)
assert(client.config.root_dir == project, 'expected ancestor two.ton')

local function oracle(lines)
  local input = scratch .. '/format-input.two'
  vim.fn.writefile(lines, input)
  local result = vim.system({ 'two', '--fmt', input }, { text = true }):wait()
  assert(result.code == 0, result.stderr)
  return result.stdout
end

local function buffer_text()
  return table.concat(api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n') .. '\n'
end

vim.cmd('silent write')
assert(buffer_text() == table.concat(source, '\n') .. '\n', 'format-on-save should default to off')

local unsaved = { 'req a', '.main {   get "é"  exe a.value }' }
api.nvim_buf_set_lines(bufnr, 0, -1, false, unsaved)
vim.cmd.TwoFormat()
assert(buffer_text() == oracle(unsaved), ':TwoFormat did not match two --fmt on unsaved text')

require('two').setup({ format_on_save = true })
api.nvim_buf_set_lines(bufnr, 0, -1, false, source)
vim.cmd('silent write')
assert(table.concat(vim.fn.readfile(target), '\n') .. '\n' == oracle(source),
  'format-on-save did not write the formatter output')
print('Passed project root, :TwoFormat and opt-in format-on-save')

api.nvim_buf_set_lines(bufnr, 0, -1, false, { '.broken { get }' })
local namespace = vim.lsp.diagnostic.get_namespace(client.id)
wait_for(function()
  for _, diagnostic in ipairs(vim.diagnostic.get(bufnr, { namespace = namespace })) do
    if diagnostic.severity == vim.diagnostic.severity.ERROR
      and diagnostic.message:find('expected a pattern', 1, true) then
      return true
    end
  end
end, 'language server did not publish the syntax error')
print('Passed live LSP diagnostics')
