" Magnesium: comment format (for gc-style commenting plugins and `gq`) and indentation.
if exists("b:did_ftplugin")
  finish
endif
let b:did_ftplugin = 1

setlocal commentstring=//\ %s
setlocal comments=s1:/*,mb:*,ex:*/,://
setlocal formatoptions-=t formatoptions+=croql
setlocal cindent cinoptions=L0,(s,Ws,m1 expandtab shiftwidth=4 softtabstop=4

let b:undo_ftplugin = "setlocal commentstring< comments< formatoptions< cindent< cinoptions< expandtab< shiftwidth< softtabstop<"
