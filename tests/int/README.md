# WebexLite live integration tests

Run from the checkout root with Flutter, Node 22+, npm, Python 3.9+, a local Chrome or Chromium executable, and the Webex Auth skill. The Flutter dependencies pinned in pubspec.lock must already be cached. The runner uses the checkout’s lib directory and Flutter tooling. It builds in system temp, uses a blank .env and a synthetic config.json, serves only on loopback, and deletes its workspace on exit. Playwright is pinned in this directory. Chrome is detected at the usual macOS path or can be selected with WEBEX_CHROME_PATH.

Read-only commands:

```sh
bash tests/int/run-live-search.sh
WEBEX_LIVE_SEARCH=1 bash tests/int/run-live-search.sh
WEBEX_LIVE_READ=1 bash tests/int/run-live-search.sh
WEBEX_LIVE_SEARCH=1 WEBEX_LIVE_READ=1 bash tests/int/run-live-search.sh
(cd tests/int && python3 -B -m unittest -v test_disposable_message)
```

The first command skips without building or accessing Webex. If the Webex Auth skill is outside the usual sibling dots checkout, set WEBEX_AUTH_SKILL_DIR to the directory containing scripts/webex.py. Use the skill's auth status command locally to check that saved access is valid. The proxy reads the saved access token through the skill's token store and never refreshes or changes it.

## Optional disposable messaging test

Run only with a separate disposable user’s existing 0600 Webex Auth file store in its own home directory, an explicit expected person ID, and an explicit disposable room ID. The room must be a locked group space named **WebexLite disposable integration**, with the verified test user as its sole member. The owner’s default Keychain is excluded from this mode. Set these inputs in the test environment, then run:

```sh
WEBEX_LIVE_MUTATIONS=1 bash tests/int/run-live-search.sh
```

Required inputs are WEBEX_DISPOSABLE_AUTH_HOME (root containing .config/webex-skills/tokens.json), WEBEX_DISPOSABLE_PERSON_ID, and WEBEX_DISPOSABLE_ROOM_ID. The proxy verifies the saved identity, room title/type/lock and complete membership before it opens the browser and rechecks before accepting exactly one generated text marker. The real composer sends it. The real SDK deletes it through a test control that only accepts the server-confirmed ID from that run. The Node cleanup path can delete only that confirmed ID; a truncated create reply or forcibly terminated runner can leave the test message in the disposable space. The normal conversation delete menu and its resulting list state are covered separately by Flutter fixtures where available.

## What the browser run proves

The Flutter entry point mounts the production HomePage, blocs and account-owned SDK transport with empty local account state. It skips normal sign-in, inbox startup, realtime and background refresh. Each test uses a fresh browser context, blocks service workers and unrelated requests, and uses a private proxy capability. The proxy keeps the real token in memory, restricts upstream requests to HTTPS Webex, never follows redirects, and forwards raw response bodies to the app. The browser receives a synthetic bearer. Logs are limited to static UI outcomes, endpoint names, HTTP statuses and numeric counts. The runner records no screenshots, traces, HAR files, room identifiers or account contents.

The proxy injects localhost CORS headers and exposes Link. A pass proves Webex responded and the app could consume the response through this harness. It does not establish direct cross-origin preflight, deployed-origin headers, installed app behavior or native browser/transport differences. Search checks the exact phrase **Webex space for**, verifies zero remote calls from typing, and exercises Load more across available pages. A matching result is not an assertion. The saved account must have at least one readable room for message-search coverage. The proxy caps each browser flow at 12 live requests. Teams and meeting pagination depend on the account’s Link responses. When Webex explicitly denies optional workspace features and the UI surfaces the denial, those tests report an account capability skip.

## Fixture-driven live checks

```sh
WEBEX_LIVE_FIXTURES=1 bash tests/int/run-live-search.sh
WEBEX_LIVE_FIXTURES=1 WEBEX_LIVE_FIXTURE_CASES=room-details,history bash tests/int/run-live-search.sh
WEBEX_LIVE_UPDATES=1 bash tests/int/run-live-search.sh
(cd tests/int && python3 -B -m unittest -v test_fixture_scope test_disposable_message)
```

Provide fixture values through the test process environment from outside this checkout. Use the `WEBEX_FIXTURE_` prefix for the input names in the matrix. For per-case overrides, insert the uppercase case name with underscores, for example `WEBEX_FIXTURE_ROOM_DETAILS_ROOM_ID`. The optional case list is comma-separated. Use dedicated read fixtures and harmless, distinctive, plain-text markers. A case with a missing input skips before it starts Webex or the browser. The signed-in Profile case uses only `/people/me` and requires no fixture identifier.

