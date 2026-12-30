# Generate a typed JSON:API resource

Run these commands with `framework-demo` or a generated application's executable
from its reviewed project root.

```sh
framework-demo make:resource:preview book_card --type books --field title --field summary --json
framework-demo make:resource book_card --type books --field title --field summary --json
```

Preview returns deterministic source for
`app/resources/book_card_resource.ml`. Creation exclusively writes that
source file and refuses symbolic links and existing destinations. Both
commands run offline. If a write is interrupted, inspect the retained file
before trying again. `inspect --json` reports preview as an offline read
and creation as a workspace write. `schema make-resource-output-v1 --json`
serves the [result contract](make-resource-output-v1.schema.json).

The resource type is required. The scaffold accepts up to 32 distinct,
explicit text attributes. Names and types start with a lowercase ASCII
letter. The source name permits digits and underscores and is limited to 48
bytes. Types and field names are limited to 64 bytes, with only internal
separators. Types may use hyphens or underscores. Field names use underscores
for their corresponding OCaml accessor names. The names `id` and `type`
are reserved. With no `--field`, the declaration projects only the resource
type and the identifier supplied by application code after registration.
Relationships, links, and other scalar types can be added in a reviewed
declaration through the [typed JSON:API API](../lib/core/json_api.mli).

Register the exact module in a reviewed pure Dune library with a
`framework-core` dependency. Instantiate `Book_card_resource.Make` with
an approved projection providing `type t`, `id : t -> string`, and the
declared `field_title` and `field_summary` accessors. The scaffold
creates no routes, migrations, repository access, or grants. Resolve the
`resource` result in composition and register a route only after reviewing
the exposure policy. An intentionally public route can bind with
`Framework_http.Http.public_json_api_get` and respond using
`Framework_core.Json_api.query_one` or `query_collection`. A protected
route uses the application's reviewed authentication and repository
boundary before handing the approved projection to the serializer.

The installed qualification compiles the untouched generated source,
registers it in the starter and verifies route discovery, sparse fieldsets,
media negotiation, and the JSON bytes over the normal loopback listener.

```sh
opam exec --root .opam-root --switch . -- \
  python3 -B test/resource_scaffold/test_installed.py --profile release
```
