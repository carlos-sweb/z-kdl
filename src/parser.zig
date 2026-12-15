//! Spec-compliant KDL v2.0.0 recursive-descent parser with integrated scanner.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const limits = @import("limits.zig");
const uni = @import("unicode.zig");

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

pub fn parse(backing_alloc: Allocator, input: []const u8) ParseError!ast.Document {
    if (input.len > limits.max_input_bytes) return error.InputTooLarge;
    var doc = ast.Document.init(backing_alloc);
    errdefer doc.deinit();

    var p = Parser{
        .alloc = doc.allocator(),
        .input = input,
        .pos = 0,
        .depth = 0,
        .node_count = 0,
    };

    // Strip optional UTF-8 BOM at byte 0 only; validate rest of document for UTF-8 & disallowed codepoints.
    if (input.len >= 3 and input[0] == 0xEF and input[1] == 0xBB and input[2] == 0xBF) {
        p.pos = 3;
    }
    try validateInput(input[p.pos..]);

    try p.parseNodes(&doc.nodes, false);
    if (p.pos != p.input.len) return error.UnexpectedToken;
    return doc;
}

/// Validates that the entire document (after optional leading BOM) is valid UTF-8
/// and contains zero KDL v2.0.0 disallowed literal code points.
fn validateInput(slice: []const u8) ParseError!void {
    var i: usize = 0;
    while (i < slice.len) {
        const b = slice[i];
        if (b < 0x80) {
            if (uni.isDisallowedCodePoint(b)) return error.DisallowedCodePoint;
            i += 1;
            continue;
        }
        const d = uni.decodeUtf8(slice, i) catch return error.InvalidUtf8;
        if (uni.isDisallowedCodePoint(d.cp)) return error.DisallowedCodePoint;
        i += d.len;
    }
}

