module By_name = Map.Make (String)

type 'role t = {
  name : Identifier.t;
  setting : string;
  configure : uri:string -> unit -> ('role Postgres.Config.t, Error.t) result;
}
type 'role catalog = 'role t By_name.t
type resolution_error = Missing | Invalid

let declare ~name ~setting configure =
  let initial = function 'A'..'Z' | '_' -> true | _ -> false in
  let valid c = initial c || (c >= '0' && c <= '9') in
  if setting = "" || not (initial setting.[0]) || not (String.for_all valid setting) then
    invalid_arg "invalid database setting name";
  {name = Identifier.make name; setting; configure}

let runtime ~name ~setting = declare ~name ~setting (fun ~uri () -> Postgres.Config.runtime ~uri ())
let migration ~name ~setting = declare ~name ~setting (fun ~uri () -> Postgres.Config.migration ~uri ())
let local_runtime ~name ~setting ~user = declare ~name ~setting (Postgres.Config.local_runtime ~user)
let name binding = Identifier.name binding.name

(* Keep fatal and cancellation causes together with their Eio switch failures. *)
let rec must_propagate = function
  | Eio.Cancel.Cancelled _ | Out_of_memory | Stack_overflow | Sys.Break -> true
  | Eio.Exn.Multiple causes -> List.exists (fun (cause, _) -> must_propagate cause) causes
  | _ -> false

let resolve ~read binding =
  match read binding.setting with
  | exception exn ->
      let backtrace = Printexc.get_raw_backtrace () in
      if must_propagate exn then Printexc.raise_with_backtrace exn backtrace
      else Error Invalid
  | None | Some "" -> Error Missing
  | Some uri -> Result.map_error (fun _ -> Invalid) (binding.configure ~uri ())

let catalog bindings =
  let rec add map = function
    | [] -> Ok map
    | binding :: rest ->
        let key = name binding in
        if By_name.mem key map then Error Error.Invalid_config
        else add (By_name.add key binding map) rest in
  add By_name.empty bindings

let find catalog name = By_name.find_opt name catalog
let names catalog = List.map fst (By_name.bindings catalog)
