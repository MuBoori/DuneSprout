#!/bin/sh
# Run only in the disposable, network-disabled build container documented
# in docs/verification/pq-postgres-private-docker.md.
set -eu
umask 022
test "$(uname -m)" = aarch64
test -d /build
test -d /opt/framework-pq
test -z "$(ls -A /opt/framework-pq)"

cd /inputs
sha256sum -c <<'SUMS'
a89fd70efbad6a08c7dbed8d4872e3af30170d9e5ca9dc7906523be95b4e692d  postgresql-19.0.tar.bz2
809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03  openssl-3.5.10.tar.gz
36b26ef0700504923089b4920e0bd704ff03de750515c90399cbc69bf43aed6d  debian/bison_2%3a3.8.2+dfsg-1+b2_arm64.deb
2b5f5aa509bc12ef82cc42b854704ff538efabea9824b49ed53418f1eba43d51  debian/flex_2.6.4-8.2+b4_arm64.deb
6f1cd89c9f42844682e2aa8529511f53ad44d4ecb0f1df459a7302be0e1d4f85  debian/m4_1.4.19-8_arm64.deb
SUMS
dpkg -i /inputs/debian/bison_2%3a3.8.2+dfsg-1+b2_arm64.deb \
  /inputs/debian/flex_2.6.4-8.2+b4_arm64.deb \
  /inputs/debian/m4_1.4.19-8_arm64.deb
gcc -dumpfullversion
bison --version | head -n 1
flex --version
m4 --version | head -n 1

stage=/opt/framework-pq
build_openssl() (
  prefix="$stage/$1"
  shift
  build=$(mktemp -d /build/openssl-XXXXXX)
  cd "$build"
  tar -xzf /inputs/openssl-3.5.10.tar.gz
  cd openssl-3.5.10
  perl Configure linux-aarch64 "--prefix=$prefix" "--openssldir=$prefix/ssl" \
    --libdir=lib shared no-engine no-legacy no-tests "$@"
  make -j2
  make install_sw
  LD_LIBRARY_PATH="$prefix/lib" "$prefix/bin/openssl" version
  cd /build
  rm -rf "$build"
)

# Stock PostgreSQL initializes temporary DH using a deprecated OpenSSL API.
# Preserve compatibility in the server library and a separate strict client.
build_openssl openssl-server
build_openssl openssl-client no-deprecated

cd /build
python3 -c 'import tarfile; tarfile.open("/inputs/postgresql-19.0.tar.bz2").extractall(filter="data")'
cd postgresql-19.0
ssl="$stage/openssl-server"
CPPFLAGS="-I$ssl/include" LDFLAGS="-L$ssl/lib -Wl,-rpath,$ssl/lib" \
  PKG_CONFIG_PATH="$ssl/lib/pkgconfig" ./configure "--prefix=$stage/postgres" \
    --with-ssl=openssl --without-icu --without-readline --without-zlib
make -j2
make install
"$stage/postgres/bin/postgres" --version
"$stage/postgres/bin/pg_config" --configure
ldd "$stage/postgres/bin/postgres" > "$stage/postgres-linkage.txt"
grep -F "libssl.so.3 => $ssl/lib/libssl.so.3" "$stage/postgres-linkage.txt"
grep -F "libcrypto.so.3 => $ssl/lib/libcrypto.so.3" "$stage/postgres-linkage.txt"
sha256sum "$stage/postgres/bin/postgres" "$stage/postgres/bin/psql" \
  "$stage/openssl-server/lib/libssl.so.3" "$stage/openssl-server/lib/libcrypto.so.3" \
  "$stage/openssl-client/lib/libssl.so.3" "$stage/openssl-client/lib/libcrypto.so.3" \
  > "$stage/native-artifacts.sha256"
touch "$stage/build-complete"
df -h /build /opt/framework-pq
