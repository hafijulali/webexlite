#ifndef WEBEXLITE_MESSAGE_ALERT_STATE_H_
#define WEBEXLITE_MESSAGE_ALERT_STATE_H_

#include <gio/gio.h>

#include <string>
#include <vector>

namespace webexlite {

struct AlertAuthority {
  std::string scope;
  std::string uid;
  gint64 epoch = -1;
  gint64 since = 0;
  std::string cursor;
  gint64 defer_until = 0;
  gint64 last_completed = 0;
};

enum class AlertReservation { kReserved, kHandled, kRejected };

// The pause marker is written independently of the state lock. This fences a
// running worker even when that worker is holding the transaction open.
bool SuspendAlertDelivery(const std::string& directory);
bool ResumeAlertDelivery(const std::string& directory);
bool AlertDeliverySuspended(const std::string& directory);

// One short cross-process transaction. No access-token fields are serialized.
// The caller owns the dedicated private directory and holds the transaction
// through the OS submission if a reservation succeeds.
class AlertState {
 public:
  explicit AlertState(const std::string& directory, gint64 lock_until = 0);
  ~AlertState();
  AlertState(const AlertState&) = delete;
  AlertState& operator=(const AlertState&) = delete;

  bool ready() const { return ready_; }
  AlertAuthority Read() const;
  std::string Activate(const std::string& uid, gint64 epoch, gint64 now);
  bool Fence(bool revoke = false);
  bool RevocationPending() const;
  bool FinishRevocation();
  std::vector<std::string> References() const;
  bool AcknowledgeWithdrawal(const std::string& reference);
  bool Checkpoint(const std::string& scope, gint64 since,
                  const std::string& cursor);
  bool Defer(const std::string& scope, gint64 until);
  AlertReservation Reserve(const std::string& scope, const std::string& key,
                           GVariant* tap, std::string* reference,
                           bool scanned = false, gint64 created_at = 0);
  std::vector<std::string> PrunableReferences() const;
  bool AcknowledgePrune(const std::string& reference);
  GVariant* Resolve(const std::string& reference) const;

 private:
  bool Retirable(const char* group, const AlertAuthority& current) const;
  bool Save();
  int lock_ = -1;
  bool ready_ = false;
  std::string path_;
  GKeyFile* data_ = nullptr;
};

}  // namespace webexlite

#endif  // WEBEXLITE_MESSAGE_ALERT_STATE_H_
