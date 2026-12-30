(* A bound in real time for each case. A timeout of Eio cannot be one: the process
   runner shields a run from cancellation, and a step that blocks the domain also
   stops Eio's timers. So a second process watches this one. It is told the name of
   each case and its end, and kills this process, with a message, when that end
   does not come. It ends with this process, whichever way that ends. *)
type t = {
  tell : Unix.file_descr;
  mutable open_before : int option;  (* descriptors before the first case *)
  mutable refused : string option;   (* the first case that did not begin *)
}

let watch seconds told parent =
  let buffer = Bytes.create 4096 in
  let rec wait name =
    let left = if name = "" then -1. else seconds in
    match Unix.select [told] [] [] left with
    | [], _, _ ->
        (* In one write. The parent is still there: its end of the pipe is open. *)
        let text = Printf.sprintf "%s: no end within %g s, killed\n" name seconds in
        ignore (Unix.write_substring Unix.stderr text 0 (String.length text));
        Unix.kill parent Sys.sigkill
    | _ -> next name
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait name
  and next name = match Unix.read told buffer 0 (Bytes.length buffer) with
    | 0 -> ()
    | n ->
        (* A line for each beginning and an empty one for each end. *)
        let lines = String.split_on_char '\n' (Bytes.sub_string buffer 0 n) in
        wait (List.nth lines (List.length lines - 2))
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> next name in
  wait ""

(* Before Eio and before any other domain, because it forks. *)
let start seconds =
  let told, tell = Unix.pipe ~cloexec:true () in
  let parent = Unix.getpid () in
  match Unix.fork () with
  | 0 -> Unix.close tell; (try watch seconds told parent with _ -> ()); Unix._exit 0
  | _ -> Unix.close told; { tell; open_before = None; refused = None }

let say t line = ignore (Unix.write_substring t.tell (line ^ "\n") 0 (String.length line + 1))

(* Each case has an Eio loop of its own. With eio_posix the end of a loop closes one end
   of its wake-up pipe at once, and the other only when no thread is just waking it. So
   that end can still be open when the next case counts its descriptors: a case begins
   when they are those of before the first loop. [settles]: seconds for that. After a
   case that did not begin none does, and none waits: it would tell the same again. *)
let run ?settles t name use =
  say t name;
  Fun.protect ~finally:(fun () -> say t "") @@ fun () ->
  (match t.refused, t.open_before with
   | Some first, _ -> failwith (Printf.sprintf "%s is not begun: descriptors were left before %s" name first)
   | None, None -> t.open_before <- Some (Descriptors.count ())
   | None, Some before ->
       t.refused <- Some name;
       Descriptors.settle ?within:settles ("before " ^ name) before;
       t.refused <- None);
  use ()
