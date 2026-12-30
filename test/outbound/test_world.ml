(* outbound-03 Task 1: what one call uses from outside the engine. The real
   engine starts a stand-in helper here: a script that keeps what it reads and
   answers with a prepared text for each host and port. *)
module I = Framework_outbound_internal
module E = I.Endpoint
module Q = I.Request
module R = Q.Recorded

let sentinel = "s3cr3t-sentinel"
let secret = Q.Secret (Option.get (Q.secret sentinel))

let declare ?(host = "api.fixture.test") ?(port = 443) ?(retries = E.No_retries) ?(max_concurrent = 4)
    ?(methods = [E.Get; E.Post]) name =
  Result.get_ok (E.declare ~name ~endpoint_class:(E.Internal (Option.to_list (E.range "127.0.0.0/8"))) ~host ~port
    ~methods ~path_prefix:"/"
    ~limits:{ max_request_body = 64; max_response_head = 4096; max_response_headers = 32; max_response_body = 4096 }
    ~timeouts:{ resolve_ms = 60_000; connect_ms = 30_000; handshake_ms = 30_000; idle_ms = 60_000; total_ms = 300_000 }
    ~redirects:(E.Follow_declared { max_hops = 3 }) ~retries ~max_concurrent ())

let material = I.Material.{ root = "r"; root_sha256 = ""; crl = None; crl_sha256 = None }
let localhost ~host:_ ~port:_ = Ok [Option.get (E.parse_address "127.0.0.1")]

(* {2 An environment that notes its use} *)

module Noted = struct
  type t = { real : Eio_unix.Process.mgr_ty Eio.Std.r; note : unit -> unit }
  let spawn_unix t ~sw ?cwd ?pgid ?uid ?gid ?login_tty ~env ~fds ~executable args =
    t.note ();
    Eio_unix.Process.spawn_unix ~sw t.real ?cwd ?pgid ?uid ?gid ?login_tty ~fds ~env ~executable args
end
module Noting_manager = Eio_unix.Process.Make_mgr (Noted)

