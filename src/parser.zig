//! Spec-compliant KDL v2.0.0 recursive-descent parser with integrated scanner.
//! Uses a separate scratch ArenaAllocator for all temporary buffers and slashdash
//! subtrees so the returned Document arena contains zero dead memory.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const limits = @import("limits.zig");
const uni = @import("unicode.zig");
pub const diagnostic = @import("diagnostic.zig");
pub const Diagnostic = diagnostic.Diagnostic;
pub const ErrorCode = diagnostic.ErrorCode;

pub const ParseError = error{
    InputTooLarge,
    InvalidUtf8,
    DisallowedCodePoint,
    UnexpectedEof,
    UnexpectedToken,
    InvalidString,
    InvalidEscape,
    InvalidNumber,
    InvalidIdentifier,
    InvalidKeyword,
    InvalidTypeAnnotation,
    UnclosedComment,
    UnclosedBlock,
    DepthLimitExceeded,
    NodeLimitExceeded,
    OutOfMemory,
};

pub fn errorToCode(err: ParseError) ErrorCode {
    return switch (err) {
        error.InputTooLarge => .input_too_large,
        error.InvalidUtf8 => .invalid_utf8,
        error.DisallowedCodePoint => .disallowed_code_point,
        error.UnexpectedEof => .unexpected_eof,
        error.UnexpectedToken => .unexpected_token,
        error.InvalidString => .invalid_string,
        error.InvalidEscape => .invalid_escape,
        error.InvalidNumber => .invalid_number,
        error.InvalidIdentifier => .invalid_identifier,
        error.InvalidKeyword => .invalid_keyword,
        error.InvalidTypeAnnotation => .invalid_type_annotation,
        error.UnclosedComment => .unclosed_comment,
        error.UnclosedBlock => .unclosed_block,
        error.DepthLimitExceeded => .depth_limit_exceeded,
        error.NodeLimitExceeded => .node_limit_exceeded,
        error.OutOfMemory => .out_of_memory,
    };
}

pub fn parse(backing_alloc: Allocator, input: []const u8) ParseError!ast.Document {
    return parseWithDiagnostic(backing_alloc, input, null);
}

pub fn parseWithDiagnostic(backing_alloc: Allocator, input: []const u8, diag: ?*Diagnostic) ParseError!ast.Document {
    if (diag) |d| d.* = .{};
    if (input.len > limits.max_input_bytes) {
        if (diag) |d| d.* = .{ .code = .input_too_large, .offset = limits.max_input_bytes };
        return error.InputTooLarge;
    }
    var doc = ast.Document.init(backing_alloc);
    errdefer doc.deinit();

    var scratch_arena = std.heap.ArenaAllocator.init(backing_alloc);
    defer scratch_arena.deinit();

    var p = Parser{
        .alloc = doc.allocator(),
        .scratch = scratch_arena.allocator(),
        .input = input,
        .pos = 0,
        .depth = 0,
        .node_count = 0,
    };

    // Strip optional UTF-8 BOM at byte 0 only; validate rest of document for UTF-8 & disallowed codepoints.
    if (input.len >= 3 and input[0] == 0xEF and input[1] == 0xBB and input[2] == 0xBF) {
        p.pos = 3;
    }
    var bad_rel: usize = 0;
    validateInput(input[p.pos..], if (diag != null) &bad_rel else null) catch |err| {
        if (diag) |d| d.* = Diagnostic.fromErrorCode(errorToCode(err), input, p.pos + bad_rel);
        return err;
    };

    p.parseNodes(&doc.nodes, false) catch |err| {
        if (diag) |d| d.* = Diagnostic.fromErrorCode(errorToCode(err), input, p.pos);
        return err;
    };
    if (p.pos != p.input.len) {
        if (diag) |d| d.* = Diagnostic.fromErrorCode(.unexpected_token, input, p.pos);
        return error.UnexpectedToken;
    }
    return doc;
}

/// SIMD-accelerated validation that the entire document (after optional leading BOM)
/// is valid UTF-8 and contains zero KDL v2.0.0 disallowed literal code points.
fn validateInput(slice: []const u8, err_offset: ?*usize) ParseError!void {
    const Vec = @Vector(16, u8);
    const v_ascii_max: Vec = @splat(0x7F);
    const v_lo_max: Vec = @splat(0x08);
    const v_mid_min: Vec = @splat(0x0E);
    const v_mid_max: Vec = @splat(0x1F);

    var i: usize = 0;
    while (i + 16 <= slice.len) {
        const chunk: Vec = slice[i..][0..16].*;
        const is_ascii_not_del = chunk < v_ascii_max;
        const not_lo_ctrl = chunk > v_lo_max;
        const not_mid_ctrl = (chunk < v_mid_min) | (chunk > v_mid_max);
        if (@reduce(.And, is_ascii_not_del & not_lo_ctrl & not_mid_ctrl)) {
            i += 16;
            continue;
        }
        // Process the full 16-byte window scalarly so we don't re-load the same
        // non-ASCII byte in overlapping SIMD chunks.
        const chunk_end = i + 16;
        while (i < chunk_end) {
            const b = slice[i];
            if (b < 0x80) {
                if (uni.isDisallowedCodePoint(b)) {
                    if (err_offset) |o| o.* = i;
                    return error.DisallowedCodePoint;
                }
                i += 1;
            } else {
                const d = uni.decodeUtf8(slice, i) catch {
                    if (err_offset) |o| o.* = i;
                    return error.InvalidUtf8;
                };
                if (uni.isDisallowedCodePoint(d.cp)) {
                    if (err_offset) |o| o.* = i;
                    return error.DisallowedCodePoint;
                }
                i += d.len;
            }
        }
    }
    while (i < slice.len) {
        const b = slice[i];
        if (b < 0x80) {
            if (uni.isDisallowedCodePoint(b)) {
                if (err_offset) |o| o.* = i;
                return error.DisallowedCodePoint;
            }
            i += 1;
            continue;
        }
        const d = uni.decodeUtf8(slice, i) catch {
            if (err_offset) |o| o.* = i;
            return error.InvalidUtf8;
        };
        if (uni.isDisallowedCodePoint(d.cp)) {
            if (err_offset) |o| o.* = i;
            return error.DisallowedCodePoint;
        }
        i += d.len;
    }
}

