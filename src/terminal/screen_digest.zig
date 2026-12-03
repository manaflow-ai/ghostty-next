//! Screen digest: identifies what a terminal's active screen shows, cell
//! by cell, independent of any color or cursor style policy.
//!
//! A cmux host and its mirrors parse the same bytes, so at the same point
//! of the byte stream both active screens hold the same cells. The host
//! sends this digest with its idle drift check (`digest`, two seconds after
//! output goes idle); the mirror computes it on its own terminal at the
//! same stream position and compares. A silent divergence (a missed frame,
//! a restore that went wrong, a reflow that differs) shows as different
//! row hashes, cursor or grid, and the mirror asks for a fresh snapshot.
//! The host's READY encoding cannot be compared for this: a mirror applies
//! its own palette, default colors and cursor defaults, so its encoding
//! never matches the host's.
//!
//! Algorithm version 1 (`version`). The digest is a header and one u64 per
//! row of the active area (the rows a full-screen program draws; not the
//! viewport, which a scroll moves):
//!
//!   - the active screen key: primary or alternate
//!   - the column and row counts of that screen
//!   - the cursor's x and y within the active area
//!   - for each active row, top to bottom, `std.hash.Wyhash` seeded with
//!     `seed` over these bytes, every integer unsigned little-endian:
//!       - flags (u8): bit 0 `Row.wrap`, bit 1 `Row.wrap_continuation`
//!       - for each of the C cells: `Cell.wide` (u8), the first codepoint
//!         (u32; 0 for an empty or background-only cell), the count of
//!         further grapheme codepoints (u16), then each of them (u32)
//!
//! The cell bytes are the same as `history_digest.zig` hashes. Styles,
//! colors, hyperlinks, protection and semantic marks are not hashed, nor is
//! the cursor's style, visibility or pending wrap: a mirror applies its own
//! color and cursor policy. Each row has its own hash, so a mismatch names
//! the rows that differ.
//!
//! This is the C API's `ghostty_terminal_screen_digest` and the embedded
//! surface's `ghostty_surface_screen_digest`; keep the header docs in sync.
const std = @import("std");
const PageList = @import("PageList.zig");
const Screen = @import("Screen.zig");
const Terminal = @import("Terminal.zig");

/// The algorithm version. Change it with any change to the hashed bytes,
/// the seed or the header.
pub const version: u32 = 1;

/// The Wyhash seed of every row hash: "cmuxscr1" read as a little-endian u64.
pub const seed: u64 = 0x3172_6373_7875_6d63;

pub const Header = struct {
    /// The active screen is the alternate screen.
    alternate: bool,
    cols: u16,
    rows: u16,
    /// The cursor within the active area.
    cursor_x: u16,
    cursor_y: u16,

    pub fn eql(self: Header, other: Header) bool {
        return std.meta.eql(self, other);
    }
};

/// The header, and whether the row hashes were written.
pub const Result = struct { Header, bool };

/// The header of the terminal's active screen.
pub fn header(t: *const Terminal) Header {
    const s: *const Screen = t.screens.active;
    return .{
        .alternate = t.screens.active_key == .alternate,
        .cols = @intCast(s.pages.cols),
        .rows = @intCast(s.pages.rows),
        .cursor_x = @intCast(s.cursor.x),
        .cursor_y = @intCast(s.cursor.y),
    };
}

/// The header of the terminal's active screen, and when `out` holds at
/// least `rows` entries, the hash of each active row in `out[0..rows]`.
/// The result's second field says whether the rows were written: false,
/// with `out` untouched, when it is too short; the caller then calls again
/// with `header.rows` entries. Reading a compressed page
/// decompresses it (the active area is never compressed).
pub fn terminal(t: *const Terminal, out: []u64) Result {
    const h = header(t);
    if (out.len < h.rows) return .{ h, false };
    rowHashes(&t.screens.active.pages, out[0..h.rows]);
    return .{ h, true };
}

