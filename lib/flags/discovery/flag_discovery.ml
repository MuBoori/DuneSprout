module D = Flag_engine.Description

let rollout encode = function
  | None -> []
  | Some (basis_points,value) ->
      ["rollout", `Assoc ["basis_points", `Int basis_points; "value", encode value]]

let entry (flag : D.t) : Yojson.Basic.t =
  let fields = match flag.contract with
    | Boolean {default;rollout=rule} ->
        ["kind", `String "boolean"; "default", `Bool default]
        @ rollout (fun value -> `Bool value) rule
    | Variant {labels;default;rollout=rule} ->
        ["kind", `String "variant"; "labels", `List (List.map (fun label -> `String label) labels);
         "default", `String default]
        @ rollout (fun label -> `String label) rule in
  `Assoc (["name", `String flag.name; "version", `Int flag.version;
           "slot", `Int flag.slot; "pin", `String flag.pin] @ fields)

let inspect ~baseline catalog =
  max 26 baseline, ["feature_flags", `List (List.map entry (Flag_engine.descriptions catalog))]
