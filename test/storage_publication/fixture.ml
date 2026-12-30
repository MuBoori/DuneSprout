module Storage = Framework_storage
module Bootstrap = Framework_storage_bootstrap

let get = function Ok value -> value | Error _ -> failwith "storage fixture failed"
(* Empty, or a directory below the root of the store with a slash at its end. *)
let prefix = Sys.argv.(1)
let published = get (Storage.Key.of_string (prefix ^ "published"))
let another = get (Storage.Key.of_string (prefix ^ "another"))
let contents = "one complete publication"

let visible root names =
  let actual = Array.to_list (Sys.readdir root) |> List.sort String.compare in
  assert (actual = names)

let verify ~root provider =
  Bootstrap.with_caller provider @@ fun caller ->
  visible root ["published"];
  assert (Storage.read caller published = Ok contents);
  assert (Storage.create caller published "different" = Error Storage.Exists);
  assert (Storage.read caller published = Ok contents);
  assert (Storage.create caller another "slot released" = Ok ());
  visible root ["another"; "published"]

let create provider result =
  Bootstrap.with_caller provider (fun caller -> assert (Storage.create caller published contents = result))

let remove provider result =
  Bootstrap.with_delete provider (fun deletion ->
    assert (Framework_storage_delete.remove deletion published = result))

(* Each call of the engine at least once, and nothing goes wrong. *)
let succeed ~root provider =
  create provider (Ok ());
  remove provider (Ok ());
  visible root [];
  create provider (Ok ());
  verify ~root provider

(* The first creation gives [error]. Its object is there or not, and in no case a staging file. *)
let create_fails error ~present ~root provider =
  create provider (Error error);
  if not present then (visible root []; create provider (Ok ()));
  verify ~root provider

(* The object is there before the start, so that the calls of the removal are the first ones. *)
let remove_fails error ~present ~root provider =
  visible root ["published"];
  remove provider (Error error);
  if present then (visible root ["published"]; remove provider (Ok ()));
  visible root [];
  create provider (Ok ());
  verify ~root provider

(* A fault that stays. *)
let never error ~root provider =
  create provider (Error error);
  visible root []

let with_fifo setting f =
  let fd = Unix.openfile (Sys.getenv setting) [Unix.O_RDWR; Unix.O_CLOEXEC] 0 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> f fd)

let inspect_pause ~root ~renamed =
  if renamed then visible root ["published"]
  else
    match Array.to_list (Sys.readdir root) with
    | [name] when String.starts_with ~prefix:".fw-store-" name -> ()
    | _ -> failwith "exclusive rename has not happened"

let cancel_publish ~renamed ~root provider =
  with_fifo "FW_TEST_PUBLICATION_READY" @@ fun ready ->
  with_fifo "FW_TEST_PUBLICATION_RELEASE" @@ fun release ->
  Eio.Switch.run (fun sw ->
    let context, supply_context = Eio.Promise.create () in
    let completed = Eio.Fiber.fork_promise ~sw (fun () ->
      match Eio.Cancel.sub (fun ctx ->
        Eio.Promise.resolve supply_context ctx;
        Bootstrap.with_caller provider (fun caller ->
          assert (Storage.create caller published contents = Ok ());
          Eio.Fiber.check ())) with
      | () -> false
      | exception Eio.Cancel.Cancelled _ -> true) in
    let ctx = Eio.Promise.await context in
    let message = Bytes.create 1 in
    Eio_unix.run_in_systhread (fun () -> assert (Unix.read ready message 0 1 = 1));
    Fun.protect ~finally:(fun () ->
      assert (Unix.write_substring release "g" 0 1 = 1)) (fun () ->
      assert (Bytes.get message 0 = 'r');
      inspect_pause ~root ~renamed;
      Eio.Cancel.cancel ctx Exit;
      assert (Eio.Promise.peek completed = None);
      Bootstrap.with_caller provider (fun caller ->
        assert (Storage.read caller published = Error Storage.Busy);
        assert (Storage.create caller another "must wait" = Error Storage.Busy)));
    assert (Eio.Promise.await_exn completed));
  verify ~root provider

let () =
  let root = Sys.getenv "FW_TEST_PUBLICATION_DIRECTORY" in
  let store = if prefix = "" then root else Filename.dirname root in
  let error () = match Sys.argv.(3) with
    | "commit-unknown" -> Storage.Commit_unknown
    | "unavailable" -> Storage.Unavailable
    | "forbidden" -> Storage.Forbidden
    | "not-found" -> Storage.Not_found
    | "exists" -> Storage.Exists
    | _ -> failwith "unknown storage error" in
  let present () = match Sys.argv.(4) with
    | "present" -> true
    | "absent" -> false
    | _ -> failwith "present or absent" in
  Eio_main.run @@ fun _env ->
  let scenario = match Sys.argv.(2) with
    | "succeed" -> succeed
    | "create" -> create_fails (error ()) ~present:(present ())
    | "remove" -> remove_fails (error ()) ~present:(present ())
    | "never" -> never (error ())
    | "pause-sync" -> cancel_publish ~renamed:true
    | "pause-rename" -> cancel_publish ~renamed:false
    | _ -> failwith "unknown storage fixture scenario" in
  get (Bootstrap.with_offload ~path:store ~max_bytes:64 ~max_inflight:1 (scenario ~root));
  print_endline "Verified storage publication and released its reservation."
