#ifndef WEBEXLITE_MESSAGE_ALERT_PORTAL_H_
#define WEBEXLITE_MESSAGE_ALERT_PORTAL_H_

#include <gio/gio.h>

namespace webexlite {

inline constexpr char kAlertPortalName[] = "org.freedesktop.portal.Desktop";
inline constexpr char kAlertPortalPath[] = "/org/freedesktop/portal/desktop";
inline constexpr char kAlertPortalInterface[] =
    "org.freedesktop.portal.Notification";
inline constexpr char kAlertAction[] = "app.open-message-alert";
inline constexpr char kLinuxAlertAppId[] = "dev.hafijul.webexlite";

// The supplied bus is borrowed. Connect creates a dedicated bus peer when
// called without one; a prior unrelated portal call cannot pick its identity.
GDBusProxy* ConnectAlertPortal(GDBusConnection* bus = nullptr);
bool AlertPortalPermission(GDBusConnection* bus);

enum class AlertSubmission { kAcknowledged, kUnacknowledged, kInvalidId };

// The caller must authorize the run and reserve this opaque UUID durably
// before submitting. Keep one UUID per delivery ledger entry across processes.
AlertSubmission SubmitMessageAlert(GDBusProxy* portal, const char* id,
                                   const char* body, GCancellable* cancellable,
                                   const char* title = nullptr);
AlertSubmission RemoveMessageAlert(GDBusProxy* portal, const char* id,
                                   GCancellable* cancellable);

}  // namespace webexlite

#endif  // WEBEXLITE_MESSAGE_ALERT_PORTAL_H_
