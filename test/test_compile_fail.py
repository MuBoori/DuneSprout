import argparse
import pathlib
import subprocess
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument("--writer-fixture", type=pathlib.Path)
parser.add_argument("--role-cmi", action="append", type=pathlib.Path, default=[])
parser.add_argument("interfaces", nargs="+")
options = parser.parse_args()

includes = []
for value in options.interfaces:
    artifact = pathlib.Path(value).resolve()
    if not artifact.is_file():
        raise SystemExit(f"Required compiled interface is missing: {artifact}")
    includes.extend(["-H" if "internal.objs" in str(artifact) else "-I", str(artifact.parent)])

fixtures = [
    ("raw_redirect", 'let _ = H.Redirect.to_local "/settings"', "Safe_url.t"),
    ("unchecked_redirect_status", 'let redirect url = H.Redirect.to_local ~status:299 url', "Redirect.status"),
    ("raw_link", 'let link = Framework_view.View.a "/unsafe" ~label:"click"', "Safe_url.t"),
    ("raw_layout_slot", 'let bad = Framework_view.View.layout ~title:"T" ~header:["raw"] []', "block"),
    ("layout_missing_content", 'let bad = H.html (Framework_view.View.layout ~title:"T")', "document"),
    ("list_model", 'let bad = Framework_view.View.unordered_list ~item:(fun n -> [Framework_view.View.p [Framework_view.View.text (string_of_int n)]]) ["1"]', "int"),
    ("missing_view_component", 'let _ = Framework_view.View.checkbox', "Unbound value"),
    ("form_in_plain_html", 'let bad (form : Framework_view.View.Form.t) = H.html form', "document"),
    ("unchecked_form_field", 'let _ = Framework_view.View.Form.Hidden {name="_token"; value="fake"}', "private"),
    ("numbered_link_to_unit_get", "let bad (e : (unit,unit) H.endpoint) = H.page_link e ~page:2 ~per_page:10", "page_input"),
    ("raw_asset_reply", 'let _ = H.asset', "Unbound value H.asset"),
    ("asset_filesystem_owner", 'let _ = Framework_http_bootstrap.Assets.load', "Unbound module Framework_http_bootstrap"),
    ("raw_asset_entry", 'let page (url : string) = Framework_view.View.page ~title:"T" ~assets:url []', "Asset_manifest.entry"),
    ("raw_rich_text", 'let _ = Framework_view.View.Rich_text.V1.inline "<em>raw</em>"', "V1.t"),
    ("form_token_export", 'let _ = Framework_view.View.Form.csrf_value', "Unbound value"),
    ("forged_domain_issue", "module D = Framework_core.Domain_validation\n"
     'let _ : D.issue = {field="untrusted";code=D.Conflict;path=[]}', "private"),
    ("invalid_nesting", 'let nested = Framework_view.View.p [Framework_view.View.h1 []]', "inline"),
    ("request", "let read (r : H.request) = r.headers", "Unbound type constructor H.request"),
    ("dispatch", "let dispatch = H.dispatch", "Unbound value H.dispatch"),
    ("form", "let form = H.form", "Unbound value H.form"),
    ("server", "module S = Framework_http.Server", "Unbound module Framework_http.Server"),
    ("body", "let read (r : H.response) = r.body", "Unbound record field body"),
    ("pattern", "let read ({headers; _} : H.response) = headers", "Unbound record field headers"),
    ("html", 'let raw = H.html "plain string"', "document"),
    ("raw_json_api", 'let raw = H.json_api "{ }"', "Json_api.document"),
    ("nested_include_wrong_target", "module J = Framework_core.Json_api\n"
     'let authors = Result.get_ok (J.resource ~type_:"authors" ~id:Fun.id [])\n'
     'let member = J.include_to_many "writers" authors (fun (_ : unit) -> J.Many [1])', "string"),
    ("forge_json_api_query_contract", "module J = Framework_core.Json_api\n"
     'let _ : J.query_contract = {primary_type="posts";fields_by_type=[];include_names=["comments.author"]}', "private"),
    ("forge_response", "let fake : H.response = ()", "unit"),
    ("forge_endpoint", "let fake : (unit, unit) H.endpoint = ()", "unit"),
    ("forge_page_input", "let bad : H.page_input = {page=0; per_page=1000}", "private"),
    ("page_handler", 'let f path = H.route (Result.get_ok (H.public_paged_get ~name:"x" ~path '
     '~reason:"test" ~default_per_page:2)) (fun () () -> H.text "x")', "page_input"),
    ("reason", 'let f path = H.route (Result.get_ok (H.public_get ~name:"x" ~path))', "reason:string"),
    ("endpoint", "let r = H.route (fun () () -> H.text \"x\")", "function"),
    ("post", "let post = H.public_post", "Unbound value H.public_post"),
    ("forge_route_group", "let _ : H.Route_group.t = ()", "H.Route_group.t"),
    ("group_protected_post", "let _ = H.Route_group.protected_post", "Unbound value"),
    ("grouped_reason", 'let f group path = H.route (Result.get_ok (H.Route_group.public_get group ~name:"index" ~path))', "reason:string"),
    ("protected_post", "let post = H.protected_post", "Unbound value H.protected_post"),
    ("linked_binding", "let bind = H.bind_linked_browser", "Unbound value H.bind_linked_browser"),
    ("cookie_field", "let cookie = H.cookie_field", "Unbound value H.cookie_field"),
    ("retry_after", "let retry = H.retry_after", "Unbound value H.retry_after"),
    ("guard", "let p = H.Access.protected", "Unbound module H.Access"),
    ("wrong_guard", "let r (e : (int,string) H.endpoint) = H.route e (fun () s -> H.text s)", "unit"),
    ("wrong_input", "let r (e : (int,string) H.endpoint) = H.route e (fun _ () -> H.text \"x\")", "unit"),
    ("raw_input", "let r (e : (unit,unit) H.endpoint) = H.route e (fun () r -> H.text r.body)", "unit which is not a record type"),
    ("pool", "let pool = Framework_db.Postgres.with_pool", "Unbound module Framework_db"),
    ("wire", "let wire = H.wire", "Unbound value H.wire"),
]
ordinary_header = "module H = Framework_http.Http\n"
owner_header = ("module D = Framework_http_internal.Declaration\n"
                "module B = Framework_http_internal.Reply.Browser_output\n")


