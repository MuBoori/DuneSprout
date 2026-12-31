type denial = Forbidden | Invalid_input | Invalid_json_api_query
  | Rate_limited of Reply.retry_after | Unavailable
type frame = Scope.t -> (unit -> Reply.t) -> Reply.t
type catalog = {
  serves : Declaration.browser_role;
  uses : Declaration.browser_destination list;
  multipart : Framework_core.Multipart.policy option;
}
type binding = Ordinary | Signed | Browser of frame * catalog option
type ('g,'i) declaration =
  | Exact of ('g,'i) Declaration.t
  | Terminal : ('access,'g,'i) Declaration.terminal -> ('g,'i) declaration
type ('g,'i) endpoint = {
  owner : Domain.id;
  binding : binding;
  declaration : ('g,'i) declaration;
  prepare : Scope.t -> Ingress.t -> ('g * 'i, denial) result;
}
type route = Route : Domain.id * ('g,'i) endpoint * (Scope.t -> 'g -> 'i -> Reply.t) -> route
module Index = Map.Make (String)
type link =
  | Static : ('guard,'input) Declaration.t -> link
  | Numeric_link of (Declaration.Numeric_id.t -> Framework_core.Safe_url.t)
  | Slug_link of (Declaration.Slug.t -> Framework_core.Safe_url.t)
  | Unlinked
type t = { owner : Domain.id; paths : route list Index.t; terminals : route Index.t; names : link Index.t }
type ('g,'i) parameter_endpoint = Bound_parameter :
  ('g,'i) endpoint * ('access,'g,'i) Declaration.terminal -> ('g,'i) parameter_endpoint
type 'g numeric_endpoint = ('g,Declaration.Numeric_id.t) parameter_endpoint
type 'g slug_endpoint = ('g,Declaration.Slug.t) parameter_endpoint

let declared : type g i. (g,i) declaration -> Declaration.entry = function
  | Exact declaration -> Declaration.entry declaration
  | Terminal declaration -> Declaration.terminal_entry declaration

let endpoint_url : type g i. (g,i) endpoint -> Framework_core.Safe_url.t = fun endpoint ->
  match endpoint.declaration with
  | Exact declaration -> Declaration.url declaration
  | Terminal _ -> invalid_arg "terminal endpoint requires a path parameter"

let numbered_query endpoint = (declared endpoint.declaration).numbered_query

let protected_query declaration =
  let entry = declared declaration in
  match entry.access with Protected _ -> Option.is_some entry.json_api_query | Public _ -> false

let bind declaration ~prepare =
  if protected_query (Exact declaration) then invalid_arg "protected query requires linked browser binding";
  (match (Declaration.entry declaration).meth with
   | Declaration.Get | Head -> ()
   | Post -> invalid_arg "POST requires linked browser binding");
  {owner = Domain.self (); binding = Ordinary; declaration = Exact declaration; prepare}

(* Both signed policies are reserved for the signed binding. *)
let signed_access = function
  | Declaration.Protected ("signed_url" | "signed_url_once") -> true
  | Protected _ | Public _ -> false

let bind_signed declaration ~prepare =
  let entry = Declaration.entry declaration in
  match entry.meth with
  | Declaration.Get when signed_access entry.access ->
      {owner = Domain.self (); binding = Signed; declaration = Exact declaration; prepare}
  | _ -> invalid_arg "signed binding requires a signed GET declaration"

let bind_browser declaration ~with_frame ~prepare =
  if protected_query (Exact declaration) then invalid_arg "protected query requires linked browser binding";
  (match (Declaration.entry declaration).meth with
   | Declaration.Get -> ()
   | Head | Post -> invalid_arg "browser binding requires GET");
  {owner = Domain.self (); binding = Browser (with_frame, None); declaration = Exact declaration; prepare}

let bind_linked declaration ~serves ~uses ~multipart ~with_frame ~prepare =
  let json_api = Option.is_some (Declaration.entry declaration).json_api_query in
  let prepare scope ingress = Ingress.with_browser_input ~json_api scope ingress (prepare scope) in
  {owner = Domain.self (); binding = Browser (with_frame, Some {serves; uses; multipart}); declaration = Exact declaration; prepare}

let bind_linked_browser declaration ~serves ~uses ~with_frame ~prepare =
  bind_linked declaration ~serves ~uses ~multipart:None ~with_frame ~prepare

