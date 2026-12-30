let text_class = function
  | Args.Word -> "word" | Args.Line -> "line" | Args.Unrestricted_line -> "unrestricted_line"

let value : Args.value_shape -> Yojson.Basic.t = function
  | Integer { min; max } -> `Assoc ["type", `String "int"; "min", `Int min; "max", `Int max]
  | One_of values -> `Assoc ["type", `String "choice"; "values", `Int values]
  | Text_of { text_class = cls; max_bytes } ->
      `Assoc ["type", `String "text"; "class", `String (text_class cls); "max_bytes", `Int max_bytes]

let argument : Args.element -> Yojson.Basic.t =
  let kind label fields = `Assoc (("kind", `String label) :: fields) in
  function
  | Constant -> kind "literal" []
  | Switch name -> kind "flag" ["name", `String name]
  | Assigned (name, shape) -> kind "option" ["name", `String name; "value", value shape]
  | Pair (name, shape) -> kind "option_pair" ["name", `String name; "value", value shape]
  | Operand shape -> kind "positional" ["value", value shape]
  | End_of_options -> kind "terminator" []

let entry (Program.Program program) =
  let d = Program.declaration program in
  let l = d.limits and tm = d.timeouts in
  d.name, `Assoc [
    "name", `String d.name;
    "effect", `String (match d.effect_kind with Program.Read_only -> "read_only" | Program.Effectful -> "effectful");
    "argv0", (match d.argv0 with Some name -> `String name | None -> `Null);
    "arguments", `List (List.map argument (Program.shape program));
    "environment", `List (List.map (fun (name, _) -> `String name) d.environment);
    "accepted_exits", `List (List.map (fun status -> `Int status) d.accepted_exits);
    "limits", `Assoc ["max_stdin", `Int l.max_stdin; "max_stdout", `Int l.max_stdout; "max_stderr", `Int l.max_stderr;
                      "cpu_seconds", `Int l.cpu_seconds; "file_bytes", `Int l.file_bytes;
                      "open_files", `Int l.open_files; "address_space", `Int l.address_space];
    "timeouts_ms", `Assoc ["idle", `Int tm.idle_ms; "total", `Int tm.total_ms];
    "max_concurrent", `Int d.max_concurrent ]

let registry r = List.map entry (Registry.programs r)
