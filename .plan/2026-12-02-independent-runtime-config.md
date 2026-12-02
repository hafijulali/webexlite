# Independently managed runtime configuration plan

**Status:** Proposed design; implementation and infrastructure changes are not started.

**Goal:** Change supported public WebexLite settings without rebuilding Flutter, uploading Pages artifacts, creating a tag, changing the app version, or creating a release.

**Architecture:** Fetch a versioned public JSON document from independently managed HTTPS storage. Keep the application deployment and configuration publication as separate operations. Add a validated loader, bounded caching, and an immutable configuration snapshot for each OAuth attempt.

**Stack:** Existing Flutter/Dart application; managed object storage and CDN; authenticated operator tooling. Cloudflare R2 with a custom domain is the proposed primary host, subject to account/DNS access verification. The document contract does not depend on that provider.

For implementation agents: execute the reviewed tasks in order, delegate disjoint work, and obtain independent review. This plan authorizes no implementation, infrastructure creation, commit, push, or deployment by itself.

## 1. Current state and limits

- `lib/init.dart`, `_initConfig()`, loads `assets/config.json` through `rootBundle.loadString` before application startup.
- `assets/config.json` contains development and production `redirect_uri` values. The corrected production value is `https://hafijulali.gitlab.io/webexlite/`.
- `lib/core/constants/oauth.dart` selects a web environment using build mode; native apps use `webexlite://callback`. `WEBEX_REDIRECT_URI` currently provides a compile-time development override.
- `lib/screens/login_page/login_controller.dart` stores the redirect in `PendingLogin`; `login_gateway.dart` uses that same redirect for authorization and token exchange. Preserve this binding.
- `.gitlab-ci.yml` builds and publishes Pages from tags. A JSON edit is currently included in that app deployment.
- The preceding callback fix is commit `d631d8e`. Its Pages deployment succeeded, but a subsequent fresh production attempt still produced a provider `redirect_uri_mismatch`. The actual browser authorization request/client registration pair remains to be verified. External configuration is a delivery improvement, not evidence that this remaining authentication issue is resolved.

There is one unavoidable initial application deployment to add the remote loader. Already-installed clients that only understand the bundled asset cannot acquire this capability through a config edit. Later changes within the supported schema are config-only operations; new code, unsupported schema, trust endpoints, or capabilities still require an application deployment.

## 2. Options and recommendation

| Approach | Benefit | Tradeoff | Decision |
| --- | --- | --- | --- |
| Public JSON in managed object storage/CDN | Independent object updates; no always-running application server; immutable history and rollback | Needs hosting, DNS, CORS and publication permissions | Recommended |
| Config endpoint on an existing highly available backend | Reuses an operational service and administration | No suitable backend has been verified; adding a single VPS would create a new dependency | Use only if suitable hosting already exists |
| Raw repository file, Gist, or a separate Pages project | Simple initial setup | Git publication or another site deployment remains the update mechanism; caching and cross-origin delivery need verification | Not the default |

Use an owned stable hostname so the underlying storage provider can change without changing application code. Proposed primary URL: `https://config.hafijul.com/webexlite/v1/production/current.json`. This is a proposed address, not an existing verified service. Provisioning requires verified ownership and access.

Keep publication outside the Flutter/Pages pipeline. Operators use authenticated storage tooling or a small validated publication command; browser clients get public read access only. An administration UI is not required for the first version.

## 3. Data contract and trust boundary

Version 1 externalizes the existing web OAuth redirect setting only. Do not add arbitrary API endpoints, executable expressions, feature switches, or all `.env` contents merely because there is now a remote document. Development remains local by default, preventing local tests from changing production settings.

Example production document:

```json
{
  "schemaVersion": 1,
  "revision": "2026-12-02-001",
  "environment": "production",
  "audience": "webexlite-web",
  "issuedAt": "2026-12-02T12:00:00Z",
  "validUntil": "2026-12-03T12:00:00Z",
  "oauth": {
    "redirectUri": "https://hafijulali.gitlab.io/webexlite/"
  }
}
```

