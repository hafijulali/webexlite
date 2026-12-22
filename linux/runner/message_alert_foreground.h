#ifndef WEBEXLITE_MESSAGE_ALERT_FOREGROUND_H_
#define WEBEXLITE_MESSAGE_ALERT_FOREGROUND_H_

#include <flutter_linux/flutter_linux.h>

#include <functional>
#include <string>

namespace webexlite {
std::string LinuxAlertManagedRoot(bool enrolled);
bool LinuxAlertGraphicalSession();

// The production bridge keeps its own registered portal peer. The fixture
// supplies a private peer and session predicate without changing host policy.
class LinuxAlertForeground {
 public:
  LinuxAlertForeground(std::string directory, GDBusProxy* portal,
                       std::function<bool()> eligible, bool manage_timer);
  ~LinuxAlertForeground();
  LinuxAlertForeground(const LinuxAlertForeground&) = delete;
  LinuxAlertForeground& operator=(const LinuxAlertForeground&) = delete;
  FlValue* Call(const char* method, FlValue* args);
  FlValue* Resolve(const std::string& opaque_reference);
  bool RetryCleanup();

 private:
  bool Permission();
  bool Cleanup();
  std::string directory_;
  GDBusProxy* portal_;
  std::function<bool()> eligible_;
  bool manage_timer_;
};

void InstallLinuxAlertActivation(GApplication* app);
void AttachLinuxAlertForeground(GApplication* app, FlView* view);
void RegisterLinuxAlertAction(GApplication* app,
                              std::function<void(const char*)> route);
}  // namespace webexlite

#endif
