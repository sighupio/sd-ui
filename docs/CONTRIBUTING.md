# Contributing

Thanks for contributing to the SIGHUP Distribution UI! This guide covers how to make a change and get it merged.

## Making a change

1. **Branch off `main`** and make your change in the relevant `plugins/<name>/` directory.
2. **Check and build the plugin.** `dist/` is not committed: the `Dockerfile` compiles every plugin from source, so only `src/` (and `package.json`/`package-lock.json` when dependencies change) goes in your commit. Build locally to try the change:
   ```bash
   cd plugins/<name>
   npm ci
   npm run tsc      # type-check
   npm run lint     # lint (must pass)
   npm run build    # regenerates dist/main.js (gitignored, used by Tilt)
   ```
   Or for every plugin at once: `mise run plugins-build`.
3. **Try it locally** with the Kind environment (`mise run up` + `mise run dev`), see [`docs/DEVELOPMENT.md`](DEVELOPMENT.md).
4. **Stage files explicitly**: your `src/` changes, plus `package.json` and `package-lock.json` if you changed dependencies. Don't use `git add -A`/`git add .`.
5. **Open a pull request against `main`.**

If you change infrastructure (RBAC, Capsule, auth), update the relevant docs under `docs/`, see [`docs/DEVELOPMENT.md`](DEVELOPMENT.md). For a new plugin, follow [`docs/HOW_TO_DEVELOP_A_PLUGIN.md`](HOW_TO_DEVELOP_A_PLUGIN.md).

## CI checks

Every push, on any branch, runs the Drone pipelines in [`.drone.yml`](../.drone.yml). Each step is a mise task, so you can run the same check locally:

1. **`lint`**, steps in parallel where possible:
   - `mise run plugins-install`, then `mise run plugins-tsc` and `mise run plugins-lint` on every `plugins/sd-*` plugin;
   - `mise run plugins-check-shared`: the files shared by every plugin (`sdSpec.ts`, `sdSpec.test.ts`) are identical;
   - `mise run lint-scripts`: shellcheck on every script (`*.sh`, `*.bats`) under `ci/`, `dev/` and `tests/`;
   - `mise run test-ci`: [bats](https://github.com/bats-core/bats-core) unit tests of the CI scripts in `ci/` (`tests/ci/*.bats`).
2. **`image`**: `mise run image-build` builds the multi-arch image (`linux/amd64`, `linux/arm64`) on the Headlamp base image `HEADLAMP_VERSION` (`[env]` of `mise.toml`) with the `Dockerfile`, which compiles every plugin from source (`npm ci` + `npm run build`).

A push only checks that every plugin lints and that the image builds; the image is published only for version tags (`mise run image-push`). Your PR needs these checks green to be merged.

Releases are cut by maintainers, see [`MAINTENANCE.md`](../MAINTENANCE.md).
