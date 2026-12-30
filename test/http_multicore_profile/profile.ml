module B = Framework_http_bootstrap
module M = Gc.Memprof

let rate = 0.001
let depth = 32
let word_bytes = Sys.word_size / 8
let estimated n = float_of_int (n * word_bytes) /. rate

let frames stack =
  match Printexc.backtrace_slots stack with
  | None -> []
  | Some slots -> Array.to_list slots |> List.map (fun slot ->
      let name = Option.value ~default:"?" (Printexc.Slot.name slot) in
      match Printexc.Slot.location slot with
      | None -> `String name
      | Some loc -> `String (Printf.sprintf "%s (%s:%d)" name
          (Filename.basename loc.filename) loc.line_number))

let control env sampled =
  let reader = Eio.Buf_read.of_flow ~max_size:32 (Eio.Stdenv.stdin env) in
  let expect s = if Eio.Buf_read.line reader <> s then failwith "profile interval command" in
  let counts = Hashtbl.create 256 and lock = Mutex.create () in
  let record heap (a : M.allocation) =
    let key = heap, a.source, a.callstack in
    Mutex.protect lock (fun () ->
      let n = Option.value ~default:0 (Hashtbl.find_opt counts key) in
      Hashtbl.replace counts key (n + a.n_samples));
    None in
  let tracker = { M.null_tracker with alloc_minor = record "minor"; alloc_major = record "major" } in
  let retained () =
    Gc.full_major ();
    `Int ((Gc.stat ()).live_words * word_bytes) in
  expect "START";
  let live_before = retained () in
  let profile = if sampled then Some (M.start ~sampling_rate:rate ~callstack_size:depth tracker) else None in
  let before = Gc.allocated_bytes () in
  let allocated = Fun.protect (fun () ->
    print_endline "STARTED";
    expect "STOP";
    (* Requests have finished. Give pending allocation callbacks a safe point. *)
    Eio.Fiber.yield ();
    Gc.minor ();
    Gc.allocated_bytes () -. before)
    ~finally:(fun () -> Option.iter (fun profile -> M.stop (); M.discard profile) profile) in
  let live_after = if sampled then `Null else retained () in
  let rows = Hashtbl.fold (fun (heap, source, stack) n acc ->
    `Assoc ["heap", `String heap; "source", `String (M.string_of_allocation_source source);
            "stack", `List (frames stack); "samples", `Int n; "estimated_bytes", `Float (estimated n)] :: acc)
    counts [] in
  let result = `Assoc ["sampling_rate", `Float (if sampled then rate else 0.);
                      "callstack_depth", `Int depth; "word_bytes", `Int word_bytes;
                      "serving_allocated_bytes", `Float allocated; "process_live_bytes_before", live_before;
                      "process_live_bytes_after", live_after; "rows", `List rows] in
  Printf.printf "%s\n%!" (Yojson.Basic.to_string result)

let () =
  let sampled = match Array.to_list Sys.argv with
    | [_; "sampled"] -> true | [_; "plain"] -> false | _ -> invalid_arg "profile sampled|plain" in
  Eio_main.run @@ fun env ->
  let done_, finish = Eio.Promise.create () in
  Eio.Fiber.first (fun () ->
    Eio.Switch.run @@ fun sw ->
    let listener = Result.get_ok (B.validate ~clock:(Eio.Stdenv.mono_clock env) ~port:0 ~keep_alive:true ()) in
    Result.get_ok (B.run_workers_validated ~sw ~env ~domains:(Result.get_ok (B.Domains.of_int 1))
      ~on_listening:(fun port -> Printf.printf "READY %d\n%!" port) listener
      ~with_worker:(fun _ serve ->
        let app = Handlers.app 64 in
        Eio.Switch.run @@ fun local ->
        Eio.Fiber.fork ~sw:local (fun () -> control env sampled; Eio.Promise.resolve finish ());
        serve app)))
    (fun () -> Eio.Promise.await done_)
