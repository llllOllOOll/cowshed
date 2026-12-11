//! `cowshed proxy adopt` for a Traefik that is a Swarm service, set up by its flags.
//! One `docker service update` gives it a routes folder, its API inside its
//! container, and the attachable overlay network `cowshed`, which Cowshed's plain
//! containers can join where the stack's own networks take none. Swarm keeps the
//! service's previous spec, so `docker service rollback` puts all three back at once.
//! The service is restarted, cutting every app it serves for a moment: only with the
//! owner's yes, and all is proven first.

const std = @import("std");
const Remote = @import("../remote/Remote.zig");
const detect = @import("../proxy/detect.zig");
const edit = @import("../proxy/adopt.zig");
const traefik = @import("../proxy/traefik.zig");
const lock = @import("lock.zig");
const adopt = @import("adopt.zig");
const Allocator = std.mem.Allocator;

const Run = adopt.Run;
const Error = adopt.Error;
const lastLine = adopt.lastLine;

const NETWORK = traefik.OWN_NETWORK;
const SERVICE_LABEL = "{{index .Config.Labels \"com.docker.swarm.service.name\"}}";
/// Line by line: its arguments and command as JSON, then its image. Never its
/// environment.
const SERVICE_SPEC = "{{json .Spec.TaskTemplate.ContainerSpec.Args}}\n{{json .Spec.TaskTemplate.ContainerSpec.Command}}\n{{.Spec.TaskTemplate.ContainerSpec.Image}}";
const SERVICE_LABELS = "{{if eq (index .Spec.Labels \"traefik.enable\") \"true\"}}{{range $k, $v := .Spec.Labels}}{{$k}}={{$v}}{{\"\\n\"}}{{end}}{{end}}";
const NETWORK_KIND = "{{.Driver}} {{.Attachable}} {{.Scope}}";
const ATTACHABLE_OVERLAY = "overlay true swarm";
/// The service's whole spec, which may hold its environment: only its owner reads it.
const BACK_UP =
    \\d="$HOME/.cowshed/backups/traefik-$(date -u +%Y%m%dT%H%M%SZ)"
    \\mkdir -p "$d" && chmod 700 "$d" || exit 1
    \\docker service inspect "$1" > "$d/service.json" || exit 1
    \\printf %s "$d"
;
const ROUTES_HOME = "printf %s \"$HOME/.cowshed/traefik-routes\"";

const Facts = struct {
    id: []const u8,
    name: []const u8,
    service: []const u8,
    image: []const u8,
    /// Its arguments with the routes folder and the API added.
    new_args: []const []const u8,
    adds_api: bool,
    /// How many of `new_args`, at its end, adopt adds.
    added: usize,
    routes_host: []const u8,
    /// Made by the adoption when missing.
    network_missing: bool,
    /// The provider its labelled routers are named by.
    provider: []const u8,
};

/// The Swarm service a container is a task of; empty for a plain container.
pub fn serviceOf(self: Run, id: []const u8) Error![]const u8 {
    const inspected = try self.ask(&.{ "docker", "inspect", "--format", SERVICE_LABEL, id });
    if (!inspected.ok()) return "";
    return std.mem.trim(u8, inspected.stdout, " \r\n");
}

