" Vim syntax for Two (doc/two.md)
if exists('b:current_syntax') | finish | endif

" Follow the operand and its infix operators, allowing whitespace and nested
" delimiters. Closing delimiters outside the operand retain their own syntax.
syn match twoComment "///" nextgroup=@twoCommentOperand skipwhite skipnl skipempty
syn cluster twoCommentOperand contains=twoCommentAtom,twoCommentString,twoCommentList,twoCommentSet,twoCommentVector,twoCommentParens
syn cluster twoCommentTail contains=twoCommentOperator,twoCommentWidth
syn match twoCommentAtom /\%([A-Za-z0-9_?:^@!-]\|\.[A-Za-z0-9_-]\)\%([A-Za-z0-9_?:^@.!'-]\|\/\%(\/\/\)\@!\)*/ contained nextgroup=@twoCommentTail skipwhite skipnl skipempty
syn match twoCommentOperator /\\\.\|\.\%([A-Za-z0-9_-]\)\@!\|[+*]/ contained nextgroup=@twoCommentOperand skipwhite skipnl skipempty
syn match twoCommentWidth /\S\@<=\^\%([ui][0-9]\+\|f\%(8\%(e[45]m[23]\)\=\|16\|32\|64\)\)/ contained nextgroup=twoCommentOperator skipwhite skipnl skipempty
syn region twoCommentList start=/\[/ end=/\]/ contained contains=@twoCommentOperand nextgroup=@twoCommentTail skipwhite skipnl skipempty
syn region twoCommentSet start=/{/ end=/}/ contained contains=@twoCommentOperand nextgroup=@twoCommentTail skipwhite skipnl skipempty
syn region twoCommentVector start=/</ end=/>/ contained contains=@twoCommentOperand nextgroup=@twoCommentTail skipwhite skipnl skipempty
syn region twoCommentParens start=/\%([A-Za-z0-9^_-]\+\)\=(/ end=/)/ contained contains=@twoCommentOperand nextgroup=@twoCommentTail skipwhite skipnl skipempty
syn region twoCommentString start=/[bx]\="/ skip=/\\./ end=/"/ contained contains=@Spell nextgroup=@twoCommentTail skipwhite skipnl skipempty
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
syn keyword twoControl   get set die exe new all any one job
syn keyword twoDeclare   req end
syn keyword twoFunction  many char byte sized in max min utf8 latin1 utf16le utf16be
syn match   twoFunction  "\<[uif]\(8\|16\|32\|64\)\(le\|be\)\=\ze("

hi def link twoComment   Comment
for s:part in ['Atom', 'Operator', 'Width', 'List', 'Set', 'Vector', 'Parens', 'String']
  execute 'hi def link twoComment' . s:part . ' twoComment'
endfor
unlet s:part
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
