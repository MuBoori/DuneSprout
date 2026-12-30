/* Test executable only. Darwin may reset or complete a loopback connection
 * when the accept queue fills. Supply the kernel state of a pending connect
 * for the deadline tests. The real client still sets O_NONBLOCK, checks errno,
 * polls for writability, computes deadlines and emits the status record. */
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif
#define _POSIX_C_SOURCE 200809L
#include <sys/socket.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

static int pending_connect(int fd, const struct sockaddr *address, socklen_t size)
{
    (void)address;
    (void)size;
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || !(flags & O_NONBLOCK)) _exit(90);

    /* One connection per process. Neither end is drained. The peer stays
     * open until process exit so poll cannot wake up on a hangup. */
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0 ||
        fcntl(pair[0], F_SETFL, O_NONBLOCK) != 0) _exit(91);
    const char data[4096] = {0};
    for (;;) {
        ssize_t n = write(pair[0], data, sizeof data);
        if (n > 0 || (n < 0 && errno == EINTR)) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
        _exit(92);
    }
    if (dup2(pair[0], fd) < 0) _exit(93);
    close(pair[0]);
    errno = EINPROGRESS;
    return -1;
}

#define connect pending_connect
#include "../../lib/outbound_pq/native/client.c"
