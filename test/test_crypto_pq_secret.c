/* Test executable only. Comparison to a published known answer never exports
   the native shared secret into a managed string. */
#include "native_support.h"
#include <caml/custom.h>
#include <caml/mlvalues.h>
#include <openssl/crypto.h>

CAMLprim value test_pq_known_secret(value owner, value secret, value expected)
{
    fw_guard guard = {0};
    bool equal = caml_string_length(expected) == FW_TOKEN_BYTES
        && fw_guard_read_token(&guard, *(fw_context **)Data_custom_val(owner),
                               *(fw_secret **)Data_custom_val(secret))
        && CRYPTO_memcmp(guard.token, String_val(expected), FW_TOKEN_BYTES) == 0;
    fw_guard_clear(&guard);
    return Val_bool(equal);
}
