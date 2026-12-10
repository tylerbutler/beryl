# beryl

## Project Overview

Type-safe real-time channels and presence for Gleam, targeting the Erlang
(BEAM) runtime. The repository is a [trellis](https://trellis.tylerbutler.com)-managed
monorepo with three releasable packages and two bundled workspace packages:

- **`packages/beryl_protocol`**: Pure channel protocol transitions for Erlang
  and JavaScript. Hosts own I/O, authorization, scheduling, and application work.
- **`packages/beryl_heirloom`**: Typed ETS tables, heirs, and ownership transfers
  for Erlang. No beryl dependency; bundled with beryl without a separate release.
- **`packages/beryl`** — raw app dispatch plus `beryl/channel` (runtime,
  typed events/effects, presence, PubSub, wire protocol, abuse controls,
  transport SPI)
- **`packages/beryl_mist`** — Mist WebSocket transport (module `beryl_mist`),
  built on the public `beryl/transport` SPI and `beryl/transport/server`
- **`packages/beryl_ewe`** — Ewe WebSocket transport (module `beryl_ewe`),
  built on the same public transport SPI; mirrors the `beryl_mist` API

The root `gleam.toml` is workspace configuration only (`[tools.trellis]`);
per-package manifests live in each package directory.

## Build Commands

Run gleam commands inside a package directory, or use trellis/just from the
root to fan out across the workspace:

```bash
trellis run build        # Compile all packages (in dependency order)
trellis run test         # Run tests in all packages
trellis run check        # Type check
trellis run format       # Format code
trellis run docs         # Build Gleam docs (packages only)
trellis doctor           # Validate workspace invariants
```

## Just Commands

```bash
just deps         # Download dependencies (gleam + pnpm workspaces)
just build        # trellis run build
just build-strict # trellis run build --strict
just test         # trellis run test (scope: `just test beryl_mist`)
just protocol-test # strict build and pure tests on both targets
just portable-host-test # Roost fixtures and Durable Object integration tests
just format       # trellis run format
just format-check # trellis run format --check
just check        # trellis run check
just lint         # trellis run lint (glinter; packages only)
just doctor       # trellis doctor
just docs         # Gleam docs + website reference regeneration
just change P K B # trellis changelog new --package P --kind K --body B
just version-plan # Preview next versions from unreleased fragments
just ci           # Run all CI checks (format, check, test, build, examples)
just pr           # Alias for ci (use before PR)
just main         # Extended checks for main branch
just clean        # Remove build artifacts
just bench-codec-deps  # Install optional mise-managed codec benchmark tools and deps
just bench-codec-check # Strict benchmark build and fixture checks
just bench-codec       # Run codec microbenchmarks locally
```

## Codec benchmarks

Codec benchmarks use a local mise configuration for Elixir and the root
BEAM toolchain. Default dependency preparation, build, check, test, lint,
docs, and release tasks exclude them; formatting and cleanup include them.
See [benchmarks/codec/README.md](benchmarks/codec/README.md) for setup and
measurement limits.

## Project Structure

```
gleam.toml                         # Workspace config only ([tools.trellis])
packages/
├── beryl_heirloom/                # Typed ETS ownership (bundled with beryl)
├── beryl_protocol/                # Portable protocol core (Erlang and JavaScript)
├── beryl/                         # Core library package
│   ├── gleam.toml
│   ├── src/
│   │   ├── beryl.gleam            # Main public API (config, supervised, stop, broadcast)
│   │   ├── beryl_error_ffi.erl    # Erlang error descriptions
│   │   ├── beryl_ffi.erl          # Erlang process and callback helpers
│   │   ├── beryl_presence_read_ffi.erl  # ETS presence read model
│   │   ├── beryl_presence_state_ffi.erl # Presence state interop
│   │   ├── beryl_pubsub_ffi.erl   # Small PubSub startup and OTP compatibility FFI
│   │   ├── beryl_pubsub_supervisor.erl # PubSub scope supervision
│   │   ├── beryl_telemetry_ffi.erl # Telemetry and mailbox measurements
│   │   ├── beryl_work_queue_ffi.erl # Work queue storage and accounting
│   │   └── beryl/
│   │       ├── app_supervisor.gleam # App supervision (internal)
│   │       ├── atomic_token.gleam # Single-use admission tokens (internal)
│   │       ├── channel.gleam      # Typed channel composition API
│   │       ├── connection_limit.gleam  # Connection limit enforcement (internal)
│   │       ├── error.gleam        # Shared error types/helpers
│   │       ├── group.gleam        # Named channel groups
│   │       ├── internal.gleam     # Internal helpers (internal)
│   │       ├── log.gleam          # Logging helpers (internal)
│   │       ├── outbound_budget.gleam # Outbound frame/byte accounting (internal)
│   │       ├── overload.gleam     # Admission errors and queue limits
│   │       ├── presence.gleam     # Presence tracking (CRDT-backed actor)
│   │       ├── pubsub.gleam       # Public PubSub abstraction (pg-based)
│   │       ├── pubsub_membership.gleam # Membership and recovery actor (internal)
│   │       ├── pubsub_native.gleam # pg and raw-send wrappers (internal)
│   │       ├── rate_limit.gleam   # Rate limiting helpers (internal)
│   │       ├── runtime.gleam      # App-dispatch socket/topic runtime (internal)
│   │       ├── snapshot.gleam     # Runtime snapshot API
│   │       ├── socket.gleam       # Typed app-dispatch events, effects, refs, and senders
│   │       ├── telemetry.gleam    # Telemetry schema (internal)
│   │       ├── topic.gleam        # Topic pattern matching
│   │       ├── transport.gleam    # Public transport SPI (used by beryl_mist/beryl_ewe)
│   │       ├── wire.gleam         # Wire protocol (JSON encode/decode)
│   │       ├── work_queue.gleam   # Work admission and lifecycle (internal)
│   │       ├── presence/wire.gleam    # Presence wire format helpers
│   │       ├── transport/origin.gleam # Origin policies and checks
│   │       ├── transport/server.gleam # Shared upgrade, connection, and frame lifecycle
│   │       └── wire/codec.gleam   # Wire codec helpers
│   └── test/                      # Core tests + Erlang test FFI helpers
├── beryl_mist/                    # Mist WebSocket transport package
│   ├── gleam.toml                 # depends on beryl by path
│   ├── src/beryl_mist.gleam       # Transport implementation
│   └── test/                      # Transport/contract tests + WS client FFI
└── beryl_ewe/                     # Ewe WebSocket transport package
    ├── gleam.toml                 # depends on beryl by path
    ├── src/beryl_ewe.gleam        # Transport implementation
    └── test/                      # Transport/handler tests + WS client FFI
examples/                          # Runnable example apps (workspace members,
                                   # excluded from release) + pnpm/Playwright e2e
benchmarks/codec/                  # Opt-in codec benchmarks (workspace member,
                                   # excluded from release)
website/                           # Astro/Starlight docs site (not a member)
.changes/unreleased/               # trellis changelog fragments (TOML)
```

## Architecture

### Core Layers

1. **App Dispatch Runtime** (`beryl`, `beryl/socket`, internal `beryl/runtime`)
2. **PubSub** (`beryl/pubsub`) - pg-based process groups
3. **Presence** - CRDT-backed actor using `lattice_presence/presence_state` (`beryl/presence`)
4. **Groups** (`beryl/group`) - Named channel groups for broadcast
5. **Transport SPI** (`beryl/transport` and its submodules) - public contract
   for transports; `beryl_ewe` and `beryl_mist` use `beryl/transport/server`
   for shared upgrade, connection, and frame handling. See the Transport SPI
   Contract in `AGENTS.md` for the lifecycle and lower-level ownership rules.

### Dependencies

#### packages/beryl (runtime)
- `gleam_stdlib`, `gleam_erlang`, `gleam_otp`, `gleam_json`, `gleam_crypto`
- `lattice_presence` - Presence CRDTs
- `palabres` - Logging

#### packages/beryl_mist (runtime)
- `beryl` (path dep; rewritten to a Hex requirement at publish)
- `mist`, `gleam_http` - HTTP/WebSocket server integration
- `gleam_stdlib`, `gleam_erlang`, `gleam_crypto`

#### packages/beryl_ewe (runtime)
- `beryl` (path dep; rewritten to a Hex requirement at publish)
- `ewe`, `gleam_http` - HTTP/WebSocket server integration
- `gleam_stdlib`, `gleam_erlang`, `gleam_crypto`

#### Development
- `gleeunit` - Testing framework
- git-sourced test helpers: `phoenix_channel_fixtures` (beryl),
  `aquamarine` (beryl_mist)
- `gluegun` 1.x from Hex - WebSocket test client (beryl_mist)

## Testing

```bash
just test                # All packages
just test beryl_mist     # One package
cd packages/beryl && gleam test   # Directly
```

## Tool Versions

Managed via `.mise.toml`:
- Erlang 28
- Gleam 1.19.2
- just 1.50.0

CI matrix-tests Erlang 27 and 28.

trellis (1.8.2) is pinned in `.mise.toml` for local development and
installed in CI via `.github/actions/mise`.

## CI/CD

### Workflows
- **ci.yml**: format check, type check, strict build, tests (via trellis),
  docs job (website reference must be up to date), examples job (Playwright)
- **pr.yml**: PR title validation (commitlint), `trellis doctor`,
  `trellis changelog check`
- **release.yml**: mode-preserving release PR preparation on push to main;
  manual `pre` and package/version targets enter RCs or promote them
- **publish.yml**: on release-PR merge — `trellis tag create --push
  --github-release`; GitHub marks candidates as prereleases. All released
  packages use `git_only` and cannot publish to Hex.pm

### Release Flow
1. Push commits with conventional commit messages
2. Use the `changelog-authoring` skill whenever creating or editing required
   changelog entries. Follow the "Changelog Fragments" policy in `AGENTS.md`;
   documentation-only and development-only changes get no fragment
3. `trellis release pr` maintains a release PR (branch `release/pending`)
   with version bumps and CHANGELOGs, preserving its release mode and targets.
   Manual workflow inputs select a label such as `rc`, `none` (promotion), or empty (automatic).
   Preview with `just version-plan --pre rc` or `just version-plan --pre none`.
   Native settings resume intent, continue candidates, and skip unchanged
   content. Commit candidate fragment archives; promotion rolls up the target
   version's candidate changes. Trellis reads release inputs from Git history,
   not `.changes/release.toml`.
4. Merge the release PR → per-package tags (`beryl-v1.2.3`) and GitHub
   releases are created. Hex.pm publishing is disabled for candidates and
   stable releases; do not add publication commands or Hex write credentials
   to the release workflows. See DEV.md for candidate preparation.

## Conventions

- Use Result types over exceptions
- Exhaustive pattern matching
- Follow `gleam format` output
- Keep public API minimal
- Document public functions with `///` comments
- Write the product name as `beryl` in prose, including at sentence starts and
  in headings; preserve exact code identifiers and quoted text
- Use sentence case for website page titles, section headings, callout titles,
  and sidebar labels
- beryl's internal modules (`app_supervisor`, `atomic_token`,
  `connection_limit`, `internal`, `log`, `outbound_budget`,
  `pubsub_membership`, `pubsub_native`, `rate_limit`, `runtime`, `telemetry`,
  `work_queue`) must not be imported by other packages; transports use only
  `beryl/transport` and its public submodules

