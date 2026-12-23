//! A wrapper around a CALayer with a utility method
//! for settings its `contents` to an IOSurface.
const IOSurfaceLayer = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("objc");
const macos = @import("macos");
const apprt = @import("../../apprt.zig");

const IOSurface = macos.iosurface.IOSurface;

const log = std.log.scoped(.IOSurfaceLayer);

/// We subclass CALayer with a custom display handler, we only need
/// to make the subclass once, and then we can use it as a singleton.
var Subclass: ?objc.Class = null;

/// The underlying CALayer
layer: objc.Object,

pub fn init() !IOSurfaceLayer {
    // The layer returned by `[CALayer layer]` is autoreleased, which means
    // that at the end of the current autorelease pool it will be deallocated
    // if it isn't retained, so we retain it here manually an extra time.
    const layer = (try getSubclass()).msgSend(
        objc.Object,
        objc.sel("layer"),
        .{},
    ).retain();
    errdefer layer.release();

    // The layer gravity is set to top-left so that the contents aren't
    // stretched during resize operations before a new frame has been drawn.
    layer.setProperty("contentsGravity", macos.animation.kCAGravityTopLeft);

    layer.setInstanceVariable("display_cb", .{ .value = null });
    layer.setInstanceVariable("display_ctx", .{ .value = null });
    layer.setInstanceVariable("host_size", .{ .value = null });
    layer.setInstanceVariable("present_seq", .{ .value = null });
    layer.setInstanceVariable("embedder_presents", .{ .value = null });
    layer.setInstanceVariable("main_pending", .{ .value = null });
    layer.setInstanceVariable("present_cb", .{ .value = null });
    layer.setInstanceVariable("present_ctx", .{ .value = null });
    layer.setInstanceVariable("shown", .{ .value = null });
    layer.setInstanceVariable("shown_before", .{ .value = null });
    layer.setInstanceVariable("handed", .{ .value = null });

    return .{ .layer = layer };
}

pub fn release(self: *IOSurfaceLayer) void {
    // The layer may be retained by the view after we release our reference.
    // Clear the callback first so that a later display pass can't access the
    // renderer that owned this wrapper after it has been freed.
    self.setDisplayCallback(null, null);
    self.layer.release();
}

/// Detach this layer from its host (the embedder's view layer) if its
/// display callback still belongs to `display_cb`/`display_ctx`: clear
/// the callback, the contents, and remove it from its superlayer. Runs
/// synchronously on the main queue, because Core Animation calls the
/// display callback from main thread transactions while the renderer is
/// being destroyed.
pub fn detachFromHostIfDisplayCallbackOwned(
    self: *IOSurfaceLayer,
    display_cb: DisplayCallback,
    display_ctx: ?*anyopaque,
) void {
    var block = DetachFromHostBlock.init(.{
        .layer = self.layer.value,
        .display_cb = @ptrCast(@constCast(display_cb)),
        .display_ctx = display_ctx,
    }, &detachFromHostCallback);

    const NSThread = objc.getClass("NSThread").?;
    if (NSThread.msgSend(bool, "isMainThread", .{})) {
        detachFromHostCallback(&block);
    } else {
        macos.dispatch.dispatch_sync(
            @ptrCast(macos.dispatch.queue.getMain()),
            @ptrCast(&block),
        );
    }
}

/// Installs the embedder's present callback (`ghostty_surface_set_present_callback`), or with null removes it: each
/// frame that becomes the layer's contents is reported on the thread that sets them. Written under the Core
/// Animation lock, which every present holds when it reads the callback. Main thread.
pub fn setPresentCallback(self: *IOSurfaceLayer, cb: ?apprt.PresentCallback, ctx: ?*anyopaque) void {
    const CATransaction = objc.getClass("CATransaction").?;
    CATransaction.msgSend(void, objc.sel("lock"), .{});
    defer CATransaction.msgSend(void, objc.sel("unlock"), .{});
    setPacked(self.layer, "present_cb", if (cb) |f| @intFromPtr(f) else 0);
    setPacked(self.layer, "present_ctx", @intFromPtr(ctx));
}

/// Stores `value`, a pointer value or a number, in an object-typed ivar, shifted left by 3 like `setHostSize`: the
/// ivar then holds an 8-aligned value whatever the alignment of `value` (a C function pointer is 4-aligned on arm64),
/// so safe builds' alignment checks pass. Never retained or released (no ARC layout on this class).
fn setPacked(layer: objc.Object, comptime name: [:0]const u8, value: usize) void {
    layer.setInstanceVariable(name, .{ .value = @ptrFromInt(value << 3) });
}

/// The value `setPacked` stored.
fn getPacked(layer: objc.Object, comptime name: [:0]const u8) usize {
    return @intFromPtr(layer.getInstanceVariable(name).value) >> 3;
}

extern "c" fn mach_absolute_time() u64;

/// The atomic word behind the ivar `name`: the address of a surface, never
/// read through and never retained. The ivar goes with the layer, so a
/// main-queue block that outlives the renderer still writes it safely.
fn shownRecord(layer: objc.Object, name: [:0]const u8) *std.atomic.Value(usize) {
    const ivar = objc.c.class_getInstanceVariable(objc.c.object_getClass(layer.value), name);
    const offset: usize = @intCast(objc.c.ivar_getOffset(ivar));
    return @ptrFromInt(@intFromPtr(layer.value) + offset);
}

