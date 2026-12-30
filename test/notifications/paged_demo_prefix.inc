module Demo_cli = struct
  include Demo_cli

  module Demo_routes = struct
    include Demo_routes

    let create ?recent ?live ?notices ?locale () =
      create ?recent ~paged_notices:true ?live ?notices ?locale ()
  end
end

let () =
  if Sys.argv = [|Sys.argv.(0); "--fixture-inbox-page-link"|] then (
    let registry = Result.get_ok (Demo_cli.Demo_routes.create ()) in
    let link size = Framework_http.Http.url_for_paged_json_api_get registry
        ~name:"accounts.inbox.paged_resources" ~page:1 ~per_page:size in
    assert (link 17 = None);
    print_endline (Framework_core.Safe_url.to_string (Option.get (link 16)));
    exit 0)
