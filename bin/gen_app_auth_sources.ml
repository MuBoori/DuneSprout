(* Embed reviewed text as OCaml string literals. The same build tool also
   packages the documents selected in a generated application's Dune rule. *)
let read_text path =
  In_channel.with_open_bin path (fun input ->
    let length = In_channel.length input in
    if length > 65_536L then invalid_arg (path ^ " exceeds the 64 KiB source limit");
    let text = really_input_string input (Int64.to_int length) in
    if In_channel.input_char input <> None || not (String.is_valid_utf_8 text) then
      invalid_arg (path ^ " must be stable UTF-8 text");
    text)

let () =
  print_endline "let reviewed = [";
  let rec files = function
    | [] -> ()
    | destination :: source :: rest ->
        let contents = read_text source in
        Printf.printf "  %S, %S;\n" destination contents;
        files rest
    | [_] -> invalid_arg "expected a destination and a source" in
  files (List.tl (Array.to_list Sys.argv));
  print_endline "]"
