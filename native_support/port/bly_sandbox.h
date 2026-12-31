/* What the operating system lets a program behind a port do, taken from `allow:`. Blood's
 * compiler already checked that the code asks for nothing else. This holds even if that
 * check has a hole, or if C code is involved. `caps` is a comma separated list, or "off".
 * With "paths" in it, `paths` lists the files that `:fs` means, after an "r" or a "w".
 *
 * The launcher calls bly_sandbox_before between fork and exec, so the limits hold before any
 * code of the program runs, constructors of its libraries included. Those limits still let
 * the system load the program. Once loaded it calls bly_sandbox_after, which takes even that
 * away. A program that skips the second step keeps what is allowed anyway, and may read
 * system libraries. */
#ifndef BLOODIER_SANDBOX_H
#define BLOODIER_SANDBOX_H
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define BLY_UNUSED __attribute__((unused)) static

BLY_UNUSED int bly_can(const char *caps, const char *cap) { return strstr(caps, cap) != 0; }
BLY_UNUSED const char *bly_no_path(const char *path) {
  static char why[PATH_MAX + 128];
  snprintf(why, sizeof why, "`files:` lists %s: %s", path, strerror(errno));
  return why;
}

#ifdef __APPLE__
#include <sandbox.h>
#include <stdlib.h>

static struct {
  char *p;
  size_t n;
} bly_rules;
BLY_UNUSED void bly_rule(const char *text) {
  size_t n = strlen(text);
  if (!(bly_rules.p = realloc(bly_rules.p, bly_rules.n + n + 1))) abort();
  memcpy(bly_rules.p + bly_rules.n, text, n + 1);
  bly_rules.n += n;
}
BLY_UNUSED void bly_quote(const char *kind, const char *path) {
  bly_rule(" ("), bly_rule(kind), bly_rule(" \"");
  for (; *path; path++) {
    char one[] = {*path, 0};
    if (*path == '"' || *path == '\\') bly_rule("\\");
    bly_rule(one);
  }
  bly_rule("\")");
}
BLY_UNUSED const char *bly_sandbox_before(const char *caps, char **paths, const char *program) {
  if (bly_can(caps, "off")) return 0;
  int fs = bly_can(caps, "fs"), some = bly_can(caps, "paths");
  char real[PATH_MAX];
  if (!realpath(program, real)) return "its program is gone";
  /* The default does not cover facts about other processes, and one of those is the variables
   * each was started with. So that is denied by name. */
  bly_rule("(version 1)(deny default)(allow signal (target self))(deny process-info*)(allow process-info* (target self))"
           "(allow sysctl-read (sysctl-name-prefix \"hw.\") (sysctl-name-prefix \"machdep.cpu.\")"
           " (sysctl-name \"kern.osversion\") (sysctl-name \"kern.osrelease\") (sysctl-name \"kern.ostype\")"
           " (sysctl-name \"kern.osproductversion\") (sysctl-name \"kern.osvariant_status\") (sysctl-name \"kern.version\")"
           " (sysctl-name \"kern.maxfilesperproc\") (sysctl-name \"kern.argmax\") (sysctl-name \"kern.bootargs\")"
           " (sysctl-name \"kern.secure_kernel\") (sysctl-name \"kern.usrstack64\") (sysctl-name \"kern.ngroups\")"
           " (sysctl-name \"kern.hostname\") (sysctl-name \"kern.clockrate\") (sysctl-name \"vm.loadavg\")"
           " (sysctl-name \"security.mac.lockdown_mode_state\"))"
           "(allow file-read* (literal \"/dev/urandom\") (literal \"/dev/random\") (literal \"/dev/null\") (literal \"/\")"
           " (subpath \"/private/var/db/timezone\") (subpath \"/usr/share/zoneinfo\") (literal \"/private/etc/localtime\")"
           /* What it takes to load a program. */
           " (subpath \"/usr/lib\") (subpath \"/System/Library\") (subpath \"/System/Volumes/Preboot/Cryptexes\")"
           " (subpath \"/private/var/db/dyld\"))");
  bly_rule("(allow process-exec*"), bly_quote("literal", real);
  bly_rule(")(allow file-read* file-map-executable"), bly_quote("literal", real);
  bly_rule(" (subpath \"/usr/lib\") (subpath \"/System/Library\"))");
  if (fs && !some) bly_rule("(allow file*)");
  if (some) bly_rule("(allow file-read-metadata)");
  for (; some && *paths; paths++) {
    if (!realpath(*paths + 1, real)) return bly_no_path(*paths + 1);
    bly_rule(**paths == 'w' ? "(allow file*" : "(allow file-read*");
    bly_quote("subpath", real);
    bly_rule(")");
  }
  if (bly_can(caps, "net")) {
    /* Unix sockets lead to other programs on this machine. They are files, so they need `:fs`. */
    bly_rule(fs && !some ? "(allow network*)"
                         : "(allow network-outbound (remote ip) (literal \"/private/var/run/mDNSResponder\"))"
                           "(allow network-inbound (local ip))(allow network-bind (local ip))");
    /* Names and certificates are looked up through these services and files. */
    bly_rule("(allow system-socket)(allow mach-lookup"
             " (global-name \"com.apple.trustd\") (global-name \"com.apple.trustd.agent\")"
             " (global-name \"com.apple.SystemConfiguration.configd\")"
             " (global-name \"com.apple.SystemConfiguration.DNSConfiguration\")"
             " (global-name \"com.apple.system.opendirectoryd.libinfo\")"
             " (global-name \"com.apple.system.notification_center\"))"
             "(allow file-read-metadata (literal \"/var\") (literal \"/etc\") (literal \"/private/etc\"))"
             "(allow file-read* (literal \"/private/etc/hosts\") (literal \"/private/etc/resolv.conf\")"
             " (literal \"/private/etc/services\") (literal \"/private/etc/protocols\") (subpath \"/private/etc/ssl\")"
             " (literal \"/private/var/run/resolv.conf\"))");
  }
  char *error = 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  int refused = sandbox_init(bly_rules.p, 0, &error);
#pragma clang diagnostic pop
  free(bly_rules.p);
  return refused ? error ? error : "macOS refused the sandbox" : 0;
}
/* Here a process can only be limited once. */
BLY_UNUSED const char *bly_sandbox_after(const char *caps, char **paths) { return (void)caps, (void)paths, (const char *)0; }
#else
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <sched.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>

