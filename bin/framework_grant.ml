(* The offline operator grant executable: grant:key-init and grant:issue over
   the restricted Framework_grant_issuer. It opens no database connection and
   no listener. Output is the grant-output-v1 envelope with --json, and never
   carries the seed, the signature, argument values or paths, except that
   grant:issue --pretend prints the canonical unsigned text for review. *)
open Cmdliner
module I = Framework_grant_issuer

let version = "0.1.0~dev"

let envelope operation = function
  | Ok data -> `Assoc ["schema_version", `Int 1; "operation", `String operation; "ok", `Bool true;
                       "data", data], 0
  | Error (f : I.failure) ->
      `Assoc ["schema_version", `Int 1; "operation", `String operation; "ok", `Bool false;
              "error", `Assoc ["code", `String f.code; "message", `String f.message]], f.status

let emit ~json operation result =
  let value, status = envelope operation result in
  if json then print_endline (Yojson.Basic.to_string value)
  else (match result with
    | Ok data -> Printf.printf "%s\n%s\n%!" operation (Yojson.Basic.pretty_to_string data)
    | Error (f : I.failure) -> Printf.eprintf "%s: %s\n%!" operation f.message);
  status

let json = Arg.(value & flag & info ["json"] ~doc:"Print the grant-output-v1 JSON envelope.")

let key_init =
  let run json = emit ~json "grant:key-init" (I.key_init ()) in
  Cmd.v (Cmd.info "grant:key-init"
           ~doc:"Exclusively create the private operator grant signing seed at FRAMEWORK_OPERATOR_KEY_FILE \
                 and print its key ID and public key.")
    Term.(const run $ json)

let issue =
  let text name docv doc = Arg.(required & opt (some string) None & info [name] ~docv ~doc) in
  let request application version operation grant_class installation lifetime_s uses unattended arguments =
    {I.application; version; operation; grant_class; installation; lifetime_s; uses; unattended; arguments} in
  let request = Term.(const request
    $ text "application" "NAME" "The compiled application name."
    $ text "app-version" "VERSION" "The compiled application version."
    $ text "operation" "COMMAND" "The compiled command name the grant authorizes."
    $ text "class" "CLASS" "The grant class: read, write, migration or external."
    $ text "installation" "ID" "The audit store installation identity (32 lowercase hex digits), or - for the \
                                 audit:install bootstrap grant."
    $ text "lifetime-s" "SECONDS" "Seconds from now until the grant expires, within the class bound."
    $ text "uses" "N" "How many identical invocations the grant admits, within the class bound."
    $ Arg.(value & flag & info ["unattended"]
             ~doc:"Use the bounds of an operation the registry declares unattended (at most 1440 uses \
                   within 24 hours).")
    $ Arg.(value & pos_all string [] & info [] ~docv:"ARG"
             ~doc:"The invocation's exact arguments after the command name, excluding --grant and its \
                   value. Put them after --.")) in
  let output = Arg.(value & opt (some string) None & info ["output"] ~docv:"FILE"
    ~doc:"The new grant file: a canonical absolute path in an owned directory that group and others \
          cannot write, created exclusively with mode 0600. Required unless $(b,--pretend) is given.") in
  let pretend = Arg.(value & flag & info ["pretend"]
    ~doc:"Print the canonical unsigned text for review. Reads no seed and writes nothing.") in
  let run request output pretend json =
    if pretend then
      match I.preview request with
      | Ok text when not json -> print_endline text; 0
      | Ok text -> emit ~json "grant:issue" (Ok (`Assoc ["status", `String "preview"; "text", `String text]))
      | Error _ as e -> emit ~json "grant:issue" e
    else emit ~json "grant:issue" (I.issue ~output request) in
  Cmd.v (Cmd.info "grant:issue"
           ~doc:"Sign one operator grant with the operator seed and write it exclusively to a new file.")
    Term.(const run $ request $ output $ pretend $ json)

let main () =
  (* Cmdliner's own handler would print the exception; the boundary below
     prints only a fixed line. *)
  Cmd.eval' ~catch:false (Cmd.group (Cmd.info "framework-grant" ~version
                          ~doc:"Offline operator grant key creation and issuance.") [key_init; issue])

(* The fatal boundary: an escaped exception prints only a fixed line. *)
let () =
  exit (try main () with _ ->
    close_out_noerr stdout;
    (try prerr_endline "internal_error: Command failed unexpectedly" with Sys_error _ -> ());
    125)