let bind_linked_multipart declaration ~policy ~uses ~with_frame ~prepare =
  let entry = Declaration.entry declaration in
  (match entry.meth, entry.access with
   | Declaration.Post, Protected _ -> ()
   | _ -> invalid_arg "multipart binding requires an exact protected POST");
  bind_linked declaration ~serves:Action_post ~uses ~multipart:(Some policy) ~with_frame ~prepare

let bind_terminal declaration binding prepare =
  let prepare scope ingress =
    let raw = Ingress.target ingress in
    let path = match binding, String.index_opt raw '?' with
      | Signed, Some index -> String.sub raw 0 index
      | _ -> raw in
    match Declaration.terminal_value declaration path with
    | Some value -> Result.map (fun guard -> guard, value) (prepare scope ingress value)
    | None -> Error Invalid_input in
  Bound_parameter ({owner = Domain.self (); binding; declaration = Terminal declaration; prepare}, declaration)

let bind_signed_terminal declaration ~prepare =
  if signed_access (Declaration.terminal_entry declaration).access then
      let Bound_parameter (endpoint,_) = bind_terminal declaration Signed prepare in
      endpoint
  else invalid_arg "signed binding requires a signed terminal declaration"

let bind_public declaration =
  bind_terminal declaration Ordinary (fun _ _ _ -> Ok ())

let bind_protected_browser declaration ~with_frame ~prepare =
  let admit scope ingress value =
    Ingress.with_browser_input scope ingress (fun input -> prepare scope input value) in
  bind_terminal declaration (Browser (with_frame, None)) admit

let bind_public_numeric declaration = bind_public declaration
let bind_protected_numeric_browser declaration = bind_protected_browser declaration
let bind_public_slug declaration = bind_public declaration
let bind_protected_slug_browser declaration = bind_protected_browser declaration

let parameter_link (Bound_parameter (_, declaration)) = Declaration.terminal_url declaration
let numeric_link endpoint = parameter_link endpoint
let slug_link endpoint = parameter_link endpoint

let route_with_scope endpoint handler = Route (Domain.self (), endpoint, handler)
let route endpoint handler = route_with_scope endpoint (fun _ -> handler)
let route_parameter_with_scope (Bound_parameter (endpoint, _)) handler = route_with_scope endpoint handler
let route_numeric_with_scope endpoint = route_parameter_with_scope endpoint
let route_slug_with_scope endpoint = route_parameter_with_scope endpoint
let route_numeric endpoint handler = route_numeric_with_scope endpoint (fun _ -> handler)
let route_slug endpoint handler = route_slug_with_scope endpoint (fun _ -> handler)
let entry (Route (_, endpoint, _)) = declared endpoint.declaration

let role_method = function
  | Declaration.Redirect_get -> Declaration.Get
  | Login_post | Edit_post | Action_post -> Post

let valid_catalog paths =
  let target_exists destination =
    match Index.find_opt (Declaration.browser_path destination) paths with
    | None -> false
    | Some bucket -> List.exists (fun (Route (_, endpoint, _)) ->
        let declared = declared endpoint.declaration in
        match endpoint.binding with
        | Browser (_, Some {serves; _}) ->
            serves = Declaration.browser_role destination && declared.meth = role_method serves &&
            declared.name = Declaration.browser_name destination
        | Ordinary | Signed | Browser (_, None) -> false) bucket in
  Index.for_all (fun _ -> List.for_all (fun (Route (_, endpoint, _)) ->
    match endpoint.binding with
    | Ordinary | Signed | Browser (_, None) -> true
    | Browser (_, Some {serves; uses; _}) ->
        (declared endpoint.declaration).meth = role_method serves &&
        List.for_all target_exists uses)) paths

let match_terminal terminals path =
  let ( let* ) = Option.bind in
  let* prefix, value = Declaration.terminal_parts path in
  let* (Route (_, endpoint, _) as route) = Index.find_opt prefix terminals in
  match endpoint.declaration with
  | Exact _ -> None
  | Terminal declaration ->
      if Option.is_some (Declaration.terminal_parse declaration value) then Some route else None

let terminal_link : type value. ('a,'g,value) Declaration.terminal -> link = fun declaration ->
  match Declaration.terminal_segment declaration with
  | Numeric -> Numeric_link (Declaration.terminal_url declaration)
  | Slug -> Slug_link (Declaration.terminal_url declaration)

