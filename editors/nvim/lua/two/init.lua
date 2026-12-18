local M = {}

local defaults = {
  cmd = { 'two', '--lsp' },
  lsp = true,
  format_on_save = false,
  format_timeout_ms = 2000,
  folds = true,
}

M.options = vim.deepcopy(defaults)

function M.load_parser()
  local path = M.options.parser_path
  local ok, loaded, err = pcall(
    vim.treesitter.language.add, 'two', path and { path = path } or nil
  )
  if not ok then
    return false, loaded
  end
  return loaded, err
end

local function format(bufnr, quiet)
  local method = 'textDocument/formatting'
  local client = vim.lsp.get_clients({ name = 'two', bufnr = bufnr, method = method })[1]
  if not client then
    if not quiet then
      vim.notify('two: no attached language server supports formatting', vim.log.levels.WARN)
    end
    return
  end

  local params = {
    textDocument = vim.lsp.util.make_text_document_params(bufnr),
    options = {
      tabSize = vim.bo[bufnr].shiftwidth,
      insertSpaces = vim.bo[bufnr].expandtab,
    },
  }
  local response, err = client:request_sync(method, params, M.options.format_timeout_ms, bufnr)
  if err or (response and response.err) then
    vim.notify('two: formatting failed: ' .. (err or response.err.message), vim.log.levels.WARN)
  elseif response and response.result then
    vim.lsp.util.apply_text_edits(response.result, bufnr, client.offset_encoding)
  end
end

function M.attach(bufnr)
  local has_parser = M.load_parser()
  if has_parser then
    vim.treesitter.start(bufnr, 'two')
    vim.b.undo_ftplugin = vim.b.undo_ftplugin .. ' | lua vim.treesitter.stop()'
  end

  vim.api.nvim_buf_create_user_command(bufnr, 'TwoFormat', function()
    format(bufnr)
  end, { desc = 'Format this buffer with the two language server' })

  local group = vim.api.nvim_create_augroup('TwoBuffer' .. bufnr, { clear = true })
  vim.api.nvim_create_autocmd('BufWritePre', {
    group = group,
    buffer = bufnr,
    callback = function()
      if M.options.format_on_save then
        format(bufnr, true)
      end
    end,
  })
  vim.api.nvim_create_autocmd('BufWipeout', {
    group = group,
    buffer = bufnr,
    callback = function()
      vim.api.nvim_del_augroup_by_id(group)
    end,
  })

  if has_parser and M.options.folds then
    local function apply_folds()
      for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
        vim.wo[win][0].foldmethod = 'expr'
        vim.wo[win][0].foldexpr = 'v:lua.vim.treesitter.foldexpr()'
      end
    end
    apply_folds()
    vim.api.nvim_create_autocmd('BufWinEnter', {
      group = group,
      buffer = bufnr,
      callback = apply_folds,
    })
    vim.b.undo_ftplugin = vim.b.undo_ftplugin .. ' | setlocal foldmethod< foldexpr<'
  end

  vim.b.undo_ftplugin = vim.b.undo_ftplugin
    .. ' | delcommand -buffer TwoFormat | lua vim.api.nvim_del_augroup_by_id(' .. group .. ')'
end

function M.setup(opts)
  M.options = vim.tbl_extend('force', defaults, opts or {})

  vim.lsp.config('two', {
    cmd = M.options.cmd,
    filetypes = { 'two' },
    root_dir = function(bufnr, on_dir)
      local filename = vim.api.nvim_buf_get_name(bufnr)
      if filename ~= '' and vim.fn.executable(M.options.cmd[1]) == 1 then
        -- The project file two.ton marks the root, as for the two command.
        on_dir(vim.fs.root(filename, 'two.ton') or vim.fs.dirname(filename))
      end
    end,
  })
  vim.lsp.enable('two', M.options.lsp)
end

return M
