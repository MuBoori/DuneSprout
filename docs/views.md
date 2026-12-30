# Compiled views

The `framework-view` package builds HTML documents with ordinary OCaml functions. Components take typed model values and return `View.inline`, `View.block` or `View.document`. Pass a document to `Framework_http.Http.html` in a route handler. The demo home route uses this path. [Home controller](../examples/demo/controllers/app.ml)

```ocaml
open Framework_view

type entry = { label : string; destination : Framework_core.Safe_url.t }

let entry_row entry =
  View.[p [a entry.destination ~label:entry.label]]

let directory ~title entries =
  let content = match entries with
    | [] -> View.[p [text "No entries yet."]]
    | items -> View.[unordered_list ~item:entry_row items] in
  View.layout ~title ~header:View.[h1 [text title]] content
```

A layout takes a required main slot and optional named header and footer slots. Empty optional slots omit their HTML landmarks. The main landmark is always present. Each slot accepts a list of blocks. The list component wraps each item's blocks in one list item, preserving model order. Text and link labels are escaped by the renderer, and links require a validated URL. The compiler checks the item model, slot content and handler return type. [View interface](../lib/view/view.mli), [renderer tests](../test/test_view.ml)

Use the compiled route name for navigation when a view model needs a local destination. For example, `Http.url_for_get registry ~name:"home"` returns a `Safe_url.t option` that can be passed directly to `View.a`. The lookup uses the selected registry’s canonical path. It returns `None` for an absent name or an endpoint declared only for HEAD or POST. A protected GET link still goes through the endpoint’s policy on each request.

## Build-time template files

An ordinary generated application can opt into the separate
`framework-view-compiler` package at the reviewed framework version. Add it
to the application's build dependencies and update its lock file. The package
installs the offline `framework-view-compile` executable. The default
scaffolder output and the runtime dependency set are unchanged.

Save a template such as `resources/views/directory.fwt` and declare the
module-qualified OCaml record type at its start.

```text
{% model Directory_model.t %}
<h1>Directory for {{ model.title }}</h1>
{% if model.show_entries %}
  <div>
    {% for entry in model.entries %}
      <p><a href="{{ entry.destination }}">Read {{ entry.label }}</a></p>
    {% endfor %}
  </div>
{% else %}
  <p>Directory is hidden.</p>
{% endif %}
```

The corresponding application model holds the already-validated local URL.

```ocaml
(* resources/views/directory_model.ml *)
type entry = { label : string; destination : Framework_core.Safe_url.t }
type t = { title : string; show_entries : bool; entries : entry list }
```

Add `directory_model` and `directory_body` to the existing `app_views`
library's module list. Add `framework-core` to that library and add
`%{lib:framework-core:framework_core.cmi}` to the existing policy rule's
allowed inputs. Keep the existing decisions and dependencies in that rule.
Give Dune the template as an input to a generation rule in the same directory.

```dune
(rule
 (target directory_body.ml)
 (action
  (with-stdout-to %{target}
   (run %{bin:framework-view-compile} %{dep:directory.fwt}))))
```

Call `Directory_body.render ~model` to get a `View.block list` for
`View.page` or a slot in `View.layout`. A public route can use
`Http.url_for_get` to populate a destination from its compiled registry. The
generated OCaml is compiled in the ordinary view library and participates
in the existing policy check. The compiler itself runs only during the build.

- The block grammar has exact lowercase `<h1>`, `<p>` and `<div>` tags.
  Divisions contain blocks, while paragraphs and headings contain inline
  text, escaped field interpolation and links. Block indentation is ignored
  and inline whitespace is preserved. Literal text is plain text and passes
  through the same renderer escaping as fields. Entity spellings are literal.
- A link has one exact `href="{{ field.path }}"` attribute. The field must
  have type `Safe_url.t`. Its label can mix literal and interpolated text.
  Raw fragments, arbitrary attributes, arbitrary OCaml expressions, comments,
  external links and nested anchors are outside the grammar.
- Conditions require a boolean field. `else` is optional and branches have
  the surrounding block or inline context. Loops are block-level and
  require a list-valued field. Each `for` emits one `View.unordered_list`
  with one list item per model element, preserving order and repeated items.
  The body supplies blocks for the item. An empty collection renders an
  empty list. Nested loops may introduce fresh names without shadowing
  `model` or an enclosing item. A loop variable is visible only in its body.
- The compiler accepts up to 32,768 UTF-8 bytes, 1,024 content bytes per source
  line excluding its LF or CRLF terminator, 1,024 template nodes and 24 levels of nesting. Tabs, carriage returns and
  line feeds are permitted alongside other UTF-8 text. Directive fields
  stay on one line. These limits apply at build time. The application sets
  collection bounds and uses the existing View and HTTP renderers.

