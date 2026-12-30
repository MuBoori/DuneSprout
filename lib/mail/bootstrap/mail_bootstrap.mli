type config
type error = Invalid_config | Disabled

(** Fix the absolute executable and per-attempt wall-clock deadline. The
    executable and its parent directories belong to trusted bootstrap.
    Deadlines are finite and range from 0.05 to 10 seconds. *)
val config : executable:string -> timeout_seconds:float -> (config, error) result

(** Explicit local MTA handoff, available when FRAMEWORK_ENV is development
    or test. The capability is confined to the calling fiber and scope.
    Bootstrap supplies a trusted working directory. *)
val with_sendmail :
  process_mgr:_ Eio.Process.mgr -> clock:_ Eio.Time.clock -> cwd:Eio.Fs.dir_ty Eio.Path.t ->
  config -> (Framework_mail.sender -> 'a) -> ('a, error) result
