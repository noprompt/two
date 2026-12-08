" Vim syntax for Two (doc/two.md)
if exists('b:current_syntax') | finish | endif

syn match   twoComment   "///.*$" contains=@Spell
syn region  twoString    start=+"+ skip=+\\.+ end=+"+
syn region  twoBytes     start=+\<[xb]"+ skip=+\\.+ end=+"+
syn match   twoNumber    "\(^\|[^A-Za-z0-9_/?:^@.!-]\)\zs-\=\d\+\(\.\d\+\)\=\([eE][-+]\=\d\+\)\="
syn match   twoNumber    "\<\(inf\|nan\)\>"
syn match   twoVariable  "?'[A-Za-z0-9_-]\+"
syn match   twoCustom    "[A-Za-z0-9_/-]*@!\=[A-Za-z0-9_-]\+'[A-Za-z0-9_-]\+"
syn match   twoSymbol    "\([A-Za-z0-9_/-]\+\)\=:[A-Za-z][A-Za-z0-9_-]*"
syn match   twoSet       "\([A-Za-z0-9_/-]\+\)\=\^[A-Za-z][A-Za-z0-9_-]*"
syn match   twoCall      "\(\<exe\s\+\)\@<=[A-Za-z0-9_/-]*[.!][A-Za-z0-9_-]\+"
syn match   twoDefine    "^\s*[.!][A-Za-z0-9_-]\+"
syn match   twoDefine    "^[\^@]!\=[A-Za-z0-9_-]\+"
syn match   twoOperator  "\\\.\||\|;\|\*\|+"
syn keyword twoControl   get set nop die exe new all any one job
syn keyword twoDeclare   req end
syn keyword twoFunction  many char byte sized in max min utf8 latin1 utf16le utf16be
syn match   twoFunction  "\<[uif]\(8\|16\|32\|64\)\(le\|be\)\=\ze("

hi def link twoComment   Comment
hi def link twoString    String
hi def link twoBytes     String
hi def link twoNumber    Number
hi def link twoVariable  Identifier
hi def link twoCustom    Identifier
hi def link twoSymbol    Constant
hi def link twoSet       Type
hi def link twoCall      Function
hi def link twoDefine    Function
hi def link twoOperator  Operator
hi def link twoControl   Keyword
hi def link twoDeclare   PreProc
hi def link twoFunction  Special

let b:current_syntax = 'two'
