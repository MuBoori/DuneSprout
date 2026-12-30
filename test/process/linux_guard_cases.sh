#!/bin/sh
# Every check of the process guard that only Linux can judge (outbound-02 Task 3).
#
#   sh test/process/linux_guard_cases.sh [SOURCE_ROOT]
#
# Run it as an ordinary user, without CAP_SYS_PTRACE and CAP_SYS_RESOURCE, in a
# container or on a host whose process limit is at least 2048. no_new_privs
# must not be set yet, so not under docker's "--security-opt
# no-new-privileges": every process would inherit it, and no test could tell
# whether the guard sets it. The script refuses to start in that state.
# It needs python3 (3.11 or later), nm and a C compiler (CC, by default cc),
# and no network. It writes only to a new directory under TMPDIR.
#
# 1. The build with the provenance record, and the symbol check.
# 2. test_guard.py with all its cases. "NOT RUN" may name macOS cases only.
# 3. guard_mutants.py: the Linux-only mutants and those both systems judge.
# The last line is "linux guard cases: passed", with exit status 0, or a failure.
set -eu
root=$(cd "${1:-$(dirname "$0")/../..}" && pwd)
cc=${CC:-cc}
guard=$root/lib/process_guard/native
tests=$root/test/process
fail() { echo "linux guard cases: FAILED: $1"; exit 1; }
[ "$(uname -s)" = Linux ] || fail "this is not Linux"
[ "$(id -u)" != 0 ] || fail "run as an ordinary user"
privileges=$(sed -n 's/^NoNewPrivs:[[:space:]]*//p' /proc/self/status)
[ "$privileges" = 0 ] || fail "NoNewPrivs is '$privileges' here, not 0: start without no-new-privileges"
echo "kernel $(uname -r) $(uname -m), user $(id -u), $(grep CapEff /proc/self/status), process limit $(ulimit -u 2>/dev/null || echo unknown)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
# $cc may hold flags, as dune's %{cc} does.
python3 -B "$guard/build_guard.py" --source "$guard/guard.c" -- $cc || fail "build"
cat provenance-v1.json
python3 -B "$tests/test_guard_symbols.py" framework-process-guard "$guard/guard.c" -- $cc || fail "symbols"
python3 -B "$tests/guard_build.py" fixture "$tests/guard_fixture.c" fixture -- $cc || fail "fixture build"
for variant in unkillable late unwatched drowsy sleepy halting unadopted unlisted few; do
  python3 -B "$tests/guard_build.py" $variant "$guard/guard.c" $variant -- $cc || fail "$variant build"
done
python3 -B "$tests/test_guard.py" framework-process-guard fixture unkillable late unwatched drowsy sleepy halting unadopted unlisted few >cases.log 2>&1 || { cat cases.log; fail "cases"; }
cat cases.log
if grep '^NOT RUN' cases.log | grep -v '(darwin only)$'; then fail "a Linux case was not run"; fi
python3 -B "$tests/guard_mutants.py" "$guard/guard.c" -- $cc || fail "mutants"
echo "linux guard cases: passed"
