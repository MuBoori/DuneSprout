(* An application module of docs/test-clients.md: ordinary code that names only the facade. *)
module P = Framework_process

let make runner program image =
  match P.run runner P.Scope.ambient (P.invoke ~stdin:image program 640 true) with
  | Ok result -> Ok result.P.stdout
  | Error (P.Error.Timeout _ | P.Error.Overloaded) -> Error `Try_later
  | Error _ -> Error `Failed
