# Public PQ known-answer fixtures

These hexadecimal values come from OpenSSL 3.5.10, commit `938b2b47eb2a7c2d12fd0f23aa14b560249883ca`. The release archive SHA-256 is `809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03`. Each record identifies its archived filename, starting line and case. The ACVP files credit NIST ACVP-Server, FIPS 203/204 internalProjection sample version 42. [Pinned OpenSSL source files](https://github.com/openssl/openssl/tree/938b2b47eb2a7c2d12fd0f23aa14b560249883ca/test/recipes/30-test_evp_data) · [NIST ACVP samples and notice](https://github.com/usnistgov/ACVP-Server)

| File | Coverage | SHA-256 of this JSON file |
| --- | --- | --- |
| `mlkem768.json` | ACVP keygen and encap 26, valid decap 86 and implicit rejection 88. The seed-only interoperability record uses the first BoringSSL keygen case and its matching published ciphertext and secret. | `ebdbfca39be9cdc2d58db1dca71ecdc7decd90fd50abfe51847a2a2a11293deb` |
| `mldsa65.json` | ACVP keygen 26, pure external hedged signing 211, valid verification 33 and invalid verification 35, including exact contexts. | `1a6af136908ca4f1ac12a4357c6633bcfa93c3fcbdd414152ad1174350e95bf0` |

For the seed-only record, the additional rejection result uses FIPS 203's SHAKE256(z || c′, 32), with the low bit of ciphertext byte zero flipped. It was computed independently with Python hashlib.

Data excerpted and reformatted as JSON. Copyright 2024–2026 The OpenSSL Project Authors. OpenSSL distributes the source files under Apache License 2.0. The archived BoringSSL cases retain their original provenance in the KEM fixture. NIST requests attribution and preservation of its public-service notice. [OpenSSL license](https://github.com/openssl/openssl/blob/938b2b47eb2a7c2d12fd0f23aa14b560249883ca/LICENSE.txt) · [BoringSSL source and license](https://boringssl.googlesource.com/boringssl/+/refs/heads/master/LICENSE) · [NIST notice](https://github.com/usnistgov/ACVP-Server#license)

The standalone C harness consumes eight ACVP cases. The OCaml integration tests compare both seed-derived public keys, compare native KEM decapsulation to the BoringSSL known answer, and exchange both ML-KEM ciphertexts and randomized ML-DSA signatures with the qualified OpenSSL CLI. Expanded keys and deterministic test entropy occur only in the provider harness and fixtures.

## Password hashing

| File | Source and coverage | SHA-256 of this JSON file |
| --- | --- | --- |
| `argon2id.json` | [RFC 9106 §5.3](https://www.rfc-editor.org/rfc/rfc9106.html#section-5.3) and two framework cases for the [fixed profile](../../../docs/verification/argon2-native-2026-12-04.md) and [rehash candidate](../../../docs/verification/argon2-rehash-candidate.md). | `825dd0b8d15864d9db07ccf56624d4c1817aa06354228bce3d832f84697724d2` |

The `rfc9106` record contains numeric test data from RFC 9106, copyright
2021 IETF Trust and the document authors. See the [RFC copyright notice](https://www.rfc-editor.org/rfc/rfc9106.html#copyright)
and [IETF Trust provisions](https://trustee.ietf.org/license-info/).
The two framework cases are separate from the RFC example.

## Symmetric provider and envelope fixtures

| File | Source and coverage | SHA-256 of this JSON file |
| --- | --- | --- |
| `hkdf.json` | RFC 5869 Appendix A.1, SHA-256 extract and expand. The pinned OpenSSL archive above supplies the numeric values in `evpkdf_hkdf.txt` (SHA-256 `23ada7293032361dd635a8eb27a4ddc06c742b954d42d535a3b9df1414384f46`). | `19085d9a656aca7e7169be68c15d4ce4f1da19576d058d0ee251eb454a6e432b` |
| `aes256gcm.json` | NIST CAVS 14.0 `gcmDecrypt256.rsp`, Count 0 and Count 2. Source archive SHA-256 `f9fc479e134cde2980b3bb7cddbcb567b2cd96fd753835243ed067699f26a023`, member SHA-256 `ed318735a517d5a85c82d2846c23dcf56e57a352fb0f0a163d9e7617a7bd12ad`. | `028ec5c8c320add3fb891dad0368f01d813d9a8cd088a0375774f37b94ca1fa7` |
| `envelope-v1.json` | Synthetic 99-byte wire and intermediate values calculated with Python cryptography 50.0.1, independently reconstructed with Apple CryptoKit. The 259-byte context exercises big-endian framing. Wire SHA-256 `6315bbece993ceab5e2060e55bce830b29898b83686037610c74590bf61f5035`. | `1d2aa88dc1e7ff17652549122a46b606848a215764d8a1e7e6a3327b31b2956a` |

RFC 5869 credits the IETF Trust and the authors. The OpenSSL source is Apache-2.0. The JSON excerpts contain numeric test data. NIST supplies its public CAVP records without warranty. [RFC 5869](https://www.rfc-editor.org/rfc/rfc5869.html#appendix-A.1) · [NIST GCM test archive](https://csrc.nist.gov/CSRC/media/Projects/Cryptographic-Algorithm-Validation-Program/documents/mac/gcmtestvectors.zip) · [NIST data terms](https://www.nist.gov/open/copyright-fair-use-and-licensing-statements-srd-data-software-and-technical-series-publications)
