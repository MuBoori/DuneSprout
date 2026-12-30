(* Uninstalled observation of the actual startup and shutdown boundaries. *)
let owner = Domain.DLS.new_key (fun () -> None)

let report label =
  match Sys.getenv_opt "FRAMEWORK_TEST_START_EVENTS" with
  | None -> ()
  | Some path ->
      let channel = open_out_gen [Open_wronly; Open_append; Open_text] 0o600 path in
      Fun.protect ~finally:(fun () -> close_out channel) (fun () ->
        output_string channel (label ^ "\n");
        match Domain.DLS.get owner, label with
        | Some index, ("pool.returned" | "passwords.leaving" | "passwords.returned" |
                       "tokens.leaving" | "tokens.returned") ->
            Printf.fprintf channel "unwind.%d.%s\n" index label
        | _ -> ())

let bracket label fn =
  report (label ^ ".called");
  Fun.protect fn ~finally:(fun () -> report (label ^ ".returned"))

let outcome label fn =
  report (label ^ ".called");
  let result = fn () in
  report (label ^ (if Result.is_ok result then ".ready" else ".refused"));
  result

(* Only copied-source test servers can select an acceptor. Bind the turn gate
   before starting any domains, then identify each owner by its factory index. *)
let selected = ref None

let register index =
  Domain.DLS.set owner (Some index);
  Http_worker_turns.register index;
  report ("worker.entered." ^ string_of_int index)

let before_accept () =
  Option.iter (fun (turns, _) ->
    Http_worker_turns.await_turn turns ();
    Workspace_probe.submit report (Option.get (Domain.DLS.get owner))) !selected

let accepted () =
  match !selected, Domain.DLS.get owner with
  | Some (turns, count), Some index ->
      report ("accepted." ^ string_of_int index);
      if Sys.getenv_opt "FRAMEWORK_TEST_TURNS" = Some "cycle" then
        Http_worker_turns.allow turns ((index + 1) mod count)
  | _ -> ()

let serve_workers env count run =
  match Sys.getenv_opt "FRAMEWORK_TEST_TURNS" with
  | Some ("stdin" | "cycle" as mode) ->
      let turns = Http_worker_turns.create count in
      selected := Some (turns, count);
      Fun.protect ~finally:(fun () -> selected := None) @@ fun () ->
      if mode = "cycle" then (Http_worker_turns.allow turns 0; run ()) else
        Workspace_probe.watch env report (fun () -> Eio.Fiber.first run (fun () ->
          let input = Eio.Buf_read.of_flow ~max_size:32 (Eio.Stdenv.stdin env) in
          let rec read () = match Eio.Buf_read.line input with
            | "stop" -> Ok ()
            | "arm" -> Workspace_probe.arm (); read ()
            | raw -> Http_worker_turns.allow turns (int_of_string raw); read () in
          read ()))
  | _ -> run ()