/* Landlock limits which files can be opened. With `files:` those are the ones it lists.
 * `:net` alone may read what is needed to look up names and check certificates. */
enum { BLY_EXEC = 1 << 0, BLY_WRITE = 1 << 1, BLY_READ = 1 << 2, BLY_LIST = 1 << 3, BLY_REFER = 1 << 13, BLY_TRUNCATE = 1 << 14 };
/* Remove a folder or file, make a folder, file or link, and move between folders. */
#define BLY_CHANGE (1 << 4 | 1 << 5 | 1 << 7 | 1 << 8 | 1 << 12 | BLY_REFER)
typedef struct {
  long rules;
  uint64_t handled;
} bly_lock;
static int bly_landlock_open(bly_lock *l) {
  long version = syscall(444, 0, 0, 1);
  l->handled = (1 << 13) - 1; /* everything in the first version */
  if (version >= 2) l->handled |= BLY_REFER;
  if (version >= 3) l->handled |= BLY_TRUNCATE;
  return version > 0 && (l->rules = syscall(444, &l->handled, sizeof l->handled, 0)) >= 0;
}
static const char *bly_landlock(bly_lock *l, const char *path, uint64_t allowed) {
  struct __attribute__((packed)) {
    uint64_t allowed;
    int32_t fd;
  } rule = {0, open(path, O_PATH | O_CLOEXEC)};
  struct stat what;
  if (rule.fd < 0 || fstat(rule.fd, &what)) return bly_no_path(path);
  rule.allowed = allowed & l->handled;
  if (!S_ISDIR(what.st_mode)) rule.allowed &= BLY_EXEC | BLY_WRITE | BLY_READ | BLY_TRUNCATE;
  long bad = syscall(445, l->rules, 1, &rule, 0);
  close(rule.fd);
  return bad ? bly_no_path(path) : 0;
}
static int bly_landlock_all(bly_lock *l, const char *const *names, size_t n, uint64_t allowed) {
  for (size_t i = 0; i < n; i++)
    if (!access(names[i], F_OK) && bly_landlock(l, names[i], allowed)) return 0;
  return 1;
}
#define BLY_LOCK_ALL(l, names, allowed) bly_landlock_all(l, names, sizeof names / sizeof *names, allowed)
/* `program` is there while it still has to be loaded. */
static const char *bly_sandbox_files(const char *caps, char **paths, const char *program) {
  static const char *const none = "this Linux kernel cannot limit which files the code opens (it needs Landlock)";
  static const char *const names[] = {
      "/etc/resolv.conf", "/etc/hosts", "/etc/nsswitch.conf", "/etc/host.conf", "/etc/gai.conf", "/etc/services",
      "/etc/protocols", "/etc/localtime", "/etc/ssl/certs", "/etc/ssl/cert.pem", "/etc/ssl/openssl.cnf",
      "/etc/pki/tls/certs", "/etc/pki/tls/cert.pem", "/etc/pki/ca-trust", "/etc/ca-certificates",
      "/etc/crypto-policies", "/usr/share/ca-certificates", "/usr/share/zoneinfo", "/usr/local/share/ca-certificates",
      "/usr/lib/ssl", "/run/systemd/resolve", "/dev/null", "/dev/urandom"};
  static const char *const loader[] = {"/lib",     "/lib64",         "/usr/lib",         "/usr/lib64",         "/usr/local/lib",
                                       "/nix/store", "/etc/ld.so.cache", "/etc/ld.so.preload", "/etc/ld-musl-aarch64.path", "/etc/ld-musl-x86_64.path"};
  int some = bly_can(caps, "paths"), net = bly_can(caps, "net"), every = bly_can(caps, "fs") && !some;
  /* Without files or network the code cannot open anything once it is loaded, and only C code
   * could run before that. */
  int must = some || net || bly_can(caps, "ffi");
  const char *why;
  bly_lock l;
  if (every || (!program && !some && !net)) return 0;
  if (!bly_landlock_open(&l)) return must ? none : 0;
  if (program && (!BLY_LOCK_ALL(&l, loader, BLY_READ | BLY_LIST | BLY_EXEC) || bly_landlock(&l, program, BLY_READ | BLY_EXEC))) return none;
  if (net && !BLY_LOCK_ALL(&l, names, BLY_READ | BLY_LIST)) return none;
  for (; some && *paths; paths++)
    if ((why = bly_landlock(&l, *paths + 1, BLY_READ | BLY_LIST | (**paths == 'w' ? BLY_WRITE | BLY_TRUNCATE | BLY_CHANGE : 0)))) return why;
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) || syscall(446, l.rules, 0)) return must ? none : 0;
  close((int)l.rules);
  return 0;
}

