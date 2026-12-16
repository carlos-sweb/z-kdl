//! Exact KDL v2.0.0 Unicode character classification, comptime ASCII LUTs, and UTF-8 decoding.
const std = @import("std");

pub const Decoded = struct {
    cp: u21,
    len: u3,
};

/// Branchless comptime lookup table for valid ASCII identifier characters
/// (valid after `validateInput` has screened disallowed control code points).
pub const ASCII_IDENT_TABLE: [128]bool = blk: {
    var tbl: [128]bool = @splat(true);
    for (0..128) |b| {
        const cp: u21 = @intCast(b);
        if (isDisallowedCodePoint(cp) or isWhitespace(cp) or isNewline(cp)) {
            tbl[b] = false;
        }
    }
    for ([_]u8{ '(', ')', '{', '}', '[', ']', '/', '\\', '"', '#', ';', '=' }) |ch| {
        tbl[ch] = false;
    }
    break :blk tbl;
};

/// Branchless comptime lookup table for ASCII newline characters (`\n`, `\v`, `\f`, `\r`).
pub const ASCII_NEWLINE_TABLE: [128]bool = blk: {
    var tbl: [128]bool = @splat(false);
    tbl[0x0A] = true; // LF
    tbl[0x0B] = true; // VT
    tbl[0x0C] = true; // FF
    tbl[0x0D] = true; // CR
    break :blk tbl;
};

/// Decodes one UTF-8 scalar value at `input[pos..]`, rejecting invalid UTF-8
/// and UTF-16 surrogates.
pub inline fn decodeUtf8(input: []const u8, pos: usize) !Decoded {
    if (pos >= input.len) return error.UnexpectedEof;
    const b0 = input[pos];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch return error.InvalidUtf8;
    if (pos + seq_len > input.len) return error.InvalidUtf8;
    const cp = std.unicode.utf8Decode(input[pos .. pos + seq_len]) catch return error.InvalidUtf8;
    return .{ .cp = cp, .len = seq_len };
}

/// KDL v2.0.0 Disallowed Literal Code Points (disallowed anywhere except BOM at byte 0).
pub inline fn isDisallowedCodePoint(cp: u21) bool {
    return switch (cp) {
        0x0000...0x0008,
        0x000E...0x001F,
        0x007F,
        0xD800...0xDFFF,
        0x200E,
        0x200F,
        0x202A...0x202E,
        0x2066...0x2069,
        0xFEFF,
        => true,
        else => false,
    };
}

/// KDL v2.0.0 `unicode-space` (horizontal whitespace).
pub inline fn isWhitespace(cp: u21) bool {
    return switch (cp) {
        0x0009, // TAB
        0x0020, // SPACE
        0x00A0, // NBSP
        0x1680, // OGHAM SPACE MARK
        0x2000...0x200A, // EN QUAD .. HAIR SPACE
        0x202F, // NARROW NO-BREAK SPACE
        0x205F, // MEDIUM MATHEMATICAL SPACE
        0x3000, // IDEOGRAPHIC SPACE
        => true,
        else => false,
    };
}

/// KDL v2.0.0 `newline` code points (note: `\r\n` is handled as a single newline pair).
pub inline fn isNewline(cp: u21) bool {
    return switch (cp) {
        0x000A, // LF
        0x000B, // VT
        0x000C, // FF
        0x000D, // CR
        0x0085, // NEL
        0x2028, // LS
        0x2029, // PS
        => true,
        else => false,
    };
}

/// KDL v2.0.0 `identifier-char`: any allowed scalar except ws, newline, and syntax delimiters.
pub inline fn isIdentChar(cp: u21) bool {
    if (cp < 0x80) return ASCII_IDENT_TABLE[@intCast(cp)];
    if (isDisallowedCodePoint(cp) or isWhitespace(cp) or isNewline(cp)) return false;
    return true;
}

/// Lightweight check for bare identifier prefix & forbidden keywords (for callers
/// that have already verified every code point is a valid identifier character).
pub inline fn isAllowedBareIdentifierPrefixAndKeyword(s: []const u8) bool {
    if (s.len == 0) return false;
    if (s.len <= 5) {
        if (std.mem.eql(u8, s, "true") or
            std.mem.eql(u8, s, "false") or
            std.mem.eql(u8, s, "null") or
            std.mem.eql(u8, s, "inf") or
            std.mem.eql(u8, s, "-inf") or
            std.mem.eql(u8, s, "nan"))
        {
            return false;
        }
    }

    const b0 = s[0];
    if (b0 >= '0' and b0 <= '9') return false;
    if (b0 == '.' and s.len >= 2 and s[1] >= '0' and s[1] <= '9') return false;
    if ((b0 == '+' or b0 == '-') and s.len >= 2) {
        if (s[1] >= '0' and s[1] <= '9') return false;
        if (s[1] == '.' and s.len >= 3 and s[2] >= '0' and s[2] <= '9') return false;
    }
    return true;
}

/// True if `s` is a valid KDL v2.0.0 unambiguous bare identifier string.
pub fn isValidBareIdentifier(s: []const u8) bool {
    if (!isAllowedBareIdentifierPrefixAndKeyword(s)) return false;

    var pos: usize = 0;
    while (pos < s.len) {
        const b = s[pos];
        if (b < 0x80) {
            if (!ASCII_IDENT_TABLE[b]) return false;
            pos += 1;
            continue;
        }
        const d = decodeUtf8(s, pos) catch return false;
        if (!isIdentChar(d.cp)) return false;
        pos += d.len;
    }
    return true;
}
