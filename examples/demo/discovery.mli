type package_inventory = Default_stack

(** [capabilities --json]: one row per registered command with the production
    admission its registry constructor declares ([capabilities-output-v3]).
    Reads no configuration, file or database. *)
val capabilities : json:bool -> Cli_command.context -> int

(** [outbound] adds the compiled endpoint declarations to the manifest
    ([inspect-output-v29]) and [process] the compiled program declarations
    ([inspect-output-v30]). Neither function starts a helper, guard or program
    or reads a setting, file or network state. *)
val inspect_version : ?package_inventory:package_inventory -> ?chains:Queue_discovery.chain_catalog ->
  ?outbound:Framework_outbound.Registry.t -> ?process:Framework_process.Registry.t ->
  catalog:Event_plan.catalog -> (Framework_http.Http.t, unit) result -> int option

val inspect : ?package_inventory:package_inventory -> ?chains:Queue_discovery.chain_catalog ->
  ?outbound:Framework_outbound.Registry.t -> ?process:Framework_process.Registry.t ->
  json:bool -> Cli_command.context ->
  routes:(Framework_http.Http.t, unit) result ->
  catalog:Event_plan.catalog -> migrations:Framework_migrate.Migration.manifest -> int
