//! z-kdl: Pure-Zig 0.17 KDL v2.0.0 parser, AST, and canonical serializer.
pub const ast = @import("ast.zig");
pub const limits = @import("limits.zig");
pub const unicode = @import("unicode.zig");
pub const parser = @import("parser.zig");
pub const serializer = @import("serializer.zig");

pub const Document = ast.Document;
pub const Node = ast.Node;
pub const Property = ast.Property;
pub const Value = ast.Value;
pub const ValueKind = ast.ValueKind;
pub const ValuePayload = ast.ValuePayload;
pub const NumberValue = ast.NumberValue;
pub const ParseError = parser.ParseError;
pub const StringifyOptions = serializer.StringifyOptions;

pub const parse = parser.parse;
pub const stringify = serializer.stringify;

pub const version = "0.1.2";
pub const abi_version: u32 = 1;
