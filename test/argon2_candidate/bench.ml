module Password = Framework_crypto_internal.Password
module Candidate = Password.Candidate

let get = function
  | Ok value -> value
  | Error error -> failwith (Framework_crypto.Error.code error)

let vector profile tag =
  profile ^ "$AgICAgICAgICAgICAgICAg$" ^ tag

let current = vector "fw-argon2id-v1" "_t2AK4axcjCEPG0_AlyB0_Ry-_naryaJf6iIRHMhZ-w"
let candidate = vector "fw-argon2id-v2" "519lyhIrFzQ86KiMe8wSsonB3dNzoc0jcO6QmdPL8j4"

let operation mode runtime =
  let input = get (Password.input (String.make 32 '\001')) in
  match mode with
  | "current" | "candidate" ->
      let record = match mode with
        | "current" -> get (Password.record_of_string current)
        | _ -> get (Candidate.record_of_string candidate) in
      fun () -> Result.map (fun verified -> assert verified) (Password.verify runtime input record)
  | "upgrade" | "rejected" ->
      let dummies = get (Candidate.prepare_dummies runtime input) in
      let record = if mode = "upgrade" then Some (get (Password.record_of_string current)) else None in
      fun () ->
        Result.map (function Candidate.Upgrade _ -> assert (mode = "upgrade")
          | Rejected -> assert (mode = "rejected") | Accepted -> assert false)
          (Candidate.verify_and_prepare runtime ~dummies ~promote:true input record)
  | _ -> invalid_arg "expected current, candidate, upgrade or rejected"

let () =
  let mode = Sys.argv.(1) in
  let width = int_of_string Sys.argv.(2) in
  if width <> 1 && width <> 3 then invalid_arg "expected width 1 or 3";
  let batches = if width = 1 then 24 else 8 in
  Eio_main.run @@ fun env ->
  get (Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env)
    ~workers:1 ~max_waiting:2 (fun runtime ->
      let operation = operation mode runtime in
      get (operation ());
      let durations = ref [] in
      let timed () =
        let started = Mtime_clock.counter () in
        get (operation ());
        durations := Mtime.Span.to_float_ns (Mtime_clock.count started) /. 1e6 :: !durations in
      let cpu = Sys.time () in
      for _ = 1 to batches do
        if width = 1 then timed ()
        else Eio.Switch.run (fun sw ->
          let requests = List.init width (fun _ -> Eio.Fiber.fork_promise ~sw timed) in
          assert (operation () = Error Framework_crypto.Error.Busy);
          List.iter Eio.Promise.await_exn requests)
      done;
      let cpu = Sys.time () -. cpu in
      let ordered = Array.of_list (List.sort Float.compare !durations) in
      let percentile p = ordered.(int_of_float (ceil (p *. float (Array.length ordered))) - 1) in
      Printf.printf "%s width=%d count=%d p50=%.1fms p95=%.1fms cpu=%.3fs\n"
        mode width (Array.length ordered) (percentile 0.50) (percentile 0.95) cpu;
      Ok ()))
