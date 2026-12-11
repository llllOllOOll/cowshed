//! Docker commands, built and never run: the core gives them to the remote port.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const version: []const []const u8 = &.{ "docker", "version", "--format", "{{.Server.Version}}" };

/// Each running container: id, image, name, published ports, networks.
pub const list_running: []const []const u8 = &.{ "docker", "ps", "--format", "{{.ID}}\t{{.Image}}\t{{.Names}}\t{{.Ports}}\t{{.Networks}}" };

/// Line by line: its entrypoint and command as JSON, its networks, then the Swarm
/// service it is a task of, if any. Nothing else is asked for: a container's
/// environment may hold secrets.
const INSPECT_FORMAT = "{{json .Config.Entrypoint}}\n{{json .Config.Cmd}}\n{{range $name, $_ := .NetworkSettings.Networks}}{{$name}} {{end}}\n{{index .Config.Labels \"com.docker.swarm.service.name\"}}";

pub fn inspectConfig(arena: Allocator, container: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "inspect", "--format", INSPECT_FORMAT, container });
}

pub fn containerState(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "inspect", "--format", "{{.State.Running}}", name });
}

/// Running or not, then whose accessory it is: empty for a container Cowshed did not make.
pub fn accessoryState(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "inspect", "--format", "{{.State.Running}} {{index .Config.Labels \"accessory\"}}", name });
}

pub fn start(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "start", name });
}

pub fn remove(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "rm", "-f", name });
}

/// The networks a container is on, by name, on one line.
pub fn networksOf(arena: Allocator, container: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "inspect", "--format", "{{range $name, $_ := .NetworkSettings.Networks}}{{$name}} {{end}}", container });
}

pub fn networkExists(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "network", "inspect", "--format", "{{.Name}}", name });
}

pub fn networkCreate(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "network", "create", name });
}

pub const AppContainer = struct {
    name: []const u8,
    image: []const u8,
    service: []const u8,
    role: []const u8,
    version: []const u8,
    /// What it was made from, when known.
    sources: ?[]const u8 = null,
    /// Traefik's first, then the project's own: the container is born on all of
    /// them, so the app never starts without its database.
    networks: []const []const u8 = &.{},
    cpus: ?[]const u8 = null,
    memory: ?[]const u8 = null,
    env_file: ?[]const u8 = null,
    clear_env: []const Pair = &.{},
    labels: []const Pair = &.{},
    volumes: []const []const u8 = &.{},
    cmd: ?[]const u8 = null,
};

pub const Pair = @import("../config/Config.zig").Pair;

/// One `--network` each: Docker 25 and later join them all at the start.
pub fn appendNetworks(arena: Allocator, argv: *std.ArrayList([]const u8), networks: []const []const u8) Allocator.Error!void {
    for (networks) |network| try argv.appendSlice(arena, &.{ "--network", network });
}

pub fn appendVolumes(arena: Allocator, argv: *std.ArrayList([]const u8), volumes: []const []const u8) Allocator.Error!void {
    for (volumes) |volume| try argv.appendSlice(arena, &.{ "--volume", volume });
}