The dates illustrate the contract; the publisher supplies current values. Separate schema compatibility from publication revision. A rollback republishes prior setting values under a new revision and current validity window, so rollback does not depend on accepting expired metadata.

Validate the complete document before activation:

- Maximum response size 16 KiB; JSON object; supported integer schema version; required fields with exact types; reject unknown fields in v1.
- Exact application audience and selected environment. Reject malformed dates, future issuance beyond five minutes of clock skew, expiration, and validity windows longer than 24 hours.
- HTTPS config endpoints compiled into the application. No production query-string, local-storage or remote-document override of the endpoint URL.
- HTTPS web redirect, no user information, query or fragment, and an exact approved origin/base-path pair. Initial production policy permits `https://hafijulali.gitlab.io` with `/webexlite/`. The initial loader deployment must include every explicitly approved alternative pair intended for config-only rotation, after verifying application hosting and Webex integration registration for each. With only the current pair approved, v1 cannot rotate the redirect to another pair. Adding a new trusted pair later requires an application deployment; changing between already approved pairs does not. An origin such as `weba.hafijul.com` is only a candidate until those checks pass.
- Loopback HTTP redirects are permitted only in explicit development mode. Native callback behavior remains unchanged.
- Keep provider authorization/token endpoints fixed in code in v1. Never weaken callback state, PKCE, redirect, clock or replay checks.

All delivered configuration is public. Exclude client secrets, access/refresh tokens, cookies, PKCE verifiers, private account identifiers and storage write credentials. A public client ID could be added in a later schema, but would require additional OAuth attempt snapshot work. The current gateway's secret handling is a separate authentication-backend concern; moving a secret from a bundled asset to public JSON would not make it private.

## 4. Read path, caching and activation

```mermaid
flowchart LR
    A[Application starts or new sign-in begins] --> B[Fetch fixed primary config endpoint]
    B --> C{Valid document?}
    C -->|Yes| D[Atomically activate and cache snapshot]
    C -->|Unavailable or invalid| E[Try independent mirror]
    E --> F{Valid document?}
    F -->|Yes| D
    F -->|No| G{Unexpired validated cached copy?}
    G -->|Yes| D
    G -->|No| H[Keep app usable; disable new sign-in with retry]
    D --> I[Create immutable OAuth attempt]
```

1. Load the bundled schema/defaults and a previously validated cached snapshot. These operations must not depend on opening every account database first; the config loader runs before the current account-storage initialization.
2. Fetch the primary endpoint with a three-second deadline. On failure or invalid content, try the mirror with a three-second deadline. Do not automatically retry indefinitely during startup.
3. A successful fetch replaces the active snapshot and its cache atomically. Persist only public settings plus revision, validity and last-success metadata. Revalidate cached contents when reading them; handle corrupt or unavailable browser storage without destroying account data.
4. Use a fresh response on startup. Before each new sign-in, revalidate if the last successful check was more than 60 seconds ago. A foreground application can refresh every five minutes while visible; prevent overlapping requests and stop timers on disposal.
5. Serve `current.json` with `Cache-Control: no-store`, JSON content type, and CDN bypass rules. Fetch using the browser's no-store mode, using a platform adapter if necessary. Exclude these external URLs from service-worker precaching and routing. A browser reload alone is not proof of fresh configuration.
6. Keep the last-known-good copy only until `validUntil`, capped at 24 hours from issuance. The publisher must refresh validity before expiration even when values do not change; an automated authenticated renewal must use the same validation/audit path and alert on failure. This is a config operation, never a Pages job.
7. If neither endpoint nor an unexpired cache works, preserve authenticated sessions and local data. Render the app with a clear configuration-unavailable status and retry action; disable new OAuth attempts. Bundled values support rendering/development, but must not silently authorize indefinitely with a possibly retired production redirect.
8. Existing tabs adopt valid updates without a reload at the next refresh/sign-in preparation. Do not navigate, restart the application, sign out users or replace an in-flight OAuth attempt when configuration changes.

