open Framework_db
module E = Flag_engine
module P = Postgres
module W = P.Work
module Q = Query
module S = Sql_type
module D = Schema
let ( let* ) = Result.bind
let db result = Result.map_error (function Error.Commit_unknown -> E.Commit_unknown | Invalid_data -> Corrupt | _ -> Unavailable) result
let number = S.int64
let n = S.scalar number
let pair a b = S.pair (S.scalar a) (S.scalar b)
let fields a b = Q.pair (Q.field a) (Q.field b)
let left s = Q.left (Q.param s)
let right a b = Q.right (S.scalar a) (Q.param b)
let where c s = Q.equal c (Q.param s)
let bounded label = S.text ~max_bytes:label ()
module Gate = struct
  let t = Q.table "fw_flags_gate"
  let c key = Q.column t key number
  let key = c "slot" and rev = c "revision" and guard = c "guard"
  let lock = Q.lock_key (Q.Key.unique key) (fields rev guard)
  let bump = Q.update t ~params:(pair number number) [Q.set rev (right number number)]
      ~where:(Q.equal key (left number))
end
module Pin = struct
  let t = Q.table "fw_flags_pin"
  let c key = Q.column t key number
  let identity = c "logical_id"
  let slot = c "slot" and a = c "a" and b = c "b" and c1 = c "c" and d = c "d" and e = c "e"
  let read = Q.find t ~params:n (Q.pair (fields a b) (Q.pair (fields c1 d) (Q.field e))) ~where:(where slot number)
  let decode ((a,b),((c,d),e)) =
    if List.for_all (fun v -> v>=0L && v<=0xfffffffffffffffL) [a;b;c;d] && e>=0L && e<=65535L
    then Ok (Printf.sprintf "%015Lx%015Lx%015Lx%015Lx%04Lx" a b c d e)
    else Error E.Corrupt
end
let provision f =
  let pin = E.pin f in
  let part offset length = Int64.of_string ("0x" ^ String.sub pin offset length) in
  D.seed_int64_row Pin.t [Pin.slot,Int64.of_int (E.slot f);Pin.identity,E.logical_key f;Pin.a,part 0 15;Pin.b,part 15 15;
                          Pin.c1,part 30 15;Pin.d,part 45 15;Pin.e,part 60 4]
let addr = bounded 112 and code = bounded 32
module Values (T : sig val name : string end) = struct
  let t = Q.table T.name
  let key = Q.column t "address" addr and label = Q.column t "label" code
  let schema = D.create_table t [D.key_column (Q.Key.unique key);D.column "label" code]
  let read = Q.find t ~params:(S.scalar addr) (Q.field label) ~where:(where key addr)
  let count = Q.count t ~params:S.unit ~where:Q.all
  let put = Q.insert t ~params:(pair addr code) [Q.set key (left addr);Q.set label (right addr code)]
      ~returning:(Q.field key)
  let update = Q.update t ~params:(pair addr code) [Q.set label (right addr code)] ~where:(Q.equal key (left addr))
  let delete = Q.delete t ~params:(S.scalar addr) ~where:(where key addr)
end
module A = Values(struct let name = "fw_flag_assignments" end)
module O = Values(struct let name = "fw_flag_overrides" end)
module Audit = struct
  let t = Q.table "fw_flag_audit"
  let key = Q.column t "operation" code and actor = Q.column t "actor" code
  let action_type = bounded 36 and prior = S.option code
  let target = Q.column t "target" addr and action = Q.column t "action" action_type
  let assignment = Q.column t "prior_assignment" prior and override = Q.column t "prior_override" prior
  let rev = Q.column t "revision" number and at = Q.column t "at_ms" Db_time.scalar
  let head = S.pair (pair code code) (pair addr action_type)
  let tail = S.pair (pair prior prior) (pair number Db_time.scalar)
  let identity p = Q.left (Q.left p) and command p = Q.left (Q.right (pair code code) p)
  let before p = Q.right head (Q.left p) and stamp p = Q.right head (Q.right (pair prior prior) p)
  let insert = Q.insert t ~params:(S.pair head tail)
    [Q.set key (identity (left code)); Q.set actor (identity (right code code));
     Q.set target (command (left addr)); Q.set action (command (right addr action_type));
     Q.set assignment (before (left prior)); Q.set override (before (right prior prior));
     Q.set rev (stamp (left number)); Q.set at (stamp (right number Db_time.scalar))] ~returning:(Q.field rev)
  let by_revision = Q.find t ~params:n (Q.field key) ~where:(where rev number)
  let read = Q.find t ~params:(S.scalar code)
    (Q.pair (Q.pair (Q.field actor) (fields target action))
       (Q.pair (fields assignment override) (fields rev at))) ~where:(where key code)
