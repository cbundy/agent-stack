# agent-stack - agent instructions

This repo builds `ghcr.io/cbundy/agent-stack/base`, the base image for agent workspaces
(`README.md`; contract and reference in `images/base/README.md`).

## Rules

- Never use the em dash. Use a plain dash "-" instead.
- Never add an agent as co-author to a commit, and no "Generated with" lines in commits or PRs.
- Changes land through a pull request against `main`. No direct pushes to `main`, no force-pushes.
- The image holds no secret, no server address and nothing that belongs to one project or one
  site. Those come from the runtime: the environment, or a file under `/run/secrets/dev-system`.
- Nothing of cbundy/dev-system's factory (fabriek) belongs here. What only the factory needs goes
  into its own image, which is built on this one and adds to it through the drop-in folders
  (`init.d`, `doctor.d`, `stop.d`, `persist-dirs.d`).
- The commands, paths and settings keep the dev-system name (`dev-init`, `DEV_*`,
  `/usr/local/share/dev-system`). Do not rename them: every image, template and repo that runs
  this image depends on those names.
- Issue numbers in comments and tests that came over from cbundy/dev-system (`#59`,
  `cbundy/dev-system#1391`) are that repo's. Write a new reference to this repo as
  `cbundy/agent-stack#N`.

## Canonical commands

Run both from the repo root before a PR. Each is quiet on success and prints only what failed.

- `sh scripts/lint.sh` - shellcheck (config: `.shellcheckrc`) on every shell script under
  `images/base/` and `scripts/`, `node --check` on every `.js` file, and `jq` on the JSON files.
- `sh scripts/test.sh` - every `images/base/test/*.test.sh` suite and the node tests in `tests/`,
  with the settings that could point a test at a real service unset. Name files to run a subset:
  `sh scripts/test.sh images/base/test/dev-version.test.sh`.

A new test belongs inside one of these entrypoints, not in a CI step of its own.

## The image cannot be run locally

Agent workspaces have no Docker. The container tests (`images/base/test/test.sh <image>`, the
files in `images/base/test/sections/`) run in the `Publish base image` workflow on every pull
request that touches `images/base/`. Never claim a container test ran locally: point to the PR's
workflow run. A check written for those sections cannot be tried before it is pushed, so keep each
one small and read the failing job's log when it fails.

## Releasing the image

The version is `images/base/VERSION` (MAJOR.MINOR.PATCH): patch for fixes, minor for a new tool or
capability, major for a breaking change to the contract in `images/base/README.md`. A release is a
PR that raises that file, then the `Publish base image` workflow run by hand on `main`
(`gh workflow run publish-base-image.yml`). It builds and tests the image, pushes `:1`, `:1.0`,
`:1.0.0`, a dated tag and `sha-<short>`, and tags the commit `v1.0.0` in git. A version is released
once: the workflow refuses to release a version whose git tag is on another commit.

The image tags are mutable: every week the workflow rebuilds the released commit (the git tag, not
`main`) with fresh OS packages and tools and pushes the same tags again. So what is merged to
`main` reaches no one until the next release, and an image tag and the git tag of one version
always hold the same scripts.
