//! Graphics API wrapper for Metal.
pub const Metal = @This();

const std = @import("std");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const objc = @import("objc");
const macos = @import("macos");
const graphics = macos.graphics;
const apprt = @import("../apprt.zig");
const font = @import("../font/main.zig");
const configpkg = @import("../config.zig");
const rendererpkg = @import("../renderer.zig");
const Renderer = rendererpkg.GenericRenderer(Metal);
const shadertoy = @import("shadertoy.zig");
const swap_slots = @import("swap_slots.zig");
const global = @import("../global.zig");
const IOSurface = macos.iosurface.IOSurface;

const mtl = @import("metal/api.zig");
const IOSurfaceLayer = @import("metal/IOSurfaceLayer.zig");
pub const Device = @import("metal/Device.zig");

pub const GraphicsAPI = Metal;
pub const Target = @import("metal/Target.zig");
pub const Frame = @import("metal/Frame.zig");
pub const RenderPass = @import("metal/RenderPass.zig");
pub const Pipeline = @import("metal/Pipeline.zig");
const bufferpkg = @import("metal/buffer.zig");
pub const Buffer = bufferpkg.Buffer;
pub const Sampler = @import("metal/Sampler.zig");
pub const Texture = @import("metal/Texture.zig");
pub const shaders = @import("metal/shaders.zig");

pub const custom_shader_target: shadertoy.Target = .msl;
// The fragCoord for Metal shaders is +Y = down.
pub const custom_shader_y_is_down = true;

/// Triple buffering.
pub const swap_chain_count = 3;

const log = std.log.scoped(.metal);

layer: IOSurfaceLayer,

/// The shared render device.
device: *const Device,

/// MTLCommandQueue
queue: objc.Object,

/// Alpha blending mode
blending: configpkg.Config.AlphaBlending,

/// We start an AutoreleasePool before `drawFrame` and end it afterwards.
autorelease_pool: ?*objc.AutoreleasePool = null,

/// macOS, opt-in (`ghostty_surface_set_host_sized`): the render target's
/// pixel size, packed width << 32 | height, as the embedder last set it
/// with `ghostty_surface_set_size`. 0 follows the layer's bounds (default).
/// Written on the main thread, read by `surfaceSize` on any thread.
host_size: std.atomic.Value(u64) = .init(0),

/// macOS host-sized surfaces: the newest frame the renderer thread drew with
/// cells built at that frame's size (`Target.cells_fresh`), for the display
/// pass of a new host size to present in the same Core Animation transaction
/// as the view's new bounds (`presentHostSized`).
fresh: FreshFrame = .{},

/// Whether the renderer draws (its last `setVisible`). Written on the
/// renderer thread, read by the display pass on the main thread: a hidden
/// surface's display pass draws nothing.
visible_hint: std.atomic.Value(bool) = .init(true),

/// The renderer skips frame updates (synchronized output, a restore's
/// frame hold): no fresh frame can come, so a display pass of a new size
/// keeps the last frame at once instead of waiting for one. Renderer
/// thread writes, main thread reads.
frames_held: std.atomic.Value(bool) = .init(false),

/// When the host size last changed (`setHostDrawableSize`). Main thread.
host_size_set_at: ?std.Io.Timestamp = null,

/// macOS host-sized surfaces, opt-in (`ghostty_surface_set_host_present`):
/// the embedder, not the renderer, shows a frame whose size differs from the
/// frame the layer shows, so it can change the view's bounds in the same
/// Core Animation transaction. Main thread writes; the GPU completion thread
/// and the display pass read.
embedder_presents: std.atomic.Value(bool) = .init(false),

/// Numbers presented frames in completion order, so a frame the main thread
/// presents late never replaces a newer one presented off main or drawn by
/// the main thread. GPU completion thread, and the main thread for the
/// frames it draws.
present_seq: std.atomic.Value(u64) = .init(0),

/// Frames drawn by the display pass on the main thread (the fallback) and
/// display passes of a new host size that kept the last frame because no
/// fresh frame came within `host_frame_wait_ns` (render counters).
counters: HostFrameCounters = .{},

pub const HostFrameCounters = struct {
    display_passes: std.atomic.Value(u64) = .init(0),
    /// Frames presented from the completion thread (content only, `setSurfaceOffMain`).
    off_main_presents: std.atomic.Value(u64) = .init(0),
    /// `ghostty_surface_present_host_frame` calls and
    /// `ghostty_surface_host_frame` calls that present (the embedder's own
    /// pre-commit hook, for a layer whose display pass does not run).
    present_calls: std.atomic.Value(u64) = .init(0),
    main_draws: std.atomic.Value(u64) = .init(0),
    fresh_presents: std.atomic.Value(u64) = .init(0),
    late: std.atomic.Value(u64) = .init(0),
    /// Frames handed to the main thread's present (`IOSurfaceLayer.setSurface`): from the GPU completion thread, one
    /// block on the main queue each.
    main_presents: std.atomic.Value(u64) = .init(0),
};

const FreshFrame = struct {
    /// Bumped by every host size change; a frame publishes only when the
    /// generation it began drawing under is still current (A->B->A: a late
    /// frame of the first A is not presented for the second).
    generation: std.atomic.Value(u64) = .init(0),
    /// A host size changed and its frame was not taken yet: only then does a
    /// completed frame publish itself (no retain, lock or wake per frame at rest).
    armed: std.atomic.Value(bool) = .init(false),
    /// The generation of the last frame the renderer showed itself, off main,
    /// at the host size (`present`): that size's frame is on screen, so no
    /// update waits for an embedder present (`hostFrameWaits`) even while no
    /// present takes the kept frame (a host size set back to the shown size).
    shown_generation: std.atomic.Value(u64) = .init(0),
    mutex: std.Io.Mutex = .init,
    /// Retained and marked in use (`IOSurface.retainInUse`), so the renderer
    /// draws no other frame into it (`targetUse`); null after a take or
    /// before the first fresh frame.
    surface: ?*IOSurface = null,
    /// The present sequence number (`Metal.present_seq`) of `surface`.
    surface_seq: u64 = 0,
    /// `surface` was drawn after the program's output at its grid
    /// (`Target.program_fresh`): `hostFrame` reports it as `ready_program`.
    surface_program: bool = false,
    /// Bumped on each publish; the display pass waits on it (futex).
    seq: std.atomic.Value(u32) = .init(0),
};

/// A fresh frame taken for a present (`takeFresh`): retained and marked in
/// use, the caller calls `surface.releaseInUse()`.
const TakenFrame = struct {
    surface: *IOSurface,
    /// Its present sequence number (`Metal.present_seq`).
    seq: u64,
};

/// How long after a new host size the display pass waits for the renderer
/// thread's frame at that size. The renderer thread starts it when the size
/// is set (during layout), so the wait overlaps layout and the other
/// surfaces' builds: the main thread waits for the slowest surface once,
/// not for each surface's draw in turn. Past it the layer keeps its last
/// frame (top-left, clipped), and the late frame lands at the next pass.
const host_frame_wait_ns = 4 * std.time.ns_per_ms;

pub fn init(
    alloc: Allocator,
    device: *const Device,
    opts: rendererpkg.Options,
) !Metal {
    comptime switch (builtin.target.os.tag) {
        .macos, .ios => {},
        else => @compileError("unsupported platform for Metal"),
    };

    _ = alloc;

    // Create a MTLCommandQueue for our app-scoped MTLDevice.
    const mtl_device = device.device;
    const queue = mtl_device.msgSend(objc.Object, objc.sel("newCommandQueue"), .{});
    errdefer queue.release();

    const ViewInfo = struct {
        view: objc.Object,
        scaleFactor: f64,
    };

    // Get the metadata about our underlying view that we'll be rendering to.
    const info: ViewInfo = switch (apprt.runtime) {
        apprt.embedded => .{
            .scaleFactor = @floatCast(opts.rt_surface.content_scale.x),
            .view = switch (opts.rt_surface.platform) {
                .macos => |v| v.nsview,
                .ios => |v| v.uiview,
            },
        },

        else => @compileError("unsupported apprt for metal"),
    };

    // Create an IOSurfaceLayer which we can assign to the view to make
    // it in to a "layer-hosting view", so that we can manually control
    // the layer contents.
    var layer = try IOSurfaceLayer.init();
    errdefer layer.release();

    // Add our layer to the view.
    //
    // On macOS we do this by making the view "layer-hosting"
    // by assigning it to the view's `layer` property BEFORE
    // setting `wantsLayer` to `true`.
    //
    // On iOS, views are always layer-backed, and `layer`
    // is readonly, so instead we add it as a sublayer.
    switch (comptime builtin.target.os.tag) {
        .macos => {
            info.view.setProperty("layer", layer.layer.value);
            info.view.setProperty("wantsLayer", true);
        },

        .ios => {
            const view_layer = objc.Object.fromId(info.view.getProperty(?*anyopaque, "layer"));
            view_layer.msgSend(void, objc.sel("addSublayer:"), .{layer.layer.value});
        },

        else => @compileError("unsupported target for Metal"),
    }

    // Ensure that if our layer is oversized it
    // does not overflow the bounds of the view.
    info.view.setProperty("clipsToBounds", true);

    // Ensure that our layer has a content scale set to
    // match the scale factor of the window. This avoids
    // magnification issues leading to blurry rendering.
    layer.layer.setProperty("contentsScale", info.scaleFactor);

    // This makes it so that our display callback will actually be called.
    layer.layer.setProperty("needsDisplayOnBoundsChange", true);

    return .{
        .layer = layer,
        .device = device,
        .queue = queue,
        .blending = opts.config.blending,
    };
}

