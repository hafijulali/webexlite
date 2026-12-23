#include "../runner/message_alert_foreground.h"
#include "../runner/message_alert_portal.h"
#include "../runner/message_alert_state.h"

#include <fstream>
#include <string>

namespace {
using webexlite::AlertState;
using webexlite::LinuxAlertForeground;
constexpr char kUid[] = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
constexpr char kKey[] =
    "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa/2/"
    "10000000-0000-0000-0000-000000000001/"
    "30000000-0000-0000-0000-000000000001";
constexpr char kXml[] = R"(
<node>
  <interface name="org.freedesktop.host.portal.Registry">
    <method name="Register">
      <arg type="s" direction="in"/><arg type="a{sv}" direction="in"/>
    </method>
  </interface>
  <interface name="org.freedesktop.portal.Notification">
    <method name="AddNotification">
      <arg type="s" direction="in"/><arg type="a{sv}" direction="in"/>
    </method>
    <method name="RemoveNotification"><arg type="s" direction="in"/></method>
  </interface>
  <interface name="org.freedesktop.impl.portal.PermissionStore">
    <method name="Lookup">
      <arg type="s" direction="in"/><arg type="s" direction="in"/>
      <arg type="a{sas}" direction="out"/><arg type="v" direction="out"/>
    </method>
  </interface>
  <interface name="org.freedesktop.systemd1.Manager">
    <method name="StartUnit">
      <arg type="s" direction="in"/><arg type="s" direction="in"/>
      <arg type="o" direction="out"/>
    </method>
    <method name="StopUnit">
      <arg type="s" direction="in"/><arg type="s" direction="in"/>
      <arg type="o" direction="out"/>
    </method>
  </interface>
</node>)";

void Method(GDBusConnection*, const gchar*, const gchar*, const gchar* iface,
            const gchar* method, GVariant* args, GDBusMethodInvocation* call,
            gpointer) {
  if (g_str_equal(iface, "org.freedesktop.systemd1.Manager")) {
    const gchar *unit, *mode;
    g_variant_get(args, "(&s&s)", &unit, &mode);
    g_assert_cmpstr(mode, ==, "replace");
    const bool starting = g_str_equal(method, "StartUnit");
    const bool timer = g_str_equal(unit, "webexlite-message-alert.timer");
    g_assert_true(timer || (!starting &&
                  g_str_equal(unit, "webexlite-message-alert.service")));
    static bool failed_once = false;
    if (!starting && timer && !failed_once) {
      failed_once = true;
      g_dbus_method_invocation_return_dbus_error(
          call, "org.freedesktop.systemd1.Failed", "synthetic stop failure");
    } else {
      g_dbus_method_invocation_return_value(
          call, g_variant_new("(o)", "/org/freedesktop/systemd1/job/1"));
    }
    return;
  }
  if (g_str_equal(method, "Lookup")) {
    const gchar *table, *object;
    g_variant_get(args, "(&s&s)", &table, &object);
    g_assert_cmpstr(table, ==, "notifications");
    g_assert_cmpstr(object, ==, "notification");
    std::ifstream setting(g_getenv("ALERT_FIXTURE_PERMISSION"));
    std::string grant;
    setting >> grant;
    GVariantBuilder entries;
    g_variant_builder_init(&entries, G_VARIANT_TYPE("a{sas}"));
    if (!grant.empty()) {
      const char* list[] = {grant.c_str(), nullptr};
      g_variant_builder_add(&entries, "{s@as}", webexlite::kLinuxAlertAppId,
                            g_variant_new_strv(list, -1));
    }
    g_dbus_method_invocation_return_value(
        call, g_variant_new("(@a{sas}v)", g_variant_builder_end(&entries),
                            g_variant_new_byte(0)));
    return;
  }
  g_autoptr(GVariant) first = g_variant_get_child_value(args, 0);
  const char* id = g_variant_get_string(first, nullptr);
  if (g_str_equal(iface, "org.freedesktop.host.portal.Registry")) {
    g_assert_cmpstr(id, ==, webexlite::kLinuxAlertAppId);
  } else {
    g_assert_true(g_uuid_string_is_valid(id));
    if (g_str_equal(method, "AddNotification")) {
      g_autoptr(GVariant) payload = g_variant_get_child_value(args, 1);
      const char *action, *target, *body;
      g_assert_true(g_variant_lookup(payload, "body", "&s", &body));
      g_assert_cmpstr(body, ==, "Synthetic foreground preview");
      g_assert_true(g_variant_lookup(payload, "default-action", "&s", &action));
      g_assert_true(g_variant_lookup(payload, "default-action-target", "&s", &target));
      g_assert_cmpstr(action, ==, webexlite::kAlertAction);
      g_assert_cmpstr(target, ==, id);
    }
  }
  g_dbus_method_invocation_return_value(call, nullptr);
}

