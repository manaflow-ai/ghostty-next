const std = @import("std");
const build_config = @import("../build_config.zig");
const terminal = @import("../terminal/main.zig");

/// ContentScale is the ratio between the current DPI and the platform's
/// default DPI. This is used to determine how much certain rendered elements
/// need to be scaled up or down.
pub const ContentScale = struct {
    x: f32,
    y: f32,
};

/// The size of the surface in pixels.
pub const SurfaceSize = struct {
    width: u32,
    height: u32,

    pub fn eql(self: *const SurfaceSize, other: *const SurfaceSize) bool {
        return self.width == other.width and self.height == other.height;
    }
};

/// The position of the cursor in pixels.
pub const CursorPos = struct {
    x: f32,
    y: f32,
};

/// Input Method Editor (IME) position.
pub const IMEPos = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
};

/// The clipboard type.
///
/// If this is changed, you must also update ghostty.h
pub const Clipboard = enum(Backing) {
    standard = 0, // ctrl+c/v
    selection = 1,
    primary = 2,

    // Our backing isn't is as small as we can in Zig, but a full
    // C int if we're binding to C APIs.
    const Backing = switch (build_config.app_runtime) {
        .gtk => c_int,
        else => u2,
    };

    /// Make this a valid gobject if we're in a GTK environment.
    pub const getGObjectType = switch (build_config.app_runtime) {
        .gtk => @import("gobject").ext.defineEnum(
            Clipboard,
            .{ .name = "GhosttyApprtClipboard" },
        ),

        .none => void,
    };
};

pub const ClipboardContent = struct {
    mime: [:0]const u8,
    data: [:0]const u8,
};

pub const ClipboardRequestType = enum(u8) {
    paste,
    osc_52_read,
    osc_52_write,
    kitty_read,
    kitty_write,
    list,
};

/// The result of starting a clipboard read request. This only reports
/// facts about the clipboard; how each state is answered on the wire
/// (if at all) is up to the protocol handling of the requester.
///
/// If this is changed, you must also update ghostty.h
pub const ClipboardReadResult = enum(c_int) {
    /// The request was started and will be completed asynchronously
    /// via the core surface completeClipboardRequest API.
    started = 0,

    /// The clipboard exists but has no contents the apprt can serve
    /// (e.g. no text-like data). The request was not started.
    unavailable = 1,

    /// The clipboard itself can't be read (e.g. a primary selection on
    /// a platform without one). The request was not started.
    unsupported = 2,
};

