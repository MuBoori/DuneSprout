type start_error = Invalid_configuration | Services_unavailable
val with_live : stdenv:Caqti_eio.stdenv -> domain_mgr:_ Eio.Domain_manager.t ->
  config:Framework_db.Postgres.runtime Framework_db.Postgres.Config.t ->
  (Account_browser.live -> ('a, start_error) result) -> ('a, start_error) result


(** Opt-in startup for two reviewed POSIX listener workers. *)
module Paired : sig
  type config
  type slot

  (** One aggregate budget. Requires exactly two token and two password
      workers, at least two database connections, up to 16 token and four
      password waiters, and at least 131,072 KiB reserved for the current
      Argon2 working memory. The reservation excludes other process memory.
      Checks the URI and budgets without acquiring a connection or worker. *)
  val config : uri:string -> db_connections:int -> db_waiters:int ->
    token_workers:int -> token_waiters:int -> password_workers:int -> password_waiters:int ->
    argon2_memory_kib:int -> ?checkout_timeout:float -> ?statement_timeout_ms:int ->
    ?lock_timeout_ms:int -> unit -> (config, start_error) result

  (** Check the configured local runtime target and return two one-shot
      slots. The first receives any odd remainder in the connection or
      waiter budgets. No pool or native crypto handle crosses a domain. *)
  val prepare : stdenv:Caqti_eio.stdenv -> config -> (slot * slot, start_error) result

  (** Pass the local environment and domain manager for one listener worker.
      Hold the callback inside its factory's serving lifetime. A refused or
      cancelled startup consumes the slot. Only the current preprovisioned
      password profile and ordinary session endpoints are enabled. *)
  val with_live : stdenv:Caqti_eio.stdenv -> domain_mgr:_ Eio.Domain_manager.t ->
    slot -> (Account_browser.live -> ('a, start_error) result) -> ('a, start_error) result
end

(** Rollout reader. Supports both approved profiles and leaves credentials
    unchanged. Its password budget accounts for both derivations. *)
val with_mixed_passwords : stdenv:Caqti_eio.stdenv -> domain_mgr:_ Eio.Domain_manager.t ->
  config:Framework_db.Postgres.runtime Framework_db.Postgres.Config.t ->
  (Account_browser.live -> ('a, start_error) result) -> ('a, start_error) result

type rehash_config

(** Requires the dedicated promotion login and the same local database target
    as the approved primary account binding. Default and mixed listeners reserve
    this login exclusively for the separate promotion binding. *)
val rehash_config : primary:Framework_db.Postgres.runtime Framework_db.Postgres.Config.t ->
  uri:string -> (rehash_config, start_error) result

val with_rehash : stdenv:Caqti_eio.stdenv -> domain_mgr:_ Eio.Domain_manager.t ->
  config:rehash_config -> (Account_browser.live -> ('a, start_error) result) -> ('a, start_error) result


type recent_config

(** A separate dedicated listener login on the primary account database. *)
val recent_config : primary:Framework_db.Postgres.runtime Framework_db.Postgres.Config.t ->
  uri:string -> (recent_config, start_error) result

val with_recent_password : stdenv:Caqti_eio.stdenv -> domain_mgr:_ Eio.Domain_manager.t ->
  config:recent_config -> mixed:bool -> purposes:Account_service.recent_declaration list ->
  (Account_browser.live -> ('a, start_error) result) -> ('a, start_error) result

(** Fixed process admission for worker-local account runtimes. Construct once
    per listener before starting its factories. *)
module Budgets : sig
  type t
  val create : unit -> (t, start_error) result
end

(** Partition the complete pool budget before starting workers. Primary
    partitions refuse the reserved recent-password and promotion logins. *)
val partition_primary : parts:int -> Framework_db.Postgres.runtime Framework_db.Postgres.Config.t ->
  (Framework_db.Postgres.runtime Framework_db.Postgres.Config.t list, start_error) result
val partition_rehash : parts:int -> rehash_config -> (rehash_config list, start_error) result
val partition_recent : parts:int -> recent_config -> (recent_config list, start_error) result

val with_shared_live : budgets:Budgets.t -> stdenv:Caqti_eio.stdenv -> domain_mgr:_ Eio.Domain_manager.t ->
  config:Framework_db.Postgres.runtime Framework_db.Postgres.Config.t ->
  (Account_browser.live -> ('a, start_error) result) -> ('a, start_error) result

val with_shared_mixed_passwords : budgets:Budgets.t -> stdenv:Caqti_eio.stdenv -> domain_mgr:_ Eio.Domain_manager.t ->
  config:Framework_db.Postgres.runtime Framework_db.Postgres.Config.t ->
  (Account_browser.live -> ('a, start_error) result) -> ('a, start_error) result

val with_shared_rehash : budgets:Budgets.t -> stdenv:Caqti_eio.stdenv -> domain_mgr:_ Eio.Domain_manager.t ->
  config:rehash_config -> (Account_browser.live -> ('a, start_error) result) -> ('a, start_error) result

val with_shared_recent_password : budgets:Budgets.t -> stdenv:Caqti_eio.stdenv -> domain_mgr:_ Eio.Domain_manager.t ->
  config:recent_config -> mixed:bool -> purposes:Account_service.recent_declaration list ->
  (Account_browser.live -> ('a, start_error) result) -> ('a, start_error) result