/// Makes `surface` the layer's contents and records it, with the one it
/// replaces, for `showing`. Every change of the contents goes through here.
/// Call under the Core Animation lock.
fn setContents(layer: objc.Object, surface: ?*IOSurface) void {
    const shown = shownRecord(layer, "shown");
    const next = @intFromPtr(surface);
    const was = shown.load(.monotonic);
    if (was != next) {
        // First the replaced one: `showing` reads them the other way round,
        // so it always finds a surface that is still on its way out.
        shownRecord(layer, "shown_before").store(was, .monotonic);
        shown.store(next, .release);
    }
    // After `shown`, for the same reason: `handedOver` is read before
    // `showing`. A newer frame that was handed over meanwhile stays.
    if (next != 0) _ = shownRecord(layer, "handed").cmpxchgStrong(next, 0, .release, .monotonic);
    layer.setProperty("contents", @as(?*anyopaque, @ptrCast(surface)));
}

/// Whether `surface` is the layer's contents now, was until the last change
/// (the screen can show it until that change is committed and drawn), or
/// neither. Any thread that keeps the layer alive; takes no lock, because
/// the main thread can hold the Core Animation lock while it waits for the
/// renderer's draw lock.
pub fn showing(self: *const IOSurfaceLayer, surface: *const IOSurface) enum { now, before, no } {
    const address = @intFromPtr(surface);
    if (shownRecord(self.layer, "shown").load(.acquire) == address) return .now;
    if (shownRecord(self.layer, "shown_before").load(.monotonic) == address) return .before;
    return .no;
}

/// Records `surface` as the newest frame that is handed over: whoever shows
/// it (`setContents`) clears the record. Call before the surface is marked in
/// use (`IOSurface.retainInUse`): a dropped frame loses that mark, not this.
pub fn handOver(self: *const IOSurfaceLayer, surface: *const IOSurface) void {
    shownRecord(self.layer, "handed").store(@intFromPtr(surface), .release);
}

/// Whether `surface` is the newest frame handed over (`handOver`) and not
/// shown since. Read it before `showing`, which then has the frame if it was
/// shown between the two. Any thread that keeps the layer alive; no lock.
pub fn handedOver(self: *const IOSurfaceLayer, surface: *const IOSurface) bool {
    return shownRecord(self.layer, "handed").load(.acquire) == @intFromPtr(surface);
}

/// One frame that became the layer's contents, for the embedder's present callback (`setPresentCallback`). Read
/// under the Core Animation lock just before the contents change (`presentReportLocked`), called after the lock is
/// released (`call`): the callback never runs under the lock.
const PresentReport = struct {
    cb: apprt.PresentCallback,
    ctx: ?*anyopaque,
    present: apprt.Present,

    /// Reports the frame, stamped now.
    fn call(self: *PresentReport) void {
        self.present.host_time = mach_absolute_time();
        self.cb(self.ctx, &self.present);
    }
};

/// The report of `surface` (present sequence `seq`, 0 for a main-thread draw) becoming the layer's contents, or null
/// without a callback. Call under the Core Animation lock, before the contents change: the reason compares the
/// frame with the one the layer shows now.
fn presentReportLocked(layer: objc.Object, surface: *IOSurface, seq: u64) ?PresentReport {
    const cb_value = getPacked(layer, "present_cb");
    if (cb_value == 0) return null;
    const width = surface.getWidth();
    const height = surface.getHeight();
    const reason: apprt.PresentReason = if (layer.getProperty(?*anyopaque, "contents")) |shown| reason: {
        const shown_surface: *IOSurface = @ptrCast(shown);
        break :reason if (shown_surface.getWidth() == width and shown_surface.getHeight() == height) .content else .resize;
    } else .resize;
    return .{
        .cb = @ptrFromInt(cb_value),
        .ctx = @ptrFromInt(getPacked(layer, "present_ctx")),
        .present = .{
            .width_px = @intCast(width),
            .height_px = @intCast(height),
            .reason = reason,
            .seq = seq,
            .host_time = 0,
        },
    };
}

/// Records the host-set target size (`Metal.setHostDrawableSize`, packed
/// width << 32 | height; 0 when the target follows the bounds), which
/// `setSurfaceCallback` checks frames against. Main thread.
pub fn setHostSize(self: *IOSurfaceLayer, value: u64) void {
    // Stored shifted left by 3 so the object-typed ivar holds an 8-aligned
    // pointer value (safe builds check the alignment of @ptrFromInt). The
    // ivar is never retained or released (no ARC layout on this class).
    const stored: usize = @intCast(value << 3);
    self.layer.setInstanceVariable("host_size", .{ .value = @ptrFromInt(stored) });
}

/// The value `setHostSize` stored.
fn hostSize(layer: objc.Object) u64 {
    return @as(u64, @intFromPtr(layer.getInstanceVariable("host_size").value)) >> 3;
}

/// Records whether the embedder presents the frames of a new host size
/// (`Metal.setEmbedderPresents`, ghostty_surface_set_host_present), which
/// `setSurfaceCallback` checks frames against. Main thread.
pub fn setEmbedderPresents(self: *IOSurfaceLayer, enabled: bool) void {
    // Stored like `setHostSize`: an 8-aligned value in an object-typed ivar,
    // never retained or released.
    const stored: usize = @as(usize, @intFromBool(enabled)) << 3;
    const CATransaction = objc.getClass("CATransaction").?;
    CATransaction.msgSend(void, objc.sel("lock"), .{});
    defer CATransaction.msgSend(void, objc.sel("unlock"), .{});
    self.layer.setInstanceVariable("embedder_presents", .{ .value = @ptrFromInt(stored) });
    // The mode starts closed: a change the main thread made before it may
    // still be in its open transaction. Leaving it, nothing is pending.
    setMainPending(self.layer, enabled);
}

/// Whether showing `surface` changes the size of the frame the layer shows
/// (or shows a first frame): only such a change can leave the view's bounds
/// behind. Call under the Core Animation lock.
fn changesShownSize(layer: objc.Object, surface: *IOSurface) bool {
    const shown = layer.getProperty(?*anyopaque, "contents") orelse return true;
    const shown_surface: *IOSurface = @ptrCast(shown);
    return shown_surface.getWidth() != surface.getWidth() or shown_surface.getHeight() != surface.getHeight();
}

