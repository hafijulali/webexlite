# WebexLite agent guidance

## Version bumps for requested commits

- When the user requests a commit in this app repository, include an app-version
  bump in `pubspec.yaml` in that commit. By default, increment both the patch
  version and Flutter build number; honor any version explicitly requested.
- Check the pending changes first: do not bump twice if the version was already
  advanced for that commit. Keep derived version metadata consistent and verify
  the resulting version before committing.
- This rule does not authorize commits, tags, pushes, releases, or a version bump
  merely because other implementation work was requested.

## New features use generated Webex APIs

- Implement new WebexLite features using the generated clients in the
  `webexapis` SDK's `lib/apis/`, through its validated public exports.
- Preserve existing handwritten API integrations; do not rewrite working
  features merely to adopt generated clients.
- First verify that the pinned SDK dependency contains the required generated
  export. Update the SDK through its generation workflow when needed; do not
  hand-edit generated sources or silently introduce local-path dependencies.
- Check actual coverage and compilation. If the required API is absent or
  experimental, report the gap and resolve SDK support first; obtain an explicit
  exception before using a handwritten or undocumented API for a new feature.
- Integrate through account-scoped application services. Preserve authentication,
  token refresh, account isolation, caching, pagination, cancellation, and error
  handling; a generated client does not automatically inherit legacy safeguards.
- Test generated request/response contracts and the affected app behavior before
  claiming completion. Never change credentials, account data, or sessions merely
  to make the new client work.
