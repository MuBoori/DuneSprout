/* Test-only process with a readiness barrier. Both console signals are ignored. */
#define _POSIX_C_SOURCE 200809L
#include <signal.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    (void)argv;
    if (argc != 1) return 7;
    struct sigaction action = {0};
    action.sa_handler = SIG_IGN;
    if (sigemptyset(&action.sa_mask) != 0 ||
        sigaction(SIGTERM, &action, NULL) != 0 ||
        sigaction(SIGINT, &action, NULL) != 0) return 8;
    alarm(12); /* Last-resort fixture guard if the test supervisor dies. */
    if (write(STDOUT_FILENO, "ready\n", 6) != 6) return 9;
    for (;;) pause();
}
