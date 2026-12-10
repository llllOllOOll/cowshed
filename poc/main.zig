//! A proof of concept, not Cowshed: the command line as the interface, for someone who
//! wants an app live without reading the docs. Everything here is simulated: no server,
//! no Docker, no file written. It shows the look (colours, marks, bars, questions with
//! arrow keys) and the flow (doctor, a guided init, deploy, status). Without a
//! terminal, or with NO_COLOR, it prints plain text and takes each default.

const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
const Reader = Io.Reader;

const SPINNER = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
const FRAME_MS = 80;
const BAR_WIDTH = 28;

const Color = enum {
    reset,
    bold,
    dim,
    green,
    yellow,
    red,
    cyan,
    magenta,

    fn code(self: Color) []const u8 {
        return switch (self) {
            .reset => "\x1b[0m",
            .bold => "\x1b[1m",
            .dim => "\x1b[2m",
            .green => "\x1b[38;5;114m",
            .yellow => "\x1b[38;5;179m",
            .red => "\x1b[38;5;174m",
            .cyan => "\x1b[38;5;110m",
            .magenta => "\x1b[38;5;176m",
        };
    }
};

const Ui = struct {
    io: Io,
    out: *Writer,
    in: *Reader,
    /// A terminal on both ends: colours, animation, raw keys.
    live: bool,
    color: bool,
    stdin: Io.File,

    fn c(self: Ui, color: Color) []const u8 {
        return if (self.color) color.code() else "";
    }

    fn print(self: Ui, comptime format: []const u8, args: anytype) !void {
        try self.out.print(format, args);
        try self.out.flush();
    }

    fn pause(self: Ui, ms: i64) !void {
        if (!self.live) return;
        try self.io.sleep(.fromMilliseconds(ms), .awake);
    }

    fn header(self: Ui, title: []const u8, detail: []const u8) !void {
        try self.print("\n{s}●{s} {s}cowshed{s} {s}{s}{s}  {s}{s}{s}\n\n", .{
            self.c(.green), self.c(.reset), self.c(.bold),  self.c(.reset),
            self.c(.cyan),  title,          self.c(.reset), self.c(.dim),
            detail,         self.c(.reset),
        });
    }

    fn ok(self: Ui, what: []const u8, detail: []const u8) !void {
        try self.print("  {s}✓{s} {s} {s}{s}{s}\n", .{ self.c(.green), self.c(.reset), what, self.c(.dim), detail, self.c(.reset) });
    }

    fn missing(self: Ui, what: []const u8, fix: []const u8) !void {
        try self.print("  {s}✗ {s}{s} {s}→ {s}{s}\n", .{ self.c(.red), what, self.c(.reset), self.c(.dim), fix, self.c(.reset) });
    }

    fn warn(self: Ui, what: []const u8, detail: []const u8) !void {
        try self.print("  {s}! {s}{s} {s}{s}{s}\n", .{ self.c(.yellow), what, self.c(.reset), self.c(.dim), detail, self.c(.reset) });
    }

    fn next(self: Ui, command: []const u8) !void {
        try self.print("\n  {s}next:{s} {s}{s}{s}\n\n", .{ self.c(.dim), self.c(.reset), self.c(.bold), command, self.c(.reset) });
    }

    /// A step that takes a while: a spinner, then a mark and how long it took.
    fn step(self: Ui, what: []const u8, ms: i64, took: []const u8) !void {
        if (self.live) {
            var elapsed: i64 = 0;
            var frame: usize = 0;
            while (elapsed < ms) : ({
                elapsed += FRAME_MS;
                frame += 1;
            }) {
                try self.print("\r\x1b[2K  {s}{s}{s} {s}", .{ self.c(.cyan), SPINNER[frame % SPINNER.len], self.c(.reset), what });
                try self.pause(FRAME_MS);
            }
            try self.print("\r\x1b[2K", .{});
        }
        try self.ok(what, took);
    }

    /// While the person or their agent fixes something: it looks again every few
    /// seconds and goes on by itself. Ctrl+C stops, with nothing changed.
    fn waitFor(self: Ui, what: []const u8, ms: i64) !void {
        if (!self.live) return;
        var elapsed: i64 = 0;
        var frame: usize = 0;
        while (elapsed < ms) : ({
            elapsed += FRAME_MS;
            frame += 1;
        }) {
            try self.print("\r\x1b[2K  {s}{s}{s} waiting for {s} {s}· checking every 3 s · ctrl+c to stop{s}", .{
                self.c(.yellow), SPINNER[frame % SPINNER.len], self.c(.reset), what, self.c(.dim), self.c(.reset),
            });
            try self.pause(FRAME_MS);
        }
        try self.print("\r\x1b[2K", .{});
    }

    /// Sending the image: a bar that fills, in MB.
    fn bar(self: Ui, what: []const u8, total_mb: u32) !void {
        if (self.live) {
            var sent: u32 = 0;
            while (sent <= total_mb) : (sent += 2) {
                const filled = sent * BAR_WIDTH / total_mb;
                try self.print("\r\x1b[2K  {s}{s}{s} {s} {s}", .{ self.c(.cyan), SPINNER[sent % SPINNER.len], self.c(.reset), what, self.c(.green) });
                for (0..BAR_WIDTH) |i| try self.out.writeAll(if (i < filled) "━" else "");
                try self.print("{s}", .{self.c(.dim)});
                for (filled..BAR_WIDTH) |_| try self.out.writeAll("─");
                try self.print("{s} {d}/{d} MB", .{ self.c(.reset), sent, total_mb });
                try self.pause(45);
            }
            try self.print("\r\x1b[2K", .{});
        }
        var detail: [32]u8 = undefined;
        try self.ok(what, try std.fmt.bufPrint(&detail, "{d} MB", .{total_mb}));
    }

    /// A line of text; empty takes the default.
    fn ask(self: Ui, arena: std.mem.Allocator, question: []const u8, default: ?[]const u8) ![]const u8 {
        try self.print("{s}?{s} {s}", .{ self.c(.yellow), self.c(.reset), question });
        if (default) |value| try self.print(" {s}[{s}]{s}", .{ self.c(.dim), value, self.c(.reset) });
        try self.print(": ", .{});
        if (!self.live) {
            const value = default orelse "";
            try self.print("{s}\n", .{value});
            return value;
        }
        const line = (try self.in.takeDelimiter('\n')) orelse "";
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0) return default orelse "";
        return arena.dupe(u8, trimmed);
    }

    /// Typed with no echo: a dot for each character. Never kept, never printed.
    fn askSecret(self: Ui, arena: std.mem.Allocator, question: []const u8) ![]const u8 {
        try self.print("{s}?{s} {s}: ", .{ self.c(.yellow), self.c(.reset), question });
        if (!self.live) {
            try self.print("{s}(simulated){s}\n", .{ self.c(.dim), self.c(.reset) });
            return "simulated";
        }
        const saved = try rawMode(self.stdin);
        defer restore(self.stdin, saved);
        var value: std.ArrayList(u8) = .empty;
        while (true) {
            const byte = try self.in.takeByte();
            switch (byte) {
                '\r', '\n' => break,
                3 => return error.Cancelled,
                127, 8 => if (value.items.len > 0) {
                    _ = value.pop();
                    try self.print("\x08 \x08", .{});
                },
                else => {
                    try value.append(arena, byte);
                    try self.print("{s}•{s}", .{ self.c(.dim), self.c(.reset) });
                },
            }
        }
        try self.print("\n", .{});
        return value.items;
    }

    /// One of a list, with the arrow keys and enter. Returns its index.
    fn choose(self: Ui, question: []const u8, options: []const [2][]const u8) !usize {
        try self.print("{s}?{s} {s}\n", .{ self.c(.yellow), self.c(.reset), question });
        if (!self.live) {
            try self.print("  {s} {s}(default){s}\n", .{ options[0][0], self.c(.dim), self.c(.reset) });
            return 0;
        }
        const saved = try rawMode(self.stdin);
        defer restore(self.stdin, saved);
        try self.print("\x1b[?25l", .{});
        defer self.print("\x1b[?25h", .{}) catch {};
        var selected: usize = 0;
        while (true) {
            for (options, 0..) |option, i| {
                if (i == selected) {
                    try self.print("\x1b[2K  {s}❯ {s}{s} {s}{s}{s}\n", .{ self.c(.green), option[0], self.c(.reset), self.c(.dim), option[1], self.c(.reset) });
                } else {
                    try self.print("\x1b[2K    {s} {s}{s}{s}\n", .{ option[0], self.c(.dim), option[1], self.c(.reset) });
                }
            }
            try self.print("\x1b[2K  {s}↑↓ choose · enter confirm{s}", .{ self.c(.dim), self.c(.reset) });
            const byte = try self.in.takeByte();
            switch (byte) {
                '\r', '\n' => break,
                3, 'q' => return error.Cancelled,
                'k' => selected = (selected + options.len - 1) % options.len,
                'j' => selected = (selected + 1) % options.len,
                0x1b => if (try self.in.takeByte() == '[') switch (try self.in.takeByte()) {
                    'A' => selected = (selected + options.len - 1) % options.len,
                    'B' => selected = (selected + 1) % options.len,
                    else => {},
                },
                else => {},
            }
            try self.print("\r\x1b[{d}A", .{options.len});
        }
        // Leave only the answer on screen.
        try self.print("\r\x1b[2K\x1b[{d}A", .{options.len});
        for (options) |_| try self.print("\x1b[2K\n", .{});
        try self.print("\x1b[{d}A  {s}{s}{s}\n", .{ options.len, self.c(.green), options[selected][0], self.c(.reset) });
        return selected;
    }
};

