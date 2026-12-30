(* Compile against reviewed pre-routing queue artifacts. *)
open Framework_db
module D = Queue_declaration
module B = Queue_bootstrap
module K = Queue_worker

let ok = function Ok value -> value | Error _ -> failwith "legacy queue fixture"
let job = ok (D.declare ~name:"fixture.route" ~version:65535
  ~codec:(ok (D.Codec.enum [(), "count"] ~equal:( = ))))
let registry = ok (B.registry [B.Declare job] [B.bind job (fun _ () -> B.Done)])
let adapter _ ~job_id:_ ~operation_id:_ ~encoded_payload:_ = Error Error.Invalid_data

let () =
  Eio_main.run (fun env ->
    let config = ok (Postgres.Config.runtime ~uri:(Sys.getenv "QUEUE_ROUTE_URI") ()) in
    ok (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
      let worker = ok (K.create ~pool registry [K.Register (job,adapter)]) in
      match K.claim_one worker ~name:"fixture.route" ~version:65535 with
      | Ok K.Empty -> print_endline "empty"; Ok ()
      | Ok (K.Acquired lease) ->
          print_endline "acquired";
          if read_line () <> "release" then failwith "legacy release barrier";
          assert (ok (K.release lease) = K.Current);
          print_endline "released";
          Ok ()
      | _ -> failwith "legacy claim unexpected")))
