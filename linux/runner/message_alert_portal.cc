#include "message_alert_portal.h"

#include <cstring>

namespace webexlite {
namespace {

constexpr int kPortalTimeoutMilliseconds = 2000;

bool IsAlertId(const char* id) {
  return id && g_uuid_string_is_valid(id) &&
         std::strpbrk(id, "ABCDEF") == nullptr;
}

AlertSubmission CallPortal(GDBusProxy* portal, const char* method,
                           GVariant* parameters, GCancellable* cancellable) {
  g_autoptr(GVariant) reply = g_dbus_proxy_call_sync(
      portal, method, parameters, G_DBUS_CALL_FLAGS_NONE,
      kPortalTimeoutMilliseconds, cancellable, nullptr);
  return reply && g_variant_is_of_type(reply, G_VARIANT_TYPE_UNIT)
             ? AlertSubmission::kAcknowledged
             : AlertSubmission::kUnacknowledged;
}

}  // namespace

GDBusProxy* ConnectAlertPortal(GDBusConnection* bus) {
  g_autoptr(GDBusConnection) owned = nullptr;
  if (!bus) {
    g_autofree gchar* address =
        g_dbus_address_get_for_bus_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
    if (!address) return nullptr;
    const auto flags = static_cast<GDBusConnectionFlags>(
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
        G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION);
    owned = g_dbus_connection_new_for_address_sync(
        address, flags, nullptr, nullptr, nullptr);
    if (!owned) return nullptr;
    g_dbus_connection_set_exit_on_close(owned, FALSE);
    bus = owned;
  }
  // Resolve and pin the portal owner before registration. Restarting the
  // portal requires a newly registered connection, never a silent fallback.
  const auto lookup = [bus] {
    return g_dbus_connection_call_sync(
        bus, "org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus", "GetNameOwner", g_variant_new("(s)", kAlertPortalName),
        G_VARIANT_TYPE("(s)"), G_DBUS_CALL_FLAGS_NONE, kPortalTimeoutMilliseconds,
        nullptr, nullptr);
  };
  g_autoptr(GVariant) name = lookup();
  if (!name) {
    g_autoptr(GVariant) activated = g_dbus_connection_call_sync(
        bus, "org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus", "StartServiceByName",
        g_variant_new("(su)", kAlertPortalName, 0), G_VARIANT_TYPE("(u)"),
        G_DBUS_CALL_FLAGS_NONE, kPortalTimeoutMilliseconds, nullptr, nullptr);
    if (!activated) return nullptr;
    name = lookup();
  }
  if (!name) return nullptr;
  const gchar* owner;
  g_variant_get(name, "(&s)", &owner);
  GVariantBuilder options;
  g_variant_builder_init(&options, G_VARIANT_TYPE_VARDICT);
  g_autoptr(GVariant) registered = g_dbus_connection_call_sync(
      bus, owner, kAlertPortalPath, "org.freedesktop.host.portal.Registry",
      "Register", g_variant_new("(sa{sv})", kLinuxAlertAppId, &options),
      G_VARIANT_TYPE_UNIT, G_DBUS_CALL_FLAGS_NONE, kPortalTimeoutMilliseconds,
      nullptr, nullptr);
  if (!registered) return nullptr;
  const auto flags = static_cast<GDBusProxyFlags>(
      G_DBUS_PROXY_FLAGS_DO_NOT_LOAD_PROPERTIES |
      G_DBUS_PROXY_FLAGS_DO_NOT_CONNECT_SIGNALS);
  auto* proxy = g_dbus_proxy_new_sync(bus, flags, nullptr, owner, kAlertPortalPath,
                                    kAlertPortalInterface, nullptr, nullptr);
  if (!proxy) return nullptr;
  g_autofree gchar* live_owner = g_dbus_proxy_get_name_owner(proxy);
  if (!live_owner) g_clear_object(&proxy);
  return proxy;
}

bool AlertPortalPermission(GDBusConnection* bus) {
  if (!bus) return false;
  g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
      bus, "org.freedesktop.impl.portal.PermissionStore",
      "/org/freedesktop/impl/portal/PermissionStore",
      "org.freedesktop.impl.portal.PermissionStore", "Lookup",
      g_variant_new("(ss)", "notifications", "notification"),
      G_VARIANT_TYPE("(a{sas}v)"), G_DBUS_CALL_FLAGS_NONE,
      kPortalTimeoutMilliseconds, nullptr, nullptr);
  if (!reply) return false;
  g_autoptr(GVariant) entries = g_variant_get_child_value(reply, 0);
  g_autoptr(GVariant) permission =
      g_variant_lookup_value(entries, kLinuxAlertAppId, G_VARIANT_TYPE_STRING_ARRAY);
  if (!permission || g_variant_n_children(permission) != 1) return false;
  g_autoptr(GVariant) decision = g_variant_get_child_value(permission, 0);
  return g_str_equal(g_variant_get_string(decision, nullptr), "yes");
}

AlertSubmission SubmitMessageAlert(GDBusProxy* portal, const char* id,
                                   const char* body, GCancellable* cancellable,
                                   const char* title) {
  if (!IsAlertId(id)) return AlertSubmission::kInvalidId;
  if (g_cancellable_is_cancelled(cancellable)) {
    return AlertSubmission::kUnacknowledged;
  }
  if (!body || !*body || !g_utf8_validate(body, -1, nullptr)) {
    body = "Message content unavailable";
  }
  if (!title || !*title || !g_utf8_validate(title, -1, nullptr)) title = "WebexLite";
  GVariantBuilder payload;
  g_variant_builder_init(&payload, G_VARIANT_TYPE_VARDICT);
  g_variant_builder_add(&payload, "{sv}", "title",
                        g_variant_new_string(title));
  g_variant_builder_add(&payload, "{sv}", "body",
                        g_variant_new_string(body));
  g_variant_builder_add(&payload, "{sv}", "default-action",
                        g_variant_new_string(kAlertAction));
  g_variant_builder_add(&payload, "{sv}", "default-action-target",
                        g_variant_new_string(id));
  return CallPortal(portal, "AddNotification",
                    g_variant_new("(sa{sv})", id, &payload), cancellable);
}

AlertSubmission RemoveMessageAlert(GDBusProxy* portal, const char* id,
                                   GCancellable* cancellable) {
  if (!IsAlertId(id)) return AlertSubmission::kInvalidId;
  return CallPortal(portal, "RemoveNotification", g_variant_new("(s)", id),
                    cancellable);
}

}  // namespace webexlite