The compiler reads one source file and emits OCaml to standard output after
the entire template passes syntax validation. Diagnostics give a source
basename, one-based line and byte column. Basenames longer than 128 bytes
or containing characters outside ASCII letters, digits, underscores,
periods and hyphens are shown as `template`. OCaml reports field and model
type errors at their template locations. Generated code embeds the displayed
name and omits the absolute checkout path. The installed gate compiles twice from
clean Dune builds, compares generated bytes, starts an installed app on
loopback and exercises rejected syntax and model types.
[Installed template consumer](../test/view_compiler/check_installed.py)

### Inspect a template contract

Run `framework-view-compile --help=plain` to list the compile and inspection commands. To discover what a template expects from its model, run the inspector from the project root.

```sh
framework-view-compile --inspect --json resources/views/directory.fwt
```

The command reads the named template and writes one compact JSON document to stdout. It runs the same parser as compilation and reads neither an application registry nor an OCaml model. On success, `data.model` names the declared type and `data.type_check` is `deferred_to_ocaml`. Build the generated view to check that the type and its fields exist and satisfy the contract.

`data.uses` lists each field occurrence in source order, including both conditional branches. Every occurrence gives the source `path`, one-based `line` and UTF-8 byte `column`, and a `binding_id`. Zero identifies `model`. The four contexts have these requirements.

| Context | Required model value |
| --- | --- |
| `text` | A string rendered as escaped text, including a link label |
| `safe_url` | A `Framework_core.Safe_url.t` link destination |
| `condition` | A boolean condition |
| `list` | A list whose element is bound to the reported `item` |

Each list use declares its item’s `name`, positive `id`, and declaration location. The ID is the one-based byte offset of the binding name in this source. Fields rooted at that item refer to its ID, including fields inside nested loops. Sibling loops may reuse a name and have distinct IDs. Use the IDs within the inspected document.

The envelope has `schema_version: 1` and operation `template:inspect`. Successful inspection exits 0. Invalid syntax or an exceeded parser limit returns `invalid_template` with the parser’s line and byte column. An unreadable file returns `input_unreadable`. An explicit `--inspect --json` invocation with the wrong file count returns `invalid_arguments`. All three exit 2 with one error envelope. The output contains identifiers and contract metadata. It omits template literal text and filenames. The grammar limits bound the report to 1,024 field occurrences and less than 256 KiB of compact JSON including the trailing newline.

The package installs the schema under `share/framework-view-compiler/template-inspect-v1.schema.json`. [Template inspection schema](view-compiler/template-inspect-v1.schema.json)

## Session-bound POST forms

A component can describe its controls with `View.Form`. A declaration checks field names, distinct names within the form, UTF-8, and control-specific size limits. A visible control can carry a field-local error. The form value is independent of the request and can be built by an ordinary view model.

```ocaml
let filter_form ~invalid =
  let module Form = Framework_view.View.Form in
  let error = if invalid then Some "Choose all, unread, or read." else None in
  Option.bind (Form.text ~name:"filter" ~label:"Filter" ?error ()) (fun filter ->
    Option.bind (Form.hidden ~name:"before" ~value:"start") (fun before ->
      Form.make ~submit:"Apply filter" [filter; before]))
```

In a reviewed browser route, give the form to the browser output builder with the name of an action POST and the linked route's declared destination list. The registry checks that every declared destination names an endpoint with the expected method, path, and browser role. The application continues to validate submitted values through its route's decoder and policy. In the inbox, the authenticated page handler renders field errors as 422 and allows the user to submit a correction to `accounts.inbox.page`. Missing cookies, a wrong Origin, or a mismatched CSRF value return a fixed denial before the form is delivered.

The scoped response writer inserts the session's CSRF value in a single reserved `_token` control in each form. It escapes text, input and hidden values, textarea content, and validation messages. The ordinary view value carries field presentation data. [Inbox composition](../examples/notifications/notice_browser.ml) · [Browser delivery contract](browser-delivery.md)

## Frontend assets

Use `Framework_view.Asset_manifest` for a typed stylesheet or JavaScript module entry. `View.page` and `View.layout` accept the entry through `~assets` and emit local stylesheet links and an external module tag. Vite entries include their own styles and any styles from statically imported chunks. Dynamic chunks are published at their declared URLs and loaded by the frontend when needed. The manifest format follows Vite's backend integration. [Vite backend integration](https://vite.dev/guide/backend-integration)

