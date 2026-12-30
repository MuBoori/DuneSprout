#include <caml/mlvalues.h>
#include "json_scan.h"

/* [@@noalloc]: no allocation, raising, OCaml callback, runtime unlock or
   retained pointer. The runtime lock protects the borrowed string throughout
   this short call. The two-value ABI is also used by bytecode consumers. */
CAMLprim value framework_json_first_escape(value text, value start) {
  const mlsize_t length = caml_string_length(text);
  const intnat offset = Long_val(start);
  if (offset < 0 || (uintnat)offset > length) return Val_long(length);
  return Val_long(framework_json_scan_bytes(
    (const unsigned char *)String_val(text), (size_t)length, (size_t)offset));
}