const Parser = struct {
    alloc: Allocator,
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
        if (self.input[self.pos] == '\r') {
            self.pos += 1;
            if (self.pos < self.input.len and self.input[self.pos] == '\n') self.pos += 1;
            return true;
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
            if (try self.consumeBlockComment()) {
                any = true;
                continue;
            }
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
                // Empty statement / stray semicolon is NOT allowed in KDL v2.0.0!
                return error.UnexpectedToken;
            }

            const slashdashed = try self.consumeSlashdash();
            if (slashdashed) {
                if (self.atEof() or self.input[self.pos] == '}') return error.UnexpectedToken;
            }

            const node = try self.parseNode(in_block);
            if (!slashdashed) {
                self.node_count += 1;
                if (self.node_count > limits.max_nodes) return error.NodeLimitExceeded;
                try out.append(self.alloc, node);
            }
        }
    }

    fn parseNode(self: *Parser, in_block: bool) ParseError!*ast.Node {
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

            // Slashdashed entry or slashdashed children block
            if (self.pos + 1 < self.input.len and b == '/' and self.input[self.pos + 1] == '-') {
                _ = try self.consumeSlashdash();
                if (self.atEof()) return error.UnexpectedToken;
                if (self.input[self.pos] == '{') {
                    // Slashdashed children block
                    saw_any_children = true;
                    var dummy: std.ArrayListUnmanaged(*ast.Node) = .empty;
                    try self.parseChildrenBlock(&dummy);
                    continue;
                }
                if (saw_any_children) return error.UnexpectedToken;
                // Parse and discard entry (prop or arg); `/-` is an unambiguous boundary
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
    /// If `target_node` is non-null, inserts into `args` or `props`.
    fn parsePropOrArg(self: *Parser, target_node: ?*ast.Node) ParseError!void {
        const start_pos = self.pos;

        // If it starts with `(`, it MUST be a typed arg (properties cannot have a type annotation on the key!).
        if (self.peekByte() == '(') {
            const val = try self.parseValue();
            if (target_node) |n| try n.args.append(self.alloc, val);
            return;
        }

        // Try parsing a string first; if followed by `ws* '='`, it's a property!
        if (self.canStartString()) {
            const key_or_str = self.parseString() catch |err| {
                // If it wasn't a valid string (e.g. a number or keyword starting with #), restore and parse value.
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
            // Otherwise it was a plain string argument! Restore position to right after the string
            // so outer loop's skipNodeSpace sees whether there was whitespace after it.
            self.pos = after_str;
            if (target_node) |n| try n.args.append(self.alloc, .{ .payload = .{ .string = key_or_str } });
            return;
        }

        // Otherwise must be a number or keyword value argument
        const val = try self.parseValue();
        if (target_node) |n| try n.args.append(self.alloc, val);
    }

    fn canStartString(self: *const Parser) bool {
        const b = self.peekByte() orelse return false;
        if (b == '"') return true;
        if (b == '#') {
            // Raw string starts with #+" (at least one # followed by ")
            var i = self.pos;
            while (i < self.input.len and self.input[i] == '#') : (i += 1) {}
            return i < self.input.len and self.input[i] == '"';
        }
        // Could be bare identifier
        const d = self.peekCp() orelse return false;
        if (!uni.isIdentChar(d.cp)) return false;
        // Quick reject obvious numbers so parseValue handles them directly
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

        // `#` -> either raw string (#+"...") or keyword (#true, #false, #null, #inf, #-inf, #nan)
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

        // Quoted or multiline string
        if (b == '"') {
            const s = try self.parseQuotedString();
            return .{ .type_annotation = type_ann, .payload = .{ .string = s } };
        }

        // Number if starts with digit or [+-]digit
        if (self.looksLikeNumber()) {
            const num = try self.parseNumber();
            return .{ .type_annotation = type_ann, .payload = .{ .number = num } };
        }

        // Otherwise bare identifier string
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
            const d = self.peekCp() orelse break;
            if (!uni.isIdentChar(d.cp)) break;
            self.pos += d.len;
        }
        const ident = self.input[start..self.pos];
        if (!uni.isValidBareIdentifier(ident)) return error.InvalidIdentifier;
        return try self.alloc.dupe(u8, ident);
    }

    fn parseRawString(self: *Parser) ParseError![]const u8 {
        var hashes: usize = 0;
        while (self.pos < self.input.len and self.input[self.pos] == '#') {
            hashes += 1;
            self.pos += 1;
        }
        if (hashes == 0 or self.peekByte() != '"') return error.InvalidString;

        // Check if multiline raw string: `#"""..."""#`
        if (self.pos + 2 < self.input.len and self.input[self.pos + 1] == '"' and self.input[self.pos + 2] == '"') {
            self.pos += 3;
            if (!self.consumeNewline()) return error.InvalidString;
            return self.parseMultilineBody(hashes, true);
        }

        // Single-line raw string `#"..."#`
        self.pos += 1; // consume opening '"'
        const start = self.pos;
        while (self.pos < self.input.len) {
            const d = self.peekCp() orelse return error.InvalidString;
            if (uni.isNewline(d.cp)) return error.InvalidString;
            if (d.cp == '"') {
                if (self.matchesClosingHashes(self.pos + 1, hashes)) {
                    const raw = self.input[start..self.pos];
                    self.pos += 1 + hashes;
                    return try self.alloc.dupe(u8, raw);
                }
            }
            self.pos += d.len;
        }
        return error.InvalidString;
    }

    fn parseQuotedString(self: *Parser) ParseError![]const u8 {
        if (self.peekByte() != '"') return error.InvalidString;
        // Check for multiline string `"""`
        if (self.pos + 2 < self.input.len and self.input[self.pos + 1] == '"' and self.input[self.pos + 2] == '"') {
            self.pos += 3;
            if (!self.consumeNewline()) return error.InvalidString;
            return self.parseMultilineBody(0, false);
        }

        // Single-line quoted string `"..."`
        self.pos += 1; // consume opening '"'
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.alloc);

        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            if (b == '"') {
                self.pos += 1;
                return try out.toOwnedSlice(self.alloc);
            }
            if (b == '\\') {
                self.pos += 1;
                try self.parseEscape(&out);
                continue;
            }
            const d = self.peekCp() orelse return error.InvalidString;
            if (uni.isNewline(d.cp)) return error.InvalidString;
            try out.appendSlice(self.alloc, self.input[self.pos .. self.pos + d.len]);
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

    /// Parses KDL v2.0.0 multiline string body (raw or escaped) with exact dedentation.
    fn parseMultilineBody(self: *Parser, hashes: usize, is_raw: bool) ParseError![]const u8 {
        // Scan until closing `"""` + `#` * hashes (respecting `\` escapes when !is_raw).
        const body_start = self.pos;
        var close_pos: ?usize = null;

        while (self.pos < self.input.len) {
            if (!is_raw and self.input[self.pos] == '\\') {
                // Skip escaped char (or whitespace escape)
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
            const d = self.peekCp() orelse return error.InvalidString;
            self.pos += d.len;
        }

        const end = close_pos orelse return error.InvalidString;
        const raw_body = self.input[body_start..end];

        // Split raw_body into logical lines on UNESCAPED newlines
        // (when !is_raw, a `\<ws|nl>+` whitespace escape consumes its newlines).
        var lines: std.ArrayListUnmanaged([]const u8) = .empty;
        defer lines.deinit(self.alloc);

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
                try lines.append(self.alloc, raw_body[line_start..li]);
                li += 1;
                if (li < raw_body.len and raw_body[li] == '\n') li += 1;
                line_start = li;
                continue;
            }
            const d = uni.decodeUtf8(raw_body, li) catch return error.InvalidUtf8;
            if (uni.isNewline(d.cp)) {
                try lines.append(self.alloc, raw_body[line_start..li]);
                li += d.len;
                line_start = li;
                continue;
            }
            li += d.len;
        }
        try lines.append(self.alloc, raw_body[line_start..]);

        // The final line before `"""` MUST contain ONLY unicode-space characters
        // (and when !is_raw, optional whitespace escapes `\<ws|nl>+` which contribute 0 prefix chars).
        if (lines.items.len == 0) return error.InvalidString;
        const raw_closing = lines.items[lines.items.len - 1];
        var prefix_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer prefix_buf.deinit(self.alloc);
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
                try prefix_buf.appendSlice(self.alloc, raw_closing[pi .. pi + d.len]);
                pi += d.len;
            }
        }
        const prefix = prefix_buf.items;

        const content_lines = lines.items[0 .. lines.items.len - 1];

        // Dedent each content line:
        // - Whitespace-only lines become empty `""`.
        // - Non-empty lines MUST start with exact `prefix`.
        // - Re-join with `\n`.
        var dedented: std.ArrayListUnmanaged(u8) = .empty;
        defer dedented.deinit(self.alloc);

        for (content_lines, 0..) |line, idx| {
            if (idx > 0) try dedented.append(self.alloc, '\n');
            if (isOnlyUnicodeSpace(line)) {
                // Whitespace-only lines become empty lines
                continue;
            }
            if (!std.mem.startsWith(u8, line, prefix)) {
                return error.InvalidString;
            }
            try dedented.appendSlice(self.alloc, line[prefix.len..]);
        }

        if (is_raw) {
            return try self.alloc.dupe(u8, dedented.items);
        }

        // Unescape the dedented content
        var sub = Parser{
            .alloc = self.alloc,
            .input = dedented.items,
            .pos = 0,
            .depth = self.depth,
            .node_count = self.node_count,
        };
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.alloc);
        while (sub.pos < sub.input.len) {
            if (sub.input[sub.pos] == '\\') {
                sub.pos += 1;
                try sub.parseEscape(&out);
            } else {
                try out.append(self.alloc, sub.input[sub.pos]);
                sub.pos += 1;
            }
        }
        return try out.toOwnedSlice(self.alloc);
    }

    fn isOnlyUnicodeSpace(s: []const u8) bool {
        var i: usize = 0;
        while (i < s.len) {
            const d = uni.decodeUtf8(s, i) catch return false;
            if (!uni.isWhitespace(d.cp)) return false;
            i += d.len;
        }
        return true;
    }

    fn parseEscape(self: *Parser, out: *std.ArrayListUnmanaged(u8)) ParseError!void {
        if (self.pos >= self.input.len) return error.InvalidEscape;
        const d = self.peekCp() orelse return error.InvalidEscape;

        // Whitespace escape: `\` followed by one or more unicode-space / newline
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
            'n' => try out.append(self.alloc, '\n'),
            'r' => try out.append(self.alloc, '\r'),
            't' => try out.append(self.alloc, '\t'),
            '\\' => try out.append(self.alloc, '\\'),
            '"' => try out.append(self.alloc, '"'),
            'b' => try out.append(self.alloc, 0x08),
            'f' => try out.append(self.alloc, 0x0C),
            's' => try out.append(self.alloc, ' '),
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
                self.pos += 1; // consume '}'
                if (val > 0x10FFFF or (val >= 0xD800 and val <= 0xDFFF)) return error.InvalidEscape;
                var utf8_buf: [4]u8 = undefined;
                const ulen = std.unicode.utf8Encode(@intCast(val), &utf8_buf) catch return error.InvalidEscape;
                try out.appendSlice(self.alloc, utf8_buf[0..ulen]);
            },
            else => return error.InvalidEscape,
        }
    }

    fn parseNumber(self: *Parser) ParseError!ast.NumberValue {
        const start = self.pos;
        while (self.pos < self.input.len) {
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
            // Validate all digits
            var clean: std.ArrayListUnmanaged(u8) = .empty;
            defer clean.deinit(self.alloc);
            for (digits_raw) |ch| {
                if (ch == '_') continue;
                const d_ok = switch (radix) {
                    2 => ch == '0' or ch == '1',
                    8 => ch >= '0' and ch <= '7',
                    16 => std.ascii.isHex(ch),
                    else => false,
                };
                if (!d_ok) return error.InvalidNumber;
                try clean.append(self.alloc, ch);
            }
            if (clean.items.len == 0) return error.InvalidNumber;

            const dec_str = try radixToDecimalAlloc(self.alloc, clean.items, radix, negative);
            const as_i64 = std.fmt.parseInt(i64, dec_str, 10) catch null;
            const as_f64 = std.fmt.parseFloat(f64, dec_str) catch 0.0;
            return .{
                .canonical = dec_str,
                .as_i64 = as_i64,
                .as_f64 = as_f64,
                .is_float = false,
            };
        }

        // Decimal integer or float
        // Integer part: must start with digit
        if (!std.ascii.isDigit(raw[i])) return error.InvalidNumber;
        var int_digits: std.ArrayListUnmanaged(u8) = .empty;
        defer int_digits.deinit(self.alloc);
        while (i < raw.len and (std.ascii.isDigit(raw[i]) or raw[i] == '_')) {
            if (raw[i] != '_') try int_digits.append(self.alloc, raw[i]);
            i += 1;
        }

        var is_float = false;
        var has_frac = false;
        var frac_digits: std.ArrayListUnmanaged(u8) = .empty;
        defer frac_digits.deinit(self.alloc);
        if (i < raw.len and raw[i] == '.') {
            is_float = true;
            has_frac = true;
            i += 1;
            if (i >= raw.len or !std.ascii.isDigit(raw[i])) return error.InvalidNumber;
            while (i < raw.len and (std.ascii.isDigit(raw[i]) or raw[i] == '_')) {
                if (raw[i] != '_') try frac_digits.append(self.alloc, raw[i]);
                i += 1;
            }
        }

        var has_exp = false;
        var exp_neg = false;
        var exp_digits: std.ArrayListUnmanaged(u8) = .empty;
        defer exp_digits.deinit(self.alloc);
        if (i < raw.len and (raw[i] == 'e' or raw[i] == 'E')) {
            is_float = true;
            has_exp = true;
            i += 1;
            if (i < raw.len and (raw[i] == '+' or raw[i] == '-')) {
                exp_neg = (raw[i] == '-');
                i += 1;
            }
            if (i >= raw.len or !std.ascii.isDigit(raw[i])) return error.InvalidNumber;
            while (i < raw.len and (std.ascii.isDigit(raw[i]) or raw[i] == '_')) {
                if (raw[i] != '_') try exp_digits.append(self.alloc, raw[i]);
                i += 1;
            }
        }

        if (i != raw.len) return error.InvalidNumber;

        // Build canonical decimal string
        const canonical = try formatCanonicalDecimal(
            self.alloc,
            negative,
            int_digits.items,
            has_frac,
            frac_digits.items,
            has_exp,
            exp_neg,
            exp_digits.items,
            is_float,
        );
        const as_i64 = if (!is_float) std.fmt.parseInt(i64, canonical, 10) catch null else null;
        const as_f64 = std.fmt.parseFloat(f64, canonical) catch 0.0;
        return .{
            .canonical = canonical,
            .as_i64 = as_i64,
            .as_f64 = as_f64,
            .is_float = is_float,
        };
    }
};

