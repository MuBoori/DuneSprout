(** Reviewed local queued listener plans. Delivery jobs share their event's
    codec and carry their listener's permanent slot in their key family. *)
type 'a delivery
type 'a t
type planned = Plan : 'a t -> planned

val delivery : 'a Event_bootstrap.event -> name:string -> version:int -> slot:int -> order:int ->
  job_name:string -> job_version:int -> ('a delivery, Event_bootstrap.registry_error) result
val make : 'a Event_bootstrap.event -> 'a delivery list -> ('a t, Event_bootstrap.registry_error) result
val deliveries : 'a t -> 'a delivery list
val event : 'a t -> 'a Event_bootstrap.event
val job : 'a delivery -> 'a Queue_declaration.job
val slot : 'a delivery -> int
val order : 'a delivery -> int
val name : 'a delivery -> string
val version : 'a delivery -> int
val checked : Queue_bootstrap.registry -> 'a t -> bool

type mode = Synchronous | Queued of { job_name : string; job_version : int }
type listener = private { name:string; version:int; slot:int; order:int; mode:mode }
type description = private { name:string; version:int; codes:string list; max_bytes:int; listeners:listener list }
type catalog

val catalog : synchronous:Event_bootstrap.registry -> jobs:Queue_bootstrap.registry ->
  planned list -> (catalog, Event_bootstrap.registry_error) result
val descriptions : catalog -> description list
val jobs : catalog -> Queue_bootstrap.registry
