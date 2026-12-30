module I = Framework_outbound_internal

let static_resolver table =
  let parsed = List.map (fun (host, addresses) ->
    match List.map I.Endpoint.parse_address addresses with
    | [] -> invalid_arg "Framework_outbound_testing.static_resolver: no address"
    | raw when List.mem None raw -> invalid_arg "Framework_outbound_testing.static_resolver: address"
    | raw -> host, List.filter_map Fun.id raw) table in
  fun ~host ~port:_ -> match List.assoc_opt host parsed with Some addresses -> Ok addresses | None -> Error ()

let with_started env ~helper_sha256 settings registry run =
  Framework_outbound_startup.with_started env ~expected_sha256:helper_sha256 settings registry run

let environment () =
  match Framework_core.Configuration.environment ~read:Sys.getenv_opt () with
  | Ok environment -> environment
  | Error _ -> Framework_core.Configuration.Production

let with_client env ~helper_sha256 settings registry ~lookup ?observer run =
  let environment = environment () in
  with_started env ~helper_sha256 settings registry @@ fun (started : Framework_outbound_startup.started) ->
  Eio.Switch.run @@ fun sw ->
  let resolver = I.Resolver.create ~sw ~max_in_flight:started.max_resolutions lookup in
  let client = I.Client.create ~sw env ~environment ~registry ~material:started.material
      ~executable:started.executable ~resolver ~max_helpers:started.max_helpers ?observer () in
  Fun.protect ~finally:(fun () -> I.Client.close client) (fun () -> run client started.states)