/// The value `setEmbedderPresents` stored.
fn embedderPresents(layer: objc.Object) bool {
    return @intFromPtr(layer.getInstanceVariable("embedder_presents").value) != 0;
}

/// The pixel size of the frame the layer shows, or null while it shows
/// none. Read under the Core Animation lock: a frame presented off the main
/// thread (`setSurfaceOffMain`) can replace the shown one.
pub fn shownSize(self: *IOSurfaceLayer) ?struct { width: usize, height: usize } {
    const CATransaction = objc.getClass("CATransaction").?;
    CATransaction.msgSend(void, objc.sel("lock"), .{});
    defer CATransaction.msgSend(void, objc.sel("unlock"), .{});
    const shown = self.layer.getProperty(?*anyopaque, "contents") orelse return null;
    const surface: *IOSurface = @ptrCast(shown);
    return .{ .width = surface.getWidth(), .height = surface.getHeight() };
}

/// Shows `surface`, the frame of present sequence `seq`, in the caller's
/// Core Animation transaction (the embedder's, which gives the view its new
/// bounds), unless the layer shows a newer frame (`setSurface`,
/// `setSurfaceOffMain`). Returns whether it did. Main thread.
pub fn setSurfacePresented(self: *IOSurfaceLayer, surface: *IOSurface, seq: u64) bool {
    const CATransaction = objc.getClass("CATransaction").?;
    CATransaction.msgSend(void, objc.sel("lock"), .{});
    if (seq <= presentSeq(self.layer)) {
        CATransaction.msgSend(void, objc.sel("unlock"), .{});
        return false;
    }
    setPresentSeq(self.layer, seq);
    setMainPending(self.layer, true);
    var report = presentReportLocked(self.layer, surface, seq);
    setContents(self.layer, surface);
    CATransaction.msgSend(void, objc.sel("unlock"), .{});
    if (report) |*r| r.call();
    return true;
}

/// The embedder committed the transaction of its last present or bounds change
/// (`ghostty_surface_host_frame_committed`): frames at the shown size go to the
/// screen off the main thread again. Main thread.
pub fn setEmbedderCommitted(self: *IOSurfaceLayer) void {
    const CATransaction = objc.getClass("CATransaction").?;
    CATransaction.msgSend(void, objc.sel("lock"), .{});
    defer CATransaction.msgSend(void, objc.sel("unlock"), .{});
    setMainPending(self.layer, false);
}

/// Whether, while the embedder presents host sizes, the main thread changed
/// the layer's contents in a transaction the embedder has not reported
/// committed (`setEmbedderCommitted`). Ghostty cannot see the main thread's
/// commit: until the embedder reports it, a frame committed off the main
/// thread in its own transaction could reach the screen ahead of the view's
/// new bounds, so frames go through main. Read and written under the Core
/// Animation lock.
fn mainPending(layer: objc.Object) bool {
    return @intFromPtr(layer.getInstanceVariable("main_pending").value) != 0;
}

fn setMainPending(layer: objc.Object, pending: bool) void {
    // Stored like `setHostSize`: an 8-aligned value in an object-typed ivar, never retained.
    const stored: usize = @as(usize, @intFromBool(pending)) << 3;
    layer.setInstanceVariable("main_pending", .{ .value = @ptrFromInt(stored) });
}

/// Sets the layer's `contents` to the provided IOSurface.
///
/// Makes sure to do so on the main thread to avoid visual artifacts.
pub inline fn setSurface(self: *IOSurfaceLayer, surface: *IOSurface, seq: u64) !void {
    // We retain the surface to make sure it's not GC'd
    // before we can set it as the contents of the layer.
    // It stays marked in use until then, so the renderer
    // draws no other frame into it (`Metal.targetUse`).
    //
    // We release in the callback after setting the contents.
    surface.retainInUse();
    // NOTE: Since `self.layer` is passed as an `objc.c.id`, it's
    //       automatically retained when the block is copied, so we
    //       don't need to retain it ourselves like with the surface.

    var block = SetSurfaceBlock.init(.{
        .layer = self.layer.value,
        .surface = surface,
        .seq = seq,
    }, &setSurfaceCallback);

    // We check if we're on the main thread and run the block directly if so.
    const NSThread = objc.getClass("NSThread").?;
    if (NSThread.msgSend(bool, "isMainThread", .{})) {
        setSurfaceCallback(&block);
    } else {
        // NOTE: The block will be copied when we pass it to dispatch_async,
        //       and then automatically be deallocated by the objc runtime
        //       once it's executed.

        macos.dispatch.dispatch_async(
            @ptrCast(macos.dispatch.queue.getMain()),
            @ptrCast(&block),
        );
    }
}

/// Sets the layer's `contents` to the provided IOSurface.
///
/// Does not ensure this happens on the main thread.
pub inline fn setSurfaceSync(self: *IOSurfaceLayer, surface: *IOSurface) void {
    self.setSurfaceDrawn(surface, 0);
}

/// `setSurfaceSync` for the frame of present sequence `seq` that the main
/// thread just drew (0: no number). A frame that completed before it and
/// still waits for its main-queue block is older, and may have been drawn
/// over by this one: its block shows nothing (`showLocked`).
pub fn setSurfaceDrawn(self: *IOSurfaceLayer, surface: *IOSurface, seq: u64) void {
    // Main thread (a display pass, ghostty_surface_draw): with the embedder
    // presenting host sizes, a new size goes with main's commit, so frames go
    // through main until the embedder reports it. The present callback's
    // report is read under the lock too (an off-main present can change the
    // shown frame).
    const CATransaction = objc.getClass("CATransaction").?;
    CATransaction.msgSend(void, objc.sel("lock"), .{});
    if (embedderPresents(self.layer) and changesShownSize(self.layer, surface)) setMainPending(self.layer, true);
    if (seq > presentSeq(self.layer)) setPresentSeq(self.layer, seq);
    var report = presentReportLocked(self.layer, surface, 0);
    setContents(self.layer, surface);
    CATransaction.msgSend(void, objc.sel("unlock"), .{});
    if (report) |*r| r.call();
}

