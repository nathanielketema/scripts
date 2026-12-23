//usr/bin/env zig run "$0" -- "$@"; exit
const std = @import("std");
const assert = std.debug.assert;
const fatal = std.process.fatal;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Shell = @import("./stdx.zig").Shell;

const usage =
    \\usage: config <command>
    \\
    \\Available commands:
    \\
    \\- setup     setup full system
    \\- brew      keep all packages and casks up to date using Brewfile
    \\- stow      symlink $DOTFILES
;

const Command = enum {
    setup,
    brew,
    stow,

    fn from(command: []const u8) Command {
        return std.meta.stringToEnum(Command, command) orelse {
            fatal("invalid command: {s}\n\n{s}\n", .{ command, usage });
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const env = init.environ_map;

    var argv = init.minimal.args.iterate();
    const exe = argv.skip();
    assert(exe);

    const arg = argv.next() orelse {
        std.debug.print("{s}\n", .{usage});
        return;
    };
    if (std.mem.eql(u8, arg, "--help")) {
        std.debug.print("{s}\n", .{usage});
        return;
    }

    var shell = try Shell.create(io, gpa, env);
    defer shell.destroy();

    const command: Command = .from(arg);
    switch (command) {
        .setup => try setup(),
        .brew => try brew(shell),
        .stow => try stow(shell),
    }
}

pub fn setup() !void {
    @panic("TODO: setup");
}

pub fn brew(shell: *Shell) !void {
    if (!shell.executable_available("brew")) Errors.add_executable_unavailable("stow");

    try shell.spawn("brew update", .{});
    try shell.spawn("brew upgrade --greedy", .{});
    try shell.spawn("brew bundle install --global", .{});
    try shell.spawn("brew bundle cleanup --global --zap --force", .{});
    try shell.spawn("brew cleanup --prune=all", .{});
}

pub fn stow(shell: *Shell) !void {
    if (!shell.executable_available("stow")) Errors.add_executable_unavailable("stow");

    const path_dotfiles = shell.env.get("DOTFILES") orelse Errors.add_env_not_set("DOTFILES");

    const dir_dotfiles = Io.Dir.openDir(
        .cwd(),
        shell.io,
        path_dotfiles,
        .{ .iterate = true },
    ) catch |err| switch (err) {
        error.FileNotFound => fatal(
            \\unable to locate your dotfiles.
            \\
            \\I expected to find them at:
            \\
            \\    {s}
            \\
            \\Run `config setup` to initialize your system.
        , .{path_dotfiles}),
        else => fatal(
            "{t}: unable to open dotfiles directory: {s}\n",
            .{ err, path_dotfiles },
        ),
    };
    defer dir_dotfiles.close(shell.io);

    var dotfiles = dir_dotfiles.iterate();
    while (try dotfiles.next(shell.io)) |dotfile| {
        if (dotfile.kind != .directory) continue;
        if (std.mem.eql(u8, dotfile.name, ".git")) continue;
        assert(dotfile.name.len > 0);

        const stow_dir = try shell.run(
            "stow --dir={s} --target={s} -- {s}",
            .{ path_dotfiles, try shell.home_path(), dotfile.name },
        );
        if (!stow_dir.term.success()) fatal("`stow` failed\n{s}", .{stow_dir.stderr});
    }
}

fn install_homebrew(shell: *Shell) !void {
    try shell.spawn(
        "/bin/bash -c \"{s}\"",
        .{"$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"},
    );
}

fn setup_paths(io: Io, path_home: []const u8) !void {
    const dir_home = try Io.Dir.openDir(.cwd(), io, path_home, .{});
    defer dir_home.close(io);

    try dir_home.createDirPath(io, "personal");
    try dir_home.createDirPath(io, "source");
    try dir_home.createDirPath(io, "school");
    try dir_home.createDirPath(io, "work");
    try dir_home.createDirPath(io, "misc");
}

fn clone_files(shell: *Shell, path_home: []const u8) !void {
    if (!shell.executable_available("git")) Errors.add_executable_unavailable("git");

    try shell.spawn(
        "git clone https://github.com/nathanielketema/.dotfiles.git {s}/{s}",
        .{ path_home, ".dotfiles/" },
    );

    try shell.spawn(
        "git clone https://github.com/nathanielketema/scripts.git {s}/{s}",
        .{ path_home, "personal/scripts/" },
    );
}

const Errors = struct {
    fn add_executable_unavailable(exe: []const u8) noreturn {
        fatal(
            \\unable to find `{s}` command.
            \\
            \\Please make sure to install it and add 
            \\it to your PATH.
            \\
        , .{exe});
    }

    fn add_env_not_set(env: []const u8) noreturn {
        fatal(
            \\The ${s} environment variable is not set. 
            \\Set it to the right directory and try again.
            \\
        , .{env});
    }
};