fn rawMode(file: Io.File) !std.posix.termios {
    const saved = try std.posix.tcgetattr(file.handle);
    var raw = saved;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    try std.posix.tcsetattr(file.handle, .NOW, raw);
    return saved;
}

fn restore(file: Io.File, saved: std.posix.termios) void {
    std.posix.tcsetattr(file.handle, .NOW, saved) catch {};
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buffer);
    var in_buffer: [256]u8 = undefined;
    const stdin_file = Io.File.stdin();
    var stdin = stdin_file.readerStreaming(io, &in_buffer);

    const live = try Io.File.stdout().isTty(io) and try stdin_file.isTty(io);
    const ui: Ui = .{
        .io = io,
        .out = &stdout.interface,
        .in = &stdin.interface,
        .live = live,
        .color = live and init.environ_map.get("NO_COLOR") == null,
        .stdin = stdin_file,
    };

    const command: []const u8 = if (args.len > 1) args[1] else "";
    const flag: []const u8 = if (args.len > 2) args[2] else "";
    const result = if (std.mem.eql(u8, command, "doctor"))
        doctor(ui, arena, !std.mem.eql(u8, flag, "--fixed"))
    else if (std.mem.eql(u8, command, "init"))
        guidedInit(ui, arena)
    else if (std.mem.eql(u8, command, "deploy"))
        deploy(ui, std.mem.eql(u8, flag, "--fail"))
    else if (std.mem.eql(u8, command, "status"))
        status(ui)
    else
        usage(ui);
    result catch |err| switch (err) {
        error.Cancelled => {
            try ui.print("\n{s}cancelled: nothing changed{s}\n", .{ ui.c(.dim), ui.c(.reset) });
            std.process.exit(1);
        },
        else => return err,
    };
}

