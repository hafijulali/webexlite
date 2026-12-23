#include "message_alert_foreground.h"

#include <memory>
#include <utility>

#include "message_alert_lease.h"
#include "message_alert_portal.h"
#include "message_alert_state.h"

namespace webexlite {
namespace {
constexpr char kForegroundChannel[] = "webexlite/desktop_message_alerts";

FlValue* Get(FlValue* args, const char* field) {
  return args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP
             ? fl_value_lookup_string(args, field) : nullptr;
}

const char* Text(FlValue* args, const char* field) {
  FlValue* item = Get(args, field);
  return item && fl_value_get_type(item) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(item) : "";
}

gint64 Int(FlValue* args, const char* field) {
  FlValue* item = Get(args, field);
  return item && fl_value_get_type(item) == FL_VALUE_TYPE_INT
             ? fl_value_get_int(item) : -1;
}

GVariant* Lease(FlValue* args) {
  auto* enabled = Get(args, "enabled");
  auto* rooms = Get(args, "rooms");
  if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP ||
      fl_value_get_length(args) != 8 || !rooms || !enabled ||
      fl_value_get_type(enabled) != FL_VALUE_TYPE_BOOL ||
      fl_value_get_type(rooms) != FL_VALUE_TYPE_MAP ||
      fl_value_get_length(rooms) > 512) return nullptr;
  GVariantBuilder policies;
  g_variant_builder_init(&policies, G_VARIANT_TYPE("a{sb}"));
  gboolean opted = fl_value_get_bool(enabled);
  for (size_t i = 0; i < fl_value_get_length(rooms); ++i) {
    auto* key = fl_value_get_map_key(rooms, i);
    auto* value = fl_value_get_map_value(rooms, i);
    if (fl_value_get_type(key) != FL_VALUE_TYPE_STRING ||
        fl_value_get_type(value) != FL_VALUE_TYPE_BOOL ||
        g_utf8_strlen(fl_value_get_string(key), -1) > 512) {
      g_variant_builder_clear(&policies);
      return nullptr;
    }
    const auto allow = fl_value_get_bool(value);
    opted |= allow;
    g_variant_builder_add(&policies, "{sb}", fl_value_get_string(key), allow);
  }
  if (!opted) {
    g_variant_builder_clear(&policies);
    return nullptr;
  }
  GVariantBuilder record;
  g_variant_builder_init(&record, G_VARIANT_TYPE_VARDICT);
  for (const char* name : {"scope", "uid", "person", "access"}) {
    g_variant_builder_add(&record, "{sv}", name, g_variant_new_string(Text(args, name)));
  }
  for (const char* name : {"epoch", "expiry"}) {
    g_variant_builder_add(&record, "{sv}", name, g_variant_new_int64(Int(args, name)));
  }
  g_variant_builder_add(&record, "{sv}", "enabled",
                        g_variant_new_boolean(fl_value_get_bool(enabled)));
  g_variant_builder_add(&record, "{sv}", "rooms", g_variant_builder_end(&policies));
  return g_variant_ref_sink(g_variant_builder_end(&record));
}

GVariant* Tap(FlValue* value) {
  if (!value || fl_value_get_type(value) != FL_VALUE_TYPE_MAP ||
      fl_value_get_length(value) != 5) return nullptr;
  GVariantBuilder payload;
  g_variant_builder_init(&payload, G_VARIANT_TYPE("a{ss}"));
  for (const char* key : {"version", "accountUid", "notificationEpoch", "roomId", "eventId"}) {
    const char* text = Text(value, key);
    if (!*text) {
      g_variant_builder_clear(&payload);
      return nullptr;
    }
    g_variant_builder_add(&payload, "{ss}", key, text);
  }
  return g_variant_ref_sink(g_variant_builder_end(&payload));
}

bool TimerCall(const char* method, const char* unit) {
  g_autoptr(GDBusConnection) bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  if (!bus) return false;
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) result = g_dbus_connection_call_sync(
      bus, "org.freedesktop.systemd1", "/org/freedesktop/systemd1",
      "org.freedesktop.systemd1.Manager", method,
      g_variant_new("(ss)", unit, "replace"), G_VARIANT_TYPE("(o)"),
      G_DBUS_CALL_FLAGS_NONE, 1000, nullptr, &error);
  g_autofree gchar* remote = error ? g_dbus_error_get_remote_error(error) : nullptr;
  return result || (g_str_equal(method, "StopUnit") &&
                    g_strcmp0(remote, "org.freedesktop.systemd1.NoSuchUnit") == 0);
}

