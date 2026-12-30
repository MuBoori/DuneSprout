#ifndef FRAMEWORK_JSON_SCAN_H
#define FRAMEWORK_JSON_SCAN_H
#include <stddef.h>
#include <stdint.h>

#if defined(__aarch64__) && defined(__ARM_NEON) && !defined(FRAMEWORK_JSON_FORCE_SCALAR)
#include <arm_neon.h>
#define FRAMEWORK_JSON_SCAN_NEON 1
#else
#define FRAMEWORK_JSON_SCAN_NEON 0
#endif

/* Read-only search. Neither padding nor alignment is required. The offset
   check precedes subtraction so even an invalid caller cannot cause overread. */
static inline size_t framework_json_scan_bytes(const unsigned char *text,
                                               size_t length, size_t offset) {
  if (offset > length) return length;
#if FRAMEWORK_JSON_SCAN_NEON
  const uint8x16_t control = vdupq_n_u8(0x20);
  const uint8x16_t quote = vdupq_n_u8('"');
  const uint8x16_t slash = vdupq_n_u8('\\');
  while (length - offset >= 16) {
    const uint8x16_t bytes = vld1q_u8(text + offset);
    const uint8x16_t special = vorrq_u8(vcltq_u8(bytes, control),
      vorrq_u8(vceqq_u8(bytes, quote), vceqq_u8(bytes, slash)));
    if (vmaxvq_u8(special) != 0) break;
    offset += 16;
  }
#endif
  while (offset < length) {
    unsigned char byte = text[offset];
    if (byte < 0x20 || byte == '"' || byte == '\\') break;
    offset++;
  }
  return offset;
}
#endif
