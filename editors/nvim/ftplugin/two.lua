if vim.b.did_ftplugin then
  return
end
vim.b.did_ftplugin = true

vim.bo.commentstring = '/// %s'
vim.bo.comments = ':///'
vim.bo.expandtab = true
vim.bo.shiftwidth = 3
vim.bo.softtabstop = 3

vim.b.undo_ftplugin = 'setlocal commentstring< comments< expandtab< shiftwidth< softtabstop<'
require('two').attach(vim.api.nvim_get_current_buf())
