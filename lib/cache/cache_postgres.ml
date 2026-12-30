open Cache_engine
module Db = Framework_db
module P = Db.Postgres
module Q = Db.Query
module S = Db.Sql_type
module D = Db.Schema
module Time = Db.Db_time
module W = P.Work

let big = S.scalar S.int64
let time = S.scalar Time.scalar
let field2 a b = Q.pair (Q.field a) (Q.field b)
let db result = Result.map_error (function
  | Db.Error.Commit_unknown -> Commit_unknown
  | Invalid_config | Unsafe_role | Unsupported_version -> Configuration
  | Invalid_data -> Corrupt
  | Busy | Timeout | Closed | Concurrent_use | Nested_transaction | Rollback_only | Conflict | Not_found | Database ->
      Unavailable) result
let epoch ms = Result.map_error (fun _ -> Overflow) (Time.of_epoch_ms ms)
let zero_time = Result.get_ok (Time.of_epoch_ms 0L)

module Gate = struct
  let table = Q.table "fw_cache_gate"
  let col name = Q.column table name S.int64
  let key = col "gate"
  let max_entries = col "max_entries"
  let max_bytes = col "max_bytes"
  let entries = col "entries"
  let bytes = col "bytes"
  let owner = col "owner_serial"
  let floor = Q.column table "floor_ms" Time.scalar
  let incarnation = Q.column table "incarnation" (S.text ~max_bytes:36 ())
  let fields = Q.pair (Q.field incarnation)
    (Q.pair (field2 max_entries max_bytes) (Q.pair (field2 entries bytes) (field2 owner floor)))
  let read = Q.lock_key (Q.Key.unique key) fields
  let sync =
    let totals = S.pair big big and clock = S.pair big time in
    let values = S.pair totals clock in
    Q.update table ~params:(S.pair big values)
      [Q.set entries (Q.right big (Q.left (Q.left (Q.param S.int64))));
       Q.set bytes (Q.right big (Q.left (Q.right big (Q.param S.int64))));
       Q.set owner (Q.right big (Q.right totals (Q.left (Q.param S.int64))));
       Q.set floor (Q.right big (Q.right totals (Q.right big (Q.param Time.scalar))))]
      ~where:(Q.equal key (Q.left (Q.param S.int64)))
end

let entry_table = Q.table "fw_cache_entries"
let tags_type = S.text ~max_bytes:max_tags_wire ()
let tags_column = Q.column entry_table "tags" tags_type

module Entries (Layout : sig val payload_name : string end) = struct
  let table = entry_table
  let address_type = S.text ~max_bytes:max_address ()
  let payload_type = S.text ~max_bytes:max_value ()
  let address = Q.column table "address" address_type
  let payload = Q.column table Layout.payload_name payload_type
  let expires = Q.column table "expires_ms" Time.scalar
  let key = Q.Key.unique address
  let key_codec = S.scalar address_type
  let values = S.pair (S.scalar payload_type) time
  let by_address = Q.equal address (Q.param address_type)
  let fields = field2 payload expires
  let tagged_fields = Q.pair fields (Q.field tags_column)
  let find = Q.find table ~params:key_codec fields ~where:by_address
  let find_tagged = Q.find table ~params:key_codec tagged_fields ~where:by_address
  let drop = Q.delete table ~params:key_codec ~where:by_address
  let delete_batch = Q.delete_batch key
  let save_params = S.pair key_codec values
  let changes =
    [Q.set payload (Q.right key_codec (Q.left (Q.param payload_type)));
     Q.set expires (Q.right key_codec (Q.right (S.scalar payload_type) (Q.param Time.scalar)))]
  let insert = Q.insert table ~params:save_params (Q.set address (Q.left (Q.param address_type)) :: changes)
    ~returning:(Q.pair (Q.field address) (field2 payload expires))
  let update = Q.update table ~params:save_params changes
    ~where:(Q.equal address (Q.left (Q.param address_type)))
  let expiration fields = Q.select table ~params:time (Q.pair (Q.field address) fields)
    ~where:(Q.compare_value expires Le (Q.param Time.scalar))
    ~order_by:[Q.asc expires;Q.asc address] ~limit:32
  let expired = expiration fields
  let expired_tagged = expiration tagged_fields
  let page fields where params = Q.select table ~params (Q.pair (Q.field address) fields)
    ~where ~order_by:[Q.asc address] ~limit:32
  let first fields = page fields Q.all S.unit
  let following fields = page fields (Q.compare_value address Gt (Q.param address_type)) key_codec
  let first_tagged = first tagged_fields
  let following_tagged = following tagged_fields
  let first = first fields
  let following = following fields
  let set_tags =
    Q.update table ~params:(S.pair key_codec (S.scalar tags_type))
      [Q.set tags_column (Q.right key_codec (Q.param tags_type))]
      ~where:(Q.equal address (Q.left (Q.param address_type)))
