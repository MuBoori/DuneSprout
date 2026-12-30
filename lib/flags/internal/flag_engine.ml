type error = Invalid | Unregistered | Pin_mismatch | Corrupt | Full | Audit_full
           | Conflict | Unavailable | Commit_unknown
type id = string
type scope = Global | Tenant of id | User of id * id
let ( let* ) = Result.bind
let id s =
  if String.length s = 32 && String.for_all (function '0'..'9'|'a'..'f' -> true | _ -> false) s
  then Ok s else Error Invalid
let id_text s = s
let global = Global
let tenant id = Tenant id
let user ~tenant ~user = User (tenant,user)
let scope_key = function Global -> "g" | Tenant t -> "t:" ^ t | User (t,u) -> "u:" ^ t ^ ":" ^ u
let valid_name s =
  String.length s >= 1 && String.length s <= 32 &&
  (match s.[0] with 'a'..'z' -> true | _ -> false) &&
  String.for_all (function 'a'..'z'|'0'..'9'|'_'|'.'|'-' -> true | _ -> false) s

type kind = Boolean | Variant
type 'a flag = { witness:unit ref; kind:kind; slot:int; name:string; version:int; pin:string;
  values:(string * 'a) list; equal:'a -> 'a -> bool; default:'a; default_code:string;
  rollout:(int * string) option }
type declaration = Flag : 'a flag -> declaration
type catalog = declaration list
let encode values equal value = List.find_map (fun (label,v) -> if equal v value then Some label else None) values
let make kind ~slot ~name ~version ~equal ~values ~default ?rollout () =
  let rec distinct = function
    | [] -> true
    | (s,v)::rest -> valid_name s && not (List.exists (fun (k,w) -> s=k || equal v w) rest) && distinct rest in
  if slot < 1 || slot > 64 || not (valid_name name) || version < 1 || version > 65535 ||
     values=[] || List.compare_length_with values 16 > 0 || not (distinct values)
  then Error Invalid else
  let code v = Option.to_result ~none:Invalid (encode values equal v) in
  let* default_code = code default in
  let* rollout = match rollout with
    | None -> Ok None
    | Some (bp,v) when bp >= 0 && bp <= 10000 -> Result.map (fun s -> Some (bp,s)) (code v)
    | Some _ -> Error Invalid in
  let labels = List.map fst values |> List.sort String.compare in
  let roll = Option.fold ~none:"-" ~some:(fun (bp,s) -> string_of_int bp ^ ":" ^ s) rollout in
  let material = String.concat "|" (["framework-flags-v1";(match kind with Boolean -> "boolean" | Variant -> "variant"); string_of_int slot;name;string_of_int version;
                                     default_code;roll] @ labels) in
  let pin = Digestif.SHA256.(to_hex (digest_string material)) in
  Ok {witness=ref ();kind;slot;name;version;pin;values;equal;default;default_code;rollout}
let boolean = make Boolean ~equal:Bool.equal ~values:["false",false;"true",true]
let variants ~slot ~name ~version ~equal ~values ~default ?rollout () =
  make Variant ~slot ~name ~version ~equal ~values ~default ?rollout ()
let catalog declarations =
  let rec unique = function
    | [] -> true
    | Flag f::rest -> not (List.exists (fun (Flag g) -> f.slot=g.slot ||
        (f.name=g.name && f.version=g.version)) rest) && unique rest in
  if declarations=[] || List.compare_length_with declarations 64 > 0 || not (unique declarations)
  then Error Invalid else Ok declarations
let declarations c = c
module Description = struct
  type contract = Boolean of {default:bool; rollout:(int * bool) option}
                | Variant of {labels:string list; default:string; rollout:(int * string) option}
  type t = {slot:int; name:string; version:int; pin:string; contract:contract}
