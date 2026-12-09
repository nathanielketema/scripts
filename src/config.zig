//usr/bin/env zig run "$0" -- "$@"; exit
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Shell = @import("./stdx.zig").Shell;

const usage =
    \\Usage: config <command>
    \\
    \\Available commands:
    \\    setup - setup full system
    \\    brew - keep all packages and casks up to date using Brewfile
    \\    stow - symlink $DOTFILES
    \\    help - show help docs
;

const Command = enum {
    setup,
    brew,
    stow,
    help,
};

const map: std.StaticStringMap(Command) = .initComptime(.{
    .{ "setup", .setup },
    .{ "brew", .brew },
    .{ "stow", .stow },
    .{ "help", .help },
});

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const env = init.environ_map;
    const arena = init.arena.allocator();

    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 2) fatal("{s}\n", .{usage});

    const config: Config = .init(io, arena, env);

    const command = if (map.get(argv[1])) |cmd| cmd else fatal("{s}\n", .{usage});
    switch (command) {
        .setup => try config.setup(),
        .brew => try config.brew(),
        .stow => try config.stow(),
        .help => std.debug.print("{s}\n", .{usage}),
    }
}

const Config = struct {
    io: Io,
    cwd: Io.Dir,
    env: *std.process.Environ.Map,
    shell: Shell,
    arena: Allocator,
    path_home: []const u8,

    pub fn init(io: Io, arena: Allocator, env: *std.process.Environ.Map) Config {
        const shell: Shell = .init(io, arena);
        const path_home = env.get("HOME") orelse
            fatal("error: $HOME env not set\n", .{});
        return .{
            .io = io,
            .cwd = Io.Dir.cwd(),
            .env = env,
            .shell = shell,
            .arena = arena,
            .path_home = path_home,
        };
    }

    pub fn setup(config: *const Config) !void {
        try config.install_homebrew();
        // try config.setup_environment();
        try config.setup_paths();
        try config.clone_files();
        try config.brew();
        try config.stow();
    }

    pub fn brew(config: *const Config) !void {
        const shell = config.shell;
        try shell.spawn("brew update", .{});
        try shell.spawn("brew upgrade --greedy", .{});
        try shell.spawn("brew bundle install --global", .{});
        try shell.spawn("brew bundle cleanup --global --zap --force", .{});
        try shell.spawn("brew cleanup --prune=all", .{});
    }

    pub fn stow(config: *const Config) !void {
        const path_dotfiles = try Io.Dir.path.join(config.arena, &.{
            config.path_home,
            ".dotfiles",
        });
        const dir_dotfiles = try config.cwd.openDir(config.io, path_dotfiles, .{
            .iterate = true,
        });
        defer dir_dotfiles.close(config.io);

        var dotfiles = dir_dotfiles.iterate();
        while (try dotfiles.next(config.io)) |dotfile| {
            if (dotfile.kind != .directory) continue;
            assert(dotfile.name.len > 0);
            try shell_run_wrapper(
                config.shell,
                "stow --dir={s} --target={s} -- {s}",
                .{ path_dotfiles, config.path_home, dotfile.name },
            );
        }
    }

    fn install_homebrew(config: *const Config) !void {
        try config.shell.spawn_raw(&.{
            "/bin/bash",
            "-c",
            \\"$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
            ,
        });
    }

    fn setup_paths(config: *const Config) !void {
        const dir_home = try config.cwd.openDir(config.io, config.path_home, .{});
        defer dir_home.close(config.io);

        try dir_home.createDirPath(config.io, "cloned");
        try dir_home.createDirPath(config.io, "personal");
        try dir_home.createDirPath(config.io, "misc");
        try dir_home.createDirPath(config.io, "school");
        try dir_home.createDirPath(config.io, "work");
    }

    fn clone_files(config: *const Config) !void {
        try shell_run_wrapper(
            config.shell,
            "git clone https://github.com/nathanielketema/.dotfiles.git {s}/{s}",
            .{ config.path_home, ".dotfiles/" },
        );
        try shell_run_wrapper(
            config.shell,
            "git clone https://github.com/nathanielketema/scripts.git {s}/{s}",
            .{ config.path_home, "personal/scripts/" },
        );
    }
};

fn shell_run_wrapper(shell: Shell, comptime fmt: []const u8, args: anytype) !void {
    const result = try shell.run(fmt, args);
    if (result.term.exited != 0) fatal("{s}\n", .{result.stderr});
}

fn oom(_: error{OutOfMemory}) noreturn {
    fatal("oom\n", .{});
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    assert(fmt[fmt.len - 1] == '\n');
    std.debug.print(fmt, args);
    std.process.exit(1);
}