bool ActivatedLease(const AlertAuthority& authority, GVariant* lease) {
  if (!lease || authority.scope.empty()) return false;
  const char* scope;
  const char* uid;
  gint64 epoch;
  gint64 expiry;
  g_variant_lookup(lease, "scope", "&s", &scope);
  g_variant_lookup(lease, "uid", "&s", &uid);
  g_variant_lookup(lease, "epoch", "x", &epoch);
  g_variant_lookup(lease, "expiry", "x", &expiry);
  return scope == authority.scope && uid == authority.uid && epoch == authority.epoch &&
         expiry > g_get_real_time() / 1000;
}

struct ForegroundContext {
  explicit ForegroundContext(const std::string& root)
      : root(root), native(root + "/alerts", nullptr,
               [root] { return LinuxAlertManagedRoot(true) == root &&
                               LinuxAlertGraphicalSession(); }, true) {
    g_weak_ref_init(&channel, nullptr);
  }
  ~ForegroundContext() { g_weak_ref_clear(&channel); }
  bool EnrollmentLive() const {
    return LinuxAlertManagedRoot(true) == root &&
           !AlertDeliverySuspended(root + "/alerts");
  }
  const std::string root;
  LinuxAlertForeground native;
  GWeakRef channel;
  std::string pending;  // Accessed only on the GTK main context.
  gint64 pending_until = 0;
  gint64 pending_expires_at = 0;
  bool listening = false;
};

using Context = std::shared_ptr<ForegroundContext>;
constexpr char kContext[] = "webexlite-linux-alert-context";

struct Job {
  Context context;
  FlMethodCall* call;
  std::string reference;
  FlValue* result = nullptr;
  int retry = 0;
  gint64 tap_until = 0;
  gint64 tap_expires_at = 0;
  std::shared_ptr<GApplication> activation;
};

