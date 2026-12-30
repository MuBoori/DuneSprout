(* A harmless program for process:check. It opens no file, reads only standard
   input and writes only standard output:

     framework-demo-program echo             copies its input, at most 64 KiB
     framework-demo-program count --times=N  writes the numbers 1 to N, N at most 99 *)
let usage () = prerr_endline "usage: framework-demo-program echo | count --times=N"; exit 64

let echo () =
  set_binary_mode_in stdin true;
  set_binary_mode_out stdout true;
  let buffer = Bytes.create 4096 in
  let rec copy left = match input stdin buffer 0 (min left 4096) with
    | 0 -> ()
    | count -> output stdout buffer 0 count; copy (left - count) in
  copy 65_536

let () = match Sys.argv with
  | [| _; "echo" |] -> echo ()
  | [| _; "count"; option |] ->
      (match Scanf.sscanf_opt option "--times=%2u%!" Fun.id with
       | Some times -> for i = 1 to times do Printf.printf "%d\n" i done
       | None -> usage ())
  | _ -> usage ()
