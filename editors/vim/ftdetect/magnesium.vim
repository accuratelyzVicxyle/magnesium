" Magnesium source files. Vim's own filetype rules take *.mg to be Modula-3,
" so this uses `set filetype=` (which overrides) rather than `setfiletype`.
autocmd BufRead,BufNewFile *.mg set filetype=magnesium