fn usage(ui: Ui) !void {
    try ui.header("proof of concept", "everything simulated: no server, nothing written");
    try ui.print(
        \\  {s}cowshed-poc doctor{s}            two missing, and it offers to fix them
        \\  {s}cowshed-poc doctor --fixed{s}    the same, after fixing them
        \\  {s}cowshed-poc init{s}              asks what it needs, server to first config
        \\  {s}cowshed-poc deploy{s}            the first deploy, step by step
        \\  {s}cowshed-poc deploy --fail{s}     a deploy whose new version fails its health
        \\  {s}cowshed-poc status{s}            day to day: what is live, the versions
        \\
        \\
    , .{
        ui.c(.bold), ui.c(.reset), ui.c(.bold), ui.c(.reset), ui.c(.bold), ui.c(.reset),
        ui.c(.bold), ui.c(.reset), ui.c(.bold), ui.c(.reset), ui.c(.bold), ui.c(.reset),
    });
}

/// Something missing: it says so and offers to fix it, to wait while the person (or
/// their agent) does, or to stop. It never fixes anything without that yes.
fn doctor(ui: Ui, arena: std.mem.Allocator, broken: bool) !void {
    try ui.header("doctor", "what this machine needs · ~/projects/shop");
    try ui.step("git", 300, "14 commits");
    try ui.step("ssh, ssh-keygen", 250, "OpenSSH 9.9");
    if (broken) {
        try ui.pause(300);
        try ui.missing("Docker", "not found");
        switch (try ui.choose("Docker builds your app. What should I do?", &.{
            .{ "Install it for me", "Docker's official script; asks for your sudo password" },
            .{ "I'll install it", "or my agent: I wait here and go on when it is there" },
            .{ "Stop here", "nothing changed" },
        })) {
            0 => {
                _ = try ui.askSecret(arena, "sudo password for seven (used once, not kept)");
                try ui.step("Ubuntu 24.04, x86_64", 300, "");
                try ui.step("Docker's script fetched from get.docker.com", 700, "checked");
                try ui.step("Docker Engine installed", 3000, "27.3");
                try ui.step("Docker started, and starts with the machine", 600, "");
                try ui.step("seven added to the docker group", 300, "no sudo for Docker from now on");
            },
            1 => {
                try ui.print("  Install Docker Engine (Linux) or Docker Desktop (macOS).\n", .{});
                try ui.print("  {s}Or ask your agent:{s} \"install Docker on this machine and start it\"\n", .{ ui.c(.dim), ui.c(.reset) });
                try ui.waitFor("Docker", 5000);
                try ui.ok("Docker", "27.3, running");
            },
            else => return stopHere(ui),
        }

        try ui.missing("Dockerfile", "none at the project's root");
        switch (try ui.choose("The Dockerfile says how to build the app. What should I do?", &.{
            .{ "Write one for me", "from what the project uses" },
            .{ "I'll write it", "or my agent: I wait here and go on when it is there" },
            .{ "Stop here", "nothing changed" },
        })) {
            0 => {
                try ui.step("a Node.js 22 app", 600, "package.json, npm start, port 3000");
                try ui.print("\n", .{});
                const lines = [_][]const u8{
                    "FROM node:22-slim",
                    "WORKDIR /app",
                    "COPY package*.json ./",
                    "RUN npm ci --omit=dev",
                    "COPY . .",
                    "EXPOSE 3000",
                    "CMD [\"npm\", \"start\"]",
                };
                for (lines) |line| try ui.print("    {s}│{s} {s}\n", .{ ui.c(.dim), ui.c(.reset), line });
                try ui.print("\n", .{});
                if (try ui.choose("Save it as Dockerfile?", &.{
                    .{ "Yes", "you can edit it later" },
                    .{ "No", "nothing written; stop here" },
                }) != 0) return stopHere(ui);
                try ui.ok("Dockerfile written", "(simulated) commit it: only what is committed ships");
            },
            1 => {
                try ui.waitFor("a Dockerfile", 4000);
                try ui.ok("Dockerfile", "port 3000 from EXPOSE");
            },
            else => return stopHere(ui),
        }
    } else {
        try ui.step("Docker", 400, "27.3, running, no sudo needed");
        try ui.step("Dockerfile", 200, "port 3000 from EXPOSE");
    }
    try ui.warn("Cowshed 0.1.0", "0.2.0 is out: cowshed update (not required)");
    try ui.print("\n  {s}Ready.{s}\n\n", .{ ui.c(.green), ui.c(.reset) });
    if (try ui.choose("Go on to set up your server?", &.{
        .{ "Yes", "cowshed init" },
        .{ "Not now", "" },
    }) == 0) return guidedInit(ui, arena);
    try ui.next("cowshed init");
}

