module S = Framework_schedule
module D = Queue_declaration

let job =
  let codec = Result.get_ok (D.Codec.enum [true,"private_choice";false,"other"] ~equal:Bool.equal) in
  Result.get_ok (D.declare ~name:"demo.periodic" ~version:1 ~codec)

let make ?window ?(every_minutes=15) ?(payload=true) slot name =
  S.create ~slot ~name ~every_minutes ?window ~job payload

let () =
  let night = Result.get_ok (make ~window:(1380,60) 1 "night") in
  assert (S.checksum night = "5dac443ea4c674f2f79373c0bba75f5a8ad4beb43013f13608faad53944b193f");
  List.iter (fun minute -> assert (S.due night ~minute)) [0L;45L;1380L;1440L];
  List.iter (fun minute -> assert (not (S.due night ~minute))) [-15L;46L;60L;1379L;1500L];
  assert (make 0 "zero" = Error S.Invalid_declaration);
  assert (make ~every_minutes:0 1 "never" = Error S.Invalid_declaration);
  assert (make ~window:(60,60) 1 "empty" = Error S.Invalid_declaration);
  assert (make 1 "Bad" = Error S.Invalid_declaration);
  let codec = Result.get_ok (D.Codec.enum [(),"event"] ~equal:(fun () () -> true)) in
  let delivery = Result.get_ok (D.declare_event_job ~slot:0 ~name:"demo.event" ~version:1 ~codec) in
  let chain = Result.get_ok (D.declare_chain_job ~name:"demo.chain" ~version:1 ~codec) in
  assert (Result.is_error (S.create ~slot:1 ~name:"chain" ~every_minutes:15 ~job:chain ()));
  let batch = Result.get_ok (D.declare_batch_job ~name:"demo.batch" ~version:1 ~codec) in
  assert (Result.is_error (S.create ~slot:1 ~name:"batch" ~every_minutes:15 ~job:batch ()));
  assert (S.create ~slot:1 ~name:"event" ~every_minutes:1 ~job:delivery () = Error S.Invalid_declaration);
  let changed = Result.get_ok (make ~window:(1380,60) ~payload:false 1 "night") in
  assert (S.checksum changed <> S.checksum night);
  let second = Result.get_ok (make 2 "later") in
  assert (S.catalog [S.Entry night;S.Entry night] = Error S.Duplicate_name);
  let same_slot = Result.get_ok (make 1 "other") in
  assert (S.catalog [S.Entry night;S.Entry same_slot] = Error S.Duplicate_slot);
  let catalog = Result.get_ok (S.catalog [S.Entry night;S.Entry second]) in
  assert (Option.is_some (S.find catalog "night") && Option.is_none (S.find catalog "missing"));
  let metadata = S.discover catalog in
  let first = metadata |> Yojson.Basic.Util.index 0 in
  assert (Yojson.Basic.Util.member "name" first = `String "later");
  assert (Yojson.Basic.Util.member "timezone" first = `String "UTC");
  assert (Yojson.Basic.Util.member "payload" first = `Null)

let () =
  let codec = Result.get_ok (D.Codec.enum [(), "mutex"] ~equal:(fun () () -> true)) in
  let ordinary = Result.get_ok (D.declare ~name:"demo.exclusive" ~version:1 ~codec) in
  let exclusive = Result.get_ok (D.declare_exclusive_job ~slot:2 ~name:"demo.exclusive" ~version:1 ~codec) in
  let schedule job slot = S.create ~slot ~name:"exclusive" ~every_minutes:1 ~job () in
  assert (schedule exclusive 1 = Error S.Invalid_declaration);
  assert (D.declare_exclusive_job ~slot:65 ~name:"demo.invalid" ~version:1 ~codec =
          Error D.Invalid_declaration);
  assert (S.checksum (Result.get_ok (schedule ordinary 2)) <>
          S.checksum (Result.get_ok (schedule exclusive 2)));
  let zone = Option.get (S.Timezone.find "UTC") in
  let weekly slot job = S.weekly_on ~slot ~name:"weekly" ~zone ~day:S.Monday
      ~hour:8 ~minute:0 ~job () in
  assert (weekly 1 exclusive = Error S.Invalid_declaration);
  assert (S.checksum (Result.get_ok (weekly 2 ordinary)) <>
          S.checksum (Result.get_ok (weekly 2 exclusive)))