/// Branchless ASCII lookup for identifier chars via `uni.ASCII_IDENT_TABLE`.
inline fn isAsciiIdentChar(b: u8) bool {
    return uni.ASCII_IDENT_TABLE[b];
}

const Parser = struct {
    /// Active AST allocator (swapped to `scratch` while inside a slashdash subtree).
    alloc: Allocator,
    /// Temporary scratch allocator freed when `parse()` returns.
    scratch: Allocator,
    input: []const u8,
    pos: usize,
    depth: usize,
    node_count: usize,

    inline fn atEof(self: *const Parser) bool {
        return self.pos >= self.input.len;
    }

    inline fn peekByte(self: *const Parser) ?u8 {
        return if (self.pos < self.input.len) self.input[self.pos] else null;
    }

    inline fn peekCp(self: *const Parser) ?uni.Decoded {
        if (self.pos >= self.input.len) return null;
        return uni.decodeUtf8(self.input, self.pos) catch null;
    }

    /// Consumes a single newline (`\r\n` counts as one). Returns true if consumed.
    fn consumeNewline(self: *Parser) bool {
        if (self.pos >= self.input.len) return false;
        const b = self.input[self.pos];
        if (b < 0x80) {
            if (b == '\r') {
                self.pos += 1;
                if (self.pos < self.input.len and self.input[self.pos] == '\n') self.pos += 1;
                return true;
            }
            if (uni.ASCII_NEWLINE_TABLE[b]) {
                self.pos += 1;
                return true;
            }
            return false;
        }
        const d = self.peekCp() orelse return false;
        if (uni.isNewline(d.cp)) {
            self.pos += d.len;
            return true;
        }
        return false;
    }

    /// Consumes a single-line comment `// ...` up to (not including) newline or EOF.
    fn consumeLineComment(self: *Parser) bool {
        if (self.pos + 1 < self.input.len and self.input[self.pos] == '/' and self.input[self.pos + 1] == '/') {
            self.pos += 2;
            while (self.pos < self.input.len) {
                const b = self.input[self.pos];
                if (b < 0x80) {
                    if (uni.ASCII_NEWLINE_TABLE[b]) break;
                    self.pos += 1;
                    continue;
                }
                const d = self.peekCp() orelse break;
                if (uni.isNewline(d.cp)) break;
                self.pos += d.len;
            }
            return true;
        }
        return false;
    }

    /// Consumes a nested multi-line comment `/* ... */`.
    fn consumeBlockComment(self: *Parser) ParseError!bool {
        if (self.pos + 1 >= self.input.len or self.input[self.pos] != '/' or self.input[self.pos + 1] != '*') {
            return false;
        }
        self.pos += 2;
        var level: usize = 1;
        while (self.pos < self.input.len and level > 0) {
            if (self.pos + 1 < self.input.len and self.input[self.pos] == '/' and self.input[self.pos + 1] == '*') {
                level += 1;
                if (level > limits.max_comment_depth) return error.DepthLimitExceeded;
                self.pos += 2;
            } else if (self.pos + 1 < self.input.len and self.input[self.pos] == '*' and self.input[self.pos + 1] == '/') {
                level -= 1;
                self.pos += 2;
            } else {
                self.pos += 1;
            }
        }
        if (level != 0) return error.UnclosedComment;
        return true;
    }

    /// Consumes zero or more `ws` (`unicode-space` or `/* ... */`). Returns true if at least one consumed.
    fn skipWs(self: *Parser) ParseError!bool {
        var any = false;
        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            if (b == ' ' or b == '\t') {
                self.pos += 1;
                any = true;
                continue;
            }
            if (b == '/' and try self.consumeBlockComment()) {
                any = true;
                continue;
            }
            if (b < 0x80) break;
            const d = self.peekCp() orelse break;
            if (uni.isWhitespace(d.cp)) {
                self.pos += d.len;
                any = true;
                continue;
            }
            break;
        }
        return any;
    }

    /// Consumes `escline`: `\` ws* (single-line-comment | newline | eof).
    fn consumeEscline(self: *Parser) ParseError!bool {
        if (self.pos >= self.input.len or self.input[self.pos] != '\\') return false;
        self.pos += 1;
        _ = try self.skipWs();
        if (self.consumeLineComment()) {
            _ = self.consumeNewline();
            return true;
        }
        if (self.consumeNewline() or self.atEof()) return true;
        return error.UnexpectedToken;
    }

    /// Consumes `node-space*`: any mix of `ws` and `escline`. Returns true if at least one was consumed.
    fn skipNodeSpace(self: *Parser) ParseError!bool {
        var any = false;
        while (true) {
            if (try self.skipWs()) {
                any = true;
                continue;
            }
            if (try self.consumeEscline()) {
                any = true;
                continue;
            }
            break;
        }
        return any;
    }

    /// Consumes `linespace*`: any mix of `ws`, `escline`, `newline`, and `single-line-comment`.
    fn skipLinespace(self: *Parser) ParseError!void {
        while (self.pos < self.input.len) {
            if (try self.skipWs()) continue;
            if (try self.consumeEscline()) continue;
            if (self.consumeLineComment()) continue;
            if (self.consumeNewline()) continue;
            break;
        }
    }

    /// Checks and consumes `/-` followed by `linespace*`.
    fn consumeSlashdash(self: *Parser) ParseError!bool {
        if (self.pos + 1 < self.input.len and self.input[self.pos] == '/' and self.input[self.pos + 1] == '-') {
            self.pos += 2;
            try self.skipLinespace();
            return true;
        }
        return false;
    }

    fn parseNodes(self: *Parser, out: *std.ArrayListUnmanaged(*ast.Node), in_block: bool) ParseError!void {
        while (true) {
            try self.skipLinespace();
            if (self.atEof()) {
                if (in_block) return error.UnclosedBlock;
                return;
            }
            if (self.input[self.pos] == '}') {
                if (!in_block) return error.UnexpectedToken;
                self.pos += 1;
                return;
            }
            if (self.input[self.pos] == ';') {
                return error.UnexpectedToken;
            }

            const slashdashed = try self.consumeSlashdash();
            if (slashdashed) {
                if (self.atEof() or self.input[self.pos] == '}') return error.UnexpectedToken;
                // Allocate discarded slashdash node & its subtree in scratch arena (zero dead memory in Document)
                const saved_alloc = self.alloc;
                self.alloc = self.scratch;
                defer self.alloc = saved_alloc;
                _ = try self.parseNode(in_block);
                continue;
            }

            const node = try self.parseNode(in_block);
            try out.append(self.alloc, node);
        }
    }

    fn parseNode(self: *Parser, in_block: bool) ParseError!*ast.Node {
        // Count ALL parsed nodes (including slashdashed ones) so `/-` cannot bypass max_nodes
        self.node_count += 1;
        if (self.node_count > limits.max_nodes) return error.NodeLimitExceeded;

        const type_ann = try self.parseOptionalType();
        if (type_ann != null) {
            _ = try self.skipWs();
        }
        const name = try self.parseString();

        const node = try self.alloc.create(ast.Node);
        node.* = .{
            .name = name,
            .type_annotation = type_ann,
        };

        var saw_real_children = false;
        var saw_any_children = false;

        while (true) {
            const had_space = try self.skipNodeSpace();
            if (self.atEof()) break;

            const b = self.input[self.pos];
            if (b == ';') {
                self.pos += 1;
                break;
            }
            if (b == '}') {
                if (!in_block) return error.UnexpectedToken;
                break;
            }
            if (self.consumeLineComment()) {
                _ = self.consumeNewline();
                break;
            }
            if (self.consumeNewline()) {
                break;
            }

            if (b == '{') {
                if (saw_real_children) return error.UnexpectedToken;
                saw_real_children = true;
                saw_any_children = true;
                try self.parseChildrenBlock(&node.children);
                continue;
            }

            // Slashdashed entry or slashdashed children block -> allocate in scratch arena
            if (self.pos + 1 < self.input.len and b == '/' and self.input[self.pos + 1] == '-') {
                _ = try self.consumeSlashdash();
                if (self.atEof()) return error.UnexpectedToken;
                const saved_alloc = self.alloc;
                self.alloc = self.scratch;
                defer self.alloc = saved_alloc;
                if (self.input[self.pos] == '{') {
                    saw_any_children = true;
                    var dummy: std.ArrayListUnmanaged(*ast.Node) = .empty;
                    try self.parseChildrenBlock(&dummy);
                    continue;
                }
                if (saw_any_children) return error.UnexpectedToken;
                _ = try self.parsePropOrArg(null);
                continue;
            }

            if (saw_any_children) return error.UnexpectedToken;
            if (!had_space) return error.UnexpectedToken;

            _ = try self.parsePropOrArg(node);
        }

        return node;
    }

    fn parseChildrenBlock(self: *Parser, children_out: *std.ArrayListUnmanaged(*ast.Node)) ParseError!void {
        if (self.atEof() or self.input[self.pos] != '{') return error.UnexpectedToken;
        self.depth += 1;
        if (self.depth > limits.max_depth) return error.DepthLimitExceeded;
        defer self.depth -= 1;

        self.pos += 1; // consume '{'
        try self.parseNodes(children_out, true);
    }

    /// Parses either `prop` (`string ws* '=' ws* value`) or `arg` (`value`).
    fn parsePropOrArg(self: *Parser, target_node: ?*ast.Node) ParseError!void {
        const start_pos = self.pos;

        if (self.peekByte() == '(') {
            const val = try self.parseValue();
            if (target_node) |n| try n.args.append(self.alloc, val);
            return;
        }

        if (self.canStartString()) {
            const key_or_str = self.parseString() catch |err| {
                self.pos = start_pos;
                const val = self.parseValue() catch return err;
                if (target_node) |n| try n.args.append(self.alloc, val);
                return;
            };
            const after_str = self.pos;
            _ = try self.skipWs();
            if (self.peekByte() == '=') {
                self.pos += 1;
                _ = try self.skipWs();
                const val = try self.parseValue();
                if (target_node) |n| try n.setProp(self.alloc, key_or_str, val);
                return;
            }
            self.pos = after_str;
            if (target_node) |n| try n.args.append(self.alloc, .{ .payload = .{ .string = key_or_str } });
            return;
        }

        const val = try self.parseValue();
        if (target_node) |n| try n.args.append(self.alloc, val);
    }

    fn canStartString(self: *const Parser) bool {
        const b = self.peekByte() orelse return false;
        if (b == '"') return true;
        if (b == '#') {
            var i = self.pos;
            while (i < self.input.len and self.input[i] == '#') : (i += 1) {}
            return i < self.input.len and self.input[i] == '"';
        }
        if (b < 0x80) {
            if (!isAsciiIdentChar(b)) return false;
        } else {
            const d = self.peekCp() orelse return false;
            if (!uni.isIdentChar(d.cp)) return false;
        }
        if (std.ascii.isDigit(b)) return false;
        if (b == '.' and self.pos + 1 < self.input.len and std.ascii.isDigit(self.input[self.pos + 1])) return false;
        if ((b == '+' or b == '-') and self.pos + 1 < self.input.len) {
            const b1 = self.input[self.pos + 1];
            if (std.ascii.isDigit(b1)) return false;
            if (b1 == '.' and self.pos + 2 < self.input.len and std.ascii.isDigit(self.input[self.pos + 2])) return false;
        }
        return true;
    }

    fn parseOptionalType(self: *Parser) ParseError!?[]const u8 {
        if (self.peekByte() != '(') return null;
        self.pos += 1;
        _ = try self.skipWs();
        const type_name = self.parseString() catch return error.InvalidTypeAnnotation;
        _ = try self.skipWs();
        if (self.peekByte() != ')') return error.InvalidTypeAnnotation;
        self.pos += 1;
        return type_name;
    }

    fn parseValue(self: *Parser) ParseError!ast.Value {
        const type_ann = try self.parseOptionalType();
        if (type_ann != null) {
            _ = try self.skipWs();
        }
        const b = self.peekByte() orelse return error.UnexpectedEof;

        if (b == '#') {
            var i = self.pos;
            while (i < self.input.len and self.input[i] == '#') : (i += 1) {}
            if (i < self.input.len and self.input[i] == '"') {
                const s = try self.parseRawString();
                return .{ .type_annotation = type_ann, .payload = .{ .string = s } };
            }
            const payload = try self.parseKeyword();
            return .{ .type_annotation = type_ann, .payload = payload };
        }

        if (b == '"') {
            const s = try self.parseQuotedString();
            return .{ .type_annotation = type_ann, .payload = .{ .string = s } };
        }

        if (self.looksLikeNumber()) {
            const num = try self.parseNumber();
            return .{ .type_annotation = type_ann, .payload = .{ .number = num } };
        }

        const s = try self.parseBareIdentifier();
        return .{ .type_annotation = type_ann, .payload = .{ .string = s } };
    }

    fn looksLikeNumber(self: *const Parser) bool {
        const b = self.peekByte() orelse return false;
        if (std.ascii.isDigit(b)) return true;
        if ((b == '+' or b == '-') and self.pos + 1 < self.input.len) {
            const b1 = self.input[self.pos + 1];
            if (std.ascii.isDigit(b1)) return true;
            if (b1 == '.' and self.pos + 2 < self.input.len and std.ascii.isDigit(self.input[self.pos + 2])) return true;
        }
        if (b == '.' and self.pos + 1 < self.input.len and std.ascii.isDigit(self.input[self.pos + 1])) return true;
        return false;
    }

    fn parseKeyword(self: *Parser) ParseError!ast.ValuePayload {
        if (self.peekByte() != '#') return error.InvalidKeyword;
        self.pos += 1;
        const start = self.pos;
        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            if (b < 0x80) {
                if (!isAsciiIdentChar(b)) break;
                self.pos += 1;
                continue;
            }
            const d = self.peekCp() orelse break;
            if (!uni.isIdentChar(d.cp)) break;
            self.pos += d.len;
        }
        const kw = self.input[start..self.pos];
        if (std.mem.eql(u8, kw, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, kw, "false")) return .{ .boolean = false };
        if (std.mem.eql(u8, kw, "null")) return .null_val;
        if (std.mem.eql(u8, kw, "inf")) return .inf;
        if (std.mem.eql(u8, kw, "-inf")) return .neg_inf;
        if (std.mem.eql(u8, kw, "nan")) return .nan;
        return error.InvalidKeyword;
    }

    fn parseString(self: *Parser) ParseError![]const u8 {
        const b = self.peekByte() orelse return error.UnexpectedEof;
        if (b == '"') return self.parseQuotedString();
        if (b == '#') return self.parseRawString();
        return self.parseBareIdentifier();
    }

    fn parseBareIdentifier(self: *Parser) ParseError![]const u8 {
        const start = self.pos;
        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            if (b < 0x80) {
                if (!isAsciiIdentChar(b)) break;
                self.pos += 1;
                continue;
            }
            const d = self.peekCp() orelse break;
            if (!uni.isIdentChar(d.cp)) break;
            self.pos += d.len;
        }
        const ident = self.input[start..self.pos];
        if (!uni.isAllowedBareIdentifierPrefixAndKeyword(ident)) return error.InvalidIdentifier;
        return try self.alloc.dupe(u8, ident);
    }

    fn parseRawString(self: *Parser) ParseError![]const u8 {
        var hashes: usize = 0;
        while (self.pos < self.input.len and self.input[self.pos] == '#') {
            hashes += 1;
            self.pos += 1;
        }
        if (hashes == 0 or self.peekByte() != '"') return error.InvalidString;

        if (self.pos + 2 < self.input.len and self.input[self.pos + 1] == '"' and self.input[self.pos + 2] == '"') {
            self.pos += 3;
            if (!self.consumeNewline()) return error.InvalidString;
            return self.parseMultilineBody(hashes, true);
        }

        self.pos += 1; // consume opening '"'
        const start = self.pos;
        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            if (b < 0x80) {
                if (uni.ASCII_NEWLINE_TABLE[b]) return error.InvalidString;
                if (b == '"' and self.matchesClosingHashes(self.pos + 1, hashes)) {
                    const raw = self.input[start..self.pos];
                    self.pos += 1 + hashes;
                    return try self.alloc.dupe(u8, raw);
                }
                self.pos += 1;
                continue;
            }
            const d = self.peekCp() orelse return error.InvalidString;
            if (uni.isNewline(d.cp)) return error.InvalidString;
            self.pos += d.len;
        }
        return error.InvalidString;
    }

    /// Chunked single-line quoted string parser: zero intermediate copies when no escapes.
    fn parseQuotedString(self: *Parser) ParseError![]const u8 {
        if (self.peekByte() != '"') return error.InvalidString;
        if (self.pos + 2 < self.input.len and self.input[self.pos + 1] == '"' and self.input[self.pos + 2] == '"') {
            self.pos += 3;
            if (!self.consumeNewline()) return error.InvalidString;
            return self.parseMultilineBody(0, false);
        }

        self.pos += 1; // consume opening '"'
        const start = self.pos;
        var chunk_start = start;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        var has_escapes = false;

        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            if (b == '"') {
                const end = self.pos;
                self.pos += 1;
                if (!has_escapes) {
                    return try self.alloc.dupe(u8, self.input[start..end]);
                }
                if (end > chunk_start) {
                    try out.appendSlice(self.scratch, self.input[chunk_start..end]);
                }
                return try self.alloc.dupe(u8, out.items);
            }
            if (b == '\\') {
                has_escapes = true;
                if (self.pos > chunk_start) {
                    try out.appendSlice(self.scratch, self.input[chunk_start..self.pos]);
                }
                self.pos += 1;
                try self.parseEscape(self.scratch, &out);
                chunk_start = self.pos;
                continue;
            }
            if (b < 0x80) {
                if (uni.ASCII_NEWLINE_TABLE[b]) return error.InvalidString;
                self.pos += 1;
                continue;
            }
            const d = self.peekCp() orelse return error.InvalidString;
            if (uni.isNewline(d.cp)) return error.InvalidString;
            self.pos += d.len;
        }
        return error.InvalidString;
    }

    fn matchesClosingHashes(self: *const Parser, idx: usize, hashes: usize) bool {
        if (idx + hashes > self.input.len) return false;
        var k: usize = 0;
        while (k < hashes) : (k += 1) {
            if (self.input[idx + k] != '#') return false;
        }
        return true;
    }

    /// Parses KDL v2.0.0 multiline string body (raw or escaped) using `self.scratch`
    /// for all temporary line/prefix/dedent buffers; only the final string is copied to `self.alloc`.
    fn parseMultilineBody(self: *Parser, hashes: usize, is_raw: bool) ParseError![]const u8 {
        const body_start = self.pos;
        var close_pos: ?usize = null;

        while (self.pos < self.input.len) {
            if (!is_raw and self.input[self.pos] == '\\') {
                self.pos += 1;
                if (self.pos < self.input.len) {
                    const d = self.peekCp() orelse return error.InvalidEscape;
                    self.pos += d.len;
                }
                continue;
            }
            if (self.pos + 2 < self.input.len and
                self.input[self.pos] == '"' and
                self.input[self.pos + 1] == '"' and
                self.input[self.pos + 2] == '"' and
                self.matchesClosingHashes(self.pos + 3, hashes))
            {
                close_pos = self.pos;
                self.pos += 3 + hashes;
                break;
            }
            const b = self.input[self.pos];
            if (b < 0x80) {
                self.pos += 1;
            } else {
                const d = self.peekCp() orelse return error.InvalidString;
                self.pos += d.len;
            }
        }

        const end = close_pos orelse return error.InvalidString;
        const raw_body = self.input[body_start..end];

        var lines: std.ArrayListUnmanaged([]const u8) = .empty;
        var li: usize = 0;
        var line_start: usize = 0;
        while (li < raw_body.len) {
            if (!is_raw and raw_body[li] == '\\') {
                li += 1;
                if (li < raw_body.len) {
                    const ed = uni.decodeUtf8(raw_body, li) catch return error.InvalidUtf8;
                    if (uni.isWhitespace(ed.cp) or uni.isNewline(ed.cp)) {
                        while (li < raw_body.len) {
                            const wd = uni.decodeUtf8(raw_body, li) catch return error.InvalidUtf8;
                            if (uni.isWhitespace(wd.cp) or uni.isNewline(wd.cp)) {
                                li += wd.len;
                            } else break;
                        }
                    } else {
                        li += ed.len;
                    }
                }
                continue;
            }
            if (raw_body[li] == '\r') {
                try lines.append(self.scratch, raw_body[line_start..li]);
                li += 1;
                if (li < raw_body.len and raw_body[li] == '\n') li += 1;
                line_start = li;
                continue;
            }
            const b = raw_body[li];
            if (b < 0x80) {
                if (b == '\n' or b == 0x0B or b == 0x0C) {
                    try lines.append(self.scratch, raw_body[line_start..li]);
                    li += 1;
                    line_start = li;
                    continue;
                }
                li += 1;
                continue;
            }
            const d = uni.decodeUtf8(raw_body, li) catch return error.InvalidUtf8;
            if (uni.isNewline(d.cp)) {
                try lines.append(self.scratch, raw_body[line_start..li]);
                li += d.len;
                line_start = li;
                continue;
            }
            li += d.len;
        }
        try lines.append(self.scratch, raw_body[line_start..]);

        if (lines.items.len == 0) return error.InvalidString;
        const raw_closing = lines.items[lines.items.len - 1];
        var prefix_buf: std.ArrayListUnmanaged(u8) = .empty;
        {
            var pi: usize = 0;
            while (pi < raw_closing.len) {
                if (!is_raw and raw_closing[pi] == '\\') {
                    pi += 1;
                    if (pi >= raw_closing.len) return error.InvalidEscape;
                    const ed = uni.decodeUtf8(raw_closing, pi) catch return error.InvalidUtf8;
                    if (!uni.isWhitespace(ed.cp) and !uni.isNewline(ed.cp)) return error.InvalidString;
                    while (pi < raw_closing.len) {
                        const wd = uni.decodeUtf8(raw_closing, pi) catch return error.InvalidUtf8;
                        if (uni.isWhitespace(wd.cp) or uni.isNewline(wd.cp)) {
                            pi += wd.len;
                        } else break;
                    }
                    continue;
                }
                const d = uni.decodeUtf8(raw_closing, pi) catch return error.InvalidUtf8;
                if (!uni.isWhitespace(d.cp)) return error.InvalidString;
                try prefix_buf.appendSlice(self.scratch, raw_closing[pi .. pi + d.len]);
                pi += d.len;
            }
        }
        const prefix = prefix_buf.items;

        const content_lines = lines.items[0 .. lines.items.len - 1];
        var dedented: std.ArrayListUnmanaged(u8) = .empty;
        for (content_lines, 0..) |line, idx| {
            if (idx > 0) try dedented.append(self.scratch, '\n');
            if (isOnlyUnicodeSpace(line)) continue;
            if (!std.mem.startsWith(u8, line, prefix)) return error.InvalidString;
            try dedented.appendSlice(self.scratch, line[prefix.len..]);
        }

        if (is_raw) {
            return try self.alloc.dupe(u8, dedented.items);
        }

        var sub = Parser{
            .alloc = self.alloc,
            .scratch = self.scratch,
            .input = dedented.items,
            .pos = 0,
            .depth = self.depth,
            .node_count = self.node_count,
        };
        var out: std.ArrayListUnmanaged(u8) = .empty;
        while (sub.pos < sub.input.len) {
            if (sub.input[sub.pos] == '\\') {
                sub.pos += 1;
                try sub.parseEscape(self.scratch, &out);
            } else {
                try out.append(self.scratch, sub.input[sub.pos]);
                sub.pos += 1;
            }
        }
        return try self.alloc.dupe(u8, out.items);
    }

    fn isOnlyUnicodeSpace(s: []const u8) bool {
        var i: usize = 0;
        while (i < s.len) {
            const b = s[i];
            if (b == ' ' or b == '\t') {
                i += 1;
                continue;
            }
            if (b < 0x80) return false;
            const d = uni.decodeUtf8(s, i) catch return false;
            if (!uni.isWhitespace(d.cp)) return false;
            i += d.len;
        }
        return true;
    }

    fn parseEscape(self: *Parser, buf_alloc: Allocator, out: *std.ArrayListUnmanaged(u8)) ParseError!void {
        if (self.pos >= self.input.len) return error.InvalidEscape;
        const d = self.peekCp() orelse return error.InvalidEscape;

        if (uni.isWhitespace(d.cp) or uni.isNewline(d.cp)) {
            while (self.pos < self.input.len) {
                const wd = self.peekCp() orelse break;
                if (uni.isWhitespace(wd.cp) or uni.isNewline(wd.cp)) {
                    self.pos += wd.len;
                } else break;
            }
            return;
        }

        self.pos += 1;
        switch (d.cp) {
            'n' => try out.append(buf_alloc, '\n'),
            'r' => try out.append(buf_alloc, '\r'),
            't' => try out.append(buf_alloc, '\t'),
            '\\' => try out.append(buf_alloc, '\\'),
            '"' => try out.append(buf_alloc, '"'),
            'b' => try out.append(buf_alloc, 0x08),
            'f' => try out.append(buf_alloc, 0x0C),
            's' => try out.append(buf_alloc, ' '),
            'u' => {
                if (self.peekByte() != '{') return error.InvalidEscape;
                self.pos += 1;
                const hex_start = self.pos;
                var val: u32 = 0;
                var digits: usize = 0;
                while (self.pos < self.input.len and self.input[self.pos] != '}') {
                    const ch = self.input[self.pos];
                    const digit: u32 = switch (ch) {
                        '0'...'9' => ch - '0',
                        'a'...'f' => ch - 'a' + 10,
                        'A'...'F' => ch - 'A' + 10,
                        else => return error.InvalidEscape,
                    };
                    val = (val << 4) | digit;
                    digits += 1;
                    if (digits > 6) return error.InvalidEscape;
                    self.pos += 1;
                }
                if (digits == 0 or self.pos == hex_start or self.peekByte() != '}') return error.InvalidEscape;
                self.pos += 1;
                if (val > 0x10FFFF or (val >= 0xD800 and val <= 0xDFFF)) return error.InvalidEscape;
                var utf8_buf: [4]u8 = undefined;
                const ulen = std.unicode.utf8Encode(@intCast(val), &utf8_buf) catch return error.InvalidEscape;
                try out.appendSlice(buf_alloc, utf8_buf[0..ulen]);
            },
            else => return error.InvalidEscape,
        }
    }

    fn parseNumber(self: *Parser) ParseError!ast.NumberValue {
        const start = self.pos;
        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            if (b < 0x80) {
                if (!isAsciiIdentChar(b)) break;
                self.pos += 1;
                continue;
            }
            const d = self.peekCp() orelse break;
            if (!uni.isIdentChar(d.cp)) break;
            self.pos += d.len;
        }
        const raw = self.input[start..self.pos];
        if (raw.len == 0) return error.InvalidNumber;

        var i: usize = 0;
        var negative = false;
        if (raw[i] == '+') {
            i += 1;
        } else if (raw[i] == '-') {
            negative = true;
            i += 1;
        }
        if (i >= raw.len) return error.InvalidNumber;

        // Radix prefixes: 0x, 0o, 0b
        if (raw[i] == '0' and i + 1 < raw.len and (raw[i + 1] == 'x' or raw[i + 1] == 'o' or raw[i + 1] == 'b')) {
            const radix: u8 = switch (raw[i + 1]) {
                'x' => 16,
                'o' => 8,
                'b' => 2,
                else => unreachable,
            };
            i += 2;
            if (i >= raw.len or raw[i] == '_') return error.InvalidNumber;
            const digits_raw = raw[i..];
            var stack_clean: [64]u8 = undefined;
            const clean_slice: []const u8 = if (std.mem.indexOfScalar(u8, digits_raw, '_') == null) blk: {
                if (digits_raw.len == 0 or digits_raw.len > limits.max_number_digits) return error.InvalidNumber;
                for (digits_raw) |ch| {
                    const d_ok = switch (radix) {
                        2 => ch == '0' or ch == '1',
                        8 => ch >= '0' and ch <= '7',
                        16 => std.ascii.isHex(ch),
                        else => false,
                    };
                    if (!d_ok) return error.InvalidNumber;
                }
                break :blk digits_raw;
            } else blk: {
                var clean_len: usize = 0;
                var heap_clean: std.ArrayListUnmanaged(u8) = .empty;
                var use_heap = false;
                for (digits_raw) |ch| {
                    if (ch == '_') continue;
                    const d_ok = switch (radix) {
                        2 => ch == '0' or ch == '1',
                        8 => ch >= '0' and ch <= '7',
                        16 => std.ascii.isHex(ch),
                        else => false,
                    };
                    if (!d_ok) return error.InvalidNumber;
                    if (clean_len >= limits.max_number_digits) return error.InvalidNumber;
                    if (!use_heap and clean_len < stack_clean.len) {
                        stack_clean[clean_len] = ch;
                        clean_len += 1;
                    } else {
                        if (!use_heap) {
                            try heap_clean.appendSlice(self.scratch, stack_clean[0..clean_len]);
                            use_heap = true;
                        }
                        try heap_clean.append(self.scratch, ch);
                        clean_len += 1;
                    }
                }
                if (clean_len == 0) return error.InvalidNumber;
                break :blk if (use_heap) heap_clean.items else stack_clean[0..clean_len];
            };

            const dec_str = try radixToDecimalAlloc(self.alloc, self.scratch, clean_slice, radix, negative);
            const as_i64 = std.fmt.parseInt(i64, dec_str, 10) catch null;
            const as_f64: f64 = if (as_i64) |v| @floatFromInt(v) else (std.fmt.parseFloat(f64, dec_str) catch 0.0);
            return .{
                .canonical = dec_str,
                .as_i64 = as_i64,
                .as_f64 = as_f64,
                .is_float = false,
            };
        }

        // Decimal integer or float
        if (!std.ascii.isDigit(raw[i])) return error.InvalidNumber;
        var int_stack: [64]u8 = undefined;
        const int_start = i;
        var int_has_us = false;
        while (i < raw.len and (std.ascii.isDigit(raw[i]) or raw[i] == '_')) : (i += 1) {
            if (raw[i] == '_') int_has_us = true;
        }
        const int_slice = try stripUnderscoresDigitSlice(raw[int_start..i], int_has_us, &int_stack, self.scratch);

        var is_float = false;
        var has_frac = false;
        var frac_stack: [64]u8 = undefined;
        var frac_slice: []const u8 = "";
        if (i < raw.len and raw[i] == '.') {
            is_float = true;
            has_frac = true;
            i += 1;
            if (i >= raw.len or !std.ascii.isDigit(raw[i])) return error.InvalidNumber;
            const frac_start = i;
            var frac_has_us = false;
            while (i < raw.len and (std.ascii.isDigit(raw[i]) or raw[i] == '_')) : (i += 1) {
                if (raw[i] == '_') frac_has_us = true;
            }
            frac_slice = try stripUnderscoresDigitSlice(raw[frac_start..i], frac_has_us, &frac_stack, self.scratch);
        }

        var has_exp = false;
        var exp_neg = false;
        var exp_stack: [64]u8 = undefined;
        var exp_slice: []const u8 = "";
        if (i < raw.len and (raw[i] == 'e' or raw[i] == 'E')) {
            is_float = true;
            has_exp = true;
            i += 1;
            if (i < raw.len and (raw[i] == '+' or raw[i] == '-')) {
                exp_neg = (raw[i] == '-');
                i += 1;
            }
            if (i >= raw.len or !std.ascii.isDigit(raw[i])) return error.InvalidNumber;
            const exp_start = i;
            var exp_has_us = false;
            while (i < raw.len and (std.ascii.isDigit(raw[i]) or raw[i] == '_')) : (i += 1) {
                if (raw[i] == '_') exp_has_us = true;
            }
            exp_slice = try stripUnderscoresDigitSlice(raw[exp_start..i], exp_has_us, &exp_stack, self.scratch);
        }

        if (i != raw.len) return error.InvalidNumber;

        const canonical = try formatCanonicalDecimal(
            self.alloc,
            negative,
            int_slice,
            has_frac,
            frac_slice,
            has_exp,
            exp_neg,
            exp_slice,
            is_float,
        );
        const as_i64 = if (!is_float) std.fmt.parseInt(i64, canonical, 10) catch null else null;
        const as_f64: f64 = if (as_i64) |v| @floatFromInt(v) else (std.fmt.parseFloat(f64, canonical) catch 0.0);
        return .{
            .canonical = canonical,
            .as_i64 = as_i64,
            .as_f64 = as_f64,
            .is_float = is_float,
        };
    }
};