pub fn deinit(self: *Metal) void {
    self.queue.release();
    if (self.fresh.surface) |surface| surface.releaseInUse();

    // The MTLDevice is app-scoped and destroyed
    // by the render device, not by us.

    self.layer.release();
}

/// iOS only: size and place the IOSurfaceLayer inside the embedder's view.
///
/// On iOS the IOSurfaceLayer is a sublayer of the view's own layer (the
/// view's `layer` is read-only), so unlike macOS it does not follow the
/// view's bounds. Without this its bounds stay zero, `surfaceSize` reports
/// 0x0, `drawFrame` returns early, and nothing is ever drawn. The embedded
/// runtime calls this on the main thread from `ghostty_surface_set_size`
/// and `ghostty_surface_set_content_scale`, before the renderer learns the
/// new size, so the next frame matches the layer. The layer is pinned to
/// the view's top-left corner; its implicit animations are already off.
pub fn setHostedLayerSize(
    self: *Metal,
    width_px: u32,
    height_px: u32,
    scale: f64,
) void {
    if (comptime builtin.os.tag != .ios) return;
    if (!(scale > 0)) return;
    const layer = self.layer.layer;
    layer.setProperty("contentsScale", scale);
    layer.setProperty("anchorPoint", graphics.Point{ .x = 0, .y = 0 });
    layer.setProperty("position", graphics.Point{ .x = 0, .y = 0 });
    layer.setProperty("bounds", graphics.Rect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{
            .width = @as(f64, @floatFromInt(width_px)) / scale,
            .height = @as(f64, @floatFromInt(height_px)) / scale,
        },
    });
}

/// macOS only: make the render target follow the size the embedder sets
/// (`ghostty_surface_set_size`) instead of the layer's bounds, or follow the
/// bounds again with `enabled` false. Main thread.
///
/// While a host-sized view's bounds change and the embedder holds its size
/// (a divider drag), nothing is drawn or allocated: the layer keeps showing
/// the last frame from its top-left corner (`contentsGravity`; the embedder
/// clips the view), and new output still draws at the held size. A new size draws
/// one synchronous frame at the next display pass, as a bounds change does
/// for a surface that follows its layer.
pub fn setHostDrawableSize(self: *Metal, enabled: bool, width_px: u32, height_px: u32) void {
    if (comptime builtin.os.tag != .macos) return;
    const max = self.device.max_texture_size;
    const value: u64 = if (enabled and width_px > 0 and height_px > 0)
        (@as(u64, @min(width_px, max)) << 32) | @min(height_px, max)
    else
        0;
    if (self.host_size.swap(value, .acq_rel) == value) return;
    self.host_size_set_at = .now(global.io(), .awake);
    // A fresh frame kept from an earlier size is not this size's frame,
    // even when the sizes are equal (a drag back): only a frame published
    // after this call may be presented for it.
    self.dropFresh();
    _ = self.fresh.generation.fetchAdd(1, .acq_rel);
    self.fresh.armed.store(value != 0, .release);
    self.layer.setHostSize(value);
    self.layer.layer.setProperty("needsDisplayOnBoundsChange", value == 0);
    // An embedder that presents host sizes shows this size's frame itself
    // (`hostFrame`), with its bounds: no display pass draws, presents or
    // waits for it. A first frame (nothing shown yet) still draws in the next
    // display pass, as it does by default. Only the main thread makes the
    // layer show nothing, so this read needs no lock.
    if (value != 0 and self.embedder_presents.load(.acquire) and
        self.layer.layer.getProperty(?*anyopaque, "contents") != null) return;
    // One synchronous frame at the new target size (or at the bounds again).
    self.layer.layer.msgSend(void, objc.sel("setNeedsDisplay"), .{});
}

/// Installs the embedder's present callback (`ghostty_surface_set_present_callback`), or with null removes it: each
/// frame that becomes the layer's contents is reported, with its pixel size and why it changed (content or resize),
/// on the thread that sets it. Main thread.
pub fn setPresentCallback(self: *Metal, cb: ?apprt.PresentCallback, userdata: ?*anyopaque) void {
    self.layer.setPresentCallback(cb, userdata);
}

/// macOS host-sized surfaces (`ghostty_surface_set_host_present`): with
/// `enabled`, the embedder shows each frame of a new host size itself
/// (`hostFrame`), in the Core Animation transaction that changes the view's
/// bounds. Frames at the shown size still go to the screen off the main
/// thread, and a first frame (nothing shown yet) still presents itself.
/// Main thread.
pub fn setEmbedderPresents(self: *Metal, enabled: bool) void {
    if (comptime builtin.os.tag != .macos) return;
    if (self.embedder_presents.swap(enabled, .acq_rel) == enabled) return;
    self.layer.setEmbedderPresents(enabled);
    // Back to the renderer: a frame it drew for the host size while the
    // embedder owned size changes goes to the screen now. One still drawing
    // presents itself when it completes.
    if (enabled) return;
    const host = self.host_size.load(.acquire);
    if (host != 0) _ = self.presentFresh(@intCast(host >> 32), @intCast(host & 0xffff_ffff));
}

/// iOS only: detach the IOSurfaceLayer from the embedder's view before
/// the renderer's memory is freed.
///
/// The layer keeps raw pointers to this renderer (display callback and
/// context) in its instance variables. On iOS it is a sublayer of the
/// embedder's view, which outlives the surface, so a Core Animation pass
/// on the main thread after the free would call into freed memory.
/// Clearing the pointers, the contents and the sublayer link on the main
/// queue, while they still name this renderer, closes that window. A
/// layer whose callback was rebound to another renderer is left alone.
/// Ported from manaflow-ai/ghostty adee7043fc and dd726a9a60.
///
/// Every platform: the embedder's present callback goes first. Its userdata
/// may be freed once `ghostty_surface_free` returns, while a frame queued for
/// the main thread before the free (`setSurfaceCallback`) can still reach the
/// layer the embedder's view keeps. Frames in flight on the GPU completion
/// thread finish before the free returns (`releaseGpuResources` waits).
pub fn prepareDeinit(self: *Metal) void {
    self.layer.setPresentCallback(null, null);
    if (comptime builtin.os.tag != .ios) return;
    const renderer: *align(1) Renderer = @fieldParentPtr("api", self);
    self.layer.detachFromHostIfDisplayCallbackOwned(
        @ptrCast(&displayCallback),
        @ptrCast(renderer),
    );
}

pub fn loopEnter(self: *Metal) void {
    const renderer: *align(1) Renderer = @fieldParentPtr("api", self);
    self.layer.setDisplayCallback(
        @ptrCast(&displayCallback),
        @ptrCast(renderer),
    );
}

fn displayCallback(renderer: *Renderer) align(8) void {
    _ = renderer.api.counters.display_passes.fetchAdd(1, .monotonic);
    if (comptime builtin.os.tag == .macos) {
        if (renderer.api.embedder_presents.load(.acquire)) {
            if (renderer.api.displayWhileEmbedderPresents()) return;
        } else if (renderer.api.presentHostSized()) return;
    }
    _ = renderer.api.counters.main_draws.fetchAdd(1, .monotonic);
    renderer.drawFrame(true) catch |err| {
        log.warn("Error drawing frame in display callback, err={}", .{err});
    };
}

/// Actions taken before doing anything in `drawFrame`.
///
/// Right now we use this to start an AutoreleasePool.
pub fn drawFrameStart(self: *Metal) void {
    assert(self.autorelease_pool == null);
    self.autorelease_pool = .init();
}

/// Actions taken after `drawFrame` is done.
///
/// Right now we use this to end our AutoreleasePool.
pub fn drawFrameEnd(self: *Metal) void {
    assert(self.autorelease_pool != null);
    self.autorelease_pool.?.deinit();
    self.autorelease_pool = null;
}

pub fn initShaders(
    self: *const Metal,
    alloc: Allocator,
    custom_shaders: []const [:0]const u8,
) !shaders.Shaders {
    return try shaders.Shaders.init(
        alloc,
        self.device.device,
        custom_shaders,
        // Using an `*_srgb` pixel format makes Metal gamma encode
        // the pixels written to it *after* blending, which means
        // we get linear alpha blending rather than gamma-incorrect
        // blending.
        if (self.blending.isLinear())
            mtl.MTLPixelFormat.bgra8unorm_srgb
        else
            mtl.MTLPixelFormat.bgra8unorm,
    );
}

