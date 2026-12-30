/* Compiled fixture only. The adapter grants direct execution of this owned
 * binary. Every file effect stays in the explicitly supplied owned CWD. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
  if (argc != 3 || strcmp(argv[1], "-oi") || strcmp(argv[2], "-t")) return 5;
  if (!getenv("LC_ALL") || strcmp(getenv("LC_ALL"), "C") ||
      getenv("PATH") || getenv("HOME") || getenv("FIXTURE_PRIVATE_ENV")) return 6;
  const char *mode = strrchr(argv[0], '/');
  if (!mode) return 7;
  mode++;

  if (!strcmp(mode, "flood")) {
    while (fputs("fixture untrusted stderr\n", stderr) >= 0) {}
    return 8;
  }
  if (!strcmp(mode, "stall")) {
    FILE *pid = fopen("child.pid", "w");
    if (!pid) return 9;
    fprintf(pid, "%ld\n", (long)getpid());
    fclose(pid);
    for (;;) pause();
  }

  if (!strcmp(mode, "delayed")) sleep(2);
  FILE *capture = fopen("captured.eml", "wbx");
  if (!capture) return 10;
  char buffer[2048];
  size_t count;
  while ((count = fread(buffer, 1, sizeof buffer, stdin)) != 0) {
    if (fwrite(buffer, 1, count, capture) != count) return 11;
  }
  if (ferror(stdin) || fclose(capture)) return 12;
  if (!strcmp(mode, "exact") || !strcmp(mode, "overflow")) {
    for (int i = 0; i < 4096; ++i) {
      if (fputc('x', stdout) == EOF || fputc('y', stderr) == EOF) return 13;
    }
    if (!strcmp(mode, "overflow") && fputc('z', stderr) == EOF) return 14;
    return fflush(stdout) || fflush(stderr);
  }
  fputs("fixture stdout\n", stdout);
  fputs("fixture confidential diagnostics\n", stderr);
  return !strcmp(mode, "refuse") ? 42 : 0;
}
