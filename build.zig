const std = @import("std");
const Io = std.Io;

pub fn build(b: *std.Build) !void {
    const io = b.graph.io;

    const src = try Io.Dir.openDir(.cwd(), io, "src", .{ .iterate = true });
    defer src.close(io);

    var it = src.iterate();
    while (try it.next(b.graph.io)) |entry| {
        const file_basename = entry.name;
        const file_extension = Io.Dir.path.extension(file_basename);

        if (entry.kind != .file) continue;
        if (!std.mem.eql(u8, file_extension, ".zig")) continue;
        if (std.mem.eql(u8, file_basename, "stdx.zig")) continue;

        const exe = b.addExecutable(.{
            .name = Io.Dir.path.stem(file_basename),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.pathJoin(&.{ "src", file_basename })),
                .target = b.graph.host,
                .optimize = .ReleaseSmall,
            }),
        });
        b.installArtifact(exe);
    }
}