// The serial job queue keeps pause/activate/publish ordering without waiting
// for keyring or portal traffic on the GTK main thread.
void Dispatch(Job* job) {
  static GThreadPool* pool = g_thread_pool_new(
      [](gpointer item, gpointer) {
        auto* queued = static_cast<Job*>(item);
        const char* name = queued->call ? fl_method_call_get_name(queued->call) : "";
        if (queued->retry) {
          queued->result = fl_value_new_bool(queued->context->native.RetryCleanup());
        } else if (!queued->call || g_str_equal(name, "initialTap")) {
          queued->result = queued->tap_until > g_get_monotonic_time()
                               ? queued->context->native.Resolve(queued->reference)
                               : fl_value_new_null();
        } else {
          queued->result = queued->context->native.Call(
              name, fl_method_call_get_args(queued->call));
        }
        g_idle_add_full(G_PRIORITY_DEFAULT, [](gpointer data) -> gboolean {
          std::unique_ptr<Job> done(static_cast<Job*>(data));
          const bool failed_cleanup =
              (done->retry ||
               (done->call && g_str_equal(fl_method_call_get_name(done->call), "disable"))) &&
              done->result && fl_value_get_type(done->result) == FL_VALUE_TYPE_BOOL &&
              !fl_value_get_bool(done->result);
          if (failed_cleanup && done->retry < 4) {
            auto* retry = new Job{done->context, nullptr, "", nullptr,
                                 done->retry + 1, 0, 0, {}};
            g_timeout_add_seconds(3, [](gpointer data) -> gboolean {
              Dispatch(static_cast<Job*>(data));
              return G_SOURCE_REMOVE;
            }, retry);
          }
          const bool live_tap = done->tap_until > g_get_monotonic_time() &&
              (!done->tap_expires_at || done->tap_expires_at > g_get_real_time() / 1000) &&
              done->result && fl_value_get_type(done->result) == FL_VALUE_TYPE_MAP &&
              done->context->EnrollmentLive();
          if (done->activation && live_tap) {
            g_autoptr(FlMethodChannel) channel = FL_METHOD_CHANNEL(
                g_weak_ref_get(&done->context->channel));
            if (!channel ||
                !gtk_application_get_windows(GTK_APPLICATION(done->activation.get()))) {
              done->context->listening = false;
            }
            if (!done->context->listening) {
              if (!done->tap_expires_at) {
                const auto remaining_ms =
                    (done->tap_until - g_get_monotonic_time()) / 1000;
                done->tap_expires_at = g_get_real_time() / 1000 + remaining_ms;
              }
              done->context->pending = done->reference;
              done->context->pending_until = done->tap_until;
              done->context->pending_expires_at = done->tap_expires_at;
            }
            g_application_activate(done->activation.get());
          }
          if (live_tap && done->tap_expires_at > 0) {
            auto* envelope = fl_value_new_map();
            fl_value_set_string_take(envelope, "tap", done->result);
            fl_value_set_string_take(
                envelope, "expiresAt", fl_value_new_int(done->tap_expires_at));
            done->result = envelope;
          }
          if (done->call) {
            if (g_str_equal(fl_method_call_get_name(done->call), "initialTap") && !live_tap) {
              if (done->result) fl_value_unref(done->result);
              done->result = fl_value_new_null();
            }
            fl_method_call_respond_success(done->call, done->result, nullptr);
            g_object_unref(done->call);
          } else if (live_tap && done->context->listening) {
            g_autoptr(FlMethodChannel) channel = FL_METHOD_CHANNEL(
                g_weak_ref_get(&done->context->channel));
            if (channel) fl_method_channel_invoke_method(
                channel, "tap", done->result, nullptr, nullptr, nullptr);
          }
          if (done->result) fl_value_unref(done->result);
          return G_SOURCE_REMOVE;
        }, queued, nullptr);
      }, nullptr, 1, FALSE, nullptr);
  if (!pool || !g_thread_pool_push(pool, job, nullptr)) {
    if (job->call) {
      fl_method_call_respond_success(job->call, nullptr, nullptr);
      g_object_unref(job->call);
    }
    delete job;
  }
}
}  // namespace

LinuxAlertForeground::LinuxAlertForeground(std::string directory,
                                           GDBusProxy* portal,
                                           std::function<bool()> eligible,
                                           bool manage_timer)
    : directory_(std::move(directory)),
      portal_(portal ? G_DBUS_PROXY(g_object_ref(portal)) : nullptr),
      eligible_(std::move(eligible)), manage_timer_(manage_timer) {}

LinuxAlertForeground::~LinuxAlertForeground() { g_clear_object(&portal_); }

bool LinuxAlertForeground::Permission() {
  if (!eligible_()) return false;
  if (portal_) {
    g_autofree gchar* owner = g_dbus_proxy_get_name_owner(portal_);
    if (!owner) g_clear_object(&portal_);
  }
  if (!portal_) portal_ = ConnectAlertPortal();
  return portal_ && AlertPortalPermission(g_dbus_proxy_get_connection(portal_));
}

bool LinuxAlertForeground::Cleanup() {
  if (!SuspendAlertDelivery(directory_)) return false;
  AlertState state(directory_);
  if (!state.Fence(true)) return false;
  bool stopped = true;
  if (manage_timer_) {
    const bool timer = TimerCall("StopUnit", "webexlite-message-alert.timer");
    const bool service = TimerCall("StopUnit", "webexlite-message-alert.service");
    stopped = timer && service;
  }
  bool ok = DeleteAlertLease(nullptr);
  const auto refs = state.References();
  if (!refs.empty() && !portal_) portal_ = ConnectAlertPortal();
  if (!refs.empty() && !portal_) return false;
  size_t processed = 0;
  for (const auto& id : refs) {
    if (++processed > 4 ||
        RemoveMessageAlert(portal_, id.c_str(), nullptr) != AlertSubmission::kAcknowledged ||
        !state.AcknowledgeWithdrawal(id)) return false;
  }
  return ok && stopped && state.FinishRevocation();
}

