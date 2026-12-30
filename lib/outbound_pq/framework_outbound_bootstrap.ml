module I = Framework_outbound_internal

let expected = Outbound_helper_digest.sha256

let with_started env settings registry run =
  Framework_outbound_startup.with_started env ~expected_sha256:expected settings registry run

(* An unset FRAMEWORK_ENV is production (Framework_core.Configuration); an
   invalid one is treated as production too, the strictest admission. *)
let environment () =
  match Framework_core.Configuration.environment ~read:Sys.getenv_opt () with
  | Ok environment -> environment
  | Error _ -> Framework_core.Configuration.Production

let with_client env settings registry run =
  let environment = environment () in
  with_started env settings registry @@ fun (started : Framework_outbound_startup.started) ->
  Eio.Switch.run @@ fun sw ->
  (* The resolver's lookups run on this client switch, never a caller's. *)
  let resolver = I.Resolver.create ~sw ~max_in_flight:started.max_resolutions
      (I.Resolver.system (Eio.Stdenv.net env)) in
  let client = I.Client.create ~sw env ~environment ~registry ~material:started.material
      ~executable:started.executable ~resolver ~max_helpers:started.max_helpers () in
  Fun.protect ~finally:(fun () -> I.Client.close client) (fun () -> run client started.states)
