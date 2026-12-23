//usr/bin/env zig run "$0" -- "$@"; exit
const std = @import("std");

const Shell = @import("./stdx.zig").Shell;

const usage = "usage: open_sioyek <pdf>";

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    const arena = init.arena.allocator();

    var shell = try Shell.create(init.io, init.gpa, env);
    defer shell.destroy();

    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 2) std.debug.print("{s}\n", .{usage});

    if (std.mem.eql(u8, argv[1], "--help")) {
        std.debug.print(
            \\{s}
            \\
            \\This script will open a pdf file in `sioyek` by opening 
            \\a new session depending on what terminal multiplexer it  
            \\finds itself in.
            \\
        , .{usage});
        return;
    }

    const pdf_name = argv[1];
    const tmux = env.get("TMUX") orelse "";
    const rex_block = env.get("REX_BLOCK") orelse "";
    const rex_session = env.get("REX_SESSION") orelse "";
    const rex_target = if (rex_block.len != 0) rex_block else rex_session;

    // A tmux pane nested inside Rex inherits the Rex environment.
    if (tmux.len == 0 and rex_target.len != 0) {
        const cwd = try std.process.currentPathAlloc(init.io, arena);
        const rex_run = try shell.run_raw(&.{
            "rex",    "run",    "-s",            rex_target,
            "-c",     cwd,      "--focus=false", "--",
            "sioyek", pdf_name, "--new-window",
        });
        if (!rex_run.term.success()) fatal("{s}", .{rex_run.stderr});
        return;
    }

    const tmux_new_window = try shell.run("tmux new-window sioyek {s} --new-window", .{pdf_name});
    if (!tmux_new_window.term.success()) fatal("{s}", .{tmux_new_window.stderr});

    const tmux_last_window = try shell.run("tmux last-window", .{});
    if (!tmux_last_window.term.success()) fatal("{s}", .{tmux_last_window.stderr});
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt, args);
    std.process.exit(1);
}
