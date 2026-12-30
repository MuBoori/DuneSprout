(* Uninstalled isolated process. Count only the real outer DB classification. *)
let count = ref 0
let run manager operation =
  let result = Framework_db.Postgres.Unit_of_work.run manager operation in
  (match result with Error Framework_db.Error.Commit_unknown -> incr count | _ -> ());
  result
