#include "my_application.h"

#include <cstring>

#ifdef WEBEXLITE_LINUX_ALERT_QUALIFICATION
namespace webexlite {
int RunLinuxMessageAlertWorker();
int RevokeLinuxMessageAlerts();
bool LinuxAlertGraphicalSession();
}
#endif

int main(int argc, char** argv) {
  if (argc > 1 && std::strcmp(argv[1], "--message-alert-activation") == 0) {
#ifdef WEBEXLITE_LINUX_ALERT_QUALIFICATION
    if (argc != 2) return 1;
#else
    return 1;
#endif
  }
  if (argc > 1 && std::strcmp(argv[1], "--message-alert-enrollment-check") == 0) {
#ifdef WEBEXLITE_LINUX_ALERT_QUALIFICATION
    if (argc == 2 && webexlite::LinuxAlertGraphicalSession()) {
      g_print("linux-message-alerts-v1\n");
      return 0;
    }
#endif
    return 1;
  }
  if (argc > 1 && std::strcmp(argv[1], "--message-alert-revoke") == 0) {
#ifdef WEBEXLITE_LINUX_ALERT_QUALIFICATION
    if (argc == 2) return webexlite::RevokeLinuxMessageAlerts();
#endif
    return 1;
  }
  if (argc > 1 && std::strcmp(argv[1], "--message-alert-worker") == 0) {
#ifdef WEBEXLITE_LINUX_ALERT_QUALIFICATION
    if (argc == 2) return webexlite::RunLinuxMessageAlertWorker();
#endif
    return 0;
  }
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