const SetSurfaceBlock = objc.Block(struct {
    layer: objc.c.id,
    surface: *IOSurface,
    seq: u64,
}, .{}, void);

/// Presents `surface`, a frame that changes only content, from the calling
/// (GPU completion) thread in its own Core Animation transaction, without the
/// main thread: a terminal echo reaches the screen while main is busy. Only
/// when the frame has the host size (`setHostSize`, nonzero) and the layer
/// already shows a frame of that size, so no geometry change of the main
/// thread is pending for it, and only if no newer frame was presented
/// (`seq`). Returns false, and changes nothing, otherwise: the caller then
/// presents it through the main thread (`setSurface`).
pub fn setSurfaceOffMain(self: *IOSurfaceLayer, surface: *IOSurface, seq: u64) bool {
    const width = surface.getWidth();
    const height = surface.getHeight();
    const host = hostSize(self.layer);
    if (host == 0 or (host >> 32) != width or (host & 0xffff_ffff) != height) return false;
    const CATransaction = objc.getClass("CATransaction").?;
    // The Core Animation lock orders this against `setSurfaceCallback` on main.
    CATransaction.msgSend(void, objc.sel("lock"), .{});
    switch (offMainDecisionLocked(self.layer, width, height, seq)) {
        // A transaction begins only for a frame shown here: a frame that goes through main, or an older one, commits
        // nothing on this thread (cmux S4 profile 4b41c42c: while the embedder presents host sizes every frame of a
        // new size goes through main, and each one's empty transaction cost a commit on the GPU completion thread
        // against main's own).
        .through_main => {
            CATransaction.msgSend(void, objc.sel("unlock"), .{});
            return false;
        },
        .superseded => {
            CATransaction.msgSend(void, objc.sel("unlock"), .{});
            return true;
        },
        .show => {},
    }
    // Invariant: no thread commits a Core Animation transaction (or flushes) while it holds [CATransaction lock]. A
    // commit waits for locks another thread's commit holds while that commit's work takes [CATransaction lock]
    // (cmux S4 films, 2026-11-03: main in commit_transaction, this thread in an embedder-mode present that
    // committed under the lock). The transaction begins under the lock (a begin takes no other lock and commits
    // nothing), the frame becomes its contents, and it commits after the unlock.
    CATransaction.msgSend(void, objc.sel("begin"), .{});
    setPresentSeq(self.layer, seq);
    var report = presentReportLocked(self.layer, surface, seq);
    setContents(self.layer, surface);
    CATransaction.msgSend(void, objc.sel("unlock"), .{});
    CATransaction.msgSend(void, objc.sel("commit"), .{});
    // After the commit: the frame is on its way to the screen.
    if (report) |*r| r.call();
    return true;
}

/// What `setSurfaceOffMain` does with a frame of `width` x `height`, present sequence `seq`, at the host size.
const OffMainDecision = enum { show, through_main, superseded };

/// The off-main checks, read-only: the layer shows a frame of this size (else the size change goes through main),
/// no newer frame was presented, and no main-thread change waits for the embedder's commit. Call under the Core
/// Animation lock.
fn offMainDecisionLocked(layer: objc.Object, width: usize, height: usize, seq: u64) OffMainDecision {
    const shown = layer.getProperty(?*anyopaque, "contents") orelse return .through_main;
    const shown_surface: *IOSurface = @ptrCast(shown);
    if (shown_surface.getWidth() != width or shown_surface.getHeight() != height) return .through_main;
    if (seq <= presentSeq(layer)) return .superseded;
    // The embedder presents host sizes and the main thread changed the shown size in a transaction the embedder
    // has not reported committed: a transaction committed here could reach the screen ahead of the view's new
    // bounds. The frame goes through main (`setSurface`), after that commit.
    if (embedderPresents(layer) and mainPending(layer)) return .through_main;
    return .show;
}

/// While the embedder presents host sizes (`setEmbedderPresents`): whether
/// the layer cannot show `surface`, a frame of the host size, in its bounds
/// now, so `setSurfaceCallback` would drop it and the embedder presents it
/// with its bounds (`Metal.hostFrame`). True when the layer shows a frame of
/// another size and its bounds do not have this frame's size. False for a
/// first frame (nothing shown), a frame at the shown size (it waits for the
/// embedder's commit, through main) and bounds the embedder already set (it
/// presents itself through main). Call under the Core Animation lock, which
/// orders it against main's changes (`Metal.embedderShowsKeptFrame`).
pub fn embedderShowsFrameLocked(self: *IOSurfaceLayer, surface: *IOSurface) bool {
    return embedderDrops(self.layer, surface);
}

/// The one rule of `setSurfaceCallback` and `embedderShowsFrameLocked`: with
/// the embedder presenting host sizes, whether the main-thread present must
/// not show `surface` now, because the layer shows a frame of another size
/// and its bounds do not have `surface`'s size (the embedder shows it with its
/// bounds). A first frame (nothing shown), a frame at the shown size and a
/// frame for bounds the embedder already set are shown. Call under the Core
/// Animation lock.
fn embedderDrops(layer: objc.Object, surface: *IOSurface) bool {
    if (!embedderPresents(layer)) return false;
    const shown = layer.getProperty(?*anyopaque, "contents") orelse return false;
    const shown_surface: *IOSurface = @ptrCast(shown);
    if (shown_surface.getWidth() == surface.getWidth() and
        shown_surface.getHeight() == surface.getHeight()) return false;
    const bounds = layer.getProperty(macos.graphics.Rect, "bounds");
    const scale = layer.getProperty(f64, "contentsScale");
    const width: usize = @intFromFloat(bounds.size.width * scale);
    const height: usize = @intFromFloat(bounds.size.height * scale);
    return width != surface.getWidth() or height != surface.getHeight();
}

