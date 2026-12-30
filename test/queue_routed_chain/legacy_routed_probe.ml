(* Compile against the standalone named-queue release, before routed chains. *)
open Framework_db
module D = Queue_declaration
module B = Queue_bootstrap
module K = Queue_worker
let ok = function Ok value -> value | Error _ -> failwith "frozen named queue fixture"
let normal = D.Queue.default
let high = ok (D.Queue.make "priority")
let codec = ok (D.Codec.enum [true,"count";false,"summary"] ~equal:Bool.equal)
let job = ok (D.declare_routed_job ~default:normal ~allow:[high]
  ~name:"fixture.first" ~version:65535 ~codec ())
let registry = ok (B.registry [B.Declare job] [B.bind job (fun _ _ -> B.Reject)])
let adapter _ ~job_id:_ ~operation_id:_ ~encoded_payload:_ = Error Error.Invalid_data
let () =
  Eio_main.run (fun env ->
    let config = ok (Postgres.Config.runtime ~uri:(Sys.getenv "QUEUE_ROUTED_CHAIN_URI") ()) in
    ok (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
      let prefs = ok (K.preferences [normal;high]) in
      let worker = ok (K.create_routed ~preferences:prefs ~pool registry [K.Register (job,adapter)]) in
      match K.claim_one_in worker ~queue:normal ~name:(D.name job) ~version:(D.version job) with
      | Ok K.Empty -> print_endline "empty"; Ok ()
      | Ok K.Repair_required -> print_endline "repair"; Ok ()
      | Ok (K.Acquired lease) ->
          print_endline "acquired";
          if read_line () = "release" then assert (ok (K.release lease) = K.Current);
          Ok ()
      | _ -> failwith "legacy standalone routed claim failed")))