/// The hash of each active row of a page list, top to bottom, into `out`
/// (exactly `list.rows` entries).
pub fn rowHashes(list: *const PageList, out: []u64) void {
    std.debug.assert(out.len == list.rows);
    var it = list.rowIterator(.right_down, .{ .active = .{} }, null);
    var i: usize = 0;
    while (it.next()) |pin| : (i += 1) {
        if (i >= out.len) break;
        out[i] = rowHash(pin);
    }
    // A short iteration cannot happen for a well-formed list; never leave
    // a row undefined.
    while (i < out.len) : (i += 1) out[i] = 0;
}

/// The hash of one row (see the file docs).
pub fn rowHash(pin: PageList.Pin) u64 {
    var hash: std.hash.Wyhash = .init(seed);
    const row = pin.rowAndCell().row;
    var flags: u8 = 0;
    if (row.wrap) flags |= 1;
    if (row.wrap_continuation) flags |= 2;
    hash.update(&.{flags});
    for (pin.cells(.all)) |*cell| {
        hash.update(&.{@backingInt(cell.wide)});
        const cp: u32 = switch (cell.content_tag) {
            .codepoint, .codepoint_grapheme => cell.content.codepoint.data,
            .bg_color_palette, .bg_color_rgb => 0,
        };
        update(&hash, u32, cp);
        const extra: []const u21 = if (cell.content_tag == .codepoint_grapheme)
            pin.grapheme(cell) orelse &.{}
        else
            &.{};
        update(&hash, u16, @intCast(extra.len));
        for (extra) |g| update(&hash, u32, g);
    }
    return hash.final();
}

fn update(hash: *std.hash.Wyhash, comptime T: type, value: T) void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    hash.update(&buf);
}

fn testTerminal(alloc: std.mem.Allocator) !Terminal {
    return try .init(std.testing.io, alloc, .{
        .cols = 20,
        .rows = 6,
        .max_scrollback_bytes = null,
    });
}

fn testFeed(t: *Terminal, bytes: []const u8) void {
    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice(bytes);
}

fn testDigest(t: *const Terminal, out: []u64) Header {
    const h, const ok = terminal(t, out);
    std.debug.assert(ok);
    return h;
}

test "screen digest: the same bytes give the same digest" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var a = try testTerminal(alloc);
    defer a.deinit(alloc);
    var b = try testTerminal(alloc);
    defer b.deinit(alloc);

    // Soft-wrapped text, a wide character, a grapheme and some scrolling.
    const bytes = "prompt $ ls -la\r\n" ++
        "0123456789abcdefghijKLMNOPQRSTUVWXYZ\r\n" ++
        "漢字 e\u{301} 👍🏽\r\n" ++
        "line 4\r\nline 5\r\nline 6\r\nline 7\r\n\x1b[3;5Hcursor";
    testFeed(&a, bytes);
    testFeed(&b, bytes);

    var ra: [6]u64 = undefined;
    var rb: [6]u64 = undefined;
    const ha = testDigest(&a, &ra);
    const hb = testDigest(&b, &rb);
    try testing.expect(ha.eql(hb));
    try testing.expectEqualSlices(u64, &ra, &rb);
    try testing.expectEqual(Header{
        .alternate = false,
        .cols = 20,
        .rows = 6,
        .cursor_x = 10,
        .cursor_y = 2,
    }, ha);

    // Rows with different text hash differently; empty rows hash alike.
    var empty = try testTerminal(alloc);
    defer empty.deinit(alloc);
    var re: [6]u64 = undefined;
    _ = testDigest(&empty, &re);
    try testing.expect(re[0] == re[5]);
    try testing.expect(ra[0] != re[0]);

    // A buffer that is too short is left alone and reports the rows.
    var short: [5]u64 = .{ 7, 7, 7, 7, 7 };
    const hs, const ok = terminal(&a, &short);
    try testing.expect(!ok);
    try testing.expectEqual(@as(u16, 6), hs.rows);
    try testing.expectEqualSlices(u64, &.{ 7, 7, 7, 7, 7 }, &short);
}

