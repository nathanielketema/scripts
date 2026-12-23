//usr/bin/env zig run "$0" -- "$@"; exit
const std = @import("std");
const assert = std.debug.assert;
const fatal = std.process.fatal;

const Shell = @import("./stdx.zig").Shell;

const usage = "usage: ./gac [--help]";

pub fn main(init: std.process.Init) !void {
    var shell = try Shell.create(init.io, init.gpa, init.environ_map);
    defer shell.destroy();

    var args = init.minimal.args.iterate();
    assert(args.skip()); // Skip executable

    const arg = args.next();
    if (arg) |cmd| {
        if (std.mem.eql(u8, cmd, "--help")) {
            std.debug.print(
                \\{s}
                \\
                \\This script runs the following commands in order.
                \\
                \\- `git add .`
                \\- `git commit -m .`
                \\
            , .{usage});
            return;
        } else {
            fatal("{s}\n", .{usage});
        }
    }

    if (!shell.executable_available("git")) {
        fatal(
            \\unable to find `git` command.
            \\
            \\Please make sure you download `git` and add it to your path. 
        , .{});
    }

    const git_add = try shell.run("git add .", .{});
    if (!git_add.term.success()) fatal("'git add .` failed\n{s}\n", .{git_add.stderr});

    const git_commit = try shell.run("git commit -m .", .{});
    if (!git_commit.term.success()) fatal("`git commit -m .` failed\n{s}\n", .{git_commit.stderr});
}
