(** Compiled example seed plans. Registration, preparation and inspection do
    not require a database. Reviewed row actions must use only the supplied
    access and perform no external effects. *)
type permission
type guard_error = Invalid_environment | Production_guard
val authorize : force:bool -> (permission, guard_error) result
type 'a outcome = Inserted of 'a | Existing of 'a | Different
type error = Guard of guard_error | Mismatch | Database of Framework_db.Error.t
type report = { inserted : int; existing : int }
type 'a plan
val return : 'a -> 'a plan
val bind : 'a plan -> ('a -> 'b plan) -> 'b plan
val row : (Framework_db.Postgres.Work.access ->
  ('a outcome, Framework_db.Error.t) result) -> 'a plan
val each : 'a list -> ('a -> unit plan) -> unit plan
type 'input registration
type 'input manifest
type prepared
type prepare_error = Unknown_seed | Invalid_input
val register : name:string -> prepare:('input -> (int * unit plan) option) -> 'input registration
val manifest : 'input registration list -> 'input manifest
val names : 'input manifest -> string list
val prepare : 'input manifest -> name:string -> 'input -> (prepared, prepare_error) result

(** Compose up to 64 prepared seeds in order. The complete graph is bounded by
    [Factory.maximum_rows]. Each component retains its declared row budget. *)
val compose : prepared list -> (prepared, prepare_error) result
val rows : prepared -> int

(** A single committed unit. The number of row actions must equal the declared
    0..256 row count. Mismatch or error rolls back. An unknown commit propagates
    without replay. Execution rechecks the production guard and supplies a scoped runtime access. *)
val run : permission -> pool:Framework_db.Postgres.pool -> prepared ->
  (report, error) result