/// Clipboard request. This is used to request clipboard contents and must
/// be sent as a response to a ClipboardRequest event.
pub const ClipboardRequest = union(ClipboardRequestType) {
    /// A direct paste of clipboard contents.
    paste: Clipboard,

    /// A request to read clipboard contents via OSC 52.
    osc_52_read: Clipboard,

    /// A request to write clipboard contents via OSC 52.
    osc_52_write: Clipboard,

    /// A request to read clipboard contents via the Kitty clipboard
    /// protocol (OSC 5522).
    kitty_read: *KittyRead,

    /// A request to write clipboard contents via the Kitty clipboard
    /// protocol (OSC 5522), carrying a fully committed transaction.
    kitty_write: *KittyWrite,

    /// A request to list the available clipboard MIME types without
    /// reading any of their data.
    list: Clipboard,

    /// State for one in-flight Kitty clipboard protocol read. This is
    /// created on the IO thread and completed on the app thread, so it
    /// owns all of its memory: everything, including the struct itself,
    /// is allocated from the arena.
    pub const KittyRead = struct {
        arena: std.heap.ArenaAllocator,

        /// The clipboard being read. The protocol can only name the
        /// standard clipboard or the primary selection.
        location: Clipboard,

        /// The requested MIME types in request order, already capped at
        /// terminal.kitty.clipboard.max_read_mimes by the sender. Only
        /// these representations may be served in the response. The
        /// values are sentinel-terminated so they can cross a C apprt
        /// boundary without copies.
        mimes: []const [:0]const u8,

        /// True when the targets ('.') listing was requested.
        list: bool,

        /// The sanitized request id, echoed in every response packet.
        id: []const u8,

        /// The effective session password, empty when the request had
        /// none. A non-empty password means the user's decision may be
        /// remembered as a session grant.
        pw: []const u8,

        /// The human friendly name of the requesting program, shown in
        /// permission prompts. Empty when absent. Sentinel-terminated
        /// so it can cross a C apprt boundary without copies.
        name: [:0]const u8,

        /// True when a stored session grant already covers this
        /// request, so any permission prompt is skipped.
        granted: bool,

        /// The response terminator, matching the request's.
        terminator: terminal.osc.Terminator,

        pub fn destroy(self: *KittyRead) void {
            // The struct itself lives in the arena, so move the arena
            // out before tearing it down.
            var arena = self.arena;
            arena.deinit();
        }
    };

    /// State for one committed Kitty clipboard protocol write
    /// transaction. Like KittyRead, this is created on the IO thread
    /// and completed on the app thread, so everything, including the
    /// struct itself, is allocated from the arena.
    pub const KittyWrite = struct {
        arena: std.heap.ArenaAllocator,

        /// The clipboard being written. The protocol can only name the
        /// standard clipboard or the primary selection.
        location: Clipboard,

        /// The committed representations. These are the authoritative
        /// contents of the write: completions apply these rather than
        /// any contents echoed back by the apprt. The values are
        /// sentinel-terminated so they can cross a C apprt boundary
        /// without copies; data is binary-safe via its length.
        contents: []const ClipboardContent,

        /// The sanitized request id, echoed in every response packet.
        id: []const u8,

        /// The effective session password, empty when the request had
        /// none. A non-empty password means the user's decision may be
        /// remembered as a session grant.
        pw: []const u8,

        /// The human friendly name of the requesting program, shown in
        /// permission prompts. Empty when absent. Sentinel-terminated
        /// so it can cross a C apprt boundary without copies.
        name: [:0]const u8,

        /// True when a stored session grant already covers this
        /// request, so any permission prompt is skipped.
        granted: bool,

        /// The response terminator, matching the request's.
        terminator: terminal.osc.Terminator,

        /// False when another terminal core owns the protocol and sends
        /// the status packets: the surface applies the write but writes
        /// no status to the pty. See
        /// termio.Options.suppress_terminal_responses.
        reply: bool = true,

        pub fn destroy(self: *KittyWrite) void {
            // The struct itself lives in the arena, so move the arena
            // out before tearing it down.
            var arena = self.arena;
            arena.deinit();
        }
    };

    /// Make this a valid gobject if we're in a GTK environment.
    pub const getGObjectType = switch (build_config.app_runtime) {
        .gtk => @import("gobject").ext.defineBoxed(
            ClipboardRequest,
            .{ .name = "GhosttyClipboardRequest" },
        ),

        .none => void,
    };
};

/// The color scheme in use (light vs dark).
pub const ColorScheme = enum(u2) {
    light = 0,
    dark = 1,
};

/// Selection information
pub const Selection = struct {
    /// Top-left point of the selection in the viewport in scaled
    /// window pixels. (0,0) is the top-left of the window.
    tl_x_px: f64,
    tl_y_px: f64,

    /// The offset of the selection start in cells from the top-left
    /// of the viewport.
    ///
    /// This is a strange metric but its used by macOS.
    offset_start: u32,
    offset_len: u32,
};

/// Who owns the terminal byte stream of an embedded surface.
///
/// If this is changed, you must also update ghostty.h
/// (ghostty_surface_io_mode_e).
pub const SurfaceIoMode = enum(c_int) {
    /// Ghostty starts the command in a pty it owns.
    exec = 0,

    /// The embedder owns the byte stream. Output arrives through
    /// ghostty_surface_process_output, input and parser replies go to
    /// the surface's io_write_cb.
    manual = 1,

    /// Like manual, but another terminal core owns the terminal protocol
    /// and answers queries. Parser replies and reports are dropped; only
    /// user input goes to io_write_cb.
    manual_mirror = 2,
};

/// The terminal grid of an embedded surface and its lock, as returned by
/// ghostty_surface_grid.
///
/// If this is changed, you must also update ghostty.h
/// (ghostty_surface_grid_s).
pub const SurfaceGrid = extern struct {
    /// True after ghostty_surface_set_grid locked the grid.
    locked: bool,
    columns: u16,
    rows: u16,
    /// The generation of the last accepted lock, 0 when unlocked.
    generation: u64,
};

/// The header of a surface's screen digest, as written by
/// ghostty_surface_screen_digest (terminal/screen_digest.zig).
///
/// If this is changed, you must also update ghostty.h
/// (ghostty_surface_screen_digest_s).
pub const SurfaceScreenDigest = extern struct {
    /// The digest algorithm version (GHOSTTY_SURFACE_SCREEN_DIGEST_VERSION).
    version: u32,
    /// The active screen is the alternate screen.
    alternate: bool,
    columns: u16,
    rows: u16,
    /// The cursor within the active area.
    cursor_x: u16,
    cursor_y: u16,
};

