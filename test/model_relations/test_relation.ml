open Framework_db
module R = Relation
type author
type book
let authors = Query.table "model_authors"
let books = Query.table "model_books"
let key table = Query.Key.identity (Query.column table "id" Sql_type.int64)
let author : author R.model = R.public (key authors)
let book : book R.model = R.public (key books)
let owner = R.required ~name:"books_author" ~child:book (Query.column books "author_id" Sql_type.int64) ~parent:author
let all = R.has_many owner ~limit:3 (Query.field (Query.column books "id" Sql_type.int64))
let () = ignore all; assert (R.id (R.key author 1L)=1L)


let () =
  let invalid f = match f () with exception Invalid_argument _ -> () | _ -> assert false in
  let selection = Query.field (Query.column authors "id" Sql_type.int64) in
  let field = Query.column books "author_id" Sql_type.int64 in
  let scalar = Sql_type.scalar Sql_type.int64 in
  let filter = Query.equal field (Query.param Sql_type.int64) in
  ignore (R.where_has owner ~params:scalar selection ~where:Query.all ~child_where:filter ~limit:10);
  invalid (fun () -> R.where_has owner ~params:scalar selection ~where:Query.all
    ~child_where:(Query.equal (Query.column authors "id" Sql_type.int64) (Query.param Sql_type.int64)) ~limit:10);
  invalid (fun () -> R.where_doesnt_have owner ~params:scalar (Query.field field)
    ~where:Query.all ~child_where:filter ~limit:10);
  invalid (fun () -> R.where_has owner ~params:Sql_type.unit selection
    ~where:Query.all ~child_where:Query.all ~limit:1001);
  List.iter (fun count ->
    invalid (fun () -> R.where_has_count ~comparison:`Ge ~count owner ~params:scalar selection
      ~where:Query.all ~child_where:filter ~limit:10)) [-1;1001]
