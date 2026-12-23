#include "../runner/message_alert_portal.h"

#include <sys/socket.h>

#include <future>
#include <thread>

namespace {

using webexlite::AlertSubmission;
constexpr char kMessageId[] = "c2a090b4-a666-41f1-9bdc-e20ec50d26d2";
constexpr char kDeniedId[] = "42917465-8bc9-4db1-bd10-d3b663960251";
constexpr char kNoReplyId[] = "02b732c5-954b-4a81-82be-6983461df1da";
constexpr char kInterfaceXml[] = R"xml(
<node>
  <interface name="org.freedesktop.portal.Notification">
    <method name="AddNotification">
      <arg type="s" direction="in"/>
      <arg type="a{sv}" direction="in"/>
    </method>
    <method name="RemoveNotification"><arg type="s" direction="in"/></method>
  </interface>
</node>
)xml";

struct Fixture {
  int received = 0;
  bool has_notification = false;
  guint bodies_received = 0;
};

void HandleCall(GDBusConnection*, const gchar*, const gchar*, const gchar*,
                const gchar* method, GVariant* args,
                GDBusMethodInvocation* call, gpointer user_data) {
  auto& fixture = *static_cast<Fixture*>(user_data);
  ++fixture.received;
  if (g_str_equal(method, "AddNotification")) {
    const gchar* id;
    g_autoptr(GVariant) payload = nullptr;
    g_variant_get(args, "(&s@a{sv})", &id, &payload);
    if (g_str_equal(id, kDeniedId)) {
      g_dbus_method_invocation_return_dbus_error(
          call, "org.freedesktop.portal.Error.NotAllowed", "fixture denied");
      return;
    }
    if (g_str_equal(id, kNoReplyId)) {
      g_object_unref(call);
      return;
    }
    g_assert_cmpstr(id, ==, kMessageId);
    const gchar *title, *body, *action, *target;
    g_assert_cmpuint(g_variant_n_children(payload), ==, 4);
    g_assert_true(g_variant_lookup(payload, "title", "&s", &title));
    g_assert_true(g_variant_lookup(payload, "body", "&s", &body));
    g_assert_true(g_variant_lookup(payload, "default-action", "&s", &action));
    g_assert_true(
        g_variant_lookup(payload, "default-action-target", "&s", &target));
    g_assert_cmpstr(title, ==, fixture.bodies_received == 0 ? "Fixture room" : "WebexLite");
    const char* expected[] = {"Mina • Synthetic message", "Review & plan",
                              "New attachment", "Message content unavailable"};
    g_assert_cmpuint(fixture.bodies_received, <, G_N_ELEMENTS(expected));
    g_assert_cmpstr(body, ==, expected[fixture.bodies_received++]);
    g_assert_cmpstr(action, ==, webexlite::kAlertAction);
    g_assert_cmpstr(target, ==, id);
    fixture.has_notification = true;
  } else {
    const gchar* id;
    g_variant_get(args, "(&s)", &id);
    g_assert_cmpstr(method, ==, "RemoveNotification");
    g_assert_cmpstr(id, ==, kMessageId);
    g_assert_true(fixture.has_notification);
    fixture.has_notification = false;
  }
  g_dbus_method_invocation_return_value(call, nullptr);
}

GSocketConnection* SocketConnection(int fd) {
  g_autoptr(GError) error = nullptr;
  g_autoptr(GSocket) socket = g_socket_new_from_fd(fd, &error);
  g_assert_no_error(error);
  return g_socket_connection_factory_create_connection(socket);
}

