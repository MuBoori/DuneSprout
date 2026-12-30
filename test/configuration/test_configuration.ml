module C = Framework_core.Configuration

let get = function Ok result -> result | Error _ -> failwith "configuration unexpectedly rejected"
let source values key = List.assoc_opt key values
let int_value value = match int_of_string_opt value with
  | Some i when i >= 0 && i <= 65535 -> Ok i
  | _ -> Error ()
let text value = if value = "" then Error () else Ok value

let port = C.default ~name:"PORT" ~decode:int_value "8080"
let credential = C.required ~name:"CREDENTIAL" ~decode:text
let extra = C.optional ~name:"EXTRA" ~decode:text
let settings = C.pair port (C.pair credential extra)

let () =
  assert (C.environment ~read:(source []) () = Ok C.Production);
  assert (C.environment ~read:(source ["FRAMEWORK_ENV","development"]) () = Ok C.Development);
  assert (C.environment ~read:(source ["FRAMEWORK_ENV","test"]) () = Ok C.Test);
  assert (C.environment ~read:(source ["FRAMEWORK_ENV","leak-me"]) () =
    Error (C.Invalid "FRAMEWORK_ENV"));
  assert (C.environment ~override:C.Test ~read:(fun _ -> failwith "source must not be read") () = Ok C.Test);
  let from_source = source ["FRAMEWORK_ENV","development";"PORT","9090";"CREDENTIAL","source-secret"] in
  let installed = get (C.load ~read:from_source settings) in
  assert (C.snapshot_environment installed = C.Development);
  assert (C.values installed = (9090,("source-secret",None)));
  let overridden = get (C.load ~environment:C.Test
    ~overrides:["PORT","8081";"CREDENTIAL","command-secret";"EXTRA","extra"]
    ~read:(fun _ -> assert false) settings) in
  assert (C.snapshot_environment overridden = C.Test);
  assert (C.values overridden = (8081,("command-secret",Some "extra")));
  let fallback = get (C.load ~read:(source ["CREDENTIAL","source-secret"]) settings) in
  assert (C.values fallback = (8080,("source-secret",None)));
  assert (C.load ~read:(source []) settings = Error (C.Missing "CREDENTIAL"));
  let bad_default = C.default ~name:"PORT" ~decode:int_value "not-a-port" in
  assert (C.load ~read:(source []) bad_default = Error (C.Invalid "PORT"));
  assert (C.load ~read:from_source ~overrides:["PORT","sensitive-invalid"] settings =
    Error (C.Invalid "PORT"));
  assert (C.load ~read:from_source ~overrides:["PORT","1";"PORT","2"] settings = Error C.Invalid_overrides);
  assert (C.load ~read:from_source ~overrides:["UNKNOWN_SECRET_KEY","ignored"] settings = Error C.Invalid_overrides);
  assert (C.load ~read:from_source ~overrides:["FRAMEWORK_ENV","test"] settings = Error C.Invalid_overrides);
  let throwing = C.required ~name:"PASSWORD" ~decode:(fun value -> failwith value) in
  assert (C.load ~read:(source ["PASSWORD","do-not-disclose"]) throwing = Error (C.Invalid "PASSWORD"));
  assert (C.load ~environment:C.Test ~read:(fun _ -> failwith "raw-input") credential =
    Error (C.Invalid "CREDENTIAL"));
  assert (C.load ~environment:C.Test ~read:(source ["CREDENTIAL",String.make 16385 'x']) credential =
    Error (C.Invalid "CREDENTIAL"));
  assert (C.load ~environment:C.Test ~read:(source ["CREDENTIAL","private\000input"]) credential =
    Error (C.Invalid "CREDENTIAL"));
  assert (C.message (C.Invalid "CREDENTIAL") = "Invalid configuration setting CREDENTIAL.");
  (match C.pair port port with exception Invalid_argument _ -> () | _ -> assert false);
  let reads = ref [] in
  ignore (get (C.load ~read:(fun key -> reads := key :: !reads; from_source key) settings));
  assert (List.sort String.compare !reads = ["CREDENTIAL";"EXTRA";"FRAMEWORK_ENV";"PORT"]);
  let live = get (C.store ~read:from_source settings) in
  let original = C.current live in
  assert (C.reload ~read:(source ["PORT","bad";"CREDENTIAL","other"]) live = Error (C.Invalid "PORT"));
  assert (C.current live == original);
  let source2 = source ["FRAMEWORK_ENV","production";"PORT","9000";"CREDENTIAL","rotation"] in
  let updated = get (C.reload ~read:source2 live) in
  assert (C.snapshot_environment updated = C.Development);
  assert (C.values updated = (9000,("rotation",None)));
  assert (C.values original = (9090,("source-secret",None)));
  let triggered = ref false in
  let slow_source name =
    if not !triggered then begin
      triggered := true;
      ignore (get (C.reload ~read:(source ["PORT","9001";"CREDENTIAL","newest"]) live))
    end;
    source2 name in
  assert (C.reload ~read:slow_source live = Error C.Concurrent_reload);
  assert (C.values (C.current live) = (9001,("newest",None)))
