/* Starts programs, and ends them. It has two uses.
 *
 * `launcher port MEMORY CAPS PROGRAM PATHS..` starts the program behind a Bloodier.Port, which
 * then talks to Elixir by itself. This process sets the limits before the program runs any
 * code, and enforces from outside what the program could otherwise turn off: it ends when
 * Elixir closes the port, as after a timeout, and when it holds more than MEMORY bytes.
 *
 * `launcher MERGE PROGRAM ARGS..` runs a program for Bloodier.Program. An Erlang port cannot
 * close only the input of a program, slow it down, or be sure it ends. This stands in between
 * and does all three.
 *
 * Frames start with a 4 byte size and a kind.
 * In:  0 input, 1 end of input, 2 room for one more piece of output.
 * Out: 0 output, 1 exit status, 2 input was taken, 3 could not start. */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __APPLE__
#include <libproc.h>
#include <sys/event.h>
#else
#include <dirent.h>
#include <sys/prctl.h>
#endif

#include "bly_sandbox.h"

enum { IN = 3, OUT = 4, PIECE = 65536 };
static pid_t child;

#ifdef __APPLE__
/* Also those that left the group, as long as what started them is still there. */
static void stop_below(pid_t pid, int depth) {
  pid_t below[256];
  int n = depth < 32 ? proc_listchildpids(pid, below, sizeof below) : 0;
  for (int i = 0; i < n && i < 256; i++) stop_below(below[i], depth + 1), kill(below[i], SIGKILL);
}
static void adopt(void) {}
static int stop_rest(void) { return stop_below(getpid(), 0), 0; }
#else
/* Processes that lose their parent come to this one, so none gets away. */
static void adopt(void) { prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0), prctl(PR_SET_DUMPABLE, 0, 0, 0, 0); }
static int stop_rest(void) {
  DIR *all = opendir("/proc");
  if (!all) return 0;
  int found = 0;
  for (struct dirent *d; (d = readdir(all));) {
    char path[300], text[512], *name;
    int parent;
    if (d->d_name[0] < '1' || d->d_name[0] > '9') continue;
    snprintf(path, sizeof path, "/proc/%s/stat", d->d_name);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    ssize_t n = fd < 0 ? 0 : read(fd, text, sizeof text - 1);
    if (fd >= 0) close(fd);
    if (n <= 0) continue;
    text[n] = 0;
    /* The name can hold anything, a bracket too, but nothing after it can. */
    if (!(name = strrchr(text, ')')) || sscanf(name + 1, " %*c %d", &parent) != 1 || parent != getpid()) continue;
    kill(atoi(d->d_name), SIGKILL), found = 1;
  }
  closedir(all);
  return found;
}
#endif
/* Ends the program and all it started. A process that is just being made can miss the
 * signal, and the system may not show it yet. So this goes on until it found nothing several
 * times in a row. Only zombies could take the whole time. */
static int alone; /* the program cannot start others, so it has no group */
static void stop(void) {
  if (child <= 0) return;
  if (!alone) stop_rest();
  kill(alone ? child : -child, SIGKILL);
  while (waitpid(child, 0, 0) < 0 && errno == EINTR) {}
  if (alone) return;
  for (int i = 0, quiet = 0; i < 200 && quiet < 5; i++) {
    int left = stop_rest();
    quiet = kill(-child, SIGKILL) != 0 && errno != EPERM && !left ? quiet + 1 : 0;
    while (waitpid(-1, 0, WNOHANG) > 0) {}
    usleep(500);
  }
}
static void end(void) {
  stop();
  _exit(0);
}
/* The last frame is out. Elixir may still be writing input, and a closed pipe would end
 * its process, so stay until it closes the port. */
static void last(void) {
  uint8_t rest[4096];
  stop();
  for (;;) {
    ssize_t r = read(IN, rest, sizeof rest);
    if (r == 0 || (r < 0 && errno != EINTR)) _exit(0);
  }
}
static void take(uint8_t *p, size_t n) {
  while (n) {
    ssize_t r = read(IN, p, n);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) end(); /* Elixir closed the port, or is gone */
    p += r, n -= (size_t)r;
  }
}
static void give(int kind, const void *data, size_t n) {
  static uint8_t frame[5 + PIECE];
  uint32_t size = (uint32_t)n + 1;
  frame[0] = (uint8_t)(size >> 24), frame[1] = (uint8_t)(size >> 16), frame[2] = (uint8_t)(size >> 8), frame[3] = (uint8_t)size;
  frame[4] = (uint8_t)kind;
  if (n) memcpy(frame + 5, data, n);
  for (size_t at = 0; at < n + 5;) {
    ssize_t r = write(OUT, frame + at, n + 5 - at);
    if (r < 0 && errno == EINTR) continue;
    if (r < 0) end();
    at += (size_t)r;
  }
}
static void fail(const char *what) {
  char text[512];
  int n = snprintf(text, sizeof text, "%s: %s", what, strerror(errno));
  give(3, text, (size_t)n < sizeof text ? (size_t)n : sizeof text - 1);
  last();
}

