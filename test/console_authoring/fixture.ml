module C = Framework_console

let get = function Ok value -> value | Error _ -> failwith "invalid fixture definition"

let term =
  let command = get (C.command_name "fixture:console") in
  let input_limit = get (C.input_limit 4) in
  let count =
    let parse value =
      match int_of_string_opt value with
      | Some n when n >= 1 && n <= 5 -> Ok n
      | _ -> Error (`Msg "COUNT must be between 1 and 5") in
    let converter = Cmdliner.Arg.conv (parse, Format.pp_print_int) in
    Cmdliner.Arg.(required & opt (some converter) None & info ["count"] ~docv:"COUNT") in
  let with_input = Cmdliner.Arg.(value & flag & info ["read"]) in
  let fail = Cmdliner.Arg.(value & flag & info ["fail"]) in
  let json = Cmdliner.Arg.(value & flag & info ["json"]) in
  let throwing = Cmdliner.Arg.(value & opt (some (enum ["handler", `Handler; "release", `Release])) None & info ["throw"]) in
  let arguments = Cmdliner.Term.(const (fun n read fail json throwing -> n,read,fail,json,throwing) $
    count $ with_input $ fail $ json $ throwing) in
  let release_throws = ref false in
  let resource name = C.scope
    ~acquire:(fun context -> let () = C.diagnostic context ("acquire " ^ name ^ "\n") in Ok name)
    ~release:(fun context _ ->
      C.diagnostic context ("release " ^ name ^ "\n");
      if name = "inner" && !release_throws then (
        release_throws := false;
        failwith "PRIVATE-RELEASE-EXCEPTION")) in
  let hooks = C.both (resource "outer") (resource "inner") in
  let read max =
    let bytes = Bytes.create max in
    let length = Stdlib.input stdin bytes 0 max in
    Ok (Bytes.sub_string bytes 0 length) in
  let stream channel message = output_string channel message; flush channel; Ok () in
  let terminal = C.streams ~read ~stdout:(stream stdout) ~stderr:(stream stderr) () in
  C.term ~command ~terminal ~hooks
    ~mode:(fun (_,_,_,json,_) -> if json then C.Json else C.Text)
    ~input:(fun (_,input,_,_,_) -> if input then C.Read_at_most input_limit else C.No_input)
    arguments (fun context (count,_,should_fail,_,throwing) _resources ->
      C.diagnostic context "handle\n";
      if throwing = Some `Handler then failwith "PRIVATE-HANDLER-EXCEPTION";
      release_throws := throwing = Some `Release;
      if should_fail then Error (get (C.failure ~status:6 ~code:"fixture_refused" ~message:"Fixture refused"))
      else
        let length = Option.fold ~none:0 ~some:String.length (C.input context) in
        Ok (C.success ~text:(Printf.sprintf "%d/%d" count length)
          (`Assoc ["count",`Int count; "input_bytes",`Int length])))
