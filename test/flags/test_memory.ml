module F = Framework_flags
module B = Flag_bootstrap
let get = Result.get_ok
let id n = get (F.id (Printf.sprintf "%032x" n))
let flag = get (B.boolean ~slot:1 ~name:"new.layout" ~version:1 ~default:false ())
let themed = get (B.variants ~slot:2 ~name:"theme" ~version:1 ~equal:Int.equal
  ~values:["classic",0;"modern",1] ~default:0 ~rollout:(10000,1) ())
let catalog = get (B.catalog [B.Flag flag; B.Flag themed])
let a = F.user ~tenant:(id 1) ~user:(id 3)
let other = F.user ~tenant:(id 2) ~user:(id 3)
let () =
  let reader,operator = Flag_memory.create catalog in
  assert (F.id "person@example.com" = Error F.Invalid);
  assert (Feature_page.compact_layout ~reader ~flag ~tenant:(id 1) ~user:(id 3) = Ok false);
  assert (F.resolve reader themed a = Ok 1);
  assert (F.resolve reader themed other = Ok 1);
  let change = B.Set false in
  let apply op rev cmd = B.change operator ~actor:(id 4) ~operation:(id op) ~expected:rev flag a cmd in
  assert ((get (apply 11 0L (B.Set true))).revision = 1L);
  assert (F.resolve reader flag a = Ok true && F.resolve reader flag other = Ok false);
  assert (apply 12 0L change = Error F.Conflict);
  assert ((get (apply 11 0L (B.Set true))).revision = 1L);
  assert (apply 11 0L change = Error F.Conflict);
  assert ((get (apply 13 1L B.Reset)).revision = 2L);
  assert (F.resolve reader flag a = Ok false);
  assert ((get (apply 14 2L B.Purge)).revision = 3L);
  assert ((get (B.inspect operator flag a)).assignment = None);
  assert ((get (B.inspect operator flag other)).assignment = Some false);
  assert (Option.is_some (get (B.audit operator (id 11))))

let () =
  assert (Result.is_error (B.catalog [B.Flag flag;B.Flag flag]));
  assert (Result.is_error (B.variants ~slot:2 ~name:"theme" ~version:1 ~equal:Int.equal
    ~values:["one",1;"two",1] ~default:1 ()));
  assert (Result.is_error (B.boolean ~slot:1 ~name:"bad" ~version:1 ~default:false ~rollout:(10001,true) ()));
  let reader,op = Flag_memory.create catalog in
  let other_flag = get (B.boolean ~slot:1 ~name:"new.layout" ~version:1 ~default:false ()) in
  assert (F.resolve reader other_flag a = Error F.Unregistered && F.default other_flag = false);
  assert (B.change op ~operation:(id 5) ~expected:0L ~actor:(id 7) themed a (B.Set 9) = Error F.Invalid);
  let resolve i = F.resolve reader flag (F.tenant (id i)) in
  for i = 1 to 4096 do assert (resolve i = Ok false) done;
  assert (resolve 4097 = Error F.Full && resolve 1 = Ok false);
  let receipt = get (B.change op ~actor:(id 3) ~operation:(id 4) ~expected:0L flag (F.tenant (id 1)) B.Purge) in
  assert (resolve 4097 = Ok false && get (B.audit_at op 1L) = Some receipt)
