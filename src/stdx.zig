const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const process = std.process;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ArrayList = std.ArrayList;
const SourceLocation = std.builtin.SourceLocation;

const snap = Snapshot.snap;

fn maybe(ok: bool) void {
    assert(ok or !ok);
}

pub const Shell = struct {
    io: Io,

    /// For internal use by the `Shell` itself.
    gpa: Allocator,

    env: process.Environ.Map,

    /// Any returned data is owned by the `Shell` and is stored in this arena.
    /// Caller must call `deinit` in the end to not leak memory.
    arena: std.heap.ArenaAllocator,

    const pipeline_commands_max = 16;
    const fmt_bytes_max = std.posix.PATH_MAX;
    const argv_count_max = 100;

    pub fn create(io: Io, gpa: Allocator, environ_map: *process.Environ.Map) !*Shell {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();

        const result = try gpa.create(Shell);
        errdefer gpa.destroy(result);

        var env = try environ_map.clone(gpa);
        errdefer env.deinit();

        result.* = .{
            .io = io,
            .gpa = gpa,
            .env = env,
            .arena = arena,
        };
        return result;
    }

    pub fn create_testing(io: Io, gpa: Allocator, environ: process.Environ) !*Shell {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();

        const result = try gpa.create(Shell);
        errdefer gpa.destroy(result);

        var env = try environ.createMap(gpa);
        errdefer env.deinit();

        result.* = .{
            .io = io,
            .gpa = gpa,
            .env = env,
            .arena = arena,
        };
        return result;
    }

    pub fn destroy(shell: *Shell) void {
        const gpa = shell.gpa;
        shell.env.deinit();
        shell.arena.deinit();
        gpa.destroy(shell);
    }

    pub fn home_path(shell: *const Shell) ![]const u8 {
        return shell.env.get("HOME") orelse return error.HomeEnvNotSet;
    }

    pub fn env_variable_set(shell: *const Shell, variable: []const u8) bool {
        assert(variable.len > 0);
        return if (shell.env.get(variable)) |value| value.len != 0 else false;
    }

    /// It will append given path to home path
    /// - eg: "personal" -> "/Users/nathaniel/personal/"
    ///
    /// Returned memory is owned by shell.arena
    pub fn home_path_join(shell: *Shell, path: []const u8) ![]const u8 {
        assert(path.len > 0);
        const path_home = try shell.home_path();
        return try Io.Dir.path.join(shell.arena.allocator(), &.{ path_home, path, "/" });
    }

    /// Non zero exit status will return an error. Therefore, if this function does not return
    /// an error, it guarantees success.
    pub fn spawn(shell: *Shell, comptime fmt: []const u8, args: anytype) !void {
        var argv = try Argv.init(shell.gpa);
        defer argv.deinit();
        try shell.spawn_raw(try argv.parse(fmt, args));
    }

    /// Non zero exit status will return an error. Therefore, if this function does not return
    /// an error, it guarantees success.
    pub fn spawn_raw(shell: *Shell, argv: []const []const u8) !void {
        var child = try process.spawn(shell.io, .{ .argv = argv });
        errdefer child.kill(shell.io);

        const term = try child.wait(shell.io);
        switch (term) {
            .exited => |code| if (code != 0) return error.NonZeroExitStatus,
            else => return error.SpawnFailed,
        }
        assert(term.success());
    }

    pub fn run(shell: *Shell, comptime fmt: []const u8, args: anytype) !process.RunResult {
        var argv = try Argv.init(shell.gpa);
        defer argv.deinit();
        return try shell.run_raw(try argv.parse(fmt, args));
    }

    pub fn run_raw(shell: *Shell, argv: []const []const u8) !process.RunResult {
        const result = try process.run(shell.arena.allocator(), shell.io, .{ .argv = argv });
        switch (result.term) {
            .exited => return result,
            else => return error.RunFailed,
        }
    }

    pub fn executable_available(shell: *Shell, exe: []const u8) bool {
        assert(exe.len > 0);
        _ = shell.run("{s}", .{exe}) catch |err| {
            return switch (err) {
                error.FileNotFound => false,
                else => true,
            };
        };
        return true;
    }

    const Argv = struct {
        args: ArrayList([]const u8),

        /// Owns all parsed args strings.
        arena: std.heap.ArenaAllocator,

        fn init(gpa: Allocator) !Argv {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            errdefer arena.deinit();

            var args: ArrayList([]const u8) = .empty;
            try args.ensureTotalCapacity(arena.allocator(), argv_count_max);

            return .{
                .arena = arena,
                .args = args,
            };
        }

        fn deinit(argv: *Argv) void {
            argv.arena.deinit();
        }

        fn parse(argv: *Argv, comptime fmt: []const u8, args: anytype) ![]const []const u8 {
            if (fmt.len >= fmt_bytes_max) return error.CommandFormatTooLong;
            defer assert(argv.args.items.len < argv_count_max);

            const fmt_parsed = comptime parse_fmt(fmt);

            var args_writer: Io.Writer.Allocating = .init(argv.arena.allocator());
            try args_writer.writer.print(fmt_parsed, args);

            var args_it = std.mem.splitScalar(u8, args_writer.written(), 0);
            while (args_it.next()) |arg| argv.args.appendAssumeCapacity(arg);

            return argv.args.items;
        }

        fn parse_fmt(comptime fmt: []const u8) []const u8 {
            // Scale the compile-time branch budget with the number of input bytes.
            @setEvalBranchQuota(1000 + 16 * fmt.len);

            // Reserve the null terminator for argument boundaries in the compiled format.
            // - eg: "echo \"hello world\"" -> "echo\0hello world"
            if (std.mem.findScalar(u8, fmt, 0) != null) @compileError(
                "command format contains null terminator",
            );

            var template_bytes: [fmt.len]u8 = undefined;
            var template_byte_count: usize = 0;
            var argument_count: usize = 0;

            const State = enum {
                between_arguments,
                text_unquoted,
                text_single_quoted,
                text_double_quoted,
            };

            var i: usize = 0;
            state: switch (State.between_arguments) {
                .between_arguments => {
                    if (i == fmt.len) break :state;
                    if (std.ascii.isWhitespace(fmt[i])) {
                        i += 1;
                        continue :state .between_arguments;
                    }

                    // Count the argument before consuming its text so empty quotes count.
                    if (argument_count > 0) {
                        template_bytes[template_byte_count] = 0;
                        template_byte_count += 1;
                    }
                    argument_count += 1;
                    continue :state .text_unquoted;
                },
                inline .text_unquoted, .text_single_quoted, .text_double_quoted => |text_state| {
                    if (i == fmt.len) {
                        if (text_state == .text_unquoted) break :state;
                        @compileError("unclosed quote in command format");
                    }
                    if (text_state == .text_unquoted and std.ascii.isWhitespace(fmt[i])) {
                        continue :state .between_arguments;
                    }

                    switch (fmt[i]) {
                        '\'' => if (text_state != .text_double_quoted) {
                            i += 1;
                            if (text_state == .text_single_quoted) continue :state .text_unquoted;
                            continue :state .text_single_quoted;
                        },
                        '"' => if (text_state != .text_single_quoted) {
                            i += 1;
                            if (text_state == .text_double_quoted) continue :state .text_unquoted;
                            continue :state .text_double_quoted;
                        },
                        '\\' => if (text_state != .text_single_quoted) {
                            i += 1;
                            if (i == fmt.len) @compileError("trailing backslash in command format");
                        },
                        else => {},
                    }

                    // Copy each format field intact. The space in "{s: >4}" belongs to the field.
                    const start = i;
                    const byte = fmt[i];
                    i += 1;
                    if (byte == '{' or byte == '}') {
                        if (i < fmt.len and fmt[i] == byte) {
                            i += 1;
                        } else if (byte == '{') {
                            const end = std.mem.findScalarPos(u8, fmt, i, '}') orelse
                                @compileError("unclosed format field in command format");
                            i = end + 1;
                        } else {
                            @compileError("unescaped closing brace in command format");
                        }
                    }
                    const chunk = fmt[start..i];
                    @memcpy(template_bytes[template_byte_count..][0..chunk.len], chunk);
                    template_byte_count += chunk.len;
                    continue :state @as(State, text_state);
                },
            }

            if (argument_count == 0) @compileError("empty command format");
            const fmt_parsed = template_bytes[0..template_byte_count].*;
            return &fmt_parsed;
        }
    };

    const Pipeline = struct {
        commands: [pipeline_commands_max][]const []const u8 = undefined,
        count: usize = 0,
        shell: *Shell,
        err: ?anyerror = null,

        pub fn pipe(chain: Pipeline, comptime fmt: []const u8, args: anytype) Pipeline {
            if (chain.err != null) return chain;

            var argv = Argv.init(chain.shell.gpa) catch |err| return chain.failed(err);
            defer argv.deinit();

            const arguments = argv.parse(fmt, args) catch |err| return chain.failed(err);
            return chain.pipe_raw(arguments);
        }

        pub fn pipe_raw(chain: Pipeline, argv: []const []const u8) Pipeline {
            if (chain.err != null) return chain;
            if (chain.count == pipeline_commands_max) return chain.failed(error.TooManyCommands);
            if (argv.len == 0 or argv[0].len == 0) return chain.failed(error.EmptyCommand);

            const arena = chain.shell.arena.allocator();
            const arguments = arena.alloc([]const u8, argv.len) catch |err|
                return chain.failed(err);

            for (argv, arguments) |source, *target| {
                if (std.mem.findScalar(u8, source, 0) != null) {
                    return chain.failed(error.InvalidArgument);
                }
                target.* = arena.dupe(u8, source) catch |err| return chain.failed(err);
            }
            var next = chain;
            next.commands[next.count] = arguments;
            next.count += 1;
            return next;
        }

        fn failed(chain: Pipeline, err: anyerror) Pipeline {
            var next = chain;
            next.err = err;
            return next;
        }

        pub fn spawn(chain: *const Pipeline) !void {
            return chain.execute(false);
        }

        /// Capture the last command's stdout and all stderr streams in command order.
        pub fn run(chain: *const Pipeline) !process.RunResult {
            return chain.execute(true);
        }

        fn execute(
            chain: *const Pipeline,
            comptime capture: bool,
        ) !if (capture) process.RunResult else void {
            if (chain.err) |err| return err;
            if (chain.count == 0) return error.EmptyPipeline;

            const shell = chain.shell;
            const io = shell.io;

            var started: usize = 0;
            var children: [pipeline_commands_max]process.Child = undefined;
            defer for (children[0..started]) |*child| child.kill(io);

            const last = chain.count - 1;
            for (chain.commands[0..chain.count], 0..) |argv, index| {
                children[index] = try process.spawn(io, .{
                    .argv = argv,
                    .stdin = if (index > 0)
                        .{ .file = children[index - 1].stdout.? }
                    else if (capture)
                        .ignore
                    else
                        .inherit,
                    .stdout = if (index != last or capture) .pipe else .inherit,
                    .stderr = if (capture) .pipe else .inherit,
                });
                started += 1;

                if (index > 0) {
                    const producer = &children[index - 1];
                    producer.stdout.?.close(io);
                    producer.stdout = null;
                }
            }

            var files: [pipeline_commands_max + 1]Io.File = undefined;
            var buffer: Io.File.MultiReader.Buffer(pipeline_commands_max + 1) = undefined;
            var reader: Io.File.MultiReader = undefined;
            if (capture) {
                files[0] = children[last].stdout.?;
                for (children[0..started], 1..) |child, index| files[index] = child.stderr.?;

                const streams = buffer.toStreams();
                streams.len = @intCast(started + 1);
                reader.init(shell.gpa, io, streams, files[0..streams.len]);
            }
            defer if (capture) reader.deinit();

            if (capture) {
                try reader.fillRemaining(.none);
                try reader.checkAnyError();
            }

            const failure = if (capture) error.RunFailed else error.SpawnFailed;
            var index = started;
            while (index > 0) {
                index -= 1;
                const term = try children[index].wait(io);
                switch (term) {
                    .exited => |code| {
                        if (capture) {} else {
                            if (code != 0) return error.NonZeroExitStatus;
                        }
                    },
                    .signal => |signal| if (index == last or signal != .PIPE) return failure,
                    else => return failure,
                }
            }
            if (!capture) return;

            const arena = shell.arena.allocator();
            var stderr: [pipeline_commands_max][]const u8 = undefined;
            for (stderr[0..started], 1..) |*stream, stream_index| {
                stream.* = reader.reader(stream_index).buffered();
            }

            return .{
                .term = .{ .exited = 0 },
                .stdout = try arena.dupe(u8, reader.reader(0).buffered()),
                .stderr = try std.mem.concat(arena, u8, stderr[0..started]),
            };
        }
    };

    pub fn pipeline(shell: *Shell) Pipeline {
        return .{ .shell = shell };
    }
};

