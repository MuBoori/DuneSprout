let () =
  let catalog = Result.get_ok (Option.get Discovery_catalog.catalog) in
  let version,fields = Flag_discovery.inspect ~baseline:7 catalog in
  let high,_ = Flag_discovery.inspect ~baseline:30 catalog in
  assert (high = 30);
  let manifest = `Assoc (["manifest_version", `Int version;
    "application", `Assoc ["name", `String "flag-example"; "version", `String "1.0"];
    "commands", `List [`Assoc ["name", `String "inspect"; "effect", `String "offline_read";
                              "json_output", `Bool true; "variants", `List []]];
    "routes", `List []; "events", `List []; "migrations", `List []; "jobs", `List []] @ fields) in
  print_endline (Yojson.Basic.to_string (`Assoc ["schema_version", `Int 1;
    "operation", `String "inspect"; "ok", `Bool true; "data",manifest]))