/// False when it stopped; why has been written. Without `confirmed` it only says what
/// it would do, and changes nothing.
pub fn run(self: Run, found: detect.Traefik, service: []const u8, who: []const u8, confirmed: bool) Error!bool {
    const facts = try gather(self, found, service) orelse return false;
    if (facts.new_args.len == 0) return true;

    const out = self.out;
    try out.print("adopt: Traefik `{s}` is a task of the Swarm service `{s}`, set up by its flags\n", .{ facts.name, facts.service });
    try out.print("  adds `--providers.file.directory={s}`", .{adopt.ROUTES_MOUNT});
    if (facts.adds_api) {
        try out.print(", `--api.insecure=true` and `--entrypoints.traefik.address={s}`: its API, with no password, answers only inside Traefik's container\n", .{traefik.PRIVATE_API_ADDRESS});
    } else {
        try out.writeAll("; its API stays as its owner set it\n");
    }
    try out.print("  mounts {s} on {s}\n", .{ facts.routes_host, adopt.ROUTES_MOUNT });
    if (facts.network_missing) {
        try out.print("  makes the attachable overlay network `{s}`, and joins Traefik to it: Cowshed's containers join it too\n", .{NETWORK});
    } else {
        try out.print("  joins Traefik to the attachable overlay network `{s}`: Cowshed's containers join it too\n", .{NETWORK});
    }
    try out.writeAll("  backs up the service's spec to ~/.cowshed/backups; Swarm keeps the previous one too\n");
    try out.writeAll("  tries the new flags in a throwaway container, on no published port\n");
    try out.print("  updates only `{s}`, same image: every app it serves is cut for some seconds\n", .{facts.service});
    const labelled = try readLabels(self, facts.provider);
    try out.print("  checks for up to {d} s; if any got worse, `docker service rollback` puts it back:\n", .{adopt.CONFIRM_LIMIT_S});
    for (labelled.routers) |router| try out.print("    router {s} is enabled\n", .{router});
    for (labelled.hosts) |host| try out.print("    {s} answers `/` over http and https as before\n", .{host});
    try out.writeAll("  does not check, so look yourself: other paths, WebSockets, routes from files, and what is in use, such as a call\n");
    try stackNotice(self, facts);
    if (!confirmed) {
        try out.writeAll("nothing changed. Run it again with `--yes`, at a time that suits every app on this server\n");
        return true;
    }

    switch (try lock.acquire(self.arena, self.remote, adopt.LOCK, try std.fmt.allocPrint(self.arena, "{s}, adopting Traefik", .{who}))) {
        .acquired => {},
        .held => |holder| return self.stop("another adoption holds the lock: {s}", .{holder}),
    }
    defer lock.release(self.arena, self.remote, adopt.LOCK) catch {};
    return switchOver(self, facts, who, labelled);
}

