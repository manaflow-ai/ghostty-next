//! This is the render state that is given to a renderer.

const State = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Inspector = @import("../inspector/main.zig").Inspector;
const terminalpkg = @import("../terminal/main.zig");
const inputpkg = @import("../input.zig");
const renderer = @import("../renderer.zig");
const ColorBlend = @import("ColorBlend.zig");

/// The mutex that must be held while reading any of the data in the
/// members of this state. Note that the state itself is NOT protected
/// by the mutex and is NOT thread-safe, only the members values of the
/// state (i.e. the terminal, devmode, etc. values).
mutex: *std.Io.Mutex,

/// The terminal data.
terminal: *terminalpkg.Terminal,

/// Set while the terminal is between two halves of one change that must
/// not be shown apart: a local-history snapshot restore holds frames from
/// its first swap (the READY terminal without the local history and
/// images) until its second swap or its mismatch result. Protected by
/// `mutex`.
hold_frames: bool = false,

/// Draw a reflow preview (`ReflowPreview`) while the terminal's grid,
/// locked to its owner's (`ghostty_surface_set_grid`), does not fit the
/// view: `ghostty_surface_set_reflow_preview`. Atomic: the renderer reads
/// it each frame before it takes `mutex`.
reflow_preview: std.atomic.Value(bool) = .init(false),

/// Whether terminal output must wake the renderer thread. False while the
/// surface is hidden and its scrollback-compression timer is armed: that
/// timer rechecks the terminal every 250 ms while output changes it, and a
/// hidden renderer draws nothing, so a wake per output chunk (hundreds a
/// second for a busy hidden terminal) did no work. Written by the renderer
/// thread, read by the output queue (`Termio.processOutputLocked`).
output_wakes: std.atomic.Value(bool) = .init(true),

/// Whether a wheel event is a plain viewport scroll: no mouse reporting and no
/// alternate-screen arrow-key scrolling. Published by the renderer at each
/// frame update (under the terminal lock); the main thread reads it without
/// the lock to hand a scroll to the termio thread when the lock is busy.
scroll_plain: std.atomic.Value(bool) = .init(true),

/// Output chunks that did not wake the renderer (`output_wakes` false).
output_wakes_skipped: std.atomic.Value(u64) = .init(0),

/// A person's viewport moves (`Termio.scrollViewportLocked`: the wheel, a
/// scroll handed to the termio thread, keys, the scroller) applied while
/// frames were held (`renderable` false). Before frames could draw a
/// scrolled-back viewport through a hold (`heldViewportRenderable`), each
/// of these was a scroll the screen did not show until the program ended
/// its update (cmux: terminal scroll stutters under load).
held_scrolls: std.atomic.Value(u64) = .init(0),

/// Whether a viewport wholly in scrollback draws through a program's hold
/// (`heldViewportRenderable`). On by default; an embedder's measurement
/// turns it off for an A/B (`ghostty_surface_set_held_history_render`).
held_history_render: std.atomic.Value(bool) = .init(true),

/// Bumped by every config change that sets the terminal's colors
/// (`Termio.changeConfig`): the renderer blends that change with
/// `color_transition` (`ColorBlend`). Protected by `mutex`.
color_config_epoch: u32 = 0,

/// When the last such change was made: its blend runs on this clock, so a
/// surface that draws it later (it was hidden) shows the blend where the
/// rest of the window shows it, or its end. Protected by `mutex`.
color_config_at: ?std.Io.Timestamp = null,

/// How a config color change animates
/// (`ghostty_surface_set_color_transition`); instant by default.
/// Protected by `mutex`.
color_transition: ColorBlend.Spec = .instant,

/// The embedder's link filter (`ghostty_surface_set_link_filter`), if any.
/// Protected by `mutex`.
link_filter: ?renderer.LinkFilter = null,

/// The terminal inspector, if any. This will be null while the inspector
/// is not active and will be set when it is active.
inspector: ?*Inspector = null,

/// Dead key state. This will render the current dead key preedit text
/// over the cursor. This currently only ever renders a single codepoint.
/// Preedit can in theory be multiple codepoints long but that is left as
/// a future exercise.
preedit: ?Preedit = null,

/// Mouse state. This only contains state relevant to what renderers
/// need about the mouse.
mouse: Mouse = .{},

