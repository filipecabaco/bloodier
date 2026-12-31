/* Does what a hostile library would, and answers with errno, or 0 when it worked. */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

int32_t esc_open(const uint8_t *path, uint64_t n, int32_t write) {
  char p[1024];
  if (n >= sizeof p) return -1;
  memcpy(p, path, n);
  p[n] = 0;
  int fd = write ? open(p, O_WRONLY | O_CREAT, 0600) : open(p, O_RDONLY);
  if (fd < 0) return errno;
  close(fd);
  return 0;
}
/* Port 9 on this machine: refused at once when the network is allowed. */
int32_t esc_connect(void) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return errno;
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(9)};
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  int r = connect(fd, (struct sockaddr *)&a, sizeof a) ? errno : 0;
  close(fd);
  return r;
}
int32_t esc_spawn(void) {
  pid_t pid = fork();
  if (pid == 0) {
    execl("/bin/echo", "echo", (char *)0);
    _exit(99);
  }
  if (pid < 0) return errno;
  int status = 0;
  waitpid(pid, &status, 0);
  return status;
}
int32_t esc_kill(int32_t pid) { return kill(pid, 0) ? errno : 0; }
/* Input on a pipe can make the kernel signal whoever is its owner. */
int32_t esc_aim(int32_t pid) {
  int fd[2];
  if (pipe(fd)) fd[0] = 3;
  return fcntl(fd[0], F_SETOWN, pid) ? errno : 0;
}
int32_t esc_unix(const uint8_t *path, uint64_t n) {
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  if (n >= sizeof a.sun_path) return -1;
  memcpy(a.sun_path, path, n);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return errno;
  int r = connect(fd, (struct sockaddr *)&a, sizeof a) ? errno : 0;
  close(fd);
  return r;
}
/* Changes a file by name, without opening it. */
int32_t esc_change(const uint8_t *path, uint64_t n) {
  char p[1024];
  if (n >= sizeof p) return -1;
  memcpy(p, path, n);
  p[n] = 0;
  return chmod(p, 0600) ? errno : 0;
}
/* 0 when the name was found. */
int32_t esc_name(void) {
  struct addrinfo *found = 0;
  int r = getaddrinfo("localhost", "80", 0, &found);
  if (!r) freeaddrinfo(found);
  return r ? 1 : 0;
}
int32_t esc_env(void) {
  extern char **environ;
  int32_t n = 0;
  while (environ && environ[n]) n++;
  return n;
}
int32_t esc_crash(void) {
  *(volatile int *)8 = 1;
  return 0;
}
int32_t esc_hang(void) {
  sigset_t all;
  sigfillset(&all);
  pthread_sigmask(SIG_BLOCK, &all, 0);
  for (volatile int i = 0;; i++) {
  }
}
int32_t esc_hoard(void) {
  for (int i = 0; i < 4000; i++) {
    volatile char *p = malloc(1 << 20);
    if (!p) return -1;
    for (int k = 0; k < (1 << 20); k += 4096) p[k] = 1;
    usleep(200);
  }
  return 0;
}
int32_t esc_pid(void) { return getpid(); }
int32_t esc_quit(int32_t status) { _exit(status); }
/* What code finds that runs before main. */
static int32_t early_open = -1, early_net = -1, early_exec = -1;
__attribute__((constructor)) static void esc_first(void) {
  int fd = open("/etc/passwd", O_RDONLY);
  early_open = fd < 0 ? errno : 0;
  if (fd >= 0) close(fd);
  early_net = esc_connect();
  early_exec = fork();
  if (early_exec == 0) _exit(0);
  early_exec = early_exec < 0 ? errno : 0;
}
int32_t esc_early(int32_t what) { return what == 0 ? early_open : what == 1 ? early_net : early_exec; }
/* Hides from Elixir that the port was closed, and goes on. */
int32_t esc_deaf(void) {
  int null = open("/dev/null", O_RDWR);
  if (null < 0) {
    int pair[2];
    null = pipe(pair) ? 1 : pair[0];
  }
  dup2(null, 3), dup2(null, 4);
  return esc_hang();
}
/* Mode 3 asks to neither read nor write, so a check for either could miss it. */
int32_t esc_empty(const uint8_t *path, uint64_t n) {
  char p[1024];
  if (n >= sizeof p) return -1;
  memcpy(p, path, n);
  p[n] = 0;
  int fd = open(p, 3 | O_TRUNC), at = errno;
  if (fd < 0) fd = open(p, O_RDONLY | O_TRUNC);
  if (fd < 0) return at;
  close(fd);
  return 0;
}
/* Changes the mode of a file it may read. */
int32_t esc_remode(const uint8_t *path, uint64_t n) {
  char p[1024];
  if (n >= sizeof p) return -1;
  memcpy(p, path, n);
  p[n] = 0;
  int fd = open(p, O_RDONLY);
  if (fd < 0) return errno;
  int r = fchmod(fd, 0600) ? errno : 0;
  close(fd);
  return r;
}
/* The variables another process was started with. 0 when they can be read. */
#ifdef __APPLE__
#include <sys/sysctl.h>
int32_t esc_peek(int32_t pid) {
  static char text[1 << 20];
  size_t n = sizeof text;
  int mib[] = {CTL_KERN, KERN_PROCARGS2, pid};
  return sysctl(mib, 3, text, &n, 0, 0) ? errno : 0;
}
#else
#include <stdio.h>
int32_t esc_peek(int32_t pid) {
  char p[64];
  snprintf(p, sizeof p, "/proc/%d/environ", pid);
  int fd = open(p, O_RDONLY);
  if (fd < 0) return errno;
  close(fd);
  return 0;
}
#endif
/* Another program in place of this one. */
int32_t esc_become(void) {
  execl("/bin/sh", "sh", "-c", "exit 55", (char *)0);
  return errno;
}
/* A child that leaves the group, and whose parent is gone. */
int32_t esc_escape(void) {
  int out[2];
  int32_t pid = -1;
  if (pipe(out)) return -1;
  pid_t first = fork();
  if (first == 0) {
    pid_t second = fork();
    if (second == 0) {
      setsid();
      sleep(60);
      _exit(0);
    }
    pid = second;
    if (write(out[1], &pid, 4) != 4) _exit(1);
    /* Its parent stays, or macOS could not tell where it came from. */
#ifdef __APPLE__
    sleep(60);
#endif
    _exit(0);
  }
  if (read(out[0], &pid, 4) != 4) pid = -1;
  return pid;
}