The reviewed bootstrap selects the build directory, snapshots the declared files, and adds exact public GET and HEAD routes to the application registry. It reports a missing or malformed manifest separately from a stale manifest whose referenced output is absent. Unsafe artifact paths and files are rejected before the listener opens. The snapshot serves UTF-8 JavaScript, UTF-8 CSS and PNG with fixed media types and `nosniff`. Releases should ship the manifest and its corresponding outputs together. Vite derives the filename hashes during the build. The loader checks the filename format and artifact presence. It uses the snapshot for every request.

Each published snapshot computes one strong SHA-256 entity tag from its captured bytes before the listener opens. Asset GET and HEAD responses carry `ETag` and `Cache-Control: public, no-cache`, including development and static-only bundles. Caches may store the response and must revalidate it before reuse. A matching `If-None-Match` tag, including a weak tag or a standalone wildcard, returns 304 with the validator, cache policy and security headers. The 304 omits the body, Content-Type, Content-Length and Transfer-Encoding. An ordinary asset HEAD carries the length of the corresponding GET.

The conditional field accepts up to 4,096 combined bytes after HTTP field trimming and up to 32 comma-separated positions, including empty positions. Repeated fields count as one combined value. Malformed or oversized conditions are ignored in full, so a valid tag at the front of an invalid list still receives the ordinary asset response. Listener framing limits apply first. Revalidation applies only to the declared asset GET and HEAD routes. Other routes retain their cache policy. File modification dates, ranges and other precondition fields are outside this asset contract. [HTTP Semantics, Conditional Requests](https://www.rfc-editor.org/rfc/rfc9110.html#section-13.1.2)

Frontend URLs stay under `/build/`. Build outputs belong under `assets/`, and explicit plain files belong under `static/`. The module page gains `script-src 'self'` and keeps workers disabled. Public pages without modules and classified browser responses use their usual CSP. The loader is a reviewed startup capability in `Framework_http_bootstrap.Assets`. Ordinary code consumes typed entries and has no asset directory or file response authority. [Source and instructions for the wired starter](../examples/assets_starter/README.md)

## Sanitized inline rich text

`View.Rich_text.V1.sanitize` accepts a restricted UTF-8 fragment and returns an opaque value. Compose its inline projection with ordinary paragraphs, headings, list items and layout slots.

```ocaml
open Framework_view

let preview source =
  let module Rich = View.Rich_text.V1 in
  Result.map (fun fragment ->
    View.layout ~title:"Preview" View.[p [Rich.inline fragment]])
    (Rich.sanitize source)
```

V1 recognizes exactly the lowercase paired elements `em`, `strong`, `code`, and `a`, plus `<br>`. The only attribute syntax is `<a href="/local/path">`. Link targets are canonical local paths under `Safe_url`, with ordinary ASCII segments and no query or fragment. Anchors can contain supported format elements and text. Nested anchors, alternate attribute spellings and additional attributes cause the entire fragment to fail. Text supports the five named entities `amp`, `lt`, `gt`, `quot` and `apos`. A literal ampersand is written as `&amp;`. The parser rejects unsupported markup, malformed tags or nesting, invalid UTF-8, and ASCII control bytes except tab and line feed.

Each fragment is limited to 4,096 input bytes, 128 text or element nodes, and eight levels of paired elements. Accepted text and attributes go through the normal TyXML escaping. The HTTP writer applies the 262,144-byte framed response limit to pages containing rich text, including their other content and response headers. An overflow sends the fixed HTTP 500 before the document is written. The existing page CSP applies. Trusted asset entries continue to control their own module policy through the typed asset API. [View interface](../lib/view/view.mli) · [Wire and Chrome checks](../test/test_rich_text_wire.py)

The parser uses a closed grammar and the existing OCaml, Safe_url and TyXML dependencies. It adds no package or native dependency. Run `dune build @test/rich_text_browser` through the pinned switch to exercise Chromium with a disposable profile.

The generated authenticated notes client uses the reviewed
`Framework_http_bootstrap.Assets.frontend_page` response for its public shell.
That response permits same-origin connections when the document contains a
declared local module. The client uses typed authenticated JSON:API reads
and the existing protected form endpoints for writes. [Generated frontend](application-skeleton.md#same-origin-notes-frontend)

## Checkbox acknowledgments

Construct a box with `View.Form.checkbox ~name:"terms" ~label:"Accept terms" ()`.
Pass it in the `~checkboxes` list to `View.Form.make_with_checkboxes`.
The form renders those boxes after its ordinary fields and before the submit
button. A checked box submits the value `1`. An unchecked box submits no
field. Use `Validation.accepted "terms"` for a required acknowledgment or
`Validation.optional "updates" Validation.boolean` for an optional selection.
Use `~checked:true` to display an existing selection. A checkbox error follows
the same escaped label, alert and validation-response rules as a text field.
