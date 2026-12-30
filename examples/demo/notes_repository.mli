type t
type fenced
type id
type note
type cursor
type page = private { notes : note list; next : cursor option }
type create_input
type update_input
val of_pool : Framework_db.Postgres.pool -> t
val parse_id : string -> (id, string) result
val id : note -> id
val id_string : id -> string
val body : note -> string
val decode_create : (string * string) list -> (create_input, Framework_core.Validation.error list) result
val decode_update : (string * string) list -> (update_input, Framework_core.Validation.error list) result
val create : ?work:Framework_db.Postgres.Unit_of_work.t -> t -> create_input -> (note, Framework_db.Error.t) result
val find : ?work:Framework_db.Postgres.Unit_of_work.t -> t -> id -> (note option, Framework_db.Error.t) result

(** Trusted composition approves fences for this repository's exact writer pool. *)
val with_fences : t -> router:Framework_db.Postgres.Read_router.t -> system_identifier:string -> timeline:int64 ->
  (fenced, Framework_db.Error.t) result

val run_fenced : fenced ->
  (Framework_db.Postgres.Unit_of_work.t -> ('a, Framework_db.Error.t) result) ->
  ('a Framework_db.Postgres.Read_router.confirmed, Framework_db.Error.t) result

val find_after : fenced -> Framework_db.Postgres.Read_router.fence -> id ->
  (note option, Framework_db.Postgres.Read_router.fence_error) result
val list : ?work:Framework_db.Postgres.Unit_of_work.t -> t -> unit -> (note list, Framework_db.Error.t) result

(** Return up to 16 notes ordered by body and then by identity. *)
val page : ?work:Framework_db.Postgres.Unit_of_work.t -> ?after:cursor -> t -> unit ->
  (page, Framework_db.Error.t) result
val update : ?work:Framework_db.Postgres.Unit_of_work.t -> t -> id -> update_input -> (bool, Framework_db.Error.t) result
val delete : ?work:Framework_db.Postgres.Unit_of_work.t -> t -> id -> (bool, Framework_db.Error.t) result