end

module Entry = Entries (struct let payload_name = "payload" end)
module Tagged_entry = Entries (struct let payload_name = "tagged_payload" end)
module type Entry_layout = module type of Entry

let enable_tags = [
  D.rename_column Entry.payload ~to_:Tagged_entry.payload;
  D.add_column entry_table (D.Default.column tags_column "");
]

let install limits =
  let number name = D.column name S.int64 in
  let check name expression = D.Check.add (D.Check.make ~name expression) in
  let nonnegative field = D.Check.value field Ge 0L in
  let within field upper = D.Check.and_ (D.Check.value field Ge 1L) (D.Check.value field Le upper) in
  [
    D.create_table Gate.table [D.key_column (Q.Key.unique Gate.key); number "max_entries";
      number "max_bytes"; number "entries"; number "bytes"; number "owner_serial";
      D.Default.column Gate.floor zero_time;D.Default.incarnation Gate.incarnation];
    check "fw_cache_single_gate" (D.Check.value Gate.key Eq 1L);
    check "fw_cache_max_entries" (within Gate.max_entries (Int64.of_int max_entries));
    check "fw_cache_max_bytes" (within Gate.max_bytes (Int64.of_int max_bytes));
    check "fw_cache_entries_budget" (D.Check.and_ (nonnegative Gate.entries)
      (D.Check.columns Gate.entries Le Gate.max_entries));
    check "fw_cache_bytes_budget" (D.Check.and_ (nonnegative Gate.bytes)
      (D.Check.columns Gate.bytes Le Gate.max_bytes));
    check "fw_cache_owner_serial" (nonnegative Gate.owner);
    D.seed_int64_row Gate.table [Gate.key,1L;Gate.max_entries,Int64.of_int limits.entries;
      Gate.max_bytes,Int64.of_int limits.bytes;Gate.entries,0L;Gate.bytes,0L;Gate.owner,0L];
    D.create_table Entry.table [D.key_column Entry.key;D.column "payload" Entry.payload_type;
      D.time_column Entry.expires];
    D.Index.add (D.Index.make ~name:"fw_cache_expiry" (Q.asc Entry.expires) [Q.asc Entry.address])
  ]

let remove = [D.drop_table Entry.table;D.drop_table Gate.table]

let effect_one = function Ok 1 -> Ok () | Ok _ -> Error Corrupt | Error _ as err -> err
let uuid value =
  String.length value = 36 && String.to_seqi value |> Seq.for_all (fun (index,c) ->
    match index with
    | 8 | 13 | 18 | 23 -> c = '-'
    | _ -> match c with '0'..'9' | 'a'..'f' -> true | _ -> false)

