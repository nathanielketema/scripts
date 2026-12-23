//usr/bin/env zig run "$0" -- "$@"; exit
const std = @import("std");
const assert = std.debug.assert;
const log = std.log;
const mem = std.mem;
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const Shell = @import("./stdx.zig").Shell;

const usage =
    \\ctp (Change To PDF)
    \\
    \\Usage: ctp.zig file_name ...
    \\
    \\Supported file extensions:
    \\
    \\- ".doc"
    \\- ".docx"
    \\- ".pptx"
    \\- ".pages"
    \\- ".md"
    \\
    \\Convert to pdf with ease :)
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();

    var shell = try Shell.create(init.io, init.gpa, init.environ_map);
    defer shell.destroy();

    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 2) {
        log.err("{}\n{s}", .{ error.InvalidArg, usage });
        return;
    }

    if (std.mem.eql(u8, argv[1], "--help")) {
        std.debug.print("{s}\n", .{usage});
        return;
    }

    for (argv[1..]) |arg| {
        const tmp = mem.cutLast(u8, arg, ".") orelse {
            log.err("{}\n{s}", .{ error.InvalidFile, usage });
            return;
        };
        const file_name = tmp.@"0";
        const file_extension = FileExtension.from_str(tmp.@"1") orelse {
            log.err("{}\n{s}", .{ error.InvalidFileExtension, usage });
            return;
        };

        const current_path = try std.process.currentPathAlloc(init.io, arena);
        const absolute_input_path = try mem.concat(arena, u8, &.{
            current_path,
            "/",
            arg,
        });
        const absolute_output_path = try mem.concat(arena, u8, &.{
            current_path,
            "/",
            file_name,
            ".pdf",
        });

        const output_file = try mem.concat(arena, u8, &.{ file_name, ".pdf" });
        log.info("Converting: {s} -> {s}", .{ arg, output_file });

        switch (file_extension) {
            .doc, .docx, .pages => {
                if (builtin.os.tag != .macos) fatal(arg,
                    \\Document conversion depends on `osascript`, 
                    \\which is only available on macos.
                    \\
                    \\You can still continue to convert `md` to `pdf` as it 
                    \\only depends on `pandoc` and is platform agnostic.
                , .{});

                const script = try arena.print(
                    \\tell application "Pages"
                    \\    activate
                    \\    set the_document to open POSIX file "{s}"
                    \\    delay 0.5
                    \\    export the_document to file (POSIX file "{s}") as PDF
                    \\    quit saving no
                    \\end tell
                , .{ absolute_input_path, absolute_output_path });

                const result = try shell.run_raw(&.{
                    "osascript",
                    "-e",
                    script,
                });
                if (!result.term.success()) fatal(arg, "{s}", .{result.stderr});
            },
            .pptx => {
                if (builtin.os.tag != .macos) fatal(arg,
                    \\Document conversion depends on `osascript`, 
                    \\which is only available on macos.
                    \\
                    \\You can still continue to convert `md` to `pdf` as it 
                    \\only depends on `pandoc` and is platform agnostic.
                , .{});

                const script = try arena.print(
                    \\tell application "Keynote"
                    \\    activate
                    \\    set the_document to open POSIX file "{s}"
                    \\    delay 0.5
                    \\    export the_document to file (POSIX file "{s}") as PDF
                    \\    quit saving no
                    \\end tell
                , .{ absolute_input_path, absolute_output_path });

                const result = try shell.run_raw(&.{
                    "osascript",
                    "-e",
                    script,
                });
                if (!result.term.success()) fatal(arg, "{s}", .{result.stderr});
            },
            .md => {
                const result = shell.run("pandoc {s} --output {s} --pdf-engine={s}", .{
                    absolute_input_path,
                    absolute_output_path,
                    @tagName(Engine.xelatex),
                }) catch |err| switch (err) {
                    error.FileNotFound => fatal(arg,
                        \\unable to find `pandoc` command.
                        \\
                        \\Please make sure you download `pandoc` and add it to your path. 
                    , .{}),
                    else => return err,
                };
                if (!result.term.success()) fatal(arg, "{s}", .{result.stderr});
            },
        }

        log.info("{s} converted successfully :)", .{arg});
    }
}

fn fatal(arg: []const u8, comptime fmt: []const u8, args: anytype) noreturn {
    log.err("unable to convert {s} :(", .{arg});
    std.debug.print(fmt, args);
    std.process.exit(1);
}

const FileExtension = enum {
    docx,
    doc,
    pages,
    pptx,
    md,

    fn from_str(str: []const u8) ?FileExtension {
        return std.meta.stringToEnum(FileExtension, str);
    }
};

pub const Engine = enum { pdflatex, xelatex };
