#ifndef FRAMEWORK_PQ_GENERATION_H
#define FRAMEWORK_PQ_GENERATION_H
#include <netinet/in.h>
#include <stddef.h>
#include <stdint.h>

enum { generation_material_limit = 32768 };
struct material { const unsigned char *bytes; size_t size; };
struct generation {
    struct sockaddr_in destination;
    char dns[254], login[64], database[64], client_cn[65];
    uint64_t number;
    struct material server_ca, client_ca, client, key;
    unsigned char data[4 * generation_material_limit + 1024];
};
int generation_private_file(const char *, unsigned char *, size_t, size_t *);
int generation_decode(struct generation *, size_t, const char *number, const char *login, const char *database);
int generation_read(struct generation *, const char *path, const char *sha384,
                    const char *number, const char *login, const char *database);
int generation_decode_physical(struct generation *, size_t, const char *number, const char *login);
int generation_read_physical(struct generation *, const char *path, const char *sha384,
                             const char *number, const char *login);
int generation_decode_standby(struct generation *, size_t, const char *sequence,
                              const char *login, const char *database);
int generation_read_standby(struct generation *, const char *path, const char *hash, const char *sequence,
                            const char *login, const char *database);
#endif
