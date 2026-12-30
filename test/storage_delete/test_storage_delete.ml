module S = Framework_storage
module D = Framework_storage_delete
module B = Framework_storage_bootstrap

let get = function Ok value -> value | Error _ -> failwith "storage fixture failure"
let key value = get (S.Key.of_string value)
let write path data = Out_channel.with_open_bin path (fun out -> Out_channel.output_string out data)
let read path = In_channel.with_open_bin path In_channel.input_all

let rec clear path =
  match (Unix.lstat path).st_kind with
  | Unix.S_DIR ->
      Array.iter (fun name -> clear (Filename.concat path name)) (Sys.readdir path);
      Unix.rmdir path
  | _ -> Unix.unlink path

let with_store path f = get (B.with_offload ~path ~max_bytes:16 ~max_inflight:1 f)

let test root =
  let location key = Filename.concat root key in
  let dir = location "scope" and other = location "other" in
  Unix.mkdir dir 0o700;
  Unix.mkdir other 0o700;
  let item = key "object" in
  let expired = with_store dir (fun storage ->
    with_store other (fun foreign ->
      B.with_caller storage (fun caller ->
        assert (S.create caller item "scoped" = Ok ());
        assert (S.create caller (key "second") "other key" = Ok ()));
      B.with_caller foreign (fun caller -> assert (S.create caller item "foreign" = Ok ()));
      write (location "scope/linked") "linked";
      Unix.chmod (location "scope/linked") 0o600;
      Unix.link (location "scope/linked") (location "outside");
      Unix.symlink (location "other/object") (location "scope/symlink");
      Unix.symlink other (location "scope/escape");
      Unix.mkfifo (location "scope/pipe") 0o600;
      Unix.mkdir (location "scope/nested") 0o700;
      write (location "scope/wide") "too broad";
      Unix.chmod (location "scope/wide") 0o644;
      write (location "scope/large") "a larger existing object may be removed";
      Unix.chmod (location "scope/large") 0o600;
      B.with_delete storage (fun deletion ->
        List.iter (fun name -> assert (D.remove deletion (key name) = Error S.Forbidden))
          ["linked";"symlink";"escape/object";"pipe";"nested";"wide"];
        assert (read (location "outside") = "linked");
        assert (read (location "other/object") = "foreign");
        assert (Unix.readlink (location "scope/symlink") = location "other/object");
        Eio.Switch.run (fun sw ->
          Eio.Fiber.fork ~sw (fun () -> assert (D.remove deletion item = Error S.Closed)));
        assert (Domain.join (Domain.spawn (fun () -> D.remove deletion item)) = Error S.Closed);
        assert (Eio_unix.run_in_systhread (fun () -> D.remove deletion item) = Error S.Closed);
        let entered, ready = Eio.Promise.create () in
        Eio.Fiber.first
          (fun () -> B.with_caller storage (fun caller ->
             ignore (S.create_stream caller (key "busy") (fun () ->
               Eio.Promise.resolve ready (); Eio.Fiber.await_cancel ()))))
          (fun () ->
            Eio.Promise.await entered;
            assert (D.remove deletion item = Error S.Busy));
        assert (D.remove deletion item = Ok ());
        assert (D.remove deletion item = Error S.Not_found);
        assert (D.remove deletion (key "large") = Ok ());
        deletion))) in
  assert (D.remove expired (key "second") = Error S.Closed);
  assert (read (location "scope/second") = "other key");
  assert (not (Sys.file_exists (location "scope/object")));
  assert (not (Sys.file_exists (location "scope/large")))

let () = Eio_main.run @@ fun _ ->
  match Array.to_list Sys.argv with
  | [_] ->
      let path = Filename.temp_file "fw-storage-delete-" ".dir" in
      Unix.unlink path;
      Unix.mkdir path 0o700;
      let root = Unix.realpath path in
      Fun.protect (fun () -> test root) ~finally:(fun () -> clear root)
  | [_; "remove"; root] ->
      let result = with_store root (fun store ->
        B.with_delete store (fun delete ->
          print_endline "ready";
          assert (read_line () = "remove");
          D.remove delete (key "object"))) in
      (match result with
       | Ok () -> print_endline "removed"
       | Error S.Not_found -> print_endline "absent"
       | Error S.Busy -> print_endline "busy"
       | Error S.Commit_unknown -> print_endline "uncertain"
       | Error _ -> failwith "ordinary removal unexpectedly failed")
  | _ -> invalid_arg "unknown deletion fixture mode"
