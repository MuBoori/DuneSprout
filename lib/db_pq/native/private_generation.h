#ifndef FWPQ_PRIVATE_GENERATION_H
#define FWPQ_PRIVATE_GENERATION_H

static int approved_private_address(const char *text, struct in_addr *address)
{
    char canonical[INET_ADDRSTRLEN];
    if (inet_pton(AF_INET, text, address) != 1
        || !inet_ntop(AF_INET, address, canonical, sizeof(canonical))
        || strcmp(text, canonical)) return 0;
    uint32_t host = ntohl(address->s_addr);
    return (host >> 24) == 10 || (host >> 20) == 0xac1 || (host >> 16) == 0xc0a8;
}

static int approved_anchor_spki(const struct material *entry, const char *expected)
{
    const unsigned char *at = entry->bytes;
    X509 *cert = d2i_X509(NULL, &at, (long)entry->size);
    unsigned char *encoded = NULL, digest[48];
    unsigned int n = 0;
    int length = cert && at == entry->bytes + entry->size
        ? i2d_X509_PUBKEY(X509_get_X509_PUBKEY(cert), &encoded) : 0;
    int ok = length > 0 && strlen(expected) == 96
        && EVP_Digest(encoded, (size_t)length, digest, &n, EVP_sha384(), NULL) == 1 && n == 48;
    const char hex[] = "0123456789abcdef";
    for (unsigned i = 0; ok && i < n; ++i)
        ok = expected[2 * i] == hex[digest[i] >> 4] && expected[2 * i + 1] == hex[digest[i] & 15];
    OPENSSL_free(encoded);
    X509_free(cert);
    return ok;
}

/* Compare only values in the already authenticated immutable generation. */
static int approved_private_generation(char *text, const char *purpose,
                                       const struct generation *bundle, struct sockaddr_in *source)
{
    char *fields[8], *at = text;
    for (size_t i = 0; i < sizeof(fields) / sizeof(*fields); ++i) {
        char *end = strchr(at, '\n');
        if (!end || end == at) return 0;
        *end = '\0';
        fields[i] = at;
        at = end + 1;
    }
    char port[6];
    snprintf(port, sizeof(port), "%u", (unsigned)ntohs(bundle->destination.sin_port));
    struct in_addr primary, standby;
    int approved = !*at && !strcmp(fields[0], purpose)
        && approved_private_address(fields[1], &primary) && approved_private_address(fields[3], &standby)
        && primary.s_addr == bundle->destination.sin_addr.s_addr && standby.s_addr != primary.s_addr
        && !strcmp(fields[2], port) && !strcmp(fields[4], bundle->dns) && !strcmp(fields[5], bundle->client_cn)
        && approved_anchor_spki(&bundle->server_ca, fields[6]) && approved_anchor_spki(&bundle->client_ca, fields[7]);
    if (approved)
        *source = (struct sockaddr_in){.sin_family = AF_INET, .sin_addr = standby};
    return approved;
}
#endif
