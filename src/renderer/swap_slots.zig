//! Which buffer of the swap chain the next frame is drawn into (`SwapChain`
//! in generic.zig): one the GPU does not draw into, nobody shows and nobody
//! is about to show. Only the choice is here, so it is tested without a GPU
//! or a screen.
const std = @import("std");

/// What the screen does with a buffer. The GPU's use of it is not part of
/// this: `SwapSlots` records that itself.
pub const Use = enum {
    /// Nobody shows it or will show it.
    free,
    /// On its way to the screen or still leaving it: handed over and not
    /// shown yet, or replaced and still read by the system. Drawing into it
    /// can show half a frame, so only an overdue draw may.
    busy,
    /// The picture on screen. Never drawn into.
    shown,
};

pub fn SwapSlots(comptime count: usize) type {
    return struct {
        const Self = @This();

        /// The GPU draws into the buffer (from `take` to `release`).
        drawing: [count]std.atomic.Value(bool) = @splat(.init(false)),
        /// The number of the last draw into each buffer, 0 before its first.
        drawn: [count]u64 = @splat(0),
        /// Draws so far.
        draws: u64 = 0,

        /// Takes the buffer drawn longest ago among those that can be drawn
        /// into now, or null if there is none. `overdue`: a busy buffer is
        /// taken too (the caller waited as long as it may). `uses` says what
        /// the screen does with a buffer: `fn use(self, index: usize) Use`.
        pub fn take(self: *Self, uses: anytype, overdue: bool) ?usize {
            var best: ?usize = null;
            for (0..count) |i| {
                if (self.drawing[i].load(.acquire)) continue;
                if (best) |b| if (self.drawn[b] <= self.drawn[i]) continue;
                switch (uses.use(i)) {
                    .free => {},
                    .busy => if (!overdue) continue,
                    .shown => continue,
                }
                best = i;
            }
            const i = best orelse return null;
            self.draws += 1;
            self.drawn[i] = self.draws;
            self.drawing[i].store(true, .release);
            return i;
        }

        /// The GPU is done with buffer `index`. Any thread.
        pub fn release(self: *Self, index: usize) void {
            self.drawing[index].store(false, .release);
        }
    };
}

const TestUses = struct {
    uses: [3]Use = @splat(.free),

    fn use(self: *const TestUses, index: usize) Use {
        return self.uses[index];
    }
};

test "swap slots: buffers go round, the one drawn longest ago first" {
    const testing = std.testing;
    var slots: SwapSlots(3) = .{};
    const uses: TestUses = .{};
    for ([_]usize{ 0, 1, 2, 0, 1, 2 }) |expected| {
        const i = slots.take(&uses, false).?;
        try testing.expectEqual(expected, i);
        slots.release(i);
    }
}

test "swap slots: a buffer the GPU draws into is not taken" {
    const testing = std.testing;
    var slots: SwapSlots(3) = .{};
    const uses: TestUses = .{};
    try testing.expectEqual(@as(?usize, 0), slots.take(&uses, false));
    try testing.expectEqual(@as(?usize, 1), slots.take(&uses, false));
    try testing.expectEqual(@as(?usize, 2), slots.take(&uses, false));
    // Not even by an overdue draw.
    try testing.expectEqual(@as(?usize, null), slots.take(&uses, false));
    try testing.expectEqual(@as(?usize, null), slots.take(&uses, true));
    slots.release(1);
    try testing.expectEqual(@as(?usize, 1), slots.take(&uses, false));
}

test "swap slots: the shown buffer and one on its way to the screen are skipped" {
    const testing = std.testing;
    var slots: SwapSlots(3) = .{};
    var uses: TestUses = .{};
    for (0..3) |_| slots.release(slots.take(&uses, false).?);
    // Round robin would draw into 0, then 1: the picture on screen (its frame
    // stayed there because no newer one was shown) and the next one.
    uses.uses = .{ .shown, .busy, .free };
    for (0..3) |_| {
        const i = slots.take(&uses, false).?;
        try testing.expectEqual(@as(usize, 2), i);
        slots.release(i);
    }
}

test "swap slots: with every buffer taken only an overdue draw gets one, never the shown one" {
    const testing = std.testing;
    var slots: SwapSlots(3) = .{};
    var uses: TestUses = .{};
    for (0..3) |_| slots.release(slots.take(&uses, false).?);
    uses.uses = .{ .shown, .busy, .busy };
    try testing.expectEqual(@as(?usize, null), slots.take(&uses, false));
    // The one drawn longest ago of the two.
    try testing.expectEqual(@as(?usize, 1), slots.take(&uses, true));
    try testing.expectEqual(@as(?usize, 2), slots.take(&uses, true));
    try testing.expectEqual(@as(?usize, null), slots.take(&uses, true));
}
