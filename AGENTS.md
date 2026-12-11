# Cowshed: agent guide

Cowshed deploys Docker containers to a server over SSH, as one Zig 0.17 binary.
README.md is the overview, `docs/usage.md`, `docs/commands.md` and
`docs/configuration.md` its use, `docs/design.md` the design. The plan and its tasks are on the Coyote
board (project Cowshed), not in files.
This file is for working on Cowshed; an agent using it on a project follows
`docs/usage.md`.

## Commands

```bash
zig build            # Build
zig build test       # Unit tests
scripts/check.sh     # Format, tests and the architecture rules
tests/setup_e2e.sh   # setup over real SSH on a throwaway server (needs Docker)
tests/deploy_e2e.sh  # deploy the same way, under traffic, with its failures
tests/monorepo_e2e.sh # a project in a monorepo, from clean copies
tests/proxy_e2e.sh   # adopting a Traefik another app's Compose owns, under traffic
tests/accessory_e2e.sh # accessories: secrets, files, directories, their life
tests/tcp_e2e.sh     # raw TCP through our Traefik: switched, drained, refused
tests/network_e2e.sh # an app in another container's network: shared port, refused, mended
tests/swarm_e2e.sh   # adopting a Swarm stack's Traefik set up by flags, under traffic, then a deploy
```

**Releasing:** set `.version` in `build.zig.zon`, commit, then tag `vX.Y.Z` on that
commit and push the tag. `.github/workflows/release.yml` runs `scripts/check.sh`, refuses a
tag that differs from `build.zig.zon`, and publishes `cowshed-{linux,macos}-{x86_64,aarch64}`
with `SHA256SUMS`, the files `scripts/install.sh` and `cowshed update` read. Builds without
`-Dversion` call themselves `X.Y.Z-dev`.

## Architecture: ports and adapters

```
src/
├── main.zig      # Entry point
├── cli/          # Reads arguments; a file per command, `ops.zig` for those on a deployed app,
│                 # `update.zig` the one that reaches GitHub (HTTPS, no process)
├── config/       # YAML, validation, secrets
├── deploy/       # The core: the steps of deploy, rollback and prune
├── docker/       # Builds Docker commands, runs nothing
├── proxy/        # Detects Traefik, renders and validates routes
├── image/        # Builds images and sends them
└── remote/       # The port to the server: real (ssh) and fake (tests)
tests/            # Integration against real Docker and Traefik
```

Folders appear with their first file; this tree is the target.

**The rules** (`scripts/check.sh` checks them):
- `deploy/` never reaches the outside directly. It asks the `remote` port, so its
  whole flow, failures included, is tested with no server.
- Only `remote/` and `image/` start processes.

## What must hold in every change

- **The old version keeps serving until the new one is proven.** Every failure
  path leaves it untouched.
- **Secrets never reach a command line, a log or a config dump.**
- **Arguments stay whole over SSH:** each remote word is quoted on its own.
- **Never compile on a production server.** It only packages or loads images.
- **Touch only what Cowshed owns on a server.** Other apps' routes, containers
  and Traefik's own settings are not ours; a change that restarts Traefik needs
  the owner's explicit yes: only `cowshed proxy adopt --yes` does, never `setup` or
  `deploy`.
- **An unknown config option is refused by name,** not ignored.

## Keeping the docs true

In the same commit as a change: this file and `docs/` when a command, rule or
behaviour changes, README.md when what a user sees changes. What landed and what was found
goes on the Coyote board, never in a Markdown file.

**The docs speak only of Cowshed:** what it does and why, never what inspired it or
how other tools compare.

## Code style

Comments and docs in English. `camelCase` functions, `PascalCase` types,
`snake_case` variables, `SCREAMING_SNAKE_CASE` constants. A file that is a struct
is `PascalCase.zig`, any other `snake_case.zig`. Tests at the end of a file; those
needing real Docker in `tests/`.

<!-- coyote:start -->
## Coyote

Tasks for this project are on the Coyote board. Before working, run `coyote instructions` and follow its
workflow: find or create the task, `coyote start`, `coyote finish`, then `coyote pass` or `coyote fail`.
Do not change code with no task in progress. If the command is missing or not connected, say so.
<!-- coyote:end -->