fn gather(self: Run, found: detect.Traefik, service: []const u8) Error!?Facts {
    const name = found.name;
    const read = try detect.readFlags(self.arena, self.remote, found);
    const flags = switch (read) {
        .stopped => |message| {
            _ = try self.stop("{s}", .{message});
            return null;
        },
        .flags => |flags| blk: {
            if (flags.settings_path != null) {
                _ = try self.stop("Traefik `{s}` is a Swarm service set up by a settings file, and `adopt` handles a Swarm Traefik set up by its flags only: add the routes folder and the network `{s}` by hand", .{ name, NETWORK });
                return null;
            }
            break :blk flags.flags;
        },
    };

    const kind = try self.ask(&.{ "docker", "network", "inspect", "--format", NETWORK_KIND, NETWORK });
    const network_missing = !kind.ok();
    if (!network_missing and !std.mem.eql(u8, std.mem.trim(u8, kind.stdout, " \r\n"), ATTACHABLE_OVERLAY)) {
        _ = try self.stop("a network `{s}` is here and is not an attachable overlay ({s}), and a Swarm Traefik reaches Cowshed's containers only through one: remove or rename it", .{ NETWORK, std.mem.trim(u8, kind.stdout, " \r\n") });
        return null;
    }
    if (flags.routes_dir != null) {
        if (!flags.watch_off and !network_missing and try onNetwork(self, found.id)) {
            try self.out.print("Traefik `{s}` already has a routes folder and the network `{s}`: nothing to do\n", .{ name, NETWORK });
            return empty(found, service);
        }
        _ = try self.stop("Traefik `{s}` already uses a file provider, set by hand: give it `providers.file.directory` with watching on, and the attachable network `{s}`, by hand", .{ name, NETWORK });
        return null;
    }
    if (flags.routes_file) {
        _ = try self.stop("Traefik `{s}` already uses a file provider in a way Cowshed will not change by itself: make it `providers.file.directory`, with watching on", .{name});
        return null;
    }

    const nodes = try self.ask(&.{ "docker", "node", "ls", "--format", "{{.ID}}" });
    if (!nodes.ok()) {
        _ = try self.stop("could not list the Swarm's nodes: {s}. `adopt` runs on a manager", .{lastLine(nodes.stderr)});
        return null;
    }
    if (countLines(nodes.stdout) != 1) {
        _ = try self.stop("this Swarm has {d} nodes, and the routes folder is a folder of one server: `adopt` handles a Swarm of one node only", .{countLines(nodes.stdout)});
        return null;
    }

    const spec = try self.ask(&.{ "docker", "service", "inspect", "--format", SERVICE_SPEC, service });
    if (!spec.ok()) {
        _ = try self.stop("could not read the service `{s}`: {s}", .{ service, lastLine(spec.stderr) });
        return null;
    }
    var fields = std.mem.splitScalar(u8, spec.stdout, '\n');
    const args = detect.parseStrings(self.arena, fields.next() orelse "null");
    const command = detect.parseStrings(self.arena, fields.next() orelse "null");
    const image = std.mem.trim(u8, fields.next() orelse "", " \r");
    if (args.len == 0 or image.len == 0) {
        _ = try self.stop("the service `{s}` sets Traefik up some way other than its arguments: add the routes folder by hand", .{service});
        return null;
    }
    if (command.len > 0) {
        _ = try self.stop("the service `{s}` replaces its image's entrypoint, and `adopt` only changes arguments: add the routes folder by hand", .{service});
        return null;
    }
    for (args) |arg| {
        if (std.mem.indexOfScalar(u8, arg, '\'') != null) {
            _ = try self.stop("an argument of the service `{s}` holds a quote, which Cowshed will not pass to `docker service update`: add the routes folder by hand", .{service});
            return null;
        }
    }

    const home = try self.shell(ROUTES_HOME, &.{});
    const routes_host = std.mem.trim(u8, home.stdout, " \r\n");
    if (!home.ok() or routes_host.len == 0 or routes_host[0] != '/') {
        _ = try self.stop("could not find this user's home on the server for the routes folder", .{});
        return null;
    }

    const adds_api = !flags.api;
    var new_args: std.ArrayList([]const u8) = .empty;
    try new_args.appendSlice(self.arena, args);
    try new_args.append(self.arena, try std.fmt.allocPrint(self.arena, "--providers.file.directory={s}", .{adopt.ROUTES_MOUNT}));
    if (adds_api) {
        try new_args.append(self.arena, "--api.insecure=true");
        if (!hasApiEntrypoint(args)) {
            try new_args.append(self.arena, try std.fmt.allocPrint(self.arena, "--entrypoints.traefik.address={s}", .{traefik.PRIVATE_API_ADDRESS}));
        }
    }
    return .{
        .id = found.id,
        .name = name,
        .service = service,
        .image = image,
        .new_args = new_args.items,
        .adds_api = adds_api,
        .added = new_args.items.len - args.len,
        .routes_host = routes_host,
        .network_missing = network_missing,
        .provider = providerOf(args),
    };
}

/// Swarm keeps the change; the file the service came from does not have it, and a
/// deploy of that file takes it away, leaving Cowshed's apps with no route.
fn stackNotice(self: Run, facts: Facts) Error!void {
    try self.out.print("  notice: whoever deploys `{s}` from its own file again takes this away. That file needs, in the service:\n", .{facts.service});
    try self.out.writeAll("    command, added:\n");
    for (facts.new_args[facts.new_args.len - facts.added ..]) |arg| try self.out.print("      - \"{s}\"\n", .{arg});
    try self.out.print("    volumes, added:\n      - {s}:{s}\n", .{ facts.routes_host, adopt.ROUTES_MOUNT });
    try self.out.print("    networks, added: {s}, declared at the end as `{s}: {{ external: true }}`\n", .{ NETWORK, NETWORK });
}