/// Which part of a terminal snapshot an embedded surface encodes or
/// restores.
///
/// If this is changed, you must also update ghostty.h
/// (ghostty_surface_snapshot_phase_e).
pub const SurfaceSnapshotPhase = enum(c_int) {
    /// The renderable prefix: envelope through the READY marker.
    ready = 0,

    /// The bytes after READY: history pages through the FINISH marker.
    history = 1,

    /// READY followed by HISTORY: one complete snapshot.
    complete = 2,
};

test "ghostty.h SurfaceSnapshotPhase" {
    try @import("../lib/enum.zig").checkGhosttyHEnum(
        SurfaceSnapshotPhase,
        "GHOSTTY_SURFACE_SNAPSHOT_",
    );
}

/// The result of ghostty_surface_restore_snapshot_local_history.
///
/// If this is changed, you must also update ghostty.h
/// (ghostty_surface_local_history_result_e).
pub const SurfaceLocalHistoryResult = enum(c_int) {
    /// Nothing changed: not a manual surface, a malformed READY prefix,
    /// bytes after READY, a bad digest length or a failed decode.
    @"error" = -1,

    /// The READY terminal with the surface's own reflowed history.
    restored = 0,

    /// The READY terminal without history; ask the owner for HISTORY.
    mismatch = 1,
};

/// Who shows the frame of a new host size of a host-sized macOS surface
/// (ghostty_surface_set_host_present).
///
/// If this is changed, you must also update ghostty.h
/// (ghostty_host_present_e).
pub const HostPresent = enum(c_int) {
    /// The renderer (default).
    renderer = 0,
    /// The embedder, with ghostty_surface_host_frame.
    embedder = 1,
};

test "ghostty.h HostPresent" {
    try @import("../lib/enum.zig").checkGhosttyHEnum(
        HostPresent,
        "GHOSTTY_HOST_PRESENT_",
    );
}

/// What an embedder that presents host sizes can show for a host-sized macOS
/// surface (ghostty_surface_set_host_present, ghostty_surface_host_frame).
///
/// If this is changed, you must also update ghostty.h
/// (ghostty_host_frame_e).
pub const HostFrame = enum(c_int) {
    /// Nothing to keep: not host-sized, not macOS, or no frame shown yet
    /// (the first frame presents itself).
    none = 0,
    /// The surface does not draw (occluded): no frame comes until it is
    /// shown again.
    hidden = 1,
    /// The layer shows a frame at the host size.
    shown = 2,
    /// A query: the renderer drew the host size's frame, not shown yet.
    ready = 3,
    /// That frame is the layer's contents now, in the caller's Core
    /// Animation transaction.
    presented = 4,
    /// Not drawn yet: the layer keeps the frame it shows.
    pending = 5,
    /// Frame updates are held (synchronized output, a restore): no frame
    /// can come now, and the layer keeps the frame it shows.
    held = 6,
    /// A query: the renderer drew the host size's frame after the program's
    /// PTY output at that size's grid, not shown yet. `ready` is then a frame
    /// of the size only (the program's last picture clipped or padded).
    ready_program = 7,
};

test "ghostty.h HostFrame" {
    try @import("../lib/enum.zig").checkGhosttyHEnum(
        HostFrame,
        "GHOSTTY_HOST_FRAME_",
    );
}

/// Why a frame reached a surface's layer (ghostty_surface_present_s).
///
/// If this is changed, you must also update ghostty.h
/// (ghostty_present_reason_e).
pub const PresentReason = enum(c_int) {
    /// The same pixel size as the frame the layer showed before it.
    content = 0,
    /// Another pixel size than the frame shown before it, or the first frame.
    resize = 1,
};

test "present callback: ghostty.h PresentReason" {
    try @import("../lib/enum.zig").checkGhosttyHEnum(
        PresentReason,
        "GHOSTTY_PRESENT_",
    );
}

/// One frame that became a surface layer's contents (ghostty.h
/// ghostty_surface_present_s).
pub const Present = extern struct {
    width_px: u32,
    height_px: u32,
    reason: PresentReason,
    /// The renderer's present sequence number; 0 for a main-thread draw.
    seq: u64,
    /// mach_absolute_time() just after the frame became the contents.
    host_time: u64,
};

/// ghostty.h ghostty_surface_present_cb: called on the presenting thread,
/// never blocks, never calls into Ghostty.
pub const PresentCallback = *const fn (?*anyopaque, *const Present) callconv(.c) void;

test "present callback: ghostty.h present struct" {
    const testing = std.testing;
    const c = @import("ghostty-h");
    const T = c.ghostty_surface_present_s;
    try testing.expectEqual(@offsetOf(Present, "width_px"), @offsetOf(T, "width_px"));
    try testing.expectEqual(@offsetOf(Present, "height_px"), @offsetOf(T, "height_px"));
    try testing.expectEqual(@offsetOf(Present, "reason"), @offsetOf(T, "reason"));
    try testing.expectEqual(@offsetOf(Present, "seq"), @offsetOf(T, "seq"));
    try testing.expectEqual(@offsetOf(Present, "host_time"), @offsetOf(T, "host_time"));
    try testing.expectEqual(@sizeOf(Present), @sizeOf(T));
}

