#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>
#include <systemd/sd-login.h>

#include <algorithm>
#include <csignal>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <iterator>
#include <string>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#include "message_alert_activity.h"
#include "message_alert_lease.h"
#include "message_alert_portal.h"
#include "message_alert_state.h"
#include "message_alert_foreground.h"

namespace webexlite {
namespace {
constexpr char kChannel[] = "webexlite/desktop_message_alert_worker";
constexpr gint64 kRunMicros = 90 * G_USEC_PER_SEC;

bool PrivatePath(const std::string& path, bool directory) {
  struct stat info{};
  return lstat(path.c_str(), &info) == 0 && info.st_uid == geteuid() &&
         !(info.st_mode & 0077) &&
         (directory ? S_ISDIR(info.st_mode) : S_ISREG(info.st_mode));
}

std::string File(const std::string& path, bool private_file = true) {
  // Enrollment and the selector are short private metadata records.
  struct stat info{};
  if (lstat(path.c_str(), &info) != 0 || !S_ISREG(info.st_mode) ||
      info.st_uid != geteuid() || info.st_size > 128 ||
      (private_file && (info.st_mode & 0077))) return "";
  g_autofree gchar* value = nullptr;
  gsize length = 0;
  return g_file_get_contents(path.c_str(), &value, &length, nullptr) &&
                 length == static_cast<gsize>(info.st_size)
             ? std::string(value, length)
             : "";
}

bool GraphicalSession() {
  // Timer processes belong to the user manager rather than the login scope.
  char* raw = nullptr;
  if (sd_uid_get_display(geteuid(), &raw) < 0) return false;
  g_autofree char* session = raw;
  char* raw_type = nullptr;
  if (sd_session_get_type(session, &raw_type) < 0) return false;
  g_autofree char* type = raw_type;
  return sd_session_is_active(session) > 0 &&
         sd_session_is_remote(session) == 0 &&
         ((g_str_equal(type, "wayland") && g_getenv("WAYLAND_DISPLAY")) ||
          (g_str_equal(type, "x11") && g_getenv("DISPLAY")));
}

std::string ManagedRoot(bool enrolled) {
  const std::string root = std::string(g_get_user_data_dir()) + "/webexlite-managed";
  if (!PrivatePath(root, true) ||
      File(root + "/.owner", false) != "webexlite-managed-foreground-v1\n" ||
      !PrivatePath(root + "/alerts", true) ||
      (enrolled && File(root + "/alerts/enrollment") !=
                       "linux-message-alerts-v1\n")) return "";
  const std::string selected = File(root + "/current", false);
  if (selected.size() != 33 || selected.back() != '\n' ||
      selected.substr(0, 32).find_first_not_of("0123456789abcdef") !=
          std::string::npos) return "";
  g_autofree gchar* actual = g_file_read_link("/proc/self/exe", nullptr);
  g_autofree char* expected = realpath(
      (root + "/bundles/" + selected.substr(0, 32) + "/webexlite").c_str(),
      nullptr);
  return actual && expected && g_str_equal(actual, expected) ? root : "";
}

FlValue* Field(FlValue* args, const char* key) {
  return args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP
             ? fl_value_lookup_string(args, key) : nullptr;
}

const char* String(FlValue* args, const char* key) {
  FlValue* value = Field(args, key);
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value) : "";
}

gint64 Integer(FlValue* args, const char* key) {
  FlValue* value = Field(args, key);
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_INT
             ? fl_value_get_int(value) : -1;
}

struct Worker {
  std::string directory;
  gint64 deadline;
  std::string scope;
  GMainLoop* loop = nullptr;
  GDBusProxy* portal = nullptr;
  FlMethodChannel* channel = nullptr;
  GCancellable* cancel = nullptr;
  bool finishing = false;
  bool invalid = false;
  gint64 expiry = 0;
  std::string activity_result;

