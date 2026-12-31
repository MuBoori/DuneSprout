open Framework_crypto

module Bootstrap = Framework_crypto_bootstrap
module Native = Framework_crypto_internal.Native
module P = Purpose (struct let name = "test.fault" end) ()

(* The OCaml constructor order mirrors the test-only C enum. *)
type fault =
  | None_ | Openssl_context | Openssl_seed | Openssl_rng | Wrapper_context
  | Wrapper_secret | Rng_zero | Rng_negative | Rng_drain | Before_release | Before_acquire

external install_allocator : bool -> bool = "test_fault_install_allocator"
external arm : fault -> unit = "test_fault_arm"
external counts : unit -> int * int * int * int * int * int * int = "test_fault_counts"
external cleanup_waiting : unit -> bool = "test_fault_cleanup_waiting"
external finish_cleanup : unit -> unit = "test_fault_finish_cleanup"
external transitions : unit -> int * int * bool * bool * int = "test_fault_transitions"
external context_leases : Native.context -> int = "test_fault_context_leases" [@@noalloc]
external poll : unit -> unit = "test_fault_poll"
type guard
external create_guard : unit -> guard = "framework_crypto_guard_create"
external clear_guard : guard -> unit = "framework_crypto_guard_clear"
external native_token : guard -> Native.context -> Native.secret option = "framework_crypto_token_create"

let require condition message = if not condition then failwith message
let get = function Ok x -> x | Error e -> failwith (Error.code e)
let expect expected = function
  | Error e when e = expected -> ()
  | Error e -> failwith ("unexpected error " ^ Error.code e)
  | Ok _ -> failwith ("unexpected success, expected " ^ Error.code expected)

let with_runtime env f =
  Bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 ~max_waiting:0 f

let check_counts expected =
  let actual = counts () in
  let show (i, c, r, g, x, s, w) =
    Printf.sprintf "injections=%d rng-calls=%d rng-return=%d guard-clears=%d context-frees=%d secret-frees=%d wiped=%d"
      i c r g x s w
  in
  require (actual = expected) ("expected " ^ show expected ^ ", observed " ^ show actual);
  print_endline (show actual)

let recover rt =
  arm None_;
  let _, before, _, _, _, _, _ = counts () in
  ignore (get (Token.create rt P.value));
  let _, calls, result, _, _, _, _ = counts () in
  require (calls = before + 1 && result = 1) "recovery reached the real RNG"

let provider_failure env fault expected =
  arm fault;
  expect Error.Provider_unavailable
    (with_runtime env (fun _ -> failwith "failed initialization ran the application"));
  check_counts expected;
  arm None_;
  get (with_runtime env (fun rt -> recover rt; Ok ()))

let token_case env fault expected result =
  get (with_runtime env (fun rt ->
    arm fault;
    result (Token.create rt P.value);
    check_counts expected;
    recover rt;
    Ok ()))

let cancelled_cleanup env =
  get (with_runtime env (fun rt ->
    arm Rng_drain;
    Eio.Switch.run (fun sw ->
      let caller_context, ready = Eio.Promise.create () in
      let outcome = Eio.Fiber.fork_promise ~sw (fun () ->
        Eio.Cancel.sub (fun ctx ->
          Eio.Promise.resolve ready ctx;
          try ignore (Token.create rt P.value); false
          with Eio.Cancel.Cancelled Exit -> true)) in
      let ctx = Eio.Promise.await caller_context in
      let rec wait_for_cleanup () =
        if not (cleanup_waiting ()) then (Eio.Fiber.yield (); wait_for_cleanup ())
      in
      Fun.protect ~finally:finish_cleanup (fun () ->
        wait_for_cleanup ();
        (* A collection must be able to rendezvous with the worker while
           the caller still controls the cleanup barrier. *)
        Gc.minor ();
        Eio.Cancel.cancel ctx Exit;
        require (Eio.Promise.await_exn outcome) "the caller did not receive cancellation";
        expect Error.Busy (Token.create rt P.value);
        check_counts (1, 1, 0, 1, 0, 1, 1);
        arm None_);
      let rec await_slot () =
        match Token.create rt P.value with
        | Error Error.Busy -> Eio.Fiber.yield (); await_slot ()
        | result -> ignore (get result)
      in
      await_slot ();
      let _, calls, result, _, _, _, _ = counts () in
      require (calls = 2 && result = 1) "admission returned and the next real RNG call succeeded");
    Ok ()))

