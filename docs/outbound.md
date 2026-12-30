# Outbound HTTPS calls

`framework-outbound` is an optional package: a typed HTTPS client that calls
only endpoints compiled into the application. It is partial work
(`outbound-01`) and not a claim of Laravel parity or production readiness.
[Evidence](verification/outbound-01-2026-12-25.md) ·
[Design](superpowers/specs/2026-12-20-outbound-01-http-client-design.md) ·
[Trusted modules](../config/trusted-modules.md) ·
[Test double](test-clients.md#outbound-calls-and-program-runs)

**It refuses every server that does not support its post-quantum profile.**
That includes today's public APIs, whose certificates are not ML-DSA-65. In
practice it calls services that you operate with your own ML-DSA-65
certificates. There is no fallback and no
option to relax the profile.

## Declare an endpoint

There is no URL-string API: no function takes `https://...`. A call names an
endpoint value that a registry holds.

```ocaml
module O = Framework_outbound

let billing = O.Endpoint.declare ~name:"billing" ~endpoint_class:O.Endpoint.External
  ~host:"billing.example.net" ~port:443 ~methods:[O.Endpoint.Get; O.Endpoint.Post] ~path_prefix:"/v1/"
  ~credential_headers:["x-api-key"]
  ~limits:{ max_request_body = 65536; max_response_head = 8192; max_response_headers = 64;
            max_response_body = 1048576 }
  ~timeouts:{ resolve_ms = 1000; connect_ms = 2000; handshake_ms = 3000; idle_ms = 5000; total_ms = 15000 }
  ~retries:(O.Endpoint.Retry { attempts = 3; base_backoff_ms = 100; max_backoff_ms = 1000;
                               retry_statuses = [503] })
  ~max_concurrent:8 ()
(* [declare] and [Registry.make] return a [result]: match it at startup. *)

let fetch client endpoint id =
  O.call client O.Scope.ambient endpoint (O.Request.make ~meth:O.Endpoint.Get ~path:("invoices/" ^ id) ())
```

`declare` refuses values outside these bounds.

| Field | Rule |
| --- | --- |
| `name` | 1 to 63 characters `a-z`, `0-9`, `-`; starts with a letter, does not end with `-`; unique in the registry |
| `endpoint_class` | `External`, or `Internal ranges` with 1 to 16 distinct ranges |
| `host` | A DNS name. IP literals and names with a numeric last label are refused, for both classes |
| `port` | 1 to 65535 |
| `methods` | At least one, no duplicates |
| `path_prefix` | `/` or `/.../`, at most 256 characters |
| `credential_headers` | Extra header names whose values must be secret. `Authorization`, `Cookie` and `Proxy-Authorization` always count as credentials |
| `max_request_body` | 0 to 16 MiB |
| `max_response_head`, `max_response_headers`, `max_response_body` | 256 to 65536 bytes; 1 to 256; 0 to 64 MiB |
| timeouts | 1 to 600000 ms each; `total_ms` is at least each of resolve, connect and handshake |
| `redirects` | `Refuse_redirects` (default) or `Follow_declared` with 1 to 10 hops |
| `retries` | `No_retries` (default) or `Retry` with 2 to 5 attempts, backoff of 1 to 60000 ms, and statuses among 408, 425, 429, 500, 502, 503 and 504 |
| `max_concurrent` | 1 to 64 calls at once |

A registry holds 1 to 64 endpoints. `inspect --json` lists the declarations of
an application that registers them ([discovery](discovery.md)).

### Address rules

The host is resolved once per call, whatever the retries. Every address in the
answer must be allowed, otherwise the call is refused. **Only the first address
of the answer is ever used**, also by retries: if that host is down, the call
fails even when another address in the answer would work.

- An `External` endpoint takes public addresses only. Loopback, private,
  link-local, carrier-grade NAT, cloud metadata, multicast, reserved,
  documentation, benchmarking and unique-local addresses are refused, also when
  embedded in IPv4-mapped, IPv4-compatible, NAT64 (`64:ff9b::/96`,
  `64:ff9b:1::/48`) or 6to4 addresses.
- An `Internal` endpoint takes only addresses inside its ranges. A range is at
  most as wide as /8 (IPv4) or /32 (IPv6). A range in `0.0.0.0/8` is refused at
  declaration, and so is an IPv6 range that overlaps a prefix with embedded
  IPv4 addresses, except `::1/128`. Cloud metadata addresses stay refused
  inside a range.
- `localhost` often resolves to both `127.0.0.1` and `::1`. Declare both
  `127.0.0.0/8` and `::1/128`, or the whole answer is refused. The server must
  listen on the one that comes first.
- Not detectable from the address: NAT64 with a network-specific prefix, and
  ISATAP. Teredo (`2001::/32`) is refused for an `External` endpoint but is an
  ordinary IPv6 address inside a declared internal range. Use an egress
  firewall as an independent boundary.

## Build a request

`Request.make` takes the method, a path relative to the prefix, query pairs,
headers, a body and an optional idempotency key. The checks run at the call,
before any lookup.

- **Path:** at most 2048 bytes. Empty and dot segments, encoded separators,
  controls, double escapes and look-alike characters are `path_refused`.
- **Query:** at most 64 pairs, each key and value at most 1024 bytes, keys not
  empty. The client encodes them.
- **Headers:** at most 64, each name once, names at most 64 and plain values at
  most 8192 bytes. A credential header needs a `Secret` value
  (`Request.secret`), which prints as `<redacted>`. `_` in a name counts as
  `-`.
- **Refused headers:** those the client owns (`Host`, `Connection`,
  `Content-Length`, `Transfer-Encoding`, `Expect`, `Accept-Encoding`,
  `Idempotency-Key` and other hop-by-hop names, and every `Proxy-*`),
  `Forwarded`, `Via`, `X-Forwarded*`, and known names that override the method,
  URL, host or client address.
- **Idempotency key:** 1 to 128 characters of `A-Z a-z 0-9 - _ . :`.

The list of overriding headers is best effort. It does not hold every name a
proxy or server may honour: `X-Cluster-Client-IP`, `X-Original-URI` and
`X-Envoy-*` are sent, for example. In the same way a server that decodes or
normalises a path a second time needs its own path checks.

## Configure the operator side

Three settings, all or none. Anything else is `invalid_configuration` in the
demo commands. Paths here and in the manifest may not contain spaces.

| Setting | Value |
| --- | --- |
| `FRAMEWORK_OUTBOUND_HELPER` | Absolute path of the installed `lib/framework-outbound/framework-pq-outbound-helper` |
| `FRAMEWORK_OUTBOUND_WORK_DIRECTORY` | Absolute path of an owner-only directory (mode 0700) for the private helper copy |
| `FRAMEWORK_OUTBOUND_TRUST_FILE` | Absolute path of the trust manifest |

The trust manifest names the root, and optionally the revocation list (CRL), of
each endpoint:

```
framework.outbound.trust.v1
endpoint=billing root=/etc/app/trust/billing-root.der crl=/etc/app/trust/billing.crl
endpoint=search root=/etc/app/trust/search-root.der crl=-
```

- Lines are in ascending byte order of the name, each ends with a newline, and
  there are at most 64 of them in at most 16 KiB. Every name must be
  registered. Any error disables **every** endpoint
  (`trust_manifest_invalid`). A registered endpoint without a line is
  `not_configured`.
- The manifest must belong to the serving user, with one link and no group or
  world write permission. Root and CRL files are DER, at most 32 KiB, and
  belong to that user or root under the same rules. No path may contain a
  symlink, and every parent directory must be protected from other users.
- A bad root or CRL disables only its endpoint.
- The files are read once, at startup. **To change a root or a CRL, restart the
  process.**

The helper is a separate program, one process per connection. Startup copies it
into a private directory only if its SHA-256 is the one recorded by the build,
and runs only that copy, with a fixed environment: proxy variables such as
`HTTPS_PROXY` have no effect. The build record is
`share/framework-outbound/provenance-v1.json`. Startup also runs the helper's
self-check; if the profile is not available, every endpoint is disabled.

Reviewed bootstrap code starts the client with
`Framework_outbound_bootstrap.with_client`; ordinary application code cannot
name it. The process allows 32 lookups and 64 helpers at once by default. Only
`Framework_outbound_startup.settings` changes these numbers (1 to 256), no
environment variable does. The first client in the process fixes both caps, and
a later client with another value raises `Invalid_argument`. A lookup that
hangs keeps its slot after `timeout:resolve`, until the system resolver
returns; enough of them make every call `overloaded`.

`outbound:status --json` in the demo shows the resulting state of each endpoint
without a network call ([discovery](discovery.md#outbound-commands)).

A signal that ends the process can leave the private copy behind, a directory
`fw-outbound-helper-*` in the work directory. It holds no secrets and is never
reused. Remove it when no process uses the client.

## The TLS profile

TLS 1.3 only, `TLS_AES_256_GCM_SHA384`, `MLKEM768` key exchange, ML-DSA-65
signatures on every certificate up to the endpoint's own root, exact DNS name,
ALPN `http/1.1`. No tickets, resumption or early data. The system's trust store
is not used.

With a CRL, the server certificate must be issued directly by the root;
certificates under an intermediate are refused, because the CRL covers only
what the root itself issued. Without a CRL an ML-DSA-65 intermediate is
accepted, and nothing is checked for revocation.

## Responses

A response is returned only when it is complete, within the limits and strictly
framed. It has the status, the headers with lower-case names, the body, the
handshake record, and the numbers of attempts and redirects. Treat headers and
body as untrusted data. Any status is a normal `Ok`, except the 3xx statuses
under [Redirects](#redirects).

The parser is strict on purpose, so responses that other clients accept can
be `malformed_response`:

- a response without `Content-Length` or chunked framing that ends when the
  connection closes, or with both kinds of framing;
- `Content-Length` or `Transfer-Encoding` on a 204, even `Content-Length: 0`;
- 1xx responses other than `100 Continue`, such as `103 Early Hints`, and more
  than four `100 Continue`;
- a status line without the space after the code, or HTTP/1.0;
- a space around `;` or `=` in a chunk extension;
- a `Content-Encoding` other than `identity`: the client never asks for one and
  does not decode;
- bytes after the response, or a connection closed without a TLS
  `close_notify`.

A chunked response whose chunk headers and trailers use more space than the
head limit plus the body received so far is `response_too_large`.

A server that keeps the connection open after a complete response, although the
client sends `Connection: close`, gives no response: the call ends with
`timeout:idle` (or `timeout:total` if that comes first), and with
`outcome_unknown` for a request that is not safe to repeat. The server has then
handled the request, but the caller does not get its answer.

## Redirects

Off by default: a 3xx response is `redirect_refused:not_allowed`, except 304,
which is returned. With `Follow_declared`:

- The called endpoint and each endpoint that answers with a redirect must both
  declare it. The called endpoint's `max_hops` counts.
- There must be exactly one `Location`, `https://` or an absolute path, that
  falls under a registered endpoint; the longest path prefix wins. Otherwise it
  is `undeclared_target`.
- **A 301, 302, 307 or 308 sends the request again**, with the same method and
  body, also a POST without an idempotency key. The plain headers and the
  idempotency key go to the new endpoint, which may be another host. The new
  endpoint's own rules apply: methods, headers, body limit, addresses.
- A 303 becomes a GET (a HEAD stays one) without the body and the `Content-*`
  headers.
- `Secret` header values are dropped at the first change of host or port, for
  the rest of the call.
- An `External` endpoint never leads to an `Internal` one
  (`undeclared_target`). An `Internal` endpoint never sends a request body to an
  `External` one (`not_allowed`).
- Other 3xx statuses are `bad_status`.

## Retries and unknown outcomes

Off by default. With `Retry`, only a request that counts as repeatable is
retried: GET, HEAD, PUT, DELETE, OPTIONS, or any request with an idempotency
key.

**An idempotency key protects only if the server honours it.** The client sends
the `Idempotency-Key` header and repeats the request; a server that ignores the
header runs a POST twice. Use a key only for an endpoint that documents it.

| Failure | Retried |
| --- | --- |
| Before the request was sent on this connection: `connect_failed`, `timeout:connect`, `timeout:handshake`, `tls_refused:helper_failed` (also a server that drops the connection during the handshake) | Yes |
| After it was sent: the connection ended without one response byte | Yes |
| A declared status, such as 503 | Yes |
| Everything else, including other timeouts and `helper_broken` | No |

- The wait doubles with each attempt up to the maximum, with a random part of
  up to half.
- When the last attempt gives a declared status, that response is returned as
  `Ok`. When it fails, the error is `retry_exhausted:<last cause>`; a total
  timeout, a grant refusal and `cancelled` are never wrapped.
- Each hop of a redirect follows its own endpoint's retry policy.
- `total_ms` of the called endpoint covers all of it: lookup, attempts, waits
  and hops.
- The call keeps its endpoint slots during the waits, so a retrying endpoint
  reaches `overloaded` sooner. A helper slot is held only while a helper runs.

**`outcome_unknown`** means that a request that is not safe to repeat may have
reached the server, and the call then failed. It is never retried and takes
precedence over the other codes. It is deliberately cautious: a request that
failed while it was being written counts as sent. Check the state at the server
before you send it again. The one exception is `redirect_refused`, which always
means that the server received the request and answered.

**Other codes do not mean "not delivered".** A repeatable request, which
includes a POST with an idempotency key, never gives `outcome_unknown`. For such
a request:

- Once a redirect was followed or an attempt was repeated, **no code shows that
  nothing was delivered**. The code describes the last step only. For example, a
  POST with a key that a server carried out and answered with a 303 can end in
  `connect_failed`, `address_refused:<category>`, `tls_refused:<reason>` or
  `grant_refused` from the next hop.
- Without a redirect or a second attempt, `timeout:idle`, `timeout:total`,
  `malformed_response`, `response_too_large`, `helper_broken` and `cancelled`
  can still follow a request that the server received and carried out.

The code does not say whether a redirect was followed. So check the state at the
server after any failed repeatable call to an endpoint that declares
`Follow_declared` or `Retry`, and after the codes listed above for any other.

When the caller's own fiber is cancelled, `call` raises the cancellation and
returns no code at all, also when a POST was already sent.

## Error codes

`Error.code` gives one fixed text per error. No path, header, address,
certificate or server text appears in it.

| Code | Meaning |
| --- | --- |
| `endpoint_unknown` | The endpoint value is not in the client's registry |
| `endpoint_disabled:<reason>` | Trust material or helper not usable: `not_configured`, `trust_manifest_invalid`, `root_unreadable`, `root_algorithm`, `root_invalid`, `root_validity`, `crl_unreadable`, `crl_algorithm`, `crl_signature`, `crl_stale`, `profile_unavailable`, `helper_refused`. `root_validity` and `crl_stale` can also appear while running, when the clock passes their dates |
| `overloaded` | No free slot for the endpoint, a lookup or a helper. Nothing is queued |
| `method_not_allowed`, `path_refused`, `header_refused`, `body_too_large` | The request breaks the endpoint's rules |
| `grant_required`, `grant_refused` | Production call without a grant; endpoint not in the grant, or grant expired |
| `resolve_failed` | The host name did not resolve |
| `address_refused:<category>` | `loopback`, `private`, `link_local`, `cgnat`, `metadata`, `multicast`, `reserved`, `unspecified`, `documentation`, `benchmarking`, `unique_local`, or `outside_declared_range` |
| `connect_failed` | The server refused the connection or could not be reached |
| `tls_refused:<reason>` | See below |
| `helper_broken` | The helper process itself failed |
| `timeout:<phase>` | `resolve`, `connect`, `handshake`, `idle` (no data for `idle_ms`) or `total` |
| `response_too_large`, `malformed_response` | Response over a limit, or not strictly framed |
| `redirect_refused:<reason>` | `not_allowed`, `undeclared_target`, `hop_limit`, `bad_status` |
| `retry_exhausted:<code>` | The last of several attempts failed with this code |
| `outcome_unknown` | See above |
| `cancelled` | The client was closed or its scope ended |

| `tls_refused` reason | Meaning |
| --- | --- |
| `wrong_name` | The certificate is not for the endpoint's host |
| `untrusted_root` | No valid chain to the endpoint's root. Also an expired or not yet valid server certificate, any other chain error, and an intermediate while a CRL is configured |
| `issuer_algorithm`, `rsa_or_classical` | A certificate in the chain does not use ML-DSA-65 |
| `revoked` | The certificate is in the CRL |
| `version`, `group`, `cipher`, `alpn` | The server chose something outside the profile |
| `peer_aborted` | The server sent the TLS alert `handshake_failure`. Usual for servers without the profile |
| `resumption`, `early_data` | The helper saw a resumed session or early data |
| `helper_failed` | Any other failure of the handshake. Often the server or something in front of it: it closed or reset the connection, or sent another alert. Do not look only at the local helper |

- `timeout:handshake` can hide a slow connection. The helper reports nothing
  before its first status line, so when it stays silent until the engine's own
  deadline the engine cannot tell the phases apart. When the helper's own
  connect limit ends the attempt, the code is `timeout:connect`.
- A server that selects a pre-shared key is refused by OpenSSL itself, as
  `helper_failed`. The tests produce `resumption` and `early_data` only with a
  stand-in helper.
- The type also has `tls_refused:root_validity` and `tls_refused:crl_stale`;
  the client reports both as `endpoint_disabled`.

## Production grants

`Scope.ambient` admits every endpoint in development and test and none in
production (`grant_required`). An unset `FRAMEWORK_ENV` is production. A
production call runs inside a reviewed command, with `--force` and a single-use
`external` operator grant whose signed arguments list the endpoints. The scope
is checked for every call, retry and hop and before each helper starts. Today
only `outbound:check` in `framework-demo` has this; generated applications and
`framework-scheduler` do not, and neither does an HTTP handler or queue job.
[External effects](grants.md#external-effects)

## Cost

Each connection starts one helper process and makes one full post-quantum
handshake. On an Apple M4 over loopback one call at a time took about 5 ms, of
which about 3.4 ms were processor time in the helper; the handshake is about 1.4 KB
out and 10.3 KB in. With 64 helpers at once the machine made about 900 calls
per second. These are local figures and not capacity promises; the
[evidence record](verification/outbound-01-2026-12-25.md#measurements) has the
full table. Measure on your own machine:

```
dune build @test/outbound/measure --force
dune build --profile release @test/outbound/measure --force
```

## Limits

- The host name is visible on the network (SNI); there is no Encrypted Client
  Hello.
- Certificate and CRL validity depend on the system clock.
- No OCSP. Revocation works only through the CRL that the operator installs.
- No connection reuse and no HTTP/2: every call pays the cost above.
- One address per host in a call: there is no fallback to a second address.
- No wildcard certificates, client certificates, proxies or content decoding.
- Bodies are held in memory; there is no streaming.
- Linux needs `/proc`: without it the helper refuses to run.
- An egress firewall remains a separate, useful boundary.

Deferred by the design, each needing its own review: keep-alive and HTTP/2,
Encrypted Client Hello, endpoints given as IP addresses, and OCSP.