test "API test" {
    if (true) return error.SkipZigTest;
    var shell = try Shell.create_testing(testing.io, testing.allocator, testing.environ);
    defer shell.destroy();

    try shell.spawn("echo hello from spawn", .{});
    try shell.spawn_raw(&.{ "echo", "hello from", "spawn", "raw" });

    const result_1 = try shell.run("echo hello from run", .{});
    assert(result_1.term.success());
    try testing.expectEqualSlices(u8, "hello from run\n", result_1.stdout);

    const result_2 = try shell.run_raw(&.{ "echo", "hello from", "run raw" });
    assert(result_2.term.success());
    try testing.expectEqualSlices(u8, "hello from run raw\n", result_2.stdout);

    try shell.pipeline()
        .pipe("echo hello from pipeline", .{})
        .pipe("grep hello", .{})
        .spawn();
}

test "shell: Argv parse" {
    const T = struct {
        fn check(comptime fmt: []const u8, args: anytype, want: Snapshot) !void {
            var argv = try Shell.Argv.init(std.testing.allocator);
            defer argv.deinit();
            const actual = try argv.parse(fmt, args);

            // Convert `[]const []const u8` to `[]const u8`.
            //
            // - eg: &.{"echo", "hello", "world"} will be converted to
            //   \\"echo", "hello", "world"
            var got: Io.Writer.Allocating = .init(testing.allocator);
            defer got.deinit();

            var i: usize = 0;
            for (actual) |item| {
                if (i > 0) try got.writer.print(", ", .{});
                try got.writer.print("\"{s}\"", .{item});
                i += 1;
            }

            try want.diff(got.written());
        }
    };

    try T.check(
        "echo {s}",
        .{"hello   world"},
        snap(@src(),
            \\"echo", "hello   world"
        ),
    );

    try T.check(
        "   zig run {s} ",
        .{"src/main.zig"},
        snap(@src(),
            \\"zig", "run", "src/main.zig"
        ),
    );

    try T.check(
        "cat {s}",
        .{"reports 2026/Annual Summary.txt"},
        snap(@src(),
            \\"cat", "reports 2026/Annual Summary.txt"
        ),
    );

    try T.check(
        "git fetch origin refs/pull/{d}/head",
        .{67},
        snap(@src(),
            \\"git", "fetch", "origin", "refs/pull/67/head"
        ),
    );
}

