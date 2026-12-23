//! Row numbers that outlive a snapshot restore (`Termio.scrollToRowLocked`).
//!
//! A scrollbar report names a row by its index and the rows dropped before
//! it (`PageList.Scrollbar`). A restore swaps in another terminal, which
//! counts every row of the old one as dropped, so the count says which
//! terminal a number was read from. The rows themselves are still there in
//! the restored terminal, but at other indexes: it can hold less history
//! until the rest arrives, and a resize reflows it. What a restore does find
//! again is the place the viewport showed (`Termio.viewport_keep`), so a
//! number from before it is followed from there: the row k rows above the
//! viewport then is k rows above that place now.
const std = @import("std");

/// Where a row number points.
pub const Place = union(enum) {
    /// It was read from the live terminal: its index and count hold.
    live,
    /// At or below the top of the active area of the terminal it is from.
    bottom,
    /// This many rows below the anchor, the row the live terminal showed
    /// first when it was restored (negative: above).
    offset: i64,
};

/// The primary screen of a terminal that a restore replaced.
pub const Terminal = struct {
    /// The rows it had dropped, all its rows, and those of its active area.
    dropped: u64,
    total: usize,
    rows: usize,
    /// The index of the row its viewport showed first.
    viewport: usize,
};

pub const PastRows = struct {
    const Entry = struct {
        terminal: Terminal,
        /// Rows from the live terminal's anchor down to `terminal.viewport`.
        from_anchor: i64 = 0,

        /// The first count of the terminal that came after it.
        fn end(self: Entry) u64 {
            return self.terminal.dropped + self.terminal.total;
        }
    };

    /// A local-history restore replaces two terminals. More than this many
    /// between a report and the scroll that uses it: the oldest are forgotten,
    /// and their numbers read as the oldest one's that is left.
    const max = 8;

    entries: [max]Entry = undefined,
    len: usize = 0,

    /// The live terminal is replaced by one with a new anchor, the row
    /// `anchor` rows below the old one. `terminal.viewport` is `from_anchor`
    /// rows below the new one.
    pub fn replace(self: *PastRows, terminal: Terminal, anchor: i64, from_anchor: i64) void {
        for (self.entries[0..self.len]) |*entry| entry.from_anchor -|= anchor;
        self.add(terminal, from_anchor);
    }

    /// The live terminal is replaced, but the anchor stays the row it was for
    /// the terminals before it: `terminal.viewport` is `from_anchor` rows
    /// below it.
    pub fn add(self: *PastRows, terminal: Terminal, from_anchor: i64) void {
        if (self.len == max) {
            std.mem.copyForwards(Entry, self.entries[0 .. max - 1], self.entries[1..]);
            self.len -= 1;
        }
        self.entries[self.len] = .{ .terminal = terminal, .from_anchor = from_anchor };
        self.len += 1;
    }

    /// The place of the row that had index `row` when `dropped` rows had been
    /// dropped. A row its terminal had dropped since: the oldest it had left.
    pub fn find(self: *const PastRows, row: u64, dropped: u64) Place {
        for (self.entries[0..self.len]) |entry| {
            if (dropped >= entry.end()) continue;
            const terminal = entry.terminal;
            const index = row -| (terminal.dropped -| dropped);
            if (index >= terminal.total - terminal.rows) return .bottom;
            return .{ .offset = @as(i64, @intCast(index)) -
                @as(i64, @intCast(terminal.viewport)) +| entry.from_anchor };
        }
        return .live;
    }
};

test "past rows: a number is followed from the row the viewport showed" {
    const testing = std.testing;
    var past: PastRows = .{};
    try testing.expectEqual(Place.live, past.find(5, 0));

    // 10 rows dropped, 100 held, 20 of them on screen; the viewport at 50.
    past.replace(.{ .dropped = 10, .total = 100, .rows = 20, .viewport = 50 }, 0, 0);
    try testing.expectEqual(Place{ .offset = 0 }, past.find(50, 10));
    try testing.expectEqual(Place{ .offset = -7 }, past.find(43, 10));
    // Read 4 drops earlier: the same row had a number 4 higher.
    try testing.expectEqual(Place{ .offset = -7 }, past.find(47, 6));
    // A row that was gone already: the oldest one held.
    try testing.expectEqual(Place{ .offset = -50 }, past.find(3, 0));
    // The active area's top and everything below.
    try testing.expectEqual(Place{ .offset = 29 }, past.find(79, 10));
    try testing.expectEqual(Place.bottom, past.find(80, 10));
    try testing.expectEqual(Place.bottom, past.find(std.math.maxInt(u64), 0));
    // The restored terminal goes on at 110.
    try testing.expectEqual(Place{ .offset = 0 }, past.find(50, 109 - 99));
    try testing.expectEqual(Place.live, past.find(5, 110));
}

test "past rows: a number is followed through several restores" {
    const testing = std.testing;
    var past: PastRows = .{};
    past.replace(.{ .dropped = 0, .total = 100, .rows = 20, .viewport = 50 }, 0, 0);
    // The person moved 8 rows up in the restored terminal before the next.
    past.replace(.{ .dropped = 100, .total = 60, .rows = 20, .viewport = 12 }, -8, 0);
    try testing.expectEqual(Place{ .offset = 8 }, past.find(50, 0));
    try testing.expectEqual(Place{ .offset = 0 }, past.find(12, 100));
    try testing.expectEqual(Place{ .offset = -2 }, past.find(10, 100));
    // One whose viewport is 5 rows below the anchor, which stays.
    past.add(.{ .dropped = 160, .total = 40, .rows = 20, .viewport = 20 }, 5);
    try testing.expectEqual(Place{ .offset = 8 }, past.find(50, 0));
    try testing.expectEqual(Place{ .offset = 4 }, past.find(19, 160));
    try testing.expectEqual(Place.live, past.find(0, 200));
    // Its history never came: it was at its first row, 30 rows below the kept
    // place, which stays the anchor for the next one.
    past.replace(.{ .dropped = 200, .total = 40, .rows = 20, .viewport = 0 }, 0, 30);
    try testing.expectEqual(Place{ .offset = 8 }, past.find(50, 0));
    try testing.expectEqual(Place{ .offset = 33 }, past.find(3, 200));
}

test "past rows: more restores than it holds forget the oldest" {
    const testing = std.testing;
    var past: PastRows = .{};
    for (0..PastRows.max + 3) |i| past.replace(.{
        .dropped = 100 * i,
        .total = 100,
        .rows = 20,
        .viewport = 50,
    }, 0, 0);
    try testing.expectEqual(PastRows.max, past.len);
    try testing.expectEqual(Place{ .offset = -1 }, past.find(49, 100 * (PastRows.max + 2)));
    try testing.expectEqual(Place.live, past.find(49, 100 * (PastRows.max + 3)));
}
