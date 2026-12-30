#ifndef FWPQ_PRIVATE_PAIR_H
#define FWPQ_PRIVATE_PAIR_H

#include <arpa/inet.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

struct private_pair_endpoint {
    struct in_addr primary;
    struct in_addr standby;
    in_port_t port;
};

static inline bool private_pair_address(const char *text, struct in_addr *address)
{
    char canonical[INET_ADDRSTRLEN];
    if (!text || inet_pton(AF_INET, text, address) != 1
        || !inet_ntop(AF_INET, address, canonical, sizeof(canonical))
        || strcmp(text, canonical)) return false;
    uint32_t host = ntohl(address->s_addr);
    return (host >> 24) == 10 || (host >> 20) == 0xac1 || (host >> 16) == 0xc0a8;
}

static inline bool private_pair_endpoint(const char *primary, const char *standby,
                                         const char *port, struct private_pair_endpoint *pair)
{
    if (!private_pair_address(primary, &pair->primary)
        || !private_pair_address(standby, &pair->standby)
        || pair->primary.s_addr == pair->standby.s_addr || !port || !*port || *port == '0') return false;
    unsigned value = 0;
    for (; *port; ++port) {
        if (*port < '0' || *port > '9') return false;
        value = 10 * value + (unsigned)(*port - '0');
        if (value > 65535) return false;
    }
    pair->port = htons((in_port_t)value);
    return true;
}

/* The local socket is the literal primary endpoint. The remote service's
 * source port is ephemeral. The matching HBA entry must name the exact peer. */
static inline bool private_pair_peer(const struct private_pair_endpoint *pair,
                                     const struct sockaddr_storage *local, socklen_t local_size,
                                     const struct sockaddr_storage *remote, socklen_t remote_size,
                                     const struct sockaddr_storage *hba, socklen_t hba_size,
                                     const struct sockaddr_storage *mask, socklen_t mask_size)
{
    if (local_size != sizeof(struct sockaddr_in) || remote_size != sizeof(struct sockaddr_in)
        || hba_size != sizeof(struct sockaddr_in) || mask_size != sizeof(struct sockaddr_in)
        || local->ss_family != AF_INET || remote->ss_family != AF_INET
        || hba->ss_family != AF_INET || mask->ss_family != AF_INET) return false;
    const struct sockaddr_in *bound = (const struct sockaddr_in *)local;
    const struct sockaddr_in *peer = (const struct sockaddr_in *)remote;
    const struct sockaddr_in *rule = (const struct sockaddr_in *)hba;
    const struct sockaddr_in *bits = (const struct sockaddr_in *)mask;
    return bound->sin_addr.s_addr == pair->primary.s_addr && bound->sin_port == pair->port
        && peer->sin_addr.s_addr == pair->standby.s_addr
        && rule->sin_addr.s_addr == pair->standby.s_addr && bits->sin_addr.s_addr == htonl(UINT32_MAX);
}

#endif