Healthy-service propagation target: a new sign-in uses the published revision within 60 seconds; a visible idle tab updates within five minutes. These are acceptance targets to measure, not existing guarantees. Fallback operation can retain an older valid revision during an outage; expose that state and do not describe propagation as immediate.

## 5. OAuth attempt consistency

The preparation step obtains one validated snapshot before creating a new `PendingLogin`. Save the selected config revision alongside the existing redirect, state, verifier, challenge and timestamp. Authorization and token exchange continue to use `pending.redirectUri`, even if the remote document changes while the user is completing SSO. A pending attempt created under a valid snapshot may resume and complete within its existing 15-minute lifetime if configuration expires or both endpoints fail during SSO. Callback recovery must run without waiting for a successful config fetch; config availability gates new attempts only. Retain all existing callback state, redirect, PKCE, timestamp and replay checks.

The current gateway reads its client identity from the environment. Do not make that value remotely mutable in v1. A future client-ID or exchange-endpoint change must bind those values into the same attempt and server-side validation contract first.

For redirect rotation:

1. Register the new exact URI on the correct Webex integration while retaining the old URI.
2. Validate and publish the new configuration revision.
3. Verify the actual authorization request uses the intended client ID and exact redirect; complete fresh SSO in Zen and Safari.
4. Retain the old registration for the maximum remaining old-config validity plus the 15-minute attempt lifetime and five-minute clock margin. With a full 24-hour old validity window, allow at least 24 hours 20 minutes from promotion.
5. Remove the old registration only after that window and successful verification. In an emergency requiring immediate removal, accept that stale/offline clients must fetch fresh configuration before starting another sign-in; do not bypass provider or client validation.

This sequence avoids both the slash-canonicalization failure and a provider rejection caused by retiring a registered URI before clients have moved away from it.

## 6. Publication and rollback without Pages

Keep immutable history, for example `revisions/2026-12-02-001.json`, and serve a complete document at `current.json`. Browser clients perform a single read; a separate pointer fetch is unnecessary for this small document.

The proposed maintained `tool/runtime_config.dart` command will implement:

```sh
dart run tool/runtime_config.dart validate --file /private/path/production.json
dart run tool/runtime_config.dart publish --file /private/path/production.json --expected-revision 2026-12-02-001
dart run tool/runtime_config.dart rollback --from-revision 2026-12-02-001 --expected-revision 2026-12-02-002
```

These commands are a proposed interface, not installed tooling. Validate should be usable without credentials. Publication/rollback require scoped operator credentials from the operating-system credential store or protected automation identity, never from the app or a committed file.

Publication procedure:

- [ ] Validate schema, trust policy, validity window and registration prerequisites.
- [ ] Read current primary/mirror revisions and fail on an unexpected revision; serialize writers or use conditional writes supported by the selected storage provider.
- [ ] Upload the immutable candidate to both storage locations and verify its digest.
- [ ] Promote the complete document on the mirror, verify public delivery, then promote the primary and verify it. Treat a partial promotion as a failed operation requiring reconciliation; there is no cross-provider atomic transaction.
- [ ] Read both public endpoints using a real browser `Origin` header; check content, revision, expiry, CORS and cache behavior.
- [ ] Record actor, timestamp, previous/new revisions and digest in the operator audit destination. Store no user/session data.
- [ ] Verify production adopts the revision and complete the relevant smoke test.

Rollback follows the same procedure, using prior approved values under a new revision and validity window. It does not modify the application commit, app version, Pages artifacts or release notes.

During partial primary/mirror promotion, either revision must remain safe. The OAuth registration overlap and immutable attempt binding provide that safety. Reconcile endpoints to one revision before considering the publication successful.

## 7. Hosting, availability and access

