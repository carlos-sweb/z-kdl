//! Arena-backed KDL v2.0.0 Document AST.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ValueKind = enum(u8) {
    string = 0,
    integer = 1,
    float = 2,
    boolean = 3,
    null_val = 4,
    inf = 5,
    neg_inf = 6,
    nan = 7,
};

pub const NumberValue = struct {
    /// Canonical decimal string representation (preserves arbitrary precision
    /// and huge exponents such as `1.23E+1000` without f64 overflow).
    canonical: []const u8,
    /// Best-effort parsed 64-bit signed integer (if representable as i64).
    as_i64: ?i64 = null,
    /// Best-effort parsed f64 (for JS / C numeric convenience).
    as_f64: f64 = 0.0,
    is_float: bool = false,
};

pub const ValuePayload = union(enum) {
    string: []const u8,
    number: NumberValue,
    boolean: bool,
    null_val: void,
    inf: void,
    neg_inf: void,
    nan: void,
};

pub const Value = struct {
    type_annotation: ?[]const u8 = null,
    payload: ValuePayload,

    pub fn kind(self: Value) ValueKind {
        return switch (self.payload) {
            .string => .string,
            .number => |n| if (n.is_float) .float else .integer,
            .boolean => .boolean,
            .null_val => .null_val,
            .inf => .inf,
            .neg_inf => .neg_inf,
            .nan => .nan,
        };
    }
};

pub const Property = struct {
    key: []const u8,
    value: Value,
};

pub const Node = struct {
    name: []const u8,
    type_annotation: ?[]const u8 = null,
    args: std.ArrayListUnmanaged(Value) = .empty,
    props: std.ArrayListUnmanaged(Property) = .empty,
    children: std.ArrayListUnmanaged(*Node) = .empty,

    /// Sets or replaces a property (KDL v2.0.0 duplicate-property last-wins).
    pub fn setProp(self: *Node, alloc: Allocator, key: []const u8, value: Value) !void {
        for (self.props.items) |*p| {
            if (std.mem.eql(u8, p.key, key)) {
                p.value = value;
                return;
            }
        }
        try self.props.append(alloc, .{ .key = key, .value = value });
    }

    pub fn getProp(self: *const Node, key: []const u8) ?Value {
        for (self.props.items) |p| {
            if (std.mem.eql(u8, p.key, key)) return p.value;
        }
        return null;
    }
};

pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    nodes: std.ArrayListUnmanaged(*Node) = .empty,

    pub fn init(backing: Allocator) Document {
        return .{
            .arena = std.heap.ArenaAllocator.init(backing),
            .nodes = .empty,
        };
    }

    pub fn deinit(self: *Document) void {
        self.arena.deinit();
    }

    pub fn allocator(self: *Document) Allocator {
        return self.arena.allocator();
    }
};
