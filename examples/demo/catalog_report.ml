module Db = Framework_db
module Catalog = Db.Postgres.Catalog

let tables ?after session =
  let name identifier = `String (Db.Identifier.name identifier) in
  Result.map (fun (page : Catalog.table_page) ->
    `Assoc ["schema", `String "public"; "tables", `List (List.map name page.tables);
            "next_after", Option.fold ~none:`Null ~some:name page.next_after])
    (Catalog.tables ?after session)

let column (c : Catalog.column) =
  `Assoc ["name", `String c.name; "type_schema", `String c.type_schema;
          "type", `String c.type_name; "column_not_null", `Bool c.column_not_null]

let columns table session =
  Result.map (fun columns ->
    `Assoc ["schema", `String "public"; "table", `String (Db.Identifier.name table);
            "columns", `List (List.map column columns)])
    (Catalog.columns session table)

let presence table index session =
  Result.map (fun present -> `Assoc ["present", `Bool present])
    (Catalog.has_index session table index)

let column_page table ?after session =
  Result.map (fun (page : Catalog.column_page) ->
    `Assoc ["schema", `String "public"; "table", `String (Db.Identifier.name table);
            "columns", `List (List.map column page.columns);
            "next_after", Option.fold ~none:`Null
              ~some:(fun cursor -> `String (Catalog.Column_cursor.to_string cursor)) page.next_column])
    (Catalog.columns_page ?after session table)

let index_page table ?after session =
  let entry (index : Catalog.index_info) =
    `Assoc ["name", `String index.index_name; "unique", `Bool index.is_unique;
            "primary", `Bool index.is_primary] in
  Result.map (fun (page : Catalog.index_page) ->
    `Assoc ["schema", `String "public"; "table", `String (Db.Identifier.name table);
            "indexes", `List (List.map entry page.indexes);
            "next_after", Option.fold ~none:`Null
              ~some:(fun cursor -> `String (Catalog.Index_cursor.to_string cursor)) page.next_index])
    (Catalog.indexes_page ?after session table)
