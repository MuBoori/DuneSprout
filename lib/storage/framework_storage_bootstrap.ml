module Internal = Framework_storage_internal

type offloaded = {
  ordinary : Framework_storage.t;
  remove : Framework_storage.Key.t -> (unit,Framework_storage.error) result;
}

let with_root ~path ~max_bytes f =
  Storage_engine.with_root ~runner:Storage_engine.synchronous ~max_operations:16 ~path ~max_bytes f

let offload : Storage_engine.runner = {
  run=(fun f -> Eio.Cancel.protect (fun () -> Eio_unix.run_in_systhread ~label:"local storage" f));
  check=Eio.Fiber.check;
}

let with_offload ~path ~max_bytes ~max_inflight f =
  Storage_engine.with_provider ~runner:offload ~max_operations:max_inflight ~path ~max_bytes
    (fun ordinary remove -> f {ordinary;remove})

let current_fiber () = Effect.perform Eio.Private.Effects.Get_context
let owns_current_fiber owner =
  match current_fiber () with
  | current -> current == owner
  | exception Effect.Unhandled _ -> false

let with_borrow provider f =
  let open_scope = Atomic.make (Some (Domain.self (), current_fiber (), provider)) in
  let access () =
    match Atomic.get open_scope with
    | Some (domain, owner, underlying) when Domain.self () = domain && owns_current_fiber owner ->
        Ok underlying
    | _ -> Error Internal.Closed in
  Fun.protect ~finally:(fun () -> Atomic.set open_scope None) (fun () -> f access)

let with_caller provider f =
  with_borrow provider (fun access ->
    let use fn = Result.bind (access ()) (fun underlying -> fn underlying.ordinary) in
    f (Internal.make
      ~read:(fun key -> use (fun scope -> Internal.read scope key))
      ~create:(fun key data -> use (fun scope -> Internal.create scope key data))
      ~create_stream:(fun key next -> use (fun scope -> Internal.create_stream scope key next))))

let with_delete provider f =
  with_borrow provider (fun access ->
    f (Internal.make_deletion (fun key -> Result.bind (access ()) (fun underlying -> underlying.remove key))))
