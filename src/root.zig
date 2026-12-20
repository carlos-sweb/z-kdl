//! z-kdl: Pure-Zig 0.17 KDL v2.0.0 parser, AST, and canonical serializer.
const std = @import("std");
pub const ast = @import("ast.zig");
pub const limits = @import("limits.zig");
pub const unicode = @import("unicode.zig");
pub const diagnostic = @import("diagnostic.zig");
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
pub const Diagnostic = diagnostic.Diagnostic;
pub const ErrorCode = diagnostic.ErrorCode;
pub const errorToCode = parser.errorToCode;
pub const StringifyOptions = serializer.StringifyOptions;

pub const parse = parser.parse;
pub const parseWithDiagnostic = parser.parseWithDiagnostic;
pub const stringify = serializer.stringify;

pub fn validate(backing_alloc: std.mem.Allocator, input: []const u8) ParseError!void {
    return validateWithDiagnostic(backing_alloc, input, null);
}

pub fn validateWithDiagnostic(backing_alloc: std.mem.Allocator, input: []const u8, diag: ?*Diagnostic) ParseError!void {
    var doc = try parseWithDiagnostic(backing_alloc, input, diag);
    doc.deinit();
}

pub const version = "0.1.3";
pub const abi_version: u32 = 1;
