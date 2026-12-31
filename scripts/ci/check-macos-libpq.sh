#!/bin/sh
# Verify the actual installed stubs, not just metadata from the build shell.
set -eu
lib=$(cd "${PG_BINDIR:?}/../lib" && pwd -P)
client="$lib/libpq.5.dylib"
test -f "$client"
stubs="${OPAM_SWITCH_PREFIX:?}/lib/stublibs/dllpostgresql_stubs.so"
linked=$(otool -L "$stubs")
selected=$(printf '%s\n' "$linked" | awk '/\/libpq(\.[0-9]+)*\.dylib / {sub(/^[ \t]+/, ""); sub(/ \(compatibility version.*/, ""); print}')
test "$selected" = "$client" || {
  echo "The installed PostgreSQL binding did not link the provisioned libpq" >&2
  exit 1
}
deps=$(otool -L "$client")
if printf '%s\n' "$deps" | grep -Eq '/lib(ssl|crypto)(\.[0-9]+)*\.dylib '; then
  echo "The PostgreSQL client unexpectedly links a TLS library" >&2
  exit 1
fi
echo "Installed PostgreSQL stubs link the provisioned private-socket client"