- Public reads use TLS. Authenticated writers are limited to this application's config objects; no browser write endpoint or embedded admin credential.
- Configure CORS for verified production application origins and GET access. If conditional requests are introduced, also validate preflight and exposed response headers. CORS limits browser reads; it does not authenticate writers or keep the document secret.
- The recommended primary is managed storage/CDN behind an owned hostname. Configure an independently served mirror with a separate failure domain and fixed client trust anchor. Do not claim a second URL on the same failed origin constitutes independent failover.
- A CDN, a mirror and last-known-good caching reduce dependency risk; they do not prove availability by themselves. Production HA acceptance requires a forced primary outage test, mirror success for a cold client, warm-client cache recovery, and an explicit both-endpoints-down result.
- Assign a configuration owner, scoped backup operator, expiry-renewal monitoring and an emergency rollback procedure. New config publication must remain possible while app CI is unavailable.
- Before provisioning, verify DNS/account access, select the independent mirror provider, and confirm authenticated conditional-write/serialization support. These are implementation prerequisites, not assumed existing infrastructure.

## 8. Implementation tasks and file ownership

Only create the files required by the agreed implementation. The paths below are proposed maintained components, not files created by this plan.

| Task | Files | Deliverable and verification |
| --- | --- | --- |
| 1. Contract and validation | New `lib/core/config/runtime_config.dart`; new `test/runtime_config_test.dart` | Typed immutable model and strict validation. Failing tests first for schema, audience, size, dates, redirect policy and secret/unknown-field rejection; valid canonical document passes. |
| 2. Bounded loader | New `lib/core/config/runtime_config_loader.dart`; new `test/runtime_config_loader_test.dart` | Injected fetch/cache/clock boundaries; primary/mirror deadlines, atomic activation, last-known-good expiry, refresh coalescing and safe failure. Real local HTTP tests cover timeout, invalid JSON and failure recovery. |
| 3. Platform adapters | New `lib/core/config/runtime_config_platform.dart`, `runtime_config_platform_web.dart`, `runtime_config_platform_io.dart` and `runtime_config_platform_stub.dart` | Conditional imports keep all supported Flutter targets compiling. Web adapter enforces no-store and uses a dedicated public-config cache; IO adapter preserves existing native config behavior in v1. Test storage denial/corruption and disposal. |
| 4. Application integration | Modify `lib/init.dart`, `lib/core/constants/oauth.dart`, `lib/screens/login_page/login_controller.dart`, `login_gateway.dart` | Replace production web bundled-only loading; prepare/snapshot config before new OAuth; preserve attempt binding and native callbacks; provide a bounded recoverable UI state. Optional `configRevision` in pending JSON remains backward compatible. Extend `test/redesign_login_test.dart` and `test/account_root_lifecycle_test.dart`. |
| 5. Independent publisher | New `tool/runtime_config.dart`; new `test/runtime_config_publisher_test.dart`; hosting policy in the selected provider's maintained infrastructure owner | Validation, expected-revision conflict detection, immutable history, two-endpoint promotion, readback, renewal and rollback. Mock storage tests cover concurrent writers and partial publication. Do not add config publication to the Flutter Pages job. |
| 6. Migration and operations | Modify `docs/development.md`, `assets/config.json` and `.gitlab-ci.yml` only where needed for the one-time bootstrap/cache contract | Document operator steps and the distinction between app and config publication. Keep local defaults; remove any requirement to rebuild Pages for a normal config change. Preserve unrelated platform/release behavior. |

Execute each task with targeted failing/passing tests and independent review. Before integration run the focused tests, analysis for changed Dart files, web/native compile checks appropriate to changed imports, and `flutter test --no-pub`. Commits and deployment require the user's authorization for implementation; this design request does not provide it.

## 9. Acceptance tests

