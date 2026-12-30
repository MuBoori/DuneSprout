open Framework_db
module Q = Query
module F = Q.Full_text
module S = Sql_type
module P = Postgres

let docs = Q.table "search_articles"
let id = Q.column docs "id" S.int64
let body = Q.column docs "body" (S.option (S.text ~max_bytes:512 ()))
let terms = S.text ~max_bytes:128 ()
let english = F.optional ~config:English body
let simple = F.optional ~config:Simple body
let index = Schema.Full_text_index.make ~name:"articles_body_search" english
let search source mode =
  Q.select docs ~params:(S.scalar terms) (Q.field id)
    ~where:(F.matches source ~mode (Q.param terms)) ~order_by:[Q.asc id] ~limit:10

let () = match Sys.argv.(1) with
  | "ddl" -> print_endline (Schema.sql (Schema.Full_text_index.add index))
  | "drop" -> print_endline (Schema.sql (Schema.Full_text_index.drop index))
  | "plan" -> print_endline (Q.sql (search english All_words))
  | "run" ->
      (match F.matches english ~mode:All_words (Q.param (S.text ~max_bytes:257 ())) with
       | _ -> failwith "accepted an oversized term declaration" | exception Invalid_argument _ -> ());
      let foreign = Q.table "other_articles" in
      let foreign_body = F.required ~config:Simple (Q.column foreign "body" terms) in
      (match search foreign_body All_words with
       | _ -> failwith "accepted a foreign source" | exception Invalid_argument _ -> ());
      Eio_main.run (fun env ->
      let cfg = Result.get_ok (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
      Result.get_ok (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun pool -> P.use pool (fun session ->
        let find source mode text = P.collect session (search source mode) text in
        assert (find english All_words "running foxes" = Ok [1L;2L;3L]);
        assert (find english Phrase "running foxes" = Ok [1L]);
        assert (find simple All_words "running foxes" = Ok [1L]);
        assert (find english All_words "the" = Ok []);
        assert (find english All_words "foxes | missingword" = Ok []);
        assert (find english All_words (String.make 129 'x') = Error Error.Invalid_data);
        Ok ()))))
  | _ -> invalid_arg "unknown fixture operation"
