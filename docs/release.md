# Release and CI

This document describes the repository's CI, preview package publishing, and tag-driven release automation.

## Version Source of Truth

- The CLI binary version is defined in `src/version.zig`.
- The root npm package version in `package.json` must match `src/version.zig`.
- The `build.zig.zon` `.version` field is Zig package metadata unused by the CLI; the version tooling keeps it in sync with `src/version.zig`.
- Release tags must use the same version with a leading `v`.
  - Example version: `1.2.3-alpha.1`
  - Matching tag: `v1.2.3-alpha.1`

## Manual Release Checklist

1. Sync `main` and confirm CI is green before tagging or changing any versioned file.
   - Run `git fetch origin main --tags`.
   - Run `git switch main`.
   - Run `git pull --ff-only origin main`.
   - Confirm the latest completed `CI` run for `main` succeeded. If the latest `CI` run failed or is still in progress, stop and do not cut a release yet.
   - Tag release is also gated in `.github/workflows/release.yml`: the latest completed full `CI` push run on `main` must have succeeded, and it must match the commit being released. Release-only `chore: release v<version>` commits are checked against their parent commit's full `CI` run.
2. Decide the next version.
   - For a stable release, require the requester to provide the exact version. Do not infer stable versions automatically.
   - For a prerelease or test release, inspect the latest reachable release tag from `main`.
   - If the latest reachable tag is a stable tag such as `v1.2.3`, bump the patch version and start a new alpha line such as `1.2.4-alpha.1`.
   - If the latest reachable tag is already an alpha prerelease such as `v1.2.4-alpha.1`, keep the same core version and bump the alpha suffix, such as `1.2.4-alpha.2`.

### Prereleases (tag-only, no version commit)

- Prerelease tags (any `v*` tag containing `-`, such as `v1.2.4-alpha.1`, `v1.2.4-beta.1`, `v1.2.4-rc.1`) do not need a version-bump commit.
- Prereleases do not need hand-written release notes: the generated changelog is sufficient for test releases. Only supply an annotated-tag message (see Tag Release Workflow) when there is something specific worth highlighting; a lightweight tag is fine otherwise.
- Create the tag on the latest green `main` commit and push it:
  - `git tag -a v<version> -m "Release <version>"` (the annotation may contain release notes; see Tag Release Workflow)
  - `git push origin v<version>`
- The tag is the version source of truth. The release workflow runs `scripts/npm/set-version.mjs` inside the CI checkout to stamp `src/version.zig`, `build.zig.zon`, `package.json`, and `optionalDependencies` with the tag version before building and publishing. Committed files on `main` are unchanged.
- Stable releases still require the version-bump commit flow below so the tag always matches committed files.

### Stable releases

3. Update the local version files.
   - Run `node scripts/npm/set-version.mjs <version>` (without the `v` prefix) to update `src/version.zig`, `build.zig.zon`, `package.json`, and every platform package version under `package.json.optionalDependencies`.
4. Validate the version change before committing.
   - Keep the version values aligned across `src/version.zig`, `build.zig.zon`, `package.json`, and the release tag you intend to create.
   - Run `node scripts/npm/check-versions.mjs v<version>`.
   - Run `node scripts/npm/check-release-metadata.mjs`.
   - Run `zig build test`.
   - Because `src/version.zig` changes, run `zig build run -- list` before release.
   - Run side-effecting validation from an isolated directory under `/tmp/<task-name>` with `HOME=/tmp/<task-name>`.
5. Commit and push `main`.
   - Commit with a release message such as `chore: release v<version>`.
   - Push the commit to `origin/main`.
6. Push the release commit.
   - Release commits use the message `chore: release v<version>`.
   - The `CI` workflow classifies push commit messages and skips the expensive build-test matrix when the head commit message starts with `chore: release v`.
   - Release-only commits are skipped because the version change is validated locally before pushing and contains only release metadata.
   - Do not use the release commit message prefix for non-release changes.
7. Create and push the release tag.
   - Create an annotated tag named `v<version>`.
   - Push that tag to `origin`.
   - The tag push triggers the release workflow in `.github/workflows/release.yml`.
   - The generated GitHub Release changelog omits release-only commits whose subject matches `chore: release v<version>`.
   - After a release tag has been pushed, do not reuse that version number. If the tag-driven release workflow later fails and you need another attempt, prepare and publish a new version instead.

## npm Package Layout

- npm distribution uses one root package plus six platform packages.
- Root package: `@loongphy/codex-auth`
- Platform packages:
  - `@loongphy/codex-auth-linux-x64`
  - `@loongphy/codex-auth-linux-arm64`
  - `@loongphy/codex-auth-darwin-x64`
  - `@loongphy/codex-auth-darwin-arm64`
  - `@loongphy/codex-auth-win32-x64`
  - `@loongphy/codex-auth-win32-arm64`
