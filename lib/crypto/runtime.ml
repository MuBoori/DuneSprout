type t = { worker : Worker.t; context : Native.context }

let worker t = t.worker
let context t = t.context
let check t = Worker.check t.worker

external stop_worker_thread : unit -> unit = "framework_crypto_worker_thread_stop"

let crypto_domains (Eio.Resource.T (manager, ops)) =
  let module Provider = (val Eio.Resource.get ops Eio.Domain_manager.Pi.Mgr) in
  let module Crypto = struct
    type t = unit

    let run () f =
      Provider.run manager (fun ~cancelled ->
        Domain.at_exit stop_worker_thread;
        f ~cancelled)

    let run_raw () f =
      Provider.run_raw manager (fun () ->
        Domain.at_exit stop_worker_thread;
        f ())
  end in
  Eio.Resource.T ((), Eio.Domain_manager.Pi.mgr (module Crypto))

let with_runtime ~domain_mgr ?admission ?(workers=1) ?(max_waiting=8) f =
  let owned_context = ref None in
  Fun.protect ~finally:(fun () -> Option.iter Native.close_context !owned_context) @@ fun () ->
  (* The private executor drains before its domain exits. Run OpenSSL cleanup
     after the event loop returns and before OCaml publishes domain completion:
     Domain.join does not wait for pthread TLS destructors. *)
  Worker.with_pool ~domain_mgr:(crypto_domains domain_mgr) ?admission ~workers ~max_waiting (fun worker ->
    match Worker.run worker Native.create_context ~dispose:(Option.iter Native.close_context) with
    | Error _ | Ok None -> Error Error.Provider_unavailable
    | Ok (Some context as owned) ->
      owned_context := owned;
      f { worker; context })

let run t ?(dispose=ignore) operation =
  Worker.run t.worker operation ~dispose:(Result.iter dispose) |> Result.join

module Key = struct
  type key = { id : Key_id.t; native : Native.key }

  let id key = key.id
  let destroy key = Native.key_destroy key.native
  let destroy_pair (private_, public) = destroy private_; destroy public
  let ( let* ) = Result.bind

  let generate t profile ~id seed =
    let generate () =
      match Native.generate t.context profile seed with
      | Error _ as e -> e
      | Ok (private_, public) ->
        match Ok ({ id; native = private_ }, { id; native = public }) with
        | pair -> pair
        | exception ex -> Native.key_destroy private_; Native.key_destroy public; raise ex
    in
    run t ~dispose:destroy_pair generate

  let of_seed t profile ~id ~length seed =
    let* () = check t in
    if Bytes.length seed <> length then Error Error.Invalid_input
    else generate t profile ~id (Some (Bytes.to_string seed))

  let of_public t profile ~id ~length raw =
    let* () = check t in
    if String.length raw <> length then Error Error.Invalid_input
    else run t ~dispose:destroy (fun () ->
      match Native.import_public t.context profile raw with
      | Error _ as e -> e
      | Ok native ->
        match Ok { id; native } with
        | key -> key
        | exception ex -> Native.key_destroy native; raise ex)

  let use t key ?dispose operation =
    let* () = check t in
    if Native.key_owned t.context key.native then
      run t ?dispose (fun () -> operation t.context key.native)
    else Error Error.Closed

  let public_bytes t key = use t key Native.export_public

  let seed t key =
    let erase bytes = Bytes.fill bytes 0 (Bytes.length bytes) '\000' in
    use t key ~dispose:(fun (_, bytes) -> erase bytes) (fun context native ->
      match Native.export_seed context native with
      | Error _ as e -> e
      | Ok bytes ->
        match Ok (key.id, bytes) with
        | result -> result
        | exception ex -> erase bytes; raise ex)
end
