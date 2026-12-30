(* The application's own test program: it answers with its arguments and its input. *)
let () =
  let arguments = List.tl (Array.to_list Sys.argv) in
  print_string (String.concat " " (arguments @ [In_channel.input_all stdin]))
