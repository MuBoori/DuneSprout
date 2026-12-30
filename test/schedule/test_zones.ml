module S = Framework_schedule
module D = Queue_declaration
module Z = S.Timezone

let job =
  let codec = Result.get_ok (D.Codec.enum [(),"daily"] ~equal:(fun () () -> true)) in
  Result.get_ok (D.declare ~name:"demo.zoned" ~version:1 ~codec)

let daily name hour minute =
  let zone = Option.get (Z.find name) in
  Result.get_ok (S.create_daily ~slot:1 ~name:"daily" ~zone ~hour ~minute ~job ())

let () =
  assert (Z.find "Unknown/Zone" = None);
  assert (Z.find "../../etc/localtime" = None);
  let canonical = Z.names () in
  assert (List.length canonical = 345 && canonical = List.sort_uniq String.compare canonical);
  assert (List.length (Z.aliases ()) = 253);
  List.iter (fun (alias,target) ->
    let zone = Option.get (Z.find alias) in
    assert (Z.name zone = target && List.mem target canonical)) (Z.aliases ());
  assert (Z.find (String.make 65 'x') = None);
  assert (Z.find "Etc/Unknown" = None && Z.find "right/UTC" = None);
  let utc = Option.get (Z.find "UTC") in
  assert (Z.name utc = "Etc/UTC" && Z.local_minute utc ~minute:26297280L = Some 0);
  assert (S.checksum (daily "UTC" 0 0) = S.checksum (daily "Etc/UTC" 0 0));
  assert (S.checksum (daily "US/Eastern" 1 30) = S.checksum (daily "America/New_York" 1 30));
  assert (Z.checksum (Option.get (Z.find "America/New_York")) =
    "0800e09677db81802aeb8940bc64224f5f78d414d9d9cd16db71f0cd7e445449");
  assert (Z.checksum (Option.get (Z.find "Australia/Lord_Howe")) =
    "b93ff02efb5042285062dcf1e43dd1533904c6c96e2936912874e75dcff41747");
  assert (Z.checksum (Option.get (Z.find "Europe/Dublin")) =
    "5aca032eee9a95cef48126166d3de16bdf13d11dc83e3bb8c8259e6044b05593");
  let schedule = daily "America/New_York" 1 30 in
  let start,stop = Z.coverage (Option.get (Z.find "America/New_York")) in
  assert (not (S.covers schedule ~minute:(Int64.pred start)));
  assert (S.covers schedule ~minute:start && not (S.covers schedule ~minute:stop));
  assert (not (S.due schedule ~minute:stop));
  let same = daily "America/New_York" 1 30 in
  assert (S.checksum schedule = S.checksum same);
  assert (S.checksum schedule = "90cde8f001bafeb8236e7ab2c92675256f7727c6f3a664dedd96db9c92b83f20");
  assert (S.checksum schedule <> S.checksum (daily "Europe/Dublin" 1 30));
  assert (S.checksum schedule <> S.checksum (daily "America/New_York" 1 31));
  let catalog = Result.get_ok (S.catalog [S.Entry schedule]) in
  let entry = S.discover catalog |> Yojson.Basic.Util.index 0 in
  assert (Yojson.Basic.Util.member "timezone" entry = `String "America/New_York");
  assert (Yojson.Basic.Util.member "payload" entry = `Null)

let weekly name days hour minute =
  let zone = Option.get (Z.find name) in
  Result.get_ok (S.create_weekly ~slot:1 ~name:"weekly" ~zone ~days ~hour ~minute ~job ())

let () =
  let workdays = [S.Monday;S.Tuesday;S.Wednesday;S.Thursday;S.Friday] in
  assert (S.Days.to_list S.Days.weekdays = workdays);
  assert (S.Days.to_list S.Days.weekends = [S.Saturday;S.Sunday]);
  assert (S.Days.of_list [] = None && S.Days.of_list (List.init 8 (fun _ -> S.Monday)) = None);
  let monday = S.Days.one S.Monday in
  let sunday = S.Days.one S.Sunday in
  let reordered = Option.get (S.Days.of_list [S.Wednesday;S.Monday;S.Wednesday]) in
  assert (S.Days.to_list reordered = [S.Monday;S.Wednesday]);
  let equivalent = Option.get (S.Days.of_list [S.Monday;S.Wednesday]) in
  assert (S.checksum (weekly "UTC" reordered 0 0) = S.checksum (weekly "Etc/UTC" equivalent 0 0));
  assert (S.checksum (weekly "UTC" monday 0 0) <> S.checksum (weekly "UTC" sunday 0 0));
  let zone = Option.get (Z.find "Pacific/Kiritimati") in
  let bad ~hour ~minute = S.create_weekly ~slot:1 ~name:"weekly" ~zone
      ~days:monday ~hour ~minute ~job () in
  assert (bad ~hour:24 ~minute:0 = Error S.Invalid_declaration);
  assert (bad ~hour:1 ~minute:60 = Error S.Invalid_declaration);
  let via_single_day = Result.get_ok (S.weekly_on ~slot:1 ~name:"weekly" ~zone
    ~day:S.Monday ~hour:0 ~minute:15 ~job ()) in
  assert (S.checksum via_single_day = S.checksum (weekly "Pacific/Kiritimati" monday 0 15));
  assert (S.due via_single_day ~minute:28974855L);
  assert (not (S.due (weekly "Pacific/Kiritimati" sunday 0 15) ~minute:28974855L));
  assert (not (S.covers via_single_day ~minute:0L))