fn empty(found: detect.Traefik, service: []const u8) Facts {
    return .{ .id = found.id, .name = found.name, .service = service, .image = "", .new_args = &.{}, .adds_api = false, .added = 0, .routes_host = "", .network_missing = false, .provider = "" };
}

fn switchOver(self: Run, facts: Facts, who: []const u8, labelled: edit.Labelled) Error!bool {
    const before = try adopt.hostCodes(self, labelled.hosts);
    if (before) |codes| {
        for (labelled.hosts, codes) |host, code| try self.out.print("before: {s} answers {s} (http, https)\n", .{ host, code });
    } else {
        try self.out.writeAll("notice: no `curl` on the server: apps are checked through Traefik's routers only\n");
    }

    try self.out.writeAll("backup: copying the service's spec\n");
    const backup = try self.shell(BACK_UP, &.{facts.service});
    if (!backup.ok()) return self.stop("could not back up: {s}. Nothing changed", .{lastLine(backup.stderr)});
    const backup_dir = std.mem.trim(u8, backup.stdout, "\r\n ");
    try self.out.print("backup: {s}\n", .{backup_dir});

    const made = try self.ask(&.{ "mkdir", "-p", facts.routes_host });
    if (!made.ok()) return self.stop("could not make {s}: {s}. Traefik is as it was", .{ facts.routes_host, lastLine(made.stderr) });
    if (!try prove(self, facts)) return false;

    if (facts.network_missing) {
        try self.out.print("network: making {s}\n", .{NETWORK});
        const network = try self.ask(&.{ "docker", "network", "create", "--driver", "overlay", "--attachable", NETWORK });
        if (!network.ok()) return self.stop("could not make the network `{s}`: {s}. Traefik is as it was", .{ NETWORK, lastLine(network.stderr) });
    }

    try self.out.print("switch: updating `{s}`\n", .{facts.service});
    _ = try self.shell(adopt.APPEND_AUDIT, &.{try std.fmt.allocPrint(self.arena, "{s} adoption of Swarm service {s} started, backup {s}", .{ who, facts.service, backup_dir })});
    const updated = try self.ask(try updateArgv(self.arena, facts));
    if (!updated.ok()) {
        try rollBack(self, facts);
        return self.stop("Swarm could not update it: {s}. The backup stays in {s}", .{ lastLine(updated.stderr), backup_dir });
    }

    try self.out.print("check: waiting for {d} routers and {d} hosts as they were, up to {d} s\n", .{ labelled.routers.len, labelled.hosts.len, adopt.CONFIRM_LIMIT_S });
    if (try adopt.confirm(self, labelled, before)) |problem| {
        try self.out.print("check: {s}\n", .{problem});
        try rollBack(self, facts);
        return self.stop("the apps did not come back as they were: {s}. The service was rolled back; the backup stays in {s}", .{ problem, backup_dir });
    }
    for (labelled.routers) |router| try self.out.print("check: router {s} enabled\n", .{router});
    if (before != null) {
        const now = try adopt.hostCodes(self, labelled.hosts) orelse &.{};
        for (labelled.hosts, now) |host, code| try self.out.print("check: {s} answers {s} (http, https)\n", .{ host, code });
    }
    _ = try self.shell(adopt.APPEND_AUDIT, &.{try std.fmt.allocPrint(self.arena, "{s} adopted Swarm service {s}", .{ who, facts.service })});
    try self.out.print("adopted: routes folder {s}, network {s}, backup in {s}\n", .{ adopt.ROUTES_MOUNT, NETWORK, backup_dir });
    return true;
}