/// Get the current size of the runtime surface.
pub fn surfaceSize(self: *const Metal) !struct { width: u32, height: u32 } {
    // A host-sized surface draws at the size the embedder set: while its
    // view's bounds change (a pane drag) the target and the shown frame stay.
    const host = self.host_size.load(.acquire);
    if (host != 0) return .{
        .width = @truncate(host >> 32),
        .height = @truncate(host),
    };

    const bounds = self.layer.layer.getProperty(graphics.Rect, "bounds");
    const scale = self.layer.layer.getProperty(f64, "contentsScale");

    // We need to clamp our runtime surface size to the maximum
    // possible texture size since we can't create a screen buffer (texture)
    // larger than that.
    return .{
        .width = @min(
            @as(u32, @intFromFloat(bounds.size.width * scale)),
            self.device.max_texture_size,
        ),
        .height = @min(
            @as(u32, @intFromFloat(bounds.size.height * scale)),
            self.device.max_texture_size,
        ),
    };
}

/// Initialize a new render target which can be presented by this API.
pub fn initTarget(self: *const Metal, width: usize, height: usize) !Target {
    return Target.init(.{
        .device = self.device.device,
        // Using an `*_srgb` pixel format makes Metal gamma encode the pixels
        // written to it *after* blending, which means we get linear alpha
        // blending rather than gamma-incorrect blending.
        .pixel_format = if (self.blending.isLinear())
            .bgra8unorm_srgb
        else
            .bgra8unorm,
        .storage_mode = self.device.default_storage_mode,
        .width = width,
        .height = height,
    });
}

/// Present the provided target.
pub inline fn present(self: *Metal, target: Target, sync: bool) !void {
    const seq = self.present_seq.fetchAdd(1, .monotonic) + 1;
    if (sync) {
        self.layer.setSurfaceDrawn(target.surface, seq);
    } else {
        self.layer.handOver(target.surface);
        var published = false;
        if (comptime builtin.os.tag == .macos) {
            if (target.cells_fresh and self.fresh.armed.load(.acquire) and
                target.size_generation == self.fresh.generation.load(.acquire) and
                self.host_size.load(.acquire) != 0)
            {
                self.publishFresh(target.surface, seq, target.program_fresh);
                published = true;
            }
        }
        // A content-only frame of a host-sized surface goes to the screen from
        // this (completion) thread: a terminal echo does not wait for main.
        if (comptime builtin.os.tag == .macos) {
            const host = self.host_size.load(.acquire);
            if (host != 0 and self.layer.setSurfaceOffMain(target.surface, seq)) {
                self.fresh.shown_generation.store(target.size_generation, .release);
                _ = self.counters.off_main_presents.fetchAdd(1, .monotonic);
                return;
            }
            // While the embedder presents host sizes, a frame kept for its present that the layer cannot show in
            // its bounds now (`setSurfaceCallback` drops it) goes to no main-queue block: the embedder shows it with
            // its bounds (`hostFrame`). Any other frame still goes through main, which rechecks it then: one the host
            // no longer has the size of, or one no longer kept (a host change dropped it since it was published).
            // A program-fresh frame goes through main too: its block turns the main run loop at once, so the
            // embedder's pre-commit pass (a run-loop observer) that holds the size for the program's redraw presents
            // it in this display refresh. `setSurfaceCallback` drops it there and keeps the fresh frame.
            if (host != 0 and published and !target.program_fresh and self.embedder_presents.load(.acquire) and
                self.embedderShowsKeptFrame(target.surface, seq, target.size_generation)) return;
        }
        _ = self.counters.main_presents.fetchAdd(1, .monotonic);
        try self.layer.setSurface(target.surface, seq);
    }
}

/// What the screen does with `target`, for the swap chain. Waiting: handed
/// over, and a main-queue block or an embedder's present has yet to show it
/// (`IOSurface.retainInUse`). Held: in use otherwise, mostly by the system.
/// Takes no lock (`IOSurfaceLayer.showing`). Renderer thread, or the main
/// thread for a sync draw.
pub fn targetUse(self: *const Metal, target: *const Target) swap_slots.Use {
    // In this order: a frame's marks go away only after the layer recorded it
    // as shown, so one of the three always tells.
    const in_use = target.surface.isInUse();
    const handed = self.layer.handedOver(target.surface);
    return switch (self.layer.showing(target.surface)) {
        .now => .shown,
        // It may be on the glass, whatever else is true of it.
        .before => .replaced,
        .no => if (!in_use) .free else if (handed) .waiting else .held,
    };
}

/// While the embedder presents host sizes: whether the embedder shows
/// `surface` (present sequence `seq`, drawn under host size generation
/// `generation`) itself, so no main-thread present is needed. True only while
/// the layer shows a frame of another size in bounds of another size
/// (`setSurfaceCallback` would drop it) and the kept fresh frame is still this
/// one at this generation (no host change or present took it since
/// `publishFresh`). Decided under the Core Animation lock, then `fresh.mutex`:
/// the main thread presents the fresh frame in that order too (`hostFrame` in
/// the embedder's lock span), so it cannot take or drop the frame between the
/// checks. A host change that drops it afterwards follows the rule of every
/// kept frame (`setHostDrawableSize`): a frame kept from before a host change
/// is not the new size's frame, even at an equal size (A->B->A). The renderer
/// draws each new host size at once while visible (`Thread` resize: `resized`
/// draws now), and that frame is published and presented; while frames are
/// held or the surface is hidden, the layer keeps its last frame. GPU
/// completion thread.
fn embedderShowsKeptFrame(self: *Metal, surface: *IOSurface, seq: u64, generation: u64) bool {
    const CATransaction = objc.getClass("CATransaction").?;
    CATransaction.msgSend(void, objc.sel("lock"), .{});
    defer CATransaction.msgSend(void, objc.sel("unlock"), .{});
    if (!self.layer.embedderShowsFrameLocked(surface)) return false;
    const io = global.io();
    self.fresh.mutex.lockUncancelable(io);
    defer self.fresh.mutex.unlock(io);
    return self.fresh.surface == surface and self.fresh.surface_seq == seq and
        self.fresh.generation.load(.acquire) == generation;
}

/// Keeps `surface`, the frame of present sequence `seq`, as the newest fresh
/// frame and wakes a display pass that waits for it. `program`: it was drawn
/// after the program's output at its grid (`Target.program_fresh`). A frame
/// older than the one kept (completions that raced) is not kept. GPU
/// completion thread.
fn publishFresh(self: *Metal, surface: *IOSurface, seq: u64, program: bool) void {
    const io = global.io();
    const old = old: {
        self.fresh.mutex.lockUncancelable(io);
        defer self.fresh.mutex.unlock(io);
        if (self.fresh.surface != null and seq <= self.fresh.surface_seq) return;
        surface.retainInUse();
        const old = self.fresh.surface;
        self.fresh.surface = surface;
        self.fresh.surface_seq = seq;
        self.fresh.surface_program = program;
        break :old old;
    };
    if (old) |o| o.releaseInUse();
    _ = self.fresh.seq.fetchAdd(1, .release);
    io.futexWake(u32, &self.fresh.seq.raw, std.math.maxInt(u32));
}

/// Releases the kept fresh frame, if any. Main thread.
fn dropFresh(self: *Metal) void {
    const io = global.io();
    const old = old: {
        self.fresh.mutex.lockUncancelable(io);
        defer self.fresh.mutex.unlock(io);
        const old = self.fresh.surface;
        self.fresh.surface = null;
        break :old old;
    };
    if (old) |o| o.releaseInUse();
}

/// The fresh frame if it has `width` x `height` pixels (the caller releases
/// it, `TakenFrame`). A fresh frame of another size stays for its own pass.
fn takeFresh(self: *Metal, width: usize, height: usize) ?TakenFrame {
    const io = global.io();
    self.fresh.mutex.lockUncancelable(io);
    defer self.fresh.mutex.unlock(io);
    const surface = self.fresh.surface orelse return null;
    if (surface.getWidth() != width or surface.getHeight() != height) return null;
    self.fresh.surface = null;
    self.fresh.armed.store(false, .release);
    return .{ .surface = surface, .seq = self.fresh.surface_seq };
}

/// A fresh frame that waits (`takeFresh` would take it): of the size only,
/// or drawn after the program's output at its grid.
const FreshKind = enum { size, program };

/// The fresh frame of `width` x `height` pixels that waits (`takeFresh`
/// would take it), if any. Main thread.
fn hasFresh(self: *Metal, width: usize, height: usize) ?FreshKind {
    const io = global.io();
    self.fresh.mutex.lockUncancelable(io);
    defer self.fresh.mutex.unlock(io);
    const surface = self.fresh.surface orelse return null;
    if (surface.getWidth() != width or surface.getHeight() != height) return null;
    return if (self.fresh.surface_program) .program else .size;
}

