#include "../runner/message_alert_lease.h"
#include "../runner/message_alert_state.h"

#include <libsecret/secret.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include <string>

namespace {
using webexlite::AlertReservation;
using webexlite::AlertState;
constexpr char kUid[] = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
constexpr char kSecond[] = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
constexpr char kKey[] =
    "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa/2/"
    "10000000-0000-0000-0000-000000000001/"
    "30000000-0000-0000-0000-000000000001";

void State() {
  g_autofree char* directory = g_dir_make_tmp("webexlite-alerts-XXXXXX", nullptr);
  g_assert_nonnull(directory);
  const gint64 now = g_get_real_time() / 1000;
  std::string scope;
  std::string reference;
  {
    AlertState state(directory);
    g_assert_true(state.ready());
    scope = state.Activate(kUid, 2, now - 1000);
    g_assert_false(scope.empty());
    g_assert_false(AlertState(directory).ready());
    g_assert_true(state.Checkpoint(scope, now - 1000, "cursor"));
    g_assert_cmpint(state.Read().last_completed, ==, 0);
    g_assert_false(state.Checkpoint(scope, now - 500, "partial"));
    g_assert_true(state.Defer(scope, now + 1000));
    GVariantBuilder builder;
    g_variant_builder_init(&builder, G_VARIANT_TYPE("a{ss}"));
    g_variant_builder_add(&builder, "{ss}", "version", "1");
    g_variant_builder_add(&builder, "{ss}", "accountUid", kUid);
    g_variant_builder_add(&builder, "{ss}", "notificationEpoch", "2");
    g_variant_builder_add(&builder, "{ss}", "roomId", "fixture-room");
    g_variant_builder_add(&builder, "{ss}", "eventId", "fixture-event");
    g_autoptr(GVariant) tap = g_variant_ref_sink(g_variant_builder_end(&builder));
    g_assert_true(state.Reserve(scope, kKey, tap, &reference) ==
                  AlertReservation::kReserved);
    g_assert_true(g_uuid_string_is_valid(reference.c_str()));
  }
  const pid_t child = fork();
  g_assert_cmpint(child, >=, 0);
  if (child == 0) {
    AlertState reopened(directory);
    const auto current = reopened.Read();
    std::string duplicate;
    const bool valid = current.scope == scope && current.cursor == "cursor" &&
        reopened.Reserve(scope, kKey, nullptr, &duplicate) ==
            AlertReservation::kHandled;
    _exit(valid ? 0 : 1);
  }
  int status = 0;
  g_assert_cmpint(waitpid(child, &status, 0), ==, child);
  g_assert_true(WIFEXITED(status));
  g_assert_cmpint(WEXITSTATUS(status), ==, 0);
  {
    AlertState reopened(directory);
    g_assert_true(reopened.Read().cursor == "cursor");
    g_assert_cmpint(reopened.Read().defer_until, ==, now + 1000);
    g_autoptr(GVariant) tap = reopened.Resolve(reference);
    g_assert_nonnull(tap);
    g_assert_true(reopened.Reserve(scope, kKey, tap, &reference) ==
                  AlertReservation::kHandled);
    g_assert_true(reopened.Fence());
    g_assert_null(reopened.Resolve(reference));
    g_assert_false(reopened.Checkpoint(scope, now, ""));
    const auto renewed = reopened.Activate(kUid, 2, now);
    g_assert_true(reopened.Read().cursor == "cursor");
    g_assert_true(reopened.Reserve(renewed, kKey, tap, &reference) ==
                  AlertReservation::kHandled);
    g_autoptr(GVariant) retained = reopened.Resolve(reference);
    g_assert_nonnull(retained);
    g_assert_true(reopened.Checkpoint(renewed, now, ""));
    const auto completed = reopened.Read().last_completed;
    g_assert_cmpint(completed, >=, now);
    reopened.Activate(kUid, 2, now);
    g_assert_cmpint(reopened.Read().last_completed, ==, completed);
    reopened.Activate(kSecond, 3, now);
    g_assert_null(reopened.Resolve(reference));
    g_assert_true(reopened.Read().cursor.empty());
    g_assert_cmpint(reopened.Read().since, ==, now);
    g_assert_cmpint(reopened.Read().defer_until, ==, 0);
    g_assert_cmpint(reopened.Read().last_completed, ==, 0);
  }
  for (const char* name : {"/lock", "/state"}) {
    g_assert_cmpint(unlink((std::string(directory) + name).c_str()), ==, 0);
  }
  g_assert_cmpint(rmdir(directory), ==, 0);
}

void Retention() {
  g_autofree char* directory = g_dir_make_tmp("webexlite-retention-XXXXXX", nullptr);
  g_assert_nonnull(directory);
  const std::string file = std::string(directory) + "/state";
  const gint64 now = g_get_real_time() / 1000;
  std::string scope;
  {
    AlertState state(directory);
    scope = state.Activate(kUid, 2, now - 2000);
    g_assert_true(state.Checkpoint(scope, now - 2000, "partial-page"));
  }
  g_autoptr(GKeyFile) durable = g_key_file_new();
  g_assert_true(g_key_file_load_from_file(durable, file.c_str(),
                                         G_KEY_FILE_NONE, nullptr));
  std::string first;
  for (int i = 0; i < 4100; ++i) {
    g_autofree gchar* id = g_uuid_string_random();
    if (i == 0) first = id;
    const std::string group = std::string("delivery-") + id;
    g_key_file_set_string(durable, group.c_str(), "key", kKey);
    if (i != 0) g_key_file_set_int64(durable, group.c_str(), "scan-floor", now - 2000);
  }
  g_assert_true(g_key_file_save_to_file(durable, file.c_str(), nullptr));
  g_assert_cmpint(chmod(file.c_str(), 0600), ==, 0);
  {
    AlertState state(directory);
    g_assert_true(state.PrunableReferences().empty());
    const std::string another = std::string(kKey).substr(0, sizeof(kKey) - 2) + "2";
    std::string reference;
    g_test_expect_message(nullptr, G_LOG_LEVEL_WARNING, "*notification quota reached*");
    g_assert_true(state.Reserve(scope, another, nullptr, &reference, true) ==
                  AlertReservation::kHandled);
    g_test_assert_expected_messages();
    g_assert_true(reference.empty());
    g_assert_true(state.Checkpoint(scope, now - 1000, ""));
    const auto candidates = state.PrunableReferences();
    g_assert_cmpuint(candidates.size(), ==, 16);
    for (const auto& reference : candidates) {
      g_assert_true(reference != first);
      g_assert_true(state.AcknowledgePrune(reference));
    }
    g_assert_false(state.AcknowledgePrune(first));
    g_assert_true(state.Checkpoint(scope, now - 1000, "next-page"));
    g_assert_true(state.Reserve(scope, another, nullptr, &reference, true) ==
                  AlertReservation::kReserved);
  }
  for (const char* name : {"/lock", "/state"}) {
    g_assert_cmpint(unlink((std::string(directory) + name).c_str()), ==, 0);
  }
  g_assert_cmpint(rmdir(directory), ==, 0);
}

void Vault() {
  g_assert_null(webexlite::ReadAlertLease(nullptr));
  g_autofree char* directory = g_dir_make_tmp("webexlite-lease-XXXXXX", nullptr);
  g_assert_nonnull(directory);
  AlertState state(directory);
  const std::string scope = state.Activate(kUid, 2, g_get_real_time() / 1000);
  g_assert_false(scope.empty());
  GVariantBuilder builder;
  g_variant_builder_init(&builder, G_VARIANT_TYPE_VARDICT);
  g_variant_builder_add(&builder, "{sv}", "scope", g_variant_new_string(scope.c_str()));
  g_variant_builder_add(&builder, "{sv}", "uid", g_variant_new_string(kUid));
  g_variant_builder_add(&builder, "{sv}", "person", g_variant_new_string("fixture-person"));
  g_variant_builder_add(&builder, "{sv}", "access", g_variant_new_string("fixture-only"));
  g_variant_builder_add(&builder, "{sv}", "epoch", g_variant_new_int64(2));
  g_variant_builder_add(&builder, "{sv}", "expiry",
                        g_variant_new_int64(g_get_real_time() / 1000 + 80000));
  g_variant_builder_add(&builder, "{sv}", "enabled", g_variant_new_boolean(TRUE));
  g_variant_builder_add(&builder, "{sv}", "rooms",
                        g_variant_new_array(G_VARIANT_TYPE("{sb}"), nullptr, 0));
  g_autoptr(GVariant) lease = g_variant_ref_sink(g_variant_builder_end(&builder));
  g_assert_true(webexlite::IsAlertLease(lease));
  g_assert_true(webexlite::PublishAlertLease(state, lease, nullptr));
  g_autoptr(GVariant) loaded = webexlite::ReadAlertLease(nullptr);
  g_assert_nonnull(loaded);
  g_assert_true(g_variant_equal(lease, loaded));
  g_assert_true(webexlite::DeleteAlertLease(nullptr));
  g_assert_null(webexlite::ReadAlertLease(nullptr));
  g_assert_true(webexlite::PublishAlertLease(state, lease, nullptr));

  g_autoptr(SecretService) service = secret_service_get_sync(
      SECRET_SERVICE_NONE, nullptr, nullptr);
  g_autoptr(SecretCollection) collection = secret_collection_for_alias_sync(
      service, SECRET_COLLECTION_DEFAULT, SECRET_COLLECTION_NONE, nullptr, nullptr);
  g_assert_nonnull(collection);
  GList* collections = g_list_append(nullptr, collection);
  g_assert_cmpint(secret_service_lock_sync(service, collections, nullptr, nullptr, nullptr),
                 ==, 1);
  g_list_free(collections);
  g_assert_null(webexlite::ReadAlertLease(nullptr));
  g_assert_false(webexlite::PublishAlertLease(state, lease, nullptr));
  g_assert_false(webexlite::DeleteAlertLease(nullptr));
  g_assert_true(state.Fence());
  g_assert_false(webexlite::PublishAlertLease(state, lease, nullptr));
  for (const char* name : {"/lock", "/state"}) {
    g_assert_cmpint(unlink((std::string(directory) + name).c_str()), ==, 0);
  }
  g_assert_cmpint(rmdir(directory), ==, 0);
}
}  // namespace

int main(int argc, char** argv) {
  g_test_init(&argc, &argv, nullptr);
  g_test_add_func("/linux-alerts/durable-state", State);
  g_test_add_func("/linux-alerts/replay-safe-retention", Retention);
  g_test_add_func("/linux-alerts/real-secret-service", Vault);
  return g_test_run();
}
