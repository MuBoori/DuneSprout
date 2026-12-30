# Argon2id provider qualification

Reference libargon2 20190702 propagated a refused workspace allocation and matched the public Argon2id vector. The installed Homebrew arm64 library and a sanitizer build from the pinned upstream source passed the same standalone checks. This evidence covers the proposed one-thread profile and the native calls exercised here. The OCaml binding, application admission, packaging on other hosts, and worker cancellation still require integration evidence.

## Provenance

- Upstream release `20190702` points to commit `62358ba`. The [upstream release](https://github.com/P-H-C/phc-winner-argon2/releases/tag/20190702) and [Homebrew formula metadata](https://formulae.brew.sh/api/formula/argon2.json) identify the source. The metadata publishes the same archive digest and lists no patches.
- `/opt/homebrew/opt/argon2` resolves to `../Cellar/argon2/20190702_1`. Its receipt identifies the stable arm64 Homebrew bottle. The installed formula records the same source pin, and `cmp` confirmed the installed header matches the extracted upstream header byte for byte.
- `otool -L` recorded the probe's dependency on `/opt/homebrew/opt/argon2/lib/libargon2.1.dylib`. With the dynamic loader override variables unset, `DYLD_PRINT_LIBRARIES=1` recorded the loaded file as `/opt/homebrew/Cellar/argon2/20190702_1/lib/libargon2.1.dylib`.
- Evidence was collected on arm64 macOS 27.2 (26B123) with Apple Clang 21.0.0 (clang-2100.4.1.1). The archive and installed bottle are distinct artifacts. The runtime probe exercised the installed binary directly.

| Artifact | SHA-256 |
| --- | --- |
| `.audit/argon2/phc-winner-argon2-20190702.tar.gz` | `daf972a89577f8772602bf2eb38b6a3dd3d922bf5724d45e7f9589b5e830442c` |
| Installed `libargon2.1.dylib` | `f0df8f0e525b9aa16695589f04fb93e384a73cda8a2abcec4b571ab72bb85143` |
| Installed `argon2.h` | `df20cb726a2fe6bccc736b81ea0d86219766a0d17f1794c19e048a34830ca1cc` |
| Upstream `src/argon2.c` | `72a93deebc5fd76bec0c6d300a2d92b500fb354b26babbddbc6d8b88681e663d` |
| Upstream `src/core.c` | `0f53eb2370f8971f04fcf043b8083bf81d1530c48b2ead71c0b6c4e22a01aeec` |
| Upstream `src/ref.c` | `4ec47b080c22f4ee416b9dbcfae70ee6007fcfba427f870d7b84395846fa1bc7` |
| Upstream `src/blake2/blake2b.c` | `52519ccbc1e48f489ff444091f630d05dadcc8f1ee61c5b7361e3a9618299c9a` |
| `.audit/argon2/qualification.c` | `ed5c962f57564adfbe9d7b78d92938205f2d6f855ff9dfd0b2f6b3f813859075` |
| `.audit/argon2/qualification-homebrew` | `13374bae8e4cd1d49294b967ea293019c892c8a9060fd3b453da558c315bc388` |
| `.audit/argon2/qualification-source-sanitized` | `b6236cd946451c15a9d519fb0157f23b767eab678ff0dff4187d820dd110dc40` |

## Fixed-profile source trace

The framework password call should construct `argon2_ctx(&context, Argon2_id)` with version `ARGON2_VERSION_13` (`0x13`, decimal 19), 65,536 KiB memory, 3 passes, 4 lanes, 1 processing thread, a 16-byte salt and a 32-byte writable output. The call should initialize the context locally from bounded inputs. The library accepts other legal costs and lengths, and `validate_inputs` does not check the version field. The framework must assign all profile fields itself.

| Release source | Finding |
| --- | --- |
| `src/argon2.c:39–97` | `argon2_ctx` propagates validation, initialization, and fill-stage return values. At 65,536 KiB and four lanes, the segment length is 4,096 blocks and the effective workspace is 65,536 blocks of 1,024 bytes each. |
| `src/core.c:89–124, 612–647` | The allocator checks multiplication overflow and requires a non-null returned workspace. It discards the callback's integer result. The callback must set `*memory = NULL` before attempting allocation and leave it null on any failure. A null allocation produces `ARGON2_MEMORY_ALLOCATION_ERROR` (`-22`), before password hashing or output writes. It does not call the release callback on that path. The successful path wipes the workspace before handing it to the callback. |
| `src/core.c:260–275, 376–385` | The selected one-thread path processes the four lanes serially within each slice. Its loops call `fill_segment` and allocate no further workspace or thread structures. The multi-thread path with its own allocation and thread failure branches is outside this profile. |
| `src/core.c:155–186, 515–609` | Initial hashing uses a local BLAKE2b state and a 64-byte digest. Lane initialization expands a 72-byte seed into a 1,024-byte block. Finalization derives the fixed 32-byte tag from a 1,024-byte block, clears its intermediate block buffers and releases the workspace. These calls discard internal BLAKE2 status values. |
| `src/blake2/blake2b.c:73–116, 224–388` | The reachable failure checks cover null pointers, invalid lengths, and use of a finalized state. Each hash uses a freshly initialized stack state, live buffers, and valid fixed lengths. For lane expansion, the long-hash routine uses successive local 64-byte digests with a valid final digest extent. It does no allocation, dispatch, I/O or provider fetch. Under the fixed validated context and ordinary memory safety assumptions, the discarded return values have no reachable resource failure path. |
| `src/core.c:388–513, 567–577, 621–631` | Validation and workspace allocation happen before password clearing. With `ARGON2_FLAG_CLEAR_PASSWORD`, the owned password is wiped after initial absorption and `pwdlen` is reset to zero. Early errors leave it untouched. Retain the original allocation length outside the context and wipe on every wrapper exit. |

The allocator and deallocator should only handle the fixed 67,108,864-byte workspace. Pair the allocation and free functions and use a non-elidable cleanse of the full known capacity before freeing. This independently protects the workspace even if the library's process-global `FLAG_clear_internal_memory` setting changes. Pass only a writable native-owned password copy to `CLEAR_PASSWORD`. Keep the native output private and cleanse it on failure. Source inspection identifies stack intermediates without explicit cleanup, including the compression temporaries in `src/ref.c:39–81` and the long-hash intermediate arrays in `src/blake2/blake2b.c:359–386`. The scope of the wipe evidence is the owned input and workspace. Process termination on OS memory exhaustion remains outside recoverable C return codes.

## Reproduction

Run these commands from the repository root. All generated files live under ignored audit paths.

```sh
mkdir -p .audit/argon2
curl --fail --show-error --silent --location --max-time 30 \
  --output .audit/argon2/phc-winner-argon2-20190702.tar.gz \
  https://github.com/P-H-C/phc-winner-argon2/archive/20190702.tar.gz
printf '%s  %s\n' \
  daf972a89577f8772602bf2eb38b6a3dd3d922bf5724d45e7f9589b5e830442c \
  .audit/argon2/phc-winner-argon2-20190702.tar.gz | shasum -a 256 -c -
tar -xzf .audit/argon2/phc-winner-argon2-20190702.tar.gz -C .audit/argon2
argon_src=.audit/argon2/phc-winner-argon2-20190702
cmp "$argon_src/include/argon2.h" /opt/homebrew/opt/argon2/include/argon2.h

cc -std=c11 -O2 -Wall -Wextra -Werror -I/opt/homebrew/opt/argon2/include \
  .audit/argon2/qualification.c /opt/homebrew/opt/argon2/lib/libargon2.1.dylib \
  -o .audit/argon2/qualification-homebrew
otool -L .audit/argon2/qualification-homebrew
env -u DYLD_LIBRARY_PATH -u DYLD_FALLBACK_LIBRARY_PATH -u DYLD_INSERT_LIBRARIES \
  DYLD_PRINT_LIBRARIES=1 .audit/argon2/qualification-homebrew

cc -std=c11 -O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all \
  -pthread -I"$argon_src/include" -I"$argon_src/src" .audit/argon2/qualification.c \
  "$argon_src/src/argon2.c" "$argon_src/src/core.c" "$argon_src/src/blake2/blake2b.c" \
  "$argon_src/src/thread.c" "$argon_src/src/encoding.c" "$argon_src/src/ref.c" \
  -o .audit/argon2/qualification-source-sanitized
.audit/argon2/qualification-source-sanitized
```

The harness uses the [RFC 9106 §5.3 Argon2id vector](https://www.rfc-editor.org/rfc/rfc9106.html#section-5.3) at 32 KiB with its public test password, salt, secret, and associated data. It also tests the exact 65,536 KiB profile against an independent positive result from the local OpenSSL CLI. That comparison is a successful-output cross-check only. The allocator-failure tests use libargon2 directly.

```sh
.postgres/openssl/bin/openssl kdf -provider default -propquery provider=default \
  -kdfopt hexpass:0101010101010101010101010101010101010101010101010101010101010101 \
  -kdfopt hexsalt:02020202020202020202020202020202 \
  -kdfopt memcost:65536 -kdfopt iter:3 -kdfopt lanes:4 -kdfopt threads:1 \
  -kdfopt version:19 -keylen 32 ARGON2ID
```

Both probes exited 0 with the following output. The upstream C build emitted four Apple SDK deprecation warnings for `sprintf` in `src/encoding.c`. The harness uses raw `argon2_ctx` and does not enter that encoding API. The source probe emitted no address or undefined behavior sanitizer diagnostics.

```text
PASS RFC 9106 section 5.3 vector using four lanes and one thread
PASS fixed profile used and cleared exactly 67108864 workspace bytes
PASS allocation failure returned -22 before reading the password or writing the output
PASS short or missing output and unpaired callbacks fail before allocation
PASS 31-byte output is valid for the library and requires wrapper-level rejection
```