def compile_fixture(name, source, flags):
    with tempfile.TemporaryDirectory(prefix="framework-types-") as directory:
        path = pathlib.Path(directory) / (name + ".ml")
        path.write_text(source)
        return subprocess.run(["ocamlc", "-w", "+8+74", "-warn-error", "+8+74",
                               *flags, "-c", str(path)],
                              cwd=directory, capture_output=True, text=True)


def require_type_error(name, source, flags, *expected):
    result = compile_fixture(name, source, flags)
    diagnostic = result.stderr.partition("Error:")[2]
    if result.returncode == 0 or not all(fragment in diagnostic for fragment in expected):
        raise SystemExit(f"Expected a type rejection for {name}: {result.stderr}")


public_view = ('module V = Framework_view.View\n'
               'let navigation app = Option.map (fun url -> V.a url ~label:"Home") (H.url_for_get app ~name:"home")\n'
               'let doc () = V.page ~title:"Page" [V.p [V.text "ordinary"]]\n'
               'let html () = H.html (doc ())\nlet render () = V.render (doc ())')
fixtures.extend([
    ("browser_direct", "let read = Framework_http_internal.Reply.Browser_output.private_read",
     "Unbound module Framework_http_internal"),
    ("browser_alias", "module R = Framework_http_internal__Reply\nmodule B = R.Browser_output",
     "Unbound module Framework_http_internal__Reply"),
    ("browser_factory", "let make ~role ~name ~path = "
     "Framework_http_internal.Declaration.browser_destination ~role ~name ~path",
     "Unbound module Framework_http_internal"),
    ("install_browser", "let install = H.with_browser_request", "Unbound value H.with_browser_request"),
    ("enter_browser", "let enter = Framework_http_internal.Reply.with_browser_entry",
     "Unbound module Framework_http_internal"),
    ("stage_browser", "let stage = H.stage_browser", "Unbound value H.stage_browser"),
    ("raw_accept_transport", "let accept = Framework_http_internal.Ingress.accepts_json_api",
     "Unbound module Framework_http_internal"),
    ("public_negotiation_verdict", "let verdict = H.json_api_acceptable",
     "Unbound value H.json_api_acceptable"),
    ("public_browser", "module B = H.Browser_output", "Unbound module H.Browser_output"),
])