/// Shows the fresh frame of `width` x `height` pixels in the caller's Core
/// Animation transaction, unless the layer shows a newer frame. Returns
/// whether it did. Main thread.
fn presentFresh(self: *Metal, width: usize, height: usize) bool {
    const taken = self.takeFresh(width, height) orelse return false;
    defer taken.surface.releaseInUse();
    if (!self.layer.setSurfacePresented(taken.surface, taken.seq)) {
        // Not shown (the layer shows a newer frame): the next frame of this
        // size publishes for the next present.
        self.fresh.armed.store(true, .release);
        return false;
    }
    _ = self.counters.fresh_presents.fetchAdd(1, .monotonic);
    return true;
}

/// The display pass of a host-sized surface (main thread): present the
/// renderer thread's frame at the host size, drawn with cells rebuilt for
/// that size (the text reflowed to the new grid, the reflow preview
/// included), in this Core Animation transaction. Never draws on the main
/// thread: the cells the main thread could draw with are the ones built for
/// the previous size, so a frame drawn here would show the old text at the
/// new size. Returns false when the display pass should draw itself: not
/// host-sized, or nothing presented yet (the first frame).
pub fn presentHostSized(self: *Metal) bool {
    return self.presentHostSizedWait(true);
}

/// `presentHostSized`; with `wait` false it never blocks: it presents the fresh frame only if the
/// renderer already published it, and otherwise keeps the last frame (counted late).
pub fn presentHostSizedWait(self: *Metal, wait: bool) bool {
    // An embedder that presents host sizes: the same ordered present as
    // `ghostty_surface_host_frame`, which never waits.
    if (comptime builtin.os.tag == .macos) {
        if (self.embedder_presents.load(.acquire)) return self.hostFrame(true) != .none;
    }
    const host = self.host_size.load(.acquire);
    if (host == 0) return false;
    // Hidden: nothing to draw now (the renderer draws when shown again),
    // and drawing here would rebuild the released swap chain.
    if (!self.visible_hint.load(.acquire)) return true;
    const width: usize = @intCast(host >> 32);
    const height: usize = @intCast(host & 0xffff_ffff);
    const shown = self.layer.layer.getProperty(?*anyopaque, "contents") orelse return false;
    const shown_surface: *IOSurface = @ptrCast(shown);
    if (shown_surface.getWidth() == width and shown_surface.getHeight() == height) {
        // The renderer thread's frame at this size already landed.
        if (self.takeFresh(width, height)) |taken| taken.surface.releaseInUse();
        return true;
    }

    const io = global.io();
    const set_at = self.host_size_set_at orelse std.Io.Timestamp.now(io, .awake);
    while (true) {
        const seq = self.fresh.seq.load(.acquire);
        if (self.takeFresh(width, height)) |taken| {
            defer taken.surface.releaseInUse();
            self.layer.setSurfaceSync(taken.surface);
            _ = self.counters.fresh_presents.fetchAdd(1, .monotonic);
            return true;
        }
        // Read each time: a hold (synchronized output, a restore) or a hide that starts while
        // this pass waits wakes it (setFramesHeld / setVisibleHint), and no frame can come then.
        if (!wait or self.frames_held.load(.acquire) or !self.visible_hint.load(.acquire)) break;
        const now: std.Io.Timestamp = .now(io, .awake);
        const waited: i96 = set_at.durationTo(now).nanoseconds;
        if (waited >= host_frame_wait_ns) break;
        const remaining: u64 = @intCast(@as(i96, host_frame_wait_ns) - waited);
        // Zig 0.17: futex values are plain u32s, not atomics (upstream ef349f7f6).
        io.futexWaitTimeout(
            u32,
            &self.fresh.seq.raw,
            seq,
            .{ .duration = .{ .raw = .fromNanoseconds(remaining), .clock = .awake } },
        ) catch {};
    }
    // Late: keep the last frame; the renderer thread's frame at this size
    // lands through `setSurface` when it completes.
    _ = self.counters.late.fetchAdd(1, .monotonic);
    return true;
}

/// What an embedder that presents host sizes can show for the host size
/// (`ghostty_surface_host_frame`); with `show`, a frame the renderer drew for
/// it becomes the layer's contents in the caller's Core Animation
/// transaction, where the embedder gives the view its new bounds. Without
/// `show`, a kept frame drawn after the program's output at its grid is
/// `ready_program`, a frame of the size only `ready`. Never waits and never
/// draws. Main thread.
pub fn hostFrame(self: *Metal, show: bool) apprt.HostFrame {
    if (comptime builtin.os.tag != .macos) return .none;
    const host = self.host_size.load(.acquire);
    if (host == 0) return .none;
    // Hidden: the renderer draws when shown again (a reveal arms the present).
    if (!self.visible_hint.load(.acquire)) return .hidden;
    const width: usize = @intCast(host >> 32);
    const height: usize = @intCast(host & 0xffff_ffff);
    // Nothing shown: the first frame presents itself.
    const shown = self.layer.shownSize() orelse return .none;
    if (shown.width == width and shown.height == height) {
        // A frame at this size is on screen (a first frame, a frame that fit
        // bounds the embedder had set, or an earlier present): a kept fresh
        // frame is not newer, and no frame needs to publish until the next
        // size (frames at this size go off main).
        if (self.takeFresh(width, height)) |taken| taken.surface.releaseInUse();
        self.fresh.armed.store(false, .release);
        return .shown;
    }
    if (!show) {
        if (self.hasFresh(width, height)) |kind| return switch (kind) {
            .size => .ready,
            .program => .ready_program,
        };
        return if (self.frames_held.load(.acquire)) .held else .pending;
    }
    if (self.presentFresh(width, height)) return .presented;
    // The layer keeps its frame; the new one waits, published, for the next call.
    _ = self.counters.late.fetchAdd(1, .monotonic);
    return if (self.frames_held.load(.acquire)) .held else .pending;
}

/// While the embedder presents host sizes: a frame of the host size waits for
/// its present (the size changed, its frame was not taken yet and the renderer
/// did not show a frame of it itself). The
/// renderer thread draws every update at once then (`Thread` drawsNow), so the
/// frame the embedder presents has the newest content. Any thread.
pub fn hostFrameWaits(self: *const Metal) bool {
    if (comptime builtin.os.tag != .macos) return false;
    return self.embedder_presents.load(.acquire) and
        self.host_size.load(.acquire) != 0 and
        self.fresh.armed.load(.acquire) and
        self.fresh.shown_generation.load(.acquire) != self.fresh.generation.load(.acquire);
}

/// The embedder committed the transaction of its last present or bounds change
/// (`ghostty_surface_host_frame_committed`). Main thread.
pub fn hostFrameCommitted(self: *Metal) void {
    if (comptime builtin.os.tag != .macos) return;
    self.layer.setEmbedderCommitted();
}

/// A display pass while the embedder presents host sizes (Core Animation runs
/// one on its own, for example for a new contents scale): it never waits and
/// never shows a frame of another size than the one shown; the embedder does,
/// with the view's bounds (`hostFrame`). Returns false when the pass should
/// draw itself: not host-sized, or nothing shown yet (the first frame).
fn displayWhileEmbedderPresents(self: *Metal) bool {
    if (self.host_size.load(.acquire) == 0) return false;
    // Hidden: nothing to draw now, and drawing would rebuild the released swap chain.
    if (!self.visible_hint.load(.acquire)) return true;
    return self.layer.shownSize() != null;
}

/// The host size generation a frame drawn now belongs to (Target.size_generation).
pub fn sizeGeneration(self: *const Metal) u64 {
    return self.fresh.generation.load(.acquire);
}

/// The surface was shown or hidden (`ghostty_surface_set_occlusion`, main
/// thread). Shown: a frame at the host size is due now (it was resized while
/// hidden, or its last frame was purged), so the present is armed for a frame
/// drawn from here on and its deadline starts now, not at the last resize.
pub fn setShownFromMain(self: *Metal, visible: bool) void {
    if (visible and self.host_size.load(.acquire) != 0) {
        self.dropFresh();
        _ = self.fresh.generation.fetchAdd(1, .acq_rel);
        self.fresh.armed.store(true, .release);
        self.host_size_set_at = .now(global.io(), .awake);
    }
    self.setVisibleHint(visible);
}

/// Frame updates are held or resumed (`frames_held`). Renderer thread.
pub fn setFramesHeld(self: *Metal, held: bool) void {
    if (self.frames_held.swap(held, .acq_rel) == held) return;
    if (held) self.wakePresent();
}

/// Wakes a display pass waiting for a fresh frame, so it re-reads the hold and visibility.
fn wakePresent(self: *Metal) void {
    _ = self.fresh.seq.fetchAdd(1, .release);
    global.io().futexWake(u32, &self.fresh.seq.raw, std.math.maxInt(u32));
}

/// The renderer started or stopped drawing (`setVisible`). Renderer thread.
pub fn setVisibleHint(self: *Metal, visible: bool) void {
    self.visible_hint.store(visible, .release);
    // A hidden surface holds no frame for a present that cannot come.
    if (!visible) {
        self.dropFresh();
        self.wakePresent();
    }
}

