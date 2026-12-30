module N = Framework_notifications
module Pg = Framework_db.Postgres
let ok = function Ok x -> x | Error _ -> failwith "inbox fixture setup"
let describe (item:N.item) =
  let state = match item.state with Unread -> "unread" | Read -> "read" in
  Notice_capability.encode item.content ^ "/" ^ state
let () = Eio_main.run @@ fun env ->
  let config = ok (Pg.Config.local_runtime ~user:"framework_notice_app"
    ~uri:(Sys.getenv "FW_TEST_NOTICE_URI") ()) in
  ok (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let recipient_id = Int64.of_string Sys.argv.(2) in
    let id () = Option.get (N.id_of_string Sys.argv.(3)) in
    let outcome = Pg.Unit_of_work.run (Pg.unit_of_work pool) (fun work ->
      Pg.Work.with_access ~pool work (fun access ->
        match Sys.argv.(1) with
        | "get" -> Notice_inbox.get access ~recipient_id (id ())
          |> Result.map (function None -> "absent" | Some item -> describe item)
        | "mark" -> Notice_inbox.mark_read access ~recipient_id (id ()) |> Result.map (fun () -> "ok")
        | "list" ->
            let filter = match Sys.argv.(3) with "read" -> N.Read_only | "unread" -> Unread_only
              | "all" -> All | _ -> invalid_arg "filter" in
            let before = if Sys.argv.(4) = "-" then None else Some (Option.get (N.id_of_string Sys.argv.(4))) in
            Notice_inbox.list access ~recipient_id filter ~before ~limit:(int_of_string Sys.argv.(5))
            |> Result.map (fun (page:N.page) -> String.concat "," (List.map (fun (i:N.item) -> N.id_to_string i.id) page.items)
               ^ "|" ^ Option.fold ~none:"end" ~some:N.id_to_string page.next)
        | _ -> invalid_arg "fixture operation")) in
    print_endline (match outcome with Ok value -> value | Error _ -> "indeterminate");
    Ok ()))
