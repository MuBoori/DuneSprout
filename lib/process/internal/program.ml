type effect_kind = Read_only | Effectful
type limits = { max_stdin : int; max_stdout : int; max_stderr : int; cpu_seconds : int; file_bytes : int;
                open_files : int; address_space : int }
type timeouts = { idle_ms : int; total_ms : int }
type declaration_error = Invalid_name | Invalid_arguments | Invalid_environment | Invalid_exits
  | Invalid_limits | Invalid_timeouts | Invalid_concurrency

type declaration = {
  name : string; argv0 : string option; environment : (string * string) list; accepted_exits : int list;
  effect_kind : effect_kind; limits : limits; timeouts : timeouts; max_concurrent : int }

(* These are objects because polymorphic comparison and hashing see only the
   identity of an object, never the input, the values or the constants. *)
type invocation = < invoked : declaration; arguments : string list option; input : string >
type 'f t = < declaration : declaration; args : ('f, invocation) Args.t >
type packed = Program : 'f t -> packed

let kib = 1024
let mib = 1024 * kib
let gib = 1024 * mib
let between low high v = v >= low && v <= high
let distinct l = List.length (List.sort_uniq compare l) = List.length l

let valid_name name =
  let n = String.length name in
  between 1 63 n && (match name.[0] with 'a' .. 'z' -> true | _ -> false) && name.[n - 1] <> '-'
  && String.for_all (function 'a' .. 'z' | '0' .. '9' | '-' -> true | _ -> false) name

let variable name =
  name <> "" && (match name.[0] with '0' .. '9' -> false | _ -> true)
  && String.for_all (function 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' -> true | _ -> false) name
  && not (String.starts_with ~prefix:"LD_" name || String.starts_with ~prefix:"DYLD_" name)

let valid_environment entries =
  let bytes = List.fold_left (fun sum (name, value) -> sum + String.length name + 1 + String.length value) 0 entries in
  List.length entries <= 32 && bytes <= 16 * kib && distinct (List.map fst entries)
  && List.for_all (fun (name, value) -> variable name && Args.plain value) entries

(* A multi-call program chooses its behaviour from argv[0]. *)
let valid_argv0 name =
  name <> "" && name <> "." && name <> ".." && name.[0] <> '-'
  && String.for_all (fun c -> c > ' ' && c <= '~' && c <> '/') name && not (Refused_names.refused name)

let declare ~name ~args ?argv0 ?(environment = []) ?(accepted_exits = [0]) ~effect_kind ~limits ~timeouts
    ~max_concurrent () =
  let ( let* ) = Result.bind in
  let check condition error = if condition then Ok () else Error error in
  let* () = check (valid_name name) Invalid_name in
  let* () = check (Args.valid ~argv0 args && Option.fold ~none:true ~some:valid_argv0 argv0)
                  Invalid_arguments in
  let* () = check (valid_environment environment) Invalid_environment in
  let* () = check (accepted_exits <> [] && List.for_all (between 0 255) accepted_exits && distinct accepted_exits)
                  Invalid_exits in
  let* () = check (between 0 (16 * mib) limits.max_stdin && between 0 (16 * mib) limits.max_stdout
                   && between 0 (64 * kib) limits.max_stderr && between 1 300 limits.cpu_seconds
                   && between 0 gib limits.file_bytes && between 8 256 limits.open_files
                   && between (64 * mib) (8 * gib) limits.address_space && limits.address_space mod mib = 0) Invalid_limits in
  let* () = check (between 50 600_000 timeouts.idle_ms && between 50 600_000 timeouts.total_ms) Invalid_timeouts in
  let* () = check (between 1 16 max_concurrent) Invalid_concurrency in
  let declaration = { name; argv0; environment; accepted_exits; effect_kind; limits; timeouts; max_concurrent } in
  Ok (object method declaration = declaration method args = args end)

let declaration t = t#declaration
let shape t = Args.shape t#args
(* The input is hidden before the program is known, so that no unfinished call
   holds it openly (see [Args.apply]). *)
let invoke ?(stdin = "") =
  let input = Args.hide stdin in
  fun t -> Args.apply t#args (fun values ->
    object method invoked = t#declaration method arguments = values method input = input#value end)
let invoked invocation = invocation#invoked

type admitted = { argv : string list; stdin : string }

let admit ~base_name (invocation : invocation) =
  let declared = invocation#invoked and input = invocation#input in
  let argv = Option.map (List.cons (Option.value declared.argv0 ~default:base_name)) invocation#arguments in
  let bytes = List.fold_left (fun sum element -> sum + String.length element) 0 in
  match argv with
  | Some argv when bytes argv <= Args.argv_bytes ->
      if String.length input <= declared.limits.max_stdin then Ok { argv; stdin = input }
      else Error Error.Input_too_large
  | Some _ | None -> Error Error.Argument_refused

module Recorded = struct
  type t = < arguments : string list; input : string >
  let arguments (t : t) = t#arguments
  let input (t : t) = t#input
end

let recorded { argv; stdin } : Recorded.t =
  let arguments = match argv with [] -> [] | _ :: arguments -> arguments in
  object method arguments = arguments method input = stdin end
