module S = Framework_storage
module B = Framework_storage_bootstrap

let get = function Ok value -> value | Error _ -> failwith "storage fixture setup"
let key value = get (S.Key.of_string value)
let write path data = Out_channel.with_open_bin path (fun out -> Out_channel.output_string out data)
let read path = In_channel.with_open_bin path In_channel.input_all
let rec remove path =
  match (Unix.lstat path).st_kind with
  | Unix.S_DIR -> Array.iter (fun name -> remove (Filename.concat path name)) (Sys.readdir path); Unix.rmdir path
  | _ -> Unix.unlink path

let test root =
  let there name = Filename.concat root name in
  Unix.mkdir (there "data") 0o700;
  Unix.mkdir (there "outside") 0o700;
  Unix.mkdir (there "wide") 0o700;
  (* Ensure the rejection fixture is wide even under a private umask. *)
  Unix.chmod (there "wide") 0o755;
  write (there "outside/datum") "private";
  Unix.chmod (there "outside/datum") 0o600;
  Unix.symlink (there "outside") (there "data/link");
  Unix.symlink (there "outside/datum") (there "data/symlink");
  Unix.link (there "outside/datum") (there "data/alias");
  Unix.mkfifo (there "data/pipe") 0o600;
  Unix.mkdir (there "data/nested") 0o700;
  let with_storage name f = B.with_root ~path:(there name) ~max_bytes:16 f in
  assert (with_storage "wide" (fun _ -> assert false) = Error S.Forbidden);
  assert (with_storage "data/link" (fun _ -> assert false) = Error S.Forbidden);
  List.iter (fun invalid -> assert (S.Key.of_string invalid = Error S.Invalid_key))
    ["../outside/datum"; "nested/../../outside/datum"; "/absolute"; "nested//bad";
     "nested/"; "nested\\bad"; "nested/.fw-store-2"; "zero\000byte"; String.make 64 'a'];
  let store = get (with_storage "data" (fun store ->
    let blocked = ["symlink";"link/datum";"alias";"pipe";"nested"] in
    List.iter (fun path -> assert (S.read store (key path) = Error S.Forbidden)) blocked;
    assert (S.read store (key "missing") = Error S.Not_found);
    let path = key "nested/object" in
    let chunks = ref ["a\000"; "bytes"] in
    let next () =
      assert (S.read store path = Error S.Not_found);
      match !chunks with
      | [] -> Ok None
      | value :: rest -> chunks := rest; Ok (Some value) in
    assert (S.create_stream store path next = Ok ());
    assert (S.read store path = Ok "a\000bytes");
    assert (S.create store path "overwrite" = Error S.Exists);
    assert (S.create store (key "symlink") "outside" = Error S.Exists);
    assert (S.create store (key "link/datum") "outside" = Error S.Forbidden);
    assert (read (there "outside/datum") = "private");
    let absent = key "nested/absent" in
    assert (S.create store absent (String.make 17 'x') = Error S.Too_large);
    let progress = ref false in
    (match S.create_stream store absent (fun () ->
      if !progress then raise Exit else (progress := true; Ok (Some "partial"))) with
     | exception Exit -> ()
     | _ -> assert false);
    assert (S.read store absent = Error S.Not_found);
    let parts = ref 0 in
    assert (S.create_stream store absent (fun () ->
      incr parts;
      if !parts = 1 then Ok (Some "partial") else Error S.Unavailable) = Error S.Unavailable);
    assert (S.create_stream store absent (fun () -> Ok (Some "")) = Error S.Invalid_chunk);
    assert (S.create_stream store absent (fun () -> Ok (Some "123456789")) = Error S.Too_large);
    assert (S.read store absent = Error S.Not_found);
    let entered, ready = Eio.Promise.create () in
    let sent = ref false in
    Eio.Fiber.first
      (fun () -> ignore (S.create_stream store absent (fun () ->
         if !sent then (Eio.Promise.resolve ready (); Eio.Fiber.await_cancel ())
         else (sent := true; Ok (Some "partial")))))
      (fun () -> Eio.Promise.await entered);
    assert (S.read store absent = Error S.Not_found);
    assert (Sys.readdir (there "data/nested") = [|"object"|]);
    write (there "data/large") (String.make 17 'x');
    Unix.chmod (there "data/large") 0o600;
    assert (S.read store (key "large") = Error S.Too_large);
    assert (Domain.join (Domain.spawn (fun () -> S.read store path)) = Error S.Closed);
    store)) in
  assert (S.read store (key "nested/object") = Error S.Closed);
  let failed_scope = ref None in
  (match with_storage "data" (fun scoped -> failed_scope := Some scoped; raise Exit) with
   | exception Exit -> ()
   | _ -> assert false);
  assert (S.read (Option.get !failed_scope) (key "nested/object") = Error S.Closed);
  Eio.Switch.run @@ fun sw ->
  let entered, ready = Eio.Promise.create () in
  let stopped, stop = Eio.Promise.create () in
  let unfinished = key "nested/revoked" in
  let ongoing = get (with_storage "data" (fun scoped ->
    let first = ref true in
    let operation = Eio.Fiber.fork_promise ~sw (fun () ->
      S.create_stream scoped unfinished (fun () ->
        if !first then (first := false; Ok (Some "not visible"))
        else (Eio.Promise.resolve ready (); Eio.Promise.await stopped; Ok None))) in
    Eio.Promise.await entered;
    operation)) in
  Eio.Promise.resolve stop ();
  assert (Eio.Promise.await_exn ongoing = Error S.Closed);
  assert (Sys.readdir (there "data/nested") = [|"object"|])

