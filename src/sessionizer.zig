//usr/bin/env zig run "$0" -- "$@"; exit
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const process = std.process;

const Shell = @import("./stdx.zig").Shell;

const Context = struct {
    io: Io,
    arena: Allocator,
    shell: Shell,
    env: *std.process.Environ.Map,
    home_path: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    var args = init.minimal.args.iterate();
    _ = args.skip(); // Skip program

    const ctx: Context = .{
        .io = io,
        .arena = arena,
        .shell = .init(io, arena),
        .env = init.environ_map,
        .home_path = init.environ_map.get("HOME") orelse
            fatal("error: couldn't find home path\n", .{}),
    };

    const selected_path = try select_path(ctx, args.next());
    try sessionize(ctx, selected_path);
}

fn select_path(ctx: Context, arg: ?[]const u8) ![]const u8 {
    // Path is provided as a command line argument.
    if (arg) |cmd| return std.mem.trim(u8, cmd, "\n\r");

    // Path is picked from the displayed option.
    const selected_path_raw = select_directory(ctx);
    var it = std.mem.tokenizeScalar(u8, selected_path_raw, '\n');
    const query = it.next().?;

    var selected_path: []const u8 = undefined;
    if (it.next()) |selected| {
        selected_path = std.mem.trim(u8, selected, "\n\r");
    } else { // Path has to be created.
        selected_path = try create_new_directory_and_return_selected(ctx, query);
    }
    return selected_path;
}

fn sessionize(ctx: Context, selected_path: []const u8) !void {
    const inside_tmux = env_set(ctx, "TMUX");
    const inside_rex = env_set(ctx, "REX_BLOCK") or env_set(ctx, "REX_SESSION");

    // A tmux pane nested inside Rex inherits the Rex environment.
    if (!inside_tmux and inside_rex) return sessionize_rex(ctx, selected_path);
    try sessionize_tmux(ctx, selected_path, inside_tmux);
}

fn env_set(ctx: Context, key: []const u8) bool {
    return if (ctx.env.get(key)) |value| value.len != 0 else false;
}

fn sessionize_tmux(ctx: Context, path: []const u8, inside_tmux: bool) !void {
    const basename = Io.Dir.path.basename(path);
    const name = try std.mem.replaceOwned(u8, ctx.arena, basename, ".", "_");

    if (!inside_tmux) {
        var child = try process.spawn(ctx.io, .{
            .argv = &.{ "tmux", "new-session", "-s", name, "-c", path },
        });
        const term = try child.wait(ctx.io);
        if (term != .exited or term.exited != 0) fatal("tmux new-session failed\n", .{});
        return;
    }

    const target = try ctx.arena.print("={s}", .{name});
    const check = try ctx.shell.run_raw(&.{ "tmux", "has-session", "-t", target });
    if (check.term != .exited or check.term.exited != 0) {
        _ = try run_checked(ctx, &.{ "tmux", "new-session", "-ds", name, "-c", path });
    }

    _ = try run_checked(ctx, &.{ "tmux", "switch-client", "-t", target });
}

const Session = struct {
    session_id: []const u8,
    label: ?[]const u8 = null,
};

fn sessionize_rex(ctx: Context, selected_path: []const u8) !void {
    const path = try Io.Dir.realPathFileAlloc(.cwd(), ctx.io, selected_path, ctx.arena);
    const name = Io.Dir.path.basename(path);
    const listed = try run_checked(ctx, &.{ "rex", "api", "call", "session.list" });
    const parsed = try std.json.parseFromSlice(
        struct { sessions: []Session },
        ctx.arena,
        listed,
        .{ .ignore_unknown_fields = true },
    );

    const id = for (parsed.value.sessions) |session| {
        const label = session.label orelse continue;
        if (std.mem.eql(u8, label, name)) break session.session_id;
    } else blk: {
        const created = try run_checked(ctx, &.{ "rex", "session", "new", "--cwd", path, name });
        break :blk std.mem.trim(u8, created, " \t\r\n");
    };
    if (id.len == 0) fatal("Rex returned an empty session ID\n", .{});

    const arg = try ctx.arena.print("session-id={s}", .{id});
    _ = try run_checked(ctx, &.{ "rex", "do", "session.select", arg });
}

fn run_checked(ctx: Context, argv: []const []const u8) ![]const u8 {
    const result = try ctx.shell.run_raw(argv);
    if (result.term != .exited or result.term.exited != 0) fatal("{s}\n", .{result.stderr});
    return result.stdout;
}

fn home(ctx: Context, path: []const u8) []const u8 {
    return Io.Dir.path.join(ctx.arena, &.{ ctx.home_path, path }) catch process.exit(1);
}

fn select_directory(ctx: Context) []const u8 {
    return ctx.shell.pipeline(&.{
        "find",
        home(ctx, "/"),
        home(ctx, "personal/"),
        home(ctx, "school/"),
        home(ctx, "school/dsu/4-fall-2026/"),
        home(ctx, "work/"),
        home(ctx, "misc/"),
        home(ctx, "cloned/"),
        "-mindepth",
        "1",
        "-maxdepth",
        "1",
        "-type",
        "d",
    }).pipe(&.{ "fzf", "--print-query" }).text();
}

fn select_destination(ctx: Context) []const u8 {
    const dirs_search =
        \\personal
        \\school
        \\misc
        \\work
        \\cloned
        \\
    ;
    return ctx.shell.pipeline(&.{
        "echo",
        dirs_search,
    }).pipe(&.{ "fzf", "--prompt=Select destination: " }).text();
}

fn create_new_directory_and_return_selected(ctx: Context, query: []const u8) ![]const u8 {
    const path_destination = std.mem.trim(u8, select_destination(ctx), "\n\r");
    const query_trimmed = std.mem.trim(u8, query, "\n\r");

    if (std.mem.startsWith(u8, query_trimmed, "https://github.com/") or
        std.mem.startsWith(u8, query_trimmed, "git@github.com:") or
        std.mem.startsWith(u8, query_trimmed, "https://codeberg.org/") or
        std.mem.startsWith(u8, query_trimmed, "ssh://git@codeberg.org/"))
    {
        const repo_name = Io.Dir.path.stem(query_trimmed);

        const path_target = try Io.Dir.path.join(ctx.arena, &.{
            home(ctx, path_destination),
            repo_name,
        });

        // The shell helper splits on spaces.
        _ = try ctx.shell.run("git clone {s} {s}", .{ query_trimmed, path_target });
        return path_target;
    }

    const path_new = try Io.Dir.path.join(ctx.arena, &.{
        home(ctx, path_destination),
        query_trimmed,
    });

    try Io.Dir.createDirPath(.cwd(), ctx.io, path_new);
    return path_new;
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt, args);
    std.process.exit(1);
}
