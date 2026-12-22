#include "message_alert_lease.h"
#include "message_alert_state.h"

// This opt-in library API lets us encode the protected D-Bus session value
// while using CreateItem directly, without libsecret's prompt helper.
#define SECRET_API_SUBJECT_TO_CHANGE
#include <libsecret/secret.h>

#include <cstring>

namespace webexlite {
namespace {
constexpr char kService[] = "org.freedesktop.secrets";
constexpr char kCollection[] = "org.freedesktop.Secret.Collection";
constexpr char kItem[] = "org.freedesktop.Secret.Item";
constexpr char kSchema[] = "dev.hafijul.webexlite.MessageAlerts";
constexpr char kSlot[] = "linux-managed-access-v1";
constexpr gsize kMaxLeaseSize = 64 * 1024;
constexpr int kTimeoutMs = 1500;

GHashTable* Attributes() {
  auto* result = g_hash_table_new(g_str_hash, g_str_equal);
  g_hash_table_insert(result, const_cast<char*>("xdg:schema"),
                      const_cast<char*>(kSchema));
  g_hash_table_insert(result, const_cast<char*>("slot"),
                      const_cast<char*>(kSlot));
  return result;
}

SecretService* Service(GCancellable* cancellable) {
  // No lookup, unlock, or automatic replacement helper: some invoke Prompt.
  auto* service = secret_service_get_sync(SECRET_SERVICE_OPEN_SESSION,
                                          cancellable, nullptr);
  if (service && g_strcmp0(secret_service_get_session_algorithms(service),
                           "dh-ietf1024-sha256-aes128-cbc-pkcs7") != 0) {
    g_clear_object(&service);
  }
  return service;
}

bool BoundedString(GVariant* record, const char* key, gsize max_size) {
  const char* value = nullptr;
  return g_variant_lookup(record, key, "&s", &value) && *value &&
         g_utf8_strlen(value, -1) <= static_cast<glong>(max_size);
}

void FreeItems(GList* items) {
  g_list_free_full(items, g_object_unref);
}
}  // namespace

bool IsAlertLease(GVariant* record) {
  if (!record || !g_variant_is_of_type(record, G_VARIANT_TYPE_VARDICT) ||
      !g_variant_is_normal_form(record) ||
      g_variant_get_size(record) > kMaxLeaseSize ||
      g_variant_n_children(record) != 8) return false;
  gint64 epoch;
  gint64 expiry;
  gboolean enabled;
  const char* scope = nullptr;
  g_autoptr(GVariant) rooms =
      g_variant_lookup_value(record, "rooms", G_VARIANT_TYPE("a{sb}"));
  return g_variant_lookup(record, "scope", "&s", &scope) &&
         g_uuid_string_is_valid(scope) && BoundedString(record, "uid", 128) &&
         BoundedString(record, "person", 512) &&
         BoundedString(record, "access", 8192) &&
         g_variant_lookup(record, "epoch", "x", &epoch) && epoch >= 0 &&
         g_variant_lookup(record, "expiry", "x", &expiry) && expiry > 0 &&
         g_variant_lookup(record, "enabled", "b", &enabled) && rooms;
}

GVariant* ReadAlertLease(GCancellable* cancellable) {
  g_autoptr(SecretService) service = Service(cancellable);
  if (!service) return nullptr;
  g_autoptr(GHashTable) attrs = Attributes();
  const auto flags = static_cast<SecretSearchFlags>(
      SECRET_SEARCH_ALL | SECRET_SEARCH_LOAD_SECRETS);
  GList* items =
      secret_service_search_sync(service, nullptr, attrs, flags, cancellable,
                                 nullptr);
  GVariant* result = nullptr;
  if (items && !items->next && !secret_item_get_locked(SECRET_ITEM(items->data))) {
    SecretValue* value = secret_item_get_secret(SECRET_ITEM(items->data));
    if (value) {
      gsize size = 0;
      const char* data = secret_value_get(value, &size);
      if (size > 0 && size <= kMaxLeaseSize && !std::memchr(data, 0, size) &&
          g_strcmp0(secret_value_get_content_type(value), "text/plain") == 0) {
        result = g_variant_parse(G_VARIANT_TYPE_VARDICT, data, data + size,
                                 nullptr, nullptr);
        if (!IsAlertLease(result)) g_clear_pointer(&result, g_variant_unref);
      }
      secret_value_unref(value);
    }
  }
  FreeItems(items);
  return result;
}

bool PublishAlertLease(const AlertState& state, GVariant* record,
                       GCancellable* cancellable) {
  if (!state.ready() || !IsAlertLease(record)) return false;
  const auto current = state.Read();
  const char* scope;
  const char* uid;
  gint64 epoch;
  gint64 expiry;
  g_variant_lookup(record, "scope", "&s", &scope);
  g_variant_lookup(record, "uid", "&s", &uid);
  g_variant_lookup(record, "epoch", "x", &epoch);
  g_variant_lookup(record, "expiry", "x", &expiry);
  if (scope != current.scope || uid != current.uid || epoch != current.epoch ||
      expiry <= g_get_real_time() / 1000) return false;
  g_autoptr(SecretService) service = Service(cancellable);
  if (!service) return false;
  g_autoptr(SecretCollection) collection = secret_collection_for_alias_sync(
      service, SECRET_COLLECTION_DEFAULT, SECRET_COLLECTION_NONE, cancellable,
      nullptr);
  if (!collection || secret_collection_get_locked(collection)) return false;
  // Some Secret Service implementations record all values as text/plain.
  // The text is protected by their encrypted D-Bus session and keyring.
  g_autofree gchar* serialized = g_variant_print(record, TRUE);
  const gsize length = std::strlen(serialized);
  if (length > kMaxLeaseSize) return false;
  SecretValue* secret = secret_value_new(serialized, length, "text/plain");
  g_autoptr(GVariant) encoded = secret_service_encode_dbus_secret(service, secret);
  secret_value_unref(secret);
  if (!encoded) return false;
  if (g_variant_is_floating(encoded)) g_variant_ref_sink(encoded);
  GVariantBuilder attrs;
  g_variant_builder_init(&attrs, G_VARIANT_TYPE("a{ss}"));
  g_variant_builder_add(&attrs, "{ss}", "xdg:schema", kSchema);
  g_variant_builder_add(&attrs, "{ss}", "slot", kSlot);
  GVariantBuilder properties;
  g_variant_builder_init(&properties, G_VARIANT_TYPE_VARDICT);
  g_variant_builder_add(&properties, "{sv}", "org.freedesktop.Secret.Item.Label",
                        g_variant_new_string("WebexLite background message lease"));
  g_variant_builder_add(&properties, "{sv}", "org.freedesktop.Secret.Item.Attributes",
                        g_variant_builder_end(&attrs));
  auto* proxy = G_DBUS_PROXY(collection);
  g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
      g_dbus_proxy_get_connection(proxy), kService,
      g_dbus_proxy_get_object_path(proxy), kCollection, "CreateItem",
      g_variant_new("(@a{sv}@(oayays)b)", g_variant_builder_end(&properties),
                    encoded, TRUE),
      G_VARIANT_TYPE("(oo)"), G_DBUS_CALL_FLAGS_NONE, kTimeoutMs, cancellable,
      nullptr);
  if (!reply) return false;
  const char* item;
  const char* prompt;
  g_variant_get(reply, "(&o&o)", &item, &prompt);
  return !g_str_equal(item, "/") && g_str_equal(prompt, "/");
}

bool DeleteAlertLease(GCancellable* cancellable) {
  g_autoptr(SecretService) service = Service(cancellable);
  if (!service) return false;
  g_autoptr(GHashTable) attrs = Attributes();
  g_autoptr(GError) error = nullptr;
  GList* items = secret_service_search_sync(service, nullptr, attrs,
                                             SECRET_SEARCH_ALL, cancellable,
                                             &error);
  bool deleted = !error;
  for (GList* link = items; link; link = link->next) {
    auto* item = SECRET_ITEM(link->data);
    if (secret_item_get_locked(item)) {
      deleted = false;
      continue;
    }
    auto* proxy = G_DBUS_PROXY(item);
    g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
        g_dbus_proxy_get_connection(proxy), kService,
        g_dbus_proxy_get_object_path(proxy), kItem, "Delete", nullptr,
        G_VARIANT_TYPE("(o)"), G_DBUS_CALL_FLAGS_NONE, kTimeoutMs, cancellable,
        nullptr);
    if (!reply) {
      deleted = false;
    } else {
      const char* prompt;
      g_variant_get(reply, "(&o)", &prompt);
      deleted &= g_str_equal(prompt, "/");
    }
  }
  FreeItems(items);
  return deleted;
}

}  // namespace webexlite
