type command_name = string
type input_limit = int
type input_policy = No_input | Read_at_most of input_limit
type mode = Text | Json
type interaction = Noninteractive | Interactive
type prompt_io_error = [ `Unavailable | `End_of_input | `Input_failed | `Limit | `Output_failed ]
type prompt_driver = emit:(unit -> bool) -> limit:int -> (string, prompt_io_error) result
type prompt_state = Prompt_disabled | Prompt_missing | Prompt_ready of prompt_driver | Prompt_closed

let lowercase = function 'a' .. 'z' -> true | _ -> false
let name_chars name =
  let length = String.length name in
  let rec segment index =
    index < length && lowercase name.[index] && rest (index + 1)
  and rest index =
    index = length || match name.[index] with
    | 'a' .. 'z' | '0' .. '9' | '_' -> rest (index + 1)
    | '-' | ':' -> segment (index + 1)
    | _ -> false in
  length <= 64 && segment 0

let command_name name = if name_chars name then Ok name else Error `Invalid_name

let input_limit bytes =
  if bytes >= 1 && bytes <= 65_536 then Ok bytes else Error `Invalid_limit

type terminal = {
  prompt_driver : prompt_driver option;
  read : (int -> (string, unit) result) option;
  stdout : string -> (unit, unit) result;
  stderr : string -> (unit, unit) result;
}

let streams ?read ~stdout ~stderr () = {read;stdout;stderr;prompt_driver=None}

module Prompt_adapter = struct
  let attach ~ask terminal = {terminal with prompt_driver=Some ask}
end

let rec must_propagate extra = function
  | Out_of_memory | Stack_overflow | Sys.Break -> true
  | Fun.Finally_raised cause -> must_propagate extra cause
  | exn -> extra exn

let redact propagate fallback fn =
  match fn () with
  | value -> value
  | exception exn when not (propagate exn) -> fallback

type context = {
  propagate : exn -> bool;
  owner : Domain.id;
  mutable body : string option;
  mutable prompt_state : prompt_state;
  mutable prompt_attempts : int;
  mutable progress_events : int;
  mutable stderr : (string -> (unit, unit) result) option;
  mutable remaining : int;
  mutable stream_failed : bool;
}

let input context = if context.owner = Domain.self () then context.body else None

let diagnostic context bytes =
  if context.owner = Domain.self () then
  match context.stderr with
  | None -> ()
  | Some write when not context.stream_failed ->
      let length = String.length bytes in
      if length > context.remaining then context.stream_failed <- true
      else begin
        context.remaining <- context.remaining - length;
        if Result.is_error (redact context.propagate (Error ()) (fun () -> write bytes)) then
          context.stream_failed <- true
      end
  | Some _ -> ()

let context_open context =
  context.owner = Domain.self () && Option.is_some context.stderr

module Prompt = struct
  type label = string
  type 'a choices = (label * 'a) list

  type error =
    | Disabled | Unavailable | End_of_input | Invalid_answer
    | Input_failed | Limit | Output_failed | Closed

  let label value =
    if String.length value >= 1 && String.length value <= 120 &&
       String.for_all (function ' ' .. '~' -> true | _ -> false) value &&
       String.trim value <> ""
    then Ok value else Error `Invalid_label

  let choices entries =
    if entries = [] || List.compare_length_with entries 16 > 0 then Error `Invalid_choices
    else
      let labels = List.map fst entries in
      if List.length (List.sort_uniq String.compare labels) <> List.length labels then Error `Invalid_choices
      else Ok entries

  let ask context ~message parse =
    if not (context_open context) then Error Closed else
    match context.prompt_state with
    | Prompt_disabled -> Error Disabled
    | Prompt_missing -> Error Unavailable
    | Prompt_closed -> Error Closed
    | Prompt_ready _ when context.prompt_attempts >= 4 -> Error Limit
    | Prompt_ready driver ->
        context.prompt_state <- Prompt_closed;
        context.prompt_attempts <- context.prompt_attempts + 1;
        let emitted = ref false in
        let emit () =
          if !emitted then false
          else begin
            emitted := true;
            diagnostic context message;
            not context.stream_failed
          end in
        let limit = 64 in
        match redact context.propagate (Error `Input_failed) (fun () -> driver ~emit ~limit) with
        | Ok _ when not !emitted -> Error Input_failed
        | Ok _ when context.stream_failed -> Error Output_failed
        | Ok line when String.length line <= limit ->
            (match parse line with
             | None -> Error Invalid_answer
             | Some value -> context.prompt_state <- Prompt_ready driver; Ok value)
        | Ok _ | Error `Limit -> Error Limit
        | Error `Unavailable -> Error Unavailable
        | Error `End_of_input -> Error End_of_input
        | Error `Input_failed -> Error Input_failed
        | Error `Output_failed -> Error Output_failed

  let confirm context label =
    ask context ~message:(label ^ " [yes/no]\n") (fun response ->
      match String.lowercase_ascii response with
      | "y" | "yes" -> Some true
      | "n" | "no" -> Some false
      | _ -> None)

  let select context label choices =
    let lines = List.mapi (fun index (label,_) -> Printf.sprintf "%d. %s\n" (index + 1) label) choices in
    let message = String.concat "" (label :: "\n" :: lines @ ["Selection number:\n"]) in
    ask context ~message (fun response ->
      match int_of_string_opt response with
      | Some index when index >= 1 && string_of_int index = response ->
          Option.map snd (List.nth_opt choices (index - 1))
      | _ -> None)
end

module Progress = struct
  type t = {context:context;label:Prompt.label;total:int;mutable last:int}
  type error = Invalid_progress | Limit | Output_failed | Closed

  let start context label ~total =
    if not (context_open context) then Error Closed
    else if total < 1 || total > 1_000_000 then Error Invalid_progress
    else Ok {context;label;total;last=(-1)}

  let update progress completed =
    let context = progress.context in
    if not (context_open context) then Error Closed
    else if completed <= progress.last || completed > progress.total then Error Invalid_progress
    else if context.progress_events >= 64 then Error Limit
    else begin
      progress.last <- completed;
      context.progress_events <- context.progress_events + 1;
      diagnostic context (Printf.sprintf "%s [%d/%d]\n" progress.label completed progress.total);
      if context.stream_failed then Error Output_failed else Ok ()
    end
end

type failure = { status : int; code : string; message : string }

let failure ~status ~code ~message =
  if status >= 1 && status <= 123 && String.length message >= 1 &&
     String.length message <= 512 && String.is_valid_utf_8 message &&
     String.length code >= 1 && String.length code <= 64 && lowercase code.[0] &&
     String.for_all (function 'a' .. 'z' | '_' -> true | _ -> false) code
  then Ok {status;code;message}
  else Error `Invalid_failure

let interrupted = function
  | `Interrupt -> {status=130;code="interrupted";message="Command interrupted"}
  | `Terminate -> {status=143;code="interrupted";message="Command interrupted"}

type success = { text : string; data : Yojson.Basic.t }
let success ~text data = {text;data}

type 'a scope = { run : 'r. context -> ('a -> ('r, failure) result) -> ('r, failure) result }
let no_scope = {run=(fun _ use -> use ())}
let scope ~acquire ~release =
  {run=(fun context use ->
    match acquire context with
    | Error _ as error -> error
    | Ok resource ->
        let close () = release context resource in
        match use resource with
        | result -> close (); result
        | exception exn ->
            let backtrace = Printexc.get_raw_backtrace () in
            (match close () with
             | () -> ()
             | exception cleanup when context.propagate exn && not (context.propagate cleanup) -> ());
            Printexc.raise_with_backtrace exn backtrace)}
let both first second =
  {run=(fun context use ->
    first.run context (fun a -> second.run context (fun b -> use (a,b))))}

let admit propagate terminal = function
  | No_input -> Ok None
  | Read_at_most limit ->
      match terminal.read with
      | None -> Error {status=2;code="input_unavailable";message="Input is unavailable"}
      | Some read ->
          let invalid = Error {status=5;code="input_failed";message="Input could not be read"} in
          let full = Error {status=2;code="input_too_large";message="Input exceeds its byte limit"} in
          let buffer = Buffer.create (min 4096 limit) in
          let rec loop remaining =
            let requested = min 4096 (remaining + 1) in
            match redact propagate (Error ()) (fun () -> read requested) with
            | Error () -> invalid
            | Ok "" -> Ok (Some (Buffer.contents buffer))
            | Ok chunk ->
                let bytes = String.length chunk in
                if bytes > requested then invalid
                else if bytes > remaining then full
                else (Buffer.add_string buffer chunk; loop (remaining - bytes)) in
          loop limit

let output_limit = 65_536
let diagnostic_limit = 16_384

(* A lower bound on encoded size caps the input tree walked by Yojson and
   bounds the allocation for escaped output. The exact encoded byte limit
   is enforced before the sink sees any bytes. *)
module Json_keys = Set.Make (String)

let bounded_json value =
  let left = ref output_limit in
  let spend cost = if cost > !left then false else (left := !left - cost; true) in
  let string value = spend (String.length value) && spend 2 && String.is_valid_utf_8 value in
  let rec value_at depth value =
    depth <= 32 && spend 1 &&
    match value with
    | `Null | `Bool _ | `Int _ -> true
    | `Float x -> Float.is_finite x
    | `String value -> spend (String.length value) && spend 1 && String.is_valid_utf_8 value
    | `List values -> List.for_all (value_at (depth + 1)) values
    | `Assoc fields ->
        let seen = ref Json_keys.empty in
        List.for_all (fun (key,value) ->
          string key && not (Json_keys.mem key !seen) &&
          (seen := Json_keys.add key !seen; value_at (depth + 1) value)) fields in
  value_at 0 value

let envelope command result =
  let fields = match result with
    | Ok {data;_} -> ["ok",`Bool true; "data",data]
    | Error {code;message;_} ->
        ["ok",`Bool false; "error",`Assoc ["code",`String code; "message",`String message]] in
  `Assoc (["schema_version",`Int 1; "operation",`String command] @ fields)

let render command mode result =
  match mode, result with
  | Text, Ok {text;_} -> Some text
  | Text, Error {message;_} -> Some message
  | Json, _ ->
      let value = envelope command result in
      if bounded_json value then Some (Yojson.Basic.to_string ~std:true value) else None

let command_failed = {status=5;code="command_failed";message="Command failed"}

let invoke ~propagate ~command ~(terminal : terminal) ~hooks ~mode ~interaction ~input_policy args handle =
  let context = {propagate;owner=Domain.self ();body=None;stderr=Some terminal.stderr;
                 prompt_state=Prompt_disabled;prompt_attempts=0;progress_events=0;
                 remaining=diagnostic_limit;stream_failed=false} in
  Fun.protect ~finally:(fun () ->
    context.body <- None;
    context.prompt_state <- Prompt_closed;
    context.stderr <- None) (fun () ->
    let mode, result =
      match redact propagate None (fun () -> Some (mode args)) with
      | None -> Text, Error command_failed
      | Some mode ->
          let result = redact propagate (Error command_failed) (fun () ->
            let input = input_policy args in
            let run () =
              match admit propagate terminal input with
              | Error _ as error -> error
              | Ok body -> context.body <- body; hooks.run context (fun resource -> handle context args resource) in
            match Option.map (fun interaction -> interaction args) interaction, input with
            | None, _ | Some Noninteractive, No_input -> run ()
            | Some _, Read_at_most _ ->
                Error {status=2;code="input_conflict";message="Select only one input policy"}
            | Some Interactive, No_input ->
                context.prompt_state <- (match terminal.prompt_driver with
                  | None -> Prompt_missing
                  | Some driver -> Prompt_ready driver);
                run ()) in
          mode, result in
    if context.stream_failed then 5 else
    match render command mode result with
    | None -> 5
    | Some output when String.length output >= output_limit -> 5
    | Some output ->
        let output = output ^ "\n" in
        (match mode, result with
         | Text, Error _ -> diagnostic context output
         | _ ->
             if Result.is_error (redact propagate (Error ()) (fun () -> terminal.stdout output)) then
               context.stream_failed <- true);
        if context.stream_failed then 5 else match result with Ok _ -> 0 | Error failure -> failure.status)

let deferred_term ?(propagate=fun _ -> false) ?interaction
    ~command ~terminal ~hooks ~mode ~input args handle =
  let propagate = must_propagate propagate in
  let run args () = invoke ~propagate ~command ~terminal ~hooks ~mode ~interaction ~input_policy:input args handle in
  Cmdliner.Term.(const run $ args)

let term ?propagate ?interaction ~command ~terminal ~hooks ~mode ~input args handle =
  let body = deferred_term ?propagate ?interaction ~command ~terminal ~hooks ~mode ~input args handle in
  Cmdliner.Term.(const (fun run -> run ()) $ body)