/// Returns the options to use when constructing buffers.
pub inline fn bufferOptions(self: Metal) bufferpkg.Options {
    return .{
        .device = self.device.device,
        .resource_options = .{
            // Indicate that the CPU writes to this resource but never reads it.
            .cpu_cache_mode = .write_combined,
            .storage_mode = self.device.default_storage_mode,
        },
    };
}

pub const instanceBufferOptions = bufferOptions;
pub const uniformBufferOptions = bufferOptions;
pub const fgBufferOptions = bufferOptions;
pub const bgBufferOptions = bufferOptions;
pub const imageBufferOptions = bufferOptions;
pub const bgImageBufferOptions = bufferOptions;

/// Returns the options to use when constructing textures.
pub inline fn textureOptions(self: Metal) Texture.Options {
    return .{
        .device = self.device.device,
        // Using an `*_srgb` pixel format makes Metal gamma encode the pixels
        // written to it *after* blending, which means we get linear alpha
        // blending rather than gamma-incorrect blending.
        .pixel_format = if (self.blending.isLinear())
            .bgra8unorm_srgb
        else
            .bgra8unorm,
        .resource_options = .{
            // Indicate that the CPU writes to this resource but never reads it.
            .cpu_cache_mode = .write_combined,
            .storage_mode = self.device.default_storage_mode,
        },
        .usage = .{
            // textureOptions is currently only used for custom shaders,
            // which require both the shader read (for when multiple shaders
            // are chained) and render target (for the final output) usage.
            // Disabling either of these will lead to metal validation
            // errors in Xcode.
            .shader_read = true,
            .render_target = true,
        },
    };
}

pub inline fn samplerOptions(self: Metal) Sampler.Options {
    return .{
        .device = self.device.device,

        // These parameters match Shadertoy behaviors.
        .min_filter = .linear,
        .mag_filter = .linear,
        .s_address_mode = .clamp_to_edge,
        .t_address_mode = .clamp_to_edge,
    };
}

/// Pixel format for image texture options.
pub const ImageTextureFormat = enum {
    /// 1 byte per pixel grayscale.
    gray,
    /// 4 bytes per pixel RGBA.
    rgba,
    /// 4 bytes per pixel BGRA.
    bgra,

    fn toPixelFormat(
        self: ImageTextureFormat,
        srgb: bool,
    ) mtl.MTLPixelFormat {
        return switch (self) {
            .gray => if (srgb) .r8unorm_srgb else .r8unorm,
            .rgba => if (srgb) .rgba8unorm_srgb else .rgba8unorm,
            .bgra => if (srgb) .bgra8unorm_srgb else .bgra8unorm,
        };
    }
};

/// Returns the options to use when constructing textures for images.
pub inline fn imageTextureOptions(
    self: Metal,
    format: ImageTextureFormat,
    srgb: bool,
) Texture.Options {
    return .{
        .device = self.device.device,
        .pixel_format = format.toPixelFormat(srgb),
        .resource_options = .{
            // Indicate that the CPU writes to this resource but never reads it.
            .cpu_cache_mode = .write_combined,
            .storage_mode = self.device.default_storage_mode,
        },
        .usage = .{
            // We only need to read from this texture from a shader.
            .shader_read = true,
        },
    };
}

/// Initializes a Texture suitable for the provided font atlas.
pub fn initAtlasTexture(
    self: *const Metal,
    atlas: *const font.Atlas,
) Texture.Error!Texture {
    const pixel_format: mtl.MTLPixelFormat = switch (atlas.format) {
        .grayscale => .r8unorm,
        .bgra => .bgra8unorm_srgb,
        else => @panic("unsupported atlas format for Metal texture"),
    };

    return try Texture.init(
        .{
            .device = self.device.device,
            .pixel_format = pixel_format,
            .resource_options = .{
                // Indicate that the CPU writes to this resource but never reads it.
                .cpu_cache_mode = .write_combined,
                .storage_mode = self.device.default_storage_mode,
            },
            .usage = .{
                // We only need to read from this texture from a shader.
                .shader_read = true,
            },
        },
        atlas.size,
        atlas.size,
        null,
    );
}

/// Begin a frame.
pub inline fn beginFrame(
    self: *const Metal,
    /// Once the frame has been completed, the `frameCompleted` method
    /// on the renderer is called with the health status of the frame.
    renderer: *Renderer,
    /// The target is presented via the provided renderer's API when completed.
    target: *Target,
) !Frame {
    return try Frame.begin(.{ .queue = self.queue }, renderer, target);
}

// The test helpers below that are `pub` also serve the tests in generic.zig.

pub fn testDevice() Device {
    var device: Device = undefined;
    device.max_texture_size = 16384;
    return device;
}

/// The system's GPU, null without one. Loads Metal at runtime: the test
/// binary does not link it. The caller releases `device`.
pub fn testGpuDevice() ?Device {
    const dl = struct {
        extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
        extern "c" fn dlsym(handle: *anyopaque, symbol: [*:0]const u8) ?*anyopaque;
    };
    const lib = dl.dlopen("/System/Library/Frameworks/Metal.framework/Metal", 1) orelse return null;
    const create: *const fn () callconv(.c) ?*anyopaque = @ptrCast(@alignCast(
        dl.dlsym(lib, "MTLCreateSystemDefaultDevice") orelse return null,
    ));
    const device = objc.Object.fromId(create() orelse return null);
    return .{
        .device = device,
        .default_storage_mode = if (device.getProperty(bool, "hasUnifiedMemory")) .shared else .managed,
        .max_texture_size = 16384,
    };
}

/// A host-sized Metal API with a real layer and no GPU: the paths under test
/// touch only the layer, the host size and the fresh frame.
pub fn testMetal(device: *const Device) !Metal {
    return .{
        .layer = try IOSurfaceLayer.init(),
        .device = device,
        .queue = undefined,
        .blending = .native,
    };
}

pub fn testDeinit(self: *Metal) void {
    self.dropFresh();
    self.layer.release();
}

pub fn testSurface(width: c_int, height: c_int) !*IOSurface {
    return try IOSurface.init(.{
        .width = width,
        .height = height,
        .pixel_format = .@"32BGRA",
        .bytes_per_element = 4,
        .colorspace = null,
    });
}

/// The width of the frame the layer shows; null while it shows none.
fn testShownWidth(self: *const Metal) ?usize {
    const shown = self.layer.layer.getProperty(?*anyopaque, "contents") orelse return null;
    const surface: *IOSurface = @ptrCast(shown);
    return surface.getWidth();
}

/// A frame the renderer drew at `surface`'s size, with cells built for it.
pub fn testTarget(self: *const Metal, surface: *IOSurface) Target {
    return .{
        .surface = surface,
        .texture = undefined,
        .width = surface.getWidth(),
        .height = surface.getHeight(),
        .cells_fresh = true,
        .size_generation = self.sizeGeneration(),
    };
}

pub fn testIsMainThread() bool {
    return objc.getClass("NSThread").?.msgSend(bool, "isMainThread", .{});
}

/// What the present callback saw (the present callback tests): the last report and the number of calls.
const TestPresents = struct {
    calls: u32 = 0,
    last: apprt.Present = undefined,

    fn record(userdata: ?*anyopaque, report: *const apprt.Present) callconv(.c) void {
        const self: *TestPresents = @ptrCast(@alignCast(userdata.?));
        self.calls += 1;
        self.last = report.*;
    }
};

test "present callback: a present at size S reports S and the reason content" {
    const testing = std.testing;
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(80, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setHostDrawableSize(true, 80, 60);

    var presents: TestPresents = .{};
    metal.setPresentCallback(&TestPresents.record, &presents);
    // The renderer thread's next frame at the shown size S (output, an echo, a scroll): it goes to the layer off main,
    // and the callback reports S, the reason content and the frame's sequence number.
    try metal.present(testTarget(&metal, drawn), false);
    try testing.expectEqual(@as(u64, 1), metal.counters.off_main_presents.load(.acquire));
    try testing.expectEqual(@as(u32, 1), presents.calls);
    try testing.expectEqual(@as(u32, 80), presents.last.width_px);
    try testing.expectEqual(@as(u32, 60), presents.last.height_px);
    try testing.expectEqual(apprt.PresentReason.content, presents.last.reason);
    try testing.expectEqual(@as(u64, 1), presents.last.seq);
    try testing.expect(presents.last.host_time != 0);
}

test "present callback: a frame of a new size reports the reason resize, and a removed callback hears nothing" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const resized = try testSurface(120, 60);
    defer resized.release();
    const later = try testSurface(120, 60);
    defer later.release();

    var presents: TestPresents = .{};
    metal.setPresentCallback(&TestPresents.record, &presents);
    // The first frame (a display pass on main): nothing was shown, so it is a resize, with no renderer sequence.
    metal.layer.setSurfaceSync(shown);
    try testing.expectEqual(@as(u32, 1), presents.calls);
    try testing.expectEqual(apprt.PresentReason.resize, presents.last.reason);
    try testing.expectEqual(@as(u64, 0), presents.last.seq);

    // A new host size: its frame goes through the main thread (on main here, at once) and reports its size.
    metal.setHostDrawableSize(true, 120, 60);
    try metal.present(testTarget(&metal, resized), false);
    try testing.expectEqual(@as(u32, 2), presents.calls);
    try testing.expectEqual(@as(u32, 120), presents.last.width_px);
    try testing.expectEqual(apprt.PresentReason.resize, presents.last.reason);

    // Removed: the next frame still shows, and nothing is reported.
    metal.setPresentCallback(null, null);
    try metal.present(testTarget(&metal, later), false);
    try testing.expectEqual(@as(?usize, 120), testShownWidth(&metal));
    try testing.expectEqual(@as(u32, 2), presents.calls);
}