/// The number of threads currently waiting to acquire `mutex` via
/// `lockDemand`. This is not protected by the mutex; it is read by
/// hot lock/unlock loops (the IO parse thread) in `yieldToDemand` to
/// decide whether to hand the mutex off before relocking it.
demand: std.atomic.Value(u32) = .init(0),

/// Handoff generation counter. Incremented (with a futex wake) by
/// `unlockDemand` after a demanding waiter releases the mutex, so that
/// `yieldToDemand` knows the waiter had its turn.
handoff_gen: std.atomic.Value(u32) = .init(0),

/// How long `yieldToDemand` sleeps waiting for a demanding waiter to
/// take its turn before giving up. This bounds how long the IO parse
/// thread can stall if a wake is lost or the waiter is descheduled; a
/// demanding critical section (the renderer's frame snapshot) is
/// microseconds, so one millisecond is generous.
const handoff_timeout_ns = 1 * std.time.ns_per_ms;

/// Acquire `mutex` while signaling demand for it. Use this instead of
/// locking the mutex directly on threads that must not be starved by
/// a hot lock/unlock loop (the renderer's frame snapshot). Must be
/// released with `unlockDemand`; releasing with `mutex.unlock` keeps
/// the data safe but makes parked `yieldToDemand` callers wait out
/// their full timeout.
///
/// Both `std.Thread.Mutex` and os_unfair_lock are unfair: a running
/// thread that unlocks and immediately relocks beats a sleeping
/// waiter every time, because the waiter must first be woken and
/// scheduled. Under sustained pty output the IO parse thread is
/// exactly such a loop, so without this signal the renderer can
/// starve for as long as the output lasts.
pub fn lockDemand(self: *State, io: std.Io) void {
    _ = self.demand.fetchAdd(1, .monotonic);
    self.mutex.lockUncancelable(io);
    const prev = self.demand.fetchSub(1, .monotonic);
    assert(prev > 0);
}

/// Release `mutex` acquired via `lockDemand` and notify hot loops
/// parked in `yieldToDemand` that the demanding waiter had its turn.
pub fn unlockDemand(self: *State, io: std.Io) void {
    self.mutex.unlock(io);
    _ = self.handoff_gen.fetchAdd(1, .monotonic);
    io.futexWake(u32, &self.handoff_gen.raw, 1);
}

/// Called by hot lock/unlock loops between critical sections, with
/// `mutex` NOT held: if a `lockDemand` waiter exists, sleep until it
/// has acquired and released the mutex (or the timeout passes). This
/// is the handoff that unfair mutexes never do on their own.
///
/// The orderings here are all monotonic because these atomics are a
/// scheduling heuristic, not a synchronization boundary: the mutex
/// itself orders the protected data, and the timeout bounds any
/// staleness.
pub fn yieldToDemand(self: *State, io: std.Io) void {
    if (self.demand.load(.monotonic) == 0) return;

    // Snapshot the generation before rechecking demand: if the waiter
    // acquires and releases between our check and the wait below, the
    // generation no longer matches and timedWait returns immediately.
    const gen = self.handoff_gen.load(.monotonic);
    if (self.demand.load(.monotonic) == 0) return;
    io.futexWaitTimeout(
        u32,
        &self.handoff_gen.raw,
        gen,
        .{ .duration = .{ .raw = .fromNanoseconds(handoff_timeout_ns), .clock = .awake } },
    ) catch {};
}

pub const Mouse = struct {
    /// The point on the viewport where the mouse currently is. We use
    /// viewport points to avoid the complexity of mapping the mouse to
    /// the renderer state.
    point: ?terminalpkg.point.Coordinate = null,

    /// The mods that are currently active for the last mouse event.
    /// This could really just be mods in general and we probably will
    /// move it out of mouse state at some point.
    mods: inputpkg.Mods = .{},
};