fn stopHere(ui: Ui) !void {
    try ui.print("\n  Stopped. Nothing was changed.\n", .{});
    try ui.next("cowshed doctor");
}

fn guidedInit(ui: Ui, arena: std.mem.Allocator) !void {
    try ui.header("init", "from nothing to a config, by questions");
    try ui.print("  {s}This machine{s}\n", .{ ui.c(.bold), ui.c(.reset) });
    try ui.step("git, ssh, Docker, Dockerfile", 600, "all there");

    try ui.print("\n  {s}Your server{s}\n", .{ ui.c(.bold), ui.c(.reset) });
    const host = try ui.ask(arena, "Server address (IP or name)", "203.0.113.24");
    const user = try ui.ask(arena, "SSH user", "root");
    _ = try ui.askSecret(arena, "Password, only to install a key (not kept)");
    try ui.step("key ~/.ssh/cowshed_ed25519 made", 500, "your own keys untouched");
    var line: [128]u8 = undefined;
    try ui.step(try std.fmt.bufPrint(&line, "key installed for {s}@{s}", .{ user, host }), 900, "no password from now on");
    try ui.step("Ubuntu 24.04, arm64, 4 GB", 600, "");
    try ui.ok("ports 80 and 443 free", "Cowshed starts its own Traefik, with HTTPS");
    try ui.warn("Docker is not on the server", "setup installs it");
    try ui.warn("the provider's firewall", "cannot be seen from inside: tested from outside after setup");

    try ui.print("\n  {s}The app{s}\n", .{ ui.c(.bold), ui.c(.reset) });
    _ = try ui.ask(arena, "Name", "shop");
    _ = try ui.ask(arena, "Port the app listens on", "3000");
    _ = try ui.ask(arena, "Health path, answering 200 with no login", "/up");
    const where = try ui.choose("Where should it answer?", &.{
        .{ "My domain", "with HTTPS" },
        .{ "No domain yet", "a temporary address with the IP, for a test" },
    });
    if (where == 0) {
        const domain = try ui.ask(arena, "Domain", "shop.example.com");
        try ui.print("\n  Create this record at your domain's registrar:\n\n", .{});
        try ui.print("    {s}type  name   value{s}\n    A     {s}  {s}\n\n", .{ ui.c(.dim), ui.c(.reset), domain[0 .. std.mem.indexOfScalar(u8, domain, '.') orelse domain.len], host });
        try ui.step(try std.fmt.bufPrint(&line, "{s} points to {s}", .{ domain, host }), 2400, "checked every 30 s");
    } else {
        try ui.ok("203-0-113-24.sslip.io", "temporary, for a test");
    }

    try ui.print("\n  {s}Secrets{s} {s}names found in .env.example; values never reach git, a command line or a log{s}\n", .{ ui.c(.bold), ui.c(.reset), ui.c(.dim), ui.c(.reset) });
    _ = try ui.askSecret(arena, "DATABASE_URL");
    _ = try ui.askSecret(arena, "STRIPE_KEY");
    _ = try ui.ask(arena, "APP_ENV", "production");

    try ui.print("\n", .{});
    try ui.ok("config/deploy.yml", "(simulated: not written)");
    try ui.ok(".cowshed/secrets, kept out of git", "(simulated: not written)");
    try ui.next("cowshed deploy");
}