end
let descriptions catalog =
  let describe (Flag f) : Description.t =
    let contract : Description.contract = match f.kind with
      | Boolean ->
          let boolean code = String.equal code "true" in
          Boolean {default=boolean f.default_code;
                   rollout=Option.map (fun (bp,code) -> bp,boolean code) f.rollout}
      | Variant -> Variant {labels=List.map fst f.values |> List.sort String.compare;
                            default=f.default_code;rollout=f.rollout} in
    {slot=f.slot;name=f.name;version=f.version;pin=f.pin;contract} in
  List.map describe catalog |> List.sort (fun (a:Description.t) b ->
    match String.compare a.name b.name with 0 -> Int.compare a.version b.version | order -> order)

let slot f = f.slot
let pin f = f.pin
let logical_key f =
  let hash = Digestif.SHA256.(to_hex (digest_string (f.name ^ ":" ^ string_of_int f.version))) in
  Int64.of_string ("0x" ^ String.sub hash 0 15)
let default f = f.default
let address f scope = f.name ^ ":" ^ string_of_int f.version ^ ":" ^ scope_key scope
let assignment f key = match f.rollout with
  | None -> f.default_code
  | Some (bp,alternate) ->
      let digest = Digestif.SHA256.(to_hex (digest_string ("framework-flags-rollout-v1|" ^ key))) in
      let bucket = Int64.(to_int (rem (of_string ("0x" ^ String.sub digest 0 12)) 10000L)) in
      if bucket < bp then alternate else f.default_code
let decode f label = Option.to_result ~none:Corrupt (List.assoc_opt label f.values)
let optional fn = function None -> Ok None | Some x -> Result.map Option.some (fn x)

type table = Assignment | Override
type receipt = {operation:id; actor:id; revision:int64; target:string; action:string;
                previous_assignment:string option; previous_override:string option; at_ms:int64}
type tx = {revision:int64; pin:int -> (string option,error) result;
  get:table -> string -> (string option,error) result;
  count:table -> (int,error) result;
  put:table -> fresh:bool -> string -> string -> (unit,error) result;
  remove:table -> string -> (unit,error) result;
  audit:id -> (receipt option,error) result; operation_at:int64 -> (id option,error) result;
  append:receipt -> (unit,error) result; now:unit -> (int64,error) result}
