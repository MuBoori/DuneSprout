let names = [
  "sh"; "bash"; "dash"; "zsh"; "ksh"; "mksh"; "fish"; "csh"; "tcsh"; "ash"; "busybox"; "toybox"; "env"; "xargs";
  "nohup"; "nice"; "timeout"; "setsid"; "sudo"; "su"; "doas"; "ssh"; "perl"; "python"; "ruby"; "node"; "php"; "lua";
  "tclsh"; "awk"; "gawk"; "mawk"; "sed"; "find"; "make"; "git"; "tar"; "rsync";
  "nodejs"; "rbash"; "pwsh"; "luajit"; "gmake"; "bsdtar" ]

(* What may follow a known name in the name of another build of it. *)
let continues = function '0' .. '9' | '.' | '-' | '_' -> true | _ -> false

let refused name =
  let name = String.lowercase_ascii name in
  List.exists (fun known ->
    String.starts_with ~prefix:known name
    && (String.length name = String.length known || continues name.[String.length known])) names