int Backend() {
  g_autoptr(GDBusConnection) bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  g_assert_nonnull(bus);
  for (const char* service : {webexlite::kAlertPortalName,
                               "org.freedesktop.impl.portal.PermissionStore",
                               "org.freedesktop.systemd1"}) {
    g_autoptr(GVariant) ret = g_dbus_connection_call_sync(
        bus, "org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus", "RequestName", g_variant_new("(su)", service, 0),
        G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, 1000, nullptr, nullptr);
    g_assert_nonnull(ret);
  }
  g_autoptr(GDBusNodeInfo) info = g_dbus_node_info_new_for_xml(kXml, nullptr);
  const GDBusInterfaceVTable vtable{Method, nullptr, nullptr, {nullptr}};
  for (int i = 0; i < 4; ++i) {
    const char* path = i == 2 ? "/org/freedesktop/impl/portal/PermissionStore"
                       : i == 3 ? "/org/freedesktop/systemd1"
                                : webexlite::kAlertPortalPath;
    g_assert_cmpuint(g_dbus_connection_register_object(
        bus, path, info->interfaces[i], &vtable, nullptr, nullptr, nullptr), >, 0);
  }
  std::ofstream(g_getenv("ALERT_FIXTURE_READY")) << "ready";
  g_autoptr(GMainLoop) loop = g_main_loop_new(nullptr, FALSE);
  g_main_loop_run(loop);
  return 0;
}

void Set(FlValue* map, const char* field, const char* value) {
  fl_value_set_string_take(map, field, fl_value_new_string(value));
}

bool Bool(LinuxAlertForeground& native, const char* method, FlValue* args = nullptr) {
  g_autoptr(FlValue) result = native.Call(method, args);
  return fl_value_get_type(result) == FL_VALUE_TYPE_BOOL && fl_value_get_bool(result);
}

