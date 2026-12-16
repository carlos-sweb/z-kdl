//! Canonical KDL v2.0.0 serializer matching `kdl-org/kdl` expected_kdl format.
//! Optimized with stack-allocated property index sorting (<=32 props), chunked
//! ASCII fast-path string escaping, and initial output capacity pre-reservation.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const limits = @import("limits.zig");
const uni = @import("unicode.zig");

pub const StringifyOptions = struct {
    indent_spaces: usize = 4,
    sort_properties: bool = true,
};

pub const StringifyError = error{
    DepthLimitExceeded,
    OutOfMemory,
};

pub fn stringify(alloc: Allocator, doc: *const ast.Document, opts: StringifyOptions) StringifyError![]u8 {
    var clamped = opts;
    if (clamped.indent_spaces > limits.max_indent_spaces) {
        clamped.indent_spaces = limits.max_indent_spaces;
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    if (doc.nodes.items.len == 0) {
        try out.append(alloc, '\n');
        return try out.toOwnedSlice(alloc);
    }

    const initial_cap = std.math.mul(usize, doc.nodes.items.len, 32) catch 4096;
    try out.ensureTotalCapacity(alloc, @max(64, @min(initial_cap, 1024 * 1024)));

    for (doc.nodes.items) |node| {
        try writeNode(alloc, &out, node, 0, clamped);
    }
    return try out.toOwnedSlice(alloc);
}

fn writeNode(
    alloc: Allocator,
    out: *std.ArrayListUnmanaged(u8),
    node: *const ast.Node,
    depth: usize,
    opts: StringifyOptions,
) StringifyError!void {
    if (depth > limits.max_depth) return error.DepthLimitExceeded;
    const indent_cols = std.math.mul(usize, depth, opts.indent_spaces) catch return error.DepthLimitExceeded;
    try writeIndent(alloc, out, indent_cols);

    if (node.type_annotation) |t| {
        try out.append(alloc, '(');
        try writeString(alloc, out, t);
        try out.append(alloc, ')');
    }
    try writeString(alloc, out, node.name);

    for (node.args.items) |arg| {
        try out.append(alloc, ' ');
        try writeValue(alloc, out, arg);
    }

    const prop_count = node.props.count();
    if (prop_count > 0) {
        const keys = node.props.keys();
        const vals = node.props.values();
        if (opts.sort_properties and prop_count > 1) {
            var stack_indices: [32]usize = undefined;
            const heap_indices: ?[]usize = if (prop_count > stack_indices.len)
                try alloc.alloc(usize, prop_count)
            else
                null;
            defer if (heap_indices) |hi| alloc.free(hi);
            const indices: []usize = if (heap_indices) |hi| hi else stack_indices[0..prop_count];
            for (indices, 0..) |*slot, idx| slot.* = idx;

            const Ctx = struct {
                keys: []const []const u8,
                fn lt(ctx: @This(), a: usize, b: usize) bool {
                    return std.mem.order(u8, ctx.keys[a], ctx.keys[b]) == .lt;
                }
            };
            std.mem.sort(usize, indices, Ctx{ .keys = keys }, Ctx.lt);
            for (indices) |idx| {
                try out.append(alloc, ' ');
                try writeString(alloc, out, keys[idx]);
                try out.append(alloc, '=');
                try writeValue(alloc, out, vals[idx]);
            }
        } else {
            for (keys, vals) |k, v| {
                try out.append(alloc, ' ');
                try writeString(alloc, out, k);
                try out.append(alloc, '=');
                try writeValue(alloc, out, v);
            }
        }
    }

    if (node.children.items.len > 0) {
        try out.appendSlice(alloc, " {\n");
        for (node.children.items) |child| {
            try writeNode(alloc, out, child, depth + 1, opts);
        }
        try writeIndent(alloc, out, indent_cols);
        try out.append(alloc, '}');
    }

    try out.append(alloc, '\n');
}

fn writeIndent(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), count: usize) !void {
    if (count == 0) return;
    try out.appendNTimes(alloc, ' ', count);
}

fn writeValue(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), val: ast.Value) !void {
    if (val.type_annotation) |t| {
        try out.append(alloc, '(');
        try writeString(alloc, out, t);
        try out.append(alloc, ')');
    }
    switch (val.payload) {
        .string => |s| try writeString(alloc, out, s),
        .number => |n| try out.appendSlice(alloc, n.canonical),
        .boolean => |b| try out.appendSlice(alloc, if (b) "#true" else "#false"),
        .null_val => try out.appendSlice(alloc, "#null"),
        .inf => try out.appendSlice(alloc, "#inf"),
        .neg_inf => try out.appendSlice(alloc, "#-inf"),
        .nan => try out.appendSlice(alloc, "#nan"),
    }
}

/// Chunked string serializer with ASCII fast-path.
pub fn writeString(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    if (uni.isValidBareIdentifier(s)) {
        try out.appendSlice(alloc, s);
        return;
    }
    try out.append(alloc, '"');
    var i: usize = 0;
    var chunk_start: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x80) {
            if (b >= 0x20 and b != 0x7F and b != '"' and b != '\\') {
                i += 1;
                continue;
            }
            if (i > chunk_start) try out.appendSlice(alloc, s[chunk_start..i]);
            switch (b) {
                '\n' => try out.appendSlice(alloc, "\\n"),
                '\r' => try out.appendSlice(alloc, "\\r"),
                '\t' => try out.appendSlice(alloc, "\\t"),
                '\\' => try out.appendSlice(alloc, "\\\\"),
                '"' => try out.appendSlice(alloc, "\\\""),
                0x08 => try out.appendSlice(alloc, "\\b"),
                0x0C => try out.appendSlice(alloc, "\\f"),
                else => {
                    var buf: [16]u8 = undefined;
                    const esc = std.fmt.bufPrint(&buf, "\\u{{{x}}}", .{b}) catch unreachable;
                    try out.appendSlice(alloc, esc);
                },
            }
            i += 1;
            chunk_start = i;
            continue;
        }
        const d = uni.decodeUtf8(s, i) catch {
            i += 1;
            continue;
        };
        if (uni.isDisallowedCodePoint(d.cp) or uni.isNewline(d.cp)) {
            if (i > chunk_start) try out.appendSlice(alloc, s[chunk_start..i]);
            var buf: [16]u8 = undefined;
            const esc = std.fmt.bufPrint(&buf, "\\u{{{x}}}", .{d.cp}) catch unreachable;
            try out.appendSlice(alloc, esc);
            i += d.len;
            chunk_start = i;
        } else {
            i += d.len;
        }
    }
    if (s.len > chunk_start) try out.appendSlice(alloc, s[chunk_start..]);
    try out.append(alloc, '"');
}
