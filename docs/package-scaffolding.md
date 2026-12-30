# Generate a pure framework extension package

Run these commands using `framework-demo` or the executable from a generated
starter. Use a workspace directory beside the application that your
operating-system user owns and that other users cannot write.

```sh
framework-demo make:package:preview greeting-card --json
framework-demo make:package greeting-card --json
```

Preview returns the exact source tree for `fw-ext-greeting-card/`, including
its standalone Dune project, opam package, typed view interface and
documentation. The name uses up to 40 lowercase ASCII letters, digits and
single hyphens, starting with a letter and ending with a letter or digit.
`inspect --json` reports a read-only preview and a workspace write.
`schema make-package-output-v1 --json` serves the
[versioned output schema](make-package-output-v1.schema.json).

Creation reserves a private directory and writes each file exclusively.
Concurrent calls for the same package report one winner. Existing files,
directories and aliases are preserved. The generator creates
`.framework-package-generated` last, after syncing the other files and their
directories. Dune requires the marker to build the library implementation.
Keep it in a reviewed package archive. If publication fails, inspect the
retained tree and compare its file bytes with a fresh preview. If the marker
or file contents are incomplete, use a fresh name. A later call will
refuse the original path regardless of its state. After an interruption
following creation of the marker, verify the complete tree before building
or installing.

The generated library exports
`Fw_ext_greeting_card.heading : string -> Framework_view.View.block`. The
normal renderer escapes the supplied text. The package contains no routes,
services, startup effects, migrations or database credentials.

To use it in a generated application, review the package against the
project's pinned `framework-view` release, then compile and stage the
extension with Dune. Add the package dependency to the application's opam
metadata and reviewed lock. In `resources/views/dune`, declare the
`fw-ext-greeting-card` library and approve the installed public interface
and native artifact in the existing `framework-policy` invocation.
For this stock package those paths are
`%{lib:fw-ext-greeting-card:fw_ext_greeting_card.cmi}` and
`%{lib:fw-ext-greeting-card:fw_ext_greeting_card.cmx}`. Use the helper in the
reviewed view and rebuild. The generation command does not modify existing
application files or register the extension automatically.

The CLI test exercises concurrent and interrupted publication. The staged
installation test checks build refusal without the marker, explicit
dependency and policy registration, and a typed view rendered through the
installed starter's loopback listener.

```sh
opam exec --root .opam-root --switch . -- dune build @test/package_scaffold/runtest
opam exec --root .opam-root --switch . -- \
  python3 -B test/package_scaffold/test_installed.py --profile release
```


## Requalify a view extension across framework revisions

The offline compatibility check archives the first public import
`6d6be5fac399f6e0e4728453603d72d6152b05f4` and the candidate Git commit.
It stages each framework independently. It generates the baseline starter
with `framework-new` and the candidate with `dsprout`. Both starters must
enforce their build input pins.
The baseline starter scaffolds a package once and the fixture authors a
typed heading implementation. The candidate rebuilds the exact same
package source bytes, including its interface, completion marker and
pinned opam metadata.

Both starters refuse the extension until the application declares the
dependency and approves its compiler artifacts. Each reviewed build serves
the frozen v1 CLI and v7 inspect schemas and validates its own
selected compiled inspect contract. The installed app renders the
extension through the normal loopback HTTP route and escapes the
author-supplied text. The gate prints the shared source digest.

The [historical comparison](verification/view-extension-compatibility-2026-12-05.md)
used `c120de65957d7042bc85151eb888eac5a5c5ccfe`, before starter build pins.
Only `--historical` requests that comparison. It requires the original history.

```sh
EIO_BACKEND=posix opam exec --root .opam-root --switch . -- \
  python3 -B test/package_scaffold/check_compatibility.py
```

The gate uses already available Git objects and the approved local build
dependencies. The workflow obtains the history at checkout. The check itself uses
local builds, disposable prefixes and loopback only. Both framework
revisions declare package version `0.1.0~dev`. This qualifies source
recompilation for the tested view extension. Upgrading between published
framework versions and reusing compiled extensions across builds need
separate qualification.
