module Http = Framework_http.Http

let method_name : Http.meth -> string = function Get -> "GET" | Head -> "HEAD" | Post -> "POST"

let access_fields : Http.access -> string * string * string = function
  | Public reason -> "public", "reason", reason
  | Protected policy -> "protected", "policy", policy

let numbered_parameter (p : Http.integer_parameter) : Yojson.Basic.t =
  `Assoc ["type", `String "integer"; "required", `Bool false;
          "minimum", `Int p.minimum; "maximum", `Int p.maximum; "default", `Int p.default]

let numbered_query (query : Http.numbered_query) : Yojson.Basic.t =
  `Assoc ["kind", `String "numbered_page"; "encoding", `String "canonical_unsigned_decimal";
          "unknown_parameters", `String "reject"; "duplicate_parameters", `String "reject";
          "parameters", `Assoc ["page", numbered_parameter query.page; "per_page", numbered_parameter query.per_page]]

let cursor_query = `Assoc [
  "kind", `String "keyset_cursor"; "encoding", `String "canonical_unpadded_base64url";
  "unknown_parameters", `String "reject"; "duplicate_parameters", `String "reject";
  "parameters", `Assoc ["cursor", `Assoc ["type", `String "string"; "required", `Bool false;
    "min_bytes", `Int 2; "max_bytes", `Int Framework_core.Cursor_token.max_bytes]]]

let json_api_fields (query : Framework_core.Json_api.query_contract) =
  let strings names = `List (List.map (fun name -> `String name) names) in
  [
    "encoding", `String "percent_encoded";
    "unknown_parameters", `String "reject"; "duplicate_parameters", `String "reject";
    "max_bytes", `Int Framework_core.Json_api.query_max_bytes;
    "primary_type", `String query.primary_type;
    "fields", `List (List.map (fun (type_, names) ->
      `Assoc ["type", `String type_; "names", strings names]) query.fields_by_type);
    "includes", strings query.include_names]

let json_api_query query = `Assoc (("kind", `String "json_api") :: json_api_fields query)

let paged_json_api_query (numbered : Http.numbered_query) query =
  `Assoc (["kind", `String "json_api_numbered_page"] @ json_api_fields query @ [
    "max_link_bytes", `Int Framework_core.Json_api.Paged.max_url_bytes;
    "page_encoding", `String "canonical_unsigned_decimal";
    "parameters", `Assoc ["page[number]", numbered_parameter numbered.page;
                          "page[size]", numbered_parameter numbered.per_page]])

type manifest_versions = { routes : int; inspect : int }

let has_nested_includes entries =
  List.exists (fun (entry : Http.manifest_entry) ->
    Option.fold ~none:false ~some:(fun (query : Framework_core.Json_api.query_contract) ->
      List.exists (fun path -> String.contains path '.') query.include_names) entry.json_api_query) entries

let has_slug entries =
  List.exists (fun (entry : Http.manifest_entry) -> Option.is_some entry.slug_parameter) entries

let has_language entries =
  List.exists (fun (entry : Http.manifest_entry) -> entry.language_preferences) entries

let has_paged_json_api entries =
  List.exists (fun (entry : Http.manifest_entry) ->
    Option.is_some entry.numbered_query && Option.is_some entry.json_api_query) entries

let has_rate_limit entries =
  List.exists (fun (entry : Http.manifest_entry) -> Option.is_some entry.rate_limit) entries

let has_account_rate_limit entries =
  List.exists (fun (entry : Http.manifest_entry) -> match entry.rate_limit with
    | Some {key=Verified_account;_} -> true
    | _ -> false) entries

let has_tenant_rate_limit entries =
  List.exists (fun (entry : Http.manifest_entry) -> match entry.rate_limit with
    | Some {key=Verified_tenant;_} -> true
    | _ -> false) entries

let manifest_versions entries =
  let protected_query (entry : Http.manifest_entry) = match entry.access with
    | Protected _ -> Option.is_some entry.json_api_query
    | Public _ -> false in
  let public_head (entry : Http.manifest_entry) = match entry.meth, entry.access with
    | Head, Public _ -> true
    | _ -> false in
  if has_tenant_rate_limit entries then {routes=15; inspect=28}
  else if has_account_rate_limit entries then {routes=14; inspect=27}
  else if has_rate_limit entries then {routes=13; inspect=22}
  else if has_paged_json_api entries then {routes=12; inspect=21}
  else if has_language entries then {routes=11; inspect=20}
  else if has_slug entries then {routes=10; inspect=15}
  else if has_nested_includes entries then {routes=9; inspect=14}
  else if List.exists (fun (entry : Http.manifest_entry) -> Option.is_some entry.path_parameter) entries
  then {routes=8; inspect=13}
  else if List.exists protected_query entries then {routes=7; inspect=10}
  else if List.exists (fun (entry : Http.manifest_entry) -> Option.is_some entry.json_api_query) entries
  then {routes=6; inspect=8}
  else if List.exists public_head entries then {routes=5; inspect=7}
  else if List.exists (fun (entry : Http.manifest_entry) -> entry.cursor_query) entries
  then {routes=4; inspect=6}
  else {routes=3; inspect=5}

let language_preferences =
  let module L = Framework_core.Language_preferences in
  `Assoc [
    "header", `String "accept-language";
    "max_bytes", `Int L.max_bytes;
    "max_ranges", `Int L.max_ranges;
    "field_occurrences", `String "combine_in_order";
    "invalid_ranges", `String "ignore";
    "duplicate_ranges", `String "highest_quality_zero_excludes";
    "over_limit", `String "ignore_header"
  ]

let route_entry (entry : Http.manifest_entry) : Yojson.Basic.t =
  let kind, key, detail = access_fields entry.access in
  let query = match entry.json_api_query, entry.numbered_query with
    | Some q, Some numbered -> ["query", paged_json_api_query numbered q]
    | Some q, None -> ["query", json_api_query q]
    | None, Some q -> ["query", numbered_query q]
    | None, None when entry.cursor_query -> ["query", cursor_query]
    | None, None -> [] in
  let parameter name encoding max_bytes = ["path_parameter", `Assoc [
    "name", `String name; "encoding", `String encoding; "max_bytes", `Int max_bytes]] in
  let path_parameter = match entry.path_parameter, entry.slug_parameter with
    | _, Some name -> parameter name "canonical_lowercase_ascii_slug" Http.Slug.max_bytes
    | Some name, None -> parameter name "canonical_positive_int64_decimal" Http.Numeric_id.max_bytes
    | None, None -> [] in
  let preferences =
    if entry.language_preferences then ["language_preferences", language_preferences] else [] in
  let rate_limit = match entry.rate_limit with
    | None -> []
    | Some rule ->
        let key = match rule.key with Direct_ipv4 -> "direct_ipv4"
          | Verified_account -> "verified_account" | Verified_tenant -> "verified_tenant" in
        ["rate_limit", `Assoc [
        "policy", `String rule.policy; "backend", `String "postgresql"; "key", `String key;
        "window_seconds", `Int rule.window_seconds; "limit", `Int rule.limit;
        "on_unavailable", `Int 503; "on_exhausted", `Int 429
      ]] in
  `Assoc (["name", `String entry.name; "method", `String (method_name entry.meth);
          "path", `String entry.path;
          "access", `Assoc ["kind", `String kind; key, `String detail];
          "csrf", `String (match entry.csrf with Safe_method -> "safe_method" | Required -> "required")] @ query @ path_parameter @ preferences @ rate_limit)

let starter_version ~baseline entries =
  if has_tenant_rate_limit entries then max baseline 28
  else if has_account_rate_limit entries then max baseline 27
  else if has_rate_limit entries then max baseline 22
  else if has_paged_json_api entries then max baseline 21
  else if has_language entries then 20
  else if has_slug entries then 15
  else if has_nested_includes entries then 14
  else if List.exists (fun (entry : Http.manifest_entry) -> Option.is_some entry.json_api_query) entries
  then 13
  else max baseline (manifest_versions entries).inspect
