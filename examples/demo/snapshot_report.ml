module Snapshot = Framework_migrate.Snapshot

let identity snapshot =
  ["checksum", `String (Snapshot.checksum snapshot);
   "through", `String (Snapshot.through snapshot);
   "migrations", `Int (List.length (Snapshot.prefix snapshot));
   "actions", `Int (List.length (Snapshot.actions snapshot))]

let catalog manifest snapshots =
  let describe snapshot =
    `Assoc (("name", `String (Snapshot.name snapshot)) :: identity snapshot @
            ["matches_manifest", `Bool (Snapshot.matches snapshot manifest)]) in
  `List (List.map describe (Snapshot.registered snapshots))

let bootstrap ~pretend snapshot =
  let sql = if pretend then
      ["sql", `List (List.map (fun action -> `String (Framework_db.Schema.sql action))
                        (Snapshot.actions snapshot))]
    else [] in
  `Assoc (("snapshot", `String (Snapshot.name snapshot)) :: identity snapshot @ sql)
