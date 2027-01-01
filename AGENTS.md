# WebexLite agent guidance

## UI mockup approval

1. Before changing UI source, identify the affected screens, platforms, viewport
   sizes, and states. Follow existing app patterns and consult the matching
   reference captures in `meta/screenshot/`.
2. Save the proposed mockup locally as `.mock/<feat-title>.png`, using a
   kebab-case feature title. Add only the platform or state variants needed for
   review. Use any suitable tool and share the local PNGs as review attachments.
3. Present the mockup with a short summary and obtain explicit verification and
   approval from the owner or their designated reviewer before editing UI
   source. Revise and resubmit if requested. Passing tests and silence do not
   constitute approval.
4. Implement the approved design, then compare the rendered UI against it for
   the affected states. Refresh the baseline captures when visual behavior changes.

Use synthetic fixtures or mock sensitive UI content for reference captures.
Redact any real messages, account details, notifications, business data,
endpoints, device identifiers, or credentials before saving PNGs under
`meta/screenshot/`. Check the finished PNG before adding it to the catalog.

## Generated source and CI

- Commit reproducible generated source and portable build inputs alongside the
  changes that generate them. This includes generated Dart code and platform
  plugin registrants when they change. CI should use the checked-in files and
  should only regenerate them in a dedicated freshness check if needed.
- Keep machine-specific Flutter and Xcode intermediates out of commits. Files
  under `Flutter/ephemeral/` that reference an SDK path, package cache, checkout
  path, local environment, or build output are created by Flutter on the build
  machine. CI still resolves dependencies and runs the Flutter build.
- Review generated diffs for credentials, local paths, and unrelated churn
  before staging.

## Commit subjects

- Use `TYPE : Summary`, with one space on either side of the colon.
- Use an existing prefix: `ADD`, `CHORE`, `DOC`, `FIX`, `INI`, `REF`, `REL`,
  or `REM`. For example, `FIX : Correct macOS sign-in routing`.
- The versioned `.github/hooks/commit-msg` hook validates new commit subjects.
  Run `make init` from the checkout root to activate the versioned hooks.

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
