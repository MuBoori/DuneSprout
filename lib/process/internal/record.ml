type finish = Exited of int | Signaled of int
type ending = Ended | Stopped | Deadline
type t = Not_executed | Ran of { finish : finish; children : bool; ending : ending }

let limit = 64

(* Canonical decimal, as the guard writes it. *)
let number ~min ~max text =
  match int_of_string_opt text with
  | Some n when n >= min && n <= max && string_of_int n = text -> Some n
  | Some _ | None -> None

let parse containment text =
  let clean = match containment with Installation.Tree -> "tree_clean\n" | Installation.Group -> "group_clean\n" in
  let ran finish others ending =
    let children = match others with "alone" -> Some false | "children" -> Some true | _ -> None in
    let ending = match ending with
      | "ended" -> Some Ended | "stopped" -> Some Stopped | "deadline" -> Some Deadline | _ -> None in
    match finish, children, ending with
    | Some finish, Some children, Some ending -> Some (Ran { finish; children; ending })
    | _ -> None in
  if String.length text > limit then None
  else match String.split_on_char ' ' text with
    | ["v1"; "exited"; status; others; ending; word] when word = clean ->
        ran (Option.map (fun n -> Exited n) (number ~min:0 ~max:255 status)) others ending
    | ["v1"; "signaled"; signal; others; ending; word] when word = clean ->
        ran (Option.map (fun n -> Signaled n) (number ~min:1 ~max:127 signal)) others ending
    (* A program that never ran left no children. *)
    | ["v1"; "exec_failed"; "alone"; ("ended" | "stopped" | "deadline"); word] when word = clean -> Some Not_executed
    | _ -> None
