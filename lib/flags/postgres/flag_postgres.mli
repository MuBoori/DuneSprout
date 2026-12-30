val schema : Flag_bootstrap.catalog -> Framework_db.Schema.action list

(** Seed a new previously unused slot in a subsequent forward migration. *)
val provision : 'a Framework_flags.flag -> Framework_db.Schema.action

val reader : pool:Framework_db.Postgres.pool -> Flag_bootstrap.catalog -> Framework_flags.reader
val operator : pool:Framework_db.Postgres.pool -> Flag_bootstrap.catalog -> Flag_bootstrap.operator
