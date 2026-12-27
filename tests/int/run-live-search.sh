#!/usr/bin/env bash
set -euo pipefail

if [[ ${WEBEX_LIVE_SEARCH:-} != 1 && ${WEBEX_LIVE_READ:-} != 1 && ${WEBEX_LIVE_MUTATIONS:-} != 1 \
      && ${WEBEX_LIVE_FIXTURES:-} != 1 && ${WEBEX_LIVE_UPDATES:-} != 1 && ${WEBEX_LIVE_THREAD_REPLY:-} != 1 ]]; then
  printf '%s\n' 'Live test skipped. See tests/int/README.md for opt-in flags.'
  exit 0
fi

test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_dir=$(cd "$test_dir/../.." && pwd)
default_auth="$repo_dir/../../dots/.config/agentic/skills/base/webex-auth"
export WEBEX_AUTH_SKILL_DIR="${WEBEX_AUTH_SKILL_DIR:-$default_auth}"
if [[ ! -f "$WEBEX_AUTH_SKILL_DIR/scripts/webex.py" && (
    ${WEBEX_LIVE_SEARCH:-} == 1 || ${WEBEX_LIVE_READ:-} == 1 || ${WEBEX_LIVE_FIXTURES:-} == 1 ||
    ${WEBEX_LIVE_MUTATIONS:-} == 1 || ${WEBEX_LIVE_THREAD_REPLY:-} == 1
) ]]; then
  printf '%s\n' 'Set WEBEX_AUTH_SKILL_DIR to the Webex Auth skill directory.' >&2
  exit 1
fi

if [[ -z ${WEBEX_CHROME_PATH:-} && -x '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' ]]; then
  export WEBEX_CHROME_PATH='/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
fi
if [[ ! -x ${WEBEX_CHROME_PATH:-} ]]; then
  printf '%s\n' 'Set WEBEX_CHROME_PATH to a local Chrome or Chromium executable.' >&2
  exit 1
fi

umask 077
scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/webexlite-live-search.XXXXXXXX")
trap 'rm -rf -- "$scratch_dir"' EXIT
mkdir -p "$scratch_dir"/{app/assets,app/web,runner,runtime,npm-cache}
export TMPDIR="$scratch_dir/runtime"
export npm_config_cache="$scratch_dir/npm-cache"
unset PWDEBUG DEBUG DEBUG_FILE NODE_DEBUG NODE_DEBUG_NATIVE SSLKEYLOGFILE
unset WEBEX_CLIENT_ID WEBEX_CLIENT_SECRET

cp -R "$repo_dir/lib" "$scratch_dir/app/"
cp "$repo_dir/pubspec.yaml" "$repo_dir/pubspec.lock" "$scratch_dir/app/"
cp "$test_dir/search_web_main.dart" "$test_dir/fixture_surface.dart" "$scratch_dir/app/"
app_version=$(awk '/^version: / {print $2}' "$scratch_dir/app/pubspec.yaml")
cp "$test_dir/index.html" "$scratch_dir/app/web/index.html"
touch "$scratch_dir/app/.env"
printf '%s\n' '{}' > "$scratch_dir/app/assets/config.json"

(
  cd "$scratch_dir/app"
  flutter pub get --offline --enforce-lockfile
  flutter build web --no-pub --no-web-resources-cdn --no-wasm-dry-run \
    --dart-define="LIVE_APP_VERSION=$app_version" -t search_web_main.dart
)

cp "$test_dir/package.json" "$test_dir/package-lock.json" \
  "$test_dir/live_proxy.py" "$test_dir/disposable_message.py" "$test_dir/fixture_scope.py" "$test_dir/search.test.mjs" "$scratch_dir/runner/"
cd "$scratch_dir/runner"
npm ci --ignore-scripts --no-audit --no-fund
export WEBEX_SEARCH_WEB_ROOT="$scratch_dir/app/build/web"
node --test search.test.mjs
