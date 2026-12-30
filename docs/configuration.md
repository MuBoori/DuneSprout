# Typed configuration snapshots

`Framework_core.Configuration` validates the settings an operation declares
through an injected reader. It leaves environment access and filesystem access
with the application composition root.

```ocaml
module C = Framework_core.Configuration

let positive_port raw =
  match int_of_string_opt raw with
  | Some port when port >= 1 && port <= 65_535 -> Ok port
  | _ -> Error ()

let settings = C.default ~name:"APP_PORT" ~decode:positive_port "8080"
let snapshot = C.load ~read:Sys.getenv_opt settings
```

A typed environment override takes precedence over `FRAMEWORK_ENV`. The accepted
source values are `development`, `test`, and `production`. An absent selector
chooses production. A supplied invalid selector is a validation error.

For other settings, configuration reads explicit overrides first, then the
injected source, then the declared defaults. The decoder validates the chosen
value, including defaults. Required fields reject absence, and optional fields
can return `None`. A malformed supplied value does not fall through to a
default. Overrides must match distinct declared setting names. Values are
bounded to 16 KiB of UTF-8 without NUL bytes. Error messages carry the declared
setting name and an error classification without displaying input values.

Generated commands validate only the settings they use. The loopback listener
supports `--port` and `--assets` as explicit overrides of `FRAMEWORK_PORT` and
`FRAMEWORK_ASSET_ROOT`. Defaults are 8080 and `public`. Notes and migration
commands load their own named PostgreSQL settings into different role-typed
configurations. Compiled inspection runs without loading service settings.
Listener startup in production is refused. A production write still requires
`--force` and independent operator authorization.

## Reload a complete snapshot

Use `C.store` to start with a validated snapshot. `C.current` returns the
current value. With `C.reload`, validate settings from one coherent source
before atomically publishing the replacement. An invalid configuration leaves
the current snapshot available. When another reload publishes first, a stale
reload returns `Concurrent_reload`. The original environment stays fixed and
readers holding earlier snapshots can continue using their immutable values.
A test can load and reload with an association-list reader without changing
process variables.

Reload publishes configuration values. Application bootstrap still owns
opening, replacing and draining services that use those values. Generated
commands read one startup snapshot per operation. Restart the generated listener
to apply changed startup settings.

The installed default starter passed on Darwin ARM64 with PostgreSQL 15.20 and 19.0. On Debian 13.8 ARM64, both development and release runs staged the generator, built its generated application in a fresh directory, and exercised invalid startup settings, redacted diagnostics, loopback HTTP and repository operations on disposable PostgreSQL 15.20. The configuration fixture also checked valid, invalid and competing reloads in each Linux profile. These Linux runs used OCaml 5.5.2, Dune 3.25.0, the Eio POSIX backend and the pinned `postgresql.5.4.0+framework1` binding. The tested source was commit `f3fbcd9` (Git archive SHA-256 `4cb44bb5458ca7b524bb0be6ae4d903418cb63b1c09478112ad3dfee3eca5922`). [Core configuration fixture](../test/configuration/test_configuration.ml) · [Installed application fixture](../test/application_skeleton/test_generator.py).
