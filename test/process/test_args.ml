(* Typed argument templates (outbound-02 Task 2; spec 2.2 and N10). *)
module A = Framework_process_internal.Args
module P = Framework_process_internal.Program
module E = Framework_process_internal.Error

let limits = P.{ max_stdin = 16; max_stdout = 1024; max_stderr = 1024; cpu_seconds = 1; file_bytes = 0; open_files = 8;
                 address_space = 64 * 1024 * 1024 }
let declare args = P.declare ~name:"tool" ~args ~argv0:"tool" ~effect_kind:P.Read_only ~limits
    ~timeouts:P.{ idle_ms = 50; total_ms = 50 } ~max_concurrent:1 ()
let program args = match declare args with Ok p -> p | Error _ -> Alcotest.fail "the declaration was refused"

(* The arguments after argv[0], or [None] for [Argument_refused]. *)
let admitted ?(base_name = "unused") invocation = match P.admit ~base_name invocation with
  | Ok { argv = "tool" :: arguments; stdin = "" } -> Some arguments
  | Ok _ -> Alcotest.fail "argv[0] or the input changed"
  | Error E.Argument_refused -> None
  | Error error -> Alcotest.fail (E.code error)

let argv = Alcotest.(option (list string))
let gives name expected invocation = Alcotest.check argv name (Some expected) (admitted invocation)
let refused name invocation = Alcotest.check argv name None (admitted invocation)
let accepted_template name args = Alcotest.(check bool) name true (Result.is_ok (declare args))
let refused_template name args =
  Alcotest.(check bool) name true (match declare args with Error P.Invalid_arguments -> true | _ -> false)

(* {2 Text classes} *)

let classes = ["Word", A.Word; "Line", A.Line; "Unrestricted_line", A.Unrestricted_line]
(* After the terminator, so that only the class decides on a leading dash. *)
let text ?(max_bytes = 100) text_class =
  let p = program A.(terminator @@ positional (text text_class ~max_bytes) empty) in
  fun value -> admitted (P.invoke p value) = Some ["--"; value]
let holds name expected got = Alcotest.(check bool) name expected got
let utf8 c = let b = Buffer.create 4 in Buffer.add_utf_8_uchar b (Uchar.of_int c); Buffer.contents b

let ascii () =
  let accepted text_class = List.init 128 Char.chr |> List.filter (fun c -> text text_class (Printf.sprintf "a%cb" c))
                            |> List.to_seq |> String.of_seq in
  let printable = String.init 95 (fun i -> Char.chr (i + 32)) in
  let without excluded = String.concat "" (List.filter_map (fun c ->
    if String.contains excluded c then None else Some (String.make 1 c)) (List.of_seq (String.to_seq printable))) in
  let check = Alcotest.(check string) in
  check "Word" "-.0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz" (accepted A.Word);
  check "Line" (without "/\\@=:~|") (accepted A.Line);
  check "Unrestricted_line" printable (accepted A.Unrestricted_line)

let characters ranges = List.concat_map (fun (a, b) -> List.init (b - a + 1) (fun i -> a + i)) ranges
let noncharacters = (0xFDD0, 0xFDEF) :: List.init 17 (fun plane -> plane * 0x10000 + 0xFFFE, plane * 0x10000 + 0xFFFF)
let refused_characters =
  characters ([0x80, 0x9F; 0x061C, 0x061C; 0x200B, 0x200B; 0x200E, 0x200F; 0x2028, 0x2029; 0x202A, 0x202E;
               0x2060, 0x2064; 0x2066, 0x2069; 0xFEFF, 0xFEFF; 0xE0000, 0xE007F] @ noncharacters)
  |> List.sort Int.compare
let look_alikes = [0x2024; 0x2025; 0x2026; 0x2044; 0x2215; 0x29F5; 0xFE19; 0xFE30; 0xFE52; 0xFE68; 0xFF0E; 0xFF0F;
                   0xFF3C]

