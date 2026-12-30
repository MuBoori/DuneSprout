#include "private_pair.h"
#include <assert.h>

static struct sockaddr_storage address(const char *ip, unsigned port)
{
    struct sockaddr_in ipv4 = {.sin_family = AF_INET, .sin_port = htons(port)};
    assert(inet_pton(AF_INET, ip, &ipv4.sin_addr) == 1);
    struct sockaddr_storage result = {0};
    memcpy(&result, &ipv4, sizeof(ipv4));
    return result;
}

static bool tested_peer(const struct private_pair_endpoint *pair, struct sockaddr_storage local,
                        struct sockaddr_storage remote, struct sockaddr_storage hba,
                        struct sockaddr_storage mask)
{
    const socklen_t size = sizeof(struct sockaddr_in);
    return private_pair_peer(pair, &local, size, &remote, size, &hba, size, &mask, size);
}

int main(void)
{
    struct private_pair_endpoint pair;
    assert(!private_pair_endpoint("127.0.0.1", "10.50.0.1", "6543", &pair));
    assert(!private_pair_endpoint("10.50.0.2", "10.50.0.2", "6543", &pair));
    assert(!private_pair_endpoint("10.50.0.2", "10.50.0.3", "06543", &pair));
    assert(!private_pair_endpoint("172.32.0.2", "10.50.0.3", "6543", &pair));
    assert(!private_pair_endpoint("10.50.0.2", "10.50.0.3", "65536", &pair));
    assert(private_pair_endpoint("10.50.0.2", "10.50.0.3", "6543", &pair));
    struct sockaddr_storage local = address("10.50.0.2", 6543);
    struct sockaddr_storage remote = address("10.50.0.3", 54321);
    struct sockaddr_storage hba = address("10.50.0.3", 0);
    struct sockaddr_storage mask = address("255.255.255.255", 0);
    assert(tested_peer(&pair, local, remote, hba, mask));
    assert(tested_peer(&pair, local, address("10.50.0.3", 45555), hba, mask));
    assert(!tested_peer(&pair, address("10.50.0.2", 5432), remote, hba, mask));
    assert(!tested_peer(&pair, address("10.50.0.5", 6543), remote, hba, mask));
    assert(!tested_peer(&pair, local, address("10.50.0.4", 54321), hba, mask));
    assert(!tested_peer(&pair, local, remote, address("10.50.0.0", 0), mask));
    assert(!tested_peer(&pair, local, remote, hba, address("255.255.255.0", 0)));
    assert(!private_pair_peer(&pair, &local, 0, &remote, sizeof(struct sockaddr_in),
                              &hba, sizeof(struct sockaddr_in), &mask, sizeof(struct sockaddr_in)));
    remote.ss_family = AF_INET6;
    assert(!tested_peer(&pair, local, remote, hba, mask));
    return 0;
}
