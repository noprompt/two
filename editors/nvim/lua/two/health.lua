local M = {}

function M.check()
  vim.health.start('two')
  local executable = vim.fn.exepath('two')
  if executable == '' then
    vim.health.warn('two was not found on PATH')
  else
    vim.health.ok('two on PATH: ' .. executable)
  end

  local two = require('two')
  local installed, parser_error = two.load_parser()
  if installed then
    vim.health.ok('Tree-sitter parser installed')
  else
    vim.health.warn('two Tree-sitter parser unavailable: ' .. tostring(parser_error),
      'See :help two-parser. Vim syntax highlighting is available.')
  end

  local cmd = two.options.cmd
  if vim.fn.executable(cmd[1]) ~= 1 then
    vim.health.error('Cannot start the configured language server: ' .. cmd[1])
    return
  end

  local exited, initialized, failure
  local ok, rpc = pcall(vim.lsp.rpc.start, cmd, {
    on_exit = function(code)
      exited = code
    end,
    on_error = function(_, err)
      failure = tostring(err)
    end,
  }, { detached = false })
  if not ok then
    vim.health.error('Language server could not start: ' .. tostring(rpc))
    return
  end
  local sent = rpc.request('initialize', {
    processId = vim.fn.getpid(),
    capabilities = vim.empty_dict(),
  }, function(err, result)
    failure = err and err.message
    initialized = result and type(result.capabilities) == 'table'
  end)
  if sent then
    vim.wait(2000, function()
      return exited ~= nil or initialized or failure
    end)
  end
  if not rpc.is_closing() then
    rpc.terminate()
  end

  if initialized then
    vim.health.ok('Language server answered initialize: ' .. table.concat(cmd, ' '))
  else
    vim.health.error('Language server initialization failed: '
      .. (failure or (exited and 'exit ' .. exited) or 'no initialize response'))
  end
end

return M
