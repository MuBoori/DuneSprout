#define _DARWIN_C_SOURCE 1
#define _POSIX_C_SOURCE 200809L
#include "mutual.h"
#include <arpa/inet.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static const char good_start[] = "user\0fw_reader\0database\0postgres\0";

static int send_message(struct profile_stream *s, char type, const char *payload, size_t length)
{
    unsigned char buf[256];
    size_t at = type ? 1 : 0;
    uint32_t n = htonl((uint32_t)(4 + length + (type ? 0 : 4)));
    uint32_t version = htonl(196608);
    if (length > sizeof(buf) - 8) return 0;
    buf[0] = (unsigned char)type;
    memcpy(buf + at, &n, 4); at += 4;
    if (!type) { memcpy(buf + at, &version, 4); at += 4; }
    memcpy(buf + at, payload, length);
    return profile_send(s, buf, at + length);
}

static int sqlstate(const unsigned char *data, size_t len, const char *code)
{
    int match = 0;
    size_t at = 0;
    while (at < len && data[at]) {
        unsigned char key = data[at++];
        size_t n = strnlen((const char *)data + at, len - at);
        if (n == len - at) return 0;
        if (key == 'C') {
            if (match || n != 5 || memcmp(data + at, code, 5)) return 0;
            match = 1;
        }
        at += n + 1;
    }
    return match && at + 1 == len;
}

enum expectation { login, selected, permission_denied };
static int response(struct profile_stream *s, enum expectation expect)
{
    static const unsigned char row[] = "\0\3\0\0\0\11fw_reader\0\0\0\11fw_reader\0\0\0\4seen";
    int auth = 0, desc = 0, result = 0, command = 0, denied = 0;
    for (int frames = 0; frames < 64; ++frames) {
        unsigned char hdr[5], body[16384];
        uint32_t n;
        if (!profile_receive(s, hdr, sizeof(hdr))) return 0;
        memcpy(&n, hdr + 1, 4); n = ntohl(n);
        if (n < 4 || n - 4 > sizeof(body) || !profile_receive(s, body, n - 4)) return 0;
        n -= 4;
        switch (hdr[0]) {
        case 'R':
            if (expect != login || auth || n != 4 || memcmp(body, "\0\0\0\0", 4)) return 0;
            auth = 1; break;
        case 'S': case 'K':
            if (expect != login || !auth) return 0;
            break;
        case 'T':
            if (expect != selected || desc || n < 2) return 0;
            desc = 1; break;
        case 'D':
            if (!desc || result || n != sizeof(row) - 1 || memcmp(body, row, n)) return 0;
            result = 1; break;
        case 'C':
            if (!result || command || n != sizeof("SELECT 1") || memcmp(body, "SELECT 1", n)) return 0;
            command = 1; break;
        case 'E':
            if (expect != permission_denied || denied || !sqlstate(body, n, "42501")) return 0;
            denied = 1; break;
        case 'Z':
            return n == 1 && body[0] == 'I' && (auth || command || denied);
        default: return 0;
        }
    }
    return 0;
}

int main(int argc, char **argv)
{
    long port;
    char *end;
    if (argc != 5 || ((port = strtol(argv[1], &end, 10)), *end || port < 1 || port > 65535)) return 2;
    int wire = !strcmp(argv[4], "wire");
    if (!wire && strcmp(argv[4], "query")) return 2;
    int dir = open(argv[2], O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (dir < 0) return 2;
    signal(SIGPIPE, SIG_IGN); alarm(10);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in addr = {.sin_family=AF_INET, .sin_port=htons((uint16_t)port)};
    if (fd < 0 || inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr) != 1
            || connect(fd, (const struct sockaddr *)&addr, sizeof(addr)) != 0) return 3;
    struct mutual_evidence evidence;
    struct profile_stream *s = mutual_open(fd, dir, argv[3], &evidence);
    close(dir);
    const char *result = "refused";
    if (s) {
        result = "protocol_failure";
        static const char allow[] = "SELECT session_user,current_user,visible FROM fw_guard.marker";
        static const char forbid[] = "SELECT restricted FROM fw_guard.marker";
        if (wire) result = "tls_finished";
        else if (send_message(s, 0, good_start, sizeof(good_start)) && response(s, login)
                && send_message(s, 'Q', allow, sizeof(allow)) && response(s, selected)
                && send_message(s, 'Q', forbid, sizeof(forbid)) && response(s, permission_denied))
            result = "reader_query_and_denial";
    }
    printf("%s key_selected=%d proof_built=%d release_started=%d\n", result, evidence.key_selected, evidence.proof_built, evidence.release_started);
    profile_free(s); close(fd);
    return strcmp(result, "protocol_failure") ? 0 : 5;
}