/// The sequence number of the newest frame presented (`setSurface`,
/// `setSurfaceOffMain`). Read and written under the Core Animation lock.
fn presentSeq(layer: objc.Object) u64 {
    return @as(u64, @intFromPtr(layer.getInstanceVariable("present_seq").value)) >> 3;
}

fn setPresentSeq(layer: objc.Object, seq: u64) void {
    // Shifted like `setHostSize`: the object-typed ivar holds an 8-aligned value, never retained.
    const stored: usize = @intCast(seq << 3);
    layer.setInstanceVariable("present_seq", .{ .value = @ptrFromInt(stored) });
}

const DetachFromHostBlock = objc.Block(struct {
    layer: objc.c.id,
    display_cb: ?*anyopaque,
    display_ctx: ?*anyopaque,
}, .{}, void);

fn detachFromHostCallback(
    block: *const DetachFromHostBlock.Context,
) callconv(.c) void {
    const layer = objc.Object.fromId(block.layer);

    // Ownership guard: a layer rebound to another renderer stays as it is.
    const cur_cb: ?*anyopaque = @ptrCast(layer.getInstanceVariable("display_cb").value);
    const cur_ctx: ?*anyopaque = @ptrCast(layer.getInstanceVariable("display_ctx").value);
    if (cur_cb != block.display_cb or cur_ctx != block.display_ctx) return;

    layer.setInstanceVariable("display_cb", .{ .value = null });
    layer.setInstanceVariable("display_ctx", .{ .value = null });
    setContents(layer, null);
    layer.msgSend(void, objc.sel("removeFromSuperlayer"), .{});
}

fn setSurfaceCallback(
    block: *const SetSurfaceBlock.Context,
) callconv(.c) void {
    const layer = objc.Object.fromId(block.layer);
    const surface: *IOSurface = block.surface;

    // See explanation of why we retain and release in `setSurface`.
    defer surface.releaseInUse();

    // We check to see if the surface is the appropriate size for
    // the layer, if it's not then we discard it. This is because
    // asynchronously drawn frames can sometimes finish just after
    // a synchronously drawn frame during a resize, and if we don't
    // discard the improperly sized surface it creates jank.
    // A host-sized layer expects the host's size, not its bounds (which
    // move ahead of it during a drag).
    const host = hostSize(layer);
    const bounds = layer.getProperty(macos.graphics.Rect, "bounds");
    const scale = layer.getProperty(f64, "contentsScale");
    const width: usize = if (host != 0) @intCast(host >> 32) else @intFromFloat(bounds.size.width * scale);
    const height: usize = if (host != 0) @intCast(host & 0xffff_ffff) else @intFromFloat(bounds.size.height * scale);
    if (width != surface.getWidth() or height != surface.getHeight()) {
        log.debug(
            "setSurfaceCallback(): surface is wrong size for layer, discarding. surface = {d}x{d}, layer = {d}x{d}",
            .{ surface.getWidth(), surface.getHeight(), width, height },
        );
        return;
    }

    // A newer frame went to the screen off the main thread meanwhile
    // (`setSurfaceOffMain`): this older one must not replace it.
    const CATransaction = objc.getClass("CATransaction").?;
    CATransaction.msgSend(void, objc.sel("lock"), .{});
    var report = showLocked(layer, surface, block.seq);
    CATransaction.msgSend(void, objc.sel("unlock"), .{});
    // Outside the lock: the callback never runs under it.
    if (report) |*r| r.call();
}

/// The part of `setSurfaceCallback` under the Core Animation lock: shows `surface` (frame `seq`) unless a newer frame
/// or the embedder's rule keeps the shown one. Returns the present callback's report of a frame it showed.
fn showLocked(layer: objc.Object, surface: *IOSurface, seq: u64) ?PresentReport {
    if (seq != 0 and seq <= presentSeq(layer)) return null;

    // An embedder that presents host sizes shows a frame of another size
    // than the shown one itself, in the transaction that gives the view its
    // bounds (`Metal.hostFrame`): such a frame shows here only if the bounds
    // already have its size (the embedder set them without a present), so a
    // commit never carries new pixels in the old bounds. A first frame
    // (nothing shown) presents itself.
    if (embedderDrops(layer, surface)) return null;

    if (seq != 0) setPresentSeq(layer, seq);
    if (embedderPresents(layer) and changesShownSize(layer, surface)) setMainPending(layer, true);
    const report = presentReportLocked(layer, surface, seq);
    setContents(layer, surface);
    return report;
}

pub const DisplayCallback = ?*align(8) const fn (?*anyopaque) void;

pub fn setDisplayCallback(
    self: *IOSurfaceLayer,
    display_cb: DisplayCallback,
    display_ctx: ?*anyopaque,
) void {
    self.layer.setInstanceVariable(
        "display_cb",
        objc.Object.fromId(@constCast(display_cb)),
    );
    self.layer.setInstanceVariable(
        "display_ctx",
        objc.Object.fromId(display_ctx),
    );
}