/// Clear variables are on this line, in the open, as they are in the config.
/// Secrets arrive only through `env_file`.
pub fn runApp(arena: Allocator, app: AppContainer) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "docker", "run", "-d", "--name", app.name, "--restart", "unless-stopped" });
    try appendNetworks(arena, &argv, app.networks);
    if (app.cpus) |cpus| try argv.appendSlice(arena, &.{ "--cpus", cpus });
    if (app.memory) |memory| try argv.appendSlice(arena, &.{ "--memory", memory });
    try argv.appendSlice(arena, &.{
        "--label", try std.fmt.allocPrint(arena, "service={s}", .{app.service}),
        "--label", try std.fmt.allocPrint(arena, "role={s}", .{app.role}),
        "--label", try std.fmt.allocPrint(arena, "version={s}", .{app.version}),
    });
    if (app.sources) |sources| {
        try argv.appendSlice(arena, &.{ "--label", try std.fmt.allocPrint(arena, "sources={s}", .{sources}) });
    }
    for (app.labels) |label| {
        try argv.appendSlice(arena, &.{ "--label", try std.fmt.allocPrint(arena, "{s}={s}", .{ label.name, label.value }) });
    }
    for (app.clear_env) |env| {
        try argv.appendSlice(arena, &.{ "--env", try std.fmt.allocPrint(arena, "{s}={s}", .{ env.name, env.value }) });
    }
    if (app.env_file) |path| try argv.appendSlice(arena, &.{ "--env-file", path });
    try appendVolumes(arena, &argv, app.volumes);
    try argv.append(arena, app.image);
    if (app.cmd) |cmd| try appendWords(arena, &argv, cmd);
    return argv.items;
}

pub const AccessoryContainer = struct {
    name: []const u8,
    image: []const u8,
    /// The app's service: a label of its own, never `service`, so nothing done to
    /// the app's versions (listing, pruning, removing) reaches it.
    service: []const u8,
    accessory: []const u8,
    networks: []const []const u8 = &.{},
    publish: ?[]const u8 = null,
    env_file: ?[]const u8 = null,
    clear_env: []const Pair = &.{},
    /// Ready for `--volume`: its folders, its files (read-only) and its volumes.
    volumes: []const []const u8 = &.{},
    cmd: ?[]const u8 = null,
};

pub fn runAccessory(arena: Allocator, accessory: AccessoryContainer) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        "docker",  "run",                                                                "-d",      "--name",                                                                    accessory.name, "--restart", "unless-stopped",
        "--label", try std.fmt.allocPrint(arena, "accessory={s}", .{accessory.service}), "--label", try std.fmt.allocPrint(arena, "accessory.name={s}", .{accessory.accessory}),
    });
    try appendNetworks(arena, &argv, accessory.networks);
    if (accessory.publish) |publish| {
        // `5432` alone is the same port on both sides.
        const both = if (std.mem.indexOfScalar(u8, publish, ':') == null) try std.fmt.allocPrint(arena, "{s}:{s}", .{ publish, publish }) else publish;
        try argv.appendSlice(arena, &.{ "--publish", both });
    }
    for (accessory.clear_env) |env| {
        try argv.appendSlice(arena, &.{ "--env", try std.fmt.allocPrint(arena, "{s}={s}", .{ env.name, env.value }) });
    }
    if (accessory.env_file) |path| try argv.appendSlice(arena, &.{ "--env-file", path });
    try appendVolumes(arena, &argv, accessory.volumes);
    try argv.append(arena, accessory.image);
    if (accessory.cmd) |cmd| try appendWords(arena, &argv, cmd);
    return argv.items;
}

pub const Migration = struct {
    name: []const u8,
    image: []const u8,
    service: []const u8,
    command: []const u8,
    timeout_s: u32,
    networks: []const []const u8 = &.{},
    cpus: ?[]const u8 = null,
    memory: ?[]const u8 = null,
    env_file: ?[]const u8 = null,
    clear_env: []const Pair = &.{},
    /// Its own variables: `--env` wins over the app's and over the env file.
    env: []const Pair = &.{},
    volumes: []const []const u8 = &.{},
};

pub const MIGRATION_TIMED_OUT = 124;

/// `timeout` would only signal the client, and what ignores a signal in a container goes
/// on: when the time is up, the container itself is removed. `$1` the limit, `$2` its
/// name, then the command.
const WITHIN_LIMIT =
    \\limit=$1; name=$2; shift 2
    \\flag=$(mktemp) && rm -f "$flag" || exit 1
    \\(sleep "$limit"; : > "$flag"; docker rm -f "$name") >/dev/null 2>&1 &
    \\watcher=$!
    \\"$@"; code=$?
    \\kill "$watcher" 2>/dev/null
    \\if [ -e "$flag" ]; then rm -f "$flag"; exit 124; fi
    \\exit "$code"
