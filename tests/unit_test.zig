const std = @import("std");
const testing = std.testing;
const zkdl = @import("zkdl");

test "parse basic KDL v2.0.0 document and canonical stringify" {
    const alloc = testing.allocator;
    var doc = try zkdl.parse(alloc,
        \\// server config
        \\(svc)server "api" port=8080 tls=#true {
        \\    timeout 30.5
        \\    /- disabled_child
        \\    route "/health" method="GET"
        \\}
    );
    defer doc.deinit();

    try testing.expectEqual(@as(usize, 1), doc.nodes.items.len);
    const srv = doc.nodes.items[0];
    try testing.expectEqualStrings("server", srv.name);
    try testing.expectEqualStrings("svc", srv.type_annotation.?);
    try testing.expectEqual(@as(usize, 1), srv.args.items.len);
    try testing.expectEqualStrings("api", srv.args.items[0].payload.string);
    try testing.expectEqual(@as(i64, 8080), srv.getProp("port").?.payload.number.as_i64.?);
    try testing.expectEqual(true, srv.getProp("tls").?.payload.boolean);
    try testing.expectEqual(@as(usize, 2), srv.children.items.len);

    const out = try zkdl.stringify(alloc, &doc, .{});
    defer alloc.free(out);
    try testing.expectEqualStrings(
        \\(svc)server api port=8080 tls=#true {
        \\    timeout 30.5
        \\    route "/health" method=GET
        \\}
        \\
    , out);
}

test "parse numbers: hex, octal, binary, keywords, and arbitrary exponent" {
    const alloc = testing.allocator;
    var doc = try zkdl.parse(alloc, "nums 0xff 0o77 0b1010 #inf #-inf #nan #null 1.23e1000");
    defer doc.deinit();

    const n = doc.nodes.items[0];
    try testing.expectEqual(@as(usize, 8), n.args.items.len);
    try testing.expectEqualStrings("255", n.args.items[0].payload.number.canonical);
    try testing.expectEqualStrings("63", n.args.items[1].payload.number.canonical);
    try testing.expectEqualStrings("10", n.args.items[2].payload.number.canonical);
    try testing.expectEqual(zkdl.ValueKind.inf, n.args.items[3].kind());
    try testing.expectEqual(zkdl.ValueKind.neg_inf, n.args.items[4].kind());
    try testing.expectEqual(zkdl.ValueKind.nan, n.args.items[5].kind());
    try testing.expectEqual(zkdl.ValueKind.null_val, n.args.items[6].kind());
    try testing.expectEqualStrings("1.23E+1000", n.args.items[7].payload.number.canonical);
}

test "reject bare v1 keywords and disallowed control characters" {
    const alloc = testing.allocator;
    try testing.expectError(error.InvalidIdentifier, zkdl.parse(alloc, "node true"));
    try testing.expectError(error.InvalidIdentifier, zkdl.parse(alloc, "node null"));
    try testing.expectError(error.DisallowedCodePoint, zkdl.parse(alloc, "node \"\x00\""));
}

test "hardening: reject oversized radix literals, clamp stringify indent, and handle many props O(1)" {
    const alloc = testing.allocator;

    // 1. Oversized hex literal (> max_number_digits) is rejected before O(N^2) work
    var big_hex = try alloc.alloc(u8, zkdl.limits.max_number_digits + 16);
    defer alloc.free(big_hex);
    @memcpy(big_hex[0..7], "num 0x1");
    @memset(big_hex[7..], 'f');
    try testing.expectError(error.InvalidNumber, zkdl.parse(alloc, big_hex));

    // 2. Huge indent_spaces is safely clamped instead of overflowing
    var doc = try zkdl.parse(alloc, "a { b; }");
    defer doc.deinit();
    const s = try zkdl.stringify(alloc, &doc, .{ .indent_spaces = std.math.maxInt(usize) });
    defer alloc.free(s);
    try testing.expect(s.len > 0 and s.len < 256);

    // 3. Large property map O(1) insertion + last-wins
    var prop_src: std.ArrayListUnmanaged(u8) = .empty;
    defer prop_src.deinit(alloc);
    try prop_src.appendSlice(alloc, "cfg");
    for (0..1000) |idx| {
        var buf: [32]u8 = undefined;
        const kv = std.fmt.bufPrint(&buf, " k{d}={d}", .{ idx, idx }) catch unreachable;
        try prop_src.appendSlice(alloc, kv);
    }
    var pdoc = try zkdl.parse(alloc, prop_src.items);
    defer pdoc.deinit();
    try testing.expectEqual(@as(usize, 1000), pdoc.nodes.items[0].props.count());
    try testing.expectEqual(@as(i64, 999), pdoc.nodes.items[0].getProp("k999").?.payload.number.as_i64.?);
}