## Commit Messages

Use [Conventional Commits](https://www.conventionalcommits.org/):

```
feat(channel): add support for binary messages
fix(presence): handle concurrent leave/join correctly
docs: update installation instructions
```

Types: `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`, `build`, `ci`, `chore`

See `.commitlintrc.json` for configuration.

## Editor / LSP Setup

The Gleam language server is wired up two ways:

- `.lsp.json` / `.github/lsp.json` — materialized by `apm` from the `lsp`
  entry in `apm.yml`'s `dependencies` (`gleam lsp`, `.gleam` → `gleam`), for
  targets that discover root-level LSP config (e.g. Copilot).
- `.claude-plugin/marketplace.json` + `.claude-plugin/plugin.json` — a local
  Claude Code plugin (`gleam-lsp@beryl`) with `lspServers` inlined. Claude
  Code's `getAllLspServers()` only reads enabled plugins' manifests — there's
  no project-root or user-settings discovery path — so this plugin is what
  actually registers the LSP for Claude Code.

Plugin marketplace registration and enablement state lives in the user's
global `~/.claude/plugins/known_marketplaces.json` and
`installed_plugins.json`, never in the repo, so it can't be checked in. Each
clone needs a one-time:

```bash
claude plugin marketplace add ./
claude plugin install gleam-lsp@beryl
```

LSP tools become available on the next session start.

## Additional Documentation

- **DEV.md**: Detailed development workflows and guidelines