;

/// Attached, so its exit code is the command's. No `service` label: it is no version.
pub fn runMigration(arena: Allocator, migration: Migration) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "sh", "-c", WITHIN_LIMIT, "sh", try std.fmt.allocPrint(arena, "{d}", .{migration.timeout_s}), migration.name, "docker", "run", "--rm", "--name", migration.name, "--label", try std.fmt.allocPrint(arena, "oneoff={s}", .{migration.service}) });
    try appendNetworks(arena, &argv, migration.networks);
    if (migration.cpus) |cpus| try argv.appendSlice(arena, &.{ "--cpus", cpus });
    if (migration.memory) |memory| try argv.appendSlice(arena, &.{ "--memory", memory });
    for (migration.clear_env) |env| {
        try argv.appendSlice(arena, &.{ "--env", try std.fmt.allocPrint(arena, "{s}={s}", .{ env.name, env.value }) });
    }
    if (migration.env_file) |path| try argv.appendSlice(arena, &.{ "--env-file", path });
    for (migration.env) |env| {
        try argv.appendSlice(arena, &.{ "--env", try std.fmt.allocPrint(arena, "{s}={s}", .{ env.name, env.value }) });
    }
    try appendVolumes(arena, &argv, migration.volumes);
    try argv.append(arena, migration.image);
    try appendWords(arena, &argv, migration.command);
    return argv.items;
}

/// Splits on spaces and newlines, keeping what is in quotes together.
fn appendWords(arena: Allocator, argv: *std.ArrayList([]const u8), text: []const u8) Allocator.Error!void {
    var word: std.ArrayList(u8) = .empty;
    var in_word = false;
    var quote: ?u8 = null;
    for (text) |c| {
        if (quote) |q| {
            if (c == q) {
                quote = null;
            } else {
                try word.append(arena, c);
            }
        } else if (c == '"' or c == '\'') {
            quote = c;
            in_word = true;
        } else if (c == ' ' or c == '\n' or c == '\t') {
            if (in_word) try argv.append(arena, try word.toOwnedSlice(arena));
            in_word = false;
        } else {
            try word.append(arena, c);
            in_word = true;
        }
    }
    if (in_word) try argv.append(arena, try word.toOwnedSlice(arena));
}

/// The app's versions: Cowshed's, which carry a `version` label beside `service`.
/// Another tool's containers may share the service's label; they are not ours.
pub fn listAll(arena: Allocator, service: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "ps", "-a", "--filter", try std.fmt.allocPrint(arena, "label=service={s}", .{service}), "--filter", "label=version", "--format", "{{.Names}}\t{{.State}}\t{{.Label \"version\"}}\t{{.Label \"sources\"}}\t{{.CreatedAt}}" });
}

/// Only images Cowshed built, which carry the service's label and a `version`: older
/// ones of the same name, or another tool's with the same label, are not ours to remove.
pub fn imageTags(arena: Allocator, image: []const u8, service: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "images", "--filter", try std.fmt.allocPrint(arena, "reference={s}", .{image}), "--filter", try std.fmt.allocPrint(arena, "label=service={s}", .{service}), "--filter", "label=version", "--format", "{{.Tag}}" });
}

pub fn pid(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "inspect", "--format", "{{.State.Pid}}", name });
}

pub fn stop(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "stop", name });
}

/// Before stopping one that restarts by itself: otherwise Docker may start it again
/// between the stop and its end.
pub fn noRestart(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "update", "--restart", "no", name });
}

/// The policy every version is made with, `runApp`'s, given back to one started again.
pub fn restartUnlessStopped(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "update", "--restart", "unless-stopped", name });
}

/// Running or not, then how many times Docker started it again: one that dies at once
/// shows as running between two deaths, under `--restart unless-stopped`.
pub fn runningAndRestarts(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "inspect", "--format", "{{.State.Running}} {{.RestartCount}}", name });
}

