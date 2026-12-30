#ifndef FRAMEWORK_TEST_PQ_MUTUAL_H
#define FRAMEWORK_TEST_PQ_MUTUAL_H
#include "profile.h"
struct mutual_evidence {
    int key_selected;
    int proof_built;
    int release_started;
};
struct profile_stream *mutual_open(int fd, int directory, const char *dns, struct mutual_evidence *evidence);
/* During helper bootstrap, downstream activity or owner loss aborts authentication. */
struct profile_stream *mutual_open_for_client(int remote, int directory, const char *dns,
        struct mutual_evidence *, int local, int lifetime);
struct generation;
int mutual_validate_generation(const struct generation *);
struct profile_stream *mutual_open_generation(int remote, const struct generation *, struct mutual_evidence *, int local, int lifetime);
int mutual_wait(int remote, short events, int local, int lifetime);
#endif