fn getSubclass() error{ObjCFailed}!objc.Class {
    if (Subclass) |c| return c;

    const CALayer =
        objc.getClass("CALayer") orelse return error.ObjCFailed;

    var subclass =
        objc.allocateClassPair(CALayer, "IOSurfaceLayer") orelse return error.ObjCFailed;
    errdefer objc.disposeClassPair(subclass);

    if (!subclass.addIvar("display_cb")) return error.ObjCFailed;
    if (!subclass.addIvar("display_ctx")) return error.ObjCFailed;
    if (!subclass.addIvar("host_size")) return error.ObjCFailed;
    if (!subclass.addIvar("present_seq")) return error.ObjCFailed;
    if (!subclass.addIvar("embedder_presents")) return error.ObjCFailed;
    if (!subclass.addIvar("main_pending")) return error.ObjCFailed;
    if (!subclass.addIvar("present_cb")) return error.ObjCFailed;
    if (!subclass.addIvar("present_ctx")) return error.ObjCFailed;
    if (!subclass.addIvar("shown")) return error.ObjCFailed;
    if (!subclass.addIvar("shown_before")) return error.ObjCFailed;
    if (!subclass.addIvar("handed")) return error.ObjCFailed;

    subclass.replaceMethod("display", struct {
        fn display(target: objc.c.id, sel: objc.c.SEL) callconv(.c) void {
            _ = sel;
            const self = objc.Object.fromId(target);
            const display_cb: DisplayCallback = @ptrFromInt(@intFromPtr(
                self.getInstanceVariable("display_cb").value,
            ));
            if (display_cb) |cb| cb(
                @ptrCast(self.getInstanceVariable("display_ctx").value),
            );
        }
    }.display);

    // Disable all animations for this layer by returning null for all actions.
    subclass.replaceMethod("actionForKey:", struct {
        fn actionForKey(
            target: objc.c.id,
            sel: objc.c.SEL,
            key: objc.c.id,
        ) callconv(.c) objc.c.id {
            _ = target;
            _ = sel;
            _ = key;
            return objc.getClass("NSNull").?.msgSend(objc.c.id, "null", .{});
        }
    }.actionForKey);

    objc.registerClassPair(subclass);

    Subclass = subclass;

    return subclass;
}

fn testSurface(width: c_int, height: c_int) !*IOSurface {
    return try IOSurface.init(.{
        .width = width,
        .height = height,
        .pixel_format = .@"32BGRA",
        .bytes_per_element = 4,
        .colorspace = null,
    });
}

/// The width of the frame the layer shows; null while it shows none.
fn testShownWidth(self: *const IOSurfaceLayer) ?usize {
    const shown = self.layer.getProperty(?*anyopaque, "contents") orelse return null;
    const surface: *IOSurface = @ptrCast(shown);
    return surface.getWidth();
}

fn testIsMainThread() bool {
    return objc.getClass("NSThread").?.msgSend(bool, "isMainThread", .{});
}

test "host present: a frame of a new host size on main keeps the shown frame while the embedder presents sizes" {
    const testing = std.testing;
    // setSurface runs the main-thread present at once only on the main thread.
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();

    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    layer.setSurfaceSync(shown);
    layer.setHostSize((120 << 32) | 60);
    layer.setEmbedderPresents(true);

    // A frame of the new size that reached the main thread (queued before the
    // embedder took over size changes): the embedder shows a new size with its
    // bounds in its own transaction, so this frame does not replace the shown one.
    try layer.setSurface(drawn, 1);
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&layer));
}

test "host present: a frame of a new host size on main is shown by default" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();

    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    layer.setSurfaceSync(shown);
    layer.setHostSize((120 << 32) | 60);

    try layer.setSurface(drawn, 1);
    try testing.expectEqual(@as(?usize, 120), testShownWidth(&layer));
}

test "host present: a frame of a new host size on main is shown when the layer's bounds already have that size" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();

    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    layer.setSurfaceSync(shown);
    layer.setHostSize((120 << 32) | 60);
    layer.setEmbedderPresents(true);
    // The embedder gave the view its new bounds without a present (a hidden
    // surface, a frame that came too late): the new frame fits them.
    layer.layer.setProperty("contentsScale", @as(f64, 1));
    layer.layer.setProperty("bounds", macos.graphics.Rect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 120, .height = 60 },
    });

    try layer.setSurface(drawn, 1);
    try testing.expectEqual(@as(?usize, 120), testShownWidth(&layer));
}

test "host present: an off-main frame never joins a present the embedder has not committed yet" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();

    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    const shown = try testSurface(80, 60);
    defer shown.release();
    const presented = try testSurface(120, 60);
    defer presented.release();
    const next = try testSurface(120, 60);
    defer next.release();
    const after = try testSurface(120, 60);
    defer after.release();
    layer.setSurfaceSync(shown);
    layer.setHostSize((120 << 32) | 60);
    layer.setEmbedderPresents(true);

    // The embedder showed the new size; its transaction (with the view's new
    // bounds) is not committed yet.
    try testing.expect(layer.setSurfacePresented(presented, 5));
    // A newer frame at that size completes: an off-main transaction would
    // commit it, alone, before the embedder's bounds. It goes through main.
    try testing.expect(!layer.setSurfaceOffMain(next, 6));
    const contents = layer.layer.getProperty(?*anyopaque, "contents");
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(presented)), contents);
    // On main it shows; once the embedder committed, frames go off main again.
    try layer.setSurface(next, 6);
    layer.setEmbedderCommitted();
    try testing.expect(layer.setSurfaceOffMain(after, 7));
    const later = layer.layer.getProperty(?*anyopaque, "contents");
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(after)), later);
}

