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

pub const ZKdlErrorInfo = extern struct {
    code: u32,
    name: [*:0]const u8,
    message: [*:0]const u8,
    offset: usize,
    line: u32,
    column: u32,
};

const LastErrorState = struct {
    diag: zkdl.Diagnostic = .{},
    msg_buf: [256]u8 = @splat(0),

    fn clear(self: *LastErrorState) void {
        self.diag = .{};
        self.msg_buf[0] = 0;
    }

    fn set(self: *LastErrorState, diag: zkdl.Diagnostic) void {
        self.diag = diag;
        _ = diag.formatMessage(&self.msg_buf);
    }

    fn setCode(self: *LastErrorState, code: zkdl.ErrorCode) void {
        self.set(.{ .code = code });
    }
};

threadlocal var last_err: LastErrorState = .{};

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

pub export fn zkdl_last_error_code() callconv(.c) u32 {
    return @backingInt(last_err.diag.code);
}

pub export fn zkdl_error_name(code: u32) callconv(.c) [*:0]const u8 {
    return zkdl.diagnostic.errorNameFromCode(code).ptr;
}

pub export fn zkdl_last_error_message() callconv(.c) [*:0]const u8 {
    return @ptrCast(&last_err.msg_buf[0]);
}

pub export fn zkdl_last_error_info(out: ?*ZKdlErrorInfo) callconv(.c) bool {
    const dst = out orelse return false;
    const d = last_err.diag;
    dst.* = .{
        .code = @backingInt(d.code),
        .name = d.code.name().ptr,
        .message = @ptrCast(&last_err.msg_buf[0]),
        .offset = d.offset,
        .line = d.line,
        .column = d.column,
    };
    return d.code != .ok;
}

pub export fn zkdl_validate(input: ?[*]const u8, input_len: usize) callconv(.c) bool {
    last_err.clear();
    if (input == null and input_len > 0) {
        last_err.setCode(.invalid_argument);
        return false;
    }
    const slice: []const u8 = if (input) |p| p[0..input_len] else "";
    var diag: zkdl.Diagnostic = .{};
    zkdl.validateWithDiagnostic(alloc, slice, &diag) catch |err| {
        if (diag.code == .ok) diag = .{ .code = zkdl.errorToCode(err) };
        last_err.set(diag);
        return false;
    };
    return true;
}

pub export fn zkdl_parse(input: ?[*]const u8, input_len: usize) callconv(.c) ?*zkdl.Document {
    last_err.clear();
    // Reject NULL pointer with non-zero length at FFI boundary
    if (input == null and input_len > 0) {
        last_err.setCode(.invalid_argument);
        return null;
    }
    const slice: []const u8 = if (input) |p| p[0..input_len] else "";
    var diag: zkdl.Diagnostic = .{};
    const doc_ptr = alloc.create(zkdl.Document) catch {
        last_err.setCode(.out_of_memory);
        return null;
    };
    doc_ptr.* = zkdl.parseWithDiagnostic(alloc, slice, &diag) catch |err| {
        alloc.destroy(doc_ptr);
        if (diag.code == .ok) diag = .{ .code = zkdl.errorToCode(err) };
        last_err.set(diag);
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
    last_err.clear();
    const d = doc orelse {
        last_err.setCode(.invalid_argument);
        return null_str;
    };
    const clamped = if (indent_spaces == 0) 4 else @min(indent_spaces, zkdl.limits.max_indent_spaces);
    const s = zkdl.stringify(alloc, d, .{
        .indent_spaces = clamped,
    }) catch |err| {
        const code: zkdl.ErrorCode = switch (err) {
            error.DepthLimitExceeded => .depth_limit_exceeded,
            error.OutOfMemory => .out_of_memory,
        };
        last_err.setCode(code);
        return null_str;
    };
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
