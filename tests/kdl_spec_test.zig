//! Official kdl-org/kdl v2.0.0 Conformance Test Suite Runner (338 cases).
const std = @import("std");
const zkdl = @import("zkdl");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    const input_dir_path = "tests/kdl-spec/input";
    const expected_dir_path = "tests/kdl-spec/expected_kdl";

    var dir = try std.Io.Dir.cwd().openDir(io, input_dir_path, .{ .iterate = true });
    defer dir.close(io);

    var filenames: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (filenames.items) |f| gpa.free(f);
        filenames.deinit(gpa);
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".kdl")) continue;
        try filenames.append(gpa, try gpa.dupe(u8, entry.name));
    }

    std.mem.sort([]u8, filenames.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    var total: usize = 0;
    var passed: usize = 0;
    var failed: usize = 0;
    var printed_fails: usize = 0;

    for (filenames.items) |fname| {
        total += 1;
        const in_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ input_dir_path, fname });
        defer gpa.free(in_path);
        const exp_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ expected_dir_path, fname });
        defer gpa.free(exp_path);

        const input_bytes = try std.Io.Dir.cwd().readFileAlloc(io, in_path, gpa, .limited(16 * 1024 * 1024));
        defer gpa.free(input_bytes);

        const expected_bytes: ?[]u8 = std.Io.Dir.cwd().readFileAlloc(io, exp_path, gpa, .limited(16 * 1024 * 1024)) catch null;
        defer if (expected_bytes) |eb| gpa.free(eb);

        if (expected_bytes) |exp| {
            // Positive test: must parse and serialize to exact expected_kdl
            var doc = zkdl.parse(gpa, input_bytes) catch |err| {
                failed += 1;
                if (printed_fails < 30) {
                    printed_fails += 1;
                    try stdout.print("  FAIL [parse] {s}: unexpected error {t}\n", .{ fname, err });
                }
                continue;
            };
            defer doc.deinit();

            const actual = try zkdl.stringify(gpa, &doc, .{});
            defer gpa.free(actual);

            if (std.mem.eql(u8, actual, exp)) {
                passed += 1;
            } else {
                failed += 1;
                if (printed_fails < 30) {
                    printed_fails += 1;
                    try stdout.print("  FAIL [diff]  {s}\n    EXP: {f}\n    ACT: {f}\n", .{
                        fname,
                        std.zig.fmtString(exp[0..@min(exp.len, 120)]),
                        std.zig.fmtString(actual[0..@min(actual.len, 120)]),
                    });
                }
            }
        } else {
            // Negative test (*_fail.kdl): must fail to parse
            if (zkdl.parse(gpa, input_bytes)) |doc_ok| {
                var d = doc_ok;
                d.deinit();
                failed += 1;
                if (printed_fails < 30) {
                    printed_fails += 1;
                    try stdout.print("  FAIL [neg]   {s}: expected parse error, but succeeded\n", .{fname});
                }
            } else |_| {
                passed += 1;
            }
        }
    }

    const pct: f64 = if (total > 0) @as(f64, @floatFromInt(passed)) * 100.0 / @as(f64, @floatFromInt(total)) else 0.0;
    try stdout.print("\n=== kdl-org/kdl v2.0.0 Conformance ===\n", .{});
    try stdout.print("  TOTAL  {d} / {d}  ({d:.1}%)\n", .{ passed, total, pct });
    try stdout.flush();

    return if (failed == 0) 0 else 1;
}