test "host present: a main-thread frame after the embedder's present keeps frames on main until the embedder committed" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();

    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    const shown = try testSurface(80, 60);
    defer shown.release();
    const presented = try testSurface(120, 60);
    defer presented.release();
    const queued = try testSurface(120, 60);
    defer queued.release();
    const next = try testSurface(120, 60);
    defer next.release();
    const later = try testSurface(120, 60);
    defer later.release();
    layer.setSurfaceSync(shown);
    layer.setHostSize((120 << 32) | 60);
    layer.setEmbedderPresents(true);

    try testing.expect(layer.setSurfacePresented(presented, 5));
    // A main-queue block runs before the embedder's commit (CFRunLoop runs
    // main-queue blocks before the before-waiting observers): it shows a
    // newer frame at that size in main's open transaction.
    try layer.setSurface(queued, 6);
    // An off-main commit now would still go out ahead of the embedder's bounds.
    try testing.expect(!layer.setSurfaceOffMain(next, 7));
    // The embedder committed: frames go off main again.
    layer.setEmbedderCommitted();
    try testing.expect(layer.setSurfaceOffMain(later, 8));
}

test "host present: a frame shown because the bounds already fit keeps frames on main until the embedder committed" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();

    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    const next = try testSurface(120, 60);
    defer next.release();
    layer.setSurfaceSync(shown);
    layer.setHostSize((120 << 32) | 60);
    layer.setEmbedderPresents(true);
    layer.setEmbedderCommitted();
    // The embedder gave the view its new bounds without a present.
    layer.layer.setProperty("contentsScale", @as(f64, 1));
    layer.layer.setProperty("bounds", macos.graphics.Rect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 120, .height = 60 },
    });
    try layer.setSurface(drawn, 1);
    try testing.expectEqual(@as(?usize, 120), testShownWidth(&layer));
    // Those bounds are not committed yet either.
    try testing.expect(!layer.setSurfaceOffMain(next, 2));
}

test "host present: a frame at the shown size shown on main keeps frames going off main" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();

    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    const shown = try testSurface(120, 60);
    defer shown.release();
    const queued = try testSurface(120, 60);
    defer queued.release();
    const next = try testSurface(120, 60);
    defer next.release();
    layer.setSurfaceSync(shown);
    layer.setHostSize((120 << 32) | 60);
    layer.setEmbedderPresents(true);
    layer.setEmbedderCommitted();

    // A frame of the shown size on main changes no geometry: terminal echo
    // after it still goes off main.
    try layer.setSurface(queued, 1);
    try testing.expect(layer.setSurfaceOffMain(next, 2));
    const contents = layer.layer.getProperty(?*anyopaque, "contents");
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(next)), contents);
}

test "host present: the mode starts with frames on main until the embedder committed" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();

    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    const shown = try testSurface(120, 60);
    defer shown.release();
    const first = try testSurface(120, 60);
    defer first.release();
    const later = try testSurface(120, 60);
    defer later.release();
    layer.setSurfaceSync(shown);
    layer.setHostSize((120 << 32) | 60);

    // A change the main thread made before the mode may still be in its open
    // transaction.
    layer.setEmbedderPresents(true);
    try testing.expect(!layer.setSurfaceOffMain(first, 1));
    layer.setEmbedderCommitted();
    try testing.expect(layer.setSurfaceOffMain(later, 2));
}

test "host present: a sync present of a new size keeps frames on main until the embedder committed" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();

    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    const next = try testSurface(120, 60);
    defer next.release();
    layer.setSurfaceSync(shown);
    layer.setHostSize((120 << 32) | 60);
    layer.setEmbedderPresents(true);
    layer.setEmbedderCommitted();

    // ghostty_surface_draw on main at the new size.
    layer.setSurfaceSync(drawn);
    try testing.expect(!layer.setSurfaceOffMain(next, 1));
}

test "host present: a sync present at the shown size keeps frames going off main" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();

    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    const shown = try testSurface(120, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    const next = try testSurface(120, 60);
    defer next.release();
    layer.setSurfaceSync(shown);
    layer.setHostSize((120 << 32) | 60);
    layer.setEmbedderPresents(true);
    layer.setEmbedderCommitted();

    layer.setSurfaceSync(drawn);
    try testing.expect(layer.setSurfaceOffMain(next, 1));
}

/// Counts, per thread, the transaction commits made while the thread holds [CATransaction lock] (the
/// commit-order test): +[CATransaction lock], +unlock and +commit are swapped for counting versions that call the
/// originals.
const CommitOrder = struct {
    const Imp = *const fn (objc.c.id, objc.c.SEL) callconv(.c) void;
    threadlocal var depth: i32 = 0;
    threadlocal var commits: u32 = 0;
    threadlocal var commits_under_lock: u32 = 0;
    var original_lock: ?Imp = null;
    var original_unlock: ?Imp = null;
    var original_commit: ?Imp = null;
    /// The presenting thread's counts, copied out before it ends.
    var seen_commits: u32 = 0;
    var seen_commits_under_lock: u32 = 0;

    fn lock(target: objc.c.id, sel: objc.c.SEL) callconv(.c) void {
        original_lock.?(target, sel);
        depth += 1;
    }

    fn unlock(target: objc.c.id, sel: objc.c.SEL) callconv(.c) void {
        depth -= 1;
        original_unlock.?(target, sel);
    }

    fn commit(target: objc.c.id, sel: objc.c.SEL) callconv(.c) void {
        commits += 1;
        if (depth > 0) commits_under_lock += 1;
        original_commit.?(target, sel);
    }

    fn swap(meta: objc.Class, name: [:0]const u8, imp: Imp) ?Imp {
        const old = objc.c.class_replaceMethod(meta.value, objc.sel(name).value, @ptrCast(imp), null);
        return @ptrCast(old);
    }

    fn install() void {
        const meta = objc.getMetaClass("CATransaction").?;
        original_lock = swap(meta, "lock", &lock);
        original_unlock = swap(meta, "unlock", &unlock);
        original_commit = swap(meta, "commit", &commit);
    }

    fn remove() void {
        const meta = objc.getMetaClass("CATransaction").?;
        _ = swap(meta, "lock", original_lock.?);
        _ = swap(meta, "unlock", original_unlock.?);
        _ = swap(meta, "commit", original_commit.?);
    }

    /// The GPU completion thread's role: one off-main present of a frame at the shown size.
    fn present(layer: *IOSurfaceLayer, surface: *IOSurface, presented: *bool) void {
        presentAt(layer, surface, 1, presented);
    }

    /// One off-main present of `surface` as frame `seq`, from a thread of its own.
    fn presentAt(layer: *IOSurfaceLayer, surface: *IOSurface, seq: u64, presented: *bool) void {
        const pool = objc.AutoreleasePool.init();
        defer pool.deinit();
        presented.* = layer.setSurfaceOffMain(surface, seq);
        seen_commits = commits;
        seen_commits_under_lock = commits_under_lock;
    }
};

