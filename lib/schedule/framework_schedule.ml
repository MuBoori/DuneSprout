module D = Queue_declaration
let digest material =
  Digestif.SHA256.(to_hex (digest_string (String.concat "\000" material)))

type weekday = Monday | Tuesday | Wednesday | Thursday | Friday | Saturday | Sunday

module Days = struct
  type t = weekday list
  let one day = [day]
  let of_list days =
    if days = [] || List.compare_length_with days 7 > 0 then None
    else Some (List.sort_uniq Stdlib.compare days)
  let weekdays = [Monday;Tuesday;Wednesday;Thursday;Friday]
  let weekends = [Saturday;Sunday]
  let to_list days = days
  let mem day days = List.mem day days

  let name = function
    | Monday -> "monday" | Tuesday -> "tuesday" | Wednesday -> "wednesday"
    | Thursday -> "thursday" | Friday -> "friday" | Saturday -> "saturday"
    | Sunday -> "sunday"

  let week = [|Monday;Tuesday;Wednesday;Thursday;Friday;Saturday;Sunday|]
  let of_local_minute local =
    let days = Int64.div local 1440L in
    (* The UTC epoch's civil date, 1970-01-01, was Thursday. [local] is
       positive throughout the reviewed timezone coverage. *)
    week.(Int64.to_int (Int64.rem (Int64.add days 3L) 7L))
end

module Timezone = struct
  module Data = Schedule_zone_data
  type t = int

  let release = Data.release
  let name zone = fst Data.canonical.(zone)
  let profile zone = fst (snd Data.canonical.(zone))
  let rules zone = Data.profiles.(profile zone)

  (* Names, exact pins, and shared offset profiles are compiler constants.
     There is no run-time indexing, hashing or cross-domain lazy state. *)
  let rec search key table low high =
    if low >= high then None else
    let middle = low + (high - low) / 2 in
    let order = String.compare key (fst table.(middle)) in
    if order = 0 then Some middle
    else if order < 0 then search key table low middle
    else search key table (middle + 1) high

  let lookup key table = search key table 0 (Array.length table)
  let names () = Array.fold_right (fun (name,_) rest -> name :: rest) Data.canonical []
  let aliases () = Array.fold_right (fun (alias,zone) rest -> (alias,name zone) :: rest) Data.aliases []
  let find name =
    if String.length name = 0 || String.length name > 64 then None
    else match lookup name Data.canonical with
      | Some _ as found -> found
      | None -> Option.map (fun index -> snd Data.aliases.(index)) (lookup name Data.aliases)

  let checksum zone = snd (snd Data.canonical.(zone))
  let coverage _ = Data.first_minute,Data.end_minute
  let covers minute = minute >= Data.first_minute && minute < Data.end_minute

  let offset_at zone minute =
    let initial,_,transitions = rules zone in
    let rec find low high =
      if low = high then if low = 0 then initial else snd transitions.(low - 1)
      else
        let middle = low + (high - low) / 2 in
        if fst transitions.(middle) <= minute then find (middle + 1) high
        else find low middle in
    find 0 (Array.length transitions)

  let local_epoch_minute zone minute = Int64.add minute (Int64.of_int (offset_at zone minute))
  let minute_of_day minute = Int64.to_int (Int64.rem minute 1440L)
  let local_minute zone ~minute =
    if covers minute then Some (minute_of_day (local_epoch_minute zone minute)) else None

  let first_mapping zone ~minute local =
    (* Any earlier UTC representation must use another reviewed offset.
       The data includes padding across both coverage boundaries. *)
    let _,offsets,_ = rules zone in
    not (List.exists (fun offset ->
      let candidate = Int64.sub local (Int64.of_int offset) in
      candidate < minute && offset_at zone candidate = offset) offsets)

  let due zone ~minute ~wall ~day_matches =
    covers minute &&
    let local = local_epoch_minute zone minute in
    minute_of_day local = wall && day_matches local && first_mapping zone ~minute local
end

type month_day = Day of int | Last_day

type recurrence =
  | Utc_interval of {every_minutes:int; window:(int * int) option}
  | Daily of {zone:Timezone.t; hour:int; minute:int}
  | Weekly of {zone:Timezone.t; days:Days.t; hour:int; minute:int}
  | Monthly of {zone:Timezone.t; day:month_day; hour:int; minute:int}

