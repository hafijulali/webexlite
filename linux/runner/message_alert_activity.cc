#include "message_alert_activity.h"

#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

namespace webexlite {

// A separate journal lock covers concurrent invocations without changing
// worker ownership, which remains nonblocking and independent of diagnostics.
void RecordLinuxAlertActivity(const std::string& directory, const char* code, gint64 started) {
  const auto path = directory + "/notification-worker-native.tsv";
  const int descriptor = open((path + ".lock").c_str(),
                              O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
  if (descriptor < 0) return;
  struct LockGuard { int fd; ~LockGuard() { close(fd); } } guard{descriptor};
  struct stat lock_info{};
  if (fstat(descriptor, &lock_info) != 0 || !S_ISREG(lock_info.st_mode) ||
      lock_info.st_uid != geteuid() || (lock_info.st_mode & 0077) ||
      flock(descriptor, LOCK_EX) != 0) return;

  std::string history;
  struct stat info{};
  if (lstat(path.c_str(), &info) == 0 && S_ISREG(info.st_mode) &&
      info.st_uid == geteuid() && info.st_size <= 32768) {
    g_autofree gchar* bytes = nullptr;
    gsize length = 0;
    if (g_file_get_contents(path.c_str(), &bytes, &length, nullptr)) {
      history.assign(bytes, length);
      size_t offset = history.size();
      for (int i = 0; i < 256 && offset != std::string::npos; ++i) {
        offset = offset == 0 ? std::string::npos : history.rfind('\n', offset - 1);
      }
      if (offset != std::string::npos) history.erase(0, offset + 1);
    }
  }
  const std::string value(code);
  const auto separator = value.find(':');
  const auto outcome = value.substr(0, separator);
  const auto reason = value.substr(separator + 1);
  const auto duration = outcome == "start" ? 0 :
      (g_get_monotonic_time() - started) / 1000;
  history += std::to_string(g_get_real_time() / 1000) +
      "\tUTC\tlinux_alert_worker\tsystemd_timer\t" + outcome + "\t" +
      std::to_string(duration) + "\t" + reason + "\n";
  g_file_set_contents_full(path.c_str(), history.data(), history.size(),
      static_cast<GFileSetContentsFlags>(G_FILE_SET_CONTENTS_CONSISTENT |
                                        G_FILE_SET_CONTENTS_DURABLE),
      0600, nullptr);
}

}  // namespace webexlite