test "present callback: a frame dropped at the wrong size is not reported" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const stale = try testSurface(100, 60);
    defer stale.release();
    metal.layer.setSurfaceSync(shown);
    metal.setHostDrawableSize(true, 80, 60);

    var presents: TestPresents = .{};
    metal.setPresentCallback(&TestPresents.record, &presents);
    // A late frame of a size the host no longer has: the main-thread present drops it, so it never reaches the layer.
    try metal.present(testTarget(&metal, stale), false);
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&metal));
    try testing.expectEqual(@as(u32, 0), presents.calls);
}

test "present callback: a frame shown after the renderer goes is not reported" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const late = try testSurface(80, 60);
    defer late.release();

    var presents: TestPresents = .{};
    metal.setPresentCallback(&TestPresents.record, &presents);
    // The surface goes (`ghostty_surface_free`): its userdata may be freed once free returns, but a frame queued for
    // the main thread before it (`setSurfaceCallback`) can still reach the layer, which the embedder's view keeps.
    metal.prepareDeinit();
    metal.layer.setSurfaceSync(late);
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&metal));
    try testing.expectEqual(@as(u32, 0), presents.calls);
}

test "host present: a new host size asks no display pass while the embedder presents sizes" {
    const testing = std.testing;
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.layer.layer.msgSend(void, objc.sel("displayIfNeeded"), .{});
    try testing.expect(!metal.layer.layer.getProperty(bool, "needsDisplay"));

    metal.setHostDrawableSize(true, 120, 60);
    // No display pass: Core Animation never presents (or waits for) the new
    // size's frame on its own; the embedder shows it with its bounds.
    try testing.expect(!metal.layer.layer.getProperty(bool, "needsDisplay"));
}

test "host present: a frame of a new host size waits for its present until the embedder shows it" {
    const testing = std.testing;
    const HostFrame = apprt.HostFrame;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 80, 60);
    _ = metal.hostFrame(true);
    // At rest (the host size's frame is shown): nothing waits.
    try testing.expect(!metal.hostFrameWaits());

    metal.setHostDrawableSize(true, 120, 60);
    try testing.expect(metal.hostFrameWaits());
    // Drawn but not presented yet: it still waits (a newer update replaces it).
    try metal.present(testTarget(&metal, drawn), false);
    try testing.expect(metal.hostFrameWaits());
    try testing.expectEqual(HostFrame.presented, metal.hostFrame(true));
    try testing.expect(!metal.hostFrameWaits());
}

test "host present: nothing waits once the renderer shows the host size's frame itself" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(80, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 80, 60);
    _ = metal.hostFrame(true);
    metal.hostFrameCommitted();
    // A size drawn ahead, then back to the shown size with no embedder
    // present (a spring that ends at the bounds it has): the frame of that
    // size goes to the screen off main, and no embedder present follows.
    metal.setHostDrawableSize(true, 120, 60);
    metal.setHostDrawableSize(true, 80, 60);
    try testing.expect(metal.hostFrameWaits());
    try metal.present(testTarget(&metal, drawn), false);
    try testing.expectEqual(@as(u64, 1), metal.counters.off_main_presents.load(.acquire));
    // The host size's frame is on screen: no update draws unpaced any more.
    try testing.expect(!metal.hostFrameWaits());
}

test "host present: no frame waits for an embedder present by default" {
    const testing = std.testing;
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    metal.layer.setSurfaceSync(shown);
    metal.setHostDrawableSize(true, 120, 60);
    try testing.expect(!metal.hostFrameWaits());
}

test "host present: a new host size asks a display pass by default" {
    const testing = std.testing;
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    metal.layer.setSurfaceSync(shown);
    metal.layer.layer.msgSend(void, objc.sel("displayIfNeeded"), .{});
    try testing.expect(!metal.layer.layer.getProperty(bool, "needsDisplay"));

    metal.setHostDrawableSize(true, 120, 60);
    try testing.expect(metal.layer.layer.getProperty(bool, "needsDisplay"));
}

test "host present: the renderer never shows a frame of a new host size while the embedder presents sizes" {
    const testing = std.testing;
    // The main-thread present runs at once only on the main thread.
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);

    // The renderer completed the frame of the new size.
    try metal.present(testTarget(&metal, drawn), false);
    // The layer keeps the shown frame and its size; the new frame waits, as
    // the fresh frame, for the embedder's present.
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&metal));
    try testing.expectEqual(@as(?*IOSurface, drawn), metal.fresh.surface);
}

test "host present: a frame of a new host size that the embedder presents wakes no main-thread present" {
    // cmux FRAME OWNER S4, held key resize with 7 moving terminals (cmux24 job c33bd85dbb064376b348d0c2): each frame of a
    // new size went to the main queue, where setSurfaceCallback dropped it (the embedder shows it with its bounds): one
    // main-thread wake per moving terminal and frame, for nothing.
    const testing = std.testing;
    const HostFrame = apprt.HostFrame;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.layer.layer.setProperty("contentsScale", @as(f64, 1));
    metal.layer.layer.setProperty("bounds", macos.graphics.Rect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 80, .height = 60 },
    });
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);

    // The renderer completed the frame of the new size; the view keeps its old bounds until the embedder presents it.
    try metal.present(testTarget(&metal, drawn), false);
    try testing.expectEqual(@as(u64, 0), metal.counters.main_presents.load(.monotonic));
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&metal));
    // The frame waits for the embedder, which shows it in its transaction.
    try testing.expectEqual(HostFrame.presented, metal.hostFrame(true));
    try testing.expectEqual(@as(?usize, 120), testShownWidth(&metal));
}

test "host present: hold: hostFrame says whether the program drew the kept frame at its grid" {
    // cmux RESIZE P0 12: the embedder holds a new size's frame until the program redrew at its grid, for a bounded
    // number of refreshes. A frame of the size only (the program's last picture clipped or padded) is READY; one drawn
    // after the program's output at that grid is READY_PROGRAM.
    const testing = std.testing;
    const HostFrame = apprt.HostFrame;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const size_only = try testSurface(120, 60);
    defer size_only.release();
    const program = try testSurface(120, 60);
    defer program.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);

    try metal.present(testTarget(&metal, size_only), false);
    try testing.expectEqual(HostFrame.ready, metal.hostFrame(false));

    var target = testTarget(&metal, program);
    target.program_fresh = true;
    try metal.present(target, false);
    try testing.expectEqual(HostFrame.ready_program, metal.hostFrame(false));
    // A query shows nothing; a present shows the program's frame.
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&metal));
    try testing.expectEqual(HostFrame.presented, metal.hostFrame(true));
    const contents = metal.layer.layer.getProperty(?*anyopaque, "contents");
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(program)), contents);
}

test "host present: hold: a frame the program drew at its grid wakes the main-thread present" {
    // cmux RESIZE P0 12: while the embedder holds a new size for the program's redraw, the frame that has it must reach
    // the embedder's pre-commit pass at once: its main-queue block turns the main run loop. A frame of the size only
    // wakes nothing (cmux FRAME OWNER S4).
    const testing = std.testing;
    const HostFrame = apprt.HostFrame;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const size_only = try testSurface(120, 60);
    defer size_only.release();
    const program = try testSurface(120, 60);
    defer program.release();
    metal.layer.setSurfaceSync(shown);
    metal.layer.layer.setProperty("contentsScale", @as(f64, 1));
    metal.layer.layer.setProperty("bounds", macos.graphics.Rect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 80, .height = 60 },
    });
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);

    try metal.present(testTarget(&metal, size_only), false);
    try testing.expectEqual(@as(u64, 0), metal.counters.main_presents.load(.monotonic));

    var target = testTarget(&metal, program);
    target.program_fresh = true;
    try metal.present(target, false);
    try testing.expectEqual(@as(u64, 1), metal.counters.main_presents.load(.monotonic));
    // The main-thread present keeps the shown frame in the old bounds and keeps the frame for the embedder.
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&metal));
    try testing.expectEqual(HostFrame.ready_program, metal.hostFrame(false));
    try testing.expectEqual(HostFrame.presented, metal.hostFrame(true));
    try testing.expectEqual(@as(?usize, 120), testShownWidth(&metal));
}