- The root package exposes the `codex-auth` command and depends on the platform packages through `optionalDependencies`.
- Each platform package declares `os` and `cpu`, so npm installs only the matching binary package for the current host platform.
- GitHub Release assets and npm packages currently target Linux x64, Linux ARM64, macOS x64, macOS ARM64, Windows x64, and Windows ARM64.
- Platform package metadata, target triples, binary names, and GitHub Release archive names are defined in `scripts/npm/metadata.mjs`.
- `scripts/npm/check-release-metadata.mjs` verifies that `scripts/npm/metadata.mjs`, `package.json`, `bin/codex-auth.js`, and the release/preview workflow matrices stay aligned.
- GitHub Release archives use `.tar.gz` for Linux/macOS targets and `.zip` for Windows targets.

## CI Workflow

- Branch and pull request validation runs in `.github/workflows/ci.yml`.
- The `build-test` matrix runs on `ubuntu-latest`, `macos-latest`, and `windows-latest`.
- CI installs Zig [`0.17.1`](https://ziglang.org/download/) and runs `zig build test`; if Zig is missing locally, download the matching `0.17.1` build from that page.

## Preview Packages for Pull Requests

- Pull request preview npm packages are published by `.github/workflows/preview-release.yml`.
- The workflow cross-builds the six platform binaries on Ubuntu and stages the same seven npm package directories used by the tag release pipeline.
- The preview pipeline runs `scripts/npm/check-release-metadata.mjs` before staging packages.
- The staged root preview package has its `optionalDependencies` rewritten to deterministic `pkg.pr.new` platform package URLs for the PR head SHA.
- Preview publishing then runs a single `pkg.pr.new` publish command across the root package and all six platform packages, so the preview install command keeps the same platform-selective behavior as the real npm release.
- The staged preview root package also gets a `codexAuthPreviewLabel` field like `pr-6 b6bfcf5`.
- The root CLI wrapper uses that field so `codex-auth --version` prints `codex-auth <version> (preview pr-6 b6bfcf5)` for preview installs only.
- `.github/workflows/preview-release.yml` uses `actions/setup-node@v6` with `node-version: lts/*` so preview publishing tracks the latest Node LTS line automatically.
- `pkg.pr.new` preview publishing requires the pkg.pr.new GitHub App to be installed on the repository before the workflow can publish previews or comment on PRs.

## Tag Release Workflow

- Tag pushes matching `v*` run `.github/workflows/release.yml`.
- The release workflow validates the code with the same OS matrix used by CI and also builds a native `ReleaseSafe` binary on each matrix host.
- It then cross-builds release assets for the six supported targets on Ubuntu.
- Release metadata is checked against `scripts/npm/metadata.mjs` before publishing GitHub release assets or npm packages.
- For prerelease tags (tag names containing `-`), the workflow stamps the tag version into `src/version.zig`, `build.zig.zon`, and `package.json` in the CI checkout via `scripts/npm/set-version.mjs`; stable tags must match the committed versions exactly.
- Release notes are generated in reverse chronological order (newest first) from first-parent commits on `main` between the previous release tag and the current tag, omitting `chore: release v<version>` commits and `@author` mentions. Commits associated with a pull request keep `(#<pr>)`; direct commits to `main` append `(<short-sha>)`, and the Full Changelog compare link is appended when a previous tag exists. If the pushed tag is annotated, its message is prepended to the generated notes (separated by `---`).
- The recommended way to supply hand-written release notes is a local Markdown file passed with `git tag -a v<version> -F <file>`; the gitignored `release-notes/` directory at the repo root is the conventional scratch location (for example `release-notes/v1.2.4.md`). A file keeps Markdown formatting intact and avoids shell quoting and clipboard issues that come with `-m` or pasting from note-taking apps.
- Boilerplate messages matching `release v<version>` and lightweight tags produce only the generated changelog.
- GitHub releases are published automatically from the tag pipeline.
- Stable tags create normal GitHub releases.
- Prerelease tags such as `v1.2.4-rc.1`, `v1.2.4-beta.1`, and `v1.2.4-alpha.1` create GitHub releases marked as prereleases, not drafts.

## npm Publish Rules

- npm publishing is handled by the `publish-npm` job in `.github/workflows/release.yml`.
- npm publishing uses Trusted Publishing from GitHub Actions, so the publish job must run on a GitHub-hosted runner with `id-token: write`.
- `.github/workflows/release.yml` uses `actions/setup-node@v6` with Node `24` for the npm packaging and publish steps so the bundled npm CLI supports Trusted Publishing.
- The `setup-node` steps in `.github/workflows/release.yml` explicitly set `package-manager-cache: false` to avoid future automatic npm cache behavior changes in the release pipeline.
- npm provenance validation requires the package `repository.url` metadata to match the GitHub repository URL exactly: `https://github.com/Loongphy/codex-auth`
- `scripts/npm/stage-packages.mjs` stages the root package plus all platform packages from downloaded release artifacts.
- The npm publish job packs the staged root package and Linux x64 package, installs both into a smoke project, and runs `codex-auth --version` before publishing.
- Stable tags such as `v1.2.3` publish to npm dist-tag `latest`.
- Prerelease tags such as `v1.2.4-rc.1`, `v1.2.4-beta.1`, and `v1.2.4-alpha.1` publish to npm dist-tag `next`.