test "ghostty.h SurfaceLocalHistoryResult" {
    try @import("../lib/enum.zig").checkGhosttyHEnum(
        SurfaceLocalHistoryResult,
        "GHOSTTY_SURFACE_LOCAL_HISTORY_",
    );
}

test "ghostty.h history digest length and version" {
    const c = @import("ghostty-h");
    try std.testing.expectEqual(
        @as(usize, terminal.history_digest.len),
        @as(usize, c.GHOSTTY_SURFACE_HISTORY_DIGEST_LEN),
    );
    try std.testing.expectEqual(
        @as(u32, terminal.history_digest.version),
        @as(u32, c.GHOSTTY_SURFACE_HISTORY_DIGEST_VERSION),
    );
}

test "ghostty.h scrollbar" {
    const testing = std.testing;
    const c = @import("ghostty-h");
    const T = c.ghostty_action_scrollbar_s;
    const S = terminal.Scrollbar.C;
    try testing.expectEqual(@offsetOf(S, "total"), @offsetOf(T, "total"));
    try testing.expectEqual(@offsetOf(S, "offset"), @offsetOf(T, "offset"));
    try testing.expectEqual(@offsetOf(S, "len"), @offsetOf(T, "len"));
    try testing.expectEqual(@offsetOf(S, "dropped"), @offsetOf(T, "dropped"));
    try testing.expectEqual(@sizeOf(S), @sizeOf(T));
}

test "ghostty.h surface grid" {
    const testing = std.testing;
    const c = @import("ghostty-h");
    const T = c.ghostty_surface_grid_s;
    try testing.expectEqual(@offsetOf(SurfaceGrid, "locked"), @offsetOf(T, "locked"));
    try testing.expectEqual(@offsetOf(SurfaceGrid, "columns"), @offsetOf(T, "columns"));
    try testing.expectEqual(@offsetOf(SurfaceGrid, "rows"), @offsetOf(T, "rows"));
    try testing.expectEqual(@offsetOf(SurfaceGrid, "generation"), @offsetOf(T, "generation"));
    try testing.expectEqual(@sizeOf(SurfaceGrid), @sizeOf(T));
}

test "ghostty.h screen digest" {
    const testing = std.testing;
    const c = @import("ghostty-h");
    const T = c.ghostty_surface_screen_digest_s;
    const S = SurfaceScreenDigest;
    try testing.expectEqual(@offsetOf(S, "version"), @offsetOf(T, "version"));
    try testing.expectEqual(@offsetOf(S, "alternate"), @offsetOf(T, "alternate"));
    try testing.expectEqual(@offsetOf(S, "columns"), @offsetOf(T, "columns"));
    try testing.expectEqual(@offsetOf(S, "rows"), @offsetOf(T, "rows"));
    try testing.expectEqual(@offsetOf(S, "cursor_x"), @offsetOf(T, "cursor_x"));
    try testing.expectEqual(@offsetOf(S, "cursor_y"), @offsetOf(T, "cursor_y"));
    try testing.expectEqual(@sizeOf(S), @sizeOf(T));
    try testing.expectEqual(
        @as(u32, terminal.screen_digest.version),
        @as(u32, c.GHOSTTY_SURFACE_SCREEN_DIGEST_VERSION),
    );
}

test "ghostty.h SurfaceIoMode" {
    try @import("../lib/enum.zig").checkGhosttyHEnum(
        SurfaceIoMode,
        "GHOSTTY_SURFACE_IO_",
    );
}

test "ghostty.h surface config IO fields" {
    // The fields are appended after `context` in both ghostty.h and
    // embedded.Surface.Options. The offsets below are the 64-bit layout,
    // which embedded.zig checks at comptime on the Zig side.
    if (@sizeOf(usize) != 8) return error.SkipZigTest;

    const testing = std.testing;
    const c = @import("ghostty-h");
    const T = c.ghostty_surface_config_s;
    try testing.expectEqual(@as(usize, 84), @offsetOf(T, "context"));
    try testing.expectEqual(@as(usize, 88), @offsetOf(T, "io_mode"));
    try testing.expectEqual(@as(usize, 96), @offsetOf(T, "io_write_cb"));
    try testing.expectEqual(@as(usize, 104), @offsetOf(T, "io_write_userdata"));
    try testing.expectEqual(@as(usize, 112), @sizeOf(T));
}
