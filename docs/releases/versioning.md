# Docker image versions

[Publish Docker image](../../.github/workflows/publish.yml) builds Linux AMD64 and ARM64 images and combines them into a single manifest on GHCR.

| Trigger | Docker tags |
| --- | --- |
| Push to `main` | `latest` and `sha-<commit>` |
| Push a `v*` Git tag | The Git tag without its leading `v`, and `sha-<commit>` |
| Manual run with publication enabled | `sha-<commit>`, plus the version if the selected ref is a `v*` tag |

A manual run without publication builds both platforms without sending images to GHCR. It tests and builds the selected commit. The workflow writes the resolved version into `.sure-version` for Rails and backups. For an untagged build, it uses the UTC date and abbreviated commit SHA. A checkout without that file uses a development version.

Set `SURE_IMAGE_TAG` in your Compose environment to pin a release or commit.