/// One update, so one rollback undoes it. Each argument is quoted on its own: Docker
/// splits `--args` as a shell would.
fn updateArgv(arena: Allocator, facts: Facts) Allocator.Error![]const []const u8 {
    var quoted: std.ArrayList([]const u8) = .empty;
    for (facts.new_args) |arg| try quoted.append(arena, try std.fmt.allocPrint(arena, "'{s}'", .{arg}));
    const joined = try std.mem.join(arena, " ", quoted.items);
    const mount = try std.fmt.allocPrint(arena, "type=bind,source={s},target={s}", .{ facts.routes_host, adopt.ROUTES_MOUNT });
    return arena.dupe([]const u8, &.{ "docker", "service", "update", "--quiet", "--detach=false", "--args", joined, "--mount-add", mount, "--network-add", NETWORK, facts.service });
}

fn rollBack(self: Run, facts: Facts) Error!void {
    try self.out.print("restore: rolling `{s}` back\n", .{facts.service});
    const back = try self.ask(&.{ "docker", "service", "rollback", "--quiet", "--detach=false", facts.service });
    if (!back.ok()) {
        try self.out.print("RESTORE FAILED: {s}. Run `docker service rollback {s}` on the server\n", .{ lastLine(back.stderr), facts.service });
        return;
    }
    try self.out.writeAll("restore: the service is as it was\n");
}

/// Before any cut: Traefik starts on the new flags, its API answers, the folder is
/// writable from inside.
fn prove(self: Run, facts: Facts) Error!bool {
    try self.out.writeAll("try: the new flags, in a throwaway container\n");
    _ = try self.ask(&.{ "docker", "rm", "-f", adopt.TEST_NAME });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(self.arena, &.{ "docker", "run", "-d", "--name", adopt.TEST_NAME, "-v", try std.fmt.allocPrint(self.arena, "{s}:{s}", .{ facts.routes_host, adopt.ROUTES_MOUNT }), facts.image });
    try argv.appendSlice(self.arena, facts.new_args);
    const started = try self.ask(argv.items);
    defer _ = self.ask(&.{ "docker", "rm", "-f", adopt.TEST_NAME }) catch {};
    if (!started.ok()) return self.stop("the new flags did not start: {s}. Traefik is as it was", .{lastLine(started.stderr)});

    var waited: u32 = 0;
    while (waited < adopt.TEST_LIMIT_S) : (waited += 1) {
        const usable = try self.ask(&.{ "docker", "exec", adopt.TEST_NAME, "sh", "-c", "test -w \"$1\" && wget -qO- \"$2\"", "sh", adopt.ROUTES_MOUNT, adopt.API_VERSION });
        if (usable.ok()) return true;
        _ = try self.ask(&.{ "sleep", "1" });
    }
    return self.stop("Traefik did not come up on the new flags within {d} s. Traefik is as it was", .{adopt.TEST_LIMIT_S});
}

/// The routers of the services Traefik serves: Swarm's labels are the service's, not
/// its tasks'.
fn readLabels(self: Run, provider: []const u8) Error!edit.Labelled {
    const ids = try self.ask(&.{ "docker", "service", "ls", "-q" });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(self.arena, &.{ "docker", "service", "inspect", "--format", SERVICE_LABELS });
    var words = std.mem.tokenizeAny(u8, ids.stdout, "\r\n ");
    var any = false;
    while (words.next()) |id| {
        try argv.append(self.arena, id);
        any = true;
    }
    if (!any) return .{ .routers = &.{}, .hosts = &.{} };
    const labels = try self.ask(argv.items);
    return edit.parseLabelsOf(self.arena, labels.stdout, provider);
}

fn onNetwork(self: Run, id: []const u8) Error!bool {
    const joined = try self.ask(&.{ "docker", "inspect", "--format", "{{range $name, $_ := .NetworkSettings.Networks}}{{$name}} {{end}}", id });
    var names = std.mem.tokenizeAny(u8, joined.stdout, " \r\n");
    while (names.next()) |network| {
        if (std.mem.eql(u8, network, NETWORK)) return true;
    }
    return false;
}

