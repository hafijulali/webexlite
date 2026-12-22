#include "message_alert_state.h"

#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>

namespace webexlite {
namespace {
constexpr char kAuthority[] = "authority";
constexpr char kDelivery[] = "delivery-";
constexpr size_t kMaxReferences = 4096;
constexpr size_t kMaxForegroundReferences = 512;
constexpr size_t kKeepRecent = 256;
constexpr size_t kMaxCursor = 65536;
constexpr off_t kMaxState = 8 * 1024 * 1024;

bool Private(const struct stat& value) {
  return value.st_uid == geteuid() && (value.st_mode & 0077) == 0;
}

std::string Text(GKeyFile* file, const char* group, const char* key) {
  g_autofree gchar* result = g_key_file_get_string(file, group, key, nullptr);
  return result ? result : "";
}

gint64 Number(GKeyFile* file, const char* key, gint64 fallback = 0) {
  g_autoptr(GError) error = nullptr;
  const auto value = g_key_file_get_int64(file, kAuthority, key, &error);
  return error ? fallback : value;
}

bool Uuid(const std::string& value) {
  return g_uuid_string_is_valid(value.c_str()) &&
         value.find_first_of("ABCDEF") == std::string::npos;
}

bool Matches(GVariant* tap, const char* field, const std::string& expected) {
  const char* value = nullptr;
  return g_variant_lookup(tap, field, "&s", &value) && value == expected;
}
}  // namespace

bool SuspendAlertDelivery(const std::string& directory) {
  struct stat info{};
  if (lstat(directory.c_str(), &info) != 0 || !S_ISDIR(info.st_mode) ||
      !Private(info)) return false;
  const auto flags = static_cast<GFileSetContentsFlags>(
      G_FILE_SET_CONTENTS_CONSISTENT | G_FILE_SET_CONTENTS_DURABLE);
  return g_file_set_contents_full((directory + "/suspended").c_str(), "1\n",
                                  2, flags, 0600, nullptr);
}

bool ResumeAlertDelivery(const std::string& directory) {
  return unlink((directory + "/suspended").c_str()) == 0 || errno == ENOENT;
}

bool AlertDeliverySuspended(const std::string& directory) {
  struct stat info{};
  return lstat((directory + "/suspended").c_str(), &info) == 0 || errno != ENOENT;
}

AlertState::AlertState(const std::string& directory, gint64 lock_until)
    : path_(directory + "/state"), data_(g_key_file_new()) {
  struct stat info{};
  if (lstat(directory.c_str(), &info) != 0 || !S_ISDIR(info.st_mode) ||
      !Private(info)) return;
  lock_ = open((directory + "/lock").c_str(),
               O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
  if (lock_ < 0 || fstat(lock_, &info) != 0 || !S_ISREG(info.st_mode) ||
      !Private(info)) return;
  while (flock(lock_, LOCK_EX | LOCK_NB) != 0) {
    if ((errno != EWOULDBLOCK && errno != EINTR) ||
        g_get_monotonic_time() >= lock_until) return;
    g_usleep(10000);
  }
  if (lstat(path_.c_str(), &info) != 0) {
    ready_ = errno == ENOENT;
    return;
  }
  if (!S_ISREG(info.st_mode) || !Private(info) || info.st_size > kMaxState) return;
  ready_ = g_key_file_load_from_file(data_, path_.c_str(), G_KEY_FILE_NONE, nullptr);
}

AlertState::~AlertState() {
  g_key_file_unref(data_);
  if (lock_ >= 0) close(lock_);
}

bool AlertState::Save() {
  if (!ready_) return false;
  gsize size = 0;
  g_autofree gchar* raw = g_key_file_to_data(data_, &size, nullptr);
  const auto flags = static_cast<GFileSetContentsFlags>(
      G_FILE_SET_CONTENTS_CONSISTENT | G_FILE_SET_CONTENTS_DURABLE);
  ready_ = size <= static_cast<gsize>(kMaxState) &&
           g_file_set_contents_full(path_.c_str(), raw, size, flags, 0600, nullptr);
  return ready_;
}

AlertAuthority AlertState::Read() const {
  if (!ready_) return {};
  return {Text(data_, kAuthority, "scope"), Text(data_, kAuthority, "uid"),
          Number(data_, "epoch", -1), Number(data_, "since"),
          Text(data_, kAuthority, "cursor"), Number(data_, "defer"),
          Number(data_, "last-completed")};
}

std::string AlertState::Activate(const std::string& uid, gint64 epoch, gint64 now) {
  if (!ready_ || !Uuid(uid) || epoch < 0 || now <= 0) return "";
  const auto old = Read();
  if (uid != old.uid || epoch != old.epoch) {
    g_key_file_unref(data_);
    data_ = g_key_file_new();
    g_key_file_set_int64(data_, kAuthority, "since", now);
  }
  g_autofree gchar* scope = g_uuid_string_random();
  g_key_file_set_string(data_, kAuthority, "scope", scope);
  g_key_file_set_string(data_, kAuthority, "uid", uid.c_str());
  g_key_file_set_int64(data_, kAuthority, "epoch", epoch);
  return Save() ? scope : "";
}

bool AlertState::Fence(bool revoke) {
  if (!ready_) return false;
  g_key_file_remove_key(data_, kAuthority, "scope", nullptr);
  if (revoke) g_key_file_set_boolean(data_, kAuthority, "revoking", TRUE);
  return Save();
}

bool AlertState::RevocationPending() const {
  return ready_ && g_key_file_get_boolean(data_, kAuthority, "revoking", nullptr);
}

bool AlertState::FinishRevocation() {
  if (!ready_ || !Read().scope.empty()) return false;
  g_key_file_remove_key(data_, kAuthority, "revoking", nullptr);
  return Save();
}

std::vector<std::string> AlertState::References() const {
  std::vector<std::string> references;
  if (!ready_) return references;
  gsize count = 0;
  g_auto(GStrv) groups = g_key_file_get_groups(data_, &count);
  for (gsize i = 0; i < count && references.size() < kMaxReferences; ++i) {
    if (g_str_has_prefix(groups[i], kDelivery)) {
      const std::string id(groups[i] + sizeof(kDelivery) - 1);
      if (Uuid(id)) references.push_back(id);
    }
  }
  return references;
}

bool AlertState::AcknowledgeWithdrawal(const std::string& reference) {
  if (!ready_ || !Uuid(reference) || !Read().scope.empty()) return false;
  g_key_file_remove_group(data_, (kDelivery + reference).c_str(), nullptr);
  return Save();
}

bool AlertState::Checkpoint(const std::string& scope, gint64 since,
                            const std::string& cursor) {
  const auto current = Read();
  if (!Uuid(scope) || scope != current.scope || since < current.since ||
      since > g_get_real_time() / 1000 || cursor.size() > kMaxCursor ||
      (since > current.since && current.cursor.empty()) ||
      (!cursor.empty() && since != current.since)) return false;
  g_key_file_set_int64(data_, kAuthority, "since", since);
  g_key_file_set_string(data_, kAuthority, "cursor", cursor.c_str());
  if (cursor.empty() && !current.cursor.empty() && since > current.since) {
    g_key_file_set_int64(data_, kAuthority, "completed-watermark", since);
    g_key_file_set_int64(data_, kAuthority, "last-completed", g_get_real_time() / 1000);
  }
  return Save();
}

bool AlertState::Defer(const std::string& scope, gint64 until) {
  const auto current = Read();
  constexpr gint64 kWeek = 7LL * 24 * 60 * 60 * 1000;
  if (!Uuid(scope) || scope != current.scope || until <= 0 ||
      until > g_get_real_time() / 1000 + kWeek) return false;
  if (until <= current.defer_until) return true;
  g_key_file_set_int64(data_, kAuthority, "defer", until);
  return Save();
}

AlertReservation AlertState::Reserve(const std::string& scope,
                                     const std::string& key, GVariant* tap,
                                     std::string* reference, bool scanned,
                                     gint64 created_at) {
  const auto current = Read();
  const std::string prefix =
      current.uid + "/" + std::to_string(current.epoch) + "/";
  if (!Uuid(scope) || scope != current.scope || key.size() != prefix.size() + 73 ||
      key.compare(0, prefix.size(), prefix) != 0 ||
      !Uuid(key.substr(prefix.size(), 36)) || key[prefix.size() + 36] != '/' ||
      !Uuid(key.substr(prefix.size() + 37))) return AlertReservation::kRejected;
  if (scanned && current.cursor.empty()) return AlertReservation::kRejected;
  gsize count = 0;
  gsize foreground = 0;
  g_auto(GStrv) groups = g_key_file_get_groups(data_, &count);
  for (gsize index = 0; index < count; ++index) {
    const char* group = groups[index];
    if (!g_str_has_prefix(group, kDelivery)) continue;
    const bool anchored = g_key_file_has_key(data_, group, "scan-floor", nullptr);
    if (!anchored) ++foreground;
    if (Text(data_, group, "key") == key) {
      if (scanned && (!anchored ||
          g_key_file_get_int64(data_, group, "scan-floor", nullptr) < current.since)) {
        g_key_file_set_int64(data_, group, "scan-floor", current.since);
        if (!Save()) return AlertReservation::kRejected;
      }
      return AlertReservation::kHandled;
    }
  }
  if (scanned && Number(data_, "overflow-floor", -1) == current.since)
    return AlertReservation::kHandled;
  if (count > kMaxReferences && scanned) {
    // This window cannot advance if every saturated reservation aborts the
    // page. Resume the scan without emitting additional alerts for that
    // window; the persisted watermark will then make its old keys eligible
    // for withdrawal. A failure to persist the overflow keeps the page open.
    if (Number(data_, "overflow-floor", -1) != current.since) {
      g_warning("WebexLite background notification quota reached; suppressing additional alerts in this scan window");
      g_key_file_set_int64(data_, kAuthority, "overflow-floor", current.since);
      if (!Save()) return AlertReservation::kRejected;
    }
    return AlertReservation::kHandled;
  }
  if (!scanned && (foreground >= kMaxForegroundReferences ||
                   count > kMaxReferences)) {
    if (Number(data_, "foreground-full", -1) != current.since) {
      g_warning("WebexLite foreground notification quota reached; waiting for the worker to reconcile observed delivery keys");
      g_key_file_set_int64(data_, kAuthority, "foreground-full", current.since);
      Save();
    }
    return AlertReservation::kRejected;
  }
  if (count > kMaxReferences || (tap &&
      (!g_variant_is_of_type(tap, G_VARIANT_TYPE("a{ss}")) ||
       g_variant_n_children(tap) != 5 || g_variant_get_size(tap) > 2048 ||
       !Matches(tap, "accountUid", current.uid) ||
       !Matches(tap, "notificationEpoch", std::to_string(current.epoch)) ||
       !Matches(tap, "version", "1")))) return AlertReservation::kRejected;
  g_autofree gchar* id = g_uuid_string_random();
  const std::string group = kDelivery + std::string(id);
  g_key_file_set_string(data_, group.c_str(), "key", key.c_str());
  g_key_file_set_string(data_, group.c_str(), "scope", scope.c_str());
  if (scanned) g_key_file_set_int64(data_, group.c_str(), "scan-floor", current.since);
  if (!scanned && created_at > 0) {
    g_key_file_set_int64(data_, group.c_str(), "event-created-at", created_at);
  }
  if (tap) {
    g_autofree gchar* serialized = g_variant_print(tap, TRUE);
    g_key_file_set_string(data_, group.c_str(), "tap", serialized);
  }
  if (!Save()) return AlertReservation::kRejected;
  *reference = id;
  return AlertReservation::kReserved;
}

bool AlertState::Retirable(const char* group, const AlertAuthority& current) const {
  g_autoptr(GError) scan_error = nullptr;
  const auto floor = g_key_file_get_int64(data_, group, "scan-floor", &scan_error);
  if (!scan_error && floor < current.since) return true;
  if (!current.cursor.empty()) return false;
  const auto watermark = Number(data_, "completed-watermark");
  const auto event_time = g_key_file_get_int64(data_, group, "event-created-at", nullptr);
  return event_time > 0 && event_time < watermark;
}

std::vector<std::string> AlertState::PrunableReferences() const {
  std::vector<std::string> references;
  const auto current = Read();
  if (current.scope.empty()) return references;
  gsize count = 0;
  g_auto(GStrv) groups = g_key_file_get_groups(data_, &count);
  for (gsize i = 0; i + kKeepRecent < count && references.size() < 16; ++i) {
    if (!g_str_has_prefix(groups[i], kDelivery)) continue;
    const std::string id(groups[i] + sizeof(kDelivery) - 1);
    if (Uuid(id) && Retirable(groups[i], current)) references.push_back(id);
  }
  return references;
}

bool AlertState::AcknowledgePrune(const std::string& reference) {
  const auto current = Read();
  if (!Uuid(reference) || current.scope.empty()) return false;
  const auto group = kDelivery + reference;
  if (!Retirable(group.c_str(), current)) return false;
  g_key_file_remove_group(data_, group.c_str(), nullptr);
  return Save();
}

GVariant* AlertState::Resolve(const std::string& reference) const {
  const auto current = Read();
  if (!Uuid(reference) || !Uuid(current.scope)) return nullptr;
  const std::string group = kDelivery + reference;
  const auto raw = Text(data_, group.c_str(), "tap");
  if (raw.empty()) return nullptr;
  GVariant* tap = g_variant_parse(G_VARIANT_TYPE("a{ss}"), raw.c_str(),
                                  nullptr, nullptr, nullptr);
  if (tap && (!Matches(tap, "accountUid", current.uid) ||
              !Matches(tap, "notificationEpoch", std::to_string(current.epoch)))) {
    g_clear_pointer(&tap, g_variant_unref);
  }
  return tap;
}

}  // namespace webexlite