/// The pre-edit state. See Surface.preeditCallback for more information.
pub const Preedit = struct {
    /// The codepoints to render as preedit text.
    codepoints: []const Codepoint = &.{},

    /// A single codepoint to render as preedit text.
    pub const Codepoint = struct {
        codepoint: u21,
        wide: bool = false,
    };

    /// Deinit this preedit that was cre
    pub fn deinit(self: *const Preedit, alloc: Allocator) void {
        alloc.free(self.codepoints);
    }

    /// Allocate a copy of this preedit in the given allocator..
    pub fn clone(self: *const Preedit, alloc: Allocator) !Preedit {
        return .{
            .codepoints = try alloc.dupe(Codepoint, self.codepoints),
        };
    }

    /// The width in cells of all codepoints in the preedit.
    pub fn width(self: *const Preedit) usize {
        var result: usize = 0;
        for (self.codepoints) |cp| {
            result += if (cp.wide) 2 else 1;
        }

        return result;
    }

    /// Range returns the start and end x position of the preedit text
    /// along with any codepoint offset necessary to fit the preedit
    /// into the available space.
    pub fn range(
        self: *const Preedit,
        start: terminalpkg.size.CellCountInt,
        max: terminalpkg.size.CellCountInt,
    ) struct {
        start: terminalpkg.size.CellCountInt,
        end: terminalpkg.size.CellCountInt,
        cp_offset: usize,
    } {
        // If our width is greater than the number of cells we have
        // then we need to adjust our codepoint start to a point where
        // our width would be less than the number of cells we have.
        const w, const cp_offset = width: {
            // max is inclusive, so we need to add 1 to it.
            const max_width = max - start + 1;

            // Rebuild our width in reverse order. This is because we want
            // to offset by the end cells, not the start cells (if we have to).
            var w: terminalpkg.size.CellCountInt = 0;
            for (0..self.codepoints.len) |i| {
                const reverse_i = self.codepoints.len - i - 1;
                const cp = self.codepoints[reverse_i];
                w += if (cp.wide) 2 else 1;
                if (w > max_width) {
                    break :width .{ w, reverse_i };
                }
            }

            // Width fit in the max width so no offset necessary.
            break :width .{ w, 0 };
        };

        // If our preedit goes off the end of the screen, we adjust it so
        // that it shifts left.
        const end = if (w > 0) start + (w - 1) else start;
        const start_offset = if (end > max) end - max else 0;
        return .{
            .start = start -| start_offset,
            .end = end -| start_offset,
            .cp_offset = cp_offset,
        };
    }
};

const test_hangul_ga: u21 = 0xAC00; // U+AC00 HANGUL SYLLABLE GA

test "preedit range covers exact cell width" {
    const testing = std.testing;

    {
        const p: Preedit = .{
            .codepoints = &.{.{ .codepoint = 'a' }},
        };
        const range = p.range(2, 9);
        try testing.expectEqual(@as(terminalpkg.size.CellCountInt, 2), range.start);
        try testing.expectEqual(@as(terminalpkg.size.CellCountInt, 2), range.end);
        try testing.expectEqual(@as(usize, 0), range.cp_offset);
    }

    {
        const p: Preedit = .{
            .codepoints = &.{.{ .codepoint = test_hangul_ga, .wide = true }},
        };
        const range = p.range(2, 9);
        try testing.expectEqual(@as(terminalpkg.size.CellCountInt, 2), range.start);
        try testing.expectEqual(@as(terminalpkg.size.CellCountInt, 3), range.end);
        try testing.expectEqual(@as(usize, 0), range.cp_offset);
    }
}

test "preedit range shifts left at right edge" {
    const testing = std.testing;

    const p: Preedit = .{
        .codepoints = &.{.{ .codepoint = test_hangul_ga, .wide = true }},
    };
    const range = p.range(9, 9);
    try testing.expectEqual(@as(terminalpkg.size.CellCountInt, 8), range.start);
    try testing.expectEqual(@as(terminalpkg.size.CellCountInt, 9), range.end);
    try testing.expectEqual(@as(usize, 0), range.cp_offset);
}

/// Whether a renderer may build a frame from the terminal now. False
/// while the program holds frames (synchronized output, mode 2026) or
/// `hold_frames` is set; the renderer keeps showing its last frame.
/// Caller must hold `mutex`.
pub fn renderable(self: *const State) bool {
    return !self.hold_frames and !self.terminal.modes.get(.synchronized_output);
}

/// What holds frames now, if anything. Caller must hold `mutex`.
pub const Hold = enum { none, synchronized_output, hold_frames };
pub fn hold(self: *const State) Hold {
    if (self.hold_frames) return .hold_frames;
    if (self.terminal.modes.get(.synchronized_output)) return .synchronized_output;
    return .none;
}