- For `history`, place the expected marker in a root message on the newest history page so it is visible before expanding a thread. For `exact-message`, provide the live message ID and its rendered text. For a reply, also provide its root as PARENT_ID. For `thread`, provide a root ID and an existing reply ID. The marker is the reply text. The browser revalidates that exact reply using production navigation before opening its thread, and follows the reply cursor when one is offered.
- For `memberships`, use the expected participant's display name as TEXT, among the first 50 roster suggestions. For `meeting-details`, use a scheduled meeting with a start time. For `group-status` and `direct-presence`, use the corresponding group or direct fixture room. The direct case also needs the expected peer ID, so other people cannot be looked up.
- For `notification-rest`, use an existing incoming fixture message and its sender ID. The case injects a notification hint and verifies through live REST before using a test-only delivery sink. `rest-poll` also requires `WEBEX_LIVE_REST_POLL=1` and a dedicated read account whose Rooms response contains only the fixture room. Arrange the exact TEXT from the configured sender after the runner says REST polling started. The test itself never sends or posts a real notification.
- For `attachment`, use the ID of a harmless fixture attachment that supports a direct Webex HEAD response. The case does not download content or follow signed storage redirects. The update case checks the exact public GitHub release API without Webex credentials, package downloads, or handoff.
- For thread reply, set `WEBEX_LIVE_THREAD_REPLY=1` with the same locked single-member disposable room and isolated auth home required by the plain message case. Also supply `WEBEX_DISPOSABLE_PARENT_ID` for a root owned by that user in the verified room. The test revalidates that root before sending and its cleanup is restricted to the newly confirmed reply.

## Coverage matrix

| Case | Live boundary and assertion | Latest verification |
|---|---|---|
| Global search | Exact phrase; real Rooms, People and per-room Messages pages, SDK parsing, UI paging state | **Implemented and run, fails** on the second Load more after HTTP 200. |
| Inbox refresh | Rooms list and UI settles | **Implemented and run, passes.** Full inbox scroll pagination is covered by host fixtures. |
| Teams tab | Scoped Teams requests and successful or denied UI state | **Implemented and run, capability skip.** HTTP 403 and visible denial. |
| Meetings tab | Date-window list, server Link pages and settled UI | **Implemented and run, passes** with two HTTP 200 pages. |
| Calls tab | Recent Calling history and successful or denied UI state | **Implemented and run, capability skip.** HTTP 403 and visible denial. |
| Self profile | Production Profile opens with the saved identity and decodes People/me | **Implemented and run, passes** with HTTP 200. |
| Person profile | PERSON_EMAIL; exact People filter and matching address in Profile UI | **Implemented and skipped**, fixture absent. |
| Room details | ROOM_ID; real Profile page renders exact room | **Implemented and skipped**, fixture absent. |
| Group status | ROOM_ID; generated room-detail/announcement path | **Implemented and skipped**, fixture absent. |
| Direct presence | ROOM_ID, PEER_ID; People/me plus generated Memberships and exact peer details | **Implemented and skipped**, fixture absent. |
| Room history and scoped search | ROOM_ID, TEXT; production Messages page, history request, UI conversation search and seeded match | **Implemented and skipped**, fixture absent. Older timeline scroll is host-tested. |
| Exact message | ROOM_ID, MESSAGE_ID, TEXT and PARENT_ID when targeting a reply; production context navigation revalidates exact message and renders its text | **Implemented and skipped**, fixture absent. |
| Thread read | ROOM_ID, MESSAGE_ID, PARENT_ID, TEXT; revalidate reply, open real thread and page replies when offered | **Implemented and skipped**, fixture absent. |
| Memberships mention picker | ROOM_ID, TEXT; real composer opens mention UI and loads the scoped roster without sending | **Implemented and skipped**, fixture absent. |
| Meeting details | MEETING_ID; production details UI renders schedule fields | **Implemented and skipped**, fixture absent. |
| Recovery history reads | ROOM_ID; production generated recovery reader and optional next page, with no restore or write | **Implemented and skipped**, fixture absent. |
| REST notification verification | ROOM_ID, MESSAGE_ID, SENDER_ID, TEXT; real REST verification after a test hint, test-only delivery sink | **Implemented and skipped**, fixture absent. |
| Scheduled REST fallback | ROOM_ID, SENDER_ID, TEXT and separate poll opt-in; guarded single-room account and new incoming fixture, no native delivery | **Implemented and skipped**, fixtures and poll opt-in absent. |
| Attachment metadata | CONTENT_ID; production client and direct HEAD only | **Implemented and skipped**, fixture absent. |
| Update metadata | Exact public GitHub metadata endpoint and production update UI | **Implemented and run, capability skip.** HTTP 403 and visible retry state. |
| Disposable send/delete | Real composer, one authorized new message, real SDK delete and scoped cleanup | **Implemented and skipped**, mutation disabled. |
| Disposable thread reply/delete | Owned fixture parent, real threaded composer, delete only the newly confirmed reply | **Implemented and skipped**, mutation disabled. |

