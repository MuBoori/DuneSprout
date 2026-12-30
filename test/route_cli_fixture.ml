module H = Framework_http.Http
let () =
  match Sys.argv.(1) with
  | "grouped" | "grouped-conflict" as mode ->
      let routes = Route_group_fixture.routes ~broken_destination:(mode = "grouped-conflict") () in
      exit (Demo_cli.Cli_output.routes ~json:true (Result.map_error (fun _ -> ()) (H.create routes)))
  | mode ->
      let conflict = mode = "conflict" in
      let name, path = if conflict then "fixture", "/private" else "quoted", "/quoted" in
      let reason = {|Read "quoted", \ and <plain>|} in
      let endpoint = Result.get_ok (H.public_get ~name ~path:(Result.get_ok (Framework_core.Safe_url.of_string path)) ~reason) in
      let ordinary = H.route endpoint (fun () () -> failwith "discovery executed a handler") in
      exit (Demo_cli.Cli_output.routes ~json:true (Demo_cli.Demo_routes.assemble (Ok [ordinary])))
