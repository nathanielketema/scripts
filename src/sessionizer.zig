const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const fatal = std.process.fatal;

const stdx = @import("stdx.zig");
const Shell = stdx.Shell;
const Snapshot = stdx.Snapshot;
const snap = Snapshot.snap;

// TODO: configure using a `sessionizer.zon` file insead of hardcoding.
//
// It could be nice to have project roots and destinations be
// configured by a separate config file. One huge benefit is that
// you don't have to recompile this script everytime you want to
// change project paths.

/// Project roots relative to the $HOME path.
/// - "." for the $HOME path
///
/// eg: "foo" will be parsed to "$HOME/foo/"
const project_roots: []const []const u8 = &.{
    ".",
    "personal",
    "source",
    "school",
    "work",
    "misc",
};

const project_destinations: []const []const u8 = &.{
    "personal",
    "source",
    "school",
    "work",
    "misc",
};

const usage =
    \\usage: sessionizer [absolute_path | --help]
    \\
    \\Sessionizer opens a project in a `tmux` or `rex` session.
    \\Switch to the session if it exists. Create it otherwise.
    \\
    \\With no arguments, use fzf to select a project.
    \\If no project matches the query, choose a destination to either:
    \\
    \\- Create a directory from a project name.
    \\- Clone a repository from a Git URL ending in `.git`.
    \\
    \\Example: `sessionizer ~/Desktop/`.
;

pub fn main(init: std.process.Init) !void {
    // Shell is used for all memory allocations in this script.
    //
    // - `shell.gpa` for temporary allocations, and
    // - `shell.arena` for everything else.
    var shell = try Shell.create(init.io, init.gpa, init.environ_map);
    defer shell.destroy();

    const multiplexer = Multiplexer.detect(shell) orelse fatal(
        "not inside a terminal multiplexer",
        .{},
    );

    var args = init.minimal.args.iterate();
    const exe = args.skip();
    assert(exe);

    const selection: ProjectSelection = if (args.next()) |arg| select: {
        if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}\n", .{usage});
            return;
        }
        break :select .{ .selected = arg };
    } else search: {
        const roots = resolve_project_roots(shell, project_roots);
        assert(roots.len > 0);
        break :search fzf_select_project(shell, .{ .roots = roots });
    };

    const action_plan: Action = switch (selection) {
        .selected => |path| open: {
            validate_path(path);
            break :open .{ .open = path };
        },
        .unmatched => |query| create: {
            validate_query_or_fatal(query);
            const destination = fzf_select_project_destination(shell, .{
                .destinations = project_destinations,
            }) orelse return;
            assert(destination.len > 0);
            const path = shell.home_path_join(destination) catch |err| switch (err) {
                error.HomeEnvNotSet => fatal("$HOME env variable not set", .{}),
                error.OutOfMemory => |e| oom(e),
            };
            assert(Io.Dir.path.isAbsolute(path));
            break :create try Action.from_unmatched(shell.arena.allocator(), query, path);
        },
        .cancelled => return,
    };

    const path = action_plan.execute(shell);
    assert(path.len > 0);
    try multiplexer.sessionize(shell, path);
}

const Action = union(enum) {
    open: []const u8,
    mkdir: []const u8,
    clone: struct {
        url: []const u8,
        dest: []const u8,
    },

    fn from_unmatched(arena: Allocator, query: []const u8, dest: []const u8) !Action {
        assert(dest.len > 0);
        assert(Io.Dir.path.isAbsolute(dest));
        try valid_query(query);
        return if (is_git_repository_url(query)) .{
            .clone = .{
                .url = query,
                .dest = try Io.Dir.path.join(arena, &.{ dest, Io.Dir.path.stem(query) }),
            },
        } else .{ .mkdir = try Io.Dir.path.join(arena, &.{ dest, query }) };
    }

    /// Returns final path that can be opened in a multiplexer session.
    fn execute(action: Action, shell: *Shell) []const u8 {
        switch (action) {
            .open => |path| return path,
            .mkdir => |path| {
                Io.Dir.createDirPath(.cwd(), shell.io, path) catch |err|
                    fatal("{t}: unable to create directory: {s}", .{ err, path });
                return path;
            },
            .clone => |repo| {
                assert(repo.url.len > 0);
                assert(repo.dest.len > 0);
                shell.spawn(
                    "git clone {s} {s}",
                    .{ repo.url, repo.dest },
                ) catch |err| fatal("unable to spawn `git clone`: {t}", .{err});

                return repo.dest;
            },
        }
    }

    pub fn format(action: Action, writer: *Io.Writer) !void {
        switch (action) {
            .open => |path| try writer.print(".open = {s}\n", .{path}),
            .mkdir => |path| try writer.print(".mkdir = {s}\n", .{path}),
            .clone => |repo| try writer.print(
                \\.clone = .{{
                \\    .url = {s},
                \\    .dest = {s},
                \\}}
                \\
            , .{ repo.url, repo.dest }),
        }
    }
};

