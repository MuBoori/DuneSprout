(* What the tests here share for counting descriptors: a late close is waited for, and
   a leak is not. *)
let number = Alcotest.(check int)

(* As the end of an Eio loop with eio_posix: another thread closes the last end. *)
let test_late () =
  let before = Descriptors.count () in
  let reader, writer = Unix.pipe ~cloexec:true () in
  Unix.close reader;
  let closes = Thread.create (fun () -> Unix.sleepf 0.2; Unix.close writer) () in
  Descriptors.settle "a late close" before;
  number "closed" before (Descriptors.count ());
  Thread.join closes

let test_leak () =
  let before = Descriptors.count () in
  let reader, writer = Unix.pipe ~cloexec:true () in
  Fun.protect ~finally:(fun () -> Unix.close reader; Unix.close writer) @@ fun () ->
  match Descriptors.settle ~within:0.2 "the case" before with
  | () -> Alcotest.fail "a leak passed"
  | exception Failure message ->
      let has part = Alcotest.(check bool) (part ^ ": " ^ message) true
          (List.exists (fun i -> String.starts_with ~prefix:part (String.sub message i (String.length message - i)))
             (List.init (String.length message) Fun.id)) in
      has "the case"; has (Printf.sprintf "%d descriptors, not %d" (before + 2) before);
      (* Every number is there, also one of which the system does not tell the file. *)
      List.iter (fun name -> has (" " ^ List.hd (String.split_on_char ' ' name) ^ " ")) (Descriptors.names ());
      has " pipe "

(* The second case is refused, because the first one left something. The third is refused
   for the same fault, without a wait of its own and also when the count is right again:
   nothing that was open at the second is a new baseline. *)
let test_between () =
  let bound = Bound.start 30. in
  let kept = ref None in
  Bound.run bound "leaves one" (fun () -> kept := Some (Unix.dup Unix.stdin));
  let refused settles name =
    let start = Unix.gettimeofday () in
    match Bound.run ~settles bound name (fun () -> Alcotest.fail (name ^ " began")) with
    | () -> assert false
    | exception Failure message -> message, Unix.gettimeofday () -. start in
  let first, _ = refused 0.2 "the second" in
  Alcotest.(check bool) first true (String.starts_with ~prefix:"before the second: " first);
  let later name =
    let message, took = refused 10. name in
    Alcotest.(check string) name (name ^ " is not begun: descriptors were left before the second") message;
    Alcotest.(check bool) (Printf.sprintf "%s: at once, not after %g s" name took) true (took < 5.) in
  later "the third";
  Unix.close (Option.get !kept);
  later "the fourth"

let () = Alcotest.run "descriptors" ["count", [
  Alcotest.test_case "between two cases" `Quick test_between;
  Alcotest.test_case "a late close" `Quick test_late; Alcotest.test_case "a leak" `Quick test_leak]]
