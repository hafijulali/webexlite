#ifndef WEBEXLITE_MESSAGE_ALERT_LEASE_H_
#define WEBEXLITE_MESSAGE_ALERT_LEASE_H_

#include <gio/gio.h>

namespace webexlite {

class AlertState;

// Ownership of a successful ReadAlertLease result transfers to the caller.
// Records are a{sv}, with exactly the access-only worker wire fields.
GVariant* ReadAlertLease(GCancellable* cancellable);
// Authorize and write while the caller holds the cross-process state lock.
bool PublishAlertLease(const AlertState& state, GVariant* record,
                       GCancellable* cancellable);
bool DeleteAlertLease(GCancellable* cancellable);
bool IsAlertLease(GVariant* record);

}  // namespace webexlite

#endif  // WEBEXLITE_MESSAGE_ALERT_LEASE_H_
