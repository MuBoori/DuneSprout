(* The declaration that the examples of program runs share. *)
module P = Framework_process
let thumbnail = Result.get_ok
  (P.Program.declare ~name:"thumbnail"
    ~args:P.Args.(option "--width" (int ~min:1 ~max:4096) @@ flag "--strip" @@ empty)
    ~effect_kind:P.Program.Read_only
    ~limits:{ max_stdin = 65536; max_stdout = 65536; max_stderr = 1024; cpu_seconds = 5; file_bytes = 0;
              open_files = 32; address_space = 1024 * 1024 * 1024 }
    ~timeouts:{ idle_ms = 5000; total_ms = 20_000 } ~max_concurrent:2 ())
let registry = Result.get_ok (P.Registry.make [P.Program.Program thumbnail])
