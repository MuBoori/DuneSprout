(* The reader of test_reading.py, with the real engine, and the foreign process that changes the name beside it. *)
module S = Framework_storage
module B = Framework_storage_bootstrap

let get = function Ok value -> value | Error _ -> failwith "storage fixture setup"
let key = get (S.Key.of_string "object")

let said = function
  | Ok contents -> "ok " ^ String.escaped contents
  | Error S.Forbidden -> "forbidden"
  | Error S.Not_found -> "not-found"
  | Error S.Unavailable -> "unavailable"
  | Error S.Too_large -> "too-large"
  | Error _ -> "another error"

let descriptors () =
  List.length (List.filter (fun number ->
    match Unix.fstat (Obj.magic (number : int) : Unix.file_descr) with
    | _ -> true
    | exception Unix.Unix_error (Unix.EBADF,_,_) -> false) (List.init 256 Fun.id))

let read_once store limit =
  print_endline (get (B.with_root ~path:store ~max_bytes:limit (fun store ->
    let before = descriptors () in
    let result = S.read store key in
    assert (descriptors () = before);
    said result)))

(* Each version is one number, written over and over, in a size of its own. *)
let size version = 65_536 - 8 * (version mod 100)
let contents version =
  let bytes = Bytes.create (size version) in
  for word = 0 to size version / 8 - 1 do Bytes.set_int64_le bytes (word * 8) (Int64.of_int version) done;
  bytes

(* The version, if this is the whole of one. *)
let whole read =
  if String.length read < 8 then None else
  let version = Int64.to_int (String.get_int64_le read 0) in
  if version > 0 && String.equal read (Bytes.unsafe_to_string (contents version)) then Some version else None

(* Shared by the two processes: the number of changes, how many the reader has
   allowed, and the first gap: 1 when the first action was
   done and nothing was published after it, 2 when the reader has looked. *)
let shared path =
  let fd = Unix.openfile path [Unix.O_RDWR; Unix.O_CLOEXEC] 0 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
    Bigarray.array1_of_genarray (Unix.map_file fd Bigarray.int Bigarray.c_layout true [|3|]))

let change directory kind state changes =
  let there = Filename.concat directory in
  let publish version =
    let fd = Unix.openfile (there "spare") [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL] 0o600 in
    let bytes = contents version in
    assert (Unix.write fd bytes 0 (Bytes.length bytes) = Bytes.length bytes);
    Unix.close fd;
    Unix.rename (there "spare") (there "object") in
  publish 1;
  for index = 1 to changes do
    (* Wait only with a whole version in place. The reader needs a published
       name to make progress, even in the move and remove cases. *)
    while index > 1 && state.{1} < index do Unix.sleepf 0.001 done;
    (match kind with
     | "replace" -> ()
     | "move" -> Unix.rename (there "object") (there "moved")
     | "remove" -> Unix.unlink (there "object")
     | _ -> invalid_arg "kind of change");
    if state.{2} = 0 then (
      state.{2} <- 1;
      while state.{2} = 1 do Unix.sleepf 0.001 done);
    publish (index + 1);
    state.{0} <- index
  done

(* Ends when it has made [reads] reads that found the name, and has read what was there after [changes] changes. A version
   that had been replaced before the read began is stale. *)
let read_beside store state reads changes =
  let good = ref 0 and mixed = ref 0 and stale = ref 0 and absent = ref 0 in
  let forbidden = ref 0 and unavailable = ref 0 and other = ref 0 in
  let beside = ref 0 and last = ref 0 in
  while state.{2} = 0 do Unix.sleepf 0.001 done;
  get (B.with_offload ~path:store ~max_bytes:65_536 ~max_inflight:1 (fun provider ->
    B.with_caller provider (fun caller ->
      print_string (match S.read caller key with
        | Ok read when whole read = Some 1 -> "gap 1 "
        | Error S.Not_found -> "gap 0 "
        | _ -> failwith "neither the first version nor an absent name in the first gap");
      state.{2} <- 2;
      let completed () = !good + !mixed + !stale + !forbidden + !unavailable + !other in
      (* The final rename can be seen before the writer records its count. *)
      while completed () < reads || state.{0} < changes
            || (!last <= changes && !stale = 0) do
        (* Keep a burst of writes ahead of the reader without allowing a fast
           writer to rewrite the file indefinitely while the reader is offloaded. *)
        state.{1} <- min changes (32 + completed () * changes / reads);
        let before = state.{0} in
        let result = S.read caller key in
        if state.{0} <> before then incr beside;
        match result with
        | Ok read ->
            (match whole read with
             | Some version when version <= before || version < !last -> incr stale
             | Some version -> last := version; incr good
             | _ -> incr mixed)
        | Error S.Not_found -> incr absent
        | Error S.Forbidden -> incr forbidden
        | Error S.Unavailable -> incr unavailable
        | Error _ -> incr other
      done)));
  Printf.printf "good %d mixed %d stale %d absent %d forbidden %d unavailable %d other %d beside %d changes %d last %d\n"
    !good !mixed !stale !absent !forbidden !unavailable !other !beside state.{0} !last

let () =
  ignore (Unix.alarm 240);
  match Array.to_list Sys.argv with
  | [_; "once"; store; limit] -> read_once store (int_of_string limit)
  | [_; "change"; directory; kind; state; changes] -> change directory kind (shared state) (int_of_string changes)
  | [_; "beside"; store; state; reads; changes] ->
      let state = shared state in
      Eio_main.run (fun _ -> read_beside store state (int_of_string reads) (int_of_string changes))
  | _ -> invalid_arg "unknown reading fixture operation"