let beyond_ascii () =
  let all = Seq.ints 0x80 |> Seq.take_while (fun c -> c <= 0x10FFFF) |> Seq.filter Uchar.is_valid in
  List.iter (fun (name, text_class, refused) ->
    let accepts = text text_class in
    Alcotest.(check (list int)) name refused
      (List.of_seq (Seq.filter (fun c -> not (accepts ("a" ^ utf8 c ^ "b"))) all)))
    ["Unrestricted_line", A.Unrestricted_line, refused_characters;
     "Line", A.Line, List.sort Int.compare (look_alikes @ refused_characters)];
  (* Joiners, which ordinary Persian, Indic and emoji text needs. *)
  List.iter (fun value -> holds "joiner" true (text A.Line value && text A.Unrestricted_line value))
    ["\u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645}"; "\u{1F468}\u{200D}\u{1F469}"];
  List.iter (fun c -> holds (Printf.sprintf "Word U+%04X" c) false (text A.Word ("a" ^ utf8 c ^ "b")))
    (0xE9 :: 0x0661 :: 0xFF21 :: 0x1F600 :: refused_characters)

let every_class expected values =
  List.iter (fun (name, text_class) -> List.iter (fun value ->
    holds (Printf.sprintf "%s %S" name value) expected (text text_class value)) values) classes

let invalid_utf8 () =
  every_class false (List.concat_map (fun bytes -> [bytes; "a" ^ bytes; "a" ^ bytes ^ "b"])
    ["\x80"; "\x85"; "\xBF"; "\xC3"; "\xC0\xAF"; "\xC1\x81"; "\xE0\x80\xAF"; "\xE2\x82"; "\xED\xA0\x80";
     "\xF0\x80\x80\xAF"; "\xF0\x9F\x98"; "\xF4\x90\x80\x80"; "\xFE"; "\xFF"])

let edges () =
  every_class false [""; "\000"; "a\000"; "\000a"; "a\n"; "\na"; "a\127"; "-"];
  every_class true ["a"; "a."; "a.b"; "-a"; "--"];
  List.iter (fun value ->
    holds ("Word " ^ value) false (text A.Word value); holds ("Line " ^ value) false (text A.Line value);
    holds ("Unrestricted_line " ^ value) true (text A.Unrestricted_line value))
    ["."; ".."; ".a"; "+"; "+a"];
  holds "a later +" true (text A.Line "a+")

let lengths () =
  List.iter (fun (name, text_class) ->
    let accepts = text ~max_bytes:5 text_class in
    holds (name ^ " exact") true (accepts "abcde");
    holds (name ^ " one over") false (accepts "abcdef")) classes;
  List.iter (fun text_class ->
    holds "bytes, not characters: exact" true (text ~max_bytes:4 text_class "\u{E9}\u{E9}");
    holds "bytes, not characters: one over" false (text ~max_bytes:3 text_class "\u{E9}\u{E9}"))
    [A.Line; A.Unrestricted_line];
  List.iter (fun (name, max_bytes, expected) ->
    holds name expected (Result.is_ok (declare A.(positional (text Word ~max_bytes) empty))))
    ["-1", -1, false; "0", 0, false; "1", 1, true; "64 KiB", 65_536, true; "one over 64 KiB", 65_537, false]

(* {2 Positions} *)

let free = A.text A.Unrestricted_line ~max_bytes:100
let hostile = ["--output=/etc/passwd"; "-o"; "--"; "-"]

let positions () =
  let positional = program A.(positional free empty) and ended = program A.(terminator @@ positional free empty)
  and option = program A.(option "--name" free empty) and pair = program A.(option_pair "-n" free empty) in
  gives "positional" ["a b"] (P.invoke positional "a b");
  gives "option" ["--name=a b"] (P.invoke option "a b");
  gives "pair" ["-n"; "a b"] (P.invoke pair "a b");
  List.iter (fun value ->
    refused ("positional " ^ value) (P.invoke positional value);
    refused ("pair " ^ value) (P.invoke pair value)) hostile;
  List.iter (fun value ->
    if value = "-" then (refused "option -" (P.invoke option value); refused "ended -" (P.invoke ended value))
    else (gives ("option " ^ value) ["--name=" ^ value] (P.invoke option value);
          gives ("ended " ^ value) ["--"; value] (P.invoke ended value))) hostile

let integers () =
  let p = program A.(option "--width" (int ~min:(-5) ~max:4096) empty) in
  List.iter (fun (given, shown) -> gives shown ["--width=" ^ shown] (P.invoke p given)) [-5, "-5"; 0, "0"; 4096, "4096"];
  List.iter (fun given -> refused (string_of_int given) (P.invoke p given)) [-6; 4097; min_int; max_int];
  let widest = program A.(option "--n" (int ~min:min_int ~max:max_int) empty) in
  gives "min_int" ["--n=" ^ string_of_int min_int] (P.invoke widest min_int);
  accepted_template "min = max" A.(positional (int ~min:3 ~max:3) empty);
  refused_template "min > max" A.(option "--n" (int ~min:4 ~max:3) empty);
  accepted_template "from 0" A.(positional (int ~min:0 ~max:3) empty);
  refused_template "negative positional" A.(positional (int ~min:(-1) ~max:3) empty);
  refused_template "negative pair" A.(option_pair "-n" (int ~min:(-1) ~max:3) empty);
  accepted_template "pair from 0" A.(option_pair "-n" (int ~min:0 ~max:3) empty);
  accepted_template "negative after the terminator" A.(terminator @@ positional (int ~min:(-1) ~max:3) empty)