test "screen digest: a one-cell change changes exactly that row's hash" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var a = try testTerminal(alloc);
    defer a.deinit(alloc);
    var b = try testTerminal(alloc);
    defer b.deinit(alloc);
    const bytes = "one\r\ntwo\r\nthree\r\nfour\r\nfive";
    testFeed(&a, bytes);
    testFeed(&b, bytes);
    // b differs in one cell of row 2 ("three" -> "thXee"), then the cursor
    // goes back where a's is.
    testFeed(&b, "\x1b[3;3HX\x1b[5;5H");

    var ra: [6]u64 = undefined;
    var rb: [6]u64 = undefined;
    const ha = testDigest(&a, &ra);
    const hb = testDigest(&b, &rb);
    try testing.expect(ha.eql(hb));
    for (0..6) |i| {
        if (i == 2) {
            try testing.expect(ra[i] != rb[i]);
        } else {
            try testing.expectEqual(ra[i], rb[i]);
        }
    }

    // The wrap flag alone changes a row: "abc" printed to the last column
    // and wrapped versus the same cells with a hard line break.
    var w = try testTerminal(alloc);
    defer w.deinit(alloc);
    var n = try testTerminal(alloc);
    defer n.deinit(alloc);
    testFeed(&w, "aaaaaaaaaaaaaaaaaaaab");
    testFeed(&n, "aaaaaaaaaaaaaaaaaaaa\r\nb");
    var rw: [6]u64 = undefined;
    var rn: [6]u64 = undefined;
    try testing.expect(testDigest(&w, &rw).eql(testDigest(&n, &rn)));
    try testing.expect(rw[0] != rn[0]);
    try testing.expect(rw[1] != rn[1]);
    try testing.expectEqualSlices(u64, rw[2..], rn[2..]);

    // The cursor is in the header, not in the rows.
    testFeed(&b, "\x1b[1;1H");
    var rc: [6]u64 = undefined;
    const hc = testDigest(&b, &rc);
    try testing.expect(!hc.eql(hb));
    try testing.expectEqualSlices(u64, &rb, &rc);
}

test "screen digest: colors and styles do not change it" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var a = try testTerminal(alloc);
    defer a.deinit(alloc);
    var b = try testTerminal(alloc);
    defer b.deinit(alloc);
    testFeed(&a, "\x1b[31;1mred bold\x1b[m plain\r\n\x1b[44m  \x1b[m\r\n\x1b]8;;https://x\x1b\\link\x1b]8;;\x1b\\");
    testFeed(&b, "\x1b[32;3;4mred bold\x1b[m plain\r\n\x1b[41m  \x1b[m\r\nlink");
    // Cursor style and visibility are policy, not content.
    testFeed(&b, "\x1b[5 q\x1b[?25l");

    var ra: [6]u64 = undefined;
    var rb: [6]u64 = undefined;
    try testing.expect(testDigest(&a, &ra).eql(testDigest(&b, &rb)));
    try testing.expectEqualSlices(u64, &ra, &rb);
}

test "screen digest: alternate and primary screens differ" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var a = try testTerminal(alloc);
    defer a.deinit(alloc);
    testFeed(&a, "shell prompt $ ");
    var primary: [6]u64 = undefined;
    const hp = testDigest(&a, &primary);
    try testing.expect(!hp.alternate);

    // A full-screen program on the alternate screen, cursor home, nothing
    // drawn: the header says alternate even where the rows are empty.
    testFeed(&a, "\x1b[?1049h\x1b[H");
    var alt_empty: [6]u64 = undefined;
    const ha = testDigest(&a, &alt_empty);
    try testing.expect(ha.alternate);
    try testing.expect(!ha.eql(hp));
    try testing.expect(primary[0] != alt_empty[0]);

    // The same text on both screens: equal rows, different headers.
    var b = try testTerminal(alloc);
    defer b.deinit(alloc);
    testFeed(&b, "same");
    testFeed(&a, "same");
    var rb: [6]u64 = undefined;
    var ra: [6]u64 = undefined;
    const hb = testDigest(&b, &rb);
    const ha2 = testDigest(&a, &ra);
    try testing.expectEqualSlices(u64, &rb, &ra);
    try testing.expect(!hb.eql(ha2));
    try testing.expect(ha2.alternate and !hb.alternate);

    // Back on the primary screen the old digest returns.
    testFeed(&a, "\x1b[?1049l");
    var back: [6]u64 = undefined;
    try testing.expect(testDigest(&a, &back).eql(hp));
    try testing.expectEqualSlices(u64, &primary, &back);
}
