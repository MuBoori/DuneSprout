(** Reviewed local storage authority. The scope belongs to the originating
    domain and closes on callback return or exception. *)
val with_root : path:string -> max_bytes:int -> (Framework_storage.t -> 'a) ->
  ('a,Framework_storage.error) result

type offloaded

(** Bind one Eio-owned provider with 1 to 16 in-flight operations. Excess
    work returns [Busy] immediately. The limit covers active input
    producers as well as system-thread calls. *)
val with_offload : path:string -> max_bytes:int -> max_inflight:int -> (offloaded -> 'a) ->
  ('a,Framework_storage.error) result

(** Lend a fresh storage caller to the originating handler fiber. Revokes
    the caller when the callback exits. *)
val with_caller : offloaded -> (Framework_storage.t -> 'a) -> 'a

(** Separately lend removal authority to the originating fiber. Ordinary
    storage handles carry no removal capability. *)
val with_delete : offloaded -> (Framework_storage_delete.t -> 'a) -> 'a