type format = Png | Jpeg | Other of (int -> int)
let choices () =
  let p = program A.(option "--format" (choice [Png, "png"; Jpeg, "jpeg"]) empty) in
  gives "png" ["--format=png"] (P.invoke p Png);
  gives "jpeg" ["--format=jpeg"] (P.invoke p Jpeg);
  refused "a value outside the choice" (P.invoke p (Other succ));
  let one entries = A.(positional (choice entries) empty) in
  refused_template "no choice" (one []);
  refused_template "repeated value" (one [Png, "a"; Png, "b"]);
  refused_template "functional value" (one [Other succ, "a"]);
  refused_template "value not equal to itself" (one [nan, "a"]);
  List.iter (fun text -> refused_template (Printf.sprintf "text %S" text) (one [Png, "a"; Jpeg, text]))
    [""; "a\000"; "a\n"; "\xFF"; "\u{202E}a"; "\u{200B}"; "-"; "-a"];
  refused_template "pair" A.(option_pair "-f" (choice [Png, "-a"]) empty);
  accepted_template "option" A.(option "--f" (choice [Png, "-a"]) empty);
  accepted_template "after the terminator" A.(terminator @@ positional (choice [Png, "-a"]) empty);
  refused_template "lone - in an option" A.(option "--f" (choice [Png, "-"]) empty);
  refused_template "lone - after the terminator" A.(terminator @@ positional (choice [Png, "-"]) empty)

