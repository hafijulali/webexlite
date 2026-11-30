# Multi-account support

## Scope and behavior

WebexLite saves multiple Webex accounts but connects only the selected account.
Inactive accounts retain their credentials and local data. They do not run
Mercury, background synchronization, REST polling, notification checks, or
scheduled token refresh. Their unread counts are cached, not live.

Account switching does not sign out either account. Adding an account signs in
through Webex, verifies the resulting identity, saves the account, and selects
it. A canceled or failed additional sign-in leaves the previous account selected.

Settings gains an **Accounts** page showing each saved account's display name,
email, selection state, and whether sign-in is required. It provides **Add
account**, account selection, and **Sign out this account**. Starting the app
restores the last selected account; if none is selected, show the account chooser
with an option to add an account. Signing out never silently selects another
account.

## Storage

The global Hive box `accounts` is the sole persistent owner of credentials.
Records are keyed by an immutable, randomly generated UUIDv4.

| Field | Meaning |
| --- | --- |
| `schemaVersion` | Account-record format version, initially `1`. |
| `uid` | Internal WebexLite UID; equals the Hive record key. |
| `webexEnvironment` | Webex deployment identity; initially the public Webex environment. |
| `userId` | Person ID verified using the candidate token and `/v1/people/me`. |
| `userEmail` | Email returned by Webex, or null if unavailable; mutable display metadata, not an identity key. |
| `displayName` | Optional name returned by Webex. |
| `token` | Full stored token: `accessToken`, `refreshToken`, and absolute `expiresIn`, matching the existing token serializer; null after local sign-out. |
| `credentialRevision` | Increasing revision used to reject superseded credential writes. |
| `authState` | `signedIn`, `verificationRequired`, or `signInRequired`; only `signedIn` can open account content. |

Do not infer account identity from an email, token string, internal UID supplied
by an archive, or an unverified cached profile. Deduplicate by verified
`(webexEnvironment, userId)`. Reauthentication updates that account's credentials
and metadata without changing its UID.

Global settings contain one active-selection record,
`accountState = {schemaVersion: 1, activeUid: uid-or-null,
selectionRevision: integer, catalogRevision: integer}`.
Updating this map is one Hive write. Do not maintain a second writable token in
global settings after migration. Selection changes advance `selectionRevision`;
every catalog mutation, including inactive-account credential updates, advances
`catalogRevision`. Repository writes are serialized and journaled across the
account-row and metadata writes. Startup completes or rolls back an interrupted
catalog operation before exposing its records; Hive is not assumed to provide a
transaction across boxes.

Every account-derived store is namespaced using the internal UID with hyphens
removed: `acct_<32 lowercase hexadecimal characters>_<logical name>`. This
preserves the backup codec's restricted box-name alphabet. Derive and validate
names in one storage component; never accept arbitrary archive paths or box names.

Namespaces include current-user data, rooms, messages and thread replies,
people, meetings, calls, favorites, blocked entries, search history, unread/read
state, chat Markdown preferences, drafts where stored, and attachment/image
caches. Device-wide preferences such as theme and font size remain global.

## Components

- **AccountRepository:** validates records; deduplicates verified identities;
  serializes account writes and per-account refresh; enforces credential revisions.
- **AccountStorage:** opens only catalog-derived account namespaces and exposes
  separate account preferences and device preferences.
- **AccountCoordinator:** owns the selected account and serializes switching,
  sign-in activation, local sign-out, migration, and backup restoration.
- **AccountContext:** immutable `uid`, session epoch, API client, and scoped box
  handles passed to account consumers. An old asynchronous operation must not
  look up the newly selected account's global database after an `await`.
- **OAuthCoordinator:** receives callbacks at application root, including while
  another account is selected and after browser redirect/reload.
- **Accounts page:** presents repository state and invokes coordinator actions;
  it does not write tokens or active-selection settings directly.

Retain the existing API methods. Account selection is an application concern,
not a change to the Webex REST API contract.

## Add account and reauthenticate

1. Persist one OAuth attempt with a unique attempt ID, random state, PKCE values,
   creation time, purpose, previous selected UID, and an optional reauthentication
   target UID. Do not put credentials or account metadata into the OAuth state.
2. Complete the existing Webex authorization flow. Consume the matching callback
   once, retaining attempt ownership through exchange, verification, and saving.
3. Use a short-lived, REST-only candidate client to verify `/v1/people/me`.
   Candidate verification must not start Mercury or change the live account.
4. Recheck attempt ownership. Upsert the verified identity, preserving an existing
   UID on duplicate sign-in. Reauthentication of a specified account must return
   that same verified identity; otherwise reject it without replacing credentials.
5. Select the saved account through the normal switching protocol. Selection
   failure leaves it saved and restores the previous selection.

Canceling the attempt, switching accounts, starting a newer attempt, or beginning
a backup restore invalidates its activation authority. A late exchange/callback
cannot activate or recreate a canceled account. State, redirect, expiry, and
one-time-code checks remain required. Always clear OAuth response parameters
from the browser URL, including when a different account remains selected.

