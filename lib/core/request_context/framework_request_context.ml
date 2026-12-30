type key = Key : 'a Eio.Fiber.key -> key
let active : key list Eio.Fiber.key = Eio.Fiber.create_key ()

let with_request key value f =
  let prior = Option.value (Eio.Fiber.get active) ~default:[] in
  Eio.Fiber.with_binding active (Key key :: prior) (fun () -> Eio.Fiber.with_binding key value f)

let for_listener f =
  match Eio.Fiber.get active with
  | None -> f ()
  | exception Effect.Unhandled _ -> f ()
  | Some keys ->
      let rec run = function
        | Key key :: rest -> Eio.Fiber.without_binding key (fun () -> run rest)
        | [] ->
            (* A fresh owner also closes borrowed storage, cache, account and
               transaction handles. Descendants inherit the stripped context. *)
            Eio.Switch.run (fun sw -> Eio.Promise.await_exn (Eio.Fiber.fork_promise ~sw f)) in
      Eio.Fiber.without_binding active (fun () -> run keys)
