module S = Framework_wal_receiver_startup

let () =
  let input = Unix.openfile Sys.argv.(1) [Unix.O_RDONLY] 0 in
  let config = Fun.protect ~finally:(fun () -> Unix.close input)
      (fun () -> Result.get_ok (S.read_private input)) in
  Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let approval = Result.get_ok (S.approve ~stdenv config) in
  print_endline "ready";
  if read_line () <> "check" then exit 2;
  match S.check_current ~stdenv approval with
  | Ok () -> print_endline "current"
  | Error reason -> print_endline (S.error_code reason)