/* Every call that is not listed fails with "operation not permitted". */
static const int bly_base[] = {
    __NR_read, __NR_write, __NR_readv, __NR_writev, __NR_pread64, __NR_close, __NR_lseek, __NR_fstat,
    __NR_mmap, __NR_munmap, __NR_mprotect, __NR_mremap, __NR_madvise, __NR_brk, __NR_futex,
    __NR_clock_gettime, __NR_clock_getres, __NR_clock_nanosleep, __NR_nanosleep, __NR_gettimeofday,
    __NR_rt_sigaction, __NR_rt_sigprocmask, __NR_rt_sigreturn, __NR_rt_sigtimedwait, __NR_sigaltstack,
    __NR_restart_syscall, __NR_exit, __NR_exit_group, __NR_getrandom, __NR_sched_yield,
    __NR_sched_getaffinity, __NR_getpid, __NR_gettid, __NR_getuid, __NR_geteuid, __NR_getgid, __NR_getegid,
    __NR_ppoll, __NR_uname, __NR_sysinfo, __NR_set_robust_list, __NR_set_tid_address, __NR_membarrier,
    __NR_dup, __NR_dup3, __NR_getrusage, __NR_getcpu,
#ifdef __NR_rseq
    __NR_rseq,
#endif
#ifdef __NR_poll
    __NR_poll, __NR_dup2, __NR_time,
#endif
};
static const int bly_fs[] = {
    __NR_newfstatat, __NR_statx, __NR_faccessat, __NR_getdents64, __NR_mkdirat, __NR_unlinkat,
    __NR_renameat2, __NR_linkat, __NR_symlinkat, __NR_readlinkat,
    __NR_ftruncate, __NR_fsync, __NR_fdatasync, __NR_getcwd,
    __NR_chdir, __NR_fchdir, __NR_flock, __NR_sendfile, __NR_copy_file_range, __NR_pwrite64, __NR_preadv,
    __NR_pwritev, __NR_fallocate, __NR_fadvise64, __NR_statfs, __NR_fstatfs, __NR_umask, __NR_msync,
    __NR_sync_file_range, __NR_renameat,
#ifdef __NR_faccessat2
    __NR_faccessat2,
#endif
#ifdef __NR_open
    __NR_stat, __NR_lstat, __NR_access, __NR_getdents, __NR_mkdir, __NR_rmdir, __NR_unlink,
    __NR_rename, __NR_link, __NR_symlink, __NR_readlink, __NR_creat,
#endif
};
/* These change files that Landlock does not look at, or hide how they open one. */
static const int bly_any[] = {
    __NR_fchmod, __NR_fchown, __NR_fchmodat, __NR_fchownat, __NR_truncate, __NR_utimensat,
#ifdef __NR_open
    __NR_chmod, __NR_chown, __NR_lchown,
#endif
#ifdef __NR_openat2
    __NR_openat2,
#endif
};
static const int bly_net[] = {
    __NR_connect, __NR_accept, __NR_accept4, __NR_bind, __NR_listen, __NR_sendto,
    __NR_recvfrom, __NR_sendmsg, __NR_recvmsg, __NR_sendmmsg, __NR_recvmmsg, __NR_getsockopt, __NR_setsockopt,
    __NR_getsockname, __NR_getpeername, __NR_shutdown, __NR_epoll_create1, __NR_epoll_ctl, __NR_epoll_pwait,
    __NR_eventfd2, __NR_pselect6, __NR_sendfile, __NR_newfstatat, __NR_statx, __NR_faccessat,
    __NR_getdents64, __NR_readlinkat, __NR_timerfd_create, __NR_timerfd_settime,
#ifdef __NR_open
    __NR_stat, __NR_lstat, __NR_access, __NR_epoll_wait, __NR_epoll_create, __NR_select, __NR_readlink,
#endif
};
/* What it takes to start a program, and then to take these away. */
static const int bly_loader[] = {
    __NR_execve, __NR_newfstatat, __NR_faccessat, __NR_readlinkat, __NR_getcwd, __NR_prlimit64, __NR_prctl, __NR_seccomp,
    444, 445, 446, /* Landlock */
#ifdef __NR_open
    __NR_arch_prctl, __NR_access, __NR_stat, __NR_readlink,
#endif
};
#define BLY_ADD(...) filter[n++] = (struct sock_filter)__VA_ARGS__
#define BLY_ARG(i) {BPF_LD | BPF_W | BPF_ABS, 0, 0, offsetof(struct seccomp_data, args[i])}
#define BLY_NR {BPF_LD | BPF_W | BPF_ABS, 0, 0, offsetof(struct seccomp_data, nr)}
#define BLY_RET(x) {BPF_RET | BPF_K, 0, 0, x}
#define BLY_ALL(list)                                             \
  for (size_t i = 0; i < sizeof list / sizeof *list; i++) {       \
    BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 0, 1, (uint32_t)list[i]}); \
    BLY_ADD(BLY_RET(SECCOMP_RET_ALLOW));                          \
  }
