#!/bin/sh
# Model a keg-only libpq path prepended by opam, without installing Homebrew.
set -eu
pg=${PG_BINDIR:?}
lib=$(cd "$pg/../lib" && pwd -P)
shadow=$(mktemp -d)
trap 'rm -f "$shadow/libpq.pc"; rmdir "$shadow"' EXIT
cat > "$shadow/libpq.pc" <<'PC'
Name: libpq
Description: unrelated client
Version: 99.0
libdir=/unqualified/lib
Libs: -L${libdir} -lpq
PC
export PKG_CONFIG_PATH="$shadow:$lib/pkgconfig"
test "$(pkg-config --variable=libdir libpq)" = /unqualified/lib
test "$("${PKG_CONFIG:-pkg-config}" --variable=libdir libpq)" = "$lib" || {
  echo "The binding would select the unqualified libpq" >&2
  exit 1
}
test "$("${PKG_CONFIG:-pkg-config}" --modversion libpq)" = "$("$pg/pg_config" --version | awk '{print $2}')"
test "$("${PKG_CONFIG:-pkg-config}" --libs-only-L libpq | awk '{print $1}')" = "-L$lib"
if PG_BINDIR="$shadow/bin" "${PKG_CONFIG:-pkg-config}" --libs libpq >/dev/null 2>&1; then
  echo "Missing provisioned libpq fell back to another client" >&2
  exit 1
fi
echo "libpq discovery resisted a prepended client and refused a missing prefix"
