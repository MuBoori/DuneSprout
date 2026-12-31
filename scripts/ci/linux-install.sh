#!/usr/bin/env bash
# Run only inside the disposable, unprivileged linux.Dockerfile build stage.
set -euo pipefail
[[ $(uname -sm) == "Linux x86_64" && $EUID != 0 ]]
[[ $PWD == /home/ubuntu/src && ! -e .git ]]
for path in _build _opam .opam-root .postgres; do
  if [[ -e $path || -L $path ]]; then
    echo "Unexpected build input $path" >&2
    exit 1
  fi
done
[[ $(opam --version) == 2.6.1 ]]
export OPAMROOT="$PWD/.opam-root"
export FRAMEWORK_OPENSSL_PREFIX="$PWD/.postgres/openssl"
export FRAMEWORK_ARGON2_PREFIX="$PWD/.postgres/argon2"
export PG_BINDIR="$PWD/.postgres/install/bin"
export PATH="$PG_BINDIR:$PATH"
export PKG_CONFIG_PATH="$PWD/.postgres/install/lib/pkgconfig:$FRAMEWORK_OPENSSL_PREFIX/lib/pkgconfig"
export LD_LIBRARY_PATH="$PWD/.postgres/install/lib"

# The disposable container provides isolation. Never require privileged Docker
# or nested user namespaces for bubblewrap.
opam init --bare --no-setup --disable-sandboxing --yes
opam switch create . ocaml-base-compiler.5.5.2 --yes --no-install
# Compiler output alone can exhaust BuildKit's log limit before tests run.
if ! python3 scripts/provision_native.py --jobs "$OPAMJOBS" > ../native-build.log 2>&1; then
  tail -n 80 ../native-build.log >&2
  exit 1
fi
grep -E '^(Verified |Installed verified native dependencies)' ../native-build.log
mkdir ../inventory
python3 -B scripts/native_sbom.py > ../inventory/native.cdx.json
opam repository add framework-local ./config/opam-repository --this-switch --rank=1
opam lint ./*.opam
opam install . --deps-only --with-test --yes --no-depexts
opam list --installed --columns=name,version --color=never | tee ../inventory/opam.txt
opam exec -- bash scripts/ci/verify-install.sh --inventory