let test_offload root =
  let fs = Filename.concat root "offloaded" in
  Unix.mkdir fs 0o700;
  assert (B.with_offload ~path:fs ~max_bytes:16 ~max_inflight:0 (fun _ -> assert false) = Error S.Invalid_limit);
  assert (B.with_offload ~path:fs ~max_bytes:16 ~max_inflight:17 (fun _ -> assert false) = Error S.Invalid_limit);
  get (B.with_offload ~path:fs ~max_bytes:16 ~max_inflight:1 (fun provider ->
    let pending = key "cancelled" and finished = key "finished" in
    let entered, ready = Eio.Promise.create () in
    let sends = ref 0 in
    Eio.Fiber.first
      (fun () -> B.with_caller provider (fun caller ->
        ignore (S.create_stream caller pending (fun () ->
          incr sends;
          if !sends = 1 then Ok (Some "not visible") else
          (Eio.Promise.resolve ready (); Eio.Fiber.await_cancel ())))))
      (fun () ->
        Eio.Promise.await entered;
        B.with_caller provider (fun sibling ->
          assert (S.read sibling pending = Error S.Busy);
          assert (S.create sibling finished "busy" = Error S.Busy)));
    let submitted, notify = Eio.Promise.create () in
    let interrupted = key "interrupted" in
    let delivered = ref false in
    Eio.Fiber.first
      (fun () -> B.with_caller provider (fun caller ->
         ignore (S.create_stream caller interrupted (fun () ->
           assert (not !delivered);
           delivered := true;
           Eio.Promise.resolve notify ();
           Ok (Some "not visible")))))
      (fun () -> Eio.Promise.await submitted);
    B.with_caller provider (fun caller -> assert (S.read caller interrupted = Error S.Not_found));
    B.with_caller provider (fun caller ->
      assert (S.read caller pending = Error S.Not_found);
      assert (S.create caller finished "done" = Ok ());
      assert (S.read caller finished = Ok "done");
      let domain = Domain.self () in
      Eio_unix.run_in_systhread (fun () ->
        assert (Domain.self () = domain);
        assert (S.read caller finished = Error S.Closed));
      assert (S.read caller finished = Ok "done");
      Eio.Switch.run (fun sw ->
        Eio.Fiber.fork ~sw (fun () -> assert (S.read caller finished = Error S.Closed))));
    let escaped = B.with_caller provider Fun.id in
    assert (S.read escaped finished = Error S.Closed);
    assert (Sys.readdir fs = [|"finished"|])));
  Eio.Switch.run @@ fun sw ->
  let entered, ready = Eio.Promise.create () in
  let stopped, stop = Eio.Promise.create () in
  let revoked = key "closed-provider" in
  let ongoing = get (B.with_offload ~path:fs ~max_bytes:16 ~max_inflight:1 (fun provider ->
    let operation = Eio.Fiber.fork_promise ~sw (fun () ->
      B.with_caller provider (fun caller ->
        let first = ref true in
        S.create_stream caller revoked (fun () ->
          if !first then (first := false; Ok (Some "not visible"))
          else (Eio.Promise.resolve ready (); Eio.Promise.await stopped; Ok None)))) in
    Eio.Promise.await entered;
    operation)) in
  Eio.Promise.resolve stop ();
  assert (Eio.Promise.await_exn ongoing = Error S.Closed);
  assert (Sys.readdir fs = [|"finished"|])

