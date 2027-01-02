# Dependency checks

DuneSprout is a development preview. The OpenSSL 3.5.10 release archive
matched six advisories in the [upstream publication data](https://openssl-library.org/news/vulnerabilities-3.5/).
The interim build `3.5.10+ds.1` applies the library changes from the six
upstream commits to that archive. It excludes upstream documentation, test
fixtures and changelog changes. The suffix identifies a DuneSprout build.
Move to a reviewed upstream release after [requalification](release-plan.md).

## Verify the native sources

Run from the repository root with Python 3.12+, curl and patch installed.

```sh
python3 -B scripts/openssl_advisories.py
python3 -B scripts/postgresql_advisories.py
```

The [manifest](../config/native-dependencies.json) pins the release archive,
ordered patch hashes and the final hashes of all ten affected source files.
The OpenSSL audit checks each fix against the upstream CVE's 3.5 branch
reference, downloads the archive and patches, and verifies the resulting
files. Provisioning repeats the source checks before configuration. A new
finding, changed reference, missing advisory, mismatched source or incomplete
patch set fails the gate. The upstream release number alone still matches
all six advisories. The build marker helps detect accidental substitution.
Keep the installation directory and loader configuration trusted.

For offline provisioning, put the three archives and six patch files in
the same source directory. Download each patch from
`https://github.com/openssl/openssl/commit/<commit>.patch` and retain the
filename `<commit>.patch` using the full commit IDs in the manifest.
Pass that directory with `--source-dir` and use `--check-sources` to check
all nine hashes without building. The live advisory check needs the network.

## Comparing native builds

Compare fresh builds at the same final prefix, with the same source inputs,
toolchain, operating system and architecture. Use separate disposable
builders. Retain the compiler and linker versions, native inventory and
selected library digests from each build. Investigate any differences
before approving a release artifact.

OpenSSL uses the pinned archive's `Configure` modification time as
`SOURCE_DATE_EPOCH`. Its reported build date therefore identifies a source
timestamp. Record the actual build time and applied backports separately.
The OpenSSL and Argon2 builds set `ZERO_AR_DATE` for archive tools that
support it. Argon2 maps its temporary source path to `.` in compiled files.
On macOS its linker omits the debug map to short-lived object files.

PostgreSQL installs absolute source and build paths in the PGXS
`Makefile.global`. Provisioning uses the freshly created, private
`.provision-native.lock` directory for staging so those paths stay fixed
across builds at the same destination. An existing lock stops provisioning.
The clean Linux container also requires a fresh `/home/ubuntu/install-check`
directory for the Dune installation. Ordinary local checks continue to use
temporary directories.

These controls do not pin the host toolchain or establish reproducibility
of a complete installation. Compare the [private Linux review copy](continuous-integration.md#compare-a-private-review-copy-with-the-hosted-installation)
against independently collected evidence for the same commit. Never replace
expected digests with those from a second build just to pass verification.

## Upgrade an existing checkout

The installer refuses to overwrite a native prefix. Keep the previous
installation until all dependents have moved. Choose a new directory under
`.postgres` and keep these variables set for the build and tests.

```sh
native="$PWD/.postgres/ds-1"
python3 scripts/provision_native.py --destination "$native"
export FRAMEWORK_OPENSSL_PREFIX="$native/openssl"
export FRAMEWORK_ARGON2_PREFIX="$native/argon2"
export PG_BINDIR="$native/install/bin"
export PATH="$PG_BINDIR:$PATH"
export PKG_CONFIG_PATH="$native/install/lib/pkgconfig:$native/openssl/lib/pkgconfig"
if [ "$(uname -s)" = Linux ]; then
  export LD_LIBRARY_PATH="$native/install/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
"$FRAMEWORK_OPENSSL_PREFIX/bin/openssl" version
python3 -B scripts/native_sbom.py --native-root "$native" > native.cdx.json
```

Verify that the executable and library both report `3.5.10+ds.1`. Rebuild
the framework, installed helpers and consumers. Follow the [development
checks](development.md#verification) and repeat transport qualification.
Old container seals cannot attest to patched artifacts.

After provisioning and installing the switch dependencies, keep the
original native inventory outside the checkout. With the variables above
set, test the final executable in both profiles before changing the build.

```sh
inventory=$(mktemp)
python3 -B scripts/native_sbom.py --native-root "$native" > "$inventory"
for profile in dev release; do
  opam exec --root .opam-root --switch . -- dune build -j 1 --profile "$profile" @all || exit 1
  opam exec --root .opam-root --switch . -- python3 -IB scripts/ci/native_images.py "$profile" "$inventory" || exit 1
done
```

Check the [image reports](continuous-integration.md#full-checks-and-release-evidence)
before accepting results. In a reused switch, changing `PG_BINDIR` and
`PKG_CONFIG_PATH` can leave an earlier libpq path in the compiled binding.
Even matching version strings can describe different files. If this
happens, follow the [binding repair](development.md#new-checkout),
rebuild the consumers and repeat the tests. These checks cover three
native libraries for the demo. Inventory the remaining target system
libraries and the actual service executable separately.

## Check each OCaml switch

The Linux container resolves its own dependencies. Run the [switch
audit](../scripts/ci/audit_switch.py) inside each build environment after
installation. From a checkout with the project switch, use

```sh
opam exec --root .opam-root --switch . -- python3 -I scripts/ci/audit_switch.py
```

Both scans use one switch export. The second substitutes only the installed
PostgreSQL binding identity with its upstream version so an advisory for
the upstream package can match. Either a finding or a scanner error fails
the check. The pinned scanner fetches public advisory data into a temporary
home. The two passes must use the same clean `generated-osv` checkout.

The `opam-audit-v1` record contains the installed package count, SHA-256
of the installed and upstream package lists, and the advisory Git revision.
Each list has one ASCII name, one space, its version and a newline per
package, sorted by name. Compare the [install inventory](continuous-integration.md#reproduce-locally)
with the selected build. These digests cover package identities only.
Source archives, native files, operating system packages and signed build
provenance need separate review.

## Other dependencies

The Darwin snapshot uses asn1-combinators 0.4.1 and x509 1.3.0. Check both the recorded switch and its upstream PostgreSQL binding identity with opam-audit. Audit the example frontend lock with npm audit and both HTTP benchmark modules with govulncheck. Review [third-party notices](../THIRD_PARTY_NOTICES.md) before distribution.
