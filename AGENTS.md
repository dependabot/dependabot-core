# AGENTS.md

Router for coding agents working in dependabot-core. It holds only the rules that are easy to get wrong.
Everything else lives in the linked docs. Read the linked file for the area you touch before editing.

## Where the detailed rules live

| Topic | File |
| --- | --- |
| Architecture, the core classes, error and file handling | `.github/copilot-instructions.md` |
| Class nesting and `require_relative` pattern (avoids "superclass mismatch") | `.github/instructions/class-structure.instructions.md` |
| RuboCop, Sorbet and comment rules | `.github/instructions/code-quality.instructions.md` |
| Test commands, fixtures, VCR/WebMock, test design rules | `.github/instructions/testing.instructions.md` |
| Ecosystem families and fix propagation | `.github/instructions/ecosystem-families.instructions.md`, `ECOSYSTEM_FAMILIES.md` |
| `updater/`, native helpers, dry-run debugging | `.github/instructions/updater.instructions.md`, `updater/README.md` |
| NuGet C# (`NuGetUpdater`, `NuGetProjects`, submodule sync) | `.github/instructions/nuget-*.instructions.md` |
| Adding an ecosystem (`rake ecosystem:create[name]`) | `NEW_ECOSYSTEMS.md` |
| Dev shell, image rebuilds, dry-run, profiling | `README.md` ("Development Guide", "Debugging Problems") |
| Commit structure, merge queue | `CONTRIBUTING.md` |

## Build and test

Ecosystem specs and native helpers run in Docker on Linux. The one documented host-side exception is the NuGet C# code under `nuget/helpers/lib/NuGetUpdater`.
CI also runs host-side checks such as linting, Sorbet, Rakefile tests, and integration tests; do not run ecosystem specs or native helpers on the host.

```bash
bin/test {ecosystem}                                  # full suite: bundle exec rspec spec
bin/test {ecosystem} spec/dependabot/{ecosystem}/file_updater_spec.rb
bin/test {ecosystem} rubocop                          # any command runs from /home/dependabot/{ecosystem}
bin/test common spec/dependabot/file_fetchers/base_spec.rb   # runs in the bundler image
bin/test --workdir updater bundler rspec spec/path/to/spec.rb
bin/docker-dev-shell {ecosystem}                      # interactive; add --rebuild after Dockerfile changes
```

`{ecosystem}` is always the top-level directory name (`go_modules`, `python`, `npm_and_yarn`).
The first run builds the image and can take several minutes.

### What CI actually runs

CI does not run plain `rspec`. Each suite runs `{ecosystem}/script/ci-test` inside the ecosystem image
(`.github/workflows/ci.yml`). Read that script before claiming a change is CI-clean, because many do more than Ruby specs:

- `python`: flake8 over `helpers/`, pytest in `/opt/python`, then specs.
- `npm_and_yarn`: specs, then `npm run typecheck`, `lint`, `format` and `npm test` in `/opt/npm_and_yarn`.
- `go_modules`: `go test ./...` in `helpers`, then specs.
- `bundler`: specs, then the native helper specs for `helpers/v2` and `helpers/v4`.
- `nuget`: PowerShell tests (`nuget/updater/test.ps1`) and `nuget/script/run-csharp-tests`.

Other jobs that gate a PR:

- **Lint**: `bin/lint` (shellcheck over the build and helper scripts, then RuboCop) and `yamllint .`.
- **Sorbet**: `bundle exec tapioca gem --verify` and `bundle exec srb tc` from the repo root with the root `Gemfile`,
  plus `spoom` checks and separate `srb tc` runs in `bundler/helpers/v2` and `v4` (`.github/workflows/sorbet.yml`).
- **Updater**: `script/ci-test-updater` in the bundler image.
- **Integration**: Go tests in `silent/tests` driven by the Dependabot CLI (`script/updater-e2e` locally; needs Go and the CLI).
- **Smoke**: `.github/workflows/smoke.yml` runs suites from the external `dependabot/smoke-tests` repo.
- **ARM64 Build**: `script/build bundler` on an ARM runner.

## Gotchas

1. **Image names are not directory names.** `python` builds `dependabot-updater-pip`, `npm_and_yarn` builds `-npm`,
   `go_modules` builds `-gomod`, `hex` builds `-mix`, `git_submodules` builds `-gitsubmodule`, and underscores become
   hyphens for `dotnet_sdk`, `github_actions`, `pre_commit`, `rust_toolchain`, `docker_compose`. The mapping is
   `set_tag` in `script/_common`. A `docker run ghcr.io/dependabot/dependabot-updater-{ecosystem}` copied from the docs
   fails for these. `script/build` and `bin/*` take the directory name.
2. **`script/build` bakes code into the image.** The non-interactive `docker run` pattern has no volume mounts, so
   rebuild after every edit. `bin/test` and `bin/docker-dev-shell` mount `lib`, `spec`, `script` and `helpers`
   from the host, so edits show up without a rebuild.
3. **Native helpers are mounted but not installed.** The running copy lives under `/opt/{ecosystem}`
   (`DEPENDABOT_NATIVE_HELPERS_PATH=/opt`). After editing `{ecosystem}/helpers/**`, run the build script inside the
   container: `{ecosystem}/helpers/build`, or `helpers/v2/build` / `helpers/v4/build` for bundler and
   `helpers/v2/build` for composer. Ecosystems with helpers: apm, bun, bundler, composer, go_modules, hex, julia,
   npm_and_yarn, nuget, opentofu, pub, python, sbt, terraform, uv.
