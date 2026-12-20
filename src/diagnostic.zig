//! Structured error diagnostics for z-kdl (zero hot-path overhead).
//!
//! Line and column numbers are computed lazily on the cold error path only.
const std = @import("std");

/// Stable numeric error codes exposed across both Zig and C-ABI v1 (`ZKDL_ERR_*`).
pub const ErrorCode = enum(u32) {
    ok = 0,
    input_too_large = 1,
    invalid_utf8 = 2,
    disallowed_code_point = 3,
    unexpected_eof = 4,
    unexpected_token = 5,
    invalid_string = 6,
    invalid_escape = 7,
    invalid_number = 8,
    invalid_identifier = 9,
    invalid_keyword = 10,
    invalid_type_annotation = 11,
    unclosed_comment = 12,
    unclosed_block = 13,
    depth_limit_exceeded = 14,
    node_limit_exceeded = 15,
    out_of_memory = 16,
    invalid_argument = 17,

    pub fn fromUint(raw: u32) ?ErrorCode {
        if (raw > @backingInt(ErrorCode.invalid_argument)) return null;
        return @fromBackingInt(@intCast(raw));
    }

    /// Stable `SCREAMING_SNAKE_CASE` error identifier (matches JS `err.code`).
    pub fn name(self: ErrorCode) [:0]const u8 {
        return switch (self) {
            .ok => "OK",
            .input_too_large => "INPUT_TOO_LARGE",
            .invalid_utf8 => "INVALID_UTF8",
            .disallowed_code_point => "DISALLOWED_CODE_POINT",
            .unexpected_eof => "UNEXPECTED_EOF",
            .unexpected_token => "UNEXPECTED_TOKEN",
            .invalid_string => "INVALID_STRING",
            .invalid_escape => "INVALID_ESCAPE",
            .invalid_number => "INVALID_NUMBER",
            .invalid_identifier => "INVALID_IDENTIFIER",
            .invalid_keyword => "INVALID_KEYWORD",
            .invalid_type_annotation => "INVALID_TYPE_ANNOTATION",
            .unclosed_comment => "UNCLOSED_COMMENT",
            .unclosed_block => "UNCLOSED_BLOCK",
            .depth_limit_exceeded => "DEPTH_LIMIT_EXCEEDED",
            .node_limit_exceeded => "NODE_LIMIT_EXCEEDED",
            .out_of_memory => "OUT_OF_MEMORY",
            .invalid_argument => "INVALID_ARGUMENT",
        };
    }

    /// Concise human-readable reason for the error code.
    pub fn description(self: ErrorCode) [:0]const u8 {
        return switch (self) {
            .ok => "",
            .input_too_large => "KDL input exceeds maximum allowed size",
            .invalid_utf8 => "invalid UTF-8 byte sequence",
            .disallowed_code_point => "disallowed Unicode code point in KDL v2.0.0",
            .unexpected_eof => "unexpected end of KDL input",
            .unexpected_token => "unexpected token in KDL",
            .invalid_string => "invalid or unterminated KDL string",
            .invalid_escape => "invalid escape sequence in KDL string",
            .invalid_number => "invalid KDL number literal",
            .invalid_identifier => "invalid KDL identifier",
            .invalid_keyword => "invalid KDL keyword literal",
            .invalid_type_annotation => "invalid KDL type annotation",
            .unclosed_comment => "unclosed /* ... */ block comment",
            .unclosed_block => "unclosed { ... } children block",
            .depth_limit_exceeded => "maximum KDL nesting depth exceeded",
            .node_limit_exceeded => "maximum KDL node count exceeded",
            .out_of_memory => "out of memory",
            .invalid_argument => "invalid null pointer or document argument",
        };
    }
};

/// Detailed diagnostic populated only when parsing or validation fails.
pub const Diagnostic = struct {
    code: ErrorCode = .ok,
    /// 0-based byte offset in the input buffer (0 if N/A).
    offset: usize = 0,
    /// 1-based line number (0 if N/A).
    line: u32 = 0,
    /// 1-based byte column within `line` (0 if N/A).
    column: u32 = 0,

    pub fn fromErrorCode(code: ErrorCode, input: ?[]const u8, raw_offset: usize) Diagnostic {
        if (input) |src| {
            const loc = computeLineCol(src, raw_offset);
            return .{
                .code = code,
                .offset = loc.offset,
                .line = loc.line,
                .column = loc.column,
            };
        }
        return .{ .code = code };
    }

    pub fn formatMessage(self: Diagnostic, buf: *[256]u8) [:0]const u8 {
        if (self.code == .ok) {
            buf[0] = 0;
            return buf[0..0 :0];
        }
        const s = (if (self.line > 0)
            std.fmt.bufPrint(buf[0 .. buf.len - 1], "KDL [{s}] at {d}:{d}: {s}", .{
                self.code.name(),
                self.line,
                self.column,
                self.code.description(),
            })
        else
            std.fmt.bufPrint(buf[0 .. buf.len - 1], "KDL [{s}]: {s}", .{
                self.code.name(),
                self.code.description(),
            })) catch {
            const desc = self.code.description();
            const n = @min(desc.len, buf.len - 1);
            @memcpy(buf[0..n], desc[0..n]);
            buf[n] = 0;
            return buf[0..n :0];
        };
        buf[s.len] = 0;
        return buf[0..s.len :0];
    }
};

pub fn errorNameFromCode(raw_code: u32) [:0]const u8 {
    if (ErrorCode.fromUint(raw_code)) |c| return c.name();
    return "UNKNOWN";
}

/// Cold-path line/column calculator from a 0-based byte offset.
pub fn computeLineCol(input: []const u8, raw_offset: usize) struct { offset: usize, line: u32, column: u32 } {
    const off = @min(raw_offset, input.len);
    var line: u32 = 1;
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < off) {
        if (input[i] == '\r') {
            if (i + 1 < off and input[i + 1] == '\n') {
                i += 2;
            } else {
                i += 1;
            }
            line +|= 1;
            line_start = i;
        } else if (input[i] == '\n') {
            i += 1;
            line +|= 1;
            line_start = i;
        } else {
            i += 1;
        }
    }
    const col: u32 = @intCast(@min((off - line_start) + 1, std.math.maxInt(u32)));
    return .{ .offset = off, .line = line, .column = col };
}
