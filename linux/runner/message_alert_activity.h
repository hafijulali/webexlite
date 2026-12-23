#ifndef WEBEXLITE_LINUX_MESSAGE_ALERT_ACTIVITY_H_
#define WEBEXLITE_LINUX_MESSAGE_ALERT_ACTIVITY_H_

#include <glib.h>

#include <string>

namespace webexlite {
void RecordLinuxAlertActivity(const std::string& directory, const char* code,
                              gint64 started);
}  // namespace webexlite

#endif
