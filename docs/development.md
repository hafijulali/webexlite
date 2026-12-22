# WebexLite development

Setup, implementation notes and release reference for contributors. For an app
overview, see [WebexLite](../README.md).

## Technologies Used

* **Flutter**: UI toolkit for building natively compiled applications for mobile, web, and desktop from a single codebase.
* **Dart**: Programming language optimized for client-side development.
* **webexapis**: A custom Flutter package for interacting with Webex APIs.

## Local setup

### Prerequisites

* Flutter SDK (stable channel recommended)
* Dart SDK

### Environment Variables

Create an ignored `.env` file in the project root using `.env.example`:

```
CLIENT_ID=your_webex_client_id
CLIENT_SECRET=
```

### Installation

1. **Clone the repository:**

    ```bash
    git clone https://gitlab.com/hafijulali/webexlite.git
    cd webexlite
    ```

2. **Install dependencies:**

    ```bash
    flutter pub get
    ```

### Running the App

Tracked dependencies resolve to Git revisions, not local filesystem paths.
For sibling-repository development, use an ignored `pubspec_overrides.yaml` to
override `webexapis` or `packer` locally; never publish those path overrides.

To run on a connected device or emulator:

```sh
flutter run
```

To test the web client locally without launching a browser:

```sh
flutter pub get
flutter run -d web-server --web-hostname 127.0.0.1 --web-port 30303 \
  --dart-define=WEBEX_REDIRECT_URI=http://127.0.0.1:30303/
```