/* -- ports ----------------------------------------------------------------- */

static uint64_t resident(void) {
#ifdef __APPLE__
  struct rusage_info_v0 info;
  return proc_pid_rusage(child, RUSAGE_INFO_V0, (rusage_info_t *)&info) ? 0 : info.ri_phys_footprint;
#else
  static int statm = -1;
  char text[128];
  unsigned long long all, held;
  if (statm < 0) {
    snprintf(text, sizeof text, "/proc/%d/statm", (int)child);
    statm = open(text, O_RDONLY | O_CLOEXEC);
  }
  ssize_t n = pread(statm, text, sizeof text - 1, 0);
  if (n <= 0) return 0;
  text[n] = 0;
  return sscanf(text, "%llu %llu", &all, &held) == 2 ? held * (uint64_t)sysconf(_SC_PAGESIZE) : 0;
#endif
}
static void ended(int status) {
  if (alone) child = 0;
  stop();
  _exit(WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status));
}
#ifndef __APPLE__
static int bell[2];
static void ring(int signal) {
  int was = errno;
  (void)signal;
  if (write(bell[1], "", 1) < 0) {}
  errno = was;
}
#endif
static int port(char **argv) {
  uint64_t most = strtoull(argv[2], 0, 10);
  char *caps = argv[3], *program = argv[4], **paths = argv + 5;
  pid_t self = getpid();
  /* A link on the way to the program would be one more file to let it read. */
  static char real[PATH_MAX];
  if (!realpath(program, real)) fail(program);
  program = real;
  int status, wait = most ? 10 : -1;
  alone = !bly_can(caps, "off");
  adopt();
  setrlimit(RLIMIT_CORE, &(struct rlimit){0, 0});
#ifndef __APPLE__
  if (pipe(bell)) fail("pipe");
  for (int i = 0; i < 2; i++) fcntl(bell[i], F_SETFD, FD_CLOEXEC), fcntl(bell[i], F_SETFL, O_NONBLOCK);
  signal(SIGCHLD, ring);
#endif
  child = fork();
  if (child < 0) fail("fork");
  if (child == 0) {
    if (!alone) setpgid(0, 0);
#ifndef __APPLE__
    signal(SIGCHLD, SIG_DFL);
    prctl(PR_SET_PDEATHSIG, SIGKILL);
#endif
    if (getppid() != self) _exit(0);
    if (!bly_can(caps, "stdio")) {
      int null = open("/dev/null", O_RDONLY);
      if (null >= 0) dup2(null, 0), close(null);
    }
    /* The program and its limits, and nothing about the VM. */
    char **args = argv + 3;
    const char *why = bly_sandbox_before(caps, paths, program);
    if (!why) {
      args[0] = program, args[1] = caps;
      execv(program, args);
      static char text[PATH_MAX + 128];
      snprintf(text, sizeof text, "%s: %s", program, strerror(errno));
      why = text;
    }
    give(3, why, strlen(why) < 1000 ? strlen(why) : 1000);
    _exit(1);
  }
  if (!alone) setpgid(child, child);
  close(OUT);
#ifdef __APPLE__
  /* Here poll() only tells of a closed pipe when it is also asked about data. The high mark
   * keeps every call from waking this process. */
  int queue = kqueue();
  struct kevent ask[2], got;
  EV_SET(&ask[0], IN, EVFILT_READ, EV_ADD | EV_CLEAR, NOTE_LOWAT, INT_MAX, 0);
  EV_SET(&ask[1], child, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, 0);
  if (queue < 0 || kevent(queue, &ask[0], 1, 0, 0, 0)) end();
  if (kevent(queue, &ask[1], 1, 0, 0, 0) && errno != ESRCH) end();
#endif
  for (;;) {
    pid_t gone = waitpid(child, &status, WNOHANG);
    if (gone == child) ended(status);
#ifdef __APPLE__
    struct timespec limit = {0, 10 * 1000000};
    int n = kevent(queue, 0, 0, &got, 1, wait < 0 ? 0 : &limit);
    if (n == 1 && got.filter == EVFILT_READ && (got.flags & EV_EOF)) end();
    if (n == 1 && got.filter == EVFILT_PROC && waitpid(child, &status, 0) == child) ended(status);
#else
    char rest[64];
    struct pollfd p[] = {{IN, 0, 0}, {bell[0], POLLIN, 0}};
    poll(p, 2, wait);
    if (p[0].revents & (POLLHUP | POLLERR | POLLNVAL)) end();
    if (p[1].revents) while (read(bell[0], rest, sizeof rest) > 0) {}
#endif
    if (most && resident() > most) stop(), _exit(97);
  }
}

