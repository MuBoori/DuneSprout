(* When a listing says that the working directory is empty (outbound-02;
   Amendment 7). A listing that the system breaks off ends like a whole one. *)
module N = Framework_process_internal.Installation

external descriptor : int -> Unix.file_descr = "%identity"
external number : Unix.file_descr -> int = "%identity"

let listing entries =
  let left = ref entries in
  fun () -> match !left with
    | [] -> raise End_of_file
    | entry :: rest -> left := rest; entry

let answer next = match N.only_dots next with
  | true -> "empty" | false -> "not empty" | exception N.Not_looked -> "not looked"

let listings () =
  List.iter (fun (entries, expected) ->
      Alcotest.(check string) (String.concat " " ("entries:" :: entries)) expected (answer (listing entries)))
    [["."; ".."], "empty"; [".."; "."], "empty"; ["."; ".."; "a"], "not empty"; ["a"; "."; ".."], "not empty";
     ["."; "a"], "not empty"; [], "not looked"; ["."], "not looked"; [".."], "not looked"; ["."; "."], "not looked"]

(* The system call itself fails, because its descriptor is closed. *)
let broken () =
  let lowest = Unix.openfile "/dev/null" [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 in
  let next = number lowest in
  Unix.close lowest;
  let entries = Unix.opendir "." in
  Alcotest.(check bool) "its descriptor" true ((Unix.fstat (descriptor next)).st_kind = Unix.S_DIR);
  Unix.close (descriptor next);
  Alcotest.(check string) "a broken listing" "not looked" (answer (fun () -> Unix.readdir entries))

let () = Alcotest.run "process-installation" ["empty", [
  Alcotest.test_case "listings" `Quick listings; Alcotest.test_case "a failed call" `Quick broken]]