/// The commits one off-main present of `surface` (frame `seq`) makes on its own thread, and whether it showed it.
fn testOffMainCommits(layer: *IOSurfaceLayer, surface: *IOSurface, seq: u64) !struct { presented: bool, commits: u32 } {
    CommitOrder.install();
    defer CommitOrder.remove();
    var presented = false;
    const thread = try std.Thread.spawn(.{}, CommitOrder.presentAt, .{ layer, surface, seq, &presented });
    thread.join();
    return .{ .presented = presented, .commits = CommitOrder.seen_commits };
}

test "host present: an off-main present that does not show its frame commits no transaction" {
    // cmux FRAME OWNER REFACTOR S4 profile 4b41c42c (2026-11-05): with the embedder presenting host sizes, every
    // frame of a new size failed the off-main checks and went through main, but its off-main attempt first began and
    // committed a Core Animation transaction: one empty commit on the GPU completion thread per present (405 ms of
    // CA::Context::commit_transaction in a held-key round), against main's own commit. A present that shows nothing
    // commits nothing.
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();

    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    const shown = try testSurface(80, 60);
    defer shown.release();
    const resized = try testSurface(120, 60);
    defer resized.release();
    const same = try testSurface(80, 60);
    defer same.release();
    layer.setSurfaceSync(shown);

    // No host size: the frame goes through main.
    var result = try testOffMainCommits(&layer, same, 1);
    try testing.expect(!result.presented);
    try testing.expectEqual(@as(u32, 0), result.commits);

    // A frame of another size than the host's: through main.
    layer.setHostSize((80 << 32) | 60);
    result = try testOffMainCommits(&layer, resized, 2);
    try testing.expect(!result.presented);
    try testing.expectEqual(@as(u32, 0), result.commits);

    // The host has the new size, the layer still shows the old one (the embedder presents it with its bounds).
    layer.setHostSize((120 << 32) | 60);
    layer.setEmbedderPresents(true);
    layer.setEmbedderCommitted();
    result = try testOffMainCommits(&layer, resized, 3);
    try testing.expect(!result.presented);
    try testing.expectEqual(@as(u32, 0), result.commits);

    // The embedder showed the new size in a transaction it has not reported committed: through main.
    try testing.expect(layer.setSurfacePresented(resized, 4));
    const pending = try testSurface(120, 60);
    defer pending.release();
    result = try testOffMainCommits(&layer, pending, 5);
    try testing.expect(!result.presented);
    try testing.expectEqual(@as(u32, 0), result.commits);

    // An older frame than the one shown: dropped, nothing to commit.
    layer.setEmbedderCommitted();
    const older = try testSurface(120, 60);
    defer older.release();
    result = try testOffMainCommits(&layer, older, 3);
    try testing.expect(result.presented);
    try testing.expectEqual(@as(u32, 0), result.commits);
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(resized)), layer.layer.getProperty(?*anyopaque, "contents"));

    // A frame it shows still commits once, outside the lock.
    const next = try testSurface(120, 60);
    defer next.release();
    result = try testOffMainCommits(&layer, next, 6);
    try testing.expect(result.presented);
    try testing.expectEqual(@as(u32, 1), result.commits);
    try testing.expectEqual(@as(u32, 0), CommitOrder.seen_commits_under_lock);
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(next)), layer.layer.getProperty(?*anyopaque, "contents"));
}

fn testOffMainCommitOrder(embedder: bool) !void {
    const testing = std.testing;
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();

    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(80, 60);
    defer drawn.release();
    layer.setSurfaceSync(shown);
    layer.setHostSize((80 << 32) | 60);
    if (embedder) {
        layer.setEmbedderPresents(true);
        // Its last change is committed: the next frame at the shown size may go off main.
        layer.setEmbedderCommitted();
    }

    CommitOrder.install();
    defer CommitOrder.remove();
    var presented = false;
    const thread = try std.Thread.spawn(.{}, CommitOrder.present, .{ &layer, drawn, &presented });
    thread.join();

    // The present ran off the main thread and committed its frame, once.
    try testing.expect(presented);
    const contents = layer.layer.getProperty(?*anyopaque, "contents");
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(drawn)), contents);
    try testing.expectEqual(@as(u32, 1), CommitOrder.seen_commits);
    // The invariant, on the presenting thread: no commit while it holds [CATransaction lock] (the off-main present
    // calls no flush, so the test counts commits only).
    try testing.expectEqual(@as(u32, 0), CommitOrder.seen_commits_under_lock);
}

test "host present: an off-main present never commits while it holds the Core Animation lock (embedder)" {
    // cmux FRAME OWNER REFACTOR S4 films, 2026-11-03: with the embedder presenting host sizes, the main thread hung
    // in CA::Transaction::commit and the Metal completion thread in setSurfaceOffMain, whose embedder branch
    // committed while it held [CATransaction lock] (defers run last-first: commit, then unlock).
    try testOffMainCommitOrder(true);
}

test "host present: an off-main present never commits while it holds the Core Animation lock (renderer)" {
    try testOffMainCommitOrder(false);
}