/* -- programs -------------------------------------------------------------- */

int main(int argc, char **argv) {
  if (argc < 3 || fcntl(IN, F_GETFD) < 0 || fcntl(OUT, F_GETFD) < 0) {
    fprintf(stderr, "This program is part of Bloodier and is started by it.\n");
    return 1;
  }
  if (argc > 4 && !strcmp(argv[1], "port")) return port(argv);
  adopt();
  int in[2], out[2], bad[2];
  if (pipe(in) || pipe(out) || pipe(bad)) fail("pipe");
  int own[] = {IN, OUT, in[0], in[1], out[0], out[1], bad[0], bad[1]};
  for (size_t i = 0; i < sizeof own / sizeof *own; i++) fcntl(own[i], F_SETFD, FD_CLOEXEC);
  child = fork();
  if (child < 0) fail("fork");
  if (child == 0) {
    setpgid(0, 0);
    dup2(in[0], 0), dup2(out[1], 1);
    if (argv[1][0] == '1') dup2(1, 2);
    execv(argv[2], argv + 2);
    int why = errno;
    if (write(bad[1], &why, sizeof why) < 0) _exit(126);
    _exit(127);
  }
  setpgid(child, child);
  signal(SIGPIPE, SIG_IGN);
  close(in[0]), close(out[1]), close(bad[1]);
  int why;
  if (read(bad[0], &why, sizeof why) == sizeof why) errno = why, fail(argv[2]);
  close(bad[0]);

  int to = in[1], from = out[0], room = 0;
  fcntl(to, F_SETFL, O_NONBLOCK);
  uint8_t *data = 0, piece[PIECE];
  size_t size = 0, at = 0;
  for (;;) {
    struct pollfd p[] = {
        {IN, POLLIN, 0}, {data ? to : -1, POLLOUT, 0}, {room && from >= 0 ? from : -1, POLLIN, 0}};
    int status;
    poll(p, 3, from < 0 ? 5 : data ? 1000 : -1);
    /* While a piece is on its way in, only requests for output can arrive. */
    if (p[0].revents & POLLIN) {
      uint8_t head[5];
      take(head, 5);
      size_t n = ((size_t)head[0] << 24 | (size_t)head[1] << 16 | (size_t)head[2] << 8 | head[3]) - 1;
      if (head[4] == 0 && data) end();
      if (head[4] == 0 && n > 0 && (data = malloc(n))) {
        take(data, n);
        size = n, at = 0;
      } else if (head[4] == 0) {
        if (n) end();
        give(2, 0, 0);
      } else if (head[4] == 1 && to >= 0) {
        close(to), to = -1;
      } else if (head[4] == 2) {
        room++;
      }
    } else if (p[0].revents & (POLLHUP | POLLERR | POLLNVAL)) {
      end();
    }
    if (data) {
      ssize_t r = to < 0 ? (errno = EPIPE, -1) : write(to, data + at, size - at);
      if (r > 0) at += (size_t)r;
      /* A program may stop reading early, as `head` does. The rest is dropped. */
      if (at == size || (r < 0 && errno != EAGAIN && errno != EINTR)) {
        free(data), data = 0;
        give(2, 0, 0);
      }
    }
    if (p[2].revents) {
      ssize_t r = read(from, piece, sizeof piece);
      if (r > 0) room--, give(0, piece, (size_t)r);
      else if (r == 0 || errno != EINTR) close(from), from = -1;
    }
    if (from < 0 && waitpid(child, &status, WNOHANG) == child) {
      uint8_t code = (uint8_t)(WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status));
      give(1, &code, 1);
      last(); /* whatever it left running in its group goes too */
    }
  }
}