(* [spawn] before each start, [sleep] with the seconds of each wait (from the
   last look at the clock, which is Eio's own just before), [now] at each look
   at the wall clock. *)
let noting ?(spawn = ignore) ?(sleep = ignore) ?(now = Fun.id) env =
  let real = Eio.Stdenv.mono_clock env and wall = Eio.Stdenv.clock env in
  let seen = ref (Eio.Time.Mono.now real) in
  let module Mono = struct
    type t = unit
    type time = Mtime.t
    let now () = seen := Eio.Time.Mono.now real; !seen
    let sleep_until () due =
      sleep (Mtime.Span.to_float_ns (Mtime.span !seen due) /. 1e9);
      Eio.Time.Mono.sleep_until real due
  end in
  let module Wall = struct
    type t = unit
    type time = float
    let now () = now (Eio.Time.now wall)
    let sleep_until () due = Eio.Time.sleep_until wall due
  end in
  let manager = Eio.Resource.T (Noted.{ real = Eio.Stdenv.process_mgr env; note = spawn },
                                Eio_unix.Process.Pi.mgr_unix (module Noting_manager)) in
  Eio_unix.Stdenv.override env ~process_mgr:manager ~mono_clock:(Eio.Resource.T ((), Eio.Time.Pi.clock (module Mono)))
    ~clock:(Eio.Resource.T ((), Eio.Time.Pi.clock (module Wall)))

(* {2 The stand-in helper} *)

let read file = In_channel.with_open_bin file In_channel.input_all
let write file text = Out_channel.with_open_bin file (fun out -> output_string out text)

(* Its arguments are the address, the port and the host. *)
let with_helper answers use =
  let directory = Filename.temp_dir "fw-outbound-world-" "" in
  let file name = Filename.concat directory name in
  Fun.protect ~finally:(fun () ->
    Array.iter (fun name -> Sys.remove (file name)) (Sys.readdir directory); Unix.rmdir directory) @@ fun () ->
  List.iter (fun (place, answer) -> write (file (place ^ ".answer")) answer) answers;
  write (file "helper") (Printf.sprintf {|#!/bin/sh
echo "$7" >> '%s/totals'
place='%s'/"$3-$2"
if [ ! -e "$place.answer" ]; then echo 'FAILED connect'; exit 1; fi
echo 'PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 fresh no-early-data chain-mldsa65 5 100 200'
/bin/cat > "$place.request"
exec /bin/cat "$place.answer"
|} directory directory);
  Unix.chmod (file "helper") 0o700;
  let frames = String.length (I.Material.frame material) in
  let received place =
    let all = read (file (place ^ ".request")) in String.sub all frames (String.length all - frames) in
  use (file "helper") received

let within env f = match Eio.Time.with_timeout (Eio.Stdenv.clock env) 60. (fun () -> Ok (f ())) with
  | Ok value -> value
  | Error `Timeout -> Alcotest.fail "no end within 60 s"

let resolver sw lookup = I.Resolver.create ~sw ~max_in_flight:4 lookup

let create ?world ?(environment = Framework_core.Configuration.Test) ?(material = I.Material.Ready material)
    ?(lookup = localhost) ~sw ~helper env endpoints =
  I.Client.create ~sw env ~environment ~registry:(Result.get_ok (I.Registry.make endpoints))
    ~material:(fun _ -> material) ~executable:(Some helper) ~resolver:(resolver sw lookup) ~max_helpers:4 ?world ()

let code = function Ok (r : I.Response.t) -> Printf.sprintf "ok %d %S" r.status r.body | Error e -> I.Error.code e
let get = Q.make ~meth:E.Get ~path:"" ()

let show endpoint recorded =
  let value = function R.Plain text -> text | R.Redacted -> "(redacted)" in
  Printf.sprintf "%s: %s %s%s [%s] %S" (E.name endpoint) (E.method_label (R.meth recorded)) (R.target recorded)
    (if R.keyed recorded then " keyed" else "")
    (String.concat "; " (List.map (fun (name, v) -> name ^ "=" ^ value v) (R.headers recorded))) (R.body recorded)

(* The world of these tests: nothing of the real one but what [env] passes on. *)
let world ?(lookup = localhost) ?(backoff = ignore) ?(draw = fun _ -> 0) ?(connecting = fun _ _ -> ()) ~sw env () =
  I.Client.{ env; resolver = resolver sw lookup; backoff; draw; limiting = (fun _ clock -> clock); connecting }

(* {2 Tests} *)

let ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
let redirect status target =
  Printf.sprintf "HTTP/1.1 %d Moved\r\nLocation: %s\r\nContent-Length: 0\r\n\r\n" status target

(* Every connection is described just before its helper is started, in the
   domain of the call, and the description is that of the bytes the helper gets. *)
let test_told () =
  Eio_main.run @@ fun env ->
  within env @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  with_helper ["api.fixture.test-443", redirect 307 "https://other.fixture.test/again?q=1";
               "other.fixture.test-443", redirect 303 "https://other.fixture.test:444/last";
               "other.fixture.test-444", ok] @@ fun helper received ->
  let first = declare "first" and second = declare ~host:"other.fixture.test" "second" in
  let third = declare ~host:"other.fixture.test" ~port:444 "third" in
  let events = ref [] and domains = ref [] in
  let note event = events := event :: !events in
  let world = world ~sw (noting ~spawn:(fun () -> note "start") (env :> Eio_unix.Stdenv.base))
      ~connecting:(fun endpoint recorded ->
        domains := Domain.self () :: !domains; note (show endpoint recorded)) in
  let client = create ~world ~sw ~helper env [first; second; third] in
  let request = Q.make ~meth:E.Post ~path:"in" ~query:["k", "a b"] ~idempotency_key:"key-1" ~body:"{}"
      ~headers:["Authorization", secret; "X-Note", secret; "X-Plain", Q.Plain "p"; "Content-Type", Q.Plain "a/b"] () in
  Alcotest.(check string) "answer" "ok 200 \"ok\"" (code (I.Client.call client I.Scope.ambient first request));
  Alcotest.(check (list string)) "each connection, then its helper"
    ["first: POST /in?k=a%20b keyed [authorization=(redacted); x-note=(redacted); x-plain=p; content-type=a/b] \"{}\"";
     "start"; "second: POST /again?q=1 keyed [x-plain=p; content-type=a/b] \"{}\"";
     "start"; "third: GET /last keyed [x-plain=p] \"\""; "start"] (List.rev !events);
  Alcotest.(check bool) "in the domain of the call" true (List.for_all (( = ) (Domain.self ())) !domains);
  let fixed host = "Host: " ^ host ^ "\r\nConnection: close\r\nAccept-Encoding: identity\r\n" in
  List.iter (fun (place, bytes) -> Alcotest.(check string) place bytes (received place))
    ["api.fixture.test-443", "POST /in?k=a%20b HTTP/1.1\r\n" ^ fixed "api.fixture.test"
       ^ "Content-Length: 2\r\nIdempotency-Key: key-1\r\nauthorization: s3cr3t-sentinel\r\nx-note: s3cr3t-sentinel\r\n\
          x-plain: p\r\ncontent-type: a/b\r\n\r\n{}";
     "other.fixture.test-443", "POST /again?q=1 HTTP/1.1\r\n" ^ fixed "other.fixture.test"
       ^ "Content-Length: 2\r\nIdempotency-Key: key-1\r\nx-plain: p\r\ncontent-type: a/b\r\n\r\n{}";
     "other.fixture.test-444", "GET /last HTTP/1.1\r\n" ^ fixed "other.fixture.test:444"
       ^ "Idempotency-Key: key-1\r\nx-plain: p\r\n\r\n"]

(* Nothing is told of a call that ends before its helper would be started. *)
let test_not_told () =
  Eio_main.run @@ fun env ->
  within env @@ fun () ->
  let refused name expected ?environment ?material ?lookup ?(now = Fun.id) ?(scope = I.Scope.ambient) ?(asked = Fun.id)
      ?(request = get) ?(before = ignore) () =
    Eio.Switch.run @@ fun sw ->
    with_helper ["api.fixture.test-443", ok] @@ fun helper _ ->
    let api = declare "api" and events = ref [] in
    let client = ref None in
    let lookup = Option.map (fun lookup -> fun ~host:_ ~port:_ -> lookup (Option.get !client)) lookup in
    let world = world ~sw ?lookup (noting ~now ~spawn:(fun () -> events := "start" :: !events) (env :> Eio_unix.Stdenv.base))
        ~connecting:(fun _ _ -> events := "told" :: !events) in
    let made = create ~world ?environment ?material ~sw ~helper env [api] in
    client := Some made;
    before made;
    Alcotest.(check string) name expected (code (I.Client.call made scope (asked api) request));
    Alcotest.(check (list string)) (name ^ ": nothing told or started") [] !events in
  let address = localhost ~host:"" ~port:0 in
  refused "another endpoint" "endpoint_unknown" ~asked:(fun _ -> declare "api") ();
  refused "a closed client" "cancelled" ~before:I.Client.close ();
  refused "no grant" "grant_required" ~environment:Framework_core.Configuration.Production ();
  refused "a scope without it" "grant_refused" ~scope:(I.Scope.Privileged.declared ["other"]) ();
  refused "a disabled endpoint" "endpoint_disabled:root_invalid" ~material:(I.Material.Disabled I.Error.Root_invalid) ();
  refused "a method" "method_not_allowed" ~request:(Q.make ~meth:E.Delete ~path:"" ()) ();
  refused "a path" "path_refused" ~request:(Q.make ~meth:E.Get ~path:"../x" ()) ();
  refused "a header" "header_refused" ~request:(Q.make ~meth:E.Get ~path:"" ~headers:["Host", Q.Plain "x"] ()) ();
  refused "a body" "body_too_large" ~request:(Q.make ~meth:E.Post ~path:"" ~body:(String.make 65 'b') ()) ();
  refused "a failed lookup" "resolve_failed" ~lookup:(fun _ -> Error ()) ();
  refused "an address" "address_refused:outside_declared_range"
    ~lookup:(fun _ -> Ok [Option.get (E.parse_address "10.0.0.1")]) ();
  (* The last check before the start. *)
  refused "closed during the lookup" "cancelled" ~lookup:(fun client -> I.Client.close client; address) ();
  let later = ref 0. in
  refused "a grant that ends during the lookup" "grant_refused" ~environment:Framework_core.Configuration.Production
    ~now:(fun now -> now +. !later) ~lookup:(fun _ -> later := 3600.; address)
    ~scope:(I.Scope.Privileged.granted ~endpoints:["api"]
              ~expires_ms:(Int64.of_float ((Eio.Time.now (Eio.Stdenv.clock env) +. 1800.) *. 1000.))) ();
  (* A second call beside one that still waits for its lookup. *)
  Eio.Switch.run @@ fun sw ->
  let api = declare ~max_concurrent:1 "api" and told = ref 0 in
  let looking, looked = Eio.Promise.create () and answered, answer = Eio.Promise.create () in
  let lookup ~host:_ ~port:_ = Eio.Promise.resolve looked (); Eio.Promise.await answered; Error () in
  let world = world ~sw ~lookup (env :> Eio_unix.Stdenv.base) ~connecting:(fun _ _ -> incr told) in
  let client = create ~world ~sw ~helper:"/nonexistent/helper" env [api] in
  let call () = code (I.Client.call client I.Scope.ambient api get) in
  let one, other = Eio.Fiber.pair call (fun () ->
    Eio.Promise.await looking; let code = call () in Eio.Promise.resolve answer (); code) in
  Alcotest.(check (list string)) "two calls, one slot" ["resolve_failed"; "overloaded"] [one; other];
  Alcotest.(check int) "neither told" 0 !told

(* A call takes everything from a world of its own and nothing from what
   [create] was given. *)
let test_own_world () =
  Eio_main.run @@ fun env ->
  within env @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  let base = (env :> Eio_unix.Stdenv.base) in
  let outside = ref [] in
  let note what = outside := what :: !outside in
  let given = noting base ~spawn:(fun () -> note "start") ~sleep:(fun _ -> note "sleep")
      ~now:(fun now -> note "clock"; now) in
  let api = declare "api" ~retries:(E.Retry { attempts = 3; base_backoff_ms = 20_000; max_backoff_ms = 30_000;
                                              retry_statuses = [] }) in
  let worlds = ref [] in
  let make () =
    let waits = ref [] and starts = ref 0 and told = ref 0 and lookups = ref 0 in
    worlds := (waits, starts, told, lookups) :: !worlds;
    world ~sw (noting ~spawn:(fun () -> incr starts) base) ~backoff:(fun s -> waits := s :: !waits)
      ~draw:(fun bound -> bound - 1) ~connecting:(fun _ _ -> incr told)
      ~lookup:(fun ~host ~port -> incr lookups; localhost ~host ~port) () in
  with_helper [] @@ fun helper _ ->
  let client = create ~world:make ~sw ~helper given [api]
      ~lookup:(fun ~host:_ ~port:_ -> note "lookup"; Error ()) in
  Alcotest.(check int) "no world before a call" 0 (List.length !worlds);
  let call () = code (I.Client.call client I.Scope.ambient api get) in
  let one, other = Eio.Fiber.pair call call in
  Alcotest.(check (list string)) "two calls" ["retry_exhausted:connect_failed"; "retry_exhausted:connect_failed"] [one; other];
  Alcotest.(check int) "a world for each" 2 (List.length !worlds);
  List.iter (fun (waits, starts, told, lookups) ->
    Alcotest.(check (list (float 0.))) "the longest backoffs" [30.; 20.] !waits;
    Alcotest.(check (list int)) "starts, told, lookups" [3; 3; 1] [!starts; !told; !lookups]) !worlds;
  Alcotest.(check (list string)) "nothing from outside the world" [] !outside

(* The start of a call is read from the clock of its world, which stands still
   here but for the backoffs: the total limit that each helper gets is what is
   left of 300 s. *)
let test_start () =
  Eio_main.run @@ fun env ->
  within env @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  let now = ref (Mtime.of_uint64_ns 7_000_000_000L) in
  let module Standing = struct
    type t = unit
    type time = Mtime.t
    let now () = !now
    let sleep_until () _ = Eio.Fiber.await_cancel ()
  end in
  let standing = Eio_unix.Stdenv.override (env :> Eio_unix.Stdenv.base)
      ~mono_clock:(Eio.Resource.T ((), Eio.Time.Pi.clock (module Standing))) in
  let backoff s = now := Option.get (Mtime.add_span !now (Option.get (Mtime.Span.of_float_ns (s *. 1e9)))) in
  let api = declare "api" ~retries:(E.Retry { attempts = 3; base_backoff_ms = 20_000; max_backoff_ms = 30_000;
                                              retry_statuses = [] }) in
  with_helper [] @@ fun helper _ ->
  let client = create ~world:(world ~sw ~backoff ~draw:(fun bound -> bound - 1) standing) ~sw ~helper env [api] in
  Alcotest.(check string) "call" "retry_exhausted:connect_failed" (code (I.Client.call client I.Scope.ambient api get));
  Alcotest.(check string) "what is left for each attempt" "300000\n280000\n250000\n"
    (read (Filename.concat (Filename.dirname helper) "totals"))

(* Without [world]: the given environment and resolver, a backoff that waits on
   its clock, and a draw that varies. *)
let test_default () =
  Eio_main.run @@ fun env ->
  within env @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  let starts = ref 0 and waits = ref [] and lookups = ref 0 and looks = ref 0 in
  let given = noting (env :> Eio_unix.Stdenv.base) ~spawn:(fun () -> incr starts)
      ~sleep:(fun s -> if s < 1. then waits := s :: !waits) ~now:(fun now -> incr looks; now) in
  let api = declare "api" ~retries:(E.Retry { attempts = 5; base_backoff_ms = 100; max_backoff_ms = 100;
                                              retry_statuses = [] }) in
  with_helper [] @@ fun helper _ ->
  let client = create ~sw ~helper given [api] ~lookup:(fun ~host ~port -> incr lookups; localhost ~host ~port) in
  let started = Eio.Time.Mono.now (Eio.Stdenv.mono_clock env) in
  for _ = 1 to 2 do
    Alcotest.(check string) "call" "retry_exhausted:connect_failed" (code (I.Client.call client I.Scope.ambient api get))
  done;
  let real = Mtime.Span.to_float_ns (Mtime.span started (Eio.Time.Mono.now (Eio.Stdenv.mono_clock env))) /. 1e9 in
  Alcotest.(check (list int)) "starts, lookups, backoffs" [10; 2; 8] [!starts; !lookups; List.length !waits];
  Alcotest.(check bool) "the wall clock was asked" true (!looks > 0);
  Alcotest.(check bool) "each from half to the whole" true (List.for_all (fun s -> s >= 0.0499 && s <= 0.1001) !waits);
  Alcotest.(check bool) "they were waited for" true (real >= 0.4);
  (* Eight equal draws of 51 values: once in 51^7. *)
  let ms = List.map (fun s -> Float.to_int (Float.round (s *. 1000.))) !waits in
  Alcotest.(check bool) "and are random" true (List.length (List.sort_uniq Int.compare ms) > 1)

(* The facade and the bootstrap have no way to give a world. *)
let words text =
  String.split_on_char ' ' (String.map (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' as c -> c | _ -> ' ') text)
let test_unnamed () =
  let names file = List.filter (fun word -> List.mem word ["world"; "recorded"; "Recorded"; "connecting"; "limiting"]) (words (read file)) in
  Alcotest.(check bool) "the engine names them" true (names "../../lib/outbound/internal/client.mli" <> []);
  List.iter (fun file -> Alcotest.(check (list string)) file [] (names file))
    ["../../lib/outbound/framework_outbound.ml"; "../../lib/outbound/framework_outbound.mli";
     "../../lib/outbound_pq/framework_outbound_bootstrap.ml"; "../../lib/outbound_pq/framework_outbound_bootstrap.mli"]

let () = Alcotest.run "outbound world"
  ["world", [Alcotest.test_case "told of each connection" `Quick test_told;
             Alcotest.test_case "not told of a refused call" `Quick test_not_told;
             Alcotest.test_case "a world for each call" `Quick test_own_world;
             Alcotest.test_case "the start of a call" `Quick test_start;
             Alcotest.test_case "the default" `Quick test_default;
             Alcotest.test_case "facade and bootstrap" `Quick test_unnamed]]