type 'a t = {
  slot : int;
  name : string;
  recurrence : recurrence;
  job : 'a D.job;
  payload : 'a;
  encoded : string;
  checksum : string;
}

type entry = Entry : 'a t -> entry
module Names = Map.Make (String)
module Slots = Set.Make (Int)
type catalog = entry Names.t
type error = Invalid_declaration | Duplicate_name | Duplicate_slot | Too_many

let name t = t.name
let slot t = t.slot
let checksum t = t.checksum
let job t = t.job
let payload t =
  match D.Codec.encode (D.codec t.job) t.payload with
  | Some code when code = t.encoded -> Ok t.payload
  | _ -> Error Invalid_declaration

let identifier name =
  let letter = function 'a'..'z' -> true | _ -> false in
  let valid = function 'a'..'z' | '0'..'9' | '_' -> true | _ -> false in
  String.length name >= 1 && String.length name <= 63 &&
  letter name.[0] && String.for_all valid name

let valid_window (start,stop) =
  start >= 0 && start < 1440 && stop >= 0 && stop <= 1440 && start <> stop

let build ~slot ~name ~job ~payload ~recurrence finish =
  let exclusive = D.execution_slot job in
  match D.Codec.encode (D.codec job) payload with
  | Some encoded when slot >= 1 && slot <= 64 && identifier name && D.delivery_slot job = None && not (D.chain_job job || D.batch_job job) && D.routing job = None &&
      Option.fold ~none:true ~some:((=) slot) exclusive ->
      let execution = if Option.is_some exclusive then ["execution-mutex-v1"] else [] in
      let checksum = digest (finish @ [D.name job;string_of_int (D.version job);encoded] @ execution) in
      Ok {slot;name;recurrence;job;payload;encoded;checksum}
  | _ -> Error Invalid_declaration

let create ~slot ~name ~every_minutes ?window ~job payload =
  if every_minutes < 1 || every_minutes > 1440 ||
      not (Option.fold ~none:true ~some:valid_window window) then Error Invalid_declaration
  else
    let times = Option.fold ~none:["all_day"] ~some:(fun (start,stop) ->
      [string_of_int start;string_of_int stop]) window in
    let material = ["framework-schedule-v1";name;string_of_int slot;string_of_int every_minutes] @ times in
    build ~slot ~name ~job ~payload ~recurrence:(Utc_interval {every_minutes;window}) material

let valid_wall_clock ~hour ~minute = hour >= 0 && hour < 24 && minute >= 0 && minute < 60

let create_daily ~slot ~name ~zone ~hour ~minute ~job payload =
  if not (valid_wall_clock ~hour ~minute) then Error Invalid_declaration
  else
    let material = ["framework-schedule-wall-clock-v1";name;string_of_int slot;
      Timezone.name zone;Timezone.checksum zone;string_of_int hour;string_of_int minute;
      "skip-gap";"first-fold"] in
    build ~slot ~name ~job ~payload ~recurrence:(Daily {zone;hour;minute}) material

let create_weekly ~slot ~name ~zone ~days ~hour ~minute ~job payload =
  if not (valid_wall_clock ~hour ~minute) then Error Invalid_declaration
  else
    let material = ["framework-schedule-weekly-wall-clock-v1";name;string_of_int slot;
      Timezone.name zone;Timezone.checksum zone;string_of_int hour;string_of_int minute;
      "skip-gap";"first-fold"] @ List.map Days.name (Days.to_list days) in
    build ~slot ~name ~job ~payload ~recurrence:(Weekly {zone;days;hour;minute}) material

let weekly_on ~slot ~name ~zone ~day ~hour ~minute ~job payload =
  create_weekly ~slot ~name ~zone ~days:(Days.one day) ~hour ~minute ~job payload

let monthly ~slot ~name ~zone ~day ~hour ~minute ~job payload =
  if not (valid_wall_clock ~hour ~minute) then Error Invalid_declaration
  else
    let day_key = match day with Day n -> string_of_int n | Last_day -> "last" in
    let material = ["framework-schedule-monthly-wall-clock-v1";name;string_of_int slot;
      Timezone.name zone;Timezone.checksum zone;string_of_int hour;string_of_int minute;
      "skip-gap";"first-fold";day_key] in
    build ~slot ~name ~job ~payload ~recurrence:(Monthly {zone;day;hour;minute}) material