/// Bounded radix (2/8/16) to canonical base-10 integer string using scratch for working digits.
fn radixToDecimalAlloc(out_alloc: Allocator, scratch: Allocator, digits: []const u8, radix: u8, negative: bool) ![]u8 {
    var dec: std.ArrayListUnmanaged(u8) = .empty;
    try dec.append(scratch, 0);

    for (digits) |ch| {
        const dval: u16 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => unreachable,
        };
        var carry: u16 = dval;
        for (dec.items) |*slot| {
            const v = @as(u16, slot.*) * radix + carry;
            slot.* = @intCast(v % 10);
            carry = v / 10;
        }
        while (carry > 0) {
            try dec.append(scratch, @intCast(carry % 10));
            carry /= 10;
        }
    }

    while (dec.items.len > 1 and dec.items[dec.items.len - 1] == 0) {
        _ = dec.pop();
    }

    const is_zero = dec.items.len == 1 and dec.items[0] == 0;
    const total_len = dec.items.len + @as(usize, if (negative and !is_zero) 1 else 0);
    const out = try out_alloc.alloc(u8, total_len);
    var idx: usize = 0;
    if (negative and !is_zero) {
        out[idx] = '-';
        idx += 1;
    }
    var k: usize = dec.items.len;
    while (k > 0) {
        k -= 1;
        out[idx] = '0' + dec.items[k];
        idx += 1;
    }
    return out;
}