private_owners = [
    ("Browser_fixture_contract", "issue"),
    ("Browser_fixture_adapter", "issue"),
    ("Browser_fixture_bridge", "issue_plan"),
    ("Browser_fixture_root", "delivery"),
    ("Browser_writer_fixture", "issue"),
    ("Framework_crypto_bootstrap", "Provisioning.token_to_wire"),
    ("Framework_crypto_persistence", "Password.record_to_string"),
]
for module, value in private_owners:
    fixtures += [(module.lower() + "_direct", f"let denied = {module}.{value}", "Unbound module " + module),
                 (module.lower() + "_alias", f"module X = {module}\nlet denied = X.{value}",
                  "Unbound module " + module)]

for name, source, expected in fixtures:
    require_type_error(name, ordinary_header + source, includes, expected)
print(f"Verified {len(fixtures)} ordinary compile-time API rejections.")

# The separately reviewed owner invocation needs direct CMIs to discriminate roles.
# Every fixture is compiled only. None is linked or initialized.
owner_includes = ["-I" if flag == "-H" else flag for flag in includes]
controls = [
    ("ordinary_numbered_page", ordinary_header +
     'let reports path = H.route (Result.get_ok (H.public_paged_get ~name:"reports" ~path '
     '~reason:"test" ~default_per_page:20)) (fun () input -> H.text (string_of_int input.page))', includes),
    ("ordinary_view", ordinary_header + public_view, includes),
    ("browser_declaration", "module D = Framework_http_internal.Declaration\n"
     'let login () = D.browser_destination ~name:"fixture.login" ~role:D.Login_post '
     '~path:(Result.get_ok (Framework_core.Safe_url.of_string "/fixture/login"))', owner_includes),
    ("browser_output", owner_header + "let pair (s:B.session_value) (c:B.csrf_value) = B.pair s c",
     owner_includes),
]
errors = []
for name, source, flags in controls:
    result = compile_fixture(name, source, flags)
    if result.returncode:
        errors.append(f"{name}: {result.stderr}")
if errors:
    raise SystemExit("\n".join(errors))

# Each row compiles the same annotated inputs with a lawful and mixed-role use.
role_cases = [
    ("action_login", "(l:B.layout) (a:B.action_destination) (f:B.login_action)",
     "B.action_form l a", "B.action_form l f", "B.login_action", "B.action_destination"),
    ("pair_session", "(s:B.session_value) (c:B.csrf_value)", "B.pair s c", "B.pair c c",
     "B.csrf_value", "B.session_value"),
    ("pair_csrf", "(s:B.session_value) (c:B.csrf_value)", "B.pair s c", "B.pair s s",
     "B.session_value", "B.csrf_value"),
    ("read_form", "(r:B.read_document) (f:B.form_document)", "B.private_read r", "B.private_read f",
     "B.form_document", "B.read_document"),
    ("form_read", "(r:B.read_document) (f:B.form_document) (c:B.csrf_value)",
     "B.clean_form Ready f c", "B.clean_form Ready r c", "B.read_document", "B.form_document"),
    ("redirect_action", "(t:B.clean_target) (a:B.login_action)", "B.clean_redirect t",
     "B.clean_redirect a", "B.login_action", "B.clean_target"),
    ("login_target", "(l:B.layout) (t:B.clean_target) (a:B.login_action)", "B.login_form l a",
     "B.login_form l t", "B.clean_target", "B.login_action"),
    ("edit_login", "(l:B.layout) (e:B.edit_action) (a:B.login_action) (p:B.projection)",
     "B.edit_form l e p", "B.edit_form l a p", "B.login_action", "B.edit_action"),
]
for name, args, valid, invalid, actual, expected in role_cases:
    prefix = owner_header + f"let use {args} = "
    result = compile_fixture(name, prefix + valid, owner_includes)
    if result.returncode:
        raise SystemExit(f"Lawful {name} failed: {result.stderr}")
    require_type_error(name, prefix + invalid, owner_includes, actual, expected)
