#ifndef FRAMEWORK_TEST_PQ_IPC_PEER_H
#define FRAMEWORK_TEST_PQ_IPC_PEER_H
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
/* Private Unix listener. This stage supports only these verified peer APIs. */
static int designated_peer(int fd, pid_t owner)
{
#if defined(__APPLE__)
    uid_t uid;
    gid_t gid;
    pid_t pid = 0;
    socklen_t n = sizeof(pid);
    return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()
        && getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &n) == 0 && n == sizeof(pid) && pid == owner;
#elif defined(__linux__)
    struct ucred peer;
    socklen_t n = sizeof(peer);
    return getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &n) == 0 && n == sizeof(peer)
        && peer.uid == geteuid() && peer.pid == owner;
#else
#error "Kernel Unix peer PID and UID required"
#endif
}

#endif
