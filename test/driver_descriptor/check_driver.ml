(* The driver has reviewed database and Unix privileges. It does not need
   representation casts: postgresql-ocaml supplies a typed socket descriptor. *)
let () =
  let module Policy = Framework_policy.Policy in
  match Policy.check_cmt ~build_root:Sys.argv.(1) Sys.argv.(2) with
  | Error message -> failwith message
  | Ok violations ->
      List.iter (fun (v : Policy.violation) ->
        match List.rev (String.split_on_char '.' v.symbol) with
        | "magic" :: ("Obj" | "Stdlib__Obj") :: _ ->
            failwith (Printf.sprintf "%s:%d uses Obj.magic" v.filename v.line)
        | _ -> ()) violations