let monthly_on ~slot ~name ~zone ~day ~hour ~minute ~job payload =
  if day < 1 || day > 31 then Error Invalid_declaration
  else monthly ~slot ~name ~zone ~day:(Day day) ~hour ~minute ~job payload

let last_day_of_month ~slot ~name ~zone ~hour ~minute ~job payload =
  monthly ~slot ~name ~zone ~day:Last_day ~hour ~minute ~job payload

let matches_month_day day local =
  (* Coverage bounds put local civil dates (including tomorrow) within Ptime's range. *)
  let today = Int64.to_int (Int64.div local 1440L) in
  let date, expected = match day with Day n -> today, n | Last_day -> today + 1, 1 in
  let _, _, actual = Ptime.to_date (Ptime.v (date, 0L)) in
  actual = expected

let covers t ~minute =
  match t.recurrence with
  | Utc_interval _ -> minute >= 0L
  | Daily _ | Weekly _ | Monthly _ -> Timezone.covers minute

let due t ~minute =
  match t.recurrence with
  | Daily {zone;hour;minute=wall_minute} ->
      Timezone.due zone ~minute ~wall:(hour * 60 + wall_minute) ~day_matches:(fun _ -> true)
  | Monthly {zone;day;hour;minute=wall_minute} ->
      Timezone.due zone ~minute ~wall:(hour * 60 + wall_minute) ~day_matches:(matches_month_day day)
  | Weekly {zone;days;hour;minute=wall_minute} ->
      Timezone.due zone ~minute ~wall:(hour * 60 + wall_minute)
        ~day_matches:(fun local -> Days.mem (Days.of_local_minute local) days)
  | Utc_interval {every_minutes;window} ->
      minute >= 0L && Int64.rem minute (Int64.of_int every_minutes) = 0L &&
      let local = Int64.to_int (Int64.rem minute 1440L) in
      match window with
      | None -> true
      | Some (start,stop) when start < stop -> local >= start && local < stop
      | Some (start,stop) -> local >= start || local < stop

let catalog entries =
  if List.compare_length_with entries 64 > 0 then Error Too_many else
  let rec register names slots = function
    | [] -> Ok names
    | (Entry t as item) :: rest ->
        if Names.mem t.name names then Error Duplicate_name
        else if Slots.mem t.slot slots then Error Duplicate_slot
        else register (Names.add t.name item names) (Slots.add t.slot slots) rest in
  register Names.empty Slots.empty entries

let find catalog name = Names.find_opt name catalog

let discover catalog : Yojson.Basic.t =
  let wall_clock recurrence zone hour minute =
    let first,stop = Timezone.coverage zone in
    ["timezone",`String (Timezone.name zone);"recurrence",`String recurrence;
     "wall_clock",`Assoc ["hour",`Int hour;"minute",`Int minute];
     "timezone_data",`Assoc ["release",`String Timezone.release;
       "checksum",`String (Timezone.checksum zone);"first_minute",`String (Int64.to_string first);
       "end_minute",`String (Int64.to_string stop)];
     "gap",`String "skip";"fold",`String "first"] in
  let recurrence = function
    | Utc_interval {every_minutes;window} ->
        let window = match window with None -> `Null | Some (start,stop) ->
          `Assoc ["start_minute",`Int start;"stop_minute",`Int stop] in
        ["timezone",`String "UTC";"every_minutes",`Int every_minutes;"window",window]
    | Daily {zone;hour;minute} -> wall_clock "daily_wall_clock" zone hour minute
    | Monthly {zone;day;hour;minute} ->
        wall_clock "monthly_wall_clock" zone hour minute @
        ["day", (match day with Day n -> `Int n | Last_day -> `String "last")]
    | Weekly {zone;days;hour;minute} ->
        wall_clock "weekly_wall_clock" zone hour minute @
        ["days",`List (List.map (fun day -> `String (Days.name day)) (Days.to_list days))] in
  let entry (name,Entry t) =
    `Assoc (["name",`String name;"slot",`Int t.slot] @ recurrence t.recurrence @
      ["checksum",`String t.checksum;"missed_ticks",`String "skip";"receipt_limit",`Int 32;
       "job",`Assoc ["name",`String (D.name t.job);"version",`Int (D.version t.job)]]) in
  `List (List.map entry (Names.bindings catalog))
