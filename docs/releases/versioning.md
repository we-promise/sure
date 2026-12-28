# Calendar versions and release channels

Release tags supply the canonical date to every build.
Git tags include `v`; Docker tags and chart versions do not.

`.sure-version` is generated build metadata, ignored by Git. The Docker workflow
writes it into the build context before packaging; Rails, Sentry and backups
continue reading that immutable file inside the image. Source checkouts without
it use `0.0.0-dev.<commit_sha>` (or `0.0.0-dev.unknown` when unavailable). Local Docker builds
can generate the file explicitly to label their image; without it they are dev builds.

Tagged releases derive their version from the tag, so retries retain the same
identity. Manual builds selecting a canonical tag retain its version but remain
non-releases: they publish only the selected commit’s SHA image tag when requested. Untagged Docker builds use the original workflow run's UTC date
(`YYYY.M.D-alpha`); retries retain that date. They keep the existing SHA tags and do not
promote `stable` or `latest`. Scheduled builds additionally publish floating
`nightly` and unpadded `YYYY.M.D-nightly` Docker tags (for example,
`2026.11.1-nightly`), using that same original UTC run date on retries.
Dated tags replace the rotating weekday tags; existing images and tags are
not deleted, and no retention or cleanup policy is changed.

Desktop and mobile release builds also derive their versions from the release
tag. Standalone mobile branch builds retain their explicit pubspec version.
Release chart packages are stamped from the release tag; chart-only releases
select an existing immutable image via the `app_version` dispatch input (or an
explicit Chart.yaml appVersion for chart-tag pushes). The checked-in chart has
development defaults; it does not claim to be a dated release. No version write-back
commits or channel-state files are needed.

## Releasing

1. Generate the canonical tag from the UTC build day, once, when starting the release:
   `tag="v$(date -u +%Y.%-m.%-d)-alpha"` (omit `-alpha` for stable).
   Push that tag at the intended release commit; retries reuse it, even after midnight.
2. Verify the versioned image, Helm package, GitHub Release and assets.
   For stable releases, compare the image revision with the Git branch:
   `git ls-remote origin refs/heads/stable`.

The `stable` branch tracks the source of the Docker `:stable` image. Use
`https://raw.githubusercontent.com/we-promise/sure/stable/compose.example.yml`
for the matching Compose file. Pin a versioned Git tag and image for reproducible deployments.
Do not base work on this branch: release histories may diverge and the publisher
needs permission to make non-fast-forward updates. If the branch changes during
publication, the lease fails after the image push. Verify the live image revision
and branch before retrying; do not rerun an older release over a newer one.

## Version names

Use unpadded `YYYY.M.D-alpha` for alpha releases, `YYYY.M.D-rc.N` for
release candidates (N is a nonnegative integer without leading zeroes), and
`YYYY.M.D` for stable releases. All use the actual UTC release date.

Alpha releases publish their exact versioned Docker image and update `latest`,
never `stable`. RC releases publish version-specific tags only: neither `latest`
nor `stable` moves. Both use the alpha Render deployment path and are marked as
GitHub prereleases. Stable releases update `stable` and use the stable deployment
path. The GitHub prerelease checkbox does not override the tag-based workflow classification.

RC identity remains intact in the image, Helm appVersion and Android
version name; iOS uses the numeric date, as it does for alpha.

Publish at most one alpha and one stable per UTC day; numbered RCs allow multiple
candidates on that date. A retry reuses the same tag and commit; a new candidate
increments N without moving an existing tag. Beta, numbered alpha and hotfix
suffixes remain unsupported. Cut release branches as usual; daily fixes do not
create new ones.

The December 2026 release train was the last to issue legacy SemVer aliases.
Historical tags, images and chart packages remain available for pinned installations.
