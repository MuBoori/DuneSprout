#ifndef FRAMEWORK_PQ_POSTGRES_PROFILE_H
#define FRAMEWORK_PQ_POSTGRES_PROFILE_H

#include <stddef.h>

/* Test-stage client for an already connected socket. The caller owns the fd
 * and its deadlines. A stream is returned only after complete peer checks. */
struct profile_stream;
enum profile_identity { PROFILE_DNS, PROFILE_IP };
enum profile_error { PROFILE_SETUP, PROFILE_ANCHOR, PROFILE_HANDSHAKE, PROFILE_CERTIFICATE, PROFILE_PKIX, PROFILE_NEGOTIATED };
struct profile_stream *profile_open(int fd, const unsigned char *root_der,
                                    size_t root_len, enum profile_identity kind,
                                    const char *identity, enum profile_error *error);
int profile_send(struct profile_stream *, const unsigned char *, size_t);
int profile_receive(struct profile_stream *, unsigned char *, size_t);
void profile_free(struct profile_stream *);

#endif