test "host present: a kept frame that a host change dropped since its publish still goes through main" {
    // Review of this change (Codex FIX at 3d209283a): the frame of host size A was kept for the embedder, then the host
    // changed to B and back to A (each change drops the kept frame); the completion must not skip the main-thread
    // present for a frame that nothing keeps any more.
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.layer.layer.setProperty("contentsScale", @as(f64, 1));
    metal.layer.layer.setProperty("bounds", macos.graphics.Rect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 80, .height = 60 },
    });
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);
    const target = testTarget(&metal, drawn);
    metal.publishFresh(drawn, 1, false);
    try testing.expect(metal.embedderShowsKeptFrame(drawn, 1, target.size_generation));

    metal.setHostDrawableSize(true, 160, 60);
    metal.setHostDrawableSize(true, 120, 60);
    try testing.expect(!metal.embedderShowsKeptFrame(drawn, 1, target.size_generation));
}

test "host present: after a host change drops a skipped frame, the new size's frame replaces it" {
    // Review of this change (Codex FIX at 17ccbcfea): the completion skipped the main-thread present of a kept frame
    // of host size A; then the host went to B and back to A (each change drops the kept frame) and the embedder gave
    // the view A bounds without a present. No stale frame shows for the second A (the kept-frame rule): the layer keeps
    // its last frame (PENDING), and the renderer's frame of the second A presents itself through main.
    const testing = std.testing;
    const HostFrame = apprt.HostFrame;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const first = try testSurface(120, 60);
    defer first.release();
    const second = try testSurface(120, 60);
    defer second.release();
    metal.layer.setSurfaceSync(shown);
    metal.layer.layer.setProperty("contentsScale", @as(f64, 1));
    metal.layer.layer.setProperty("bounds", macos.graphics.Rect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 80, .height = 60 },
    });
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);
    try metal.present(testTarget(&metal, first), false);
    try testing.expectEqual(@as(u64, 0), metal.counters.main_presents.load(.monotonic));

    metal.setHostDrawableSize(true, 160, 60);
    metal.setHostDrawableSize(true, 120, 60);
    metal.layer.layer.setProperty("bounds", macos.graphics.Rect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 120, .height = 60 },
    });
    try testing.expectEqual(HostFrame.pending, metal.hostFrame(false));
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&metal));

    // The renderer drew the second A at once (a resize draws now): its frame fits the bounds and presents itself.
    try metal.present(testTarget(&metal, second), false);
    try testing.expectEqual(@as(u64, 1), metal.counters.main_presents.load(.monotonic));
    const contents = metal.layer.layer.getProperty(?*anyopaque, "contents");
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(second)), contents);
}

test "host present: a frame for bounds the embedder already set presents itself through main" {
    // The embedder gave the view the new bounds without a present (a size that waited too long takes its bounds
    // anyway): the frame drawn for them goes to the screen through main when it completes.
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);
    metal.layer.layer.setProperty("contentsScale", @as(f64, 1));
    metal.layer.layer.setProperty("bounds", macos.graphics.Rect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 120, .height = 60 },
    });

    try metal.present(testTarget(&metal, drawn), false);
    try testing.expectEqual(@as(u64, 1), metal.counters.main_presents.load(.monotonic));
    try testing.expectEqual(@as(?usize, 120), testShownWidth(&metal));
}

test "host present: a frame of a size the host no longer has still goes through main while the embedder presents sizes" {
    // Not kept for the embedder (the host size changed while it was drawn), so nothing else can show it: the main
    // thread's present rechecks the host size when it runs (the host can have its size again by then, A->B->A).
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);
    const target = testTarget(&metal, drawn);
    metal.setHostDrawableSize(true, 160, 60);

    try metal.present(target, false);
    try testing.expectEqual(@as(u64, 1), metal.counters.main_presents.load(.monotonic));
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&metal));
    try testing.expectEqual(@as(?*IOSurface, null), metal.fresh.surface);
}

test "host present: a frame of a size the host no longer has still goes through main by default" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setHostDrawableSize(true, 120, 60);
    const target = testTarget(&metal, drawn);
    metal.setHostDrawableSize(true, 160, 60);

    try metal.present(target, false);
    try testing.expectEqual(@as(u64, 1), metal.counters.main_presents.load(.monotonic));
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&metal));
}

test "host present: the renderer shows a frame of a new host size by default" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setHostDrawableSize(true, 120, 60);

    try metal.present(testTarget(&metal, drawn), false);
    try testing.expectEqual(@as(?usize, 120), testShownWidth(&metal));
}

test "host present: a first frame presents itself while the embedder presents sizes" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);

    // Nothing is shown yet: there is no size to keep.
    try metal.present(testTarget(&metal, drawn), false);
    try testing.expectEqual(@as(?usize, 120), testShownWidth(&metal));
}

test "host present: a frame at the shown size goes to the screen off main while the embedder presents sizes" {
    const testing = std.testing;
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(120, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);
    // The embedder committed its last change: frames at the shown size may go off main.
    metal.hostFrameCommitted();

    // A content-only frame (a terminal echo) needs no geometry change.
    try metal.present(testTarget(&metal, drawn), false);
    const contents = metal.layer.layer.getProperty(?*anyopaque, "contents");
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(drawn)), contents);
    try testing.expectEqual(@as(u64, 1), metal.counters.off_main_presents.load(.monotonic));
}

test "host present: a frame at the shown size goes through main until the embedder reports its commit" {
    // Independent review of #75 (finding 1): a frame kept for the embedder at the size the layer already shows is not
    // one the embedder presents with new bounds (hostFrame answers SHOWN for it): it must go through main while the
    // embedder's last change is not reported committed (setSurfaceOffMain refuses it then), never be skipped.
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(120, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);

    try metal.present(testTarget(&metal, drawn), false);
    try testing.expectEqual(@as(u64, 0), metal.counters.off_main_presents.load(.monotonic));
    try testing.expectEqual(@as(u64, 1), metal.counters.main_presents.load(.monotonic));
    const contents = metal.layer.layer.getProperty(?*anyopaque, "contents");
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(drawn)), contents);
}

test "host present: hostFrame reports the frame drawn for a new host size and shows it in the caller's transaction" {
    const testing = std.testing;
    const HostFrame = apprt.HostFrame;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);
    try metal.present(testTarget(&metal, drawn), false);

    // A query shows nothing.
    try testing.expectEqual(HostFrame.ready, metal.hostFrame(false));
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&metal));
    // A present shows the frame now; the embedder gives the view its new
    // bounds in the same transaction.
    try testing.expectEqual(HostFrame.presented, metal.hostFrame(true));
    try testing.expectEqual(@as(?usize, 120), testShownWidth(&metal));
    try testing.expectEqual(@as(u64, 1), metal.counters.fresh_presents.load(.monotonic));
    // Nothing is left to show for this size.
    try testing.expectEqual(HostFrame.shown, metal.hostFrame(true));
}

test "host present: hostFrame keeps the shown frame until the renderer drew the new host size" {
    const testing = std.testing;
    const HostFrame = apprt.HostFrame;
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);

    try testing.expectEqual(HostFrame.pending, metal.hostFrame(false));
    try testing.expectEqual(HostFrame.pending, metal.hostFrame(true));
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&metal));
    // Only a present that kept the shown frame counts as late.
    try testing.expectEqual(@as(u64, 1), metal.counters.late.load(.monotonic));
}

test "host present: hostFrame reports nothing to keep, held frames and a hidden surface" {
    const testing = std.testing;
    const HostFrame = apprt.HostFrame;
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);

    // Not host-sized: the target follows the bounds.
    try testing.expectEqual(HostFrame.none, metal.hostFrame(true));
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);
    // Nothing shown yet: the first frame presents itself.
    try testing.expectEqual(HostFrame.none, metal.hostFrame(true));
    const shown = try testSurface(80, 60);
    defer shown.release();
    metal.layer.setSurfaceSync(shown);
    // Synchronized output or a restore holds frame updates: no frame can come now.
    metal.setFramesHeld(true);
    try testing.expectEqual(HostFrame.held, metal.hostFrame(false));
    try testing.expectEqual(HostFrame.held, metal.hostFrame(true));
    metal.setFramesHeld(false);
    // A hidden surface draws nothing until it is shown again.
    metal.setVisibleHint(false);
    try testing.expectEqual(HostFrame.hidden, metal.hostFrame(true));
    try testing.expectEqual(@as(?usize, 80), testShownWidth(&metal));
}

test "host present: a frame that reaches the main thread late never replaces the one the embedder showed" {
    const testing = std.testing;
    const HostFrame = apprt.HostFrame;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const stale = try testSurface(120, 60);
    defer stale.release();
    const fresh = try testSurface(120, 60);
    defer fresh.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);

    // The renderer drew the new size twice: first with the cells of the old
    // size (present sequence 1), then with cells built for it (sequence 2).
    var stale_target = testTarget(&metal, stale);
    stale_target.cells_fresh = false;
    try metal.present(stale_target, false);
    try metal.present(testTarget(&metal, fresh), false);
    try testing.expectEqual(HostFrame.presented, metal.hostFrame(true));

    // The older frame's main-thread present runs after that (a block queued
    // before it): it must not replace the newer frame.
    try metal.layer.setSurface(stale, 1);
    const contents = metal.layer.layer.getProperty(?*anyopaque, "contents");
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(fresh)), contents);
}

