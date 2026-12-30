(* A build-time tool. Escape each reviewed document as an OCaml string literal. *)
let () =
  print_endline "let documents = [";
  Sys.argv |> Array.to_list |> List.tl |> List.sort String.compare |> List.iter (fun path ->
    let id = Filename.chop_suffix (Filename.basename path) ".schema.json" in
    let source = In_channel.with_open_bin path In_channel.input_all in
    Printf.printf "  (%S, %S);\n" id source);
  print_endline "]"