Browser SSO can return an already-authorized Webex identity. Treat that as a
duplicate account rather than manufacturing a second local account or clearing
the browser's global Webex session. Do not assume provider account-picker
parameters work with the existing authorization flow without verification.

## Switching protocol

Only one account transition runs at a time. The UI shows a transition state and
prevents duplicate switch/sign-out/restore operations.

1. Read the target account, validate its identity binding, refresh its token if
   required, and prepare its namespaces using isolated REST/storage operations.
   An offline target that remains locally signed in, does not need token refresh,
   and has usable bound cached data can be selected without network access. If
   required refresh cannot complete, keep the current selection rather than
   constructing a live client with expired credentials. Known-invalid or
   signed-out credentials require reauthentication. Historical
   `verificationRequired` entries with saved credentials are promoted locally
   without an online identity preflight. Authentication failures mark only that
   target as needing sign-in.
2. Enter the transition gate, advance the session epoch, and invalidate pending
   OAuth activation. Remove the complete old Navigator/BLoC subtree and await
   actual disposal, not merely a loading overlay.
3. Stop old Mercury, polling, background sync, unread work, and notification
   delivery/actions. Switching must pass through session teardown: the current
   service implementation reuses its client for non-null token updates.
4. Recheck operation ownership, target existence, and its latest credential
   revision. Persist `accountState` only after the target record and required
   storage are durable. Construct a fresh API and AccountContext from the latest
   canonical credentials, then remount the selected account.
5. Reconcile the final persisted selection and credential revision before
   releasing the transition gate. Changes after release follow the normal
   selected-account event path.

After teardown, rollback rebuilds the previous account with a fresh client and
context; it never reuses disposed UI or a stopped API. If persistence/rollback
fails, show the account chooser instead of exposing a mismatched account.
Startup validates the durable active pointer and ignores incomplete staged
operations. Opening cached content while offline does not count as successful
authentication or trigger network work with known-invalid credentials.

## Late work, refresh, and notifications

Every account-affecting asynchronous action captures its owning UID, epoch,
client, and storage handles. Before updating live UI or issuing follow-up work,
it verifies that the selected context still matches. Audit all cache writers,
including the profile page, sender lookup, attachments, search, and thread replies.

Token refresh additionally captures its owning credential revision and is
single-flight per account. Persist a replacement token only to that still-existing
account under a serialized revision check. A refresh already in flight during a
switch may finish saving credentials for its original, now-inactive account; it
must not reconnect that account or modify the selected account's runtime state.
Do not periodically refresh inactive accounts. A later selection refreshes them
as necessary. New authentication or sign-out invalidates older revisions.

Notification identifiers and actions include account UID and session epoch.
After a switch, old notifications and pending room-navigation actions are
invalidated; clicking an obsolete notification never opens that room under the
new account. Only the selected context can emit new notifications. Closing or
force-stopping the application does not imply a new server-backed push service.

## Local sign-out

Sign out disconnects only the chosen account, clears its credentials, advances
its revision, and invalidates its OAuth/refresh work. If selected, clear the
active pointer and show the account chooser. Keep the identity entry and its
isolated cache for reauthentication, and mark it `signInRequired`. Signed-out
accounts cannot open cached content until successfully reauthenticated. Offline
viewing is restricted to accounts that remain locally signed in; it never
overrides explicit local sign-out or a known authentication failure.

Do not call the existing shared-box-clearing Settings sign-out implementation.
Signing out one account must not erase device preferences, another account's
credentials, or another account's cache. Removing saved account data is a
separate future action, not an implicit effect of switching or this local sign-out.

## Single-account migration

Migration is journaled and idempotent. Adopt the existing credential and cached
`me` identity without an online identity preflight. Allocate one stable UID in
the journal, prepare fresh namespaces, flush account/catalog data, and publish
the active pointer last. Retire the legacy global token only after commit.

Legacy shared caches may contain data from previous logins. A matching cached
`me` record does not prove ownership of every box. Transfer only data with an
independently verifiable account binding; otherwise retain it in a non-displayed
legacy quarantine and redownload the selected account's content. Do not delete
unbound drafts or other legacy data as part of migration.

If the legacy credential has no cached identity, leave legacy single-account
mode and its data intact and defer conversion. Do not allow new-account activation
to reuse that unbound legacy storage. A restart resumes the same journaled UID
and stages without duplicating accounts or publishing a half-migrated selection.
While conversion remains pending, continue exporting the existing v1 logical
backup, including its legacy credentials and retained data. Never export an empty
v2 catalog that silently drops the only legacy account. Quarantined data remains
in its legacy stores until a separately approved cleanup or ownership recovery.

## Backup compatibility