exception Transition_signal

let check_leases phase ~expected actual =
  if actual <> expected then
    failwith (Printf.sprintf "context leases %s: expected %d, observed %d" phase expected actual)

let transition_case fault =
  let context = Option.get (Native.create_context ()) in
  let old = Sys.signal Sys.sigusr1 (Sys.Signal_handle (fun _ -> raise Transition_signal)) in
  Fun.protect ~finally:(fun () -> Sys.set_signal Sys.sigusr1 old; Native.close_context context)
    (fun () ->
      let raised =
        let guard = create_guard () in
        try
          ignore (Fun.protect ~finally:(fun () -> clear_guard guard) (fun () ->
            arm fault;
            let result = native_token guard context in
            poll ();
            result));
          false
        with Transition_signal -> true
      in
      let leases_after_cleanup = context_leases context in
      require raised "the real OCaml signal callback did not raise";
      let initial = transitions () in
      let acquire = fault = Before_acquire in
      let returns = if acquire then 1 else 0 in
      (* The explicit poll occurs after the C entry point returns. *)
      require (initial = (returns, returns, not acquire, true, 0))
        "transition returns or guarded ownership differed";
      check_leases "after guard cleanup" ~expected:returns leases_after_cleanup;
      if acquire then check_counts (0, 1, 1, 1, 0, 0, 0)
      else check_counts (0, 0, -2, 1, 0, 1, 1);
      arm None_;
      Gc.full_major ();
      Gc.full_major ();
      let leases_after_gc = context_leases context in
      let _, _, _, _, finalizers = transitions () in
      require (finalizers = returns) "abandoned result finalization differed";
      check_leases "after explicit collections" ~expected:0 leases_after_gc;
      Native.destroy_secret (Option.get (Native.token_create context));
      Printf.printf "release-returned=%d acquire-returned=%d leases-after-cleanup=%d finalizers-after-gc=%d leases-after-gc=%d\n"
        returns returns leases_after_cleanup finalizers leases_after_gc)

let () =
  let name = Sys.argv.(1) in
  let late = name = "late-hooks" in
  require (install_allocator late = not late) "OpenSSL allocator installation result differed";
  if not late then
    match name with
    | "before-release" | "before-acquire" ->
      let fault = if name = "before-release" then Before_release else Before_acquire in
      Eio_main.run (fun _ -> transition_case fault)
    | _ -> Eio_main.run (fun env ->
      match name with
      | "openssl-context" -> provider_failure env Openssl_context (1, 0, -2, 1, 1, 0, 0)
      | "wrapper-context" -> provider_failure env Wrapper_context (1, 0, -2, 1, 0, 0, 0)
      | "openssl-seed" -> token_case env Openssl_seed (1, 1, 1, 1, 0, 0, 0) (fun result -> ignore (get result))
      | "openssl-rng" -> token_case env Openssl_rng (1, 1, 0, 1, 0, 1, 1) (expect Error.Crypto_failure)
      | "wrapper-secret" -> token_case env Wrapper_secret (1, 0, -2, 1, 0, 0, 0) (expect Error.Crypto_failure)
      | "rng-zero" -> token_case env Rng_zero (1, 1, 0, 1, 0, 1, 1) (expect Error.Crypto_failure)
      | "rng-negative" -> token_case env Rng_negative (1, 1, -1, 1, 0, 1, 1) (expect Error.Crypto_failure)
      | "rng-drain" -> cancelled_cleanup env
      | _ -> failwith "unknown isolated native fault")