static const char *bly_sandbox_calls(const char *caps, int loading) {
  int fs = bly_can(caps, "fs"), every = fs && !bly_can(caps, "paths");
  struct sock_filter filter[640];
  unsigned short n = 0;
#ifdef __x86_64__
  const uint32_t arch = AUDIT_ARCH_X86_64;
#else
  const uint32_t arch = AUDIT_ARCH_AARCH64;
#endif
  BLY_ADD({BPF_LD | BPF_W | BPF_ABS, 0, 0, offsetof(struct seccomp_data, arch)});
  BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 1, 0, arch});
  BLY_ADD(BLY_RET(SECCOMP_RET_KILL_PROCESS));
  BLY_ADD(BLY_NR);
  BLY_ALL(bly_base)
  if (loading) BLY_ALL(bly_loader)
  if (fs) BLY_ALL(bly_fs)
  /* How files are opened. */
  static const struct {
    uint32_t call;
    int flags;
  } opens[] = {{__NR_openat, 2},
#ifdef __NR_open
               {__NR_open, 1},
#endif
  };
  for (size_t i = 0; i < sizeof opens / sizeof *opens && (fs || loading || bly_can(caps, "net")); i++) {
    if (every) {
      BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 0, 1, opens[i].call});
      BLY_ADD(BLY_RET(SECCOMP_RET_ALLOW));
    } else if (!fs) {
      /* Only to read. */
      BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 0, 4, opens[i].call});
      BLY_ADD(BLY_ARG(opens[i].flags));
      BLY_ADD({BPF_JMP | BPF_JSET | BPF_K, 1, 0, O_ACCMODE | O_CREAT | O_TRUNC});
      BLY_ADD(BLY_RET(SECCOMP_RET_ALLOW));
      BLY_ADD(BLY_RET(SECCOMP_RET_ERRNO | EPERM));
    } else {
      /* Opened neither to read nor to write, a file can still be emptied, or have its mode
       * changed, and Landlock before its third version does not see that. */
      BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 0, 8, opens[i].call});
      BLY_ADD(BLY_ARG(opens[i].flags));
      BLY_ADD({BPF_ALU | BPF_AND | BPF_K, 0, 0, O_ACCMODE});
      BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 4, 0, O_ACCMODE});
      BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 0, 2, O_RDONLY});
      BLY_ADD(BLY_ARG(opens[i].flags));
      BLY_ADD({BPF_JMP | BPF_JSET | BPF_K, 1, 0, O_TRUNC});
      BLY_ADD(BLY_RET(SECCOMP_RET_ALLOW));
      BLY_ADD(BLY_RET(SECCOMP_RET_ERRNO | EPERM));
    }
  }
  if (every) BLY_ALL(bly_any)
  if (bly_can(caps, "net")) BLY_ALL(bly_net)
  /* A thread can only signal its own process, which is how abort() ends it. */
  BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 0, 4, __NR_tgkill});
  BLY_ADD(BLY_ARG(0));
  BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 0, 1, (uint32_t)getpid()});
  BLY_ADD(BLY_RET(SECCOMP_RET_ALLOW));
  BLY_ADD(BLY_RET(SECCOMP_RET_ERRNO | EPERM));
  /* The rest of fcntl could have the kernel send a signal to any process of this user. */
  static const uint32_t commands[] = {F_DUPFD, F_DUPFD_CLOEXEC, F_GETFD, F_SETFD, F_GETFL, F_SETFL,
                                      F_GETLK, F_SETLK, F_SETLKW, 36, 37, 38 /* the same, per open file */};
  enum { COMMANDS = sizeof commands / sizeof *commands };
  BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 0, 2 + 2 * COMMANDS, __NR_fcntl});
  BLY_ADD(BLY_ARG(1));
  BLY_ALL(commands)
  BLY_ADD(BLY_RET(SECCOMP_RET_ERRNO | EPERM));
  /* Unix sockets lead to other programs on this machine, some of which run as root. They
   * are files, so they need `:fs` too. */
  if (bly_can(caps, "net") && every) {
    static const int sockets[] = {__NR_socket, __NR_socketpair};
    BLY_ALL(sockets)
  } else if (bly_can(caps, "net")) {
    static const int families[] = {AF_INET, AF_INET6, AF_NETLINK};
    BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 0, 8, __NR_socket});
    BLY_ADD(BLY_ARG(0));
    BLY_ALL(families)
    BLY_ADD(BLY_RET(SECCOMP_RET_ERRNO | EPERM));
  }
  if (bly_can(caps, "threads")) {
    /* clone3 hides its flags in memory, so libc is told to use clone, whose flags show. */
    BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 0, 1, 435});
    BLY_ADD(BLY_RET(SECCOMP_RET_ERRNO | ENOSYS));
    BLY_ADD({BPF_JMP | BPF_JEQ | BPF_K, 0, 4, __NR_clone});
    BLY_ADD(BLY_ARG(0));
    BLY_ADD({BPF_JMP | BPF_JSET | BPF_K, 0, 1, CLONE_THREAD});
    BLY_ADD(BLY_RET(SECCOMP_RET_ALLOW));
    BLY_ADD(BLY_RET(SECCOMP_RET_ERRNO | EPERM));
  }
  BLY_ADD(BLY_RET(SECCOMP_RET_ERRNO | EPERM));
  struct sock_fprog program = {n, filter};
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) ||
      syscall(__NR_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_TSYNC, &program))
    return "this Linux system does not let a program limit itself (it needs seccomp)";
  return 0;
}
BLY_UNUSED const char *bly_sandbox_before(const char *caps, char **paths, const char *program) {
  if (bly_can(caps, "off")) return 0;
  const char *why = bly_sandbox_files(caps, paths, program);
  return why ? why : bly_sandbox_calls(caps, 1);
}
BLY_UNUSED const char *bly_sandbox_after(const char *caps, char **paths) {
  if (bly_can(caps, "off")) return 0;
  const char *why = bly_sandbox_files(caps, paths, 0);
  return why ? why : bly_sandbox_calls(caps, 0);
}
#endif
#endif
