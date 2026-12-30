(* The descriptors of this process, for every test here that counts them. *)

let listed () = Sys.readdir "/dev/fd"
let count () = Array.length (listed ())

(* What was listed, for a message: every number and, where the system tells, the file.
   One of them listed the others and is closed again. *)
let names () =
  let name number =
    let path = "/dev/fd/" ^ number in
    match Unix.stat path with
    | exception Unix.Unix_error (error, _, _) -> Printf.sprintf "%s (%s)" number (Unix.error_message error)
    | about ->
        let kind = match about.st_kind with
          | S_REG -> "file" | S_DIR -> "directory" | S_CHR -> "device" | S_BLK -> "block device" | S_LNK -> "link"
          | S_FIFO -> "pipe" | S_SOCK -> "socket" in
        let what = match Unix.readlink path with what -> what | exception Unix.Unix_error _ -> string_of_int about.st_ino in
        Printf.sprintf "%s %s %s" number kind what in
  List.map name (List.sort (fun a b -> compare (int_of_string a) (int_of_string b)) (Array.to_list (listed ())))

(* Waits until so many are open, and fails with what is open when that does not come. *)
let settle ?(within = 10.) name expected =
  let until = Unix.gettimeofday () +. within in
  let rec wait () =
    let found = count () in
    if found <> expected then
      if Unix.gettimeofday () < until then (Unix.sleepf 0.001; wait ())
      else failwith (Printf.sprintf "%s: %d descriptors, not %d, after %g s: %s" name found expected within
                       (String.concat ", " (names ()))) in
  wait ()
