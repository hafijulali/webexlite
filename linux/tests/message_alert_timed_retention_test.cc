#include "message_alert_state.h"

#include <algorithm>
#include <string>
#include <unistd.h>

namespace {
using webexlite::AlertReservation;
using webexlite::AlertState;
constexpr char kUid[] = "30000000-0000-0000-0000-000000000001";

std::string Key(int index, int epoch = 1) {
  g_autofree gchar* suffix = g_strdup_printf("%012d", index);
  return std::string(kUid) + "/" + std::to_string(epoch) +
         "/10000000-0000-0000-0000-000000000001/20000000-0000-0000-0000-" + suffix;
}

std::string Add(AlertState& state, const std::string& scope, int key, gint64 time) {
  std::string id;
  g_assert_true(state.Reserve(scope, Key(key), nullptr, &id, false, time) ==
                AlertReservation::kReserved);
  return id;
}

bool Listed(const AlertState& state, const std::string& id) {
  const auto candidates = state.PrunableReferences();
  return std::find(candidates.begin(), candidates.end(), id) != candidates.end();
}

void VerifyCompletedWatermark() {
  g_autofree gchar* directory = g_dir_make_tmp("webexlite-alert-timed-XXXXXX", nullptr);
  g_assert_nonnull(directory);
  std::string scope, older, equal, untimed;
  {
    AlertState state(directory);
    scope = state.Activate(kUid, 1, 1000);
    g_assert_false(scope.empty());
    older = Add(state, scope, 1, 990);
    equal = Add(state, scope, 2, 1010);
    untimed = Add(state, scope, 3, 0);
    for (int n = 4; n <= 260; ++n) Add(state, scope, n, 950);
    g_assert_true(state.PrunableReferences().empty());
    g_assert_true(state.Checkpoint(scope, 1000, "partial"));
    g_assert_true(state.PrunableReferences().empty());
    g_assert_false(state.AcknowledgePrune(older));
    g_assert_true(state.Checkpoint(scope, 1010, ""));
  }
  {
    AlertState state(directory);
    g_assert_true(Listed(state, older));
    g_assert_false(Listed(state, equal));
    g_assert_false(Listed(state, untimed));
    g_assert_true(state.Checkpoint(scope, 1010, "replay"));
    g_assert_false(Listed(state, older));
    g_assert_false(state.AcknowledgePrune(older));
    g_assert_true(state.Checkpoint(scope, 1020, ""));
    g_assert_true(Listed(state, older));
    g_assert_true(Listed(state, equal));
    g_assert_true(state.AcknowledgePrune(older));
    g_assert_false(Listed(state, older));
    g_assert_true(state.Fence());
    scope = state.Activate(kUid, 2, 1030);
    g_assert_true(state.PrunableReferences().empty());
    std::string current;
    g_assert_true(state.Reserve(scope, Key(1, 2), nullptr, &current, false, 990) ==
                  AlertReservation::kReserved);
    g_assert_false(state.AcknowledgePrune(current));
  }
  unlink((std::string(directory) + "/state").c_str());
  unlink((std::string(directory) + "/lock").c_str());
  g_assert_cmpint(rmdir(directory), ==, 0);
}
}  // namespace

int main(int argc, char** argv) {
  g_test_init(&argc, &argv, nullptr);
  g_test_add_func("/linux-alerts/completed-event-watermark", VerifyCompletedWatermark);
  return g_test_run();
}
