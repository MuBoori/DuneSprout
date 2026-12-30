open Cache_engine

let create limits =
  let mutex = Mutex.create () and rows = Hashtbl.create limits.entries in
  let used = ref 0 and serial = ref 0L in
  let forget address row =
    Hashtbl.remove rows address;
    used := !used - weight address row in
  let run f =
    Mutex.lock mutex;
    Fun.protect ~finally:(fun () -> Mutex.unlock mutex) (fun () ->
      let now = Mtime_clock.elapsed () |> Mtime.Span.to_uint64_ns |> fun ns ->
        Int64.unsigned_div ns 1_000_000L in
      let lookup address = Ok (Hashtbl.find_opt rows address) in
      let remove address =
        Option.iter (forget address) (Hashtbl.find_opt rows address);
        Ok () in
      let purge ~reclaim =
        Hashtbl.filter_map_inplace (fun address row ->
          if row.expires > now || Option.equal String.equal reclaim (Some address) then Some row else
          (used := !used - weight address row; None)) rows in
      let totals address row =
        match Hashtbl.find_opt rows address with
        | None -> Hashtbl.length rows + 1,!used + weight address row
        | Some old -> Hashtbl.length rows,!used - weight address old + weight address row in
      let fits (count,bytes) = count <= limits.entries && bytes <= limits.bytes in
      let replace ~reclaim address row =
        let measured () =
          let count,bytes = totals address row in
          match reclaim with
          | None -> Ok (count,bytes)
          | Some key ->
              (match Hashtbl.find_opt rows key with
               | Some old when key <> address -> Ok (count - 1,bytes - weight key old)
               | _ -> Error Corrupt) in
        let* first = measured () in
        if not (fits first) then purge ~reclaim;
        let* ((_,bytes) as size) = measured () in
        if not (fits size) then Error Capacity else (
          Option.iter (Hashtbl.remove rows) reclaim;
          Hashtbl.replace rows address row;
          used := bytes;
          Ok ()) in
      let save address row = replace ~reclaim:None address row in
      let exchange ~from ~into row = replace ~reclaim:(Some from) into row in
      let fresh_owner () =
        if !serial = Int64.max_int then Error Overflow
        else (serial := Int64.succ !serial; Ok !serial) in
      let all_rows () = Ok (List.of_seq (Hashtbl.to_seq rows)) in
      let remove_rows entries = List.iter (fun (address,row) -> forget address row) entries; Ok () in
      f {now;lookup;save;remove;remove_rows;exchange;all_rows;fresh_owner}) in
  {identity=ref ();tagged=true;run}