type backend = {run:'a. (tx -> ('a,error) result) -> ('a,error) result}
type reader = Reader of catalog * backend
type operator = Operator of catalog * backend
let reader catalog backend = Reader (catalog,backend)
let operator catalog backend = Operator (catalog,backend)
type 'a change = Set of 'a | Reset | Purge
type 'a snapshot = {revision:int64; assignment:'a option; override:'a option}
let max_rows = 4096
let epoch_size = 256L
let check catalog tx f =
  if not (List.exists (fun (Flag registered) -> f.witness == registered.witness) catalog)
  then Error Unregistered else
  let* pin = tx.pin f.slot in
  if pin = Some f.pin then Ok () else Error Pin_mismatch
let space tx table =
  let* count = tx.count table in
  if count < 0 || count > max_rows then Error Corrupt else if count = max_rows then Error Full else Ok ()
let resolve (Reader (catalog,backend)) f scope =
  let key = address f scope in
  backend.run (fun tx ->
    let* () = check catalog tx f in
    let* override = tx.get Override key in
    match override with Some s -> decode f s | None ->
      let* existing = tx.get Assignment key in
      match existing with Some s -> decode f s | None ->
        let* () = space tx Assignment in
        let code = assignment f key in
        let* () = tx.put Assignment ~fresh:true key code in
        decode f code)
let inspect (Operator (catalog,backend)) f scope =
  let key = address f scope in
  backend.run (fun tx ->
    let* () = check catalog tx f in
    let* a = tx.get Assignment key in let* o = tx.get Override key in
    let* assignment = optional (decode f) a in let* override = optional (decode f) o in
    Ok {revision=tx.revision;assignment;override})
let valid_target key =
  let valid_id s = Result.is_ok (id s) in
  match String.split_on_char ':' key with
  | name::version::scope when valid_name name ->
      (match int_of_string_opt version with Some v -> v>=1 && v<=65535 && string_of_int v=version | None -> false)
      && (match scope with ["g"] -> true | ["t";t] -> valid_id t | ["u";t;u] -> valid_id t && valid_id u | _ -> false)
  | _ -> false
let checked_receipt tx op =
  let* result = tx.audit op in
  match result with
  | None -> Ok None
  | Some r ->
      let valid_label = Option.fold ~none:true ~some:valid_name in
      let ordinary = match String.split_on_char ':' r.action with
        | ["set";label] -> valid_name label | ["reset"] | ["purge"] -> true | _ -> false in
      let is_epoch = Int64.rem r.revision (Int64.succ epoch_size) = 0L in
      if r.operation<>op || r.revision<1L || r.revision>tx.revision ||
         not (valid_label r.previous_assignment && valid_label r.previous_override) ||
         (if is_epoch then r.target<>"epoch" || r.action<>"advance" ||
                           r.previous_assignment<>None || r.previous_override<>None
          else not (ordinary && valid_target r.target))
      then Error Corrupt else Ok result
let audit (Operator (_,backend)) op = backend.run (fun tx -> checked_receipt tx op)
let audit_at (Operator (_,backend)) rev =
  if rev<1L then Error Invalid else
  backend.run (fun tx -> if rev>tx.revision then Ok None else
    let* op = tx.operation_at rev in
    match op with None -> Error Corrupt | Some op ->
      let* r = checked_receipt tx op in
      match r with Some record when record.revision=rev -> Ok r | _ -> Error Corrupt)
let revision (Operator (_,backend)) = backend.run (fun tx -> Ok tx.revision)
let mutate tx ~actor ~operation ~expected ~target ~action ~rotate apply =
  let* prior = checked_receipt tx operation in
  match prior with
  | Some r when r.actor=actor && r.target=target && r.action=action && Int64.pred r.revision=expected -> Ok r
  | Some _ -> Error Conflict
  | None when expected <> tx.revision -> Error Conflict
  | None ->
      let boundary = Int64.rem tx.revision (Int64.succ epoch_size) = epoch_size in
      if tx.revision = Int64.max_int then Error Audit_full
      else if boundary <> rotate then Error (if boundary then Audit_full else Conflict) else
      let* previous_assignment,previous_override = apply () in
      let* at_ms = tx.now () in
      let receipt = {operation;actor;target;action;at_ms;previous_assignment;previous_override;
                     revision=Int64.succ tx.revision} in
      let* () = tx.append receipt in Ok receipt
let change (Operator (catalog,backend)) ~actor ~operation ~expected f scope change =
  let target = address f scope in
  let* action,value = match change with
    | Set v ->
        let* label = Option.to_result ~none:Invalid (encode f.values f.equal v) in
        Ok ("set:" ^ label,Some label)
    | Reset -> Ok ("reset",None)
    | Purge -> Ok ("purge",None) in
  backend.run (fun tx ->
    let* () = check catalog tx f in
    mutate tx ~actor ~operation ~expected ~target ~action ~rotate:false (fun () ->
      let* a = tx.get Assignment target in let* o = tx.get Override target in
      let* _ = optional (decode f) a in let* _ = optional (decode f) o in
      let* () = match value with
        | Some s -> let* () = if Option.is_none o then space tx Override else Ok () in tx.put Override ~fresh:(Option.is_none o) target s
        | None -> tx.remove Override target in
      let* () = match change with Purge -> tx.remove Assignment target | _ -> Ok () in
      Ok (a,o)))
let advance_epoch (Operator (_,backend)) ~actor ~operation ~expected =
  backend.run (fun tx -> mutate tx ~actor ~operation ~expected ~target:"epoch" ~action:"advance"
    ~rotate:true (fun () -> Ok (None,None)))
