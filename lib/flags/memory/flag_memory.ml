open Flag_engine
module M = Map.Make(String)
module R = Map.Make(Int64)
type state = {assignments:string M.t; overrides:string M.t; receipts:receipt M.t; by_revision:id R.t; revision:int64}
let create catalog =
  let lock = Mutex.create () in
  let committed = ref {assignments=M.empty;overrides=M.empty;receipts=M.empty;by_revision=R.empty;revision=0L} in
  let run f = Mutex.protect lock (fun () ->
    let state = ref !committed in
    let data = function Assignment -> !state.assignments | Override -> !state.overrides in
    let update table fn =
      let values = fn (data table) in
      state := (match table with Assignment -> {!state with assignments=values} | Override -> {!state with overrides=values});
      Ok () in
    let tx = {revision= !state.revision;
      pin=(fun slot -> Ok (List.find_map (fun (Flag f) -> if Flag_engine.slot f=slot then Some (Flag_engine.pin f) else None) (declarations catalog)));
      get=(fun table key -> Ok (M.find_opt key (data table)));count=(fun table -> Ok (M.cardinal (data table)));
      put=(fun t ~fresh:_ key value -> update t (M.add key value)); remove=(fun t key -> update t (M.remove key));
      audit=(fun op -> Ok (M.find_opt (id_text op) !state.receipts));
      operation_at=(fun rev -> Ok (R.find_opt rev !state.by_revision));
      append=(fun r -> state := {!state with receipts=M.add (id_text r.operation) r !state.receipts;by_revision=R.add r.revision r.operation !state.by_revision;revision=r.revision}; Ok ());
      now=(fun () -> Ok (Int64.of_float (Unix.gettimeofday () *. 1000.)))} in
    let* value = f tx in committed := !state; Ok value) in
  let backend = {run} in reader catalog backend,operator catalog backend