Open `http://127.0.0.1:30303/` yourself for a UI preview.
The current login code exchanges tokens in the client;
Webex's documented OAuth flow requires a client secret even with PKCE, and that
secret must stay server-side. Secure browser sign-in therefore needs a token
exchange/refresh backend, which this change does not implement. Do not put a
client secret or access token in `.env`: Flutter bundles that asset into the web
build even though Git ignores it. Register the exact redirect URI above when
configuring OAuth. See [Webex authentication](https://developer.webex.com/create/docs/authentication)
and [PKCE token requirements](https://developer.webex.com/create/docs/login-with-webex).

For an optimized browser preview, add `--release` to the command above. Debug
hot reload depends on the browser's Dart debugging connection; if it disconnects,
restart the server and reload the page. Release mode does not provide hot reload.

Each sign-in attempt stores a random state and PKCE verifier in the local Hive
`oauth_pending_login` entry, together with its redirect URI and timestamp. The
callback must match that attempt, and the attempt is consumed before exchanging
the code. Callback parameters are removed from the address bar after capture;
an old `set_state_here` callback must start a fresh sign-in.

### Database ZIP backup

- In **Settings → Export Database**, choose **Export ZIP** and where to save it.
  Choose **Import ZIP** to restore a backup, including while signed in. After
  validation and confirmation, restore stops the old session and replaces local
  data before activating the saved account (or returning to sign-in).
- On a **debug-build** destination sign-in screen: tap the WebexLite icon or wordmark **seven times**,
  choose **Import ZIP**, select the backup, review the record count and confirm
  **Replace data**. A gap of three seconds resets the tap sequence.

The seven-tap shortcut is disabled in profile and release builds by `kDebugMode`;
no build flag can enable it in those builds. To disable it in debug builds too,
pass `--dart-define=WEBEXLITE_DEVELOPER_BACKUP=false` to Flutter. Settings backup
actions are unchanged.

Legacy version-1 ZIPs contain the eleven original database boxes. Account-aware
version-2 ZIPs include the account catalog, global device preferences, every saved
account's data and preferences (including inactive accounts), and quarantined
legacy data. Neither format includes `.env`, the destination's credential-vault
key, downloaded attachments, or unrelated device files. Backups use a versioned
logical snapshot, not raw Hive files; old raw-file ZIP exports require conversion
before they can be restored.

Version-2 backups resume the saved selected account automatically, without a
separate identity-verification step or new SSO flow. A legacy saved credential
with a cached identity is adopted into a fresh account namespace; its unbound
shared caches remain quarantined. A legacy credential without a cached identity
remains in legacy mode. There is no **Continue saved sign-in** action. Expired
credentials still require normal token refresh; revoked grants require sign-in.

**The ZIP is not encrypted.** Anyone who obtains it may access the saved account.
Keep it private; do not commit, upload or share it casually. Seven taps only hides
the menu and is not a security boundary. Restoring replaces local database data;
the archive is validated before writes, and failed writes attempt rollback.
Pending OAuth transactions are discarded rather than replayed. A stored session
can still expire or be revoked; a backup is not an SSO bypass or an independent
Webex grant. Import accepts ZIPs up to 64 MiB and expanded snapshots up to 256 MiB.

### Developer session transfer (ADB alternative)

Android session transfer is triggered only by files staged with ADB; there is no
menu or gesture to open it. See [ADB session import/export](adb-session-transfer.md)
for complete commands, device authorization, verification and cleanup. Export
requires a signed-in source; import requires a signed-out destination. Each
operation asks for the build's `CLIENT_SECRET` in the app, and the encrypted file
uses a separate password. Never commit or share the file and password together.
This transfers an existing Webex grant, not independent credentials or an SSO
bypass, and does not encrypt existing local Hive storage.

## Synchronization and API limitations

Mercury connects in the background after login, with retries and heartbeat
checks; REST remains available if real-time registration fails. Conversation
events refresh the currently open room and coalesce inbox updates through REST.
One account-scoped sync owner remains active across tabs, including Calls and
Meetings. Reopening, app resume, and readiness after reconnect catch up through
REST; affected known spaces and saved favorites verify messages even if their
activity timestamp is unchanged. A two-minute reconciliation tick retries the
existing connection and refreshes room metadata without repeatedly scanning
unchanged message histories. It runs only while the app process is alive, not
as an OS background service; signing out disposes its listeners and timers.
Unread dots use local-only read watermarks: the first verified observation
baselines history, later incoming (not own) messages create a dot, and only
messages actually rendered in a visible, unfiltered conversation clear it.
No Webex read receipts are written.

Right-click or long-press anywhere on a chat row to add or remove a local favorite.
The web app uses Flutter-rendered context menus instead of the browser menu.

This does not implement KMS decryption, presence UI, or exactly-once delivery.
Backend authentication/scopes still determine
whether the internal Mercury service permits this client.

The Calls tab uses [Webex Calling recent call history](https://developer.webex.com/calling/docs/api/v1/call-controls/list-call-history),
not the Webex App's general conversation-call history. Enable `spark:calls_read`
in the Webex integration and sign in again to grant that permission. The API
requires a Webex Calling Multi Tenant user; UCM and Dedicated Instance users
are not supported. It returns at most 20 records per type (placed, received,
missed), without pagination or call-duration data.

## Android toolchain and signing

The Android build targets Flutter 3.50.1 with Gradle 9.5.0, Android Gradle
Plugin 9.3.2, Kotlin 2.4.20 and JDK 17. Keep these versions compatible rather
than bypassing Flutter's dependency validation. The legacy Kotlin/AGP flags in
`android/gradle.properties` are intentional while dependencies migrate to AGP 9;
see [Flutter's migration guidance](https://docs.flutter.dev/release/breaking-changes/migrate-to-built-in-kotlin/for-app-developers).
AGP 9.3.2 also fixes the JDK 17 lint crash in 9.3.1; see the
[AGP release notes](https://developer.android.com/build/releases/agp-9-3-0-release-notes).

On Apple Silicon macOS with Homebrew:

```sh
brew install openjdk@17
brew install --cask android-commandlinetools
export JAVA_HOME="$(brew --prefix openjdk@17)/libexec/openjdk.jdk/Contents/Home"
export ANDROID_HOME="$(brew --prefix)/share/android-commandlinetools"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
sdkmanager --sdk_root="$ANDROID_HOME" --licenses
sdkmanager --sdk_root="$ANDROID_HOME" 'platform-tools' 'platforms;android-34' \
  'platforms;android-35' 'platforms;android-36' 'build-tools;36.0.0' \
  'ndk;28.2.13676358' 'cmake;3.22.1'
flutter doctor -v
make build-apk
```

Review and accept the SDK licenses when prompted. A platform-tools-only install
is not an Android SDK. `android/local.properties` contains machine-specific SDK
paths; do not copy paths from another developer's machine.

Release builds require the existing production keystore and an ignored
`android/key.properties` with `storeFile`, `storePassword`, `keyAlias` and
`keyPassword`. A relative `storeFile` is resolved from `android/app`. Do not
commit these credentials, replace the production key or use a debug key as a
release-signing fallback. For a development-only build, use
`flutter build apk --debug` instead; that APK is debug-signed and is not a
production release. Do not uninstall an existing app to work around a signing
mismatch: uninstalling removes its local account data.

### Smaller release APKs

Use `make build-apk` for direct APK distribution. A universal APK
contains multiple copies of Flutter and the app compiled for different CPUs.
`--split-per-abi` produces three complete, independently installable APKs in
`build/app/outputs/flutter-apk/`:

| APK | CPU architecture |
| --- | --- |
| `app-arm64-v8a-release.apk` | ARM 64-bit |
| `app-armeabi-v7a-release.apk` | ARM 32-bit |
| `app-x86_64-release.apk` | x86 64-bit |

Choose the APK matching the device. With an authorized device, check its
supported architectures using `adb -s DEVICE_SERIAL shell getprop ro.product.cpu.abilist`.
Do not install all three APKs together. A universal APK requires a separate
Flutter build without `--split-per-abi`; the result is larger. For Play Store delivery, use an app
bundle (`make build-aab`) so Play selects device-specific
components. See [Flutter's Android release guide](https://docs.flutter.dev/deployment/android).

Flutter already enables R8 code/resource shrinking and release tree shaking;
do not disable these or add broad keep rules just to silence a build failure.
See [Release builds](#release-builds) for symbol retention.

If Android says the package is invalid, collect the exact installer/Package
Manager error before changing the build. Check file integrity and ensure the
APK matches the device's Android version and CPU. An update must also be
compatible with the installed app's signing certificate and version code;
do not clear app data or uninstall it as a troubleshooting shortcut.

## Release builds

Run these targets from the project root after local setup. Each explicitly uses
release mode without running `clean` or upgrading dependencies first. They keep
the existing app identity, signing configuration and features; they do not enable
Dart name obfuscation or manually strip binaries.

| Command | Output |
| --- | --- |
| `make build-apk` | Separate Android APKs per ABI |
| `make build-aab` | Android app bundle for Play distribution |
| `make build-ios` | Unsigned iOS `.app` (`--no-codesign`), not an installable IPA |
| `make build-macos` | macOS application |
| `make build-linux` | Linux bundle; requires a Linux host |
| `make build-windows` | Windows application; requires a Windows host |
| `make build-web` | JavaScript web bundle without source maps |

Apple builds require macOS and the appropriate Apple toolchain. Distribution
signing, provisioning and packaging remain separate requirements. The recipes
require GNU Make and a POSIX shell with `awk`, `tr`, `date`, `mktemp` and `cp`;
on Windows, use an environment such as Git Bash with Make. These targets are not
evidence that every platform has been built or verified on this host.

`make build PLATFORM=...` accepts `android`/`apk`, `aab`/`appbundle`, `ios`,
`macos`, `linux`, `windows` and `web`. Override `FLUTTER` with an executable path,
`BUILD_ARGS` with additional Flutter build flags, or `RELEASE_ROOT` with a private
artifact directory:

```sh
make build-apk FLUTTER=/path/to/flutter
make build-web BUILD_ARGS=--wasm
```

`FLUTTER` is one executable path, not a command with arguments. `BUILD_ARGS` uses
shell argument syntax; quote individual arguments containing spaces. Keep extra
flags compatible with the target's release, output and symbol options.

Each invocation creates a fresh directory using the pubspec version, UTC time
and a random suffix:

```text
.artifacts/releases/<target>/<version>-<UTC timestamp>-XXXXXX/
```

Native builds place Dart debugging information in `symbols/` using
`--split-debug-info`. Android also copies that build's R8 `mapping.txt` to
`r8-mapping.txt`. Web builds put their bundle in `bundle/` using a unique
`--output`, so they do not overwrite a preview served from `build/web`.

Keep matching packages, Dart symbols and R8 mappings together in private backup
storage to diagnose optimized stack traces. Apple dSYM and Windows PDB files
also need private retention where produced; these targets do not archive them
automatically. Native packages remain in Flutter's standard build output paths,
so copy the matching package alongside its symbol archive before another build
overwrites it. `.artifacts/` is ignored by Git and outside `build/`, so
`flutter clean` does not remove it; keep any `RELEASE_ROOT` override private too.

Release packaging does not fix the browser OAuth security limitation: `.env`
is still bundled into web output. Never publish secrets or access tokens in it.

### GitHub release workflow

`.github/workflows/ci.yaml` tests pushes to `next` and `master`, then builds
Android, iOS, macOS, Linux, Windows and web independently. Successful builds
upload downloadable `dist-<platform>` workflow artifacts. Only a pushed `v*`
tag publishes a GitHub Release, after every platform succeeds. The tag must
match the version in `pubspec.yaml` without its `+build` suffix; a branch push
does not create a release or change an existing tag.

Package filenames are derived from the pubspec, not a hard-coded project name:
`<appName>-<version>-<platform>-<cpu>.<extension>`. For example,
`webexlite-0.2.0-android-arm64.apk` or
`webexlite-0.2.0-windows-x64.zip`. Android CPUs are `arm64`, `armv7` and `x64`;
Apple desktop bundles report their actual CPU (`universal` for both Apple
Silicon and Intel). Web uses `any`. Desktop archives include required runtime
libraries and assets, not just the executable. iOS ships an unsigned `.app`
archive requiring signing/provisioning, not an installable IPA; macOS builds
are not Developer ID signed or notarized.

The `next` branch and `v0.2.10` tag run source verification only on GitHub
and GitLab. The package matrix is disabled and GitLab has no Pages job for
these refs. Existing downloads and the hosted site are outside these jobs.

Android requires repository secrets `KEY` (base64 keystore) and `PROP`
(`android/key.properties`) for signing. Public GitHub packages and GitLab
Pages use only the optional `WEBEXLITE_PUBLIC_CLIENT_ID` variable. Their
bundled `CLIENT_SECRET` is empty and the packaged configuration is checked
before upload. Locally configured private builds continue to use their own
`.env`.

The existing sign-in and refresh flow requires a client secret. Public
packaging stays disabled until a verified authentication path supports both
sign-in and refresh while keeping the confidential credential out of app and
browser assets. GitHub publishes
with the workflow's scoped `GITHUB_TOKEN`. Separate seven-day diagnostics
contain build symbols only.

### Release tag check

Git does not activate tracked hooks on clone. In an independent checkout
without an existing hook setup, enable the release-tag check with
`git config --local core.hooksPath .github/hooks`. For one push, use
`git -c core.hooksPath=.github/hooks push <remote> <refspec>`. If the checkout
already runs hooks, keep its configuration and have its pre-push hook invoke
`.github/hooks/pre-push` with the same arguments and input.

Use the `version:` field in `pubspec.yaml` for both the display version and
build number. Increment its `+build` segment for a new build and use the
normal Flutter build command without version overrides. The hook derives
the expected tag from the exact outgoing commit's display version. For
`next`, it compares against the nearest reachable release tag in local Git
history. Fetch release tags and relevant history if none is reachable. To
advance the display version, create the matching tag on the new commit and
push the branch and tag together. A build-only increment keeps the existing
tag. Other branches, ordinary tags and deletions are unaffected.

## Tests

To run all tests:

```bash
flutter test
```

To run a specific test file:

```bash
flutter test test/widget_test.dart
```

## Project Structure

The core application logic and UI components are located in the `lib/` directory:

* `lib/main.dart`: The entry point of the application.
* `lib/app_shell.dart`: Defines the main application shell and navigation.
* `lib/init.dart`: Handles application initialization tasks.
* `lib/core/`: Contains core utilities, constants, and services.
* `lib/custom/`: Custom widgets and navigation components.
* `lib/screens/`: Individual feature screens (e.g., `home_page`, `messages_page`, `login_page`).
* `lib/storage/`: Data storage and persistence logic.

## Contributing

Contributions are welcome through pull requests and issues. The project is
licensed under [LICENSE](../LICENSE).
