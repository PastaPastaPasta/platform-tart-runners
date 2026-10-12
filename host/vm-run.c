// vm-run: launchd entry point for one Tart VM.
//
//   vm-run <vm> [tart run args...]
//
// Runs `tart run <vm> <args...>` (tart is this binary's sibling) and waits.
// Site-specific steps live in the sibling script `vm-hook`, so they can change
// without rebuilding this binary (which would void its Full Disk Access grant):
//   vm-hook prestart <vm>   before tart starts; non-zero exit = don't start
//   vm-hook stop <vm>       on SIGTERM: ask the guest to shut down
// On SIGTERM (launchd bootout, kickstart -k, host shutdown) it runs the stop
// hook, retrying every HELPER_RETRY seconds, and waits for tart to exit. tart
// itself has no SIGTERM handler, so without this a stop is a hard power-off.
// After GRACE seconds it falls back to SIGINT, which is `tart stop`, and after
// a further KILL_AFTER seconds to SIGKILL, so the whole stop fits inside the
// plist's ExitTimeOut (120 s).
//
// tart stays in vm-run's process group: launchd signals only vm-run, and if
// vm-run is ever killed, launchd's process-group cleanup takes tart with it
// instead of leaving an unsupervised VM behind.
//
// Maintenance without sudo: while $TART_HOME/hold/<vm> exists, vm-run does not
// start the VM; it waits a minute and exits, and launchd tries again. `vmctl
// hold` creates the file and shuts the guest down, `vmctl release` removes it.
//
// This is a compiled binary rather than a script on purpose: Full Disk Access
// (needed when TART_HOME is on an external volume) is granted to the program
// launchd starts and is inherited by its children (tart, softnet, the
// Virtualization XPC service). Granting it to a script would mean granting it
// to /bin/bash.
#include <errno.h>
#include <libgen.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef GRACE
#define GRACE 100
#endif
#define KILL_AFTER 10
#define HELPER_RETRY 10
#define POLL_US 200000

static volatile sig_atomic_t stop_requested;
static void on_term(int sig) { (void)sig; stop_requested = 1; }

static void say(const char *msg, const char *vm) {
  char ts[32];
  time_t now = time(NULL);
  strftime(ts, sizeof ts, "%Y-%m-%dT%H:%M:%S", localtime(&now));
  fprintf(stderr, "%s vm-run[%s]: %s\n", ts, vm, msg);
}

static pid_t spawn(char *const argv[]) {
  pid_t pid = fork();
  if (pid == 0) {
    // Undo anything inherited (a backgrounded parent starts with SIGINT
    // ignored), so the SIGINT fallback below always reaches tart.
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
    signal(SIGINT, SIG_DFL);
    signal(SIGTERM, SIG_DFL);
    execv(argv[0], argv);
    _exit(127);
  }
  return pid;
}

// Non-blocking reap. Returns 1 if pid has exited (status stored), 0 if not.
static int exited(pid_t pid, int *status) {
  pid_t r = waitpid(pid, status, WNOHANG);
  return r == pid || (r < 0 && errno == ECHILD);
}

int main(int argc, char **argv) {
  if (argc < 2) {
    fprintf(stderr, "usage: vm-run <vm> [tart run args...]\n");
    return 2;
  }
  char self[PATH_MAX], tart[PATH_MAX], hook[PATH_MAX];
  if (!realpath(argv[0], self)) { perror("realpath"); return 1; }
  const char *dir = dirname(self);
  snprintf(tart, sizeof tart, "%s/tart", dir);
  snprintf(hook, sizeof hook, "%s/vm-hook", dir);
  const char *vm = argv[1];

  const char *home = getenv("TART_HOME");
  char hold[PATH_MAX];
  snprintf(hold, sizeof hold, "%s/hold/%s", home ? home : ".", vm);
  if (access(hold, F_OK) == 0) {
    say("held for maintenance; not starting", vm);
    sleep(60);
    return 0;
  }

  char *pre[] = {hook, "prestart", (char *)vm, NULL};
  pid_t ph = spawn(pre);
  int ps = 0;
  if (ph < 0 || waitpid(ph, &ps, 0) != ph || !WIFEXITED(ps) || WEXITSTATUS(ps) != 0) {
    say("prestart hook failed; not starting", vm);
    return 1;
  }

  struct sigaction sa = {0};
  sa.sa_handler = on_term;
  sigaction(SIGTERM, &sa, NULL);

  char **run = calloc(argc + 2, sizeof *run);
  run[0] = tart;
  run[1] = "run";
  for (int i = 1; i < argc; i++) run[i + 1] = argv[i];
  pid_t child = spawn(run);
  if (child < 0) { perror("fork"); return 1; }

  // Poll rather than block in waitpid: a SIGTERM that lands before a blocking
  // wait would otherwise go unnoticed until launchd's SIGKILL.
  int status = 0;
  while (!stop_requested) {
    if (exited(child, &status)) return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
    usleep(POLL_US);
  }

  say("SIGTERM: shutting the guest down", vm);
  char *halt[] = {hook, "stop", (char *)vm, NULL};
  time_t start = time(NULL), last_helper = 0;
  pid_t helper = -1;
  while (time(NULL) - start < GRACE) {
    if (exited(child, &status)) {
      say("guest stopped", vm);
      if (helper > 0) { kill(helper, SIGKILL); waitpid(helper, NULL, 0); }
      return 0;
    }
    // (Re)run the helper if it isn't running: it fails fast while the guest
    // agent is not up yet (e.g. a stop during boot).
    int hs;
    if (helper > 0 && exited(helper, &hs)) helper = -1;
    if (helper < 0 && time(NULL) - last_helper >= HELPER_RETRY) {
      helper = spawn(halt);
      last_helper = time(NULL);
    }
    usleep(POLL_US);
  }

  say("guest still running; forcing tart stop", vm);
  if (helper > 0) { kill(helper, SIGKILL); waitpid(helper, NULL, 0); }
  kill(child, SIGINT);
  for (start = time(NULL); time(NULL) - start < KILL_AFTER; usleep(POLL_US))
    if (exited(child, &status)) return 0;
  say("tart did not stop; killing it", vm);
  kill(child, SIGKILL);
  waitpid(child, &status, 0);
  return 0;
}