const ProjectSelection = union(enum) {
    selected: []const u8,
    unmatched: []const u8,
    cancelled,
};

const Multiplexer = enum {
    rex,
    tmux,

    /// Tmux will take precedence over rex if inside rex.
    fn detect(shell: *Shell) ?Multiplexer {
        return if (shell.env_variable_set("TMUX"))
            .tmux
        else if (shell.env_variable_set("REX_BLOCK") or
            shell.env_variable_set("REX_SESSION"))
            .rex
        else
            null;
    }

    // TODO: hash session names to avoid session name collisions.
    //
    // In the current implementation, projects like `$HOME/bob/charlie`
    // and `$HOME/alice/charlie` are going to have the same session names.
    //
    // Maybe when dispatching, instead of passing `path` you could pass:
    //
    // ```zig
    // const Project = struct {
    //     path: []const u8,
    //     name: []const u8, // human readable hashed session name.
    // };
    // ```
    fn sessionize(multiplexer: Multiplexer, shell: *Shell, path: []const u8) !void {
        assert(path.len > 0);
        assert(Io.Dir.path.isAbsolute(path));
        switch (multiplexer) {
            .tmux => try sessionize_tmux(shell, path),
            .rex => try sessionize_rex(shell, path),
        }
    }
};

fn sessionize_tmux(shell: *Shell, path: []const u8) !void {
    assert(path.len > 0);
    assert(Io.Dir.path.isAbsolute(path));
    const arena = shell.arena.allocator();

    const name = try std.mem.replaceOwned(u8, arena, Io.Dir.path.basename(path), ".", "_");
    const target = try arena.print("={s}", .{name});

    const tmux_has_session = try shell.run("tmux has-session -t {s}", .{target});
    if (!tmux_has_session.term.success()) {
        const tmux_new_session = try shell.run(
            "tmux new-session -ds {s} -c {s}",
            .{ name, path },
        );
        if (!tmux_new_session.term.success()) fatal(
            "`tmux new-session` failed\n{s}\n",
            .{tmux_new_session.stderr},
        );
    }

    const tmux_switch_client = try shell.run("tmux switch-client -t {s}", .{target});
    if (!tmux_switch_client.term.success()) fatal("{s}", .{tmux_switch_client.stderr});
}

fn sessionize_rex(shell: *Shell, path: []const u8) !void {
    assert(path.len > 0);
    assert(Io.Dir.path.isAbsolute(path));
    const arena = shell.arena.allocator();

    const name = Io.Dir.path.basename(path);
    const listed = try shell.run("rex api call session.list", .{});
    if (!listed.term.success()) fatal("{s}", .{listed.stderr});

    const response = try std.json.parseFromSlice(
        struct {
            sessions: []struct {
                session_id: []const u8,
                label: ?[]const u8 = null,
            },
        },
        shell.gpa,
        listed.stdout,
        .{ .ignore_unknown_fields = true },
    );
    defer response.deinit();

    const session_id = for (response.value.sessions) |session| {
        const label = session.label orelse continue;
        if (std.mem.eql(u8, label, name)) break session.session_id;
    } else blk: {
        const created = try shell.run("rex session new --cwd {s} {s}", .{ path, name });
        if (!created.term.success()) fatal("{s}", .{created.stderr});
        break :blk std.mem.trim(u8, created.stdout, &std.ascii.whitespace);
    };
    if (session_id.len == 0) fatal("rex returned an empty session ID\n", .{});

    const arg = try arena.print("session_id={s}", .{session_id});
    const selected = try shell.run("rex do session.select {s}", .{arg});
    if (!selected.term.success()) fatal("{s}", .{selected.stderr});
}

