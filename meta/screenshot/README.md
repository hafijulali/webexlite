# WebexLite screenshot references

The app widgets were captured from local revision `a6886ce25535e1d42eaead6aa6d22e22f31bd7d3`, which includes the restored conversation overflow menu and the Messages Settings gear. The published `next` base was `458241dbe64a33d35c4cd24ee5132ee5d501a89e`. Use the viewport and capture type closest to the change under review.

The current global search references were rendered from `af5f6fcb9a3644409cfb7e51a1e5a00bbb6fe5b5` with the approved search UI changes. The synthetic Flutter widget fixtures use 390 × 900 and 1129 × 900 logical pixels. The older Web no-results capture predates these changes.

All account names, messages, meetings, logs, and recovery data in these images are synthetic or from a fresh test installation. Native fixture builds and browser fixtures render the app's widgets with temporary data and fake services. Browser sign-in uses the normal app build in a fresh profile. Android sign-in and recovery with the `-emulator` suffix use the signed v0.2.11 build 4037 on a disposable emulator. Other Android app captures use the debug fixture on the same emulator. Flutter widget renders may show test typography or debug banners.

## Platform coverage

| Platform | Reference folder and capture type | Viewport |
| --- | --- | --- |
| macOS | [Native macOS fixture](macos/) and [shared desktop widget renders](flutter-desktop/) | 1280 × 800 logical content. Native PNGs include the window title bar at 1280 × 832 |
| Windows | [Flutter Windows target](windows/) and [shared desktop widget renders](flutter-desktop/). No local Windows runner | 1440 × 900 target-platform tests |
| Linux | [Flutter Linux target](linux/) and [shared desktop widget renders](flutter-desktop/). No local graphical Linux runner | 1440 × 900 target-platform tests |
| Android | [Android 15 emulator and recovery widgets](android/), plus [shared compact widget renders](flutter-mobile/) | Pixel 7 emulator, 1080 × 2400 at 420 dpi, exported at 960 × 2133. Recovery widgets use 800 × 600, 650 × 1100, 700 × 1400, or 900 × 1200 |
| iOS | [Flutter iOS target](ios/) and [shared compact widget renders](flutter-mobile/). The simulator build succeeded and installation stalled | 390 × 900 target-platform tests |
| Web | [Browser](web/) in isolated Chromium and [shared widget renders](flutter-desktop/) for fixture-only states | 1129 × 1027 CSS pixels |

Shared desktop widget captures use 800 × 600, 1200 × 900, or 1440 × 900 logical pixels. Compact widget captures use 320 × 640, 320 × 700, 320 × 720, 390 × 844, 390 × 850, or 390 × 900. Every widget PNG records one image pixel per logical pixel. The Windows, Linux, and iOS targets use Flutter's platform override on macOS. The Windows test uses Roboto in place of Segoe UI.

## Screen index

