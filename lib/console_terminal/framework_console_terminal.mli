(** Reviewed POSIX composition. Attach an adapter without probing a terminal.
    A selected interactive prompt requires an active Eio scheduler and a
    matching TTY on stdin and stderr. *)
val attach : Framework_console.terminal -> Framework_console.terminal
