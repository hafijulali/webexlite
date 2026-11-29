# Transfer an Android session with ADB

Use this developer workflow to copy an existing WebexLite session from a
signed-in Android source to a signed-out Android destination. ADB stages files;
the app asks for approval and verifies the account with Webex. There is no menu,
gesture or persistent unlock for session transfer.

These instructions describe the implementation and automated-test workflow;
the end-to-end commands have not been verified on an authorized physical device.

## Before you start

- Install Android SDK Platform Tools so `adb` is available on your Mac.
- Install and launch WebexLite at least once on both devices. Keep the source
  signed in and the destination signed out. Do not clear app data on the source.
- Enable USB debugging, connect each device, unlock it and accept its computer
  authorization dialog. See [Android's ADB setup instructions](https://developer.android.com/tools/adb#Enabling).
- Both builds must use the same `CLIENT_ID` and matching `CLIENT_SECRET`
  configuration. Know the secret for entry in the app, not in a shell command.
- Both devices need network access to Webex for account verification. Choose a
  separate strong file password, different from the client secret, with at least
  12 characters (maximum 1,024). Keep it outside shell history and logs.

Run the following in macOS zsh. Replace the two serial placeholders with values
from the first command, even if only one device is connected at a time:

```sh
adb devices -l
SOURCE='REPLACE_WITH_SOURCE_SERIAL'
DEST='REPLACE_WITH_DESTINATION_SERIAL'
```

Proceed only when each connected target has state `device`, not `unauthorized`
or `offline`. Every command below uses `-s` to avoid selecting the wrong device.

## Locate the staging directory

The Android application ID is `dev.hafijul.webexlite`; its launch component is
`dev.hafijul.webexlite/.MainActivity`. The app uses the Android directory returned
by `getExternalStorageDirectory()`, normally:

```text
/sdcard/Android/data/dev.hafijul.webexlite/files
```

Launch the installed app first, then verify the directory on each device:

```sh
adb -s "$SOURCE" shell am start -n dev.hafijul.webexlite/.MainActivity
adb -s "$SOURCE" shell ls -ld /sdcard/Android/data/dev.hafijul.webexlite/files
adb -s "$DEST" shell am start -n dev.hafijul.webexlite/.MainActivity
adb -s "$DEST" shell ls -ld /sdcard/Android/data/dev.hafijul.webexlite/files
```

If the directory is missing or inaccessible, stop and resolve the installed
package, Android user/profile or device-storage permissions. Do not assume a
successful launch proves the path is accessible. The commands below use this
normal path; adjust it only after confirming the actual app external-files path.
This file-trigger workflow is Android-only.

Use one transfer at a time. Do not push, replace, rename or delete staging files
while the app is verifying, exporting or importing. Snapshot comparisons protect
against files replaced before a check; filesystem checks and cleanup are not an
atomic transaction against a concurrent ADB writer.

## Export from the signed-in source

1. Check staging files before writing anything:

   ```sh
   adb -s "$SOURCE" shell ls -la /sdcard/Android/data/dev.hafijul.webexlite/files
   ```

   If `session-export.webexsession` already exists, the app will not overwrite it.
   Retrieve and verify that existing artifact using step 4, then explicitly
   remove only that device artifact using step 5 before requesting another
   export. If a request already exists, finish or review that pending request
   before replacing it.

2. Create a local request in a private temporary directory and push it. The
   request must contain exactly `{"version":1,"action":"export"}`: no tokens,
   secret or password belong in it.

   ```sh
   TRANSFER_DIR="$(mktemp -d "${TMPDIR:-/tmp}/webexlite-session.XXXXXX")"
   printf '%s' '{"version":1,"action":"export"}' > "$TRANSFER_DIR/session-export.request.json"
   adb -s "$SOURCE" push "$TRANSFER_DIR/session-export.request.json" /sdcard/Android/data/dev.hafijul.webexlite/files/session-export.request.json
   ```

3. Bring the app back to the foreground. It checks staging files on launch and
   resume. A deterministic restart is:

   ```sh
   adb -s "$SOURCE" shell am force-stop dev.hafijul.webexlite
   adb -s "$SOURCE" shell am start -n dev.hafijul.webexlite/.MainActivity
   ```

   Force-stop does not clear persisted credentials or sign the source out. In
   **ADB session export request**, enter the build's **Client secret**, the
   separate **File password**, and **Confirm file password**. Select **Export
   encrypted file**. The app verifies the session through an isolated Webex
   client, writes `session-export.webexsession` without overwriting an existing
   file, and consumes the unchanged request after successful writing. Wait for
   **Encrypted session saved** before continuing. Closing or failing the prompt
   does not complete the request; it can appear again on a later launch/resume.

4. Pull the encrypted artifact and check its byte count and SHA-256 against the
   source. If retrieving an earlier artifact without step 2, create
   `TRANSFER_DIR` with the `mktemp -d` command above first.

   ```sh
   adb -s "$SOURCE" pull /sdcard/Android/data/dev.hafijul.webexlite/files/session-export.webexsession "$TRANSFER_DIR/session-export.webexsession"
   adb -s "$SOURCE" shell wc -c /sdcard/Android/data/dev.hafijul.webexlite/files/session-export.webexsession
   wc -c < "$TRANSFER_DIR/session-export.webexsession"
   adb -s "$SOURCE" shell sha256sum /sdcard/Android/data/dev.hafijul.webexlite/files/session-export.webexsession
   shasum -a 256 "$TRANSFER_DIR/session-export.webexsession"
   ```

   Compare the counts and hash values, ignoring filenames. Counts must match,
   be greater than zero and be no more than 65,536 bytes; hashes must match.
   A matching hash checks transfer integrity, not whether Webex will accept the
   session. If any command fails or values differ, keep the device artifact and
   resolve the problem before deleting anything.

5. Only after confirming the local copy, explicitly remove the one export
   artifact from the source device:

   ```sh
   adb -s "$SOURCE" shell rm -f /sdcard/Android/data/dev.hafijul.webexlite/files/session-export.webexsession
   adb -s "$SOURCE" shell ls -la /sdcard/Android/data/dev.hafijul.webexlite/files
   ```

   Do not delete the directory or app data. Keep the local encrypted file in a
   deliberate protected location if it is needed later; a temporary directory
   is not a durable backup. Do not delete your only verified copy prematurely.

## Import into the signed-out destination

1. Leave the destination at its sign-in screen. Inspect the directory and do not
   overwrite an existing `session-import.webexsession` without first reviewing
   that pending import. Then stage the verified encrypted file:

   ```sh
   adb -s "$DEST" shell ls -la /sdcard/Android/data/dev.hafijul.webexlite/files
   adb -s "$DEST" push "$TRANSFER_DIR/session-export.webexsession" /sdcard/Android/data/dev.hafijul.webexlite/files/session-import.webexsession
   adb -s "$DEST" shell am force-stop dev.hafijul.webexlite
   adb -s "$DEST" shell am start -n dev.hafijul.webexlite/.MainActivity
   ```

2. In **ADB staged session import**, enter the destination build's **Client
   secret** and the export's **File password**, then select **Verify session**.
   No plaintext credentials or passwords should be passed through ADB.

3. Check the account name/email verified by Webex. Select **Import this account**
   only if it is the intended account. Verification alone does not activate it.
   Confirmation expires after five minutes; verify again if needed.

4. After successful persistence, the app deletes the staged import only if its
   contents match the snapshot at the cleanup check. Check the signed-in account
   and staging directory:

   ```sh
   adb -s "$DEST" shell ls -la /sdcard/Android/data/dev.hafijul.webexlite/files
   ```

   Canceling, a wrong password, verification failure or saving failure keeps the
   staged file. A replacement detected by the cleanup check is also retained.
   Do not modify the file during cleanup. If the app says it
   imported successfully but could not remove the file, inspect that remaining
   file before deciding how to handle it; do not blindly delete a replacement.

## Troubleshooting

- **`unauthorized`:** Unlock the device and approve USB debugging for this Mac.
  Reconnect if the prompt is absent, then rerun `adb devices -l`. Authorization
  is required before any device-side path or end-to-end transfer can be checked.
- **No prompt:** Confirm the source is signed in for export or the destination
  is signed out for import; filenames and request JSON must match exactly. Check
  the directory listing, then restart or background/resume the app. Malformed or
  inaccessible staging files are ignored so ordinary sign-in still works.
- **Export cannot finish safely:** Look for an existing export or a changed
  request. Preserve any output until you have pulled and checked it. A failed
  write can leave an artifact; its existence alone is not proof of success.
- **Could not verify:** Check the password, build configuration and network.
  Empty/oversized files, symlinks and non-regular files are rejected. Transfer
  files are limited to 64 KiB; export requests are limited to 256 bytes. Expired
  or revoked sessions may require normal Webex sign-in rather than transfer.
- **Device lacks `sha256sum`:** Keep the device artifact. Use a trusted Android
  hashing tool or pull a second local copy under a different name and compare
  local SHA-256 values before deciding that retrieval is complete.

## Security and limits

The export contains an account grant: access/refresh credentials, client/account
identifiers and timestamps are encrypted with AES-256-GCM, a random salt/nonce
and PBKDF2-HMAC-SHA256 (600,000 iterations). It does not include the client secret,
file password, messages or arbitrary app settings. Anyone with both the file and
password can access the account. Never commit the file, post it in chat, log its
contents or send it together with the password. Keep or delete local copies
deliberately after the transfer.

The client-secret prompt is a local convenience gate, not proof of developer
identity: bundled secrets can be extracted. The independent password protects
the file. Copying a session does not create an independent Webex grant; refresh
rotation, expiry or revocation can affect the source and destination. Verification
may refresh credentials using an isolated client without replacing the source's
live local session, but provider-side grant changes still apply. This workflow
does not bypass Webex SSO or organizational policy and does not encrypt the
app's existing unencrypted local Hive credential storage.
