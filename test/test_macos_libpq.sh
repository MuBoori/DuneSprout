#!/bin/sh
# Model a keg-only libpq path prepended by opam, without installing Homebrew.
set -eu
pg=${PG_BINDIR:?}
lib=$(cd "$pg/../lib" && pwd -P)
shadow=$(mktemp -d)
unsafe="$shadow/unsafe;path"
cleanup() {
  rm -f "$shadow/libpq.pc" "$unsafe/lib/pkgconfig"
  for dir in "$unsafe/lib" "$unsafe/bin" "$unsafe" "$shadow"; do
    if [ -d "$dir" ]; then rmdir "$dir"; fi
  done
}
trap cleanup EXIT
cat > "$shadow/libpq.pc" <<'PC'
Name: libpq
Description: unrelated client
Version: 99.0
libdir=/unqualified/lib
Libs: -L${libdir} -lpq
PC
export PKG_CONFIG_PATH="$shadow:$lib/pkgconfig"
test "$(pkg-config --variable=libdir libpq)" = /unqualified/lib
. ./scripts/macos-libpq.sh
probe=$(command -v "$PKG_CONFIG")
query() {
  env -i PKG_CONFIG_PATH="$PKG_CONFIG_PATH" "$probe" "$PKG_CONFIG_ARGN" "$1" libpq
}
query --print-errors
test "$(query --variable=libdir)" = "$lib" || {
  echo "The binding would select the unqualified libpq" >&2
  exit 1
}
test "$("$PKG_CONFIG" "$PKG_CONFIG_ARGN" --modversion libpq)" = "$("$pg/pg_config" --version | awk '{print $2}')"
test "$(query --libs-only-L | awk '{print $1}')" = "-L$lib"
test "$(query --cflags-only-I | awk '{print $1}')" = "-I${lib%/lib}/include"
if (PG_BINDIR="$shadow/bin"; . ./scripts/macos-libpq.sh) >/dev/null 2>&1; then
  echo "Missing provisioned libpq fell back to another client" >&2
  exit 1
fi
mkdir -p "$unsafe/bin" "$unsafe/lib"
ln -s "$lib/pkgconfig" "$unsafe/lib/pkgconfig"
if (PG_BINDIR="$unsafe/bin"; . ./scripts/macos-libpq.sh) >/dev/null 2>&1; then
  echo "Unsafe shell path accepted" >&2
  exit 1
fi
echo "libpq discovery resisted a prepended client and refused a missing prefix"
