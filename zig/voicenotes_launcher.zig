const std = @import("std");

fn mustGetEnv(allocator: std.mem.Allocator, key: []const u8) ![]u8 {
    const v = std.posix.getenv(key) orelse return error.MissingEnv;
    return try allocator.dupe(u8, v);
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const home = try mustGetEnv(allocator, "HOME");
    defer allocator.free(home);

    const ruby_path = try std.fs.path.join(allocator, &.{ home, ".rubies/ruby-current/bin/ruby" });
    defer allocator.free(ruby_path);

    // The Ruby entrypoint lives in the repo checkout, reached via the install-time symlink:
    // ~/Library/Application Support/VoiceNotesPipeline/pipeline -> <git checkout>
    const pipeline_rb = try std.fs.path.join(allocator, &.{
        home,
        "Library/Application Support/VoiceNotesPipeline/pipeline/pipeline.rb",
    });
    defer allocator.free(pipeline_rb);

    var child = std.process.Child.init(&.{ ruby_path, pipeline_rb }, allocator);
    child.stdin_behavior = .Inherit;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;
    child.cwd = std.fs.path.dirname(pipeline_rb);

    const term = try child.spawnAndWait();
    const code: u8 = switch (term) {
        .Exited => |c| @intCast(c),
        else => 1,
    };

    std.process.exit(code);
}