fn countLines(text: []const u8) usize {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    var count: usize = 0;
    while (lines.next()) |_| count += 1;
    return count;
}

/// Traefik 3's Swarm provider names its routers `@swarm`; Traefik 2's Docker provider
/// in Swarm mode, `@docker`.
fn providerOf(args: []const []const u8) []const u8 {
    for (args) |arg| {
        if (std.ascii.startsWithIgnoreCase(arg, "--providers.swarm")) return "swarm";
    }
    return "docker";
}

fn hasApiEntrypoint(args: []const []const u8) bool {
    for (args) |arg| {
        if (std.ascii.startsWithIgnoreCase(arg, "--entrypoints.traefik.")) return true;
    }
    return false;
}

const testing = std.testing;
const Fake = @import("../remote/Fake.zig");
const Config = @import("../config/Config.zig");
const Writer = std.Io.Writer;

/// The dotbase server's Traefik, as Swarm runs it.
const ARGS = "[\"--api.dashboard=true\",\"--providers.docker.swarmMode=true\",\"--providers.docker.exposedbydefault=false\",\"--providers.docker.network=network_public\",\"--entrypoints.web.address=:80\",\"--entrypoints.web.http.redirections.entryPoint.to=websecure\",\"--entrypoints.websecure.address=:443\",\"--certificatesresolvers.letsencryptresolver.acme.email=s3cret-owner@example.com\"]";
const ROUTERS = "[{\"name\":\"site@docker\",\"status\":\"enabled\"},{\"name\":\"api@internal\",\"status\":\"enabled\"}]";