fn validate_path(path: []const u8) void {
    assert(path.len > 0);
    if (!Io.Dir.path.isAbsolute(path)) fatal("path must be absolute", .{});
}

fn validate_query_or_fatal(query: []const u8) void {
    valid_query(query) catch |err| switch (err) {
        error.EmptyQuery => fatal(
            "project query cannot be empty",
            .{},
        ),
        error.NotDotGit => fatal(
            "invalid git url '{s}': it has to end with `.git`.",
            .{query},
        ),
        error.ReservedQuery => fatal(
            "invalid project query '{s}': reserved directory query",
            .{query},
        ),
        error.IsAbsolute => fatal(
            "expected a project query, got an absolute path: '{s}'",
            .{query},
        ),
        error.NestedDirectories => fatal(
            "invalid project query '{s}': nested directories are not supported",
            .{query},
        ),
        error.Whitespace => fatal(
            "project query cannot begin or end with whitespace: '{s}'",
            .{query},
        ),
    };
}

fn valid_query(query: []const u8) !void {
    if (query.len == 0) return error.EmptyQuery;

    const mem = std.mem;
    if (is_git_repository_url(query)) {
        if (!mem.endsWith(u8, query, ".git")) return error.NotDotGit;
        // No need to validate anything else since it will be passed to `git clone`.
    } else {
        if (mem.eql(u8, query, ".") or mem.eql(u8, query, "..")) return error.ReservedQuery;
        if (Io.Dir.path.isAbsolute(query)) return error.IsAbsolute;
        if (mem.indexOfAny(u8, query, "/\\") != null) return error.NestedDirectories;
        if (mem.trim(u8, query, &std.ascii.whitespace).len != query.len) return error.Whitespace;
    }
}

fn is_git_repository_url(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "https://github.com/") or
        std.mem.startsWith(u8, text, "git@github.com:") or
        std.mem.startsWith(u8, text, "https://codeberg.org/") or
        std.mem.startsWith(u8, text, "ssh://git@codeberg.org/");
}

fn fzf_select_project(shell: *Shell, options: struct {
    roots: []const []const u8,
    query: ?[]const u8 = null,
}) ProjectSelection {
    assert(options.roots.len > 0);
    if (options.query) |query| {
        if (query.len == 0) return .cancelled;
    }

    const find_args = std.mem.concat(shell.gpa, []const u8, &.{
        &.{"find"},
        options.roots,
        &.{
            "-mindepth", "1",
            "-maxdepth", "1",
            "-type",     "d",
        },
    }) catch |err| oom(err);
    defer shell.gpa.free(find_args);

    const pipeline = shell.pipeline()
        .pipe_raw(find_args)
        .pipe_raw(if (options.query) |query|
            &.{ "fzf", "--no-multi", "--print-query", "--filter", query }
        else
            &.{ "fzf", "--no-multi", "--print-query" })
        .run() catch |err| fatal("{t}: find | fzf pipeline failed", .{err});

    var lines = std.mem.splitScalar(u8, pipeline.stdout, '\n');
    const query = lines.next() orelse "";
    const selected = lines.next() orelse "";

    switch (pipeline.term) {
        .exited => |code| switch (code) {
            0, 1 => {},
            130 => return .cancelled,
            else => fatal("pipeline failed\n{s}\n", .{pipeline.stderr}),
        },
        else => fatal("fzf terminated unexpectedly", .{}),
    }

    return if (selected.len > 0)
        .{ .selected = selected }
    else if (query.len > 0)
        .{ .unmatched = query }
    else
        .cancelled;
}