int Client(bool revoke) {
  g_autoptr(GDBusConnection) bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  g_assert_nonnull(bus);
  g_autoptr(GDBusProxy) portal = webexlite::ConnectAlertPortal(bus);
  g_assert_nonnull(portal);
  const std::string dir = g_getenv("ALERT_FIXTURE_STATE");
  LinuxAlertForeground native(dir, portal, [] { return true; }, true);
  if (revoke) {
    g_assert_false(Bool(native, "disable"));
    g_assert_true(webexlite::AlertDeliverySuspended(dir));
    g_assert_true(native.RetryCleanup());
    g_print("foreground revoke fenced delivery, retried a failed timer stop, and cleared the lease\n");
    return 0;
  }
  g_assert_false(Bool(native, "permission"));
  std::ofstream(g_getenv("ALERT_FIXTURE_PERMISSION")) << "no";
  g_assert_false(Bool(native, "permission"));
  std::ofstream(g_getenv("ALERT_FIXTURE_PERMISSION")) << "yes";
  g_assert_true(Bool(native, "capability"));
  g_assert_true(Bool(native, "permission"));
  g_assert_true(Bool(native, "pause"));
  g_autoptr(FlValue) account = fl_value_new_map();
  Set(account, "uid", kUid);
  fl_value_set_string_take(account, "epoch", fl_value_new_int(2));
  g_autoptr(FlValue) activated = native.Call("activate", account);
  g_assert_cmpint(fl_value_get_type(activated), ==, FL_VALUE_TYPE_STRING);
  const std::string original_scope = fl_value_get_string(activated);
  g_autoptr(FlValue) lease = fl_value_new_map();
  Set(lease, "scope", original_scope.c_str());
  Set(lease, "uid", kUid);
  Set(lease, "person", "fixture-person");
  Set(lease, "access", "synthetic-access-only");
  fl_value_set_string_take(lease, "epoch", fl_value_new_int(2));
  fl_value_set_string_take(lease, "expiry", fl_value_new_int(g_get_real_time() / 1000 + 60000));
  fl_value_set_string_take(lease, "enabled", fl_value_new_bool(true));
  fl_value_set_string_take(lease, "rooms", fl_value_new_map());
  g_assert_true(Bool(native, "publish", lease));
  g_autoptr(FlValue) post = fl_value_new_map();
  Set(post, "key", kKey);
  Set(post, "body", "Synthetic foreground preview");
  FlValue* tap = fl_value_new_map();
  Set(tap, "accountUid", kUid);
  Set(tap, "notificationEpoch", "2");
  Set(tap, "roomId", "fixture-room");
  Set(tap, "eventId", "fixture-event");
  Set(tap, "version", "1");
  fl_value_set_string_take(post, "tap", tap);
  g_autoptr(FlValue) first = native.Call("post", post);
  g_assert_cmpstr(fl_value_get_string(first), ==, "posted");
  g_autoptr(FlValue) repeat = native.Call("post", post);
  g_assert_cmpstr(fl_value_get_string(repeat), ==, "handled");
  std::string reference;
  {
    AlertState state(dir);
    const auto refs = state.References();
    g_assert_cmpuint(refs.size(), ==, 1);
    reference = refs.front();
  }
  g_assert_true(Bool(native, "pause"));
  g_assert_false(Bool(native, "publish", lease));
  g_autoptr(FlValue) denied_tap = native.Resolve(reference);
  g_assert_cmpint(fl_value_get_type(denied_tap), ==, FL_VALUE_TYPE_NULL);
  g_autoptr(FlValue) renewed = native.Call("activate", account);
  g_assert_cmpint(fl_value_get_type(renewed), ==, FL_VALUE_TYPE_STRING);
  Set(lease, "scope", fl_value_get_string(renewed));
  g_assert_true(Bool(native, "publish", lease));
  // Reproduce the lost reference while a worker or startup cleanup owns the
  // ledger. Resolve must wait off GTK until the short transaction releases.
  auto* held = new AlertState(dir);
  g_assert_true(held->ready());
  g_assert_false(AlertState(dir).ready());
  GThread* unlock = g_thread_new("release-ledger", [](gpointer state) -> gpointer {
    g_usleep(40000);
    delete static_cast<AlertState*>(state);
    return nullptr;
  }, held);
  g_autoptr(FlValue) resolved = native.Resolve(reference);
  g_thread_join(unlock);
  g_assert_cmpstr(fl_value_get_string(fl_value_lookup_string(resolved, "eventId")),
                  ==, "fixture-event");
  std::ofstream(g_getenv("ALERT_FIXTURE_REFERENCE")) << reference;
  g_print("foreground absent/denied/granted permission, protected publication, "
          "durable duplicate and generation fencing passed\n");
  return 0;
}

int Activation(const char* program) {
  g_autoptr(GApplication) app = g_application_new(webexlite::kLinuxAlertAppId,
                                                  G_APPLICATION_IS_SERVICE);
  webexlite::RegisterLinuxAlertAction(app, [](const char* id) {
        const char* directory = g_getenv("ALERT_FIXTURE_STATE");
        if (webexlite::AlertDeliverySuspended(directory)) return;
        AlertState state(directory);
        g_autoptr(GVariant) tap = state.Resolve(id);
        if (!tap) return;
        std::ofstream(g_getenv("ALERT_FIXTURE_TAPS"), std::ios::app) << id << '\n';
      });
  g_application_hold(app);
  char* arguments[] = {const_cast<char*>(program), nullptr};
  return g_application_run(app, 1, arguments);
}
}  // namespace

int main(int argc, char** argv) {
  if (argc != 2) return 2;
  if (g_str_equal(argv[1], "backend")) return Backend();
  if (g_str_equal(argv[1], "activation")) return Activation(argv[0]);
  if (g_str_equal(argv[1], "client")) return Client(false);
  if (g_str_equal(argv[1], "revoke")) return Client(true);
  return 2;
}
