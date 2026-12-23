#include "../runner/message_alert_activity.h"

#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

#include <cassert>
#include <fstream>
#include <iostream>
#include <string>

namespace {
using webexlite::RecordLinuxAlertActivity;

void Wait(pid_t pid, int signal = 0) {
  int status = 0;
  assert(waitpid(pid, &status, 0) == pid);
  if (signal) {
    assert(WIFSIGNALED(status) && WTERMSIG(status) == signal);
  } else {
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
  }
}
}  // namespace

int main() {
  GError* error = nullptr;
  g_autofree gchar* directory = g_dir_make_tmp("webexlite-worker-test-XXXXXX", &error);
  assert(directory && !error);
  const std::string path = std::string(directory) + "/notification-worker-native.tsv";

  // The writer starts in its own process and dies without running cleanup.
  pid_t worker = fork();
  assert(worker >= 0);
  if (worker == 0) {
    RecordLinuxAlertActivity(directory, "start:invoked", g_get_monotonic_time());
    kill(getpid(), SIGKILL);
    _exit(1);
  }
  Wait(worker, SIGKILL);
  std::ifstream after_kill(path);
  std::string line;
  assert(std::getline(after_kill, line));
  assert(line.find("\tUTC\tlinux_alert_worker\tsystemd_timer\tstart\t0\tinvoked") !=
         std::string::npos);
  assert(!std::getline(after_kill, line));

  // Push beyond retention with overlapping invocations from multiple processes.
  pid_t writers[4];
  for (auto& writer : writers) {
    writer = fork();
    assert(writer >= 0);
    if (writer == 0) {
      const auto started = g_get_monotonic_time();
      for (int i = 0; i < 100; ++i) {
        RecordLinuxAlertActivity(directory, "skip:alerts_disabled", started);
      }
      _exit(0);
    }
  }
  for (const auto writer : writers) Wait(writer);
  RecordLinuxAlertActivity(directory, "skip:account_unavailable", g_get_monotonic_time());
  std::ifstream latest(path);
  int retained = 0;
  while (std::getline(latest, line)) {
    assert(line.find("\tUTC\tlinux_alert_worker\tsystemd_timer\tskip\t") !=
           std::string::npos);
    assert(line.find(retained < 255 ? "\talerts_disabled" : "\taccount_unavailable") !=
           std::string::npos);
    ++retained;
  }
  assert(retained == 256);
  unlink(path.c_str());
  unlink((path + ".lock").c_str());
  assert(rmdir(directory) == 0);
  std::cout << "Durable process-exit start and concurrent rotation verified\n";
}
