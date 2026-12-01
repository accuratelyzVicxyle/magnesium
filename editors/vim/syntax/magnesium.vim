" Vim syntax file
" Language:    Magnesium (.mg)
" Repository:  https://github.com/accuratelyzVicxyle/magnesium
" Install:     see editors/README.md

if exists("b:current_syntax")
  finish
endif

let s:cpo_save = &cpo
set cpo&vim

syn case match

" Keywords
syn keyword mgConditional   if else match
syn keyword mgRepeat        while for loop
syn keyword mgKeyword       in break continue return defer errdefer try
syn keyword mgInclude       import
syn keyword mgStorage       let var const
syn keyword mgStructure     struct enum
syn keyword mgFnKeyword     fn nextgroup=mgFuncName,mgMethodType skipwhite
syn keyword mgOperatorWord  as sizeof
syn keyword mgBoolean       true false
syn keyword mgConstant      null undefined OS_MACOS OS_LINUX ARCH_X86_64 ARCH_AARCH64
syn keyword mgType          i8 i16 i32 i64 u8 u16 u32 u64 isize usize f32 f64 bool void
syn keyword mgBuiltin       print println printf printfln eprintf eprintfln format syscall sqrt mem_copy mem_fill assert

" fn name(   fn Type.method(   and the generic forms   fn name[T](   fn Type[T].method[U](
syn match   mgMethodType    "\<\h\w*\%(\[[^\]]*\]\)\=\ze\." contained nextgroup=mgMethodDot
syn match   mgMethodDot     "\." contained nextgroup=mgFuncName
syn match   mgFuncName      "\<\h\w*\ze\s*\%(\[[^\]]*\]\s*\)\=(" contained

" priv before a top-level declaration (a keyword only there)
syn match   mgStorageCtx    "^\s*\zspriv\ze\s\+\%(fn\|struct\|enum\|const\|var\|type\)\>"

" struct Name / enum Name
syn match   mgTypeDecl      "\%(\<\%(struct\|enum\)\s\+\)\@<=\h\w*"

" type Name = T;  (`type` is a keyword only at the start of a top-level declaration)
syn match   mgTypeKeyword   "\%(^\s*\%(priv\s\+\)\=\)\@<=type\ze\s\+\h\w*\s*\%(\[[^\]]*\]\s*\)\=="
syn match   mgTypeDecl      "\%(^\s*\%(priv\s\+\)\=type\s\+\)\@<=\h\w*\ze\s*\%(\[[^\]]*\]\s*\)\=="

" the `[]` of a slice type, and the `len` / `ptr` of slices and arrays
syn match   mgSliceType     "\[\]\ze\s*[*\[A-Za-z_]"
syn match   mgProperty      "\.\@<=\%(len\|ptr\)\>\%(\s*(\)\@!"

" Operators (defined first: for matches starting at the same place, Vim prefers the
" item defined last, so comments must come after the `/` operator)
syn match   mgOperator      "=>\|\.\.=\=\|[-+*/%&|^~!<>=]"

" Numbers (order matters: later matches win when they start at the same place)
syn match   mgNumber        "\<\d[0-9_]*\>"
syn match   mgNumber        "\<0[xX][0-9A-Fa-f_]\+\>"
syn match   mgNumber        "\<0[bB][01_]\+\>"
syn match   mgNumber        "\<0[oO][0-7_]\+\>"
syn match   mgFloat         "\<\d[0-9_]*\.\d[0-9_]*\%([eE][+-]\=\d\+\)\=\>"
syn match   mgFloat         "\<\d[0-9_]*[eE][+-]\=\d\+\>"

" Strings and characters
syn match   mgEscapeError   "\\." contained
syn match   mgEscape        "\\\%([ntr0e\\"']\|x\x\x\)" contained
syn region  mgString        start=+"+ skip=+\\\\\|\\"+ end=+"+ end=+$+ contains=mgEscape,mgEscapeError,@Spell
syn match   mgCharacter     "'\%([^'\\]\|\\\%([ntr0e\\"']\|x\x\x\)\)'"

" Comments (block comments do not nest)
syn keyword mgTodo          TODO FIXME XXX NOTE contained
syn match   mgLineComment   "//.*$" contains=mgTodo,@Spell
syn region  mgBlockComment  start="/\*" end="\*/" contains=mgTodo,@Spell

hi def link mgConditional   Conditional
hi def link mgRepeat        Repeat
hi def link mgKeyword       Keyword
hi def link mgInclude       Include
hi def link mgStorage       StorageClass
hi def link mgStorageCtx    StorageClass
hi def link mgStructure     Structure
hi def link mgFnKeyword     Keyword
hi def link mgOperatorWord  Operator
hi def link mgBoolean       Boolean
hi def link mgConstant      Constant
hi def link mgType          Type
hi def link mgBuiltin       Function
hi def link mgMethodType    Type
hi def link mgFuncName      Function
hi def link mgTypeDecl      Type
hi def link mgTypeKeyword   Structure
hi def link mgSliceType     Type
hi def link mgProperty      Identifier
hi def link mgNumber        Number
hi def link mgFloat         Float
hi def link mgString        String
hi def link mgCharacter     Character
hi def link mgEscape        SpecialChar
hi def link mgEscapeError   Error
hi def link mgTodo          Todo
hi def link mgLineComment   Comment
hi def link mgBlockComment  Comment
hi def link mgOperator      Operator

let b:current_syntax = "magnesium"

let &cpo = s:cpo_save
unlet s:cpo_save
