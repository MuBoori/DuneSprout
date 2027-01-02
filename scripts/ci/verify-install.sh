#!/usr/bin/env bash
# Run under opam exec in the source archive, outside the installed consumers.
set -euo pipefail
unset OCAMLPATH DUNE_BUILD_DIR
export EIO_BACKEND=posix
[[ $(ocamlc -version) == 5.5.2 ]]
[[ $(ocamlfind query -format '%v' postgresql) == 5.4.0+framework1 ]]
ocamlfind query postgresql.framework-bytecode-abi1
dune --version
"$PG_BINDIR/postgres" --version
dune build --root . --profile release @test/discovery @test/ci_smoke @install
source_root=$PWD
if [[ ${1:-} == --inventory ]]; then
  # This path is reserved for the fresh, unprivileged Linux build stage.
  [[ $source_root == /home/ubuntu/src && $(uname -sm) == "Linux x86_64" && $EUID != 0 ]]
  work=/home/ubuntu/install-check
  mkdir -m 700 -- "$work"
else
  work=$(mktemp -d)
fi
trap 'rm -rf -- "$work"' EXIT
prefix="$work/prefix"
dune install --root . --profile release --prefix "$prefix"
for manifest in framework-*.opam; do
  cmp LICENSE "$prefix/doc/${manifest%.opam}/LICENSE"
done
for notice in COPYING COPYING.LESSER COPYING.LINKING README.md upstream.patch; do
  cmp "lib/postgresql_driver/$notice" "$prefix/doc/framework-db/driver/$notice"
done
export OCAMLPATH="$prefix/lib"
export PATH="$prefix/bin:$PATH"
cd "$work"
[[ $(ocamlfind query framework-db) == "$prefix/lib/framework-db" ]]
if [[ $(uname -s) == Linux ]]; then
  # Check installed runtime paths without help from the build environment.
  unset LD_LIBRARY_PATH
  ldd "$prefix/bin/framework-demo" > linkage.txt
  cat linkage.txt
  if grep -Fq 'not found' linkage.txt; then exit 1; fi
  # Require the selected images, even if another system library has the same ABI.
  check_library() {
    local soname=$1 expected=$2 actual
    actual=$(awk -v name="$soname" '$1 == name && $2 == "=>" {print $3}' linkage.txt)
    [[ -f "$expected" && "$actual" -ef "$expected" ]] || {
      echo "Unexpected resolution for $soname" >&2
      exit 1
    }
  }
  check_library libpq.so.5 "$PG_BINDIR/../lib/libpq.so.5"
  check_library libcrypto.so.3 "$FRAMEWORK_OPENSSL_PREFIX/lib/libcrypto.so.3"
  check_library libargon2.so.1 "$FRAMEWORK_ARGON2_PREFIX/lib/libargon2.so.1"
fi
framework-demo inspect --json > inspect.json
framework-demo capabilities --json > capabilities.json
for command in dsprout framework-new; do
  test "$(command -v "$command")" = "$prefix/bin/$command"
  "$command" --help=plain > "$command.help"
  grep -Fq "$command" "$command.help"
  "$command" --guide queue --json > "$command.guide"
  "$command" plain-notes --preview --json > "$command.preview"
done
cmp dsprout.guide framework-new.guide
cmp dsprout.preview framework-new.preview
cmp "$prefix/bin/dsprout" "$prefix/bin/framework-new"
test ! -e plain-notes
dsprout new plain-notes --json > plain.json
dsprout new private-notes --authenticated --json > private.json
for app in plain-notes private-notes; do
  (
    cd "$app"
    package="app-$app"
    lock="$package.opam.locked"
    test -s "$lock"
    grep -Fq '"postgresql" {= "5.4.0+framework1"}' "$lock"
    grep -Fq '"ocaml" {= "5.5.2"}' "$lock"
    for profile in dev release; do
      dune build --root . --profile "$profile" @verify "$package.install"
      dune install --root . --profile "$profile" --prefix "$work/installed-$app-$profile" "$package"
    done
  )
done
python3 -IB "$source_root/scripts/ci/install_inventory.py" starters "$work" > starter-notices.txt
(cd private-notes && dsprout account:setup --help=plain > ../setup.help)
grep -Fq 'dsprout account:setup' setup.help
python3 -B "$source_root/test/application_skeleton/test_dsprout.py"
if [[ ${1:-} == --inventory ]]; then
  cp starter-notices.txt "$source_root/../inventory/starter-notices.txt"
  python3 -IB "$source_root/scripts/ci/native_images.py" installed \
    "$source_root/../inventory/native.cdx.json" --demo "$prefix/bin/framework-demo" \
    --review-images "$source_root/../native" \
    > "$source_root/../inventory/native-images.txt"
  python3 -I "$source_root/scripts/ci/install_inventory.py" inventory "$prefix" > "$source_root/../inventory/installed.json"
  # Only the isolated Linux build can retain a private review copy.
  retained="$source_root/../prefix"
  [[ ! -e "$retained" && ! -L "$retained" ]]
  mv -T -- "$prefix" "$retained"
  python3 -I "$source_root/scripts/ci/install_inventory.py" inventory "$retained" | cmp - "$source_root/../inventory/installed.json"
fi
echo "Installed public and authenticated starters verified in dev and release"
