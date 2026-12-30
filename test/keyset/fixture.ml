open Framework_db
module P = Postgres
module Q = Query
module K = Q.Keyset
module S = Sql_type

let tab = Q.table "page_items"
let col n = Q.column tab n S.int64
let id = col "id"
let owner = col "owner_id"
let score = col "score"
let n = S.scalar S.int64
let layout ?(size=2) direction =
  K.select ~params:n (Q.field id) ~where:(Q.equal owner (Q.param S.int64))
    ~sort:score ~tie:(Q.Key.identity id) ~direction ~size
let get = function Ok x -> x | Error e -> failwith (Error.message e)
let invalid f = match f () with exception Invalid_argument _ -> () | _ -> failwith "invalid layout accepted"

let () = Eio_main.run @@ fun env ->
  let cfg = get (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  let ascending = layout K.Ascending and descending = layout K.Descending in
  invalid (fun () -> layout ~size:0 K.Ascending);
  invalid (fun () -> layout ~size:1000 K.Ascending);
  invalid (fun () -> K.select ~params:S.unit (Q.field id) ~where:Q.all
    ~sort:(Q.column tab "maybe" (S.option S.int64)) ~tie:(Q.Key.identity id)
    ~direction:K.Ascending ~size:2);
  invalid (fun () -> K.select ~params:S.unit (Q.field id) ~where:Q.all
    ~sort:(Q.column (Q.table "elsewhere") "score" S.int64) ~tie:(Q.Key.identity id)
    ~direction:K.Ascending ~size:2);
  invalid (fun () -> K.select ~params:S.unit (Q.field (Q.column tab "wide" (S.text ~max_bytes:65536 ())))
    ~where:Q.all ~sort:score ~tie:(Q.Key.identity id) ~direction:K.Ascending ~size:3);
  get (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun pool ->
    let page ?after layout owner = P.use pool (fun session -> P.page ?after session layout owner) in
    let navigate ?cursor layout owner = P.use pool (fun s -> P.navigate ?cursor s layout owner) in
    List.iter (fun (layout,front,middle,last) ->
      let first = get (navigate layout 7L) in
      assert (first.rows = front && first.previous = None);
      let second = get (navigate ~cursor:(Option.get first.following) layout 7L) in
      assert (second.rows = middle);
      let tail = get (navigate ~cursor:(Option.get second.following) layout 7L) in
      assert (tail.rows = last && tail.following = None);
      let back = get (navigate ~cursor:(Option.get tail.previous) layout 7L) in
      assert (back.rows = middle);
      assert ((get (navigate ~cursor:(Option.get back.following) layout 7L)).rows = last);
      let home = get (navigate ~cursor:(Option.get back.previous) layout 7L) in
      assert (home.rows = front && home.previous = None);
      assert (navigate ~cursor:(Option.get tail.previous) layout 8L = Error Error.Invalid_data))
      [ascending,[1L;2L],[3L;4L],[5L]; descending,[5L;4L],[3L;2L],[1L]];
    let empty = get (navigate ascending 99L) in
    assert (empty.rows=[] && empty.previous=None && empty.following=None);
    let visited = ref [] and queries = ref 0 in
    let walk ?after ~max_pages owner consume =
      K.iter_chunks ?after ~max_pages
        ~fetch:(fun after -> incr queries; page ?after ascending owner)
        ~f:(fun rows -> visited := rows :: !visited; consume ()) () in
    let proceed () = Ok `Continue in
    let reset () = visited := []; queries := 0 in
    assert (walk ~max_pages:0 7L proceed = Error Error.Invalid_config);
    assert (walk ~max_pages:65 7L proceed = Error Error.Invalid_config);
    assert (!queries = 0 && !visited = []);
    let next = Option.get (get (walk ~max_pages:2 7L proceed)) in
    assert (!queries = 2 && List.rev !visited = [[1L;2L];[3L;4L]]);
    reset ();
    assert (walk ~after:next ~max_pages:2 8L proceed = Error Error.Invalid_data);
    assert (!visited = []);
    reset ();
    assert (get (walk ~after:next ~max_pages:2 7L proceed) = None);
    assert (!queries = 1 && !visited = [[5L]]);
    reset ();
    let stopped = Option.get (get (walk ~max_pages:64 7L (fun () -> Ok `Stop))) in
    assert (!queries = 1 && !visited = [[1L;2L]]);
    reset ();
    assert (walk ~after:stopped ~max_pages:64 7L (fun () -> Error Error.Conflict) = Error Error.Conflict);
    assert (!queries = 1 && !visited = [[3L;4L]]);
    reset ();
    assert (get (walk ~max_pages:64 99L proceed) = None);
    assert (!queries = 1 && !visited = []);
    let first = get (page ascending 7L) in
    assert (first.items = [1L;2L]);
    let cursor = Option.get first.next in
    let closed = get (P.use pool (fun session -> Ok session)) in
    assert (P.page ~after:cursor closed descending 7L = Error Error.Closed);
    let expired_work = get (P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
      P.Work.with_access ~pool work (fun access ->
        let follow = get (P.Work.page ~after:cursor access ascending 7L) in
        assert (follow.items = [3L;4L]); Ok access))) in
    assert (P.Work.page ~after:cursor expired_work descending 7L = Error Error.Closed);
    let singles = layout ~size:1 K.Ascending in
    let single = get (navigate singles 7L) in
    let before_two = Option.get (get (navigate ~cursor:(Option.get single.following) singles 7L)).previous in
    assert (P.Work.navigate ~cursor:before_two expired_work singles 7L = Error Error.Closed);
    assert (navigate ~cursor:before_two ascending 7L = Error Error.Invalid_data);
    let other_db = get (P.Config.runtime ~uri:(Sys.getenv "PAGE_OTHER_URI") ()) in
    get (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) other_db (fun other ->
      assert ((get (P.use other (fun s -> P.page s ascending 7L))).items = first.items);
      assert (P.use other (fun s -> P.page ~after:cursor s ascending 7L) = Error Error.Invalid_data);
      assert (P.use other (fun s -> P.navigate ~cursor:before_two s singles 7L) = Error Error.Invalid_data);
      Ok ()));
    assert (page ~after:cursor descending 7L = Error Error.Invalid_data);
    assert (page ~after:cursor ascending 8L = Error Error.Invalid_data);
    assert ((get (page ascending 99L)).items = []);
    let reverse = get (page descending 7L) in
    assert (reverse.items = [5L;4L]);
    assert ((get (page ~after:(Option.get reverse.next) descending 7L)).items = [3L;2L]);
    let change = Q.delete tab ~params:n ~where:(Q.equal id (Q.param S.int64)) in
    let insert = Q.insert tab ~params:(S.pair n (S.pair n n))
      [Q.set id (Q.left (Q.param S.int64)); Q.set owner (Q.right n (Q.left (Q.param S.int64)));
       Q.set score (Q.right n (Q.right n (Q.param S.int64)))] ~returning:(Q.field id) in
    let aborted = P.use pool (fun session -> P.transaction_at Repeatable_read session (fun () ->
      K.iter_chunks ~max_pages:2 ~fetch:(fun after -> P.page ?after session ascending 7L)
        ~f:(fun ids ->
          match ids with
          | first_id :: _ ->
              assert (get (P.exec session change first_id) = 1);
              Error Error.Conflict
          | [] -> failwith "empty callback") ())) in
    assert (aborted = Error Error.Conflict);
    assert ((get (page ascending 7L)).items = [1L;2L]);
    get (P.use pool (fun writer ->
      assert (get (P.exec writer change 2L) = 1);
      assert (get (P.find writer insert (7L,(7L,0L))) = 7L);
      assert (get (P.find writer insert (8L,(7L,2L))) = 8L);
      Ok ()));
    let before_deleted = get (navigate ~cursor:before_two singles 7L) in
    assert (before_deleted.rows = [1L]);
    assert ((get (navigate ~cursor:(Option.get before_deleted.previous) singles 7L)).rows = [7L]);
    let second = get (page ~after:cursor ascending 7L) in
    assert (second.items = [3L;4L]);
    let third = get (page ~after:(Option.get second.next) ascending 7L) in
    assert (third.items = [8L;5L] && third.next = None);
    let saved = Option.get second.next in
    get (P.use pool (fun w -> assert (get (P.exec w change 8L) = 1);
      assert (get (P.exec w change 5L) = 1); Ok ()));
    let empty = get (page ~after:saved ascending 7L) in
    assert (empty.items = [] && empty.next = None);
    let router = P.Read_router.create ~primary:pool ~standby:pool in
    let routed = get (P.Read_router.page router ascending 7L) in
    assert (routed.items = [7L;1L]);
    assert (P.Read_router.page ~after:cursor router ascending 7L = Error Error.Invalid_data);
    let other_router = P.Read_router.create ~primary:pool ~standby:pool in
    assert (P.Read_router.page ~after:(Option.get routed.next) other_router ascending 7L = Error Error.Invalid_data);
    assert (P.Read_router.page ~consistency:May_lag router ascending 7L = Error Error.Invalid_config);
    get (P.use pool (fun reader -> P.transaction_at Repeatable_read reader (fun () ->
      let before = get (P.page reader ascending 7L) in
      get (P.use pool (fun writer -> Result.map ignore (P.find writer insert (9L,(7L,1L)))));
      let following = get (P.page ~after:(Option.get before.next) reader ascending 7L) in
      assert (following.items = [3L;4L] && following.next = None);
      Ok ())));
    let current = get (page ~after:(Option.get (get (page ascending 7L)).next) ascending 7L) in
    assert (current.items = [3L;9L]);
    Ok ()));
  print_endline "Verified typed keyset ordering, bounded chunk traversal, stop/resume, callback rollback, cursor scope and fresh routing."