fn deploy(ui: Ui, fail: bool) !void {
    try ui.header("deploy", "shop · a1b2c3d · to 203.0.113.24");
    try ui.step("server ready: Docker 27.3, Traefik 3.3", 900, "first time: 48 s");
    try ui.step("image built on this machine", 1500, "1 min 12 s");
    try ui.bar("sending what the server lacks", 38);
    try ui.step("secrets written to the server, by stdin", 300, "2");
    try ui.step("new version started beside the old one", 700, "shop-web-a1b2c3d");
    if (fail) {
        if (ui.live) {
            var waited: u32 = 0;
            while (waited <= 30) : (waited += 3) {
                try ui.print("\r\x1b[2K  {s}{s}{s} asking http://shop-web-a1b2c3d:3000/up {s}{d}/120 s{s}", .{ ui.c(.cyan), SPINNER[waited % SPINNER.len], ui.c(.reset), ui.c(.dim), waited * 4, ui.c(.reset) });
                try ui.pause(120);
            }
            try ui.print("\r\x1b[2K", .{});
        }
        try ui.print("  {s}✗ the new version did not answer /up in 120 s{s}\n", .{ ui.c(.red), ui.c(.reset) });
        try ui.print("\n  {s}Its last lines:{s}\n", .{ ui.c(.dim), ui.c(.reset) });
        try ui.print("  {s}│{s} error: DATABASE_URL: connection refused (db:5432)\n", .{ ui.c(.dim), ui.c(.reset) });
        try ui.print("\n  {s}●{s} {s}9f8e7d6 keeps serving{s}: nothing was switched.\n", .{ ui.c(.green), ui.c(.reset), ui.c(.bold), ui.c(.reset) });
        try ui.print("  The app could not reach its database. Check DATABASE_URL, then deploy again.\n", .{});
        try ui.next("cowshed deploy");
        return;
    }
    try ui.step("answers /up", 1200, "7 s");
    try ui.step("traffic moved to a1b2c3d", 500, "");
    try ui.step("old version drained and stopped", 900, "9f8e7d6");
    try ui.print("\n  {s}●{s} {s}live{s}  {s}https://shop.example.com{s} {s}answers 200 from outside{s}\n\n", .{
        ui.c(.green), ui.c(.reset), ui.c(.bold), ui.c(.reset), ui.c(.cyan), ui.c(.reset), ui.c(.dim), ui.c(.reset),
    });
}