test "KDL v2.0.0 slashdash zero-space and non-slashdash spacing rules" {
    const alloc = testing.allocator;

    // KDL v2.0.0 official spec allows zero space before slashdash for args, props, and children
    // (see kdl-org/kdl tests: zero_space_before_slashdash_{arg,prop,children}.kdl)
    {
        var d0 = try zkdl.parse(alloc, "node \"string\"/-1/-foo=1/-{}");
        defer d0.deinit();
        try testing.expectEqual(@as(usize, 1), d0.nodes.items.len);
        try testing.expectEqualStrings("node", d0.nodes.items[0].name);
        try testing.expectEqual(@as(usize, 1), d0.nodes.items[0].args.items.len);
        try testing.expectEqualStrings("string", d0.nodes.items[0].args.items[0].payload.string);
        try testing.expectEqual(@as(usize, 0), d0.nodes.items[0].props.count());
        try testing.expectEqual(@as(usize, 0), d0.nodes.items[0].children.items.len);
    }

    // Non-slashdashed entries STILL require node-space separation
    try testing.expectError(error.UnexpectedToken, zkdl.parse(alloc, "node \"a\"\"b\""));

    // Slashdashed arg/prop WITH preceding space is allowed
    {
        var d2 = try zkdl.parse(alloc, "node /-1 /-a=1 2");
        defer d2.deinit();
        try testing.expectEqual(@as(usize, 1), d2.nodes.items.len);
        try testing.expectEqual(@as(usize, 1), d2.nodes.items[0].args.items.len);
        try testing.expectEqual(@as(i64, 2), d2.nodes.items[0].args.items[0].payload.number.as_i64.?);
    }
}

test "structured Diagnostic reports code, line, column, offset, and validate" {
    const alloc = testing.allocator;

    // 1. Valid KDL via validate & validateWithDiagnostic
    var ok_diag = zkdl.Diagnostic{ .code = .unexpected_token, .line = 9, .column = 9, .offset = 9 };
    try zkdl.validate(alloc, "server \"api\" port=8080\n");
    try zkdl.validateWithDiagnostic(alloc, "server \"api\" port=8080\n", &ok_diag);
    try testing.expectEqual(zkdl.ErrorCode.ok, ok_diag.code);
    try testing.expectEqual(@as(u32, 0), ok_diag.line);

    // 2. Bare v1 keyword on line 2 -> INVALID_IDENTIFIER with exact line & column
    const bad_kw = "ok 1\nnode true\n";
    var d1: zkdl.Diagnostic = .{};
    try testing.expectError(error.InvalidIdentifier, zkdl.parseWithDiagnostic(alloc, bad_kw, &d1));
    try testing.expectEqual(zkdl.ErrorCode.invalid_identifier, d1.code);
    try testing.expectEqualStrings("INVALID_IDENTIFIER", d1.code.name());
    try testing.expectEqual(@as(u32, 2), d1.line);
    try testing.expect(d1.column >= 6);
    try testing.expect(d1.offset >= 10);

    var msg_buf: [256]u8 = undefined;
    const msg = d1.formatMessage(&msg_buf);
    try testing.expect(std.mem.indexOf(u8, msg, "KDL [INVALID_IDENTIFIER] at 2:") != null);

    // 3. Disallowed control character on line 2 -> DISALLOWED_CODE_POINT with exact offset
    const bad_cp = "ok 1\nnode \"\x00\"\n";
    var d2: zkdl.Diagnostic = .{};
    try testing.expectError(error.DisallowedCodePoint, zkdl.validateWithDiagnostic(alloc, bad_cp, &d2));
    try testing.expectEqual(zkdl.ErrorCode.disallowed_code_point, d2.code);
    try testing.expectEqual(@as(u32, 2), d2.line);
    try testing.expectEqual(@as(u32, 7), d2.column);
    try testing.expectEqual(@as(usize, 11), d2.offset);

    // 4. Unclosed children block -> UNCLOSED_BLOCK
    const bad_blk = "parent {\n    child 1\n";
    var d3: zkdl.Diagnostic = .{};
    try testing.expectError(error.UnclosedBlock, zkdl.parseWithDiagnostic(alloc, bad_blk, &d3));
    try testing.expectEqual(zkdl.ErrorCode.unclosed_block, d3.code);
    try testing.expectEqual(@as(u32, 3), d3.line);
}
