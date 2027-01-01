#!/bin/sh
# Hosted Linux only. Keep the browser driver out of the switch, application
# and ordinary test suite. The explicit browser alias fails on missing tools.
set -eu
case "${1:-}" in dev|release) profile=$1 ;; *) exit 2 ;; esac
test "${RUNNER_OS:-}" = Linux
test "$(id -u)" != 0
umask 077
browser=$(command -v google-chrome || command -v chromium)
test -x "$browser"
venv=$(mktemp -d "${RUNNER_TEMP:?}/account-browser.XXXXXXXX")
python3 -m venv "$venv"
export PATH="$venv/bin:$PATH" FRAMEWORK_TEST_CHROME="$browser" EIO_BACKEND=posix
python3 -m pip --isolated --disable-pip-version-check install --no-cache-dir \
  --no-deps --only-binary=:all: --require-hashes -r scripts/ci/browser-requirements.txt
opam exec -- python3 -c 'import websocket; print("Chrome driver", websocket.__version__)'
opam exec -- dune build -j 1 --profile "$profile" --force @test/account_browser @test/owner_notes/browser
opam exec -- python3 -B test/application_skeleton/test_authenticated.py --profile "$profile" --both
