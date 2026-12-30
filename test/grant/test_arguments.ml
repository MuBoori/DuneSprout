(* The argv a grant binds (Framework_audit_command.bound_arguments): the
   invocation's argv after the command name with the one --grant option and
   its value removed only before the first --. The separator and every later
   token are bound verbatim, and a second --grant before the separator, or
   one without a value, matches no grant (spec Decision 10, step 7). *)
module X = Framework_audit_command

let () =
  let none = None and some l = Some l in
  let cases = [
    "no --grant", ["app"; "notes:list"; "--json"], some ["--json"];
    "--grant FILE before --", ["app"; "notes:update"; "--force"; "--grant"; "G"; "--"; "5"; "body"],
      some ["--force"; "--"; "5"; "body"];
    "--grant=FILE", ["app"; "notes:list"; "--grant=G"; "--json"], some ["--json"];
    "--grant= (empty value)", ["app"; "notes:list"; "--grant="; "--json"], some ["--json"];
    "--grant after --", ["app"; "notes:update"; "--"; "5"; "--grant"; "G"], some ["--"; "5"; "--grant"; "G"];
    "--grant= after --", ["app"; "notes:update"; "--grant"; "G"; "--"; "5"; "--grant=P"],
      some ["--"; "5"; "--grant=P"];
    "trailing --grant", ["app"; "notes:list"; "--json"; "--grant"], none;
    "trailing --grant after another grant", ["app"; "notes:list"; "--grant"; "G"; "--grant"], none;
    "two grants", ["app"; "notes:list"; "--grant"; "G"; "--grant"; "H"], none;
    "two grants, = forms", ["app"; "notes:list"; "--grant=G"; "--json"; "--grant=H"], none;
    "two grants, mixed forms", ["app"; "notes:list"; "--grant=G"; "--grant"; "H"], none;
    "-- twice", ["app"; "notes:update"; "--grant"; "G"; "--"; "--"; "5"], some ["--"; "--"; "5"];
    "-- twice with --grant between", ["app"; "notes:update"; "--"; "--grant"; "G"; "--"], some ["--"; "--grant"; "G"; "--"];
    "--after --grant", ["app"; "db:show"; "--after"; "--grant"; "G"], some ["--after"];
    "--after=--grant", ["app"; "db:show"; "--after=--grant"; "--grant"; "G"], some ["--after=--grant"];
    "positionals between", ["app"; "notes:update"; "5"; "--grant"; "G"; "body"; "--force"],
      some ["5"; "body"; "--force"];
    "= in arguments", ["app"; "db:show"; "--after=a=b"; "--grant=G=H"; "x=y"], some ["--after=a=b"; "x=y"];
    "a grant value that looks like an option", ["app"; "notes:list"; "--grant"; "--json"], some [];
    "--grant as the separator's value", ["app"; "notes:list"; "--grant"; "--"; "5"], some ["5"];
  ] in
  (* The argv must name the operation right after the executable. *)
  let elsewhere = [
    "another command name", "notes:list", ["app"; "notes:find"; "--grant"; "G"];
    "no command name", "notes:list", ["app"];
    "command name not first", "notes:list", ["app"; "--json"; "notes:list"];
    "an abbreviated command name", "notes:list", ["app"; "notes:li"; "--json"];
  ] in
  let show = function
    | None -> "none"
    | Some l -> "[" ^ String.concat "; " (List.map (Printf.sprintf "%S") l) ^ "]" in
  let cases = List.map (fun (name, argv, expected) -> name, List.nth argv 1, argv, expected) cases @
              List.map (fun (name, operation, argv) -> name, operation, argv, none) elsewhere in
  let failed = List.filter (fun (name, operation, argv, expected) ->
    let got = X.bound_arguments operation (Array.of_list argv) in
    if got = expected then Printf.printf "PASS %s\n%!" name
    else Printf.printf "FAIL %s: expected %s, got %s\n%!" name (show expected) (show got);
    got <> expected) cases in
  if failed <> [] then exit 1
