(** Private, uninstalled qualification of the maintained libpq driver
    through an operator-owned, process-scoped certificate transport. *)
type config
type shutdown = Clean | Failed
type 'a outcome = Unavailable | Finished of ('a, Framework_db.Error.t) result * shutdown
val create : socket_directory:string -> credential_directory:string -> port:int -> helper:string ->
  (config, Framework_db.Error.t) result
val with_pool : Eio_unix.Stdenv.base -> config ->
  (Framework_db.Postgres.pool -> ('a, Framework_db.Error.t) result) -> 'a outcome
module Qualification : sig
  val with_endpoint : Eio_unix.Stdenv.base -> config -> (int -> 'a) -> 'a * Eio.Process.exit_status
end

type primary
type standby
type 'role reader
val primary_reader : config -> primary reader
val standby_reader : config -> standby reader
val with_read_router : Eio_unix.Stdenv.base -> primary:primary reader -> standby:standby reader ->
  (Framework_db.Postgres.Read_router.t -> ('a, Framework_db.Error.t) result) -> 'a outcome