4. **Every changed `**/lib/dependabot/**/*.rb` file must start with `# typed: strict` or `# typed: strong`.**
   The "Sorbet Typing Mode Check" fails the PR otherwise, including for existing files below `strict` that you only
   touched. Budget for the upgrade before editing an old file.
5. **`T.untyped` can only shrink.** `script/sorbet-untyped-ratchet` fails if the `Sorbet/ForbidTUntyped` exclude list or
   the `# Offense count` in `.rubocop_todo.yml` grows. Do not add files to that list or regenerate the todo file.
6. **Run Sorbet from the repo root.** The ecosystem images copy only that ecosystem, its gem dependencies, `common` and `updater`; the root
   `Gemfile` and `sorbet/` are not in the image or the dev-shell mounts. The in-container `srb tc` command in
   `code-quality.instructions.md` was not verified against this layout. Treat the root-level CI command as authoritative.
7. **`updater/` is `dependabot-updater/` in containers.** `bin/test --workdir updater` translates it; raw paths do not.
   The updater runs on the bundler image. `updater/spec` is excluded from Sorbet (`sorbet/config`).
8. **Missing VCR cassettes do not fail updater specs** (`updater/README.md`). A green run is not proof the fixture exists.
   Record cassettes for new `vcr: true` specs and never let a spec reach the network.
9. **Python slow specs.** Specs tagged `:slow` in `python` run only in the `python_slow` suite
   (`SUITE_NAME=python_slow`) and are skipped otherwise. `uv/spec/spec_helper.rb` has the same switch, but the CI matrix
   has no slow suite for `uv`, so `:slow` specs there appear not to run in CI. Avoid tagging new `uv` specs `:slow`.
10. **`docker_compose` has no directory.** It ships from `docker/` (`docker/dependabot-docker_compose.gemspec`,
    `docker/lib/dependabot/docker_compose`, `docker/lib/dependabot/shared`). `bin/test docker_compose` maps to `docker/`.
11. **CI warnings are errors.** Suites run with `RAISE_ON_WARNINGS=true` and `CI=true`.
12. **The NuGet submodules must be present.** `nuget/helpers/lib/NuGet.Client` and `dotnet-core` are git submodules;
    CI checks out with `submodules: recursive`.

## Blast radius

- `common/**`, `omnibus/**`, `Dockerfile.updater-core`, `docker-bake.hcl` and `updater/Gemfile*` trigger every
  ecosystem suite (`.github/ci-filters.yml`). Keep changes there small and test at least one dependent ecosystem.
- Gem-level dependencies (from the gemspecs), so a change in the left column can break the right:

  | Changed | Also run |
  | --- | --- |
  | `maven` | `gradle`, `sbt` |
  | `python` | `uv`, `conda`, `pre_commit` |
  | `docker` | `docker_compose`, `helm` |
  | `bundler`, `cargo`, `go_modules`, `npm_and_yarn` | `pre_commit` |

  CI re-runs `gradle` and `sbt` on `maven/**` changes. It does not re-run `uv`, `conda`, `helm` or `pre_commit` when
  their dependencies change, so run those suites yourself.
- Family siblings without a gem dependency (`bun` and `deno` versus `npm_and_yarn`) may duplicate logic. Check them by hand.

## Risky paths: stop and ask a maintainer

Do not change these as a side effect of another task. Propose the change and wait for review.

- **Credentials and network**: `common/lib/dependabot/credential.rb`, `registry_client.rb`, `shared_helpers.rb`,
  `clients/`, `git_metadata_fetcher.rb`, and the git shim setup in `Dockerfile.updater-core`. Credentials reach
  package managers through the proxy. Never log, persist or embed them in files, URLs or fixtures.
- **Error contract**: `common/lib/dependabot/errors.rb` (`fetcher_error_details`, `parser_error_details`,
  `updater_error_details`) maps exceptions to error types consumed outside this repo. Renaming or re-typing is a breaking change.
- **Updater service layer**: `updater/lib/dependabot/api_client.rb`, `job.rb`, `environment.rb`, `service.rb`.
  These talk to an internal API that is not reachable from here, so contract changes cannot be tested in this repo.
- **Supply chain**: `Dockerfile*`, `*/Dockerfile`, `docker-bake.hcl`, `.github/workflows/**`, `.gitmodules`,
  `Gemfile*`, `updater/Gemfile*`, helper lockfiles, and pinned tool versions. Actions are pinned by SHA; keep them pinned.
- **Release and repo policy**: `rakelib/gems.rake`, `bin/bump-version.rb`, `CODEOWNERS`, `.github/ci-filters.yml`,
  `.github/smoke-*`, `.rubocop_todo.yml`, `sorbet/config`.
- **Ownership**: `nuget/` and `dotnet_sdk/` belong to `@dependabot/azure-dev-ops`; everything else to `@dependabot/maintainers`.

## Before you say it is done

1. `bin/test {ecosystem} rubocop` passes, with no new RuboCop exclusions.
2. The specs you changed pass, and a new spec fails without your fix.
3. The non-Ruby steps in `{ecosystem}/script/ci-test` pass if you touched helpers.
4. Dependent ecosystems from the blast radius table pass.
5. Changed `lib` files are `# typed: strict` or `# typed: strong` and add no `T.untyped`.
6. State which of these you could not run. Do not report an unrun check as passing.

## PR conventions

- One commit per logical change; PRs are normally squash-merged (`CONTRIBUTING.md`).
- Fill in `.github/pull_request_template.md`, including how the change was verified.
- Version bumps and new ecosystems also need a GitHub docs PR (`CONTRIBUTING.md`, step 7).
- Resolve review threads after addressing feedback.