  GVariant* Authority(const AlertAuthority& current) const {
    if (invalid || g_get_monotonic_time() >= deadline || !GraphicalSession() ||
        AlertDeliverySuspended(directory) ||
        !AlertPortalPermission(g_dbus_proxy_get_connection(portal)) ||
        current.scope.empty() || (!scope.empty() && current.scope != scope) ||
        File(directory + "/enrollment") != "linux-message-alerts-v1\n") return nullptr;
    GVariant* lease = ReadAlertLease(cancel);
    if (!lease) return nullptr;
    const char* stored_scope;
    const char* uid;
    gint64 epoch;
    gint64 expiry;
    gboolean enabled;
    g_variant_lookup(lease, "scope", "&s", &stored_scope);
    g_variant_lookup(lease, "uid", "&s", &uid);
    g_variant_lookup(lease, "epoch", "x", &epoch);
    g_variant_lookup(lease, "expiry", "x", &expiry);
    g_variant_lookup(lease, "enabled", "b", &enabled);
    g_autoptr(GVariant) rooms =
        g_variant_lookup_value(lease, "rooms", G_VARIANT_TYPE("a{sb}"));
    GVariantIter it;
    const char* room;
    gboolean override;
    g_variant_iter_init(&it, rooms);
    while (g_variant_iter_next(&it, "{&sb}", &room, &override)) enabled |= override;
    if (stored_scope != current.scope || uid != current.uid ||
        epoch != current.epoch || expiry <= g_get_real_time() / 1000 || !enabled) {
      g_variant_unref(lease);
      return nullptr;
    }
    return lease;
  }
};

bool ScanActivity(const std::string& code) {
  static const char* const codes[] = {
      "complete:scan_complete", "complete:continuation",
      "skip:authority_unavailable", "skip:server_defer", "skip:poll_interval",
      "skip:lease_unavailable", "skip:invalid_identity", "skip:authorization_rejected",
      "retry:rate_limited", "retry:transport", "timeout:scan_timeout",
      "timeout:request_timeout", "failure:scan_failed",
  };
  return std::find(std::begin(codes), std::end(codes), code) != std::end(codes);
}

FlValue* WireLease(GVariant* lease) {
  auto* value = fl_value_new_map();
  for (const char* field : {"scope", "uid", "person", "access"}) {
    const char* text;
    g_variant_lookup(lease, field, "&s", &text);
    fl_value_set_string_take(value, field, fl_value_new_string(text));
  }
  for (const char* field : {"epoch", "expiry"}) {
    gint64 number;
    g_variant_lookup(lease, field, "x", &number);
    fl_value_set_string_take(value, field, fl_value_new_int(number));
  }
  gboolean enabled;
  g_variant_lookup(lease, "enabled", "b", &enabled);
  fl_value_set_string_take(value, "enabled", fl_value_new_bool(enabled));
  g_autoptr(GVariant) rooms =
      g_variant_lookup_value(lease, "rooms", G_VARIANT_TYPE("a{sb}"));
  auto* wire_rooms = fl_value_new_map();
  GVariantIter it;
  const char* room;
  gboolean allowed;
  g_variant_iter_init(&it, rooms);
  while (g_variant_iter_next(&it, "{&sb}", &room, &allowed)) {
    fl_value_set_string_take(wire_rooms, room, fl_value_new_bool(allowed));
  }
  fl_value_set_string_take(value, "rooms", wire_rooms);
  return value;
}

FlValue* Post(Worker& worker, AlertState& state, FlValue* args) {
  auto* tap = Field(args, "tap");
  if (!tap || fl_value_get_type(tap) != FL_VALUE_TYPE_MAP ||
      fl_value_get_length(tap) != 5) return fl_value_new_string("rejected");
  GVariantBuilder fields;
  g_variant_builder_init(&fields, G_VARIANT_TYPE("a{ss}"));
  for (const char* key : {"version", "accountUid", "notificationEpoch", "roomId",
                          "eventId"}) {
    auto* value = Field(tap, key);
    if (!value || fl_value_get_type(value) != FL_VALUE_TYPE_STRING) {
      g_variant_builder_clear(&fields);
      return fl_value_new_string("rejected");
    }
    g_variant_builder_add(&fields, "{ss}", key, fl_value_get_string(value));
  }
  g_autoptr(GVariant) payload = g_variant_ref_sink(g_variant_builder_end(&fields));
  const auto retired = state.PrunableReferences();
  if (!retired.empty() &&
      RemoveMessageAlert(worker.portal, retired.front().c_str(), worker.cancel) ==
          AlertSubmission::kAcknowledged) {
    state.AcknowledgePrune(retired.front());
  }
  std::string reference;
  const auto reservation = state.Reserve(worker.scope, String(args, "key"),
                                         payload, &reference, true);
  if (reservation == AlertReservation::kHandled) return fl_value_new_string("handled");
  if (reservation != AlertReservation::kReserved) return fl_value_new_string("rejected");
  g_autoptr(GVariant) lease = worker.Authority(state.Read());
  if (!lease) return fl_value_new_string("rejected");
  const auto result = SubmitMessageAlert(worker.portal, reference.c_str(),
                                         String(args, "body"), worker.cancel,
                                         String(args, "title"));
  if (result == AlertSubmission::kAcknowledged) {
    g_autoptr(GVariant) current = worker.Authority(state.Read());
    if (!current) {
      RemoveMessageAlert(worker.portal, reference.c_str(), nullptr);
      return fl_value_new_string("rejected");
    }
  }
  return fl_value_new_string(result == AlertSubmission::kAcknowledged
                                 ? "posted" : "rejected");
}

FlValue* Reply(Worker& worker, const char* method, FlValue* args) {
  if (g_str_equal(method, "remaining")) {
    return fl_value_new_int(std::max<gint64>(
        0, (worker.deadline - g_get_monotonic_time()) / 1000));
  }
  AlertState state(worker.directory);
  const auto current = state.Read();
  g_autoptr(GVariant) lease = worker.Authority(current);
  if (g_str_equal(method, "valid")) {
    return fl_value_new_bool(lease && !worker.scope.empty());
  }
  if (!lease) return fl_value_new_null();
  if (g_str_equal(method, "start") && worker.scope.empty() &&
      current.defer_until <= g_get_real_time() / 1000) {
    worker.scope = current.scope;
    g_variant_lookup(lease, "expiry", "x", &worker.expiry);
    auto* data = fl_value_new_map();
    fl_value_set_string_take(data, "scope", fl_value_new_string(current.scope.c_str()));
    fl_value_set_string_take(data, "since", fl_value_new_int(current.since));
    fl_value_set_string_take(data, "cursor", current.cursor.empty() ? fl_value_new_null()
                              : fl_value_new_string(current.cursor.c_str()));
    fl_value_set_string_take(data, "deferUntil", fl_value_new_int(current.defer_until));
    fl_value_set_string_take(data, "lastCompleted", fl_value_new_int(current.last_completed));
    return data;
  }
  if (worker.scope.empty()) return fl_value_new_null();
  if (g_str_equal(method, "readLease") && String(args, "scope") == worker.scope) {
    return WireLease(lease);
  }
  if (g_str_equal(method, "checkpoint")) {
    const bool saved = state.Checkpoint(worker.scope, Integer(args, "since"),
                                        String(args, "cursor"));
    if (saved && state.Read().since > current.since) {
      const auto retired = state.PrunableReferences();
      if (!retired.empty() && RemoveMessageAlert(worker.portal, retired.front().c_str(),
                                                 worker.cancel) ==
                                 AlertSubmission::kAcknowledged) {
        state.AcknowledgePrune(retired.front());
      }
    }
    return fl_value_new_bool(saved);
  }
  if (g_str_equal(method, "defer")) state.Defer(worker.scope, Integer(args, "until"));
  if (g_str_equal(method, "post")) return Post(worker, state, args);
  return fl_value_new_null();
}

void Method(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  auto& worker = *static_cast<Worker*>(data);
  const char* method = fl_method_call_get_name(call);
  if (g_str_equal(method, "activity")) {
    auto* args = fl_method_call_get_args(call);
    if (args && fl_value_get_type(args) == FL_VALUE_TYPE_STRING) {
      const std::string code = fl_value_get_string(args);
      if (ScanActivity(code)) worker.activity_result = code;
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (g_str_equal(method, "finish")) {
    if (worker.activity_result.empty()) {
      const std::string result = String(fl_method_call_get_args(call), "result");
      worker.activity_result = result == "completed" ? "complete:worker_result" :
          result == "retry" ? "retry:worker_result" : "skip:authority_unavailable";
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
    worker.finishing = true;
    return;
  }
  g_autoptr(FlValue) reply = Reply(worker, method, fl_method_call_get_args(call));
  fl_method_call_respond_success(call, reply, nullptr);
}

gboolean ServiceWorker(gpointer data) {
  auto& worker = *static_cast<Worker*>(data);
  if (worker.finishing || g_get_monotonic_time() >= worker.deadline) {
    g_cancellable_cancel(worker.cancel);
    g_main_loop_quit(worker.loop);
    return G_SOURCE_CONTINUE;
  }
  if (!worker.scope.empty() && !worker.invalid) {
    AlertState state(worker.directory);
    const auto current = state.Read();
    if (g_get_real_time() / 1000 >= worker.expiry ||
        AlertDeliverySuspended(worker.directory) ||
        (state.ready() && (current.scope != worker.scope || !GraphicalSession() ||
         File(worker.directory + "/enrollment") != "linux-message-alerts-v1\n"))) {
      worker.invalid = true;
      g_cancellable_cancel(worker.cancel);
      fl_method_channel_invoke_method(worker.channel, "invalidate", nullptr,
                                     nullptr, nullptr, nullptr);
    }
  }
  return G_SOURCE_CONTINUE;
}
}  // namespace

std::string LinuxAlertManagedRoot(bool enrolled) { return ManagedRoot(enrolled); }
bool LinuxAlertGraphicalSession() { return GraphicalSession(); }

// Built only in the explicit qualification target. Enrollment remains separate
// from foreground installation and requires a local user opt-in.
int RunLinuxMessageAlertWorker() {
  const gint64 started = g_get_monotonic_time();
  const gint64 deadline = started + kRunMicros;
  std::signal(SIGALRM, [](int) { _exit(124); });
  alarm(94);
  struct AlarmGuard { ~AlarmGuard() { alarm(0); } } guard;
  const std::string root = ManagedRoot(false);
  if (root.empty()) return 0;
  const std::string directory = root + "/alerts";
  RecordLinuxAlertActivity(directory, "start:invoked", started);
  const auto end = [&](const char* code, int status = 0) {
    RecordLinuxAlertActivity(directory, code, started);
    return status;
  };
  if (File(directory + "/enrollment") != "linux-message-alerts-v1\n" ||
      AlertDeliverySuspended(directory)) return end("skip:alerts_disabled");
  if (!GraphicalSession()) return end("skip:no_graphical_session");
  const int ownership = open((directory + "/worker").c_str(),
                              O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
  struct LockGuard {
    int descriptor;
    ~LockGuard() { if (descriptor >= 0) close(descriptor); }
  } lock{ownership};
  struct stat info{};
  if (ownership < 0 || fstat(ownership, &info) != 0 || !S_ISREG(info.st_mode) ||
      info.st_uid != geteuid() || (info.st_mode & 0077) ||
      flock(ownership, LOCK_EX | LOCK_NB) != 0) return end("skip:scan_busy");

  g_setenv("FLUTTER_LINUX_RENDERER", "software", TRUE);
  if (!gtk_init_check(nullptr, nullptr)) return end("failure:engine_failed");
  g_autoptr(GCancellable) cancel = g_cancellable_new();
  g_autoptr(GDBusProxy) portal = ConnectAlertPortal();
  if (!portal) return end("skip:portal_unavailable");
  g_autofree gchar* owner = g_dbus_proxy_get_name_owner(portal);
  if (!owner) return end("skip:portal_unavailable");
  g_autoptr(GMainLoop) loop = g_main_loop_new(nullptr, FALSE);
  Worker worker{directory, deadline, "", loop, portal, nullptr, cancel, false, false, 0, ""};
  {
    AlertState state(directory);
    const auto current = state.Read();
    g_autoptr(GVariant) lease = worker.Authority(current);
    if (!lease) return end(current.scope.empty() ? "skip:account_unavailable" :
                                                  "skip:lease_unavailable");
  }
  g_autoptr(FlDartProject) project = fl_dart_project_new();
  char argument[] = "--message-alert-worker";
  char* arguments[] = {argument, nullptr};
  fl_dart_project_set_dart_entrypoint_arguments(project, arguments);
  FlView* view = fl_view_new(project);
  GtkWidget* window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
  gtk_window_set_default_size(GTK_WINDOW(window), 320, 200);
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));
  gtk_widget_show(GTK_WIDGET(view));  // Realize the child under a hidden parent.
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), kChannel,
      FL_METHOD_CODEC(codec));
  worker.channel = channel;
  fl_method_channel_set_method_call_handler(channel, Method, &worker, nullptr);
  const guint timer = g_timeout_add(125, ServiceWorker, &worker);
  gtk_widget_realize(GTK_WIDGET(view));
  g_main_loop_run(loop);
  g_source_remove(timer);
  fl_method_channel_set_method_call_handler(channel, nullptr, nullptr, nullptr);
  g_clear_object(&channel);
  gtk_widget_destroy(window);
  return worker.finishing
      ? end(worker.activity_result.c_str())
      : end("timeout:worker_timeout", 124);
}

int RevokeLinuxMessageAlerts() {
  std::signal(SIGALRM, [](int) { _exit(124); });
  alarm(12);
  const std::string root = ManagedRoot(false);
  if (root.empty()) return 1;
  AlertState state(root + "/alerts");
  if (!state.Fence()) return 1;
  if (!DeleteAlertLease(nullptr)) return 1;
  const auto references = state.References();
  if (references.empty()) return 0;
  g_autoptr(GDBusProxy) portal = ConnectAlertPortal();
  if (!portal) return 1;
  bool removed = true;
  for (const auto& reference : references) {
    if (RemoveMessageAlert(portal, reference.c_str(), nullptr) ==
        AlertSubmission::kAcknowledged) {
      removed &= state.AcknowledgeWithdrawal(reference);
    } else {
      removed = false;
    }
  }
  return removed ? 0 : 1;
}

}  // namespace webexlite
