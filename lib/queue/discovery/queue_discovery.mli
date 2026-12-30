(** Project the declared routing and fixed worker profile for inspection. *)
val entry : Queue_bootstrap.declaration -> Yojson.Basic.t

(** Select the inspect manifest version for this compiled registry. *)
val inspect_version : baseline:int -> Queue_bootstrap.declaration list -> int

(** Project the registry for [inspect_version]. The closed uniqueness policy
    appears from v16, chain membership from v17, and declaration-level batch
    roles and bounds from v18. Scope values, payload-to-scope mappings, and
    live batch membership or callback selection stay private. V23 exposes
    the standalone routed job's declared default and allowed queue destinations.
    Routed chains select v24 and routed batches select v25. *)
val entries : Queue_bootstrap.declaration list -> Yojson.Basic.t list

type chain_catalog = Queue_producer.Chain.Catalog.t

(** Choose a version and project its jobs and registered-chain fields. V19
    applies only to a nonempty chain catalog for the exact supplied registry.
    V24 includes resolved destinations and optional defaults for routed plans. *)
val inspect_contract : baseline:int -> ?chains:chain_catalog ->
  Queue_bootstrap.registry -> (int * Yojson.Basic.t list * (string * Yojson.Basic.t) list, unit) result
