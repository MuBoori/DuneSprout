# Source in the dependency installation subshell only. Dune Configurator
# can launch pkgconf with just PKG_CONFIG_PATH, including Homebrew first.
# The binding also uses these arguments in a shell for its version query.
dsprout_libpq_config() {
  local lib
  lib=$(cd "${PG_BINDIR:?}/../lib" && pwd -P) || return 1
  case "$lib" in
    *[!a-zA-Z0-9_./-]*) echo "Unsafe PostgreSQL build path" >&2; return 1 ;;
  esac
  test -f "$lib/pkgconfig/libpq.pc" || return 1
  export PKG_CONFIG=pkgconf PKG_CONFIG_ARGN="--with-path=$lib/pkgconfig"
  test "$(pkgconf "$PKG_CONFIG_ARGN" --variable=libdir libpq)" = "$lib" || {
    echo "Expected the provisioned PostgreSQL client" >&2
    return 1
  }
}
dsprout_libpq_config
