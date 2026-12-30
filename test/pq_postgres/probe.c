#define _POSIX_C_SOURCE 200809L
#include "profile.h"
#include <arpa/inet.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

/* This qualification program can dial only its own IPv4 loopback server.
 * It has no password, query or general protocol-writing input. */
static int authentication_challenge(struct profile_stream *stream)
{
    static const char params[] = "user\0fw_profile_test\0database\0postgres\0";
    unsigned char startup[8 + sizeof(params)], header[5], message[256];
    uint32_t length = htonl(sizeof(startup)), protocol = htonl(196608);
    memcpy(startup, &length, 4);
    memcpy(startup + 4, &protocol, 4);
    memcpy(startup + 8, params, sizeof(params));
    if (!profile_send(stream, startup, sizeof(startup))
        || !profile_receive(stream, header, sizeof(header)) || header[0] != 'R')
        return 0;
    memcpy(&length, header + 1, 4);
    length = ntohl(length);
    if (length <= 8 || length - 4 > sizeof(message) || !profile_receive(stream, message, length - 4))
        return 0;
    uint32_t code;
    memcpy(&code, message, 4);
    if (ntohl(code) != 10)
        return 0;
    int saw_scram = 0;
    size_t at = 4, end = length - 4;
    while (at < end && message[at]) {
        size_t n = strnlen((const char *)message + at, end - at);
        if (n == end - at)
            return 0;
        if (n == sizeof("SCRAM-SHA-256") - 1 && !memcmp(message + at, "SCRAM-SHA-256", n))
            saw_scram = 1;
        else if (n != sizeof("SCRAM-SHA-256-PLUS") - 1 || memcmp(message + at, "SCRAM-SHA-256-PLUS", n))
            return 0;
        at += n + 1;
    }
    return saw_scram && at + 1 == end;
}

int main(int argc, char **argv)
{
    if (argc != 5)
        return 2;
    enum profile_identity kind;
    if (!strcmp(argv[3], "dns")) kind = PROFILE_DNS;
    else if (!strcmp(argv[3], "ip")) kind = PROFILE_IP;
    else return 2;
    char *end;
    long port = strtol(argv[2], &end, 10);
    if (*end || port < 1 || port > 65535)
        return 2;
    unsigned char root[32769];
    FILE *input = fopen(argv[1], "rb");
    if (!input)
        return 2;
    size_t bytes = fread(root, 1, sizeof(root), input);
    int bad = ferror(input);
    fclose(input);
    if (bad)
        return 2;
    signal(SIGPIPE, SIG_IGN);
    alarm(8);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family=AF_INET, .sin_port=htons((uint16_t)port)};
    if (fd < 0 || inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) != 1
        || connect(fd, (const struct sockaddr *)&address, sizeof(address)) < 0)
        return 3;
    enum profile_error error;
    struct profile_stream *stream = profile_open(fd, root, bytes, kind, argv[4], &error);
    if (!stream) {
        static const char *const names[] = {"setup", "anchor", "handshake", "certificate", "pkix", "negotiated"};
        puts(names[error]);
        close(fd);
        return 4;
    }
    int success = authentication_challenge(stream);
    profile_free(stream);
    close(fd);
    if (!success)
        return 5;
    puts("verified_tls_postgresql_sasl");
    return 0;
}
