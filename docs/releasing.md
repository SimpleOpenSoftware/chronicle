# Releasing Chronicle

A Chronicle release is a published, non-prerelease GitHub release with a semantic
version tag such as `v0.3.1`. Publishing it has two user-visible effects:

- `install.sh` resolves GitHub's latest release and clones that exact tag.
- `backend-docker-compose-build.yml` builds the tagged backend, ASR, and speaker
  images, pushes both the version tag and `latest`, and appends the image names to
  the release notes.

The normal release target is `main`. A release may explicitly target `dev` when
requested, but that is an exception: it also makes the selected `dev` commit the
installer source and the source of the `latest` container images. Record the target
branch and commit in the release notes.

## Release checklist

Set the release version and candidate branch explicitly. Do not infer either from
the checked-out local branch.

```bash
RELEASE_VERSION=v0.3.1
RELEASE_BRANCH=main
REPOSITORY=SimpleOpenSoftware/chronicle

git fetch origin --prune --tags
git rev-parse "origin/${RELEASE_BRANCH}"
git tag --list "${RELEASE_VERSION}"
gh release view "${RELEASE_VERSION}" --repo "${REPOSITORY}"
```

The last two commands should find neither a local tag nor an existing GitHub
release. Keep the resolved commit SHA for later verification.

### 1. Review changes and write accurate notes

Preview GitHub's generated notes without creating a release:

```bash
gh api -X POST "repos/${REPOSITORY}/releases/generate-notes" \
  -f tag_name="${RELEASE_VERSION}" \
  -f target_commitish="${RELEASE_BRANCH}" \
  -f previous_tag_name="<previous-version>"
```

Add a short Highlights section above the generated pull-request list. Include
breaking changes and migrations when present. Include a Validation section with
links and exact outcomes; do not turn partial or failing CI into an “all tests
pass” claim.

### 2. Validate the candidate

At minimum, verify the latest candidate commit with:

- `Python Tests`
- `Robot Framework Tests (Full - With API Keys)`
- `Speaker Recognition Tests` when that service changed
- the appropriate frontend build/typecheck when a frontend changed

Manual full-suite example:

```bash
gh workflow run full-tests-with-api.yml \
  --repo "${REPOSITORY}" \
  --ref "${RELEASE_BRANCH}"
gh run watch <run-id> --repo "${REPOSITORY}" --exit-status
```

If a required check is red, fix it or disclose the exact failures in the notes and
get an explicit decision to release with them. A green unit-test workflow does not
imply that the Robot integration suite is green.

### 3. Build and distribute the iPhone app

The legacy Expo/EAS mobile workflows (`ios-testflight.yml`, `ios-ipa-build.yml`,
`android-apk-build.yml`, `build-all-platforms.yml`) have been removed along with
`app/`. The native SwiftUI + Rust (`mobile/`) iOS app is currently built from macOS
with Xcode:

1. Bump `CURRENT_PROJECT_VERSION` (and `MARKETING_VERSION` if needed) in
   `mobile/ios/project.yml`.
2. Verify the shared Rust core tests pass:
   ```bash
   cd mobile/core && cargo test --all-targets
   ```
3. Publish a private Ad Hoc Over-the-Air (OTA) build over Tailscale HTTPS:
   ```bash
   cd mobile/core
   ./scripts/publish-ios-ota.sh \
     --team-id "<YOUR_APPLE_TEAM_ID>" \
     --base-url "https://<your-host>.ts.net:9451" \
     --ssh-host "<user>@<your-host>.ts.net" \
     --notes "Release notes"
   ```
   Pass `--skip-rust` when only Swift files changed, or archive and upload to
   TestFlight from Xcode (`mobile/ios/Chronicle.xcodeproj`) when distributing via
   App Store Connect. See [`mobile/README.md`](../mobile/README.md) for prerequisites.

### 4. Publish the GitHub release

Prepare the final notes in a temporary file, then publish:

```bash
gh release create "${RELEASE_VERSION}" \
  --repo "${REPOSITORY}" \
  --target "${RELEASE_BRANCH}" \
  --title "${RELEASE_VERSION}" \
  --notes-file /path/to/release-notes.md \
  --latest
```

This is the release point. It creates the version tag and triggers the Docker image
workflow through the `release: published` event.

### 5. Verify the release

Verify all of the following rather than stopping when workflows are merely queued:

```bash
gh release view "${RELEASE_VERSION}" \
  --repo "${REPOSITORY}" \
  --json tagName,targetCommitish,isDraft,isPrerelease,publishedAt,url,assets,body
git fetch origin --tags
git rev-parse "${RELEASE_VERSION}^{commit}"
gh run list --repo "${REPOSITORY}" --branch "${RELEASE_VERSION}" --limit 10
```

- The release is published, not a draft or prerelease, and is marked latest.
- The tag commit equals the candidate SHA recorded before release.
- The Docker workflow completed successfully for the release event.
- Release notes contain the Docker image section added by that workflow.
- Each versioned GHCR image exists. Do not rely only on the presence of `latest`.
- If the release includes mobile changes, verify the published iOS OTA manifest
  (`latest.json` / `manifest.plist`) or Xcode archive matches the release commit.
- The release URL and relevant validation/build URLs are included in the handoff.

## Current workflow map

| Workflow | Role in a release |
|---|---|
| `python-tests.yml` | Unit-test and coverage evidence |
| `full-tests-with-api.yml` | Full Robot integration evidence |
| `speaker-recognition-tests.yml` | Speaker-service integration evidence |
| `backend-docker-compose-build.yml` | Versioned and `latest` GHCR images after publication |
