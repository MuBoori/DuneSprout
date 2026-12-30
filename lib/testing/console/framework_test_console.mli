(** Run a disposable fixture executable under Eio without a shell. Commands
    inherit an empty environment. Captured streams are opaque and assertion
    errors do not expose their bytes, argv, paths or stdin. *)
type program
type response
type error = Invalid_input | Process | Timeout | Too_large
type assertion = Exit_mismatch | Output_mismatch | Invalid_json | Error_mismatch

val program : mgr:_ Eio.Process.mgr -> clock:_ Eio.Time.Mono.t -> cwd:Eio.Fs.dir_ty Eio.Path.t ->
  executable:string -> (program, error) result
val run : ?stdin:string -> program -> string list -> (response, error) result
(** Up to 32 arguments (4096 bytes total), 65,536 stdin bytes and 65,536
    captured bytes per stream. Timeout and cancellation drain the owned
    process switch. Parent Eio cancellation propagates. *)

val expect_exit : response -> int -> (unit, assertion) result
val expect_stdout : response -> string -> (unit, assertion) result
val expect_stderr : response -> string -> (unit, assertion) result
val expect_json : response -> Yojson.Basic.t -> (unit, assertion) result
val expect_error : response -> operation:string -> code:string -> (unit, assertion) result
(** Assert the fixed fields of a failed CLI v1 envelope. *)