/// This resolves paths relative to $HOME path
/// - eg: "foo" -> "$HOME/foo"
///
/// Returned memory is owned by shell's arena.
fn resolve_project_roots(shell: *Shell, roots: []const []const u8) []const []const u8 {
    return resolve_project_roots_inner(shell, roots) catch |err| switch (err) {
        error.HomeEnvNotSet => fatal("$HOME env variable not set", .{}),
        error.OutOfMemory => |e| oom(e),
    };
}

fn resolve_project_roots_inner(shell: *Shell, roots: []const []const u8) ![]const []const u8 {
    assert(roots.len > 0);
    const arena = shell.arena.allocator();
    const paths = try arena.alloc([]const u8, roots.len);
    for (roots, paths) |root, *path| {
        assert(root.len > 0);
        path.* = if (std.mem.eql(u8, root, "."))
            // Redundant but make memory ownership consistent.
            try arena.dupe(u8, try shell.home_path())
        else
            try shell.home_path_join(root);
        assert(Io.Dir.path.isAbsolute(path.*));
    }
    return paths;
}

fn fzf_select_project_destination(
    shell: *Shell,
    options: struct {
        destinations: []const []const u8,
        query: ?[]const u8 = null,
    },
) ?[]const u8 {
    if (options.query) |query| {
        if (query.len == 0) return null;
    }

    assert(options.destinations.len > 0);
    const destination_list = std.mem.join(
        shell.gpa,
        "\n",
        options.destinations,
    ) catch |err| oom(err);
    defer shell.gpa.free(destination_list);

    const pipeline = shell.pipeline()
        .pipe("echo {s}", .{destination_list})
        .pipe_raw(if (options.query) |query|
            &.{ "fzf", "--no-multi", "--prompt", "Select destination: ", "--filter", query }
        else
            &.{ "fzf", "--no-multi", "--prompt", "Select destination: " })
        .run() catch |err| fatal("{t}: echo | fzf pipeline failed", .{err});

    switch (pipeline.term) {
        .exited => |code| switch (code) {
            0 => {},
            1, 130 => return null,
            else => fatal("pipeline failed\n{s}\n", .{pipeline.stderr}),
        },
        else => fatal("fzf terminated unexpectedly", .{}),
    }

    var lines = std.mem.splitScalar(u8, pipeline.stdout, '\n');
    const selected = lines.next() orelse return null;
    return if (selected.len == 0) null else selected;
}

fn oom(_: error{OutOfMemory}) noreturn {
    fatal("oom", .{});
}

test "select_project" {
    const T = struct {
        fn check(roots: []const []const u8, query: []const u8, want: Snapshot) !void {
            var shell = try Shell.create_testing(testing.io, testing.allocator, testing.environ);
            defer shell.destroy();

            const got = fzf_select_project(shell, .{ .roots = roots, .query = query });
            switch (got) {
                .selected => |path| try want.diff_fmt("selected: {s}", .{path}),
                .unmatched => |text| try want.diff_fmt("unmatched: {s}", .{text}),
                .cancelled => try want.diff("cancelled"),
            }
        }
    };

    const roots: []const []const u8 = &.{"."};

    try T.check(roots, "src", snap(@src(),
        \\selected: ./src
    ));
    try T.check(roots, ".git", snap(@src(),
        \\selected: ./.git
    ));
    try T.check(roots, "build.zig", snap(@src(),
        \\unmatched: build.zig
    ));
    try T.check(roots, "somethingthatdoesntexist", snap(@src(),
        \\unmatched: somethingthatdoesntexist
    ));
    try T.check(roots, "", snap(@src(),
        \\cancelled
    ));
    try T.check(roots, "https://codeberg.org/ziglang/zig.git", snap(@src(),
        \\unmatched: https://codeberg.org/ziglang/zig.git
    ));

    // fzf fuzzy searches and finds a match
    try T.check(roots, "s", snap(@src(),
        \\selected: ./src
    ));
}

