//usr/bin/env zig run "$0" -- "$@"; exit
const std = @import("std");
const assert = std.debug.assert;

const Shell = @import("./stdx.zig").Shell;

const usage = "usage: ./tmux_jump [--help]";

pub fn main(init: std.process.Init) !void {
    var shell = try Shell.create(init.io, init.gpa, init.environ_map);
    defer shell.destroy();

    var args = init.minimal.args.iterate();
    const exe = args.skip();
    assert(exe);

    if (args.next()) |cmd| {
        if (std.mem.eql(u8, cmd, "--help")) {
            std.debug.print(
                \\{s}
                \\
                \\This script will show a list of open tmux sessions using fzf. 
                \\It then will switch to the selected tmux session.
                \\
            , .{usage});
            return;
        } else {
            fatal("{s}\n", .{usage});
        }
    }

    if (!shell.executable_available("tmux")) {
        fatal(
            \\unable to find `tmux` command.
            \\
            \\Please make sure you download `tmux` and add it to your path. 
        , .{});
    }

    if (!shell.executable_available("fzf")) {
        fatal(
            \\unable to find `fzf` command.
            \\
            \\Please make sure you download `fzf` and add it to your path. 
        , .{});
    }

    const sessions = blk: {
        const result = try shell.run("tmux list-sessions -F #{{session_name}}", .{});
        if (!result.term.success()) fatal("{s}", .{result.stderr});
        break :blk std.mem.trim(u8, result.stdout, "\n\r");
    };

    if (sessions.len == 0) {
        std.debug.print("No tmux sessions available.\n", .{});
        return;
    }

    const session_name = blk: {
        const selected_session = try shell.pipeline()
            .pipe("echo {s}", .{sessions})
            .pipe_raw(&.{
                "fzf",
                "--header=[Enter] switch [Ctrl+D] kill session",
                "--bind=ctrl-d:execute-silent(tmux kill-session -t {})+reload(tmux list-sessions -F '#{session_name}')",
            })
            .run();
        if (!selected_session.term.success()) fatal("{s}", .{selected_session.stderr});

        if (selected_session.stdout.len == 0) return;
        break :blk std.mem.trim(u8, selected_session.stdout, "\n\r");
    };

    const tmux_has_session = try shell.run("tmux has-session -t={s}", .{session_name});
    if (tmux_has_session.term.success()) {
        const tmux_switch_client = try shell.run("tmux switch-client -t={s}", .{session_name});
        if (!tmux_switch_client.term.success()) fatal("{s}", .{tmux_switch_client.stderr});
    }
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt, args);
    std.process.exit(1);
}
