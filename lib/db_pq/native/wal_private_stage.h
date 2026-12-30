#ifndef FWPQ_WAL_PRIVATE_STAGE_H
#define FWPQ_WAL_PRIVATE_STAGE_H

#include "private_generation.h"

static int private_stage(int descriptor, const struct generation *bundle, struct sockaddr_in *source)
{
    struct stat kind;
    char text[769];
    size_t used = 0;
    if (fstat(descriptor, &kind) || !S_ISFIFO(kind.st_mode)) return 0;
    while (used < sizeof(text)) {
        ssize_t got = read(descriptor, text + used, sizeof(text) - used);
        if (got < 0 && errno == EINTR) continue;
        if (got < 0) return 0;
        if (!got) break;
        used += (size_t)got;
    }
    close(descriptor);
    if (!used || used >= sizeof(text) || memchr(text, '\0', used)) return 0;
    text[used] = '\0';
    return approved_private_generation(text, "FWPQ-PRIVATE-STAGE-1", bundle, source);
}
#endif
