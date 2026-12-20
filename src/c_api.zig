//! Zero-libc C-ABI v1 for libzkdl.
const std = @import("std");
const zkdl = @import("root.zig");

const alloc = std.heap.smp_allocator;
const INVALID_INDEX: usize = std.math.maxInt(usize);
const INVALID_KIND: u32 = std.math.maxInt(u32);

pub const ZKdlStr = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};

const empty_str: ZKdlStr = .{ .ptr = "", .len = 0 };
const null_str: ZKdlStr = .{ .ptr = null, .len = 0 };

fn toStr(s: []const u8) ZKdlStr {
    return if (s.len == 0) empty_str else .{ .ptr = s.ptr, .len = s.len };
}

fn toOptStr(opt: ?[]const u8) ZKdlStr {
    return if (opt) |s| toStr(s) else null_str;
}

pub export fn zkdl_abi_version() callconv(.c) u32 {
    return zkdl.abi_version;
}

pub export fn zkdl_version() callconv(.c) [*:0]const u8 {
    return zkdl.version;
}

pub export fn zkdl_parse(input: ?[*]const u8, input_len: usize) callconv(.c) ?*zkdl.Document {
    // Reject NULL pointer with non-zero length at FFI boundary
    if (input == null and input_len > 0) return null;
    const slice: []const u8 = if (input) |p| p[0..input_len] else "";
    const doc_ptr = alloc.create(zkdl.Document) catch return null;
    doc_ptr.* = zkdl.parse(alloc, slice) catch {
        alloc.destroy(doc_ptr);
        return null;
    };
    return doc_ptr;
}

pub export fn zkdl_free(doc: ?*zkdl.Document) callconv(.c) void {
    const d = doc orelse return;
    d.deinit();
    alloc.destroy(d);
}

pub export fn zkdl_stringify(doc: ?*const zkdl.Document, indent_spaces: usize) callconv(.c) ZKdlStr {
    const d = doc orelse return null_str;
    const clamped = if (indent_spaces == 0) 4 else @min(indent_spaces, zkdl.limits.max_indent_spaces);
    const s = zkdl.stringify(alloc, d, .{
        .indent_spaces = clamped,
    }) catch return null_str;
    return if (s.len == 0) empty_str else .{ .ptr = s.ptr, .len = s.len };
}

pub export fn zkdl_string_free(s: ZKdlStr) callconv(.c) void {
    const p = s.ptr orelse return;
    if (s.len == 0) return;
    alloc.free(p[0..s.len]);
}

pub export fn zkdl_doc_node_count(doc: ?*const zkdl.Document) callconv(.c) usize {
    const d = doc orelse return 0;
    return d.nodes.items.len;
}

pub export fn zkdl_doc_node_at(doc: ?*const zkdl.Document, index: usize) callconv(.c) ?*const zkdl.Node {
    const d = doc orelse return null;
    if (index >= d.nodes.items.len) return null;
    return d.nodes.items[index];
}

pub export fn zkdl_node_name(node: ?*const zkdl.Node) callconv(.c) ZKdlStr {
    const n = node orelse return empty_str;
    return toStr(n.name);
}

pub export fn zkdl_node_type(node: ?*const zkdl.Node) callconv(.c) ZKdlStr {
    const n = node orelse return null_str;
    return toOptStr(n.type_annotation);
}

pub export fn zkdl_node_arg_count(node: ?*const zkdl.Node) callconv(.c) usize {
    const n = node orelse return 0;
    return n.args.items.len;
}

pub export fn zkdl_node_prop_count(node: ?*const zkdl.Node) callconv(.c) usize {
    const n = node orelse return 0;
    return n.props.count();
}

pub export fn zkdl_node_child_count(node: ?*const zkdl.Node) callconv(.c) usize {
    const n = node orelse return 0;
    return n.children.items.len;
}

pub export fn zkdl_node_child_at(node: ?*const zkdl.Node, index: usize) callconv(.c) ?*const zkdl.Node {
    const n = node orelse return null;
    if (index >= n.children.items.len) return null;
    return n.children.items[index];
}

fn valStr(v: zkdl.Value) ZKdlStr {
    return switch (v.payload) {
        .string => |s| toStr(s),
        .number => |n| toStr(n.canonical),
        .boolean => |b| toStr(if (b) "true" else "false"),
        .null_val => toStr("null"),
        .inf => toStr("inf"),
        .neg_inf => toStr("-inf"),
        .nan => toStr("nan"),
    };
}