/// Whether a frame may be drawn now although frames are held: only
/// synchronized output holds them (never `hold_frames`, a snapshot
/// restore's two halves) and the viewport is wholly in scrollback, above
/// the active area.
///
/// Synchronized output (mode 2026) lets a program change the active area
/// in steps that must not be shown apart. Scrollback rows are never
/// written in place: a row reaches history whole, when it scrolls off the
/// active area, and nothing a program sends edits it there (an erase of
/// history (CSI 3J) removes rows, and the viewport then follows the active
/// area, `PageList.fixupViewport`). So a viewport above the active area
/// shows no row of the update in progress, and a person scrolling through
/// history sees every move at once instead of only when the program ends
/// its update, at most `sync_reset_ms` later. A viewport that shows any
/// active row keeps holding: those rows may be half drawn.
/// Caller must hold `mutex`.
pub fn heldViewportRenderable(self: *const State) bool {
    if (self.hold_frames) return false;
    if (!self.terminal.modes.get(.synchronized_output)) return true;
    if (!self.held_history_render.load(.monotonic)) return false;
    return !self.terminal.screens.active.pages.viewportOverlapsActive();
}

/// Count a person's viewport move made while frames are held
/// (`held_scrolls`). Caller must hold `mutex`.
pub fn noteUserScroll(self: *State) void {
    if (!self.renderable()) _ = self.held_scrolls.fetchAdd(1, .monotonic);
}

test "heldViewportRenderable: synchronized output, viewport in history renders" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var t = try terminalpkg.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 5, .max_scrollback_bytes = null });
    defer t.deinit(alloc);
    for (0..50) |i| {
        var buf: [16]u8 = undefined;
        try t.printString(try std.fmt.bufPrint(&buf, "line {d}\n", .{i}));
    }
    var mutex: std.Io.Mutex = .init;
    var state: State = .{ .mutex = &mutex, .terminal = &t };

    // Not held: renderable either way.
    try testing.expect(state.renderable());
    try testing.expect(state.heldViewportRenderable());

    // Held by the program, viewport at the bottom: stays held.
    t.modes.set(.synchronized_output, true);
    try testing.expectEqual(Hold.synchronized_output, state.hold());
    try testing.expect(!state.renderable());
    try testing.expect(!state.heldViewportRenderable());

    // A person scrolls wholly into history while held: that renders.
    t.scrollViewport(.{ .delta = -20 });
    state.noteUserScroll();
    try testing.expectEqual(@as(u64, 1), state.held_scrolls.load(.monotonic));
    try testing.expect(!state.renderable());
    try testing.expect(state.heldViewportRenderable());

    // Tear-free: the update in progress draws (and scrolls) the active
    // area; the rows a held frame of this viewport shows do not change.
    {
        const before = try t.plainString(alloc);
        defer alloc.free(before);
        // What a program's update does to the active area: home, clear,
        // print part of a frame, scroll the screen (rows enter history
        // below the viewport's rows), clear it into scrollback.
        t.setCursorPos(1, 1);
        t.eraseDisplay(.complete, false);
        try t.printString("half drawn\nmore\n\n\n\n\n");
        t.eraseDisplay(.scroll_complete, false);
        try t.printString("next");
        const during = try t.plainString(alloc);
        defer alloc.free(during);
        try testing.expectEqualStrings(before, during);
        try testing.expect(state.heldViewportRenderable());
    }

    // The A/B switch off: the scrolled-back viewport holds too.
    state.held_history_render.store(false, .monotonic);
    try testing.expect(!state.heldViewportRenderable());
    state.held_history_render.store(true, .monotonic);

    // A viewport that still shows one active row keeps holding.
    t.scrollViewport(.{ .bottom = {} });
    t.scrollViewport(.{ .delta = -4 });
    try testing.expect(!state.heldViewportRenderable());
    t.scrollViewport(.{ .delta = -1 });
    try testing.expect(state.heldViewportRenderable());

    // hold_frames (a restore between its halves) always holds.
    state.hold_frames = true;
    try testing.expectEqual(Hold.hold_frames, state.hold());
    try testing.expect(!state.heldViewportRenderable());
}

test "heldViewportRenderable: no scrollback, top viewport overlaps active" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var t = try terminalpkg.Terminal.init(testing.io, alloc, .{ .cols = 10, .rows = 5 });
    defer t.deinit(alloc);
    try t.printString("a\nb");
    var mutex: std.Io.Mutex = .init;
    var state: State = .{ .mutex = &mutex, .terminal = &t };
    t.modes.set(.synchronized_output, true);
    t.scrollViewport(.{ .top = {} });
    try testing.expect(!state.heldViewportRenderable());
}