pub const Snapshot = struct {
    location: SourceLocation,
    text: []const u8,
    update_this: bool = false,

    pub fn snap(location: SourceLocation, text: []const u8) Snapshot {
        return .{
            .location = location,
            .text = text,
        };
    }

    pub fn update(snapshot: *const Snapshot) Snapshot {
        return .{
            .location = snapshot.location,
            .text = snapshot.text,
            .update_this = true,
        };
    }

    fn should_update(snapshot: Snapshot) bool {
        return snapshot.update_this;
    }

    pub fn diff(snapshot: *const Snapshot, got: []const u8) !void {
        if (std.mem.eql(u8, snapshot.text, got)) return;

        std.debug.print(
            \\Snapshot differs.
            \\Want:
            \\----
            \\{s}
            \\----
            \\Got:
            \\----
            \\{s}
            \\----
            \\
        , .{ snapshot.text, got });

        if (!snapshot.should_update()) return error.SnapDiff;

        var io_threaded: Io.Threaded = .init(std.testing.allocator, .{});
        defer io_threaded.deinit();
        const io = io_threaded.io();

        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const path_source = try Io.Dir.path.join(allocator, &.{
            "src",
            snapshot.location.file,
        });

        const file_text = try std.Io.Dir.cwd().readFileAlloc(
            io,
            path_source,
            allocator,
            .limited(1024 * 1024),
        );
        var file_text_updated: ArrayList(u8) = try .initCapacity(allocator, file_text.len);

        const line_zero_based = snapshot.location.line - 1;
        const range = snap_range(file_text, line_zero_based);

        const snapshot_prefix = file_text[0..range.start];
        const snapshot_text = file_text[range.start..range.end];
        const snapshot_suffix = file_text[range.end..];

        const indent = get_indent(snapshot_text);

        try file_text_updated.appendSlice(allocator, snapshot_prefix);
        {
            var lines = std.mem.splitScalar(u8, got, '\n');
            while (lines.next()) |line| {
                try file_text_updated.print(allocator, "{s}\\\\{s}\n", .{ indent, line });
            }
        }
        try file_text_updated.appendSlice(allocator, snapshot_suffix);

        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = path_source,
            .data = file_text_updated.items,
        });

        std.debug.print("Updated {s}\n", .{snapshot.location.file});
        return error.SnapUpdated;
    }

    pub fn diff_fmt(want: *const Snapshot, comptime fmt: []const u8, fmt_args: anytype) !void {
        const got = try testing.allocator.print(fmt, fmt_args);
        defer testing.allocator.free(got);
        try want.diff(got);
    }

    const Range = struct {
        start: usize,
        end: usize,
    };

    fn snap_range(text: []const u8, src_line: u32) Range {
        var offset: usize = 0;
        var line_number: u32 = 0;

        var lines = std.mem.splitScalar(u8, text, '\n');
        const snap_start = while (lines.next()) |line| : (line_number += 1) {
            if (line_number == src_line) {
                assert(std.mem.indexOf(u8, line, "@src()") != null);
            }
            if (line_number == src_line + 1) {
                assert(is_multiline_string(line));
                break offset;
            }
            offset += line.len + 1; // 1 for \n
        } else unreachable;

        lines = std.mem.splitScalar(u8, text[snap_start..], '\n');
        const snap_end = while (lines.next()) |line| {
            if (!is_multiline_string(line)) {
                break offset;
            }
            offset += line.len + 1; // 1 for \n
        } else unreachable;

        return Range{ .start = snap_start, .end = snap_end };
    }

    fn is_multiline_string(line: []const u8) bool {
        for (line, 0..) |c, i| {
            switch (c) {
                ' ' => {},
                '\\' => return (i + 1 < line.len and line[i + 1] == '\\'),
                else => return false,
            }
        }
        return false;
    }

    fn get_indent(line: []const u8) []const u8 {
        for (line, 0..) |c, i| {
            if (c != ' ') return line[0..i];
        }
        return line;
    }
};
