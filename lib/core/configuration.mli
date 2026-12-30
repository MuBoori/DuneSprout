(** Typed configuration using injected readers. Library code performs no
    environment or filesystem reads of its own. *)
type environment = Development | Test | Production

type error =
  | Missing of string
  | Invalid of string
  | Invalid_overrides
  | Concurrent_reload

val message : error -> string
val environment : ?override:environment -> read:(string -> string option) -> unit -> (environment,error) result

type 'a schema
val required : name:string -> decode:(string -> ('a,unit) result) -> 'a schema
val optional : name:string -> decode:(string -> ('a,unit) result) -> 'a option schema
val default : name:string -> decode:(string -> ('a,unit) result) -> string -> 'a schema
val pair : 'a schema -> 'b schema -> ('a * 'b) schema

type 'a snapshot

(** An explicit environment takes precedence over FRAMEWORK_ENV, which defaults
    to production when absent. Overrides have precedence over the injected
    source and defaults. A supplied invalid value is an error. Overrides must
    name distinct fields of the schema. FRAMEWORK_ENV uses the separate typed
    argument. Each input is bounded to 16 KiB of valid UTF-8 without NUL bytes.
    Supply a reader backed by one coherent source on each load, and decoders
    that produce immutable values, to keep snapshots stable. *)
val load : ?environment:environment -> ?overrides:(string * string) list ->
  read:(string -> string option) -> 'a schema -> ('a snapshot,error) result
val snapshot_environment : 'a snapshot -> environment
val values : 'a snapshot -> 'a

type 'a store
val store : ?environment:environment -> ?overrides:(string * string) list ->
  read:(string -> string option) -> 'a schema -> ('a store,error) result
val current : 'a store -> 'a snapshot

(** Revalidate the schema and publish all values together. The environment
    is fixed by the initial load. Failed validation leaves the current
    snapshot intact. A concurrent publication wins over a stale reload. *)
val reload : ?overrides:(string * string) list -> read:(string -> string option) ->
  'a store -> ('a snapshot,error) result
