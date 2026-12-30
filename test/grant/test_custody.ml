(* The grant file custody predicate with an injected effective user: a file
   owned by another user is refused even where the test cannot create one
   (it does not run as root), alongside the mode, link, kind and size rows
   the owned-cluster cases exercise on real files. *)
module X = Framework_audit_command

let () =
  let path = Filename.temp_file "grant-custody" ".txt" in
  Fun.protect ~finally:(fun () -> Sys.remove path) @@ fun () ->
  Unix.chmod path 0o600;
  let owned = Unix.lstat path in
  let euid = owned.st_uid in
  let cases = [
    "owned regular file", true, euid, owned;
    "foreign owner", false, euid + 1, owned;
    "owned by root, invoked by another user", false, euid + 1, {owned with st_uid = 0};
    "file of another user, invoked by root", false, 0, {owned with st_uid = euid + 1};
    "group-writable", false, euid, {owned with st_perm = 0o620};
    "other-writable", false, euid, {owned with st_perm = 0o602};
    "second link", false, euid, {owned with st_nlink = 2};
    "symbolic link", false, euid, {owned with st_kind = Unix.S_LNK};
    "directory", false, euid, {owned with st_kind = Unix.S_DIR};
    "over the size bound", false, euid, {owned with st_size = Framework_grant.max_bytes + 1};
    "at the size bound", true, euid, {owned with st_size = Framework_grant.max_bytes};
  ] in
  let failed = List.filter (fun (name, expected, euid, stats) ->
    let got = X.grant_file_admissible ~euid stats in
    Printf.printf "%s %s\n%!" (if got = expected then "PASS" else "FAIL") name;
    got <> expected) cases in
  if failed <> [] then exit 1