bool LinuxAlertForeground::RetryCleanup() {
  {
    AlertState state(directory_);
    if (!state.ready()) return false;
    if (!state.RevocationPending()) return true;
  }
  return Cleanup();
}

FlValue* LinuxAlertForeground::Call(const char* method, FlValue* args) {
  if (g_str_equal(method, "pause")) {
    if (!SuspendAlertDelivery(directory_)) return fl_value_new_bool(false);
    if (!RetryCleanup()) return fl_value_new_bool(false);
    AlertState state(directory_);
    return fl_value_new_bool(state.Fence());
  }
  if (g_str_equal(method, "disable")) return fl_value_new_bool(Cleanup());
  const bool allowed = Permission();
  if (g_str_equal(method, "capability") || g_str_equal(method, "permission"))
    return fl_value_new_bool(allowed);
  if (!allowed) return fl_value_new_null();
  if (g_str_equal(method, "activate")) {
    const char* uid = Text(args, "uid");
    const gint64 epoch = Int(args, "epoch");
    bool switched;
    {
      AlertState state(directory_);
      const auto current = state.Read();
      switched = !current.uid.empty() && (current.uid != uid || current.epoch != epoch);
    }
    if (switched && !Cleanup()) return fl_value_new_null();
    AlertState state(directory_);
    // Cleanup releases the lock. Re-read in the new transaction so a
    // concurrent activation cannot be silently overwritten.
    const auto current = state.Read();
    if (!current.scope.empty()) return fl_value_new_null();
    const auto scope = state.Activate(uid, epoch, g_get_real_time() / 1000);
    return scope.empty() ? fl_value_new_null() : fl_value_new_string(scope.c_str());
  }
  AlertState state(directory_);
  if (g_str_equal(method, "publish")) {
    g_autoptr(GVariant) record = Lease(args);
    const bool ok = record && PublishAlertLease(state, record, nullptr) &&
                    ResumeAlertDelivery(directory_);
    if (ok && manage_timer_ &&
        !TimerCall("StartUnit", "webexlite-message-alert.timer")) {
      g_warning("WebexLite could not start the background timer; foreground alerts remain active");
    }
    return fl_value_new_bool(ok);
  }
  const bool post = g_str_equal(method, "post");
  if (!post && !g_str_equal(method, "rememberVisible")) return fl_value_new_null();
  const auto current = state.Read();
  g_autoptr(GVariant) lease = ReadAlertLease(nullptr);
  if (AlertDeliverySuspended(directory_) || !ActivatedLease(current, lease))
    return fl_value_new_null();
  g_autoptr(GVariant) tap = post ? Tap(Get(args, "tap")) : nullptr;
  if (post && !tap) return fl_value_new_string("rejected");
  const auto retired = state.PrunableReferences();
  if (!retired.empty() &&
      RemoveMessageAlert(portal_, retired.front().c_str(), nullptr) ==
          AlertSubmission::kAcknowledged) {
    state.AcknowledgePrune(retired.front());
  }
  std::string id;
  const auto reservation = state.Reserve(current.scope, Text(args, "key"), tap, &id,
                                         false, Int(args, "createdAt"));
  if (!post) return fl_value_new_null();
  if (reservation == AlertReservation::kHandled) return fl_value_new_string("handled");
  if (reservation != AlertReservation::kReserved || !Permission() ||
      AlertDeliverySuspended(directory_))
    return fl_value_new_string("rejected");
  return fl_value_new_string(
      SubmitMessageAlert(portal_, id.c_str(), Text(args, "body"), nullptr,
                         Text(args, "title")) == AlertSubmission::kAcknowledged
          ? "posted" : "rejected");
}