fn stripUnderscoresDigitSlice(
    raw_part: []const u8,
    has_us: bool,
    stack_buf: *[64]u8,
    scratch: Allocator,
) ParseError![]const u8 {
    if (!has_us) {
        if (raw_part.len > limits.max_number_digits) return error.InvalidNumber;
        return raw_part;
    }
    var len: usize = 0;
    var heap_buf: std.ArrayListUnmanaged(u8) = .empty;
    var use_heap = false;
    for (raw_part) |ch| {
        if (ch == '_') continue;
        if (len >= limits.max_number_digits) return error.InvalidNumber;
        if (!use_heap and len < stack_buf.len) {
            stack_buf[len] = ch;
            len += 1;
        } else {
            if (!use_heap) {
                try heap_buf.appendSlice(scratch, stack_buf[0..len]);
                use_heap = true;
            }
            try heap_buf.append(scratch, ch);
            len += 1;
        }
    }
    return if (use_heap) heap_buf.items else stack_buf[0..len];
}

/// Single-allocation exact-length canonical decimal/float formatter (zero dead arena bytes).
fn formatCanonicalDecimal(
    out_alloc: Allocator,
    negative: bool,
    int_digits: []const u8,
    has_frac: bool,
    frac_digits: []const u8,
    has_exp: bool,
    exp_neg: bool,
    exp_digits: []const u8,
    is_float: bool,
) ![]u8 {
    var int_trim = std.mem.trimStart(u8, int_digits, "0");
    if (int_trim.len == 0) int_trim = "0";

    if (!is_float) {
        const emit_neg = negative and !std.mem.eql(u8, int_trim, "0");
        const exact_len = int_trim.len + @as(usize, if (emit_neg) 1 else 0);
        const out = try out_alloc.alloc(u8, exact_len);
        var idx: usize = 0;
        if (emit_neg) {
            out[idx] = '-';
            idx += 1;
        }
        @memcpy(out[idx .. idx + int_trim.len], int_trim);
        return out;
    }

    var frac_trim = std.mem.trimEnd(u8, frac_digits, "0");
    if (frac_trim.len == 0) frac_trim = "0";

    if (!has_exp) {
        const exact_len = @as(usize, if (negative) 1 else 0) + int_trim.len + 1 + frac_trim.len;
        const out = try out_alloc.alloc(u8, exact_len);
        var idx: usize = 0;
        if (negative) {
            out[idx] = '-';
            idx += 1;
        }
        @memcpy(out[idx .. idx + int_trim.len], int_trim);
        idx += int_trim.len;
        out[idx] = '.';
        idx += 1;
        @memcpy(out[idx .. idx + frac_trim.len], frac_trim);
        return out;
    }

    var exp_trim = std.mem.trimStart(u8, exp_digits, "0");
    if (exp_trim.len == 0) exp_trim = "0";
    const frac_part_len: usize = if (has_frac) 1 + frac_trim.len else 0;
    const exact_len = @as(usize, if (negative) 1 else 0) + int_trim.len + frac_part_len + 2 + exp_trim.len;
    const out = try out_alloc.alloc(u8, exact_len);
    var idx: usize = 0;
    if (negative) {
        out[idx] = '-';
        idx += 1;
    }
    @memcpy(out[idx .. idx + int_trim.len], int_trim);
    idx += int_trim.len;
    if (has_frac) {
        out[idx] = '.';
        idx += 1;
        @memcpy(out[idx .. idx + frac_trim.len], frac_trim);
        idx += frac_trim.len;
    }
    out[idx] = 'E';
    idx += 1;
    out[idx] = if (exp_neg and !std.mem.eql(u8, exp_trim, "0")) '-' else '+';
    idx += 1;
    @memcpy(out[idx .. idx + exp_trim.len], exp_trim);
    return out;
}
