//! Which buffer of the swap chain the next frame is drawn into (`SwapChain`
//! in generic.zig): one the GPU does not draw into, nobody shows and nobody
//! is about to show, or, for a draw that cannot have one, the next best. Only
//! the choice is here, so it is tested without a GPU or a screen.
const std = @import("std");
const assert = @import("../quirks.zig").inlineAssert;

/// What the screen does with a buffer. The GPU's use of it is not part of
/// this: `SwapSlots` records that itself.
pub const Use = enum {
    /// Nobody shows it or will show it.
    free,
    /// The newest frame handed over and not shown yet: the main thread has to
    /// show it. While the main thread draws it cannot, and its own frame is
    /// newer, so that draw may take this buffer. Any other draw may not.
    waiting,
    /// Something still reads it: the system, for a refresh or two after the
    /// layer left it; a second layer or a screen capture, maybe for good; or
    /// it is an older frame that waits. Drawing into it can show half a frame.
    held,
    /// The layer showed it until its last change, and the screen shows it
    /// until that change gets there. The next frame that is shown frees it.
    replaced,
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

        /// Takes the buffer drawn longest ago among those of use `want` that
        /// the GPU does not draw into, or null if there is none. `uses` says
        /// what the screen does with a buffer: `fn use(self, index: usize)
        /// Use`.
        pub fn take(self: *Self, uses: anytype, want: Use) ?usize {
            assert(want != .shown);
            var best: ?usize = null;
            for (0..count) |i| {
                if (self.drawing[i].load(.acquire)) continue;
                if (best) |b| if (self.drawn[b] <= self.drawn[i]) continue;
                if (uses.use(i) == want) best = i;
            }
            const i = best orelse return null;
            self.draws += 1;
            self.drawn[i] = self.draws;
            self.drawing[i].store(true, .release);
            return i;
        }

        /// Whether a frame is on its way: the GPU draws it, or the main thread
        /// has yet to show it. It frees a buffer when it gets there.
        pub fn onItsWay(self: *const Self, uses: anytype) bool {
            for (0..count) |i| {
                if (self.drawing[i].load(.acquire) or uses.use(i) == .waiting) return true;
            }
            return false;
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
        const i = slots.take(&uses, .free).?;
        try testing.expectEqual(expected, i);
        slots.release(i);
    }
}

test "swap slots: a buffer the GPU draws into is not taken" {
    const testing = std.testing;
    var slots: SwapSlots(3) = .{};
    const uses: TestUses = .{};
    try testing.expect(!slots.onItsWay(&uses));
    try testing.expectEqual(@as(?usize, 0), slots.take(&uses, .free));
    try testing.expectEqual(@as(?usize, 1), slots.take(&uses, .free));
    try testing.expectEqual(@as(?usize, 2), slots.take(&uses, .free));
    try testing.expectEqual(@as(?usize, null), slots.take(&uses, .free));
    try testing.expect(slots.onItsWay(&uses));
    slots.release(1);
    try testing.expectEqual(@as(?usize, 1), slots.take(&uses, .free));
}

test "swap slots: only a buffer of the asked use is taken" {
    const testing = std.testing;
    var slots: SwapSlots(3) = .{};
    var uses: TestUses = .{};
    for (0..3) |_| slots.release(slots.take(&uses, .free).?);

    // Round robin would draw into 0, then 1: the picture on screen (its frame
    // stayed there because no newer one was shown) and the next one.
    uses.uses = .{ .shown, .waiting, .free };
    for (0..3) |_| {
        const i = slots.take(&uses, .free).?;
        try testing.expectEqual(@as(usize, 2), i);
        slots.release(i);
    }
    try testing.expect(slots.onItsWay(&uses));

    uses.uses = .{ .replaced, .shown, .waiting };
    try testing.expectEqual(@as(?usize, null), slots.take(&uses, .free));
    try testing.expectEqual(@as(?usize, 2), slots.take(&uses, .waiting));
    try testing.expectEqual(@as(?usize, null), slots.take(&uses, .waiting));
    slots.release(2);

    // The one drawn longest ago of two.
    uses.uses = .{ .held, .held, .shown };
    try testing.expect(!slots.onItsWay(&uses));
    try testing.expectEqual(@as(?usize, 0), slots.take(&uses, .held));
    try testing.expectEqual(@as(?usize, 1), slots.take(&uses, .held));
    try testing.expectEqual(@as(?usize, null), slots.take(&uses, .held));
}