(* What crashes leave: staging files of killed writers, and files with the names of an older version for this process
   number, which is always the same in a container. *)
let test_leftovers root =
  let scope = Filename.concat root "leftovers" in
  Unix.mkdir scope 0o700;
  let listed () = List.sort String.compare (Array.to_list (Sys.readdir scope)) in
  let kill_writer () =
    let input, orders = Unix.pipe ~cloexec:true () in
    let lines, output = Unix.pipe ~cloexec:true () in
    let program = Sys.executable_name in
    let child = Unix.create_process program [|program;"create";scope;"left"|] input output Unix.stderr in
    List.iter Unix.close [input; output];
    let lines = Unix.in_channel_of_descr lines in
    let said = In_channel.input_line lines in
    Unix.kill child Sys.sigkill;
    assert (snd (Unix.waitpid [] child) = Unix.WSIGNALED Sys.sigkill);
    close_in lines;
    Unix.close orders;
    assert (said = Some "staged") in
  for _ = 1 to 3 do kill_writer () done;
  let killed = listed () in
  let random name =
    let prefix = ".fw-store-" in
    let size = String.length prefix in
    String.length name = size + 32 && String.starts_with ~prefix name &&
    String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) (String.sub name size 32) in
  for number = 0 to 199 do
    let path = Filename.concat scope (Printf.sprintf ".fw-store-%d-%d" (Unix.getpid ()) number) in
    write path "";
    Unix.chmod path 0o600
  done;
  let left = listed () in
  assert (List.length left = 203);
  get (B.with_root ~path:scope ~max_bytes:16 (fun store ->
    List.iter (fun name -> assert (S.create store (key name) name = Ok ())) ["first"; "second"; "third"]));
  assert (listed () = List.sort String.compare (["first"; "second"; "third"] @ left));
  assert (List.length killed = 3 && List.for_all random killed)

let () = match Array.to_list Sys.argv with
  | [_; "create"; root; contents] ->
      let result = get (B.with_root ~path:root ~max_bytes:16 (fun store ->
        let first = ref true in
        S.create_stream store (key "object") (fun () ->
          if !first then (first := false; Ok (Some contents))
          else (
            print_endline "staged";
            assert (read_line () = "publish");
            Ok None)))) in
      (match result with
       | Ok () -> print_endline "published"
       | Error S.Exists -> print_endline "exists"
       | Error _ -> failwith "isolated writer failed")
  | [_; "read"; root] ->
      let result = get (B.with_root ~path:root ~max_bytes:16 (fun store ->
        S.read store (key "object"))) in
      print_endline (get result)
  | [_] ->
      ignore (Unix.alarm 300);
      let path = Filename.temp_file "fw-local-storage-" ".dir" in
      Unix.unlink path;
      Unix.mkdir path 0o700;
      let root = Unix.realpath path in
      Fun.protect ~finally:(fun () -> remove root) (fun () ->
        (* Before Eio, whose handler of SIGCHLD would interrupt the wait for a killed writer. *)
        test_leftovers root;
        Eio_main.run (fun _ -> test root; test_offload root))
  | _ -> invalid_arg "unknown storage fixture operation"
