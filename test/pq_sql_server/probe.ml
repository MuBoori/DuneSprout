module O = Framework_db_pq_operator
module P = Framework_db.Postgres
module Q = Framework_db.Query
module S = Framework_db.Sql_type

let table = Q.table "fw_guard_observation"
let text = S.text ~max_bytes:32 ()
let marker = Q.column table "marker" text
let hidden = Q.column table "hidden" text
let read = Q.select table ~params:(S.scalar text) (Q.field marker)
    ~where:(Q.equal marker (Q.param text)) ~order_by:[] ~limit:2

let () =
  Eio_main.run @@ fun env ->
  let argv = Sys.argv in
  let generation = Result.get_ok (O.generation ~sequence:1L ~bundle:argv.(3) ~sha384:argv.(4)) in
  let result = O.with_operator env ~helper:argv.(1) ~socket_parent:argv.(2)
    ~role:"fw_guard_reader" ~database:"postgres" ~revoked_through:0L (fun owner connector ->
      match O.activate owner generation with
      | Error O.Unavailable -> "refused"
      | Error _ -> failwith "unexpected activation refusal"
      | Ok () ->
          let read_checked session =
            match P.collect session read "qualified" with
            | Ok ["qualified"] when Array.length argv = 6 && argv.(5) = "--hold" ->
                print_endline "sql-live";
                if read_line () <> "continue" then failwith "missing qualification release";
                P.collect session read "qualified"
            | result -> result in
          match O.use connector read_checked with
          | Ok ["qualified"] ->
              let read_hidden = Q.select table ~params:S.unit (Q.field hidden)
                ~where:Q.all ~order_by:[] ~limit:2 in
              (match O.use connector (fun session -> P.collect session read_hidden ()) with
               | Error Framework_db.Error.Database -> "qualified"
               | _ -> failwith "ungranted projection was not refused")
          | _ -> failwith "unexpected projection") in
  match result with
  | Ok (decision, O.Clean) -> print_endline decision
  | _ -> failwith "operator cleanup failed"
