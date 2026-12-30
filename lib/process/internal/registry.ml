(* An object for the reason given in [Program]. *)
type t = < programs : Program.packed list; max_concurrent : int >
type error = Empty | Too_many | Duplicate_name | Invalid_concurrency | Output_too_large

let declaration (Program.Program program) = Program.declaration program
let name program = (declaration program).name
let max_output = 256 * 1024 * 1024

(* The largest total of declared outputs over [slots] concurrent runs. *)
let peak_output slots programs =
  let runs program =
    let d = declaration program in
    List.init d.max_concurrent (fun _ -> d.limits.max_stdout + d.limits.max_stderr) in
  List.concat_map runs programs |> List.sort (Fun.flip Int.compare) |> List.to_seq |> Seq.take slots
  |> Seq.fold_left ( + ) 0

let make ?(max_concurrent = 16) programs =
  let programs = List.sort (fun a b -> String.compare (name a) (name b)) programs in
  let rec distinct = function
    | a :: (b :: _ as rest) -> name a <> name b && distinct rest
    | [] | [_] -> true in
  if List.is_empty programs then Error Empty
  else if List.compare_length_with programs 64 > 0 then Error Too_many
  else if not (distinct programs) then Error Duplicate_name
  else if max_concurrent < 1 || max_concurrent > 64 then Error Invalid_concurrency
  else if peak_output max_concurrent programs > max_output then Error Output_too_large
  else Ok (object method programs = programs method max_concurrent = max_concurrent end)

let programs t = t#programs
let max_concurrent t = t#max_concurrent
let registered t declared = List.exists (fun program -> declaration program == declared) t#programs