pub fn restartCount(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "inspect", "--format", "{{.RestartCount}}", name });
}

/// A state `docker ps` gives that is not at rest: running, starting itself again
/// after exiting, or frozen. Each still holds what it held, and the first two run code.
pub fn isActive(state: []const u8) bool {
    return std.mem.eql(u8, state, "running") or std.mem.eql(u8, state, "restarting") or std.mem.eql(u8, state, "paused");
}

pub fn logs(arena: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "docker", "logs", "--tail", "20", name });
}

const testing = std.testing;

test "a container's command: labels, limits, env, and its words whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try runApp(a, .{
        .name = "s-web-1",
        .image = "s:1",
        .service = "s",
        .role = "web",
        .version = "1",
        .networks = &.{ "net", "own" },
        .memory = "2g",
        .env_file = "/e",
        .clear_env = &.{.{ .name = "A", .value = "b c" }},
        .volumes = &.{ "/srv/a b:/data", "n:/m:ro" },
        .cmd = "--nearest 24 --name \"two words\"\n--empty ''",
    });
    const line = try std.mem.join(a, "|", argv);
    try testing.expect(std.mem.indexOf(u8, line, "--name|s-web-1|--restart|unless-stopped|--network|net|--network|own|--memory|2g") != null);
    try testing.expect(std.mem.indexOf(u8, line, "--label|version=1") != null);
    try testing.expect(std.mem.indexOf(u8, line, "--env|A=b c|--env-file|/e|--volume|/srv/a b:/data|--volume|n:/m:ro|s:1|--nearest|24|--name|two words|--empty|") != null);
    try testing.expectEqualStrings("", argv[argv.len - 1]);
}

test "an accessory's command: its own labels, no service label, a port on both sides" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try runAccessory(a, .{
        .name = "s-db",
        .image = "postgres:17",
        .service = "s",
        .accessory = "db",
        .networks = &.{"own"},
        .publish = "5432",
        .env_file = "/e",
        .clear_env = &.{.{ .name = "PGDATA", .value = "/d" }},
        .volumes = &.{"/home/u/.cowshed/accessories/s-db/directories/data:/var/lib/postgresql/data"},
        .cmd = "postgres -c \"max_connections=200\"",
    });
    const line = try std.mem.join(a, "|", argv);
    try testing.expect(std.mem.indexOf(u8, line, "--name|s-db|--restart|unless-stopped|--label|accessory=s|--label|accessory.name=db|--network|own|--publish|5432:5432") != null);
    try testing.expect(std.mem.indexOf(u8, line, "service=") == null);
    try testing.expect(std.mem.indexOf(u8, line, "--env|PGDATA=/d|--env-file|/e|--volume|") != null);
    try testing.expect(std.mem.endsWith(u8, line, "|postgres:17|postgres|-c|max_connections=200"));
    const published = try runAccessory(a, .{ .name = "n", .image = "i", .service = "s", .accessory = "a", .publish = "127.0.0.1:1:2" });
    try testing.expect(std.mem.indexOf(u8, try std.mem.join(a, "|", published), "--publish|127.0.0.1:1:2|") != null);
}

test "a container's environment is never asked for" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const argv = try inspectConfig(arena.allocator(), "abc");
    try testing.expect(std.mem.indexOf(u8, argv[3], "Env") == null);
    try testing.expectEqualStrings("abc", argv[4]);
}

test "image tags ask for the service's label" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const argv = try imageTags(arena.allocator(), "app", "s");
    try testing.expectEqualStrings("label=service=s", argv[5]);
    try testing.expectEqualStrings("label=version", argv[7]);
}

test "versions are those with Cowshed's labels: the service's and a version" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const argv = try listAll(arena.allocator(), "s");
    try testing.expectEqualStrings("label=service=s", argv[4]);
    try testing.expectEqualStrings("label=version", argv[6]);
}
