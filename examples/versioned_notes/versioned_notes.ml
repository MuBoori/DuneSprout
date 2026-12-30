open Framework_db
module V = Versioned_model
module P = Postgres
module L = Note_layout
type brand = L.note
type input = Body of string
type note = (brand,string) V.snapshot
type t = {tracked:(brand,string) P.Versioned.binding;related:(L.folder,brand,string) P.Model_changes.binding}
let ( let* ) = Result.bind
let input body =
  if String.length body>=1 && String.length body<=120 && String.is_valid_utf_8 body && not (String.contains body '\000')
  then Ok (Body body) else Error Error.Invalid_data
let manifest = Framework_migrate.Migration.manifest [M20261205010000_create_versioned_notes.migration]
let metadata_grants ~login = [Schema.Model_v1.read_grant ~login L.history;Schema.Row_lock.grant ~login L.folder_lock]
let of_pool ?(hooks=V.no_hooks) pool =
  let* tracked = P.Versioned.bind ~pool ~hooks L.declaration in
  let* related = P.Model_changes.bind ~pool L.constrained in Ok {tracked;related}
let find ?work repo id = P.Versioned.find ?work repo.tracked (Relation.key L.note id)
let create ?work repo (Body body) =
  let* event = P.Versioned.mutate ?work repo.tracked (V.Create body) in
  match event with V.Created row -> Ok row | _ -> Error Error.Invalid_data
let replace ?work repo old (Body value) =
  let* event = P.Versioned.mutate ?work repo.tracked (V.Replace (old,value)) in
  match event with V.Replaced (_,row) -> Ok row | _ -> Error Error.Invalid_data
let delete ?work repo old =
  let* event = P.Versioned.mutate ?work repo.tracked (V.Delete old) in
  match event with V.Deleted _ -> Ok () | _ -> Error Error.Invalid_data
let replace_folder_notes repo ~folder ~keys ~expected:(Body expected) ~replacement:(Body replacement) =
  P.Model_changes.apply repo.related ~source:(Relation.key L.folder folder) ~targets:keys
    ~expected ~replacement