let create routes =
  let rec within_limit left = function
    | [] -> true
    | _ :: tail -> left > 0 && within_limit (left - 1) tail in
  let rec register names paths terminals = function
    | [] -> if valid_catalog paths then Ok {owner = Domain.self (); paths; terminals; names} else Error Declaration.Invalid_declaration
    | (Route (_, endpoint, _) as route) :: tail ->
        let e = declared endpoint.declaration in
        let duplicate = Error Declaration.Duplicate_declaration in
        let signed = match endpoint.binding with Signed -> true | Ordinary | Browser _ -> false in
        if signed <> signed_access e.access then Error Declaration.Invalid_declaration
        else if Index.mem e.name names then duplicate
        else match endpoint.declaration with
        | Exact declaration ->
            let bucket = Option.value ~default:[] (Index.find_opt e.path paths) in
            if Option.is_some (match_terminal terminals e.path) ||
               List.exists (fun r -> (entry r).meth = e.meth) bucket then duplicate
            else
              let ordered = List.sort (fun a b -> compare (entry a).meth (entry b).meth) (route :: bucket) in
              let link = match e.meth,endpoint.binding with
                | Get, (Ordinary | Browser _) -> Static declaration
                | _ -> Unlinked in
              register (Index.add e.name link names) (Index.add e.path ordered paths) terminals tail
        | Terminal declaration ->
            let prefix = Declaration.terminal_prefix declaration in
            let overlaps = Index.exists (fun path _ ->
              Option.is_some (Declaration.terminal_value declaration path)) paths in
            if overlaps || Index.mem prefix terminals then duplicate
            else
              let link = match endpoint.binding with
                | Signed -> Unlinked
                | Ordinary | Browser _ -> terminal_link declaration in
              register (Index.add e.name link names) paths (Index.add prefix route terminals) tail in
  if within_limit 256 routes then register Index.empty Index.empty Index.empty routes
  else Error Declaration.Too_many_routes

let owned_here registry =
  let here = Domain.self () in
  let local (Route (owner, endpoint, _)) = owner = here && endpoint.owner = here in
  registry.owner = here &&
  Index.for_all (fun _ -> List.for_all local) registry.paths &&
  Index.for_all (fun _ -> local) registry.terminals

let url_for_get app ~name = match Index.find_opt name app.names with
  | Some (Static declaration) -> Some (Declaration.url declaration)
  | _ -> None

let numbered_base app ~name = match Index.find_opt name app.names with
  | Some (Static declaration) when Option.is_none (Declaration.entry declaration).json_api_query ->
      Option.map (fun query -> Declaration.url declaration, query) (Declaration.entry declaration).numbered_query
  | _ -> None

let cursor_base app ~name = match Index.find_opt name app.names with
  | Some (Static declaration) when (Declaration.entry declaration).cursor_query -> Some (Declaration.url declaration)
  | _ -> None

let url_for_paged_json_api_get app ~name ~page ~per_page = match Index.find_opt name app.names with
  | Some (Static declaration) -> Declaration.json_api_page_link declaration ~page ~per_page
  | _ -> None

let url_for_numeric_get app ~name id = match Index.find_opt name app.names with
  | Some (Numeric_link render) -> Some (render id)
  | _ -> None

let url_for_slug_get app ~name value = match Index.find_opt name app.names with
  | Some (Slug_link render) -> Some (render value)
  | _ -> None

let entries app =
  let exact = Index.bindings app.paths |> List.concat_map (fun (_, routes) -> List.map entry routes) in
  let terminals = Index.bindings app.terminals |> List.map (fun (_, route) -> entry route) in
  List.sort (fun a b -> compare (a.Declaration.path, a.meth) (b.Declaration.path, b.meth)) (exact @ terminals)

let ordinary_public_reads app =
  let allowed (Route (_, endpoint, _)) =
    let declaration = declared endpoint.declaration in
    match endpoint.binding, declaration.access, declaration.meth with
    | Ordinary, Public _, (Get | Head) -> true
    | _ -> false in
  Index.for_all (fun _ -> List.for_all allowed) app.paths
  && Index.for_all (fun _ -> allowed) app.terminals

let multipart_policy app ~meth ~target =
  if meth <> "POST" then None else
  Option.bind (Index.find_opt target app.paths) (List.find_map (fun (Route (_, endpoint, _)) ->
    match endpoint.binding with
    | Browser (_, Some {multipart; _}) -> multipart
    | Ordinary | Signed | Browser (_, None) -> None))

