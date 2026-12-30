type brand
type input
type note = (brand,string) Framework_db.Versioned_model.snapshot
type t
val input : string -> (input,Framework_db.Error.t) result
val manifest : Framework_migrate.Migration.manifest
val metadata_grants : login:string -> Framework_db.Schema.action list
val of_pool : ?hooks:(Framework_db.Postgres.Unit_of_work.t,brand,string) Framework_db.Versioned_model.hooks ->
  Framework_db.Postgres.pool -> (t,Framework_db.Error.t) result
val create : ?work:Framework_db.Postgres.Unit_of_work.t -> t -> input -> (note,Framework_db.Error.t) result
val find : ?work:Framework_db.Postgres.Unit_of_work.t -> t -> int64 -> (note option,Framework_db.Error.t) result
val replace : ?work:Framework_db.Postgres.Unit_of_work.t -> t -> note -> input -> (note,Framework_db.Error.t) result
val delete : ?work:Framework_db.Postgres.Unit_of_work.t -> t -> note -> (unit,Framework_db.Error.t) result
val replace_folder_notes : t -> folder:int64 -> keys:brand Framework_db.Relation.key list -> expected:input -> replacement:input ->
  (Framework_db.Relation.Change.outcome,Framework_db.Error.t) result
