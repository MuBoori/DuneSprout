module S = Framework_schedule
module Z = S.Timezone
module D = Queue_declaration

let job =
  let codec = Result.get_ok (D.Codec.enum [(),"daily"] ~equal:(fun () () -> true)) in
  Result.get_ok (D.declare ~name:"bench.zone" ~version:1 ~codec)

let span start = Mtime_clock.count start |> Mtime.Span.to_uint64_ns

let prepare zone =
  if zone then (
    let selected = Option.get (Z.find "US/Eastern") in
    Result.get_ok (S.create_daily ~slot:1 ~name:"bench" ~zone:selected ~hour:1 ~minute:30 ~job ()))
  else Result.get_ok (S.create ~slot:1 ~name:"bench" ~every_minutes:1 ~job ())

let warm () =
  let queries = [|"America/New_York";"US/Eastern";"Etc/GMT-14";"Asia/Katmandu";"Unknown/Zone"|] in
  let count = 1_000_000 in
  let allocated () = (Gc.quick_stat ()).minor_words in
  let hits = ref 0 in
  let start = Mtime_clock.counter () in
  let before = allocated () in
  for i = 0 to count - 1 do
    if Option.is_some (Z.find queries.(i mod Array.length queries)) then incr hits
  done;
  let elapsed = span start in
  let words = allocated () -. before in
  assert (!hits = 800_000);
  Printf.printf "%d %Ld %.0f\n" count elapsed words

let () =
  match Array.to_list Sys.argv |> List.tl with
  | ["utc" | "named" as mode] ->
      let start = Mtime_clock.counter () in
      let schedule = prepare (mode = "named") in
      let elapsed = span start in
      assert (String.length (S.checksum schedule) = 64);
      Printf.printf "%Ld\n" elapsed
  | ["warm"] -> warm ()
  | _ -> invalid_arg "timezone benchmark mode"