void TestPortal() {
  int sockets[2];
  g_assert_cmpint(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets), ==, 0);
  g_autoptr(GMainLoop) loop = g_main_loop_new(nullptr, FALSE);
  std::promise<void> ready;
  Fixture fixture;
  std::thread server([&] {
    g_autoptr(GError) error = nullptr;
    g_autoptr(GSocketConnection) stream = SocketConnection(sockets[0]);
    g_autofree gchar* guid = g_dbus_generate_guid();
    auto flags = static_cast<GDBusConnectionFlags>(
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_SERVER |
        G_DBUS_CONNECTION_FLAGS_DELAY_MESSAGE_PROCESSING);
    g_autoptr(GDBusConnection) connection = g_dbus_connection_new_sync(
        G_IO_STREAM(stream), guid, flags, nullptr, nullptr, &error);
    g_assert_no_error(error);
    g_autoptr(GDBusNodeInfo) info =
        g_dbus_node_info_new_for_xml(kInterfaceXml, &error);
    g_assert_no_error(error);
    const GDBusInterfaceVTable vtable = {HandleCall, nullptr, nullptr, {nullptr}};
    guint object = g_dbus_connection_register_object(
        connection, webexlite::kAlertPortalPath, info->interfaces[0], &vtable,
        &fixture, nullptr, &error);
    g_assert_no_error(error);
    g_assert_cmpuint(object, >, 0);
    g_dbus_connection_start_message_processing(connection);
    ready.set_value();
    g_main_loop_run(loop);
    g_dbus_connection_unregister_object(connection, object);
  });

  g_autoptr(GError) error = nullptr;
  g_autoptr(GSocketConnection) stream = SocketConnection(sockets[1]);
  g_autoptr(GDBusConnection) client = g_dbus_connection_new_sync(
      G_IO_STREAM(stream), nullptr, G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT,
      nullptr, nullptr, &error);
  g_assert_no_error(error);
  ready.get_future().get();
  auto flags = static_cast<GDBusProxyFlags>(
      G_DBUS_PROXY_FLAGS_DO_NOT_LOAD_PROPERTIES |
      G_DBUS_PROXY_FLAGS_DO_NOT_CONNECT_SIGNALS);
  g_autoptr(GDBusProxy) proxy = g_dbus_proxy_new_sync(
      client, flags, nullptr, nullptr, webexlite::kAlertPortalPath,
      webexlite::kAlertPortalInterface, nullptr, &error);
  g_assert_no_error(error);

  g_assert_true(webexlite::SubmitMessageAlert(proxy, "account/room/message",
                                             nullptr, nullptr) ==
                AlertSubmission::kInvalidId);
  g_assert_true(webexlite::RemoveMessageAlert(proxy, "", nullptr) ==
                AlertSubmission::kInvalidId);
  g_assert_true(webexlite::SubmitMessageAlert(proxy, kDeniedId, nullptr, nullptr) ==
                AlertSubmission::kUnacknowledged);
  const gint64 started = g_get_monotonic_time();
  g_assert_true(webexlite::SubmitMessageAlert(proxy, kNoReplyId, nullptr, nullptr) ==
                AlertSubmission::kUnacknowledged);
  g_assert_cmpint(g_get_monotonic_time() - started, <, 5 * G_USEC_PER_SEC);
  g_assert_true(webexlite::SubmitMessageAlert(
      proxy, kMessageId, "Mina • Synthetic message", nullptr, "Fixture room") ==
                AlertSubmission::kAcknowledged);
  for (const char* body : {"Review & plan", "New attachment",
                           static_cast<const char*>(nullptr)}) {
    g_assert_true(webexlite::SubmitMessageAlert(proxy, kMessageId, body, nullptr) ==
                  AlertSubmission::kAcknowledged);
  }
  g_assert_true(webexlite::RemoveMessageAlert(proxy, kMessageId, nullptr) ==
                AlertSubmission::kAcknowledged);

  g_autoptr(GCancellable) cancelled = g_cancellable_new();
  g_cancellable_cancel(cancelled);
  g_assert_true(webexlite::SubmitMessageAlert(proxy, kMessageId, nullptr, cancelled) ==
                AlertSubmission::kUnacknowledged);
  g_main_loop_quit(loop);
  server.join();
  g_assert_cmpint(fixture.received, ==, 7);
  g_assert_false(fixture.has_notification);
}

}  // namespace

int main(int argc, char** argv) {
  g_test_init(&argc, &argv, nullptr);
  g_test_add_func("/message-alerts/portal-peer", TestPortal);
  return g_test_run();
}
