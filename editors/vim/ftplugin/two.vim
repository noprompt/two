if exists('b:did_ftplugin') | finish | endif
let b:did_ftplugin = 1
setlocal commentstring=///\ %s
setlocal comments=:///
setlocal iskeyword+=-,/,!,?
setlocal expandtab shiftwidth=3 softtabstop=3
if executable('two')
  setlocal formatprg=two\ --fmt\ /dev/stdin
endif