### Remaining live coverage

| Missing live path | Constraint and test needed |
|---|---|
| OAuth/App Login, refresh, switch, session import | Loopback harness uses a saved token without writing credentials. Use a separate registered integration and disposable identity to exercise browser/native callbacks, token refresh, account fencing and sandboxed import. |
| Mercury registration, transport and background OS delivery | The saved REST grant is insufficient to establish Mercury authority. Run a permitted realtime identity with a dedicated sender/receiver and browser or native notification permissions. Current REST cases stop at the test sink. |
| Account-fenced room status UI, exact Person-to-direct-chat selection and unread notification taps | This suite mounts feature routes, without a persistent account coordinator or realtime delivery. Add a disposable account workspace with an exact known direct conversation, and route a fixture selection/tap to it. |
| Inbox paging gestures and older conversation timeline | The suite verifies server paging in search, Meetings and the fixture thread/recovery routes. Seed a sufficiently large dedicated room/inbox and assert UI scrolling loads the expected older item via a real cursor. |
| Meeting join and reminder delivery | External collaboration and native notifications need an authorized test meeting, caller and installed test device. Check handoff and local reminder delivery there. |
| Attachment body, signed redirects and download handoff | Requires an approved non-sensitive file and explicit redirect hosts. Assert full preview/download after real redirect validation on browser/native, with no bearer on storage hosts. |
| Full conversation delete menu | Guarded cases use the real composer and deletion SDK. Exercise the message menu and timeline removal from a disposable account workspace. |
| Storage restore and update installation | Recovery exercises live reads and metadata exercises the release lookup only. Full restore requires a disposable storage profile and an approved import; update handoff requires an independently authorized package and target. |

Local-only settings and the static AI page have no API requests. No installed device or direct deployed-browser CORS is verified by this suite.

## Host-side contract checks

These run the repository’s existing Flutter tests with synthetic data and platform doubles. The corresponding files and their fixture imports were copied to a temporary build for verification.

```sh
flutter test --no-pub --reporter expanded test/{global_search_test,rooms_pagination_test,meetings_pull_to_refresh_test,calls_pull_to_refresh_test,webex_teams_api_test,room_details_status_test,message_threads_test,message_attachments_test,account_login_gateway_test,rest_notification_fallback_test,recovery_online_reader_test,app_update_controller_test}.dart
```

## Verification on next at cb64025 (0.2.16+2057)

```sh
WEBEX_LIVE_SEARCH=1 WEBEX_LIVE_READ=1 WEBEX_LIVE_FIXTURES=1 WEBEX_LIVE_UPDATES=1 bash tests/int/run-live-search.sh
```

The run finished with **3 passed, 1 failed, and 18 skipped**. Inbox refresh, two Meetings pages, and the signed-in Profile passed. Search reached live Webex and reproduced the failure on the second Load more. The first Load more settled with zero results after HTTP 200 from Rooms, People, and two Messages requests. The second showed Try again after HTTP 200 from the next Rooms page and two Messages requests. The earlier authenticated diagnosis traced this to generated message-page deserialization. Teams, Calls and public update metadata each returned HTTP 403 and displayed their failure states. The remaining cases skipped before making live requests because the fixture or mode was absent.

The baseline's twelve host Flutter fixture files passed 251 tests. The current Python guard run passed 14 tests, including rejecting another room or sender, limiting recovery page sizes, and allowing a threaded write only for an owned disposable parent with cleanup restricted to the new reply. Neither live mutation case was enabled.

A separate browser smoke replay with synthetic responses passed all 13 fixture-gated read-only flows. This exercised the actual Flutter surfaces, fixture allowlists and response parsers without a live account. The matrix above still records those cases as skipped for live verification.