const Harness = struct {
    arena: std.heap.ArenaAllocator,
    fake: Fake = undefined,
    output: Writer.Allocating = undefined,

    fn create() Harness {
        return .{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    }

    fn start(self: *Harness) !void {
        const a = self.arena.allocator();
        self.fake = Fake.init(a);
        self.output = .init(a);
        try self.on("docker ps --format", 0, "abc\ttraefik:2.11.2\ttraefik_traefik.1.x\t0.0.0.0:80->80/tcp, 0.0.0.0:443->443/tcp\tnetwork_public\nd\tnginx\tsite_site.1.y\t\n");
        try self.on("docker inspect --format {{json", 0, "null\n" ++ ARGS ++ "\nnetwork_public \ntraefik_traefik\n");
        try self.on("--format {{index .Config.Labels \"com.docker.swarm.service.name\"}}", 0, "traefik_traefik\n");
        try self.on("docker network inspect --format {{.Driver}}", 1, "");
        try self.on("docker node ls", 0, "n1\n");
        try self.on("docker service inspect --format {{json .Spec", 0, ARGS ++ "\nnull\ntraefik:2.11.2@sha256:abc\n");
        try self.on("$HOME/.cowshed/traefik-routes", 0, "/root/.cowshed/traefik-routes");
        try self.on("docker service ls -q", 0, "s1\ns2\n");
        try self.on("docker service inspect --format {{if", 0, "traefik.http.routers.site.rule=Host(`site.example`)\n");
        try self.on("--resolve", 0, "301 200 ");
        try self.on("service.json", 0, "/root/.cowshed/backups/traefik-1");
        // After the update, Traefik reads as adopted, on the network, with its routers.
        try self.after("docker service update", "docker inspect --format {{json", 0, "null\n" ++ ARGS[0 .. ARGS.len - 1] ++ ",\"--providers.file.directory=/cowshed-routes\",\"--api.insecure=true\"]\ncowshed network_public \ntraefik_traefik\n");
        try self.on("api/http/routers", 0, ROUTERS);
    }

    fn deinit(self: *Harness) void {
        self.arena.deinit();
    }

    fn on(self: *Harness, contains: []const u8, exit_code: u8, stdout: []const u8) !void {
        try self.fake.on(contains, .{ .result = .{ .exit_code = exit_code, .stdout = stdout, .stderr = "the error" } });
    }

    fn after(self: *Harness, trigger: []const u8, contains: []const u8, exit_code: u8, stdout: []const u8) !void {
        try self.fake.onAfter(trigger, contains, .{ .result = .{ .exit_code = exit_code, .stdout = stdout, .stderr = "the error" } });
    }

    fn adoptIt(self: *Harness, confirmed: bool) !bool {
        const config: Config = .{ .service = "s", .image = "i", .host = "h" };
        return adopt.run(self.arena.allocator(), self.fake.remote(), &self.output.writer, config, "me", confirmed);
    }

    fn says(self: *Harness, text: []const u8) !void {
        if (std.mem.indexOf(u8, self.output.written(), text) == null) {
            std.debug.print("output:\n{s}\n", .{self.output.written()});
            return error.TestExpectedOutput;
        }
    }

    fn touchedNothing(self: *Harness) !void {
        for ([_][]const u8{ "service update", "service rollback", "network create", "mkdir -p /", "docker run" }) |change| {
            try testing.expect(!self.fake.ran(change));
        }
    }

    fn noSecret(self: *Harness) !void {
        try testing.expect(std.mem.indexOf(u8, self.output.written(), "s3cret-owner") == null);
    }
};

test "a Swarm Traefik, without --yes: says all, changes nothing" {
    var h = Harness.create();
    defer h.deinit();
    try h.start();
    try testing.expect(try h.adoptIt(false));
    try h.says("Swarm service `traefik_traefik`");
    try h.says("makes the attachable overlay network `cowshed`");
    try h.says("answers only inside Traefik's container");
    try h.says("router site@docker is enabled");
    try h.says("site.example answers `/`");
    try h.says("Run it again with `--yes`");
    try h.says("deploys `traefik_traefik` from its own file again takes this away");
    try h.says("      - \"--providers.file.directory=/cowshed-routes\"\n      - \"--api.insecure=true\"\n      - \"--entrypoints.traefik.address=127.0.0.1:8080\"\n    volumes");
    try h.touchedNothing();
    try h.noSecret();
    // Never the Compose path.
    try testing.expect(!h.fake.ran("com.docker.compose.project"));
}

test "a Swarm Traefik, with --yes: backup, proof, network, then one update" {
    var h = Harness.create();
    defer h.deinit();
    try h.start();
    try testing.expect(try h.adoptIt(true));
    const order = [_][]const u8{ "service.json", "mkdir -p /root/.cowshed/traefik-routes", "docker run -d --name cowshed-adopt-test", "network create --driver overlay --attachable cowshed", "docker service update" };
    for (order[0 .. order.len - 1], order[1..]) |a, b| {
        try testing.expect(h.fake.position(a).? < h.fake.position(b).?);
    }
    try testing.expect(h.fake.ran("--mount-add type=bind,source=/root/.cowshed/traefik-routes,target=/cowshed-routes --network-add cowshed traefik_traefik"));
    try testing.expect(h.fake.ran("'--providers.file.directory=/cowshed-routes' '--api.insecure=true' '--entrypoints.traefik.address=127.0.0.1:8080'"));
    try testing.expect(h.fake.ran("'--api.dashboard=true' '--providers.docker.swarmMode=true'"));
    try testing.expect(h.fake.ran("traefik:2.11.2@sha256:abc --api.dashboard=true"));
    try testing.expect(h.fake.ran("docker rm -f cowshed-adopt-test"));
    try testing.expect(!h.fake.ran("service rollback"));
    try testing.expect(!h.fake.ran("-p 80"));
    try h.says("before: site.example answers 301 200 (http, https)");
    try h.says("check: router site@docker enabled");
    try h.says("adopted: routes folder /cowshed-routes, network cowshed");
}

test "a Swarm Traefik: a failure before the cut changes nothing that runs" {
    const cases = [_]struct { contains: []const u8, says: []const u8 }{
        .{ .contains = "service.json", .says = "could not back up" },
        .{ .contains = "docker run -d --name cowshed-adopt-test", .says = "did not start" },
        .{ .contains = "test -w", .says = "did not come up" },
        .{ .contains = "network create", .says = "could not make the network" },
    };
    for (cases) |case| {
        var h = Harness.create();
        defer h.deinit();
        try h.start();
        try h.on(case.contains, 1, "");
        try testing.expect(!try h.adoptIt(true));
        try h.says(case.says);
        try testing.expect(!h.fake.ran("service update"));
        try testing.expect(!h.fake.ran("service rollback"));
    }
}

test "a Swarm Traefik: worse after, or the update failing, rolls the service back" {
    {
        var h = Harness.create();
        defer h.deinit();
        try h.start();
        try h.after("docker service update", "--resolve", 0, "502 000 ");
        try testing.expect(!try h.adoptIt(true));
        try h.says("site.example answered 301 and now 502");
        try h.says("The service was rolled back");
        try testing.expect(h.fake.position("service rollback").? > h.fake.position("service update").?);
    }
    {
        var h = Harness.create();
        defer h.deinit();
        try h.start();
        try h.on("docker service update", 1, "");
        try testing.expect(!try h.adoptIt(true));
        try h.says("Swarm could not update it");
        try testing.expect(h.fake.ran("service rollback"));
    }
}

test "a Swarm Traefik Cowshed will not change by itself: refused, untouched" {
    const cases = [_]struct { contains: []const u8, exit_code: u8 = 0, stdout: []const u8, says: []const u8 }{
        .{ .contains = "docker node ls", .stdout = "n1\nn2\n", .says = "has 2 nodes" },
        .{ .contains = "docker node ls", .exit_code = 1, .stdout = "", .says = "runs on a manager" },
        .{ .contains = "docker network inspect --format {{.Driver}}", .stdout = "bridge false local\n", .says = "not an attachable overlay" },
        .{ .contains = "docker service inspect --format {{json .Spec", .stdout = ARGS ++ "\n[\"/bin/sh\"]\ntraefik:2.11.2\n", .says = "replaces its image's entrypoint" },
        .{ .contains = "docker service inspect --format {{json .Spec", .stdout = "[\"--entrypoints.web.address=:80\",\"--log.format='x'\"]\nnull\ntraefik:2.11.2\n", .says = "holds a quote" },
    };
    for (cases) |case| {
        var h = Harness.create();
        defer h.deinit();
        try h.start();
        try h.on(case.contains, case.exit_code, case.stdout);
        try testing.expect(!try h.adoptIt(true));
        try h.says(case.says);
        try h.touchedNothing();
    }
}

test "a Swarm Traefik already adopted: nothing to do" {
    var h = Harness.create();
    defer h.deinit();
    try h.start();
    try h.on("docker inspect --format {{json", 0, "null\n[\"--entrypoints.web.address=:80\",\"--providers.file.directory=/cowshed-routes\",\"--api.insecure=true\"]\ncowshed network_public \ntraefik_traefik\n");
    try h.on("docker network inspect --format {{.Driver}}", 0, "overlay true swarm\n");
    try h.on("{{range $name, $_ := .NetworkSettings.Networks}}{{$name}} {{end}} abc", 0, "cowshed network_public \n");
    try testing.expect(try h.adoptIt(true));
    try h.says("nothing to do");
    try h.touchedNothing();
}

test "Traefik 3's Swarm provider names its routers @swarm" {
    try testing.expectEqualStrings("swarm", providerOf(&.{ "--entrypoints.web.address=:80", "--providers.swarm.network=public" }));
    try testing.expectEqualStrings("docker", providerOf(&.{"--providers.docker.swarmMode=true"}));
}
