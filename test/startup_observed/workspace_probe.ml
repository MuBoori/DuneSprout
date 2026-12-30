(* Same native allocator gate as the password suite, submitted through the
   actual domain-local password runtime acquired by Account_bootstrap. *)
module Runtime = Framework_crypto_internal.Runtime
type guard
external create_guard : unit -> guard = "framework_crypto_guard_create"
external clear_guard : guard -> unit = "framework_crypto_guard_clear"
external arm : unit -> unit = "framework_crypto_test_password_arm" [@@noalloc]
external active : unit -> bool = "framework_crypto_test_password_active" [@@noalloc]
external release : unit -> unit = "framework_crypto_test_password_release" [@@noalloc]
external peak : unit -> int = "framework_crypto_test_password_peak" [@@noalloc]
external hash : guard -> Framework_crypto_internal.Native.context -> string ->
  (string * string, int) result = "framework_crypto_test_password_hash"

let local = Domain.DLS.new_key (fun () -> None)
let with_runtime runtime run =
  match Sys.getenv_opt "FRAMEWORK_TEST_NATIVE_DRAIN" with
  | None -> run runtime
  | Some _ ->
      Domain.DLS.set local (Some runtime);
      Fun.protect ~finally:(fun () -> Domain.DLS.set local None) (fun () -> run runtime)

let submit report index =
  match Domain.DLS.get local with
  | None -> ()
  | Some runtime ->
      Domain.DLS.set local None;
      let event label = report ("probe." ^ label ^ "." ^ string_of_int index) in
      event "submit";
      let job () = Runtime.run runtime (fun () ->
        let guard = create_guard () in
        Fun.protect ~finally:(fun () -> clear_guard guard) @@ fun () ->
        match hash guard (Runtime.context runtime) "disposable workspace control" with
        | Ok _ -> Ok () | Error _ -> Error Framework_crypto.Error.Crypto_failure) in
      match Eio.Switch.run (fun sw ->
        let pending = Eio.Fiber.fork_promise ~sw job in
        event "dispatched";
        Eio.Promise.await_exn pending) with
      | Error Framework_crypto.Error.Busy -> event "busy"
      | Error _ | Ok () -> failwith "unexpected workspace outcome before shutdown"
      | exception (Eio.Cancel.Cancelled _ as ex) -> event "cancelled"; raise ex

let watch env report run =
  match Sys.getenv_opt "FRAMEWORK_TEST_NATIVE_DRAIN" with
  | None -> run ()
  | Some path ->
      Eio.Switch.run @@ fun sw ->
      Fun.protect ~finally:release @@ fun () ->
      Eio.Fiber.fork_daemon ~sw (fun () ->
        let rec until predicate =
          if not (predicate ()) then (Eio.Time.Mono.sleep (Eio.Stdenv.mono_clock env) 0.005; until predicate) in
        until active;
        report "probe.active";
        until (fun () -> Sys.file_exists path);
        assert (active () && peak () = 1);
        report "probe.releasing";
        release ();
        `Stop_daemon);
      run ()
