# Development Guide

This document provides detailed instructions for developing and contributing to this project.

## Prerequisites

Ensure you have the following installed:

| Tool | Version | Purpose |
|------|---------|---------|
| Erlang/OTP | 27.2.1+ | BEAM runtime |
| Gleam | 1.16.0+ | Compiler and tooling |
| just | 1.50.0+ | Task runner |
| [trellis](https://trellis.tylerbutler.com) | 1.8.0+ | Gleam workspace manager (tasks, versions, publishing) |

**Recommended:** Use [mise](https://mise.jdx.dev/) with the provided
`.mise.toml` file. It pins Erlang 28, Gleam, just, trellis, rebar3, and
licence_audit. CI matrix-tests Erlang 27 and 28.

This repository is a trellis-managed workspace: five packages live under
`packages/`: `beryl_heirloom`, `beryl_protocol`, `beryl`, `beryl_mist`, and
`beryl_ewe`, with runnable examples in `examples/` and a root `gleam.toml`
holding only the `[tools.trellis]` configuration. `beryl_protocol` and
`beryl_heirloom` use the `workspace` lifecycle and ship inside beryl through
`publish.bundle`, without separate
releases. The three released packages use `git_only`; Hex uploads stay disabled.
`publish.primary_package = "beryl"` keeps the highest published stable beryl
release as GitHub's Latest. Secondary releases, prereleases, and older
maintenance releases do not replace it. Serialize release publishers to avoid
concurrent Latest updates.
Write consumer-visible protocol and heirloom changelog fragments for `beryl`.
`just` recipes fan out across the workspace through `trellis run`.
Use `just protocol-test` for the shared Erlang/JavaScript suite and
`just portable-host-test` for the Roost/Durable Object host.

```bash
mise install
```

## Getting Started

```bash
# Clone the repository
git clone <repo-url>
cd beryl

# Install dependencies
just deps

# Verify everything works
just ci
```

`just deps-gleam` uses Node.js 22.12+ to prepare workspace, standalone fixture,
and documentation snippet dependencies in sequence. The shared preparation
includes `scripts/fixtures/heirloom_namespace`, although Trellis excludes it
from the workspace and release graph. Use
`node scripts/prepare-gleam-deps.mjs heirloom_namespace` to prepare only this
fixture. `just namespace-test` prepares its dependencies before a strict clean
build and run. After a version bump, the release workflow runs this check and
commits the fixture lock that Gleam generates with the reference docs.

Gleam 1.18.1 updates only one changed path
dependency fingerprint per call. Preparation repeats until the manifest and
fingerprints stop changing, retries Hex rate-limit failures with bounded
backoff. Remove this repeated preparation when the pinned Gleam release includes
[gleam-lang/gleam#6246](https://github.com/gleam-lang/gleam/pull/6246).

CI uses a shared cache to speed up preparation, then transfers the
prepared state to downstream jobs in a workflow artifact. Rerun jobs use the
artifact ID from the dependency job, even when the shared cache has expired.
Artifacts use the repository's retention period; after an artifact expires,
rerun all jobs to prepare dependencies again.
Run `just deps-test` to check cold preparation, changed dependencies, cache reuse,
standalone fixture version bumps, and artifact transfer. CI transfers fixture
manifests and dependency fingerprints with the prepared sources so downstream
jobs use the producer's lock state.

### Codec benchmarks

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

## Development Workflow

### Daily Development

```bash
# Check your code compiles
just check

# Run tests
just test

# Run Dialyzer and Xref against Erlang FFI
just beam-check

# Format code (do this before committing)
just format
```

### Before Committing

```bash
# Run full CI checks locally
just pr
```

### Dependency audits

Local and CI audit tasks use `licence_audit` v1.0.0-rc.3, a release candidate
pinned in `.mise.toml`. This version adds local path dependencies to SBOMs.
It replaces `check --vulns` with `check --checks=all` for combined enforcement.
Install it with `mise install github:tylerbutler/licence_audit`. mise selects
the self-contained platform archive; the repo's Erlang version is unchanged.

```bash
just audit-licences          # Report licences and preview the existing policy
just audit-vulns             # Report known vulnerabilities from OSV
just audit-check             # Enforce licences and the vulnerability threshold
just audit-check beryl_mist  # Limit the task to one package
just sbom                   # Generate five reproducible CycloneDX 1.6 SBOMs
just sbom beryl_ewe          # Generate one package's SBOM
```

These tasks default to `beryl_heirloom`, `beryl_protocol`, `beryl`,
`beryl_mist`, and `beryl_ewe`. Each command runs in the package directory and
reads its locked manifest. Licence reports and
enforcement use its existing `[tools.licence_audit]` policy.
Examples are not included by default. To report on an example, pass its
package name, such as `just audit-licences cursor`.
Examples need an approved licence policy before licence enforcement is useful.

The report tasks do not fail on findings; `audit-check` uses `check --checks=all`
and propagates failures. The policies allow Apache-2.0, ISC, and MIT.
`beryl_heirloom`, `beryl`, `beryl_mist`, and `beryl_ewe` also allow
BSD-3-Clause for their development dependencies.
The default vulnerability threshold is `high`; unknown severity does not
block. CI runs `audit-check` after dependency preparation for source-relevant
changes, including changes to the CI workflow. `just ci` also runs this gate.
Licence violations, blocking vulnerabilities, and network errors fail the gate.

Licence reports cover locked Hex dependencies, not Git or local path sources.
Vulnerability reports cover Hex and GitHub dependencies; other sources are
skipped. This does not audit npm dependencies. OSV requires network access;
an unavailable service means the audit is incomplete.

`just sbom` writes `packages/<package>/build/sbom.cdx.json`. Each document
describes the package's full locked graph, including development dependencies
with their CycloneDX scopes and local workspace components. The command
does not enforce licence or vulnerability policy. Reproducible generation
requires locked archive metadata and Hex publication checks for local
name/version pairs. Missing evidence fails generation. A local component's
publication identity does not prove that its source matches a Hex archive.

CI uploads the five files in the `sboms-<run-attempt>` artifact for
source-relevant changes, using GitHub's default retention. The publish
workflow attaches `<package>-v<version>.cdx.json` to matching exact package
releases. `beryl_heirloom` and `beryl_protocol` remain bundled packages;
they have CI SBOMs but no standalone releases.

The trusted main-branch publish job signs provenance for the exact SBOM
asset bytes before upload. On a retry, it verifies existing provenance
against the same source commit and signer workflow before reusing it.
To verify a downloaded release SBOM, supply the release tag's commit:

```bash
RELEASE_SHA="$(git rev-parse 'beryl-v0.6.2^{commit}')"
gh attestation verify beryl-v0.6.2.cdx.json \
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
If Hex metadata requests time out, the licence audit is incomplete. Retry the
task without changing the policy; report-task success alone does not mean
that all metadata was fetched.

### Before Merging to Main

```bash
# Run extended checks
just main
```

## Code Style

### Formatting

This project uses Gleam's built-in formatter. Format your code before committing:

```bash
just format
```

### Error Handling

Always use Result types for fallible operations:

```gleam
// Good
pub fn parse(input: String) -> Result(Value, ParseError)

// Avoid: functions that can fail but don't return Result
pub fn parse(input: String) -> Value  // Don't do this
```

### Pattern Matching

Gleam enforces exhaustive pattern matching. Handle all cases:

```gleam
case result {
  Ok(value) -> handle_success(value)
  Error(ParseError(msg)) -> handle_parse_error(msg)
  Error(ValidationError(field)) -> handle_validation_error(field)
}
```

### Documentation

The website installation example selects the highest published `vMAJOR.MINOR`
tag with `git ls-remote` during rendering. Website builds need Git and network
access to GitHub; they fail if the lookup fails or no minor tag exists. Local
tags and shallow clone depth do not affect the selected ref. Rebuild the
website after publishing a new minor tag to update the example.

Document all public functions with `///` comments:

```gleam
/// Parses the input string into a Value.
///
/// ## Examples
///
/// ```gleam
/// parse("hello")
/// // -> Ok(Value("hello"))
/// ```
///
/// ## Errors
///
/// Returns `ParseError` if the input is malformed.
pub fn parse(input: String) -> Result(Value, ParseError)
```

## Testing

### Measuring line coverage

Use [Penlight](https://penlight.hexdocs.pm/) for an opt-in Erlang coverage run:

```bash
just coverage             # All five library packages
just coverage beryl_ewe    # One package
```

Open `packages/<package>/build/coverage/index.html` for the source report.
Keep the adjacent `index.html_files/` directory with it when sharing.
The same directory contains `results.json` with test outcomes and line counts.
Git ignores these reports.

Penlight runs public zero-argument `_test` functions in name order, one test
process at a time. The recipe limits each VM to four schedulers and allows
30 seconds per test. It continues to the other packages after a failure,
then returns a failing exit status. Keep using `just test` for the normal
unitest lanes and the distributed EUnit tests.

Treat these measurements as an investigation, not a CI threshold. Penlight
0.3.0 rewrites test calls to add diagnostic stack frames. This causes
`diagnostic_test.rescue_limits_frames_and_omits_stack_arguments_and_metadata_test`
to fail under Penlight even without coverage; it passes under unitest.
Three `beryl_heirloom` tests that send callbacks to peer nodes fail with
`Badfun`: the peer loads the on-disk test module, which differs from
Penlight's rewritten module. The unnamed-label test also fails with coverage
disabled. These failures do not occur with the normal runner.
Successful tests can also produce OTP crash reports because Penlight exits
their processes with `{penlight_result,pass}`.

The report counts Gleam source lines in the selected package, including
generated wrappers for `@external` functions. Gleam callers can bypass those
wrappers, so an uncovered declaration does not prove that the foreign
implementation lacks tests. Penlight does not measure Erlang FFI source,
distributed EUnit tests, or code exercised in another package's suite.
Run each package to measure its own sources. This command uses OTP 28;
Penlight's documentation lists OTP 29 as its verified Erlang runtime.

See the [standalone Penlight reproductions](scripts/repros/penlight/README.md)
for isolated runner failures and the external-wrapper coverage defect.

### Running Tests

```bash
# Run all tests
just test

# Run the core package sequentially
cd packages/beryl && gleam test

# Run real-node PubSub and presence recovery from the repository root
just test-distributed

# Run with verbose output
gleam test -- --verbose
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
the three lanes on both Erlang 27 and 28.

The distributed harness controls peers through standard I/O so test queries
cannot heal a distribution partition. It waits for `pg` membership, snapshot
rounds, and exact entry identities; broadcast barriers make sender-exclusion
and scope-isolation checks deterministic. Each test stops its peers in cleanup
blocks, including on failure. The retirement case waits for the production
60-second retention period, so the suite takes at least one minute.

### Updating `lattice_presence`

The lockfile pins `lattice_presence` 2.0.0, but the dependency requirement
allows any 2.0.x release. Before merging an update, check how the new version
represents `State` and run `just test beryl`. Even a patch release can change
this private type.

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

### Tutorial browser demos

Run `just site-demos-test` to build the documentation site and test its three
tutorial simulations with Playwright. After a site build, run
`pnpm --dir website test:demos` to repeat only the browser tests. To select
one demo, append its test file, such as `e2e/socket-loop.spec.ts`.

The tests start a local preview on port 4329. Stop any other service on that
port before running them. Install Chromium with
`pnpm --dir website exec playwright install chromium` if Playwright reports
a missing browser. Test reports and traces stay in ignored website directories.

### Writing Tests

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

Filter tests by name, file, line, or tag by passing unitest arguments after
`--`:

```bash
gleam test -- --test my_module.my_feature_test
gleam test -- test/my_module_test.gleam:12
gleam test -- --tag slow
```

## Commit Messages

This project uses [Conventional Commits](https://www.conventionalcommits.org/):

```
<type>(<scope>): <description>

[optional body]

[optional footer(s)]
```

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

### Examples

```bash
feat(channel): add support for binary messages
fix(presence): handle concurrent leave/join correctly
docs: update installation instructions
test: add edge case tests for topic matching
```

## Release Process

Releases are driven by trellis changelog fragments (TOML files in
`.changes/unreleased/` with `package`, `kind`, and `body` fields).

### When a fragment is required

Add a fragment for user-facing code changes: a released package's public API,
observable behavior, or runtime dependency requirements. Do not add fragments
for documentation-only changes, including package documentation and `///` or
`////` source comments. In a mixed PR, document only the user-facing code/API
changes, not its documentation-only parts.

Development, test, CI, tooling, website, example, and benchmark changes need
no fragment. Neither do internal refactors or formatting with no
consumer-visible effect. Use the `changelog-authoring` skill for the fragment
format, sentence heading and paragraphs, package/kind choices, and previews.
The `[tools.trellis.changelog]` templates in `gleam.toml` render each entry
as an H4 Markdown heading (`####`) followed by paragraphs, without a list
marker. They also format generated dependency entries and separate entries
with a blank line.

### Steps

1. Make changes following the commit message convention
2. Add an entry when required, following the `changelog-authoring` skill.
   `just change <package> <kind> "<body>"` creates the fragment; inspect the
   rendered prose with `trellis changelog check --base origin/main --format json`.
   The configured check is advisory for missing entries but rejects invalid files
3. Push to a feature branch and create a PR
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
Release preparation no longer writes `.changes/release.toml` and removes an
existing file from the generated release commit.

The workflow and `just release-pr` call Trellis with
`--prepare-command "just namespace-test && just site-reference"`.
These existing recipes refresh the fixture lock and reference pages after
version application. Trellis stages the generated files with the version
changes in the same release commit. A failed command prevents the push.
Trellis stages all changes from the command; there is no separate output-path
restriction.

Trellis also runs the command for unchanged release inputs. It validates an
open, same-repository pending PR and its remote head before repairing stale
artifacts with a child commit and an explicit SHA lease. A clean rerun leaves
the branch and PR unchanged. Genuine head changes, closed or retargeted PRs,
and unrelated failures stop preparation. Inspect the current state before
retrying; the command does not retry or overwrite concurrent edits.
With no release plan, Trellis skips the command. For an unchanged merged
candidate, changed generated files require an explicit `--force`; the
command does not add force or promotion options.

After updating an existing release branch, Trellis waits for GitHub to report
the pushed head, with at most six reads one second apart. It accepts only
the previously verified head while waiting. Unexpected heads or PR identity
changes stop finalization. An API failure or convergence timeout can leave a
complete release commit with unfinished PR metadata. Trellis reports that the
push succeeded but finalization remains incomplete and emits no success
output. Failed local generation can leave files for inspection; the recipes
do not reset or clean the checkout.

Native preparation and convergence first shipped in
[Trellis 1.5.0](https://github.com/tylerbutler/trellis/releases/tag/v1.5.0);
the repository pins
[1.6.1](https://github.com/tylerbutler/trellis/releases/tag/v1.6.1).

Candidate tags use full package versions, such as `beryl-v1.0.0-rc.0`.
Trellis marks their GitHub releases as prereleases. Candidates do not update
the repository's moving minor series tag; stable releases do.

### 1.0 release checklist

One-time steps to perform in the same PR that tags `v1.0.0`:

- Remove (or rewrite) the "beryl is not yet 1.0 / API is unstable" callout.
  The wording is identical everywhere it appears, so one find-and-replace
  covers all of them:
  - `README.md`, `packages/beryl/README.md`, `packages/beryl_mist/README.md`,
    `packages/beryl_ewe/README.md`
  - `website/src/content/docs/`: `introduction.md`, `installation.md`,
    `quick-start.mdx`, `examples.mdx`, `reference/index.md` (the last one
    keeps its trailing "See the Stability policy" pointer)
- Confirm the documented Gleam version requirement in `README.md` and
  `website/src/content/docs/installation.md`. Note that the documented
  requirement (1.18+) is deliberately higher than the `gleam` constraint in each
  package's `gleam.toml` (1.13+): 1.18 is what *consumers* need for the
  `path` field on git dependencies, not what beryl needs to compile. If beryl is
  published to Hex, that consumer-side requirement goes away and the docs should
  drop back to the manifest constraint.
- Verify the publish tarball with `gleam export hex-tarball` before tagging.

## Troubleshooting

### Build Errors

```bash
# Clean build artifacts and rebuild
just clean
just deps
just build
```

### Test Failures

```bash
# Run a specific test
gleam test -- --filter "test_name"

# Run with more output
gleam test -- --verbose
```

### Dependency Issues

```bash
# Update dependencies
gleam deps update

# Check for outdated dependencies
gleam deps list
```

## Getting Help

- Check the [Gleam documentation](https://gleam.run/documentation/)
- Join the [Gleam Discord](https://discord.gg/Fm8Pwmy)
- Open an issue on GitHub
