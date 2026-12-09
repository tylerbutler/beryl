# Development guide

This guide covers setting up the workspace, testing, and releasing beryl.

## Prerequisites

| Tool | Purpose |
|------|---------|
| Erlang/OTP | BEAM runtime |
| Gleam | Compiler and tooling |
| [just](https://github.com/casey/just) | Task runner |
| [trellis](https://trellis.tylerbutler.com) | Gleam workspace manager: tasks, versions, and publishing |
| Node.js and pnpm | Website, browser examples, and `just deps` |

Install the pinned Erlang, Gleam, just, and trellis, plus rebar3 and
`licence_audit`, with [mise](https://mise.jdx.dev/):

```bash
mise install
```

`.mise.toml` holds the pinned versions. mise does not install Node.js or
pnpm; use the versions that `website/package.json` names in `engines` and
`packageManager`. CI tests each supported Erlang/OTP release.

## Getting started

```bash
git clone https://github.com/tylerbutler/beryl.git
cd beryl
just deps   # Download Gleam and pnpm dependencies
just test   # Run the workspace tests
```

`just ci` runs the full CI gate, including Playwright browser tests. Install
their browser first; see [Tutorial browser demos](#tutorial-browser-demos).

## Workspace layout

This repository is a trellis-managed workspace. Five packages live under
`packages/`: `beryl_heirloom`, `beryl_protocol`, `beryl`, `beryl_mist`, and
`beryl_ewe`. Runnable examples live in `examples/`. The root `gleam.toml`
holds only the `[tools.trellis]` configuration, and `just` recipes fan out
across the workspace through `trellis run`.

`beryl_protocol` and `beryl_heirloom` use the `workspace` lifecycle and ship
inside beryl through `publish.bundle`, without separate releases. The three
released packages use `git_only`, so Hex uploads stay disabled. Examples and
the codec benchmark are excluded from releases.

## Daily workflow

```bash
just check       # Type check
just test        # Run tests
just beam-check  # Run Dialyzer and Xref against Erlang FFI
just format      # Format code before you commit
```

Before you commit, run `just pr`, an alias for `just ci`, to run the full CI
checks locally. Before you merge to `main`, run `just main` for the extended
checks.

### Commands with side effects

Some commands do more than build and test:

- Dependency setup downloads packages.
- Example hosts can change browser DOM state, write client bundles, or persist
  Durable Object state.
- Documentation generators write files, can run other tools, and look up the
  latest release tag on GitHub.
- Load tests send traffic to the selected target.

Read the directory's contract README before you run its commands. The
[repository layout](README.md#repository-layout) table links each one.

## Testing

### Run tests

```bash
just test                        # All workspace tests
cd packages/beryl && gleam test  # The core package, sequentially
just test-distributed            # Real-node PubSub and presence recovery
just protocol-test               # beryl_protocol on Erlang and JavaScript
just portable-host-test          # Roost fixtures and the Durable Object host
```

The root `just test` command runs the parallel-safe `beryl` tests with
unitest's automatic worker count, capped at four BEAM schedulers to avoid
nested oversubscription, then runs its `serial` tag in a separate sequential
lane. It then runs the EUnit distributed matrix on real Erlang peer nodes.
Package-scoped commands keep the same behavior: `just test beryl` runs all
three core lanes, while `just test beryl_mist` does not run core tests.

`gleam test` uses unitest, which discovers `.gleam` tests only. It does not
run `beryl_presence_distributed_test.erl`. Use `just test-distributed` for that
suite, or `just test beryl` for complete core coverage. The source CI job runs
the three lanes on each supported Erlang/OTP release.

The distributed harness controls peers through standard I/O so test queries
cannot heal a distribution partition. It waits for `pg` membership, snapshot
rounds, and exact entry identities; broadcast barriers make sender-exclusion
and scope-isolation checks deterministic. Each test stops its peers in cleanup
blocks, including on failure. The retirement case waits for the production
60-second retention period, so the suite takes at least one minute.

### Filter tests

unitest runs tests in random order. Pass its arguments after `--` to select
tests or repeat an order:

```bash
gleam test -- --test my_module.my_feature_test  # One test by name
gleam test -- test/my_module_test.gleam:12      # The test at a line
gleam test -- --tag slow                        # Tests with a tag
gleam test -- --seed 123                        # Repeat a random order
```

### Write tests

Tests use unitest as the runner and `gleeunit/should` for assertions:

```gleam
import gleeunit/should
import beryl

pub fn my_feature_test() {
  beryl.some_function("input")
  |> should.equal(expected_output)
}

pub fn error_case_test() {
  beryl.parse("invalid")
  |> should.be_error()
}
```

Tests that observe or change process-wide state must use the `serial` tag:

```gleam
import unitest

pub fn captures_global_telemetry_test() {
  use <- unitest.tag("serial")
  // Test code
}
```

This includes tests that attach `:telemetry` handlers, install the Palabres
capture handler, change node-wide OTP Logger configuration, or deliberately
exercise VM-sensitive restart exhaustion, PubSub scope recovery, or tightly
controlled actor restart and delayed-ack scheduling. Do not tag tests that can
use unique subjects, scopes, socket IDs, or exact mailbox selectors for
isolation.

Run exact caller mailbox and monitor counts inside
`test_helper.with_isolated_caller(timeout_ms, action)`. Delayed messages from
other fixtures must not affect these counts. Create asynchronous fixture apps
inside that private caller, stop them before returning, and consume their
expected terminal events, frames, and closer notifications with exact
selectors. The helper kills the caller on failure or timeout, which also
terminates its linked app supervisors. Do not replace these checks with broad
mailbox drains.

### Tutorial browser demos

Run `just site-demos-test` to build the documentation site and run its
Playwright tests: the three tutorial simulations, their accessibility checks,
and the installation page. After a site build, run
`pnpm --dir website test:demos` to repeat only the browser tests. To select
one test file, append it, such as `e2e/socket-loop.spec.ts`.

The tests start a local preview on port 4329. Stop any other service on that
port before running them. Install Chromium with
`pnpm --dir website exec playwright install chromium` if Playwright reports
a missing browser. Test reports and traces stay in ignored website directories.

## Code and documentation conventions

- Use `Result` types for fallible operations, and handle every case; Gleam
  enforces exhaustive pattern matching.
- Format code with `just format`.
- Keep the public API minimal. Modules listed under `internal_modules` in a
  package's `gleam.toml` are implementation details. Other packages must not
  import them; transports use the `beryl/transport` SPI.
- Document every public function with `///` comments.
- In prose, write the product name as `beryl`, including at sentence starts
  and in headings. Use sentence case for website titles and headings.

### Documentation

The API reference pages under `website/src/content/docs/reference/api/` are
generated from `///` and `////` comments. Edit the Gleam source, then run
`just docs` to regenerate them. `just site-snippets` type-checks the Gleam
snippets in the website, the READMEs, and doc comments.

The website installation example selects the highest published `vMAJOR.MINOR`
tag with `git ls-remote` during rendering. Website builds need Git and network
access to GitHub; they fail if the lookup fails or no minor tag exists. Local
tags and shallow clone depth do not affect the selected ref. Rebuild the
website after publishing a new minor tag to update the example.

### Documentation tender

`.github/workflows/beryl-docs-tender.md` defines the weekly documentation
tender. It also accepts manual dispatch from Actions, but only runs from
`main` for actors with write, maintain, or admin access. It replaces the
disabled unbloat workflow; do not enable a second documentation agent.

Each run compares the last 14 days of source and example changes with the
handwritten docs. It can fix multiple findings in one draft PR, limited to
15 files and 256 KB. Its exclusive file allowlist covers the root README,
package and example READMEs, and selected handwritten website pages. Source
comments, generated API pages, executable MDX, configuration, dependencies,
agent instructions, changelogs, and historical design records are out of
scope. Findings that need those files go in the run report for human review.
The rolling window can miss older drift; this is not a full documentation
audit.

The agent must run `just pr` and confirm that generated API pages have no
diff before requesting publication. The example build regenerates
`examples/collab_docs/priv/static/collab_docs_client.mjs`; the agent restores
only that tracked build artifact from the inspected revision after the checks.
Missing evidence or failed checks blocks
the PR. No findings or an existing tender PR means no changes, not an empty
PR or a routine issue. Validation results belong in the check-run report;
the PR description explains changes and reasons only. Commits from this
workflow have no `Co-authored-by` trailers.

Setup restores the shared CI Gleam dependency cache and pnpm's store cache
for the website and examples lockfiles. It still runs dependency preparation
and frozen Node installs after restoration, so a cache miss or stale entry
does not skip required setup.

The agent and threat detector use Claude Opus 5.5 (`claude-opus-5.5`)
through Copilot.
Inference uses the repository's `COPILOT_GITHUB_TOKEN` secret and requires
that token owner's Copilot plan to permit the model. It does not assume
organization billing through `copilot-requests: write`. The main-agent limit is 200 AIC,
the separate threat-detection limit is 100 AIC, and the daily workflow limit
is 600 AIC. One AIC estimates USD 0.01; Actions compute is separate. The agent
is also limited to 60 turns and a 45-minute agentic step.

Only the downstream publication job uses `RELEASE_APP_ID` and
`RELEASE_APP_PRIVATE_KEY`. The App must be installed on beryl with contents
and pull-request write access. Its short-lived publication token is scoped
to this repository; the underlying App key retains its existing authority.
App-authenticated publication lets normal PR CI run without an extra
empty-commit token. Confirm that CI starts for the published head SHA during
the first authorized run. Secret names alone do not prove valid credentials,
model access, or App installation.

The GitHub Agentic Workflows compiler produces
`.github/workflows/beryl-docs-tender.lock.yml`; do not edit the lock by hand.
Compile source changes with `gh aw compile beryl-docs-tender --strict
--validate --actionlint --no-check-update` and commit both files. The lock
records the compiler version and pinned dependencies. Review its manifest,
permissions, and credential boundaries when updating it. Commit compiler
changes to `.github/aw/actions-lock.json` with the workflow.

Inspect Actions and the result check for failures before retrying. The branch
`agent-docs/<main-sha>` is not overwritten; recover an orphan branch manually
after checking for a published PR. No automatic approval or merge is enabled.
Changing secrets, permissions, or scheduling a live acceptance run is a
separate operator action.

## Dependencies

### Prepare dependencies

`just deps-gleam` uses Node.js to prepare workspace, standalone fixture, and
documentation snippet dependencies in sequence. The shared preparation
includes `scripts/fixtures/heirloom_namespace`, although Trellis excludes it
from the workspace and release graph. Use
`node scripts/prepare-gleam-deps.mjs heirloom_namespace` to prepare only this
fixture. `just namespace-test` prepares its dependencies before a strict clean
build and run. After a version bump, the release workflow runs this check and
commits the fixture lock that Gleam generates with the reference docs.

One `gleam deps download` can leave path dependency state that the next Gleam
command resolves again, even with
[gleam-lang/gleam#6246](https://github.com/gleam-lang/gleam/pull/6246).
Preparation repeats the download until the manifest and fingerprints stop
changing, and it retries Hex rate-limit failures a few times with increasing delays. To check
whether the repeat is still needed, make preparation download once and run
`just deps-test`; its path dependency test fails while the repeat is needed.

CI uses a shared cache to speed up preparation, then transfers the
prepared state to downstream jobs in a workflow artifact. Rerun jobs use the
artifact ID from the dependency job, even when the shared cache has expired.
Artifacts use the repository's retention period; after an artifact expires,
rerun all jobs to prepare dependencies again.
Run `just deps-test` to check cold preparation, changed dependencies, cache reuse,
standalone fixture version bumps, and artifact transfer. CI transfers fixture
manifests and dependency fingerprints with the prepared sources so downstream
jobs use the producer's lock state.

### Update `lattice_presence`

The lockfile pins one `lattice_presence` release, but the requirement in
`packages/beryl/gleam.toml` allows later patch releases. Before merging an
update, check how the new version represents `State` and run
`just test beryl`. Even a patch release can change this private type.

The presence FFI expects `{state, Replica, Context, Clouds, Values, Replicas}`,
with map-backed dictionaries, `{tag, Owner, Clock}` value keys, and `up`/`down`
replica statuses. It relies on that layout for two operations:

- Removing one tracking tag must leave all other fields and registrations
  intact, including entries with the same session, topic, and key.
- A snapshot must contain only the owner's context, cloud, and values, with
  only that owner marked `up`. The public replica lifecycle operations retain
  other replicas' clocks.

An unsupported layout raises `unsupported_lattice_presence_state`.
[tylerbutler/lattice#199](https://github.com/tylerbutler/lattice/issues/199)
tracks public replacements for both operations. The
[FFI reduction plan](docs/gleam-ffi-reduction-plan.md#lattice_presence-conversion)
describes the migration; beryl v1 does not depend on that upstream release.

### Audit dependencies

Local and CI audit tasks use the `licence_audit` release pinned in
`.mise.toml`. Install it with `mise install`; mise selects the self-contained
platform archive and leaves the repository's Erlang version unchanged.

```bash
just audit-licences          # Report licenses and preview the policy
just audit-vulns             # Report known vulnerabilities from OSV
just audit-check             # Enforce licenses and the vulnerability threshold
just audit-check beryl_mist  # Limit the task to one package
just sbom                    # Generate reproducible CycloneDX SBOMs
just sbom beryl_ewe          # Generate one package's SBOM
```

These tasks default to `beryl_heirloom`, `beryl_protocol`, `beryl`,
`beryl_mist`, and `beryl_ewe`. Each command runs in the package directory and
reads its locked manifest. License reports and enforcement use the package's
`[tools.licence_audit]` policy. Examples are not included by default. To
report on an example, pass its package name, such as
`just audit-licences cursor`. Examples need an approved license policy before
license enforcement is useful.

The report tasks do not fail on findings; `audit-check` uses `check --checks=all`
and propagates failures. The policies allow Apache-2.0, ISC, and MIT.
`beryl_heirloom`, `beryl`, `beryl_mist`, and `beryl_ewe` also allow
BSD-3-Clause for their development dependencies.
The default vulnerability threshold is `high`; unknown severity does not
block. CI runs `audit-check` after dependency preparation for source-relevant
changes, including changes to the CI workflow. `just ci` also runs this gate.
License violations, blocking vulnerabilities, and network errors fail the gate.

License reports cover locked Hex dependencies, not Git or local path sources.
Vulnerability reports cover Hex and GitHub dependencies; other sources are
skipped. This does not audit npm dependencies. OSV requires network access;
an unavailable service means the audit is incomplete.

`just sbom` writes `packages/<package>/build/sbom.cdx.json`. Each document
describes the package's full locked graph, including development dependencies
with their CycloneDX scopes and local workspace components. The command does
not enforce license or vulnerability policy. Reproducible generation requires locked archive metadata
and Hex publication checks for local name/version pairs. Missing evidence
fails generation. A local component's publication identity does not prove that
its source matches a Hex archive.

CI uploads the SBOMs in the `sboms-<run-attempt>` artifact for source-relevant
changes, using GitHub's default retention. The publish workflow attaches
`<package>-v<version>.cdx.json` to matching exact package releases.
`beryl_heirloom` and `beryl_protocol` remain bundled packages; they have CI
SBOMs but no standalone releases.

The trusted main-branch publish job signs provenance for the exact SBOM
asset bytes before upload. On a retry, it verifies existing provenance
against the same source commit and signer workflow before reusing it.
To verify a downloaded release SBOM, supply the release tag's commit:

```bash
TAG=beryl-v1.2.3  # The release whose SBOM you downloaded
RELEASE_SHA="$(git rev-parse "$TAG^{commit}")"
gh attestation verify "$TAG.cdx.json" \
  --repo tylerbutler/beryl \
  --signer-workflow tylerbutler/beryl/.github/workflows/publish.yml \
  --source-digest "$RELEASE_SHA" --source-ref refs/heads/main \
  --deny-self-hosted-runners
```

This verifies the SBOM document's provenance. It does not associate the
document with a binary, deployment, or GitHub's automatic source archive.
The workflow signs release SBOM assets only; it leaves PR and CI artifacts
unsigned. These inventories do not cover npm dependencies or a deployed
BEAM runtime.

Use `mise exec -- licence_audit --version` to see the installed version.
If Hex metadata requests time out, the license audit is incomplete. Retry the
task without changing the policy; report-task success alone does not mean
that all metadata was fetched.

## Codec benchmarks

The optional `beryl_codec_bench` workspace member measures Phoenix text and
binary codec calls. From the repository root:

```bash
just bench-codec-deps    # Install the mise-managed Elixir toolchain and package deps
just bench-codec-check   # Strict build and fixture checks, without measurements
just bench-codec         # Run time, heap allocation, and reduction measurements
```

Elixir is pinned in `benchmarks/codec/.mise.toml`, not in the root toolchain.
Normal dependency preparation, builds, tests, docs, lint, and releases exclude
the benchmark; formatting and cleanup include it. The dependency script also
accepts explicit package names, such as
`node scripts/prepare-gleam-deps.mjs beryl_codec_bench`.

See the [codec benchmark guide](benchmarks/codec/README.md) for the input
matrix, setup requirements, and measurement limits. Use the
[k6 suite](load/README.md) for whole-system load measurements.

## Shutdown acknowledgement workload

Run the opt-in router workload from `packages/beryl`:

```bash
gleam run -m runtime_stop_test
```

It reports three native router reduction samples at each of 16, 64, 256, and
1024 sockets. Socket actors stay suspended during the measured interval, which
covers acknowledgement processing, the single phase-two fan-out, and a router
reply barrier. Setup, the initial stop request, state inspection, and teardown
are outside that interval. Record the Gleam and OTP versions and scheduler
settings with results. These samples do not establish a socket capacity or a
shutdown timeout threshold.

## Commit messages

This project uses [Conventional Commits](https://www.conventionalcommits.org/):

```
<type>(<scope>): <description>

[optional body]

[optional footer(s)]
```

commitlint checks pull request titles against `.commitlintrc.json`. It also
limits the header length and rejects a trailing period.

### Types

| Type | Description |
|------|-------------|
| `feat` | New feature |
| `fix` | Bug fix |
| `docs` | Documentation only |
| `style` | Code style (formatting) |
| `refactor` | Code refactoring |
| `perf` | Performance improvement |
| `test` | Adding or updating tests |
| `build` | Build system changes |
| `ci` | CI/CD changes |
| `chore` | Maintenance tasks |
| `release` | Release preparation |
| `revert` | Reverts an earlier commit |

### Examples

```bash
feat(channel): add support for binary messages
fix(presence): handle concurrent leave/join correctly
docs: update installation instructions
test: add edge case tests for topic matching
```

## Release process

Releases are driven by trellis changelog fragments (TOML files in
`.changes/unreleased/` with `package`, `kind`, and `body` fields). Commit
types do not choose versions.

### When a fragment is required

Add a fragment for user-facing code changes: a released package's public API,
observable behavior, or runtime dependency requirements. Do not add fragments
for documentation-only changes, including package documentation and `///` or
`////` source comments. In a mixed PR, document only the user-facing code/API
changes, not its documentation-only parts. Write consumer-visible
`beryl_protocol` and `beryl_heirloom` changes as `beryl` fragments, because
beryl bundles both packages.

Development, test, CI, tooling, website, example, and benchmark changes need
no fragment. Neither do internal refactors or formatting with no
consumer-visible effect. Use the `changelog-authoring` skill for the fragment
format, sentence heading and paragraphs, package/kind choices, and previews.
The `[tools.trellis.changelog]` templates in `gleam.toml` render each entry
as an H4 Markdown heading (`####`) followed by paragraphs, without a list
marker. They also format generated dependency entries and separate entries
with a blank line.

### Steps

1. Make changes following the commit message convention.
2. Add an entry when required, following the `changelog-authoring` skill.
   `just change <package> <kind> "<body>"` creates the fragment; inspect the
   rendered prose with `trellis changelog check --base origin/main --format json`.
   The configured check is advisory for missing entries but rejects invalid
   files.
3. Push to a feature branch and create a PR.
4. After merge, the release workflow runs `just release-pr`, which uses
   `trellis release pr` to select versions and regenerate package changelogs.
   The wrapper validates the standalone consumer lock and API reference before
   Trellis commits and pushes `release/pending`.
5. Merging the release PR creates per-package tags (`beryl-v1.2.3`) and GitHub
   releases. The `git_only` lifecycle disables Hex.pm publishing for stable
   releases and candidates. Keep publication commands and Hex write
   credentials out of the release workflows.

Useful commands: `just version-plan` previews the next versions;
`just doctor` validates workspace invariants.

### Release candidates

Use the Release PR workflow's manual inputs to change release mode.
Set `pre` to a label such as `rc` to enter or continue a candidate cycle.
Use `none` to promote the current candidates to stable versions. Leave it empty
to resume pending intent or continue committed candidates. With neither,
Trellis prepares a stable release.

Each package keeps its own version. The optional `versions` input accepts
comma-separated targets, such as `beryl=1.0.0,beryl_mist=0.5.0`.
Use base versions without an RC suffix. Promotion takes the current
candidate's base version; do not also set a target for that package.
`beryl_protocol` and `beryl_heirloom` remain workspace members bundled with
beryl and take no independent release target. Examples and benchmarks remain excluded.

Preview a release without writing files or contacting GitHub:

```bash
just version-plan --pre rc --set beryl=1.0.0 --set beryl_mist=0.5.0
just version-plan --pre rc
just version-plan --pre none
```

To prepare the PR from a clean, current local `main`, use
`just release-pr --pre rc --set beryl=1.0.0 --set beryl_mist=0.5.0` or
`just release-pr --pre none`. These commands push `release/pending` and create or
update its PR. They do not merge, tag, or publish.

The `[tools.trellis.release]` settings enable native intent resumption,
automatic candidate continuation, and skipping unchanged release content.
On later pushes to main, Trellis preserves an open release PR's mode and
targets. After a candidate merges, release-owned source or fragment changes
allow another candidate. Unrelated documentation and excluded example changes
do not repeat candidates. Use `--force` to prepare unchanged content; it does
not bypass validation. Stable promotion requires an explicit `--pre none`.

Each candidate includes only new changes. Trellis moves its fragments from
`unreleased` into `.changes/<package>/v<prerelease>.toml` archives; commit those
archives with the changelog sections. Promotion combines the target version's
candidate archives and remaining fragments into the final changelog.
Trellis reads candidate baselines and release inputs from Git history.

### Release preparation

The workflow and `just release-pr` call Trellis with
`--prepare-command "just namespace-test && just site-reference"`.
These recipes refresh the fixture lock and reference pages after version
application. Trellis commits the generated files with the version changes in
the same release commit, and a failed command prevents the push.

Trellis also runs the command when release inputs are unchanged, and repairs
stale generated files on an open release PR. If the pending PR or its branch
changed during a run, Trellis stops; inspect the current state before you
retry, because the command does not retry or overwrite concurrent edits. With
no release plan, Trellis skips the command. For an unchanged merged candidate,
changed generated files require an explicit `--force`. Failed local generation
can leave files for inspection; the recipes do not reset or clean the checkout.

Trellis can report that a push succeeded but finalization is incomplete. The
release commit is then complete, but its PR metadata may not be. See the
[trellis documentation](https://trellis.tylerbutler.com) for how preparation
and finalization work.

### Tags and GitHub releases

`publish.primary_package = "beryl"` keeps the highest published stable beryl
release as GitHub's Latest. Secondary releases, prereleases, and older
maintenance releases do not replace it. Serialize release publishers so that
two runs do not update Latest at once.

Candidate tags use full package versions, such as `beryl-v1.0.0-rc.0`.
Trellis marks their GitHub releases as prereleases. Candidates do not update
the repository's moving minor series tag; stable releases do.

### 1.0 release checklist

One-time steps to perform in the same PR that tags `v1.0.0`:

- Remove (or rewrite) the "beryl is not yet 1.0" callout.
  - The READMEs use identical wording, so one find-and-replace covers them:
    `README.md` and each `packages/*/README.md`.
  - `SECURITY.md` uses the same wording except for its last sentence.
  - The website uses a shorter "Stability" note with a link to the stability
    policy in `website/src/content/docs/`: `index.mdx`, `installation.mdx`,
    and `reference/index.md`. The policy section itself is
    `reference/index.md#versioning-before-10`.
- Confirm the documented Gleam version requirement in
  `website/src/content/docs/installation.mdx`. The documented requirement is
  deliberately higher than the `gleam` constraint in each package's
  `gleam.toml`: consumers need a Gleam release that supports the `path` field
  on Git dependencies, not only one that compiles beryl. If beryl is published
  to Hex, that consumer-side requirement goes away and the docs should drop
  back to the manifest constraint.
- Verify the publish tarball with `gleam export hex-tarball` before tagging.

## Troubleshooting

### Build errors

```bash
# Clean build artifacts and rebuild
just clean
just deps
just build
```

### Test failures

```bash
gleam test -- --test my_module.my_feature_test  # Rerun one failing test
gleam test -- --seed 123                        # Repeat the order that failed
```

unitest prints a `Seed:` line with each run's results, so you can repeat an
order-dependent failure.

### Dependency problems

Run `just deps` again; it prepares every workspace member and fixture. To
update a dependency, run `gleam deps update <package>` in the package
directory, run `just deps`, and commit the changed `manifest.toml`. Run
`gleam deps outdated` in a package directory to list newer releases.

## Getting help

- Check the [Gleam documentation](https://gleam.run/documentation/).
- Join the [Gleam Discord](https://discord.gg/Fm8Pwmy).
- [Open an issue](https://github.com/tylerbutler/beryl/issues) on GitHub.