end
let schema catalog =
  let open D.Check in
  [D.create_table Gate.t [D.key_column (Q.Key.unique Gate.key);D.column "revision" number; D.column "guard" number];
   add (make ~name:"fw_flags_single_gate" (and_ (value Gate.key Eq 1L)
     (and_ (value Gate.guard Eq 0L) (value Gate.rev Ge 0L))));
   D.seed_int64_row Gate.t [Gate.key,1L;Gate.rev,0L;Gate.guard,0L];
   D.create_table Pin.t (D.key_column (Q.Key.unique Pin.slot)::D.column ~unique:true "logical_id" number::List.map (fun s -> D.column s number) ["a";"b";"c";"d";"e"]);
   add (make ~name:"fw_flags_pin_slot" (and_ (value Pin.slot Ge 1L) (value Pin.slot Le 64L)));
   A.schema; O.schema;
   D.create_table Audit.t [D.key_column (Q.Key.unique Audit.key);D.column "actor" code;D.column "target" addr;
       D.column "action" Audit.action_type;D.column "prior_assignment" Audit.prior;D.column "prior_override" Audit.prior;
       D.column ~unique:true "revision" number;D.time_column Audit.at]]
  @ List.map (fun (E.Flag f) -> provision f) (E.declarations catalog)
let exactly expected found = if found=expected then Ok () else Error E.Corrupt
let transaction access revision =
  let choose table a o = match table with E.Assignment -> a | Override -> o in
  let get table key = db (W.find_opt access (choose table A.read O.read) key) in
  let audit operation =
    let* row = db (W.find_opt access Audit.read (E.id_text operation)) in
    match row with None -> Ok None
    | Some ((actor,(target,action)),((previous_assignment,previous_override),(seq,at))) ->
      let* actor = Result.map_error (fun _ -> E.Corrupt) (E.id actor) in
      if seq<1L || seq>revision then Error E.Corrupt else
      Ok (Some {E.operation;actor;target;action;revision=seq;previous_assignment;previous_override;
                at_ms=Db_time.to_epoch_ms at}) in
  let append (r:E.receipt) =
    let* at = db (Db_time.of_epoch_ms r.at_ms) in
    let* inserted = db (W.find access Audit.insert
        (((E.id_text r.operation,E.id_text r.actor),(r.target,r.action)),
         ((r.previous_assignment,r.previous_override),(r.revision,at)))) in
    let* () = exactly r.revision inserted in
    let* changed = db (W.exec access Gate.bump (1L,r.revision)) in exactly 1 changed in
  {E.revision;get;audit;append;
   operation_at=(fun rev ->
     let* key = db (W.find_opt access Audit.by_revision rev) in
     match key with None -> Ok None | Some key ->
       Result.map_error (fun _ -> E.Corrupt) (Result.map Option.some (E.id key)));
   pin=(fun slot ->
     let* row = db (W.find_opt access Pin.read (Int64.of_int slot)) in
     match row with None -> Ok None | Some bits -> Result.map Option.some (Pin.decode bits));
   count=(fun table -> let* count = db (W.find access (choose table A.count O.count) ()) in
     if count < 0L || count > Int64.of_int E.max_rows then Error E.Corrupt else Ok (Int64.to_int count));
   put=(fun table ~fresh key label ->
     if fresh then let* inserted = db (W.find access (choose table A.put O.put) (key,label)) in exactly key inserted
     else let* changed = db (W.exec access (choose table A.update O.update) (key,label)) in exactly 1 changed);
   remove=(fun table key -> let* n = db (W.exec access (choose table A.delete O.delete) key) in
     if n=0 || n=1 then Ok () else Error E.Corrupt);
   now=(fun () -> Result.map Db_time.to_epoch_ms (db (W.wall_now access)))}
let backend pool login =
  let run callback =
    let cause = ref None in
    let result = P.Unit_of_work.run (P.unit_of_work pool) (fun work -> W.with_access ~pool work (fun access ->
      let* allowed = W.login_is access login in
      if not allowed then Error Error.Unsafe_role else
      let* gate = W.lock access Gate.lock 1L in
      match gate with
      | Some (revision,0L) when revision>=0L ->
          (match callback (transaction access revision) with Ok _ as ok -> ok
           | Error e -> cause:=Some e; Error Error.Rollback_only)
      | _ -> Error Error.Invalid_data)) in
    match result,!cause with
    | Error Error.Commit_unknown,_ -> Error E.Commit_unknown
    | Error _,Some e -> Error e
    | value,_ -> db value in
  {E.run}
let reader ~pool catalog = E.reader catalog (backend pool "framework_flag_reader")
let operator ~pool catalog = E.operator catalog (backend pool "framework_flag_operator")