| Screen or state | Reference |
| --- | --- |
| Signed out, account chooser, and Accounts | [Web sign-in](web/sign-in-dark.png), [macOS sign-in](macos/sign-in.png), [Android sign-in](android/sign-in.png), [pending sign-in](flutter-desktop/sign-in-pending.png), [account chooser](flutter-desktop/account-chooser.png), [Accounts](flutter-desktop/accounts.png), [account actions](flutter-desktop/account-actions.png) |
| Messages list, Favorites and unread empty states, room actions | [macOS All](macos/chats-list.png), [Web All](web/chats-list.png), [Web Favorites empty](web/chats-favorites-empty.png), [Web room menu](web/chat-list-menu.png), [Android All](android/chats-list.png), [Android Unread empty](android/unread-empty.png) |
| Favorite added | [Conversation overflow](flutter-mobile/favorite-added-conversation.png), [chat-list context menu and wrapped title](flutter-mobile/favorite-added-chat-list.png). Synthetic Flutter widget captures at 390 × 900. |
| Conversation view, composer, unread marker, rich text, attachments and identity warning | [Web thread](web/chat-thread.png), [compact dark](flutter-mobile/chat-thread-dark.png), [unread marker](flutter-mobile/chat-unread-divider.png), [rich message](flutter-mobile/rich-message.png), [attachments](flutter-desktop/conversation-attachments.png), [identity warning](flutter-desktop/conversation-identity-unavailable.png) |
| Restored conversation overflow and room details | [macOS menu](macos/conversation-menu.png), [Web menu](web/conversation-menu.png), [Android menu](android/conversation-menu.png), [compact widget menu](flutter-mobile/conversation-menu.png), [macOS room details](macos/room-details.png), [Web room details](web/room-details.png), [Android room details](android/room-details.png) |
| Global search, conversation search, and replies | [Compact search results](flutter-mobile/global-search-results.png), [wide search results](flutter-desktop/global-search-results.png), [wide no matches](flutter-desktop/global-search-empty.png), [conversation search](flutter-desktop/conversation-search.png), [message context](flutter-desktop/conversation-search-context.png), [thread reply](flutter-desktop/thread-reply.png) |
| Calls | [Web empty](web/calls-empty.png), [Android empty](android/calls-empty.png), [compact call history](flutter-mobile/calls.png) |
| Meetings and meeting details | [Web Meetings](web/meetings.png), [Web details](web/meeting-details.png), [Android Meetings](android/meetings.png), [Android details](android/meeting-details.png), [empty Today](flutter-desktop/meetings-empty.png) |
| Teams, empty membership and cached data after a refresh failure | [Web Teams](web/teams.png), [Web offline](web/teams-offline.png), [Android Teams](android/teams.png), [compact empty](flutter-mobile/teams-empty.png), [compact cached rows](flutter-mobile/teams-offline-cache.png) |
| Settings selector alignment | [Wide 1129 × 1027](flutter-desktop/settings-wide.png), [compact 390 × 900](flutter-mobile/settings-compact.png), [320 px at 200% text](flutter-mobile/settings-large-text.png), [Chat notifications menu](flutter-mobile/settings-chat-notifications-menu.png). Synthetic Flutter widget renders. |
| Settings, blocked list, and About/updates | [Web Settings](web/settings.png), [Web blocked list](web/blocked-list.png), [Web About](web/about-updates.png), [macOS About](macos/about-updates.png), [Android Settings](android/settings.png), [Android local data](android/settings-local-data.png), [Android About](android/about-updates.png), [compact enlarged text](flutter-mobile/settings-accessibility.png) |
| Backup import, export, and log viewer | [Import replacement confirmation](flutter-desktop/import-confirmation.png), [Web export options](web/export-options.png), [Android export options](android/export-options.png), [log viewer](flutter-desktop/log-viewer.png) |
| Android recovery in the emulator | [Recovery home](android/recovery-emulator.png), [storage](android/recovery-storage-emulator.png), [settings repair](android/recovery-settings-repair-emulator.png), [export](android/recovery-export-emulator.png), [read-only online](android/recovery-online-sign-in-emulator.png) |
| Startup failure and recovery widget fixtures | [Startup failure](flutter-desktop/startup-failure-android.png), [reset confirmation](flutter-desktop/startup-reset-confirmation-android.png), [protected store failure](android/recovery-protected-store.png), [cleanup confirmation](android/recovery-cleanup-confirmation.png), [import](android/recovery-import-confirmation.png), [configured read-only sign-in](android/recovery-online-sign-in.png), [spaces](android/recovery-online-spaces.png), [read-only conversation](android/recovery-online-chat.png) |

## Coverage gaps

Windows and Linux use widget references because this Mac had no native runner for either platform. The iOS fixture built successfully, but installation on the disposable iPhone 17 simulator stalled and a second simulator stalled while booting.

The account chooser, account actions, populated call history, and import replacement confirmation use Flutter fixtures. The Android build opens the read-only online page but requires a separately configured integration for sign-in, so the authenticated read-only states also use fixtures. OS file pickers, notification permission prompts, real OAuth, and update installation handoffs were outside the capture setup. All mobile captures came from the emulator or Flutter widget tests.
