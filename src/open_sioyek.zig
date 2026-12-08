//usr/bin/env zig run "$0" -- "$@"; exit
const std = @import("std");
const Shell = @import("./stdx.zig").Shell;

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    const arena = init.arena.allocator();
    const shell: Shell = .init(init.io, arena);

    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 2) fatal("usage: open_sioyek <pdf>\n", .{});
    const pdf_name = argv[1];

    const tmux = env.get("TMUX") orelse "";
    const rex_block = env.get("REX_BLOCK") orelse "";
    const rex_session = env.get("REX_SESSION") orelse "";
    const rex_target = if (rex_block.len != 0) rex_block else rex_session;

    // A tmux pane nested inside Rex inherits the Rex environment.
    if (tmux.len == 0 and rex_target.len != 0) {
        const cwd = try std.process.currentPathAlloc(init.io, arena);
        return run_checked(shell, &.{
            "rex",    "run",    "-s",            rex_target,
            "-c",     cwd,      "--focus=false", "--",
            "sioyek", pdf_name, "--new-window",
        });
    }
    try run_checked(shell, &.{ "tmux", "new-window", "sioyek", pdf_name, "--new-window" });
    try run_checked(shell, &.{ "tmux", "last-window" });
}

fn run_checked(shell: Shell, argv: []const []const u8) !void {
    const result = try shell.run_raw(argv);
    if (result.term.exited != 0) fatal("{s}\n", .{result.stderr});
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt, args);
    std.process.exit(1);
}
