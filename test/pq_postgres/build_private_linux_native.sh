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
sha256sum -c - <<'SUMS'
a89fd70efbad6a08c7dbed8d4872e3af30170d9e5ca9dc7906523be95b4e692d  postgresql-19.0.tar.bz2
809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03  openssl-3.5.10.tar.gz
36b26ef0700504923089b4920e0bd704ff03de750515c90399cbc69bf43aed6d  debian/bison_2%3a3.8.2+dfsg-1+b2_arm64.deb
2b5f5aa509bc12ef82cc42b854704ff538efabea9824b49ed53418f1eba43d51  debian/flex_2.6.4-8.2+b4_arm64.deb
6f1cd89c9f42844682e2aa8529511f53ad44d4ecb0f1df459a7302be0e1d4f85  debian/m4_1.4.19-8_arm64.deb
2c2a48ed62307c0bddde95ee08f51b8becbd80cf54f42a602cc11a90a202bc7c  7b8b76968ed09e0d9b9e4a920f269c4b639953f9.patch
507437f7344d6bcf6b4255c9e8d16f4799b0e75f205561f2881d042990d016ae  efa1372d949a1ceb61063aa4cd9fb89caeca1257.patch
2e334e3f4d2ec7c7d96ada0a9540a41048409e9c24db55db6975313dd8ad64e9  1de0360563458bbcef1f0411bef00824f04601e1.patch
a5a735bae0b31036c0913b0375b7724695c62a234bd9ab762d8a6bac9e372e28  9174ab1d126ac2b10b38c9ca825fa7330f4250f1.patch
ce39035f8708c740eccff97f7798ecb285037f14cc890ed719d4977a96841da1  f89bf3e87a0927178b054f1de40df9b84c83b2f2.patch
67fbbfa565cb4f00162f4892b61312c65af168c62efbf8cf4dbe3c5304c057a9  03ac1828829ae7f5cc5a382cf91856ec474dd3b0.patch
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
  # Same ordered library-only patches and postimages as scripts/provision_native.py.
  for fix in \
    7b8b76968ed09e0d9b9e4a920f269c4b639953f9.patch \
    efa1372d949a1ceb61063aa4cd9fb89caeca1257.patch \
    1de0360563458bbcef1f0411bef00824f04601e1.patch \
    9174ab1d126ac2b10b38c9ca825fa7330f4250f1.patch \
    f89bf3e87a0927178b054f1de40df9b84c83b2f2.patch \
    03ac1828829ae7f5cc5a382cf91856ec474dd3b0.patch; do
    awk '/^diff --git / {copy = ($3 ~ /^a\/(crypto|providers|ssl)\//)} copy' "/inputs/$fix" > "$build/backport.diff"
    patch -f -F 0 -p1 < "$build/backport.diff"
  done
  sha256sum -c - <<'PATCHED'
fecae64f51bfe03af5460e84d94a0e33bbfb404c3148935611b55aaea9c36ebf  crypto/rsa/rsa_ossl.c
cfc440aea196857eb02519aca51b572069fba655f16ec39b5d14bfe59b69acf5  crypto/x509/v3_addr.c
5dcc4264af57bacc40bf874b652f9157e51c722c6677dfba7ebb2c19aa0d704f  crypto/x509/v3_asid.c
302d3087dbacf37ae85fca1d7e6685fe7941fd83972123f91d68f4717fd62508  providers/implementations/ciphers/cipher_aes_ccm_hw_s390x.inc
c903d5754868133c9f0836486e015c0d1454ba96b46ac4ae93b49d7aee149b89  providers/implementations/ciphers/ciphercommon_ccm.c
0cf00ea9f3599b04b46c58b93762bf262bda7e3ac93120259caa5f45e5544df9  providers/implementations/ciphers/ciphercommon_ccm_hw.c
b8896e45ad51a717e1e781e6fbeb605bf62f56b2b4d8dee2733b484a4af1f672  providers/implementations/include/prov/ciphercommon_ccm.h
440d7ea6ef476ef5048ddafd700e5c0710e680b4def0537f97395edc9dccef19  ssl/ssl_local.h
859f6cf26986c4417de6a4adb3f8d6539177ab17c4d2291af5cbbf01f8001f52  ssl/statem/statem_dtls.c
76947587a096f3066f1270a6af9a4b09d7400caed53d459fad5f764fb2fe07c0  ssl/statem/statem_lib.c
PATCHED
  sed -i 's/^BUILD_METADATA=$/BUILD_METADATA=ds.1/' VERSION.dat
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
