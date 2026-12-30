#include <stdio.h>
#include <openssl/pem.h>
#include <openssl/x509.h>
#include <openssl/evp.h>

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    BIO *input = BIO_new_file(argv[1], "r");
    if (!input) return 2;
    X509 *cert = PEM_read_bio_X509(input, NULL, NULL, NULL);
    BIO_free(input);
    if (!cert) return 2;
    int digest = NID_undef, key = NID_undef;
    int ok = X509_get_signature_info(cert, &digest, &key, NULL, NULL);
    int mapped = NID_undef;
    int legacy = OBJ_find_sigid_algs(X509_get_signature_nid(cert), &mapped, NULL);
    printf("openssl=%s cert_signature_mldsa65=%d signature_info=%d mdnid_undefined=%d digest_available=%d legacy_lookup=%d legacy_mapped_undefined=%d\n",
            OpenSSL_version(OPENSSL_VERSION), X509_get_signature_nid(cert) == NID_ML_DSA_65,
            ok, digest == NID_undef, EVP_get_digestbynid(digest) != NULL, legacy, mapped == NID_undef);
    X509_free(cert);
    return 0;
}