require_type_error("install_supplied_scope",
                   "module R = Framework_http_internal.Reply\n"
                   "let install (s:Framework_http_internal.Scope.t) = R.with_browser_request s",
                   owner_includes, "Scope.t", "->")
require_type_error("private_serializer", "let emit = Framework_http_internal.Reply._render_browser",
                   owner_includes, "Unbound value")
require_type_error("profile_is_not_origin", "module O = Framework_http_internal.Browser_origin\n"
                   "let origin : O.t = O.Protected", owner_includes, "O.t")
require_type_error("string_is_not_origin", "module O = Framework_http_internal.Browser_origin\n"
                   'let origin : O.t = "https://example.invalid"', owner_includes, "string", "O.t")
require_type_error("unchecked_retry", "module R = Framework_http_internal.Reply\n"
                   "let deny = R.Rate_limited 0", owner_includes, "int", "R.retry_after")
print(f"Verified public View/Http and restricted declaration/output, "
      f"{len(role_cases)} paired owner role checks and private serializer visibility.")

if options.writer_fixture is not None:
    fixture = options.writer_fixture.resolve(strict=True)
    fixture_flags = [*owner_includes, "-I", str(fixture.parent)]
    fixed = "let select () : Framework_http_internal.Reply.Browser_output.t = Browser_writer_fixture.issued ()"
    result = compile_fixture("fixed_fixture_output", fixed, fixture_flags)
    if result.returncode:
        raise SystemExit(f"Fixed writer fixture output failed to typecheck: {result.stderr}")
    require_type_error("runtime_fixture_destination",
                       fixed + "\nlet factory = Browser_writer_fixture.destination",
                       fixture_flags, "Unbound value Browser_writer_fixture.destination")
    print("Verified fixed writer output and rejection of the runtime destination factory.")

if options.role_cmi:
    role_flags = owner_includes.copy()
    for artifact in options.role_cmi:
        role_flags.extend(["-I", str(artifact.resolve(strict=True).parent)])
    header = ("module C = Browser_fixture_contract\nmodule Bridge = Browser_fixture_bridge\n"
              "module Controller = Browser_fixture_controller\nmodule H = Framework_http.Http\n")
    for name, lawful, forbidden, expected in [
        ("ordinary_route", "let route ep = H.route ep Controller.select",
         "let select (receipt:C.committed_issue option) = Controller.select receipt Controller.Approved",
         "response"),
        ("session_export", "let use (d:C.delivery) (s:C.session) = d.session_cookie_value s",
         "let use (d:C.delivery) (c:C.csrf) = d.session_cookie_value c", "C.session"),
        ("csrf_export", "let use (d:C.delivery) (c:C.csrf) = d.csrf_value c",
         "let use (d:C.delivery) (s:C.session) = d.csrf_value s", "C.csrf"),
        ("issue_receipt", "let plan r (i:C.committed_issue) = Bridge.issue_plan r i",
         "let plan r (c:C.committed_clear) = Bridge.issue_plan r c", "committed_issue"),
        ("clear_receipt", "let plan r (c:C.committed_clear) = Bridge.clear_plan r c",
         "let plan r (i:C.committed_issue) = Bridge.clear_plan r i", "committed_clear"),
        ("manufacture_issue", "let plan = Bridge.issue_plan",
         "let make r s c = C.Issued (r,s,c)", "Unbound constructor C.Issued"),
        ("manufacture_clear", "let plan = Bridge.clear_plan",
         "let make r = C.Cleared r", "Unbound constructor C.Cleared"),
        ("replace_renderer", "let plan = Bridge.issue_plan",
         "let plan r i replacement = Bridge.issue_plan r i replacement", "too many arguments"),
    ]:
        result = compile_fixture(name, header + lawful, role_flags)
        if result.returncode:
            raise SystemExit(f"Lawful {name} failed: {result.stderr}")
        require_type_error(name, header + forbidden, role_flags, expected)
    print("Verified lawful selector routing, paired branded exports and receipt-only transitions.")
