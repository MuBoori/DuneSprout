(** The names of known shells, interpreters and launchers (outbound-02; spec
    P5, N14 and Amendment 3): defence in depth, the control is the review of a
    declaration and the operator's digest. *)

(** Whether a file's base name is one of them, in any letter case, or continues
    one with a digit, [.], [-] or [_], as in [python3.13t] and [bash-5.2]. This
    also refuses some harmless names, such as [git-lfs]; the operator can
    install such a program under another name. *)
val refused : string -> bool
