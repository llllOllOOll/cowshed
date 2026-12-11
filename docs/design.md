# Cowshed: design

Cowshed deploys Docker containers over SSH to a server, as one Zig binary. On the
server it needs only Docker and SSH. How to use it is in `commands.md` and
`configuration.md`; this file says how it works and why. What was tested, and how, is
in `spikes.md`: Traefik's behaviour on 3.6.6, on this machine. Every command has run
on a throwaway server; `setup` and `deploy` also on a real one, for one app.

## Commands

| Command | Does |
|---|---|
| `cowshed init [--host H] [--domain D]` | Starts a project: its config and secrets file, from what the folder and its Dockerfile say. Reaches no server, overwrites nothing |
| `cowshed check [--remote]` | Reads the config and the secrets' names, running no secret's command; `--remote` also reaches the server and Docker. Changes nothing |
| `cowshed setup` | Prepares a server for its first deploy, safe to run again (below) |
| `cowshed deploy` | The flow below |
| `cowshed rollback VERSION` | The same switch, on a container still on the server: no build. If it fails its health it is stopped again, and what is live stays |
| `cowshed versions` | Versions on the server, which one is live |
| `cowshed logs [--lines N]` | The live container's latest logs |
| `cowshed exec [--version V] CMD` | A one-off in a new container of a version, with the live one's variables, network and env file; its exit code decides. For migrations: OrbitX runs `SPIDER_MIGRATE=1 ./orbitx` before deploying |
| `cowshed prune` | Keeps the last 3 stopped containers; removes the images, blobs and lists of every other version, failed deploys' too |
| `cowshed stop` | Removes the route and stops what runs; containers stay, a `rollback` brings one back |
| `cowshed remove --yes` | Route, containers, images and their files, for good. Without `--yes` it only lists them. Audit log, accessories, `replaces`, networks and what volumes hold stay |
| `cowshed lock status / release` | The deploy lock |
| `cowshed audit` | Who deployed what and when |
| `cowshed accessory boot / reboot / start / stop / logs / exec / remove NAME` | Long-lived containers beside the app (database, Keycloak), left alone by deploys |
| `cowshed proxy adopt [--yes]` | Gives a working Traefik a routes folder; says what it would do, and only with `--yes` restarts it |
| `cowshed update` | Replaces this binary with the latest GitHub release, after checking it against the release's `SHA256SUMS`; one rename, so a failure leaves the old one |

## A project in a monorepo

Each project has its own `config/deploy.yml`, and runs from its own folder. With
`branch` or `sources`, what goes is what is committed, whatever is checked out here:

    branch: main
    sources:
      - .
      - ../../engine

- **Clean copies:** each source's repository is copied to
  `~/.cache/cowshed/clones/<service>/`, keeping their places relative to each other,
  and set to the commit, the branch's if `branch` is set. This holds for every project,
  a single repository too. What is not committed is told and left out: no file
  git has not seen, and no secret it ignores, reaches an image by accident.
  Copies are kept: what git ignores, a build's downloads, need not come again.
- **Version:** the project's repository commit. It says nothing of
  whether the project changed, since a monorepo's commit may be another project's.
- **Whether it changed:** `game@abc,engine@def`, the last commit touching each source,
  is kept on the container and in the audit log. If what runs has the same, the deploy
  says so and stops; `--force` goes on. `versions` shows it.
- `--dirty` builds this folder as it is, as a test, and says so.

## The first setup

There is no Cowshed proxy: Traefik is the proxy. `cowshed setup` creates what a
new server lacks and changes nothing that exists:
1. **Docker:** if missing, install it with Docker's convenience script; this needs
   root. Without root, stop and say what to do.
2. **Network:** the one the running Traefik watches, or a new `cowshed` network.
3. **Traefik:** apply "The proxy" below. Ours, `cowshed-traefik`, is pinned to the
   version tested and runs on 80 and 443 with a Let's Encrypt resolver, a persisted
   `acme.json` and the routes folder mounted, and its API reachable only from inside
   the network. It gets no Docker socket: routes come from files alone, so labels
   work only on a Traefik the server already had. Let's Encrypt needs an email:
   `proxy.acme_email`. If stopped, it is started again, never replaced.
4. **Cowshed's folders:** `~/.cowshed`, in the SSH user's home. Route files go
   straight in Traefik's folder, whose subfolders are not watched.