fn valBool(v: zkdl.Value) bool {
    return switch (v.payload) {
        .boolean => |b| b,
        else => false,
    };
}

fn valI64(v: zkdl.Value) i64 {
    return switch (v.payload) {
        .number => |n| n.as_i64 orelse 0,
        else => 0,
    };
}

fn valF64(v: zkdl.Value) f64 {
    return switch (v.payload) {
        .number => |n| n.as_f64,
        .inf => std.math.inf(f64),
        .neg_inf => -std.math.inf(f64),
        .nan => std.math.nan(f64),
        else => 0.0,
    };
}

pub export fn zkdl_node_arg_kind(node: ?*const zkdl.Node, index: usize) callconv(.c) u32 {
    const n = node orelse return INVALID_KIND;
    if (index >= n.args.items.len) return INVALID_KIND;
    return @backingInt(n.args.items[index].kind());
}

pub export fn zkdl_node_arg_type(node: ?*const zkdl.Node, index: usize) callconv(.c) ZKdlStr {
    const n = node orelse return null_str;
    if (index >= n.args.items.len) return null_str;
    return toOptStr(n.args.items[index].type_annotation);
}

pub export fn zkdl_node_arg_str(node: ?*const zkdl.Node, index: usize) callconv(.c) ZKdlStr {
    const n = node orelse return empty_str;
    if (index >= n.args.items.len) return empty_str;
    return valStr(n.args.items[index]);
}

pub export fn zkdl_node_arg_bool(node: ?*const zkdl.Node, index: usize) callconv(.c) bool {
    const n = node orelse return false;
    if (index >= n.args.items.len) return false;
    return valBool(n.args.items[index]);
}

pub export fn zkdl_node_arg_i64(node: ?*const zkdl.Node, index: usize) callconv(.c) i64 {
    const n = node orelse return 0;
    if (index >= n.args.items.len) return 0;
    return valI64(n.args.items[index]);
}

pub export fn zkdl_node_arg_f64(node: ?*const zkdl.Node, index: usize) callconv(.c) f64 {
    const n = node orelse return 0.0;
    if (index >= n.args.items.len) return 0.0;
    return valF64(n.args.items[index]);
}

pub export fn zkdl_node_prop_index(
    node: ?*const zkdl.Node,
    key: ?[*]const u8,
    key_len: usize,
) callconv(.c) usize {
    const n = node orelse return INVALID_INDEX;
    if (key == null and key_len > 0) return INVALID_INDEX;
    const key_slice: []const u8 = if (key) |p| p[0..key_len] else "";
    return n.props.getIndex(key_slice) orelse INVALID_INDEX;
}

pub export fn zkdl_node_prop_key(node: ?*const zkdl.Node, index: usize) callconv(.c) ZKdlStr {
    const n = node orelse return empty_str;
    if (index >= n.props.count()) return empty_str;
    return toStr(n.props.keys()[index]);
}

pub export fn zkdl_node_prop_kind(node: ?*const zkdl.Node, index: usize) callconv(.c) u32 {
    const n = node orelse return INVALID_KIND;
    if (index >= n.props.count()) return INVALID_KIND;
    return @backingInt(n.props.values()[index].kind());
}

pub export fn zkdl_node_prop_type(node: ?*const zkdl.Node, index: usize) callconv(.c) ZKdlStr {
    const n = node orelse return null_str;
    if (index >= n.props.count()) return null_str;
    return toOptStr(n.props.values()[index].type_annotation);
}

pub export fn zkdl_node_prop_str(node: ?*const zkdl.Node, index: usize) callconv(.c) ZKdlStr {
    const n = node orelse return empty_str;
    if (index >= n.props.count()) return empty_str;
    return valStr(n.props.values()[index]);
}

pub export fn zkdl_node_prop_bool(node: ?*const zkdl.Node, index: usize) callconv(.c) bool {
    const n = node orelse return false;
    if (index >= n.props.count()) return false;
    return valBool(n.props.values()[index]);
}

pub export fn zkdl_node_prop_i64(node: ?*const zkdl.Node, index: usize) callconv(.c) i64 {
    const n = node orelse return 0;
    if (index >= n.props.count()) return 0;
    return valI64(n.props.values()[index]);
}

pub export fn zkdl_node_prop_f64(node: ?*const zkdl.Node, index: usize) callconv(.c) f64 {
    const n = node orelse return 0.0;
    if (index >= n.props.count()) return 0.0;
    return valF64(n.props.values()[index]);
}
