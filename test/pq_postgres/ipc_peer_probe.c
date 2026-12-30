#include "ipc_peer.h"
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
/* The expected process and its same-UID child each make a new named
 * Unix-socket connection. Reusing a pre-fork socketpair would test its creator. */
static int connect_once(const struct sockaddr_un *address)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0 || connect(fd, (const struct sockaddr *)address, sizeof(*address))) return 0;
    char ok = 0;
    int got = read(fd, &ok, 1) == 1 && ok == 'Y';
    close(fd);
    return got;
}
int main(void)
{
    char dir[] = "/tmp/fw-ipc-peer-XXXXXX";
    if (!mkdtemp(dir) || chdir(dir)) return 2;
    struct sockaddr_un address = {.sun_family=AF_UNIX};
    memcpy(address.sun_path, "owned", 6);
    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    if (listener < 0 || bind(listener,(struct sockaddr *)&address,sizeof(address)) || listen(listener,2)) return 2;
    pid_t owner = getpid(), server = fork();
    if (server < 0) return 2;
    if (server == 0) {
        alarm(5);
        for (int i=0; i<2; ++i) {
            int fd = accept(listener,NULL,NULL);
            if (fd<0 || designated_peer(fd,owner) != (i==0) || write(fd,"Y",1)!=1) _exit(2);
            close(fd);
        }
        _exit(0);
    }
    close(listener);
    alarm(5);
    if (!connect_once(&address)) return 2;
    pid_t other = fork();
    if (other<0) return 2;
    if (other==0) _exit(connect_once(&address) ? 0 : 2);
    int a,b;
    if (waitpid(other,&a,0)!=other || waitpid(server,&b,0)!=server || a || b) return 2;
    if (unlink("owned") || chdir("/") || rmdir(dir)) return 2;
    puts("Designated kernel PID and effective UID accepted, same-UID sibling refused.");
    return 0;
}
