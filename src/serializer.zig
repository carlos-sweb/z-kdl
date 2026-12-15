//! Canonical KDL v2.0.0 serializer matching `kdl-org/kdl` expected_kdl format.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const uni = @import("unicode.zig");

pub const StringifyOptions = struct {
    indent_spaces: usize = 4,
    sort_properties: bool = true,
};

pub fn stringify(alloc: Allocator, doc: *const ast.Document, opts: StringifyOptions) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    if (doc.nodes.items.len == 0) {
        try out.append(alloc, '\n');
        return try out.toOwnedSlice(alloc);
    }

    for (doc.nodes.items) |node| {
        try writeNode(alloc, &out, node, 0, opts);
    }
    return try out.toOwnedSlice(alloc);
}

fn writeNode(
    alloc: Allocator,
    out: *std.ArrayListUnmanaged(u8),
    node: *const ast.Node,
    depth: usize,
    opts: StringifyOptions,
) !void {
    try writeIndent(alloc, out, depth * opts.indent_spaces);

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

    if (node.props.items.len > 0) {
        if (opts.sort_properties and node.props.items.len > 1) {
            const sorted = try alloc.dupe(ast.Property, node.props.items);
            defer alloc.free(sorted);
            std.mem.sort(ast.Property, sorted, {}, propLessThan);
            for (sorted) |p| {
                try out.append(alloc, ' ');
                try writeString(alloc, out, p.key);
                try out.append(alloc, '=');
                try writeValue(alloc, out, p.value);
            }
        } else {
            for (node.props.items) |p| {
                try out.append(alloc, ' ');
                try writeString(alloc, out, p.key);
                try out.append(alloc, '=');
                try writeValue(alloc, out, p.value);
            }
        }
    }

    if (node.children.items.len > 0) {
        try out.appendSlice(alloc, " {\n");
        for (node.children.items) |child| {
            try writeNode(alloc, out, child, depth + 1, opts);
        }
        try writeIndent(alloc, out, depth * opts.indent_spaces);
        try out.append(alloc, '}');
    }

    try out.append(alloc, '\n');
}

fn propLessThan(_: void, a: ast.Property, b: ast.Property) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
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

pub fn writeString(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    if (uni.isValidBareIdentifier(s)) {
        try out.appendSlice(alloc, s);
        return;
    }
    try out.append(alloc, '"');
    var i: usize = 0;
    while (i < s.len) {
        const d = uni.decodeUtf8(s, i) catch {
            try out.append(alloc, s[i]);
            i += 1;
            continue;
        };
        switch (d.cp) {
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '"' => try out.appendSlice(alloc, "\\\""),
            0x08 => try out.appendSlice(alloc, "\\b"),
            0x0C => try out.appendSlice(alloc, "\\f"),
            else => {
                if (uni.isDisallowedCodePoint(d.cp) or uni.isNewline(d.cp)) {
                    var buf: [16]u8 = undefined;
                    const esc = std.fmt.bufPrint(&buf, "\\u{{{x}}}", .{d.cp}) catch unreachable;
                    try out.appendSlice(alloc, esc);
                } else {
                    try out.appendSlice(alloc, s[i .. i + d.len]);
                }
            },
        }
        i += d.len;
    }
    try out.append(alloc, '"');
}