let monthly name day hour minute =
  let zone = Option.get (Z.find name) in
  if day = "last" then
    S.last_day_of_month ~slot:1 ~name:"monthly" ~zone ~hour ~minute ~job ()
  else S.monthly_on ~slot:1 ~name:"monthly" ~zone ~day:(int_of_string day) ~hour ~minute ~job ()

let () =
  assert (monthly "UTC" "0" 0 0 = Error S.Invalid_declaration);
  assert (monthly "UTC" "32" 0 0 = Error S.Invalid_declaration);
  assert (monthly "UTC" "last" 24 0 = Error S.Invalid_declaration);
  let february_end = 28486080L in (* 2024-02-29 00:00 UTC *)
  let last = Result.get_ok (monthly "UTC" "last" 0 0) in
  let fixed day = Result.get_ok (monthly "Etc/UTC" day 0 0) in
  assert (S.due last ~minute:february_end && S.due (fixed "29") ~minute:february_end);
  assert (not (S.due (fixed "31") ~minute:february_end));
  assert (S.checksum last <> S.checksum (fixed "29"))

let fixture_day = function
  | "1" -> S.Monday | "2" -> S.Tuesday | "3" -> S.Wednesday | "4" -> S.Thursday
  | "5" -> S.Friday | "6" -> S.Saturday | "7" -> S.Sunday
  | _ -> invalid_arg "weekday fixture"

let scan schedule first len =
  let first = Int64.of_string first and length = int_of_string len in
  assert (length >= 0 && length <= 1440);
  for offset = 0 to length - 1 do
    let utc = Int64.add first (Int64.of_int offset) in
    if S.due schedule ~minute:utc then Printf.printf "%Ld\n" utc
  done

let () =
  match Array.to_list Sys.argv |> List.tl with
  | [] -> ()
  | ["names"] ->
      `List (List.map (fun name -> `String name) (Z.names ())) |> Yojson.Basic.to_string |> print_endline
  | ["catalog"] ->
      let wall = daily "Australia/Lord_Howe" 1 45 in
      let utc = Result.get_ok (S.create ~slot:2 ~name:"interval" ~every_minutes:5 ~job ()) in
      let catalog = Result.get_ok (S.catalog [S.Entry utc; S.Entry wall]) in
      S.discover catalog |> Yojson.Basic.to_string |> print_endline
  | ["scan-monthly";name;hour;minute;day;first;length] ->
      scan (Result.get_ok (monthly name day (int_of_string hour) (int_of_string minute))) first length
  | ["monthly-dates"] ->
      let rules = List.init 31 (fun i ->
        i + 1, Result.get_ok (monthly "UTC" (string_of_int (i + 1)) 0 0)) in
      let ending = Result.get_ok (monthly "UTC" "last" 0 0) in
      let first, stop = Z.coverage (Option.get (Z.find "UTC")) in
      let rec emit minute =
        if minute < stop then (
          let matches = List.filter (fun (_,rule) -> S.due rule ~minute) rules in
          match matches with
          | [day,_] ->
              Printf.printf "%Ld %d %b\n" minute day (S.due ending ~minute);
              emit (Int64.add minute 1440L)
          | _ -> failwith "monthly rules must select exactly one calendar day") in
      emit first
  | ["monthly-catalog"] ->
      let wall = Result.get_ok (monthly "UTC" "last" 0 0) in
      let catalog = Result.get_ok (S.catalog [S.Entry wall]) in
      S.discover catalog |> Yojson.Basic.to_string |> print_endline
  | ["weekly-catalog"] ->
      let wall = weekly "Pacific/Kiritimati" S.Days.weekdays 0 15 in
      let catalog = Result.get_ok (S.catalog [S.Entry wall]) in
      S.discover catalog |> Yojson.Basic.to_string |> print_endline
  | ["scan";name;hour;minute;first;length] ->
      scan (daily name (int_of_string hour) (int_of_string minute)) first length
  | ["scan-weekly";name;hour;minute;days;first;length] ->
      let selected = String.split_on_char ',' days |> List.map fixture_day |> S.Days.of_list |> Option.get in
      scan (weekly name selected (int_of_string hour) (int_of_string minute)) first length
  | _ -> invalid_arg "zone fixture"
