(* What discovery prints of a program (outbound-02 Task 6; spec 5): every form
   of argument, the limits and the effect, and no text of a declared constant,
   which can name a path. *)
module P = Framework_process

let get = function Ok value -> value | Error _ -> Alcotest.fail "the declaration was refused"
let limits = P.Program.{ max_stdin = 1; max_stdout = 2; max_stderr = 3; cpu_seconds = 4; file_bytes = 5; open_files = 9;
                         address_space = 64 * 1024 * 1024 }
let timeouts = P.Program.{ idle_ms = 60; total_ms = 70 }

let everything = get (P.Program.declare ~name:"thumbnail" ~argv0:"thumb"
  ~args:P.Args.(literal "/sentinel/profile" @@ flag "--strip" @@ flag "-v"
                @@ option "--width" (int ~min:(-4) ~max:4096)
                @@ option_pair "-f" (choice [`Png, "/sentinel/png"; `Jpeg, "sentinel-jpeg"])
                @@ positional (text Word ~max_bytes:10)
                @@ terminator @@ positional (text Line ~max_bytes:11)
                @@ positional (text Unrestricted_line ~max_bytes:12) empty)
  ~environment:["TZ", "sentinel-UTC"; "HOME", "/sentinel/home"] ~accepted_exits:[0; 3]
  ~effect_kind:P.Program.Effectful ~limits ~timeouts ~max_concurrent:2 ())
let plain = get (P.Program.declare ~name:"scan" ~args:P.Args.empty ~effect_kind:P.Program.Read_only ~limits ~timeouts
                   ~max_concurrent:1 ())
let registry = get (P.Registry.make P.Program.[Program everything; Program plain])

let common = {|"limits":{"max_stdin":1,"max_stdout":2,"max_stderr":3,"cpu_seconds":4,"file_bytes":5,"open_files":9,"address_space":67108864},"timeouts_ms":{"idle":60,"total":70}|}

let printed () =
  let entries = P.Registry.manifest registry in
  Alcotest.(check (list string)) "names, ascending" ["scan"; "thumbnail"] (List.map fst entries);
  let check name expected =
    Alcotest.(check string) name expected (Yojson.Basic.to_string (List.assoc name entries)) in
  check "scan" ({|{"name":"scan","effect":"read_only","argv0":null,"arguments":[],"environment":[],"accepted_exits":[0],|}
                ^ common ^ {|,"max_concurrent":1}|});
  check "thumbnail"
    ({|{"name":"thumbnail","effect":"effectful","argv0":"thumb","arguments":[{"kind":"literal"},|}
     ^ {|{"kind":"flag","name":"--strip"},{"kind":"flag","name":"-v"},|}
     ^ {|{"kind":"option","name":"--width","value":{"type":"int","min":-4,"max":4096}},|}
     ^ {|{"kind":"option_pair","name":"-f","value":{"type":"choice","values":2}},|}
     ^ {|{"kind":"positional","value":{"type":"text","class":"word","max_bytes":10}},{"kind":"terminator"},|}
     ^ {|{"kind":"positional","value":{"type":"text","class":"line","max_bytes":11}},|}
     ^ {|{"kind":"positional","value":{"type":"text","class":"unrestricted_line","max_bytes":12}}],|}
     ^ {|"environment":["TZ","HOME"],"accepted_exits":[0,3],|} ^ common ^ {|,"max_concurrent":2}|})

let () = Alcotest.run "process-manifest" ["manifest", [Alcotest.test_case "every form" `Quick printed]]