`--dry-run` asks the server everything, says what would happen and changes nothing.
What it read about a Traefik is not kept: each deploy reads it again.

## The deploy, in order

Every step says what it is doing as it starts, also through a pipe, and a wait says
how far along it is every 5 s.

1. Read the config and resolve secrets locally; stop on anything missing.
2. Check the host: Docker, proxy (below), disk.
3. Take the lock: `mkdir` on the server, atomic, with who, when and which version
   inside. Released on failure too. The build runs before it.
4. Get the image to the server (below).
5. Write the env file for this version on the server, mode 0600; secrets never
   go on a command line. With `--migrate`, run `backup` on the server now, into a private
   folder of its own; a failure stops the deploy with nothing changed. Then run `migrate`, once, in a throwaway container
   of the new image: a failure or the end of its time stops the deploy here, before
   any new version exists. What it did to the data is not undone.
6. Run `<service>-<role>-<version>` beside the old one, on the shared network,
   with `--restart unless-stopped`. If that version's name already exists, rename
   the old container first.
7. Health: probe the new container directly, from Traefik's container, on the
   configured path: every 1 s, 5 s per probe, 2xx only, within `deploy_timeout`
   (default 30 s). On failure: show its logs, stop it. The old one keeps serving,
   untouched.
   With no `proxy` there is no path to ask: it must still run a few seconds later
   with no restart, since `--restart unless-stopped` shows one that dies at once as
   running, between two deaths.
8. Refuse if another file in Traefik's folder names our router (an earlier one would
   win), then switch: write the app's file to a temporary name without a `.yml`
   extension and rename it into place.
9. Confirm: poll Traefik's API for up to 15 s until the service shows the new
   container. On failure: put the old file back, remove the new container and name
   the likely cause, since a broken file elsewhere blocks everything. Its YAML is not
   checked beforehand: other people's files may use YAML our parser refuses.
