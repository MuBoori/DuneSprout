(* outbound-01 Task 6: prints Framework_outbound_startup.state_json for three
   internal endpoints. With a fifth argument "hold" it then waits for one line
   on stdin (the test inspects the snapshot and swaps files on disk meanwhile)
   and prints the SHA-256 of each ready endpoint's in-memory root and CRL.
   With "raise" the callback raises after printing (the snapshot must still be
   removed); with "litter" it leaves a file in the snapshot directory, so the
   removal fails and must be reported as Cleanup_failed (E8). *)
module E = Framework_outbound_internal.Endpoint
module R = Framework_outbound_internal.Registry
module M = Framework_outbound_internal.Material
module S = Framework_outbound_startup

let endpoint name =
  match E.declare ~name ~endpoint_class:(E.Internal (Option.to_list (E.range "127.0.0.0/8")))
          ~host:"api.fixture.test" ~port:443 ~methods:[E.Get] ~path_prefix:"/"
          ~limits:E.{ max_request_body = 0; max_response_head = 4096; max_response_headers = 32; max_response_body = 4096 }
          ~timeouts:E.{ resolve_ms = 500; connect_ms = 500; handshake_ms = 1000; idle_ms = 500; total_ms = 3000 }
          ~max_concurrent:2 () with Ok e -> e | Error _ -> exit 3

let sha256 s = Digestif.SHA256.(to_hex (digest_string s))

let held (started : S.started) =
  `Assoc (List.filter_map (fun (state : S.endpoint_state) ->
    match started.material state.name with
    | M.Ready r -> Some (state.name, `List [`String (sha256 r.root);
                                             (match r.crl with Some c -> `String (sha256 c) | None -> `Null)])
    | M.Disabled _ -> None) started.states)

let () =
  let helper, digest, work, trust, mode = match Sys.argv with
    | [| _; helper; digest; work; trust |] -> helper, digest, work, trust, `Plain
    | [| _; helper; digest; work; trust; "hold" |] -> helper, digest, work, trust, `Hold
    | [| _; helper; digest; work; trust; "raise" |] -> helper, digest, work, trust, `Raise
    | [| _; helper; digest; work; trust; "litter" |] -> helper, digest, work, trust, `Litter
    | _ -> exit 2 in
  let registry = match R.make (List.map endpoint ["a-api"; "b-api"; "c-api"]) with Ok r -> r | Error _ -> exit 3 in
  let settings = if helper = "-" then None
    else match S.settings ~helper ~work_directory:work ~trust_manifest:trust () with Ok s -> Some s | Error _ -> exit 4 in
  Eio_main.run @@ fun env ->
  match Framework_outbound_testing.with_started env ~helper_sha256:digest settings registry (fun started ->
    print_endline (Yojson.Basic.to_string (S.state_json started.S.states));
    match mode, started.S.executable with
    | `Hold, _ ->
        ignore (In_channel.input_line stdin);
        print_endline (Yojson.Basic.to_string (held started))
    | `Raise, _ -> raise Exit
    | `Litter, Some executable ->
        Out_channel.with_open_bin (Filename.concat (Filename.dirname executable) "litter") ignore
    | (`Plain | `Litter), _ -> ()) with
  | () -> ()
  | exception Exit -> print_endline "raised"
  | exception S.Cleanup_failed -> print_endline "cleanup_failed"