FlValue* LinuxAlertForeground::Resolve(const std::string& opaque_reference) {
  if (opaque_reference.empty() || !Permission() || AlertDeliverySuspended(directory_))
    return fl_value_new_null();
  // Only tap jobs run this bounded wait, off the GTK thread. Worker
  // transactions can overlap a portal activation even after startup cleanup.
  AlertState state(directory_, g_get_monotonic_time() + 3 * G_USEC_PER_SEC);
  if (AlertDeliverySuspended(directory_) || !eligible_()) return fl_value_new_null();
  g_autoptr(GVariant) tap = state.Resolve(opaque_reference);
  if (!tap) return fl_value_new_null();
  auto* value = fl_value_new_map();
  GVariantIter it;
  const char* key;
  const char* text;
  g_variant_iter_init(&it, tap);
  while (g_variant_iter_next(&it, "{&s&s}", &key, &text))
    fl_value_set_string_take(value, key, fl_value_new_string(text));
  return value;
}

void InstallLinuxAlertActivation(GApplication* app) {
  const auto root = LinuxAlertManagedRoot(true);
  if (root.empty()) return;
  auto* context = new Context(std::make_shared<ForegroundContext>(root));
  g_object_set_data_full(G_OBJECT(app), kContext, context,
                        [](gpointer data) { delete static_cast<Context*>(data); });
  RegisterLinuxAlertAction(app, [app, context](const char* ref) {
    // Startup cleanup and tap validation use the same serial queue. The action
    // must not try the nonblocking ledger lock on GTK while cleanup holds it.
    auto activation = std::shared_ptr<GApplication>(
        G_APPLICATION(g_object_ref(app)), g_object_unref);
    auto& ctx = **context;
    g_autoptr(FlMethodChannel) channel = FL_METHOD_CHANNEL(g_weak_ref_get(&ctx.channel));
    const bool cold = !ctx.listening || !channel ||
                      !gtk_application_get_windows(GTK_APPLICATION(app));
    Dispatch(new Job{*context, nullptr, ref, nullptr, 0,
                     g_get_monotonic_time() + (cold ? 60 : 12) * G_USEC_PER_SEC,
                     cold ? g_get_real_time() / 1000 + 60000 : 0, std::move(activation)});
  });
  Dispatch(new Job{*context, nullptr, "", nullptr, 1, 0, 0, {}});
}

void RegisterLinuxAlertAction(GApplication* app,
                              std::function<void(const char*)> route) {
  using Route = std::function<void(const char*)>;
  g_autoptr(GSimpleAction) action =
      g_simple_action_new("open-message-alert", G_VARIANT_TYPE_STRING);
  g_signal_connect_data(action, "activate", G_CALLBACK(+[](
      GSimpleAction*, GVariant* arg, gpointer data) {
    const char* ref = g_variant_get_string(arg, nullptr);
    if (g_uuid_string_is_valid(ref)) (*static_cast<Route*>(data))(ref);
  }), new Route(std::move(route)),
      [](gpointer data, GClosure*) { delete static_cast<Route*>(data); }, G_CONNECT_DEFAULT);
  g_action_map_add_action(G_ACTION_MAP(app), G_ACTION(action));
}

void AttachLinuxAlertForeground(GApplication* app, FlView* view) {
  auto* context = static_cast<Context*>(g_object_get_data(G_OBJECT(app), kContext));
  if (!context) return;
  auto& ctx = *context;
  ctx->listening = false;
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), kForegroundChannel,
      FL_METHOD_CODEC(codec));
  g_weak_ref_set(&ctx->channel, channel);
  fl_method_channel_set_method_call_handler(
      channel, [](FlMethodChannel*, FlMethodCall* call, gpointer user) {
        auto& ctx = *static_cast<Context*>(user);
        std::string pending;
        gint64 tap_until = 0;
        gint64 tap_expires_at = 0;
        if (g_str_equal(fl_method_call_get_name(call), "initialTap")) {
          ctx->listening = true;
          pending = std::exchange(ctx->pending, "");
          tap_until = std::exchange(ctx->pending_until, 0);
          tap_expires_at = std::exchange(ctx->pending_expires_at, 0);
        }
        Dispatch(new Job{ctx, FL_METHOD_CALL(g_object_ref(call)), std::move(pending),
                         nullptr, 0, tap_until, tap_expires_at, {}});
      }, new Context(ctx), [](gpointer data) { delete static_cast<Context*>(data); });
}

}  // namespace webexlite