let match_path registry path =
  match Index.find_opt path registry.paths with
  | Some routes -> Some routes
  | None -> Option.map (fun route -> [route]) (match_terminal registry.terminals path)

let target_path target =
  let path = match String.index_opt target '?' with
    | None -> target | Some index -> String.sub target 0 index in
  if target = "" || String.contains target '#' ||
     String.exists (fun c -> Char.code c <= 32 || Char.code c = 127) target ||
     String.contains path '%' || String.contains path '\\' ||
     not (String.starts_with ~prefix:"/" path) || String.starts_with ~prefix:"//" path
  then None else Some path

let prepared_reply handler = function
  | Error Forbidden -> Reply.text ~status:403 "Forbidden"
  | Error Invalid_input -> Reply.text ~status:422 "Invalid input"
  | Error Invalid_json_api_query -> Reply.invalid_json_api_query
  | Error (Rate_limited retry) -> Reply.rate_limited retry
  | Error Unavailable -> Reply.text ~status:503 "Service unavailable"
  | Ok (guard, input) -> handler guard input

let run_browser_frame scope with_frame prepare handler ingress =
  let active = ref true and used = ref false in
  let check_active () =
    Reply.check_browser_entry scope;
    if not !active then raise Scope.Invalid_scope in
  let run () =
    check_active ();
    if !used then raise Scope.Invalid_scope;
    used := true;
    let prepared = prepare scope ingress in
    check_active ();
    let reply = prepared_reply handler prepared in
    check_active ();
    reply in
  Fun.protect (fun () -> with_frame scope run) ~finally:(fun () -> active := false)

let handle_browser ~json_api scope with_frame prepare handler ingress =
  Reply.with_browser_entry ~json_api scope @@ fun () ->
  if Option.is_none (Ingress.admitted_listener scope ingress) ||
     (Ingress.meth ingress = "POST" && not (Ingress.matching_origin ingress)) then (
    ignore (Reply.stage_browser scope (fun _ -> Error Reply.Denied));
    prepared_reply handler (Error Forbidden))
  else run_browser_frame scope with_frame prepare handler ingress

let handle registry scope ingress =
  Scope.check_handling scope;
  let target = Ingress.target ingress in
  match target_path target with
  | None -> Reply.text ~status:400 "Invalid request target"
  | Some path ->
      match match_path registry path with
      | None -> Reply.text ~status:404 "Not found"
      | Some routes ->
          let meth = match Ingress.meth ingress with
            | "GET" -> Some Declaration.Get | "HEAD" -> Some Head | "POST" -> Some Post | _ -> None in
          match List.find_opt (fun route -> Some (entry route).meth = meth) routes with
          | None -> Reply.method_not_allowed (List.map (fun route -> (entry route).meth) routes)
          | Some (Route (_, endpoint, handler)) ->
              let needs_exact_target = match endpoint.declaration, endpoint.binding with
                | _, Signed -> false
                | Terminal _, _ -> true
                | Exact _, Browser _ -> not (protected_query endpoint.declaration)
                | Exact _, Ordinary -> false in
              let json_api = Option.is_some (declared endpoint.declaration).json_api_query in
              try match endpoint.binding with
              | _ when needs_exact_target && not (String.equal target path) ->
                  Reply.text ~status:400 "Invalid request target"
              | Browser (with_frame, _) ->
                  handle_browser ~json_api scope with_frame endpoint.prepare (handler scope) ingress
              | Signed ->
                  let checked guard input =
                    Scope.check_handling scope;
                    Reply.signed_response (handler scope guard input) in
                  prepared_reply checked (endpoint.prepare scope ingress)
              | Ordinary when json_api && not (Ingress.accepts_json_api ingress) -> Reply.not_acceptable
              | Ordinary ->
                  let checked guard input = Scope.check_handling scope; handler scope guard input in
                  let reply = prepared_reply checked (endpoint.prepare scope ingress) in
                  if json_api then Reply.vary_accept reply else reply
              with
              | Eio.Time.Timeout -> raise Eio.Time.Timeout
              | error ->
                  Http_error.propagate error;
                  Scope.mark_handler_failure scope;
                  Reply.internal_failure ~media:(Ingress.error_media ingress) ~trace:(Scope.current_trace ())
                  |> Reply.vary_accept