test "select_project_destination" {
    const T = struct {
        fn check(destinations: []const []const u8, query: []const u8, want: ?[]const u8) !void {
            var shell = try Shell.create_testing(testing.io, testing.allocator, testing.environ);
            defer shell.destroy();

            const actual = fzf_select_project_destination(shell, .{
                .destinations = destinations,
                .query = query,
            });

            if (actual) |got| {
                try testing.expect(want != null);
                try testing.expectEqualSlices(u8, want.?, got);
            } else try testing.expectEqual(want, actual);
        }
    };

    const destinations: []const []const u8 = &.{
        "personal",
        "bob",
        "foo",
        "quick brown fox",
    };

    try T.check(destinations, "personal", "personal");
    try T.check(destinations, "per", "personal"); // fuzzy search
    try T.check(destinations, "b", "bob"); // fuzzy search
    try T.check(destinations, "quick brown fox", "quick brown fox");
    try T.check(destinations, "", null);
    try T.check(destinations, "thisdoesntexist", null);
}

test "creating a project directory" {
    const T = struct {
        fn check(query: []const u8) !void {
            var shell = try Shell.create_testing(testing.io, testing.allocator, testing.environ);
            defer shell.destroy();

            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();

            const arena = shell.arena.allocator();
            const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
            const path = try Io.Dir.path.join(arena, &.{ root, query });

            const action: Action = try .from_unmatched(arena, query, root);
            const actual = action.execute(shell);

            try testing.expectEqualStrings(path, actual);

            // Making sure the dir exists and can be opened.
            var dir = try tmp.dir.openDir(testing.io, query, .{});
            defer dir.close(testing.io);
        }
    };

    try T.check("scripts");
    try T.check("my project");
    try T.check(".dotfiles");
    try T.check("foo.nvim");
    try T.check("secret-recipe");
}

test "Action" {
    const T = struct {
        fn check(text: []const u8, path: []const u8, want: Snapshot) !void {
            var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_instance.deinit();
            const arena = arena_instance.allocator();

            const got = Action.from_unmatched(arena, text, path) catch |err| {
                return try want.diff_fmt("error.{t}", .{err});
            };
            try want.diff_fmt("{f}", .{got});
        }
    };

    try T.check("secret-recipe", "/Users/bob/personal", snap(@src(),
        \\.mkdir = /Users/bob/personal/secret-recipe
        \\
    ));

    try T.check("my project", "/Users/bob/personal", snap(@src(),
        \\.mkdir = /Users/bob/personal/my project
        \\
    ));

    try T.check("", "/Users/bob/work", snap(@src(),
        \\error.EmptyQuery
    ));

    try T.check(".", "/Users/bob/work", snap(@src(),
        \\error.ReservedQuery
    ));

    try T.check("..", "/Users/bob/work", snap(@src(),
        \\error.ReservedQuery
    ));

    try T.check("/tmp/project", "/Users/bob/work", snap(@src(),
        \\error.IsAbsolute
    ));

    try T.check("../project", "/Users/bob/work", snap(@src(),
        \\error.NestedDirectories
    ));

    try T.check("foo/bar", "/Users/bob/work", snap(@src(),
        \\error.NestedDirectories
    ));

    try T.check(" project", "/Users/bob/work", snap(@src(),
        \\error.Whitespace
    ));

    try T.check("project ", "/Users/bob/work", snap(@src(),
        \\error.Whitespace
    ));

    try T.check("   ", "/Users/bob/work", snap(@src(),
        \\error.Whitespace
    ));

    try T.check("git@github.com:foo/bar.git", "/usr/lib/somewhere/", snap(@src(),
        \\.clone = .{
        \\    .url = git@github.com:foo/bar.git,
        \\    .dest = /usr/lib/somewhere/bar,
        \\}
        \\
    ));

    try T.check("https://github.com/foo/from_unmatched.git", "/Users/bob/work", snap(
        @src(),
        \\.clone = .{
        \\    .url = https://github.com/foo/from_unmatched.git,
        \\    .dest = /Users/bob/work/from_unmatched,
        \\}
        \\
        ,
    ));

    try T.check("https://github.com/foo/bar.nvim", "/Users/bob/work", snap(@src(),
        \\error.NotDotGit
    ));
}
