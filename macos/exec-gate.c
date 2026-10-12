// platformci exec gate for the macOS guest: tart-guest-agent --exec-wrapper.
//
//   exec-gate CMD [ARGS...]     (the agent prefixes every `tart exec` with it)
//
// Runs CMD only if the first line of stdin equals the token in TOKEN_FILE;
// the rest of stdin is passed through to CMD untouched.
//
// Why: the agent's exec RPC listens on vsock port 8080 and is unauthenticated,
// and the guest's own CID is reachable from inside the guest, so without this
// any local user (a CI job as `ci`) could run commands as the agent's user,
// which is root here. The token lives in a root-only file in the guest and in
// a platformci-only file on the host.
//
// Compiled and signed with the hardened runtime on purpose: the RPC lets the
// caller set environment variables, so a script could be subverted with
// BASH_ENV and an unhardened binary with DYLD_INSERT_LIBRARIES. A caller who
// asks for another user can't read TOKEN_FILE and is denied.
//
// The token must arrive within TOKEN_WAIT seconds: `tart exec` without -i
// never closes stdin, and an exec that hangs until the client gives up ends in
// an abrupt disconnect, which wedges the agent (tart-guest-agent bug). A
// prompt, clean denial avoids that.
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define TOKEN_FILE "/var/db/platformci/exec-token"
#define MAX_TOKEN 128
#define TOKEN_WAIT 5

static void no_token(int sig) {
  (void)sig;
  static const char msg[] = "exec gate: denied (no token on stdin)\n";
  write(STDERR_FILENO, msg, sizeof msg - 1);
  _exit(126);
}

// Read one line without consuming anything after the newline.
static size_t read_line(int fd, char *buf, size_t cap) {
  size_t n = 0;
  char c;
  while (n < cap - 1 && read(fd, &c, 1) == 1 && c != '\n') buf[n++] = c;
  buf[n] = '\0';
  return n;
}

int main(int argc, char **argv) {
  if (argc < 2) return 126;
  char want[MAX_TOKEN] = {0}, got[MAX_TOKEN] = {0};
  int fd = open(TOKEN_FILE, O_RDONLY | O_NOFOLLOW);
  if (fd < 0) { fputs("exec gate: no token\n", stderr); return 126; }
  size_t wn = read_line(fd, want, sizeof want);
  close(fd);
  struct sigaction sa = {0};
  sa.sa_handler = no_token;
  sigaction(SIGALRM, &sa, NULL);
  sigset_t alrm;  // the deadline must fire even if SIGALRM arrived blocked
  sigemptyset(&alrm);
  sigaddset(&alrm, SIGALRM);
  sigprocmask(SIG_UNBLOCK, &alrm, NULL);
  alarm(TOKEN_WAIT);
  size_t gn = read_line(STDIN_FILENO, got, sizeof got);
  alarm(0);
  signal(SIGALRM, SIG_DFL);

  // Constant-time comparison over the full buffer.
  unsigned char diff = (unsigned char)(wn != gn || wn < 32);
  for (size_t i = 0; i < MAX_TOKEN; i++) diff |= (unsigned char)(want[i] ^ got[i]);
  memset(want, 0, sizeof want);
  memset(got, 0, sizeof got);
  if (diff) { fputs("exec gate: denied\n", stderr); return 126; }

  execvp(argv[1], argv + 1);
  perror("exec gate");
  return 127;
}