test "host present: back to the renderer, a frame drawn for the host size goes to the screen" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);
    try metal.present(testTarget(&metal, drawn), false);

    metal.setEmbedderPresents(false);
    try testing.expectEqual(@as(?usize, 120), testShownWidth(&metal));
}

test "host present: a refused present keeps the next frame of the host size publishing" {
    const testing = std.testing;
    const HostFrame = apprt.HostFrame;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const newer = try testSurface(80, 60);
    defer newer.release();
    const drawn = try testSurface(120, 60);
    defer drawn.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);
    try metal.present(testTarget(&metal, drawn), false);
    // The layer shows a newer frame (of the old size) than the one drawn for the
    // host size, so the present refuses it.
    try testing.expect(metal.layer.setSurfacePresented(newer, 50));

    try testing.expectEqual(HostFrame.pending, metal.hostFrame(true));
    // The next frame at the host size must publish for the next present.
    try testing.expect(metal.fresh.armed.load(.acquire));
}

test "host present: the old present calls follow the embedder's ordered present" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const stale = try testSurface(120, 60);
    defer stale.release();
    const fresh = try testSurface(120, 60);
    defer fresh.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);
    metal.setHostDrawableSize(true, 120, 60);
    var stale_target = testTarget(&metal, stale);
    stale_target.cells_fresh = false;
    try metal.present(stale_target, false);
    try metal.present(testTarget(&metal, fresh), false);

    // ghostty_surface_present_host_frame(_ready) while the embedder presents sizes.
    try testing.expect(metal.presentHostSizedWait(true));
    try metal.layer.setSurface(stale, 1);
    const contents = metal.layer.layer.getProperty(?*anyopaque, "contents");
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(fresh)), contents);
}

/// Runs the blocks that wait on the main queue. Main thread.
pub fn testDrainMain() void {
    const date = objc.getClass("NSDate").?.msgSend(objc.Object, "dateWithTimeIntervalSinceNow:", .{@as(f64, 0.02)});
    const loop = objc.getClass("NSRunLoop").?.msgSend(objc.Object, "mainRunLoop", .{});
    loop.msgSend(void, "runUntilDate:", .{date.value});
}

/// The GPU completion thread's present of `target`, from a thread of its own.
pub fn testPresentOffMain(metal: *Metal, target: Target) !void {
    const Completion = struct {
        fn run(m: *Metal, t: Target) void {
            const pool = objc.AutoreleasePool.init();
            defer pool.deinit();
            m.present(t, false) catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, Completion.run, .{ metal, target });
    thread.join();
}

test "swap chain: the shown frame is never drawn into, and the one it replaced only once the next is shown" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const a = try testSurface(80, 60);
    defer a.release();
    const b = try testSurface(80, 60);
    defer b.release();
    const c = try testSurface(80, 60);
    defer c.release();
    const target_a = testTarget(&metal, a);
    const target_b = testTarget(&metal, b);
    const target_c = testTarget(&metal, c);

    try testing.expectEqual(swap_slots.Use.free, metal.targetUse(&target_a));
    try metal.present(target_a, true);
    try testing.expectEqual(swap_slots.Use.shown, metal.targetUse(&target_a));
    try testing.expectEqual(swap_slots.Use.free, metal.targetUse(&target_b));

    try metal.present(target_b, true);
    // The screen shows it until this change is committed and drawn.
    try testing.expectEqual(swap_slots.Use.replaced, metal.targetUse(&target_a));
    try testing.expectEqual(swap_slots.Use.shown, metal.targetUse(&target_b));

    try metal.present(target_c, true);
    try testing.expectEqual(swap_slots.Use.free, metal.targetUse(&target_a));
    try testing.expectEqual(swap_slots.Use.replaced, metal.targetUse(&target_b));
    try testing.expectEqual(swap_slots.Use.shown, metal.targetUse(&target_c));

    // Something else reads it (the system, for the screen).
    a.retainInUse();
    try testing.expectEqual(swap_slots.Use.held, metal.targetUse(&target_a));
    a.releaseInUse();
    try testing.expectEqual(swap_slots.Use.free, metal.targetUse(&target_a));
}

test "swap chain: the newest frame that waits for the main thread is told apart until it is shown" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const waiting = try testSurface(80, 60);
    defer waiting.release();
    const dropped = try testSurface(100, 60);
    defer dropped.release();
    metal.layer.layer.setProperty("contentsScale", @as(f64, 1));
    metal.layer.layer.setProperty("bounds", graphics.Rect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 80, .height = 60 },
    });
    metal.layer.setSurfaceSync(shown);

    // The iPhone's path: the frame completed, the main thread is busy.
    const target = testTarget(&metal, waiting);
    const wrong_size = testTarget(&metal, dropped);
    try testPresentOffMain(&metal, target);
    try testing.expectEqual(swap_slots.Use.waiting, metal.targetUse(&target));
    try testPresentOffMain(&metal, wrong_size);
    try testing.expectEqual(swap_slots.Use.held, metal.targetUse(&target));
    try testing.expectEqual(swap_slots.Use.waiting, metal.targetUse(&wrong_size));

    testDrainMain();
    try testing.expectEqual(swap_slots.Use.shown, metal.targetUse(&target));
    // A frame the main thread dropped is not waited for.
    try testing.expectEqual(swap_slots.Use.free, metal.targetUse(&wrong_size));

    // Shown, then replaced: it does not wait again.
    metal.layer.setSurfaceSync(shown);
    try testing.expectEqual(swap_slots.Use.replaced, metal.targetUse(&target));
    metal.layer.setSurfaceSync(waiting);
    metal.layer.setSurfaceSync(shown);
    metal.layer.setSurfaceSync(dropped);
    waiting.retainInUse();
    defer waiting.releaseInUse();
    try testing.expectEqual(swap_slots.Use.held, metal.targetUse(&target));
}

test "swap chain: an older frame that waits for the main thread never replaces one the main thread drew" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const older = try testSurface(80, 60);
    defer older.release();
    const drawn = try testSurface(80, 60);
    defer drawn.release();
    metal.layer.layer.setProperty("contentsScale", @as(f64, 1));
    metal.layer.layer.setProperty("bounds", graphics.Rect{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = 80, .height = 60 },
    });

    const older_target = testTarget(&metal, older);
    const drawn_target = testTarget(&metal, drawn);
    try testPresentOffMain(&metal, older_target);
    try metal.present(drawn_target, true);
    testDrainMain();
    try testing.expectEqual(swap_slots.Use.shown, metal.targetUse(&drawn_target));
    try testing.expectEqual(swap_slots.Use.free, metal.targetUse(&older_target));
}

test "swap chain: a frame kept for the embedder's present waits until it is shown or dropped" {
    const testing = std.testing;
    const HostFrame = apprt.HostFrame;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const kept = try testSurface(120, 60);
    defer kept.release();
    const stale = try testSurface(140, 60);
    defer stale.release();
    metal.layer.setSurfaceSync(shown);
    metal.setEmbedderPresents(true);

    metal.setHostDrawableSize(true, 120, 60);
    const kept_target = testTarget(&metal, kept);
    try metal.present(kept_target, false);
    try testing.expectEqual(swap_slots.Use.waiting, metal.targetUse(&kept_target));
    try testing.expectEqual(HostFrame.presented, metal.hostFrame(true));
    try testing.expectEqual(swap_slots.Use.shown, metal.targetUse(&kept_target));

    metal.setHostDrawableSize(true, 140, 60);
    const stale_target = testTarget(&metal, stale);
    try metal.present(stale_target, false);
    try testing.expectEqual(swap_slots.Use.waiting, metal.targetUse(&stale_target));
    metal.setHostDrawableSize(true, 160, 60);
    try testing.expectEqual(swap_slots.Use.free, metal.targetUse(&stale_target));
}

test "swap chain: a frame shown off the main thread is recorded as shown" {
    const testing = std.testing;
    try testing.expect(testIsMainThread());
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = testDevice();
    var metal = try testMetal(&device);
    defer testDeinit(&metal);
    const shown = try testSurface(80, 60);
    defer shown.release();
    const echo = try testSurface(80, 60);
    defer echo.release();
    metal.layer.setSurfaceSync(shown);
    metal.setHostDrawableSize(true, 80, 60);

    const shown_target = testTarget(&metal, shown);
    const echo_target = testTarget(&metal, echo);
    try testPresentOffMain(&metal, echo_target);
    try testing.expectEqual(@as(u64, 1), metal.counters.off_main_presents.load(.monotonic));
    try testing.expectEqual(swap_slots.Use.replaced, metal.targetUse(&shown_target));
    try testing.expectEqual(swap_slots.Use.shown, metal.targetUse(&echo_target));
}