Introduce backup format v2 containing global preferences, the account catalog,
the active-selection record, and an allowlisted manifest of every included
account's namespaces, including inactive accounts whose boxes are normally closed.
Export is serialized with account transitions and credential publication so the
catalog, revisions, and selection form one coherent logical snapshot.

Include retained unowned legacy data in a separately typed, strictly allowlisted
quarantine payload in v2. Preserve its logical keys and values, but never mount
it as an account's live storage. Do not include retired credentials or consumed
OAuth/PKCE state in that quarantine payload. Full restore retains the payload
for explicit ownership recovery; it must not silently drop unbound drafts or
other quarantined data. Until conversion starts, the legacy-only export policy
above continues emitting v1 instead.

Full-database import retains replace-all semantics. The concise replacement
confirmation explicitly identifies that all saved accounts and local account
data will be replaced; this is not an additive account import. No additional
export warning prompt is introduced.

Accept existing v1 eleven-box logical ZIPs by restoring legacy state and
applying the same saved-identity migration rules automatically. A credential
with a cached identity can resume without online identity verification; without
that identity, retain legacy mode rather than inventing an account identity.
V1 replacement replaces the local multi-account catalog too, as stated by the
confirmation. Raw live-Hive ZIP compatibility is not added.

A tokenless v1 backup restores device preferences and quarantined legacy data
with no authenticated selected account; do not invent an identity or require
verification of a nonexistent token.

V2 restore accepts the archive's saved identity bindings without an online
identity preflight. Restore token-bearing records as `signedIn` and resume the
saved selected account automatically; normal token refresh still applies.
Tokenless records remain `signInRequired`; matching reauthentication preserves
their UID. An explicitly unselected archive shows the chooser. Historical staged
imports may resume their saved preferred UID when it still names a token-bearing
`verificationRequired` record. There is no manual saved-sign-in verification action.

Validate the complete manifest, UID references, derived namespace names, token
records, and selection before live writes. Preserve existing archive limits,
path/type/CRC validation, rollback, and concurrent-operation guards. Replace the
single-token ownership guard with selection, catalog, and credential revisions.
Publish the selected UID after all restored account records and namespaces
are durable; leave it null when the archive has no eligible selection. A full
v2 replacement preserves valid archived UIDs; no cache merging
or additive UID collision policy is required for this version.

## Security and multiple app instances

Internal UIDs are routing/storage identifiers, not proof of authentication.
Never log tokens, account records, OAuth codes, or PKCE verifiers. Protect native
credential storage with a random per-installation encryption key held by the OS
credential vault; never derive it from a bundled client secret. Do not silently
fall back to plaintext if the vault is unavailable. Logical backup import uses
the destination's local storage key, not the exporting installation's key.

Browser storage remains subject to the app origin and script access; local
encryption is not protection against scripts executing in that same origin.
This feature does not make a bundled OAuth client secret private or replace the
existing production browser token-exchange requirement.

The initial multi-account release supports a single writable app instance per
local storage profile.
Enforce ownership before opening/mutating Hive: use an OS-backed process lock on
native platforms and an origin-wide exclusive Web Lock on supported browsers.
A second instance shows an already-open state without opening another credential
writer. Where exclusive ownership cannot be established, fail closed rather
than claiming an in-process mutex protects multiple tabs. The ownership lock is
released on normal close and automatically reclaimed by the OS/browser after
process termination. Concurrent writable multi-window support is outside scope.

## Acceptance tests

- Adding two different verified identities creates distinct UIDs and namespaces;
  signing into the same identity again preserves its UID.
- Cancel, denial, exchange/verification failure, superseded callbacks, and
  failed storage leave the original selected account intact.
- A to B to A preserves each account's data and preferences and never reuses
  the old stopped client or Navigator/BLoCs.
- Only the selected account has a live socket, polling, background work, and
  notification authority; inactive unread counts are not presented as live.
- Late REST/profile/cache/image/thread replies cannot affect another account.
- Refresh rotation after switching updates only its originating account; a
  superseded refresh cannot overwrite reauthentication or undo local sign-out.
- Failed target preflight, pointer commit, and activation rebuild the previous
  context or show the chooser, never a mixed selection.
- Sign-out affects only its selected record, credential revision, and runtime
  session; other accounts and device preferences remain unchanged.
- Restart and interrupted migration do not lose the legacy account, duplicate
  UIDs, publish partial state, or expose unowned legacy caches.
- V1 and v2 backup round trips cover inactive accounts, explicit replace-all
  behavior, archive validation, interrupted import, and rollback. Include pending
  legacy-mode exports, retained quarantine/drafts, tokenless v1 restores, automatic
  saved-session resumption without identity preflight, and historical staged imports.
- Native second-instance and browser second-tab ownership checks prevent
  concurrent writers and recover when the owning process exits.

## References

- [Webex authentication and refresh-token handling](https://developer.webex.com/create/docs/authentication)
- [Webex authorization, PKCE, and browser sign-in behavior](https://developer.webex.com/create/docs/login-with-webex)