let functional_call () =
  let p = program A.(positional (choice [`Name "a", "a"]) empty) in
  gives "listed" ["a"] (P.invoke p (`Name "a"));
  let q = program A.(positional (choice [Png, "png"; Jpeg, "jpeg"]) empty) in
  refused "unlisted function" (P.invoke q (Other succ));
  (* A mutable key can hold a function only after the declaration. *)
  let key = ref None in
  let r = program A.(positional (choice [key, "a"]) empty) in
  gives "comparable" ["a"] (P.invoke r key);
  key := Some succ;
  refused "no longer comparable" (P.invoke r key)

let names () =
  let value = A.int ~min:0 ~max:1 in
  let short = ["-a"; "-Z"; "-0"] and long = ["--a"; "--0"; "--a-"; "--strip-all2"] in
  List.iter (fun name ->
    accepted_template ("flag " ^ name) A.(flag name empty);
    accepted_template ("pair " ^ name) A.(option_pair name value empty)) (short @ long);
  List.iter (fun name -> accepted_template ("option " ^ name) A.(option name value empty)) long;
  List.iter (fun name -> refused_template ("option " ^ name) A.(option name value empty)) short;
  List.iter (fun name ->
    refused_template (Printf.sprintf "flag %S" name) A.(flag name empty);
    refused_template (Printf.sprintf "option %S" name) A.(option name value empty);
    refused_template (Printf.sprintf "pair %S" name) A.(option_pair name value empty))
    [""; "a"; "-"; "--"; "---"; "---a"; "--A"; "--aB"; "-ab"; "-_"; "--a_b"; "--a=b"; "--a b"; "--a\000"; "-\xC3\xA9";
     "--\xC3\xA9"; "+a"]

let literals () =
  List.iter (fun text ->
    gives text [text] (P.invoke (program (A.literal text A.empty)))) ["--strip"; "-"; "a b"; "\u{E9}"; "a=/b"];
  List.iter (fun text -> refused_template (Printf.sprintf "%S" text) (A.literal text A.empty))
    [""; "--"; "a\000b"; "a\n"; "\xFF"; "\u{2066}"; "\u{FEFF}"; "\u{E0041}"]

let after_terminator () =
  let value = A.int ~min:0 ~max:1 in
  refused_template "flag" A.(terminator @@ flag "-a" empty);
  refused_template "option" A.(terminator @@ option "--a" value empty);
  refused_template "pair" A.(terminator @@ option_pair "-a" value empty);
  refused_template "later option" A.(terminator @@ positional value @@ literal "x" @@ flag "-a" empty);
  refused_template "terminator" A.(terminator @@ terminator empty);
  accepted_template "option before" A.(flag "-a" @@ terminator @@ positional value empty);
  gives "literal" ["--"; "-x"] (P.invoke (program A.(terminator @@ literal "-x" empty)))

(* {2 Whole argv} *)

let rec repeated n add args = if n = 0 then args else repeated (n - 1) add (add args)

let elements () =
  let many n = A.(repeated n (literal "x") empty) in
  gives "64 with argv[0]" (List.init 63 (fun _ -> "x")) (P.invoke (program (many 63)));
  refused_template "65 literals" (many 64);
  accepted_template "last flag" A.(flag "-a" (many 62));
  refused_template "a flag counts as present" A.(flag "-a" (many 63));
  accepted_template "last option" A.(option "--a" free (many 62));
  refused_template "an option is one" A.(option "--a" free (many 63));
  accepted_template "last pair" A.(option_pair "-a" free (many 61));
  refused_template "a pair is two" A.(option_pair "-a" free (many 62));
  accepted_template "last positional" A.(positional free (many 62));
  refused_template "a positional is one" A.(positional free (many 63));
  accepted_template "last terminator" A.(terminator (many 62));
  refused_template "a terminator is one" A.(terminator (many 63))

(* Constants that no call can bring under the cap. [declare] names argv[0]
   [tool], 4 bytes. *)
let impossible () =
  let x n = String.make n 'x' in
  let free = A.text A.Word ~max_bytes:1 in
  let row name size args = accepted_template (name ^ ", exact") (args size);
    refused_template (name ^ ", one over") (args (size + 1)) in
  row "literal" 65_532 (fun n -> A.literal (x n) A.empty);
  row "two literals" 32_532 (fun n -> A.literal (x 33_000) (A.literal (x n) A.empty));
  row "terminator" 65_530 (fun n -> A.terminator (A.literal (x n) A.empty));
  row "option" 65_526 (fun n -> A.option "--abc" free (A.literal (x n) A.empty));
  row "pair" 65_530 (fun n -> A.option_pair "-a" free (A.literal (x n) A.empty));
  row "after a positional" 65_532 (fun n -> A.positional free (A.literal (x n) A.empty));
  accepted_template "a flag may be absent" (A.flag "-a" (A.literal (x 65_532) A.empty))

let bytes () =
  let whole = A.text A.Word ~max_bytes:65_536 in
  let two = program A.(positional whole @@ positional whole empty) in
  let first = String.make 40_000 'a' in
  let rest n = String.make (65_536 - 40_000 - n) 'b' in
  gives "64 KiB with argv[0]" [first; rest 4] (P.invoke two first (rest 4));
  refused "one over" (P.invoke two first (rest 3));
  let default = match P.declare ~name:"tool" ~args:A.(positional whole empty) ~effect_kind:P.Read_only ~limits
      ~timeouts:P.{ idle_ms = 50; total_ms = 50 } ~max_concurrent:1 () with
    | Ok p -> p | Error _ -> Alcotest.fail "the declaration was refused" in
  let admits base_name n = Result.is_ok (P.admit ~base_name (P.invoke default (String.make n 'a'))) in
  holds "the default argv[0] counts: exact" true (admits "abc" 65_533);
  holds "the default argv[0] counts: one over" false (admits "abcd" 65_533)

(* {2 One value, one element} *)

type built = Built : ('f, P.invocation) A.t * ('f -> P.invocation) * string list option -> built

let pieces = [|"a"; "-"; "--"; " "; "\""; "'"; "$(id)"; "`id`"; ";"; "&&"; "*"; "?"; "="; "/"; "\\"; "|"; "\u{E9}";
               "\u{1F600}"; "~"; "."; "%n"; ","|]
let value random = String.concat "" (List.init (1 + Random.State.int random 5) (fun _ ->
  pieces.(Random.State.int random (Array.length pieces))))

(* Builds a template from its end, with the application of random values and the
   argv expected from the rules, computed without the engine. *)
let rec build random ~ended n =
  if n = 0 then Built (A.empty, Fun.id, Some []) else
  let expect elements rest = Option.map (List.append elements) rest in
  match Random.State.int random (if ended then 3 else 7) with
  | 0 | 3 ->
      let Built (t, k, e) = build random ~ended (n - 1) in
      let v = value random in
      let fits = v <> "-" && (ended || v.[0] <> '-') in
      Built (A.positional free t, (fun f -> k (f v)), if fits then expect [v] e else None)
  | 1 ->
      let Built (t, k, e) = build random ~ended (n - 1) in
      Built (A.literal "a b" t, k, expect ["a b"] e)
  | 2 ->
      let Built (t, k, e) = build random ~ended (n - 1) in
      let i = Random.State.int random 1000 in
      Built (A.(positional (int ~min:0 ~max:999) t), (fun f -> k (f i)), expect [string_of_int i] e)
  | 4 ->
      let Built (t, k, e) = build random ~ended (n - 1) in
      let present = Random.State.bool random in
      Built (A.flag "--strip" t, (fun f -> k (f present)), if present then expect ["--strip"] e else e)
  | 5 ->
      let Built (t, k, e) = build random ~ended (n - 1) in
      let v = value random in
      if Random.State.bool random then
        Built (A.option "--name" free t, (fun f -> k (f v)), if v = "-" then None else expect ["--name=" ^ v] e)
      else
        Built (A.option_pair "-n" free t, (fun f -> k (f v)), if v.[0] = '-' then None else expect ["-n"; v] e)
  | _ ->
      let Built (t, k, e) = build random ~ended:true (n - 1) in
      Built (A.terminator t, k, expect ["--"] e)

let property () =
  let random = Random.State.make [|20261225|] in
  let admitted_runs = ref 0 and refused_runs = ref 0 in
  for _ = 1 to 20_000 do
    let Built (args, apply, expected) = build random ~ended:false (Random.State.int random 8) in
    incr (if expected = None then refused_runs else admitted_runs);
    let got = admitted (apply (P.invoke (program args))) in
    if got <> expected then Alcotest.check argv "argv" expected got
  done;
  if min !admitted_runs !refused_runs < 1000 then
    Alcotest.failf "too few of one outcome: %d admitted, %d refused" !admitted_runs !refused_runs

let mixed () =
  let p = program A.(literal "convert" @@ flag "--strip" @@ option "--width" (int ~min:1 ~max:4096)
                     @@ option_pair "-f" (choice [Png, "png"; Jpeg, "jpeg"]) @@ terminator
                     @@ positional (text Line ~max_bytes:20) empty) in
  let call : bool -> int -> format -> string -> P.invocation = P.invoke p in
  gives "all" ["convert"; "--strip"; "--width=640"; "-f"; "png"; "--"; "-a b"] (call true 640 Png "-a b");
  gives "no flag" ["convert"; "--width=1"; "-f"; "jpeg"; "--"; "$(id)"] (call false 1 Jpeg "$(id)");
  (* One refused value refuses the call, whatever follows it. *)
  refused "first" (call true 0 Png "a"); refused "second" (call true 1 (Other succ) "a");
  refused "last" (call true 1 Png "a/b")

(* {2 What discovery gets} *)

(* No text of a literal or of a choice leaves the template, whoever asks. *)
let shapes () =
  let shape = A.(shape (literal "sentinel-literal" @@ flag "--strip"
    @@ option "--kind" (choice [1, "sentinel-one"; 2, "sentinel-two"])
    @@ option_pair "-f" (choice [`Png, "sentinel-png"]) @@ positional (choice [(), "sentinel-operand"]) empty)) in
  let bytes = Marshal.to_string shape [] in
  let holds part =
    let n = String.length part in
    List.exists (fun i -> String.sub bytes i n = part) (List.init (max 0 (String.length bytes - n + 1)) Fun.id) in
  Alcotest.(check bool) "the name of an option" true (holds "--strip");
  Alcotest.(check bool) "a text of a constant" false (holds "sentinel")

let () =
  let case name run = Alcotest.test_case name `Quick run in
  Alcotest.run "process arguments" [
    "text", [case "ASCII" ascii; case "beyond ASCII" beyond_ascii; case "invalid UTF-8" invalid_utf8;
             case "edges" edges; case "lengths" lengths];
    "values", [case "positions" positions; case "integers" integers; case "choices" choices;
               case "functional values" functional_call];
    "templates", [case "names" names; case "literals" literals; case "after the terminator" after_terminator;
                  case "mixed" mixed];
    "argv", [case "elements" elements; case "bytes" bytes; case "impossible" impossible; case "one value, one element" property];
    "discovery", [case "no text of a constant" shapes] ]
