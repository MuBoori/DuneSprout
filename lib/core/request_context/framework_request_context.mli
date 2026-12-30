(** Reviewed HTTP scope owner. Install a request-local binding and register its
    key for removal at a listener boundary. Nesting keeps every outer key. *)
val with_request : 'a Eio.Fiber.key -> 'a -> (unit -> 'b) -> 'b

(** Inside a request, remove its bindings and join a separate listener fiber
    under the caller's cancellation context. Outside requests, including
    plain OCaml code, invoke the callback directly. *)
val for_listener : (unit -> 'a) -> 'a