10. Drain (below), then `docker stop` the old container. It stays for rollback.
    Every other version not at rest goes too: one `restarting`, which Docker starts
    again each time it exits and so runs its code (a queue's jobs, a cron) after the
    fix is live, or `paused`. Neither has connections to drain. A version in a loop
    is seen running for a moment too, so each one's restart policy is turned off
    before its stop, else Docker may start it between the stop and its end; the log
    says how often it restarted, and a `rollback` gives the policy back. `exited` and
    `created` are left as they are, and a container named in `replaces` keeps its policy.
11. Prune, append to the audit log, release the lock.
12. Request the app's real URL from this machine. Only told, not a failure: DNS or a
    first certificate may take longer.

The same version deployed again takes a new name (`-2`), so the live route's name
keeps meaning the running container. Uncommitted work (`--dirty`) is
`<commit>-dirty-<time>`. Secrets: only those the config uses are expanded or run.
`replaces: <container>` stops, and never removes, a container from before Cowshed. One
ending in `*` stops every running container whose name starts with what comes before it,
for a tool that puts the version in the name; never the new one.

The app's versions are the containers labelled `service=<service>` **and** `version`, and
its images the same. Cowshed sets both; another tool may set `service` alone, on the same
image name. Listing, pruning, removing and rolling back see only Cowshed's, so a tool's
containers and images from before stay, and a way back to it with them.

## The proxy: Traefik through its file provider

Look at the host first. The server's Traefik is the one that holds 80 or 443, published
or on the host's network; a Traefik on other ports only serves something else, and is
neither used nor touched. Two that hold them: stop.
- **A Traefik with a file provider:** use it. Read its network, entrypoint and
  certificate resolver from its flags in `docker inspect`, or from its YAML settings
  file through its own container, found where Traefik looks for it. Only those keys
  are read, the file stays in memory and its contents are never shown: it may hold
  secrets. Never its environment, for the same reason. Configured by the environment
  or a TOML file: stop and say so.
- **A Swarm service's Traefik:** the same, and it must be on the attachable overlay
  network `cowshed`, which becomes the network Cowshed's containers join: the stack's
  own overlays take no plain container. Without it, stop and point to `proxy adopt`,
  which makes the network and adds it, with the routes folder, in one `docker service
  update`, undone by `docker service rollback`. One node only: the routes folder is
  a folder of that server.
- **A Traefik without one:** stop and explain. Adding it means recreating its
  container, which touches every other app on that host. `cowshed proxy adopt --yes`
  does that, with the owner's explicit yes, never `setup` or `deploy`: edits by line
  so the owner's comments stay, a backup, the new settings tried in a throwaway
  container, then only that service recreated with the same image. Labelled routes keep
  working, as the Docker provider stays. Its API goes on, unpublished, to confirm
  switches, which any container on its network can read. After the cut, each labelled
  router must be enabled and each host answer no worse than before, or the files
  are put back and Traefik recreated.
- **Nothing on 80/443:** start our own, with a persisted `acme.json`.
- **Anything else on 80/443, or on a `proxy.tcp` port:** stop, naming what holds it:
  the container publishing it, else the program `ss` or `netstat` shows, else that this
  user cannot see it. Never a guess at which proxy it is. See Moving a server.

Each app owns one file holding its routers and services, so a switch is one
rename. It addresses the versioned container by name
(`http://<service>-<role>-<version>:<port>`) and changes the URL to switch; no
shared alias, because moving a name causes no reload and leaves idle connections
behind.

What the source says this costs us, and what Cowshed does about it:

| Traefik's behaviour | Cowshed |
|---|---|
| A change went live in 0.16-2.3 s when tested, and entrypoints switch one at a time | Step 9: confirm by the API, then from outside |
| A syntax error in any file blocks all later changes in the folder, for every app, seen only in its logs | A change not showing within 15 s fails, is put back and says so |
| With duplicate names, the first file by name wins, with only a log line | Names prefixed `cowshed-<service>-`; refuse a clash found in the folder |
| Health checks do not gate traffic (servers start UP) and reset on any reload | Cowshed's own probe, step 7, before the switch |
| A single bind-mounted file breaks on rename | Directories only; `setup` checks |
| An entrypoint's own redirection (`entrypoints.<it>.http.redirections`) runs before any router | With `ssl_redirect: false`, which promises plain HTTP to the app, refuse such a Traefik |
| The routes folder may not be writable from the host (the VPS: root, no sudo) | Write, probe and read the API through `docker exec` on Traefik's container, with its image's `sh` and `wget` |
| Same rule by label and by file: the labelled router kept winning | File routers carry a high `priority` |
| A resolver is static config: a router naming an unknown one only logs an error | Read the resolvers first, refuse an unknown one |
| The switch has no per-server connection count or drain signal | Count from the container's side (below) |

## Volumes

`volumes` mounts the same places in every version, rollback and one-off. The old
version keeps serving until the new one is proven, but it shares these: its files are
untouched only as far as the new version leaves them so. What they hold is the owner's,
so no command removes it.

## Raw TCP

`proxy.tcp` ports go in the same route file, under `tcp:`: a router with
`HostSNI(\`*\`)` on the entrypoint listening on the port, to `<container>:<port>`. A
switch is still one rename, both kinds at once, and is confirmed for each service by the
API. Draining counts established connections on every routed port. The entrypoints
belong to Traefik's static settings: the Traefik `setup` starts has one a port
(`tcp-<port>`), and a Traefik found without one is refused by name, never restarted.

## Networks

The app joins Traefik's network, then the project's own (`networks`), all in its `docker
run`: joining one later would let it start without its database. Traefik's network is
shared by every app on the server, so a database belongs on a network of the project's,
where only what needs it sees it. A missing one is made; none is removed.

With `network: container:<name>` the app joins that container's network instead, and no
other: Docker allows none beside it. It is checked running before any version starts, as
a new one born without it would only exit. The overlap of old and new versions is kept,
which asks the app to share its port (`SO_REUSEPORT`); stopping the old one first would
leave nothing serving if the new one failed.
With a route, it points at that container's name, the one address every version
answers on: written once, it stays through each switch, and the drain is skipped, since
the versions share their connections.

## Accessories

An accessory is `<service>-accessory-<name>`, labelled `accessory=<service>` and never
`service=`, so listing, pruning and removing the app's versions never see it. The
`accessory` in its name keeps it apart from containers other tools name
`<service>-<name>`; one of its name without that label is not Cowshed's, and every action
refuses it rather than take it for its own. Its files
are in `~/.cowshed/accessories/<service>-accessory-<name>/`, apart from the app's env files, which
the app's `remove` clears by prefix. It is booted once and left running; its
`directories` hold its data and outlive it. A start counts only if it still runs a few
seconds later with no restart: `--restart unless-stopped` would otherwise show one that
dies at once as running, between two deaths.

`reboot` cannot keep the old one serving while the new one starts, as a deploy does: a
database's files can be open in one container only. So everything that can fail comes
first (networks, folder, env file, files); then the old container is renamed
`<name>-replaced` and stopped, the new one started and proven, and the old one removed.
If the new one fails, the old one gets its name back and is started again as it was. A
`-replaced` container found at the start means a reboot that did not end, and stops it:
which of the two holds what is needed is for a person to see. The files sent are the
new ones even when the old container is put back.

With `proxy`, health and the route are the app's code (`deploy/routing.zig`): its
health path asked from inside Traefik, then the route written and confirmed by the
API, put back if Traefik does not take it. Proving it is health, not merely staying up.
A reboot cuts the route too: Traefik answers 502 until the new container is up.

## Drain

With Traefik, tested, WebSockets stay on the old container until either side
closes; requests under way should too (read in source, not tested); keep-alive clients move on their
next request, and no setting bounds any of it.

So Cowshed bounds it: each route sets a short `idleConnTimeout`, otherwise Traefik's
pool keeps idle connections to the old container for about 95 s. After the switch
Cowshed reads `/proc/<pid>/net/tcp` until the old container has no established
connections or `drain_timeout` passes (default 30 s), then stops it. A WebSocket
keeps running on the old version until then, and is cut by the stop.

## Getting the image there, without a registry

One way, for every project: build the image here, then send only what the server
lacks. `docker save` gives an OCI layout; Cowshed compares its `blobs/sha256/*` with
a folder on the server, sends the missing ones over `ssh`, tars the image back there
and runs `docker load`. A one-layer change on a 155 MB image sent 20 MB, against 53.8
MB whole (docs/spikes.md). It needs only Docker and `tar` on the server: the VPS has
no `rsync`, and no sudo to install it.

A project's own build (`builder.before`) runs here too, so the server never compiles
or builds. `prune` removes blobs no kept image uses. `registry` in a config is read
and ignored with a notice. A registry would only pay with several servers.

## Config

Each project has a `config/deploy.yml` (`configuration.md`). The parser **refuses an
unknown option by name** rather than ignoring it.

- **YAML:** std has none, so a small parser for the subset in use: maps, lists,
  scalars, comments; no anchors. Templates are refused by line.
- **Secrets:** a file of `NAME=value` lines, `.cowshed/secrets` unless told otherwise;
  only those the config uses are expanded, `$(...)` through `sh`. Never logged, and a
  value prints redacted.
- **Labels:** kept on the container, for a Traefik with the Docker provider.
- **SSH:** the system's `ssh` as a child process, with connection sharing
  (`ControlMaster`), rather than an SSH library in Zig: keys, agent and
  `~/.ssh/config` work as they already do. Remote arguments are quoted per word;
  the game deploy's lost-arguments bug came from exactly that.

Multi-host and multi-role: the config shape allows them, the first version refuses
more than one of either with a clear message.

## Games

Not in the core. Cowshed offers one generic thing: `pre_switch` and `post_switch`
hooks, and `drain_timeout`. The rest belongs to the engine and the game:
- **Persistent world (Orbitville):** the old server saves state and tells clients
  to reconnect; they resume on the new one, 1-2 s of pause. The engine resumes a
  session only within one server process today; across two is new engine work.
- **Matches (Arena, Rally):** new matches on the new version; a long
  `drain_timeout` lets the old finish. How a server reports "empty" is to be
  decided.

## Moving a server

A server where another proxy holds 80 and 443 has to give them to Traefik first: a
short cut for **every app on that server**, and certificates issued again. Plan a
window, test that `acme.json` persists, and move an app at a time with `replaces`.
`deploy --stage` sends the image before the window, as it needs no Traefik yet.
Long-lived containers keep running as they are.

## Spikes

Done: results and what they changed in `docs/spikes.md`.

## What the game deploys need beyond the above

Read in `tools/deploy.sh` of Orbitville and Arena:
- A project's own build (a Zig server, a web build, assets copied, a Dockerfile
  written): `builder.before`, a command that produces the context folder, run here.
- A check of the staged files before anything is sent (Orbitville): `pre_upload`.
- Builds from what is committed, unless `--dirty`; the version is the short commit.
- `cmd` arguments per word, and `cpus` and `memory` as `docker run` limits.
- `stop` and `remove`.
- Health: both serve HTTP, so a path replaces waiting for a line in the logs.