| Scenario | Required result |
| --- | --- |
| Change redirect/config revision | Rotate between two explicitly approved and registered staging origin/path pairs using the same staging build; verify useful redirect changes, not merely revision metadata. Repeat supported production changes within the freshness target; app commit, JS/WASM hashes and Pages deployment ID unchanged |
| Roll back values | New revision activates prior approved values without rebuilding or republishing Pages |
| Fresh SSO | Zen and Safari authorization requests use the correct client ID and exact registered slash-ended URI; callback, token exchange and verified account activation complete |
| Reload/reopen after SSO | Account remains available; used callbacks are not redeemed again |
| Config changes during SSO | The pending attempt retains its original redirect and revision through exchange; a later attempt uses the new revision |
| Config expires or both endpoints fail during SSO | A previously valid pending attempt completes within its 15-minute lifetime without requiring config retrieval; new attempts remain gated, and expired/replayed attempts still fail |
| Invalid state/path/origin/PKCE or expired attempt | Existing strict checks reject the callback; no token/account is saved |
| Primary timeout, 404, TLS/CORS failure or malformed response | Bounded mirror fallback; no startup hang and no account-data deletion |
| Both endpoints unavailable | Unexpired validated cache works; cold/expired-cache clients show retry and cannot start new OAuth; already-authenticated/local use remains available |
| Bad schema, wrong environment, oversize body, secret/unknown fields | Entire candidate rejected; active validated snapshot is retained |
| Corrupt cache, storage denied, clock skew | Deterministic safe result with bounded requests and actionable non-secret diagnostics |
| CDN/service-worker stale cache | Updated current document reaches the running app; no reliance on stale precached config or a hard reload |
| Simultaneous publication or partial promotion | Conflict is rejected or publication is marked incomplete; old/new registered redirects remain valid; reconciliation/rollback succeeds |
| Config publisher unavailable | App reads remain independent; no runtime dependency on operator tooling or Git hosting |
| Native/mobile startup | Existing native callback and credential behavior are unchanged by web-only v1 configuration |

For HTTP tests bind mock endpoints to loopback ephemeral ports and use synthetic OAuth values. Prove the tests fail against bundled-only loading before implementing the loader. Browser CORS, caching and real SSO still require browser UAT; server-side mocks alone are insufficient.

## 10. Rollout and completion gates

- [ ] Confirm provider/DNS ownership, environment mapping, mirror and operator permissions.
- [ ] Publish and validate initial documents before deploying the new loader.
- [ ] Test on a staging origin registered with the correct Webex integration; keep production and development config isolated.
- [ ] Deploy the loader once through normal app CI, with bundled fallback limited as described above.
- [ ] Verify the active config source/revision in non-secret diagnostics and perform fresh Zen/Safari SSO.
- [ ] Change only remote config, then prove the unchanged application adopts it and Pages CI did not run.
- [ ] Rehearse rollback, primary outage, expired-cache behavior and revision-conflict handling.
- [ ] Keep old registration/config support through the defined overlap window; document legacy clients that still require an upgrade/reload.
- [ ] Independently review the final diff and production evidence. Mark complete only after the config-only update and rollback have both been observed.

## References

- Repository bindings: `lib/init.dart`, `lib/core/constants/oauth.dart`, `lib/screens/login_page/login_controller.dart`, `lib/screens/login_page/login_gateway.dart`, `assets/config.json`, `.gitlab-ci.yml`, `docs/development.md`.
- [Cloudflare R2 public buckets and custom domains](https://developers.cloudflare.com/r2/buckets/public-buckets/).
- [Cloudflare R2 CORS configuration and cached-header considerations](https://developers.cloudflare.com/r2/buckets/cors/).
- [Cloudflare caching with R2 custom domains](https://developers.cloudflare.com/cache/interaction-cloudflare-products/r2/).
- [Amazon S3 versioning behavior](https://docs.aws.amazon.com/AmazonS3/latest/userguide/versioning-workflows.html), as a candidate independent-store versioning reference. The immutable-object publication contract also works where native object versioning is unavailable.