fn status(ui: Ui) !void {
    try ui.header("status", "shop · 203.0.113.24");
    try ui.print("  {s}●{s} {s}a1b2c3d live{s}  {s}https://shop.example.com{s} {s}200 · up 3 h 12 min{s}\n", .{
        ui.c(.green), ui.c(.reset), ui.c(.bold), ui.c(.reset), ui.c(.cyan), ui.c(.reset), ui.c(.dim), ui.c(.reset),
    });
    try ui.print("  {s}! 3 files not committed: not in the next deploy{s}\n\n", .{ ui.c(.yellow), ui.c(.reset) });
    try ui.print("  {s}VERSION   WHEN              STATE{s}\n", .{ ui.c(.dim), ui.c(.reset) });
    try ui.print("  {s}a1b2c3d   today 14:02       live{s}\n", .{ ui.c(.green), ui.c(.reset) });
    try ui.print("  9f8e7d6   yesterday 18:40   {s}stopped · cowshed rollback 9f8e7d6{s}\n", .{ ui.c(.dim), ui.c(.reset) });
    try ui.print("  5c4b3a2   12/11 09:15       {s}stopped · cowshed rollback 5c4b3a2{s}\n", .{ ui.c(.dim), ui.c(.reset) });
    try ui.print("\n  {s}disk  {s} ", .{ ui.c(.dim), ui.c(.reset) });
    try meter(ui, 41);
    try ui.print("  {s}memory{s} ", .{ ui.c(.dim), ui.c(.reset) });
    try meter(ui, 63);
    try ui.next("cowshed deploy · cowshed logs · cowshed rollback <version>");
}

/// A bar like the status line's: green, yellow from 80 %, red from 95 %.
fn meter(ui: Ui, percent: u32) !void {
    const width = 16;
    const filled = percent * width / 100;
    const color: Color = if (percent >= 95) .red else if (percent >= 80) .yellow else .green;
    try ui.print("{s}", .{ui.c(color)});
    for (0..filled) |_| try ui.out.writeAll("━");
    try ui.print("{s}", .{ui.c(.dim)});
    for (filled..width) |_| try ui.out.writeAll("─");
    try ui.print("{s} {s}{d}%{s}\n", .{ ui.c(.reset), ui.c(color), percent, ui.c(.reset) });
}
