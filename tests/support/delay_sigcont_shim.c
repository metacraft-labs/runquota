// A test shim, preloaded into a `runquota jobserver` bridge: it delays the
// return of every kill(-pgid, SIGCONT) the bridge makes by DELAYCONT_US
// microseconds. That widens the window between continuing the command's
// stopped group and whatever the bridge does next to a fixed, large size,
// so a test can tell, deterministically, whether a stop report that arrives
// in that window survives (it must: the bridge clears reports BEFORE it
// continues the command, never after).
//
// When DELAYCONT_MARK names a file, the shim creates it the first time it
// delays a call, so a test can confirm the shim was really loaded.
//
// Linux: preloaded with LD_PRELOAD; the real kill is found with
// dlsym(RTLD_NEXT) (dlsym(3), https://man7.org/linux/man-pages/man3/dlsym.3.html).
// macOS: inserted with DYLD_INSERT_LIBRARIES; a two-level namespace image
// does not bind to a symbol it merely defines, so the replacement is
// registered in the __DATA,__interpose section, which dyld honours for
// inserted libraries (dyld(1),
// https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man1/dyld.1.html).
#define _GNU_SOURCE
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <unistd.h>

static void delay_after(pid_t pid, int sig) {
  if (sig != SIGCONT || pid >= -1)
    return;
  const char *mark = getenv("DELAYCONT_MARK");
  if (mark) {
    int fd = open(mark, O_WRONLY | O_CREAT, 0600);
    if (fd >= 0)
      close(fd);
  }
  const char *delay = getenv("DELAYCONT_US");
  if (delay)
    usleep((useconds_t)atoi(delay));
}

#ifdef __APPLE__
static int delaying_kill(pid_t pid, int sig) {
  // Inside the inserted library itself `kill` is not interposed.
  int result = kill(pid, sig);
  delay_after(pid, sig);
  return result;
}

__attribute__((used)) static const struct {
  const void *replacement;
  const void *replacee;
} interposers[] __attribute__((section("__DATA,__interpose"))) = {
    {(const void *)delaying_kill, (const void *)kill},
};
#else
#include <dlfcn.h>

int kill(pid_t pid, int sig) {
  static int (*real_kill)(pid_t, int);
  if (!real_kill)
    real_kill = (int (*)(pid_t, int))dlsym(RTLD_NEXT, "kill");
  int result = real_kill(pid, sig);
  delay_after(pid, sig);
  return result;
}
#endif