let transition ~tagged access ~expected_incarnation limits f =
  let module Entry = (val (if tagged then (module Tagged_entry) else (module Entry)) :
    Entry_layout) in
  let* gate = db (W.lock access Gate.read 1L) in
  match gate with
  | None -> Error Configuration
  | Some (incarnation,((max_entries,max_bytes),((count,used),(serial,floor)))) ->
      if max_entries <> Int64.of_int limits.entries || max_bytes <> Int64.of_int limits.bytes ||
         Option.fold ~none:false ~some:(fun expected -> expected <> incarnation) expected_incarnation
      then Error Configuration
      else if count < 0L || count > max_entries || used < 0L || used > max_bytes || serial < 0L || not (uuid incarnation)
      then Error Corrupt
      else
        let* sampled = db (W.wall_now access) in
        let current = if Time.compare sampled floor > 0 then sampled else floor in
        let now = Time.to_epoch_ms current in
        let count = ref (Int64.to_int count) and used = ref (Int64.to_int used) and serial = ref serial in
        let decode ((payload,expires),wire) =
          let* tags = decode_tags wire in
          Ok {payload;expires=Time.to_epoch_ms expires;tags} in
        let lookup address =
          let* row = if tagged then db (W.find_opt access Entry.find_tagged address) else
            Result.map (Option.map (fun fields -> fields,"")) (db (W.find_opt access Entry.find address)) in
          match row with
          | None -> Ok None
          | Some row -> Result.map Option.some (decode row) in
        let decoded_page plain with_tags params =
          if tagged then db (W.collect access with_tags params) else
          Result.map (List.map (fun (address,fields) -> address,(fields,""))) (db (W.collect access plain params)) in
        let all_rows () =
          let rec collect acc seen total batch =
            let* rows = batch in
            let* acc,seen,total = List.fold_left (fun result (address,raw) ->
              let* acc,seen,total = result in
              let* row = decode raw in
              let total = total + weight address row in
              if seen >= !count || total > !used then Error Corrupt
              else Ok ((address,row) :: acc,seen + 1,total)) (Ok (acc,seen,total)) rows in
            if List.length rows < 32 then
              if seen = !count && total = !used then Ok acc else Error Corrupt
            else
              let last = fst (List.hd (List.rev rows)) in
              collect acc seen total (decoded_page Entry.following Entry.following_tagged last) in
          collect [] 0 0 (decoded_page Entry.first Entry.first_tagged ()) in
        let subtract n b =
          if !count < n || !used < b then Error Corrupt
          else (count := !count - n; used := !used - b; Ok ()) in
        let remove address =
          let* row = lookup address in
          match row with
          | None -> Error Corrupt
          | Some row ->
              let* () = effect_one (db (W.exec access Entry.drop address)) in
              subtract 1 (weight address row) in
        let rec remove_rows = function
          | [] -> Ok ()
          | rows ->
              let batch,rest = List.take 32 rows,List.drop 32 rows in
              let keys = List.map fst batch and n = List.length batch in
              let total = List.fold_left (fun acc (address,row) -> acc + weight address row) 0 batch in
              let* deleted = db (W.delete_batch access Entry.delete_batch keys) in
              if deleted <> n then Error Corrupt else
              let* () = subtract n total in
              remove_rows rest in
        let rec purge batches =
          let* rows = decoded_page Entry.expired Entry.expired_tagged current in
          match rows with
          | [] -> Ok ()
          | _ when batches = 0 -> Error Corrupt
          | _ ->
              let* decoded = List.fold_left (fun acc (address,raw) ->
                let* acc = acc in
                let* row = decode raw in
                Ok ((address,row) :: acc)) (Ok []) rows in
              let* () = remove_rows decoded in
              if List.length rows < 32 then Ok () else purge (batches - 1) in
        let candidate address row =
          let* old = lookup address in
          match old with
          | None -> Ok (false,!count + 1,!used + weight address row)
          | Some old ->
              let n = weight address old in
              if !count < 1 || !used < n then Error Corrupt
              else Ok (true,!count,!used - n + weight address row) in
        let fits (_,n,b) = n <= limits.entries && b <= limits.bytes in
        let save address row =
          let* predicted = candidate address row in
          let* ((existing,n,b) as totals) =
            if fits predicted then Ok predicted else
            let* () = purge ((limits.entries + 31) / 32) in
            candidate address row in
          if not (fits totals) then Error Capacity else
          let* expires = epoch row.expires in
          let input = address,(row.payload,expires) in
          let* () =
            if existing then effect_one (db (W.exec access Entry.update input))
            else
              let* saved = db (W.find access Entry.insert input) in
              if saved = input then Ok () else Error Corrupt in
          let* () = if tagged then
            effect_one (db (W.exec access Entry.set_tags (address,encode_tags row.tags)))
          else Ok () in
          let* actual = lookup address in
          if actual <> Some row then Error Corrupt else (count := n; used := b; Ok ()) in
        let exchange ~from ~into row =
          if from = into then Error Corrupt else
          let* () = remove from in
          save into row in
        let fresh_owner () =
          if !serial = Int64.max_int then Error Overflow
          else (serial := Int64.succ !serial; Ok !serial) in
        let* result = f access incarnation (!count,!used) {now;lookup;save;remove;remove_rows;exchange;all_rows;fresh_owner} in
        let* () = effect_one (db (W.exec access Gate.sync (1L,
          ((Int64.of_int !count,Int64.of_int !used),(!serial,current))))) in
        Ok result

let transaction ~pool f =
  let inner = ref None in
  let operation work = W.with_access ~pool work (fun access ->
    match f access with
    | Ok x -> Ok x
    | Error error -> inner := Some error; Error Db.Error.Rollback_only) in
  match P.Unit_of_work.run (P.unit_of_work pool) operation with
  | Error _ when Option.is_some !inner -> Error (Option.get !inner)
  | result -> db result

let run_cache ~tagged ~pool ~expected_incarnation limits f =
  transaction ~pool (fun access -> transition ~tagged access ~expected_incarnation limits f)

let bind ?(tagged=false) ~pool limits =
  let qualify _ incarnation _ tx =
    let* _ = tx.all_rows () in
    Ok incarnation in
  let* incarnation = run_cache ~tagged ~pool ~expected_incarnation:None limits qualify in
  let run f = run_cache ~tagged ~pool ~expected_incarnation:(Some incarnation) limits (fun _ _ _ tx -> f tx) in
  Ok {identity=ref ();tagged;run}