/// Arbitrary-precision radix (2/8/16) to canonical base-10 integer string.
fn radixToDecimalAlloc(alloc: Allocator, digits: []const u8, radix: u8, negative: bool) ![]u8 {
    // Store decimal digits in little-endian order
    var dec: std.ArrayListUnmanaged(u8) = .empty;
    defer dec.deinit(alloc);
    try dec.append(alloc, 0);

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
            try dec.append(alloc, @intCast(carry % 10));
            carry /= 10;
        }
    }

    // Trim leading zeros (keeping at least one '0')
    while (dec.items.len > 1 and dec.items[dec.items.len - 1] == 0) {
        _ = dec.pop();
    }

    const is_zero = dec.items.len == 1 and dec.items[0] == 0;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    if (negative and !is_zero) try out.append(alloc, '-');
    var k: usize = dec.items.len;
    while (k > 0) {
        k -= 1;
        try out.append(alloc, '0' + dec.items[k]);
    }
    return try out.toOwnedSlice(alloc);
}

/// Formats a parsed KDL decimal/float into canonical KDL v2.0.0 output
/// (preserving arbitrary precision & exponents, e.g. `1.23E+1000`, `1.0E+10`, `-1.0`, `0.0`).
fn formatCanonicalDecimal(
    alloc: Allocator,
    negative: bool,
    int_digits: []const u8,
    has_frac: bool,
    frac_digits: []const u8,
    has_exp: bool,
    exp_neg: bool,
    exp_digits: []const u8,
    is_float: bool,
) ![]u8 {
    // Strip leading zeros on integer part
    var int_trim = std.mem.trimStart(u8, int_digits, "0");
    if (int_trim.len == 0) int_trim = "0";

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    if (!is_float) {
        if (negative and !std.mem.eql(u8, int_trim, "0")) {
            try out.append(alloc, '-');
        }
        try out.appendSlice(alloc, int_trim);
        return try out.toOwnedSlice(alloc);
    }

    // Float formatting:
    // Strip trailing zeros from fraction (keep at least one '0')
    var frac_trim = std.mem.trimEnd(u8, frac_digits, "0");
    if (frac_trim.len == 0) frac_trim = "0";

    if (negative) try out.append(alloc, '-');

    if (!has_exp) {
        try out.appendSlice(alloc, int_trim);
        try out.append(alloc, '.');
        try out.appendSlice(alloc, frac_trim);
        return try out.toOwnedSlice(alloc);
    }

    var exp_trim = std.mem.trimStart(u8, exp_digits, "0");
    if (exp_trim.len == 0) exp_trim = "0";

    try out.appendSlice(alloc, int_trim);
    if (has_frac) {
        try out.append(alloc, '.');
        try out.appendSlice(alloc, frac_trim);
    }
    try out.append(alloc, 'E');
    try out.append(alloc, if (exp_neg and !std.mem.eql(u8, exp_trim, "0")) '-' else '+');
    try out.appendSlice(alloc, exp_trim);
    return try out.toOwnedSlice(alloc);
}
