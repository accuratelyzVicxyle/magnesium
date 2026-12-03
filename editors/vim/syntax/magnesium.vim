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
syn keyword mgBuiltin       alignof offsetof volatile_load volatile_store

" fn name(   fn Type.method(   and the generic forms   fn name[T](   fn Type[T].method[U](
syn match   mgMethodType    "\<\h\w*\%(\[[^\]]*\]\)\=\ze\." contained nextgroup=mgMethodDot
syn match   mgMethodDot     "\." contained nextgroup=mgFuncName
syn match   mgFuncName      "\<\h\w*\ze\s*\%(\[[^\]]*\]\s*\)\=(" contained

" priv before a top-level declaration (a keyword only there)
syn match   mgStorageCtx    "^\s*\zspriv\ze\s\+\%(fn\|struct\|enum\|const\|var\|type\|trait\)\>"

" `is` after an expression (`x is Some(v)`): a keyword only there, elsewhere a name
syn match   mgIsKeyword     "\%(\w\|[)\]]\)\s\+\zsis\ze\s\+[A-Za-z_(&*]"
" `_` in a pattern matches anything
syn match   mgWildcard      "\<_\>"

" struct Name / enum Name
syn match   mgTypeDecl      "\%(\<\%(struct\|enum\)\s\+\)\@<=\h\w*"

" union Name, packed struct|union, align(N) in front of a declaration or a field (all contextual)
syn match   mgStructureCtx  "\<union\ze\s\+\h\w*\s*\%(\[[^\]]*\]\s*\)\={"
syn match   mgTypeDecl      "\%(\<union\s\+\)\@<=\h\w*\ze\s*\%(\[[^\]]*\]\s*\)\={"
syn match   mgStorageCtx    "\<packed\ze\s\+\%(struct\|union\)\>"
syn match   mgStorageCtx    "\<align\ze\s*([^)]*)\s*\%(struct\>\|union\>\|packed\>\|var\>\|let\>\|align\>\|\h\w*\s*:\)"

" asm x86_64|aarch64 (operands) { "assembly" ... }: the strings are assembly text
syn region  mgAsm           matchgroup=mgAsmKeyword start="\<asm\ze\s\+\%(x86_64\|aarch64\)\>" end="}" contains=mgAsmArch,mgAsmWord,mgAsmRegister,mgAsmString,mgNumber,mgOperator,mgLineComment,mgBlockComment
syn keyword mgAsmArch       x86_64 aarch64 contained
syn keyword mgAsmWord       in out inout const clobber nomem reg freg memory flags contained
syn region  mgAsmString     start=+"+ skip=+\\\\\|\\"+ end=+"+ end=+$+ contained contains=mgAsmOperand,mgAsmMnemonic,mgAsmRegister,mgAsmNumber,mgAsmComment,mgAsmLabel,mgEscape
syn match   mgAsmOperand    "{{\|}}\|{\s*\w\+\s*\%(:\a\+\)\=\s*}" contained
syn match   mgAsmMnemonic   +\%(\%("\|:\)\s*\)\@<=\%(\%(lock\|rep\|repe\|repz\|repne\|repnz\)\s\+\)\=\a[a-z0-9.]*+ contained
syn match   mgAsmLabel      "[A-Za-z_.$][A-Za-z0-9_.$]*:" contained
syn match   mgAsmRegister   "\<\%([re]\=[abcd]x\|[re]\=[sd]i\|[re]\=[sb]p\|[abcd]l\|[sd]il\|[sb]pl\|r\%([89]\|1[0-5]\)[dwb]\=\|xmm\%([0-9]\|1[0-5]\)\)\>" contained
syn match   mgAsmRegister   "\<\%([xw]\%([12]\=[0-9]\|30\)\|[xw]zr\|w\=sp\|[bhsdqv]\%([12]\=[0-9]\|3[01]\)\%(\.\%(16b\|8b\|4h\|8h\|2s\|4s\|1d\|2d\|[bhsd]\)\)\=\)\>" contained
syn match   mgAsmNumber     "#\=-\=\<\%(0[xX]\x\+\|0[bB][01]\+\|\d\+\%(\.\d\+\)\=\)\>" contained
syn match   mgAsmComment    "\%(;\|//\)[^"]*" contained

" trait Name { ... } and impl Trait for Type (keywords only at the start of a top-level declaration)
syn match   mgStructureCtx  "^\s*\%(priv\s\+\)\=\zstrait\ze\s\+\h"
syn match   mgTypeDecl      "\%(^\s*\%(priv\s\+\)\=trait\s\+\)\@<=\h\w*"
syn match   mgStructureCtx  "^\s*\zsimpl\ze\s\+\h\w*\%(\.\h\w*\)\=\s\+for\>"
" `dyn` in the trait object type `*dyn Trait`; `Self`, the implementing type
syn match   mgDyn           "\*\@<=\s*\zsdyn\ze\s\+\h"
syn keyword mgSelfType      Self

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
" a tuple element: the number after a single `.` (`t.0`, `t.0.1`), not a number
syn match   mgTupleIndex    "\%(\.\.\)\@<!\%(\.\)\@<=\d\+"
" the parameters of a closure, `|a, b: T|` or `||`, where an expression starts
syn match   mgClosureParams "\%(\%([(,={]\|=>\)\s*\|\<return\s\+\)\@<=\%(||\||[^|]*|\)"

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
hi def link mgStructureCtx  Structure
hi def link mgDyn           StorageClass
hi def link mgSelfType      Type
hi def link mgFnKeyword     Keyword
hi def link mgOperatorWord  Operator
hi def link mgIsKeyword     Operator
hi def link mgWildcard      Special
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
hi def link mgTupleIndex    Identifier
hi def link mgClosureParams Special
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
hi def link mgStructureCtx  Structure
hi def link mgAsmKeyword    Keyword
hi def link mgAsmArch       Constant
hi def link mgAsmWord       StorageClass
hi def link mgAsmString     String
hi def link mgAsmOperand    Identifier
hi def link mgAsmMnemonic   Statement
hi def link mgAsmLabel      Label
hi def link mgAsmRegister   Type
hi def link mgAsmNumber     Number
hi def link mgAsmComment    Comment

let b:current_syntax = "magnesium"

let &cpo = s:cpo_save
unlet s:cpo_save
