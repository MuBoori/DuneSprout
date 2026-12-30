(* What both halves of the contract suite (calls.ml, runs.ml) share. *)
module J = Yojson.Basic
module U = Yojson.Basic.Util

(* What a step of a double stands for (spec section 5). *)
type state =
  | Real         (* the real engine with the real helper or guard gives the same *)
  | Stand_in     (* the real engine, with a script or a table in place of something outside it *)
  | Double_only  (* nothing to compare with *)

let state_label = function Real -> "real" | Stand_in -> "stand-in" | Double_only -> "double only"

(* One row of the table: the constructor or function of the interface, its state, and
   the counterpart or the reason why there is none. *)
type row = { step : string; state : state; counterpart : string }

let row_json { step; state; counterpart } =
  `Assoc ["step", `String step; "state", `String (state_label state); "counterpart", `String counterpart]

let say fields = print_endline (J.to_string (`Assoc fields))
let strings texts = `List (List.map (fun text -> `String text) texts)

let hex text = String.concat "" (List.map (fun c -> Printf.sprintf "%02x" (Char.code c)) (List.of_seq (String.to_seq text)))

(* A text as it is, or the size and digest of a large one or of one that is no plain ASCII. *)
let shown text =
  if String.length text <= 2000 && String.for_all (fun c -> c >= ' ' && c <= '~') text then `String text
  else if String.length text <= 2000 then `Assoc ["hex", `String (hex text)]
  else `Assoc ["bytes", `Int (String.length text); "sha256", `String (Framework_custody.sha256 text)]
let short text =
  if String.length text <= 40 then Printf.sprintf "%S" text else Printf.sprintf "%d bytes" (String.length text)

(* The specification that the test gives, and the word that lets the real side go on. *)
let configuration path = J.from_file path
let string name json = U.to_string (U.member name json)
let wait_for_go () = say ["ready", `Bool true]; ignore (input_line stdin : string)
