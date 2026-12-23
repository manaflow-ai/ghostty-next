//! Primary terminal IO ("termio") state. This maintains the terminal state,
//! pty, subprocess, etc. This is flexible enough to be used in environments
//! that don't have a pty and simply provides the input/output using raw
//! bytes.
pub const Termio = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const EnvMap = std.process.Environ.Map;
const posix = std.posix;
const termio = @import("../termio.zig");
const StreamHandler = @import("stream_handler.zig").StreamHandler;
const PastRows = @import("past_rows.zig").PastRows;
const terminalpkg = @import("../terminal/main.zig");
const global = @import("../global.zig");
const xev = global.xev;
const renderer = @import("../renderer.zig");
const apprt = @import("../apprt.zig");
const inputpkg = @import("../input.zig");
const internal_os = @import("../os/main.zig");
const windows = internal_os.windows;
const configpkg = @import("../config.zig");
const ProcessInfo = @import("../pty.zig").ProcessInfo;
const compat_file = @import("../lib/compat/file.zig");

const log = std.log.scoped(.io_exec);

/// Mutex state argument for queueMessage.
pub const MutexState = enum { locked, unlocked };

/// Allocator
alloc: Allocator,

/// This is the implementation responsible for io.
backend: termio.Backend,

/// The derived configuration for this termio implementation.
config: DerivedConfig,

/// Runtime scheme used by CSI 996 queries and mode 2031 reports. Guarded by
/// renderer_state.mutex; config swaps must never overwrite appearance state.
color_scheme: configpkg.ConditionalState.Theme,

/// The terminal emulator internal state. This is the abstract "terminal"
/// that manages input, grid updating, etc. and is renderer-agnostic. It
/// just stores internal state about a grid.
terminal: terminalpkg.Terminal,

/// The shared render state
renderer_state: *renderer.State,

/// A handle to wake up the renderer. This hints to the renderer that
/// a repaint should happen.
renderer_wakeup: xev.Async,

/// The mailbox for notifying the renderer of things.
renderer_mailbox: *renderer.Thread.Mailbox,

/// The mailbox for communicating with the surface.
surface_mailbox: apprt.surface.Mailbox,

/// The cached size info
size: renderer.Size,

/// The mailbox implementation to use.
mailbox: termio.Mailbox,

/// The stream parser. This parses the stream of escape codes and so on
/// from the child process and calls callbacks in the stream handler.
terminal_stream: StreamHandler.Stream,

/// See termio.Options.suppress_terminal_responses.
suppress_terminal_responses: bool,

/// The grid the embedder locked with `setGrid`, or null while the grid
/// follows the view (`size.grid()`). Only a manual backend locks it.
/// Read and written under `renderer_state.mutex`.
grid_lock: ?GridLock = null,

/// Whether `grid_lock` is set: written with it under the terminal lock,
/// read without it by a mirror's `resize` (its pixel-only fast path).
grid_locked: std.atomic.Value(bool) = .init(false),

/// A mirror's pixel-only resize that found the terminal lock held (the
/// output queue parsing a chunk): applied by the next holder of the lock
/// (`applyPendingSizeLocked`), so a resize on the main thread never waits
/// behind output.
pending_size: PendingSize = .{},

/// A snapshot whose history is still arriving after its READY prefix
/// was restored (see `restoreSnapshot`). Only the output queue uses it.
snapshot_restore: ?SnapshotRestore = null,

/// Advanced, under `renderer_state.mutex`, by every main-thread action
/// that changes the live terminal outside the byte stream (clear screen,
/// resize, set grid, jump to prompt, the reset action), so a local history
/// restore does not replace the terminal over such a change (see
/// `restoreSnapshotLocalHistory`). A viewport scroll changes no content
/// and is not one: the restore keeps it (`local_restore_scroll`).
live_epoch: u64 = 0,

/// Where the person reads the primary scrollback while the history of a
/// restored READY is still arriving, or null. Every snapshot restore
/// replaces the terminal, and a snapshot carries no viewport, so the
/// mirror keeps the viewer's place itself, the way a Ghostty surface with
/// its own pty keeps it across a resize. Read and written under
/// `renderer_state.mutex`.
viewport_keep: ?ViewportKeep = null,

/// The viewport moves made while a local history restore runs between its
/// two swaps (frames are held, so the person still sees the old terminal),
/// applied to the restored terminal; null while no such restore runs.
/// Read and written under `renderer_state.mutex`.
local_restore_scroll: ?PendingScroll = null,

/// The terminals that snapshot restores replaced, for a row number read
/// from one of them (`scrollToRowLocked`). Read and written under
/// `renderer_state.mutex`, like the two below.
past_rows: PastRows = .{},

/// The row such a number is followed from: the first row the live terminal
/// showed when it was restored. Its index plus the rows dropped and minus
/// the rows added above it, which stays the same (`PageList.prepended_rows`).
restored_anchor: i64 = 0,

/// The live terminal is a READY whose history is still to come, so the
/// anchor may not be in it yet; null once the history is in.
arriving: ?ArrivingHistory = null,

/// Last time the cursor was reset. This is used to prevent message
/// flooding with cursor resets.
last_cursor_reset: ?std.Io.Timestamp = null,

/// State we have for thread enter. This may be null if we don't need
/// to keep track of any state or if its already been freed.
thread_enter_state: ?*ThreadEnterState = null,

/// A terminal grid set by the terminal core that owns the byte stream.
pub const GridLock = struct {
    cols: terminalpkg.size.CellCountInt,
    rows: terminalpkg.size.CellCountInt,

    /// The owner's grid generation. A lock with an older generation is
    /// refused, so a late grid change cannot undo a newer one.
    generation: u64,
};

/// The largest unfinished escape sequence a snapshot carries, both when a
/// manual backend encodes one and when it restores one.
pub const snapshot_continuation_max_bytes = 1024 * 1024;

/// The history of a restored snapshot that is still arriving.
const SnapshotRestore = struct {
    /// Positioned after the last complete record that was applied. Its
    /// source is set again for every call.
    decoder: terminalpkg.snapshot.Decoder,

    /// Bytes received after that record: the start of an incomplete one.
    pending: std.ArrayListUnmanaged(u8) = .empty,
};

/// The viewer's place in the primary scrollback across a READY restore
/// whose history arrives later (`viewport_keep`).
const ViewportKeep = struct {
    /// The viewport's first row, counted from the top of the primary
    /// screen, once every history row is in. Rows the mirror missed are
    /// the newest ones, at the bottom, so the rows above the viewport are
    /// the same on the owner.
    row: usize,

    /// Rows from the bottom of the primary screen to the viewport's first
    /// row: the place shown while history is still arriving above.
    from_bottom: usize,

    /// The last placement left the viewport following the active area
    /// (no history yet). Otherwise a viewport found following it was
    /// moved there since (output that erased the display), and the keep
    /// is dropped.
    placed_active: bool = false,
};

/// What a row number from before a READY restore is followed from until the
/// history is in (`arriving`): the kept place (null: the active area), in the
/// row space of the terminal that was replaced, with its rows.
const ArrivingHistory = struct {
    keep: ?ViewportKeep,
    total: usize,
    rows: usize,

    /// Rows from the bottom to the kept place.
    fn fromBottom(self: ArrivingHistory) usize {
        return if (self.keep) |keep| keep.from_bottom else self.rows;
    }

    /// Rows from the top to the kept place.
    fn row(self: ArrivingHistory) usize {
        return if (self.keep) |keep| keep.row else self.total -| self.rows;
    }
};

/// Viewport moves since a local history restore swapped in its READY
/// terminal (`local_restore_scroll`).
const PendingScroll = struct {
    /// The last move to an absolute place (top, bottom, a row), if any.
    base: ?terminalpkg.Terminal.ScrollViewport = null,

    /// The moves start this many rows below the anchor, the row the old
    /// terminal showed first (`scrollFromAnchorLocked`), not at the kept
    /// place.
    from_anchor: ?i64 = null,

    /// The relative moves after `base`, in order: row moves (`.delta`)
    /// and prompt jumps (`.delta_prompt`, Ghostty 1.4). Neighbors of one
    /// kind merge; a prompt jump depends on where the prompts are, so the
    /// two kinds keep their order. More than `max_moves` alternations
    /// between the two swaps of one restore (a few milliseconds) keep the
    /// first `max_moves`.
    moves: [max_moves]terminalpkg.Terminal.ScrollViewport = undefined,
    len: usize = 0,

    const max_moves = 32;

    fn add(self: *PendingScroll, scroll: terminalpkg.Terminal.ScrollViewport) void {
        switch (scroll) {
            .delta, .delta_prompt => {
                if (self.len > 0) {
                    const last = &self.moves[self.len - 1];
                    switch (last.*) {
                        .delta => |*rows| if (scroll == .delta) {
                            rows.* +|= scroll.delta;
                            return;
                        },
                        // Prompt jumps merge only in one direction: a jump
                        // past the last prompt does nothing, so +1 then -1
                        // is not 0.
                        .delta_prompt => |*prompts| if (scroll == .delta_prompt and
                            (prompts.* < 0) == (scroll.delta_prompt < 0))
                        {
                            prompts.* +|= scroll.delta_prompt;
                            return;
                        },
                        else => unreachable,
                    }
                }
                if (self.len == max_moves) {
                    log.warn("restore scroll moves past {d} alternations dropped", .{max_moves});
                    return;
                }
                self.moves[self.len] = scroll;
                self.len += 1;
            },
            else => {
                self.base = scroll;
                self.from_anchor = null;
                self.len = 0;
            },
        }
    }

    /// The place the moves start at, null to follow the active area: `keep`,
    /// or the row `from_anchor` names. A null `anchor` is the active area of
    /// a terminal with `total` rows, `rows` of them on screen. With more rows
    /// on screen than before, an anchor at the old active area's top is below
    /// the new one's: no viewport can start there, but a row above it can.
    fn start(
        self: PendingScroll,
        keep: ?ViewportKeep,
        anchor: ?ViewportKeep,
        total: usize,
        rows: usize,
    ) ?ViewportKeep {
        const offset = self.from_anchor orelse return keep;
        const from: ViewportKeep = anchor orelse .{ .row = total -| rows, .from_bottom = rows };
        const row: i64 = @intCast(from.row);
        const down = @max(offset, -row);
        const from_bottom = @as(i64, @intCast(from.from_bottom)) -| down;
        if (from_bottom <= @as(i64, @intCast(rows))) return null;
        return .{ .row = @intCast(row + down), .from_bottom = @intCast(from_bottom) };
    }

    fn apply(self: PendingScroll, t: *terminalpkg.Terminal) void {
        if (self.base) |base| t.scrollViewport(base);
        for (self.moves[0..self.len]) |move| t.scrollViewport(move);
    }

    /// `keep` after these moves, in the row space of the old terminal
    /// (`total` rows, `rows` of them on screen), for a terminal whose
    /// history is still to come. Null: follow the active area. A prompt
    /// jump needs the prompts, which that row space cannot say before the
    /// history arrives: the place stays where the moves before it left it,
    /// and `apply` replays every move on the restored terminal.
    fn adjust(self: PendingScroll, keep: ?ViewportKeep, total: usize, rows: usize) ?ViewportKeep {
        const last = total -| rows;
        var place = keep;
        if (self.base) |base| {
            place = switch (base) {
                .bottom => null,
                .top => .{ .row = 0, .from_bottom = total },
                .row => |row| .{ .row = @min(row, last), .from_bottom = total - @min(row, last) },
                .delta, .delta_prompt => unreachable,
            };
        }
        for (self.moves[0..self.len]) |move| {
            const delta = switch (move) {
                .delta => |d| d,
                .delta_prompt => return place,
                else => unreachable,
            };
            if (delta == 0) continue;
            if (place == null and delta > 0) continue;
            var p: ViewportKeep = place orelse .{ .row = last, .from_bottom = total - last };
            const n = @abs(delta);
            if (delta < 0) {
                p.row -|= n;
                p.from_bottom = @min(p.from_bottom +| n, total);
                place = p;
            } else {
                p.row +|= n;
                if (p.row >= last) {
                    place = null;
                } else {
                    p.from_bottom -|= n;
                    place = p;
                }
            }
        }
        return place;
    }
};

/// The primary screen's viewport as a ``ViewportKeep``, or null when it
/// follows the active area (or the alternate screen is shown).
fn primaryViewport(t: *terminalpkg.Terminal) ?ViewportKeep {
    if (t.screens.active_key != .primary) return null;
    const pages = &t.screens.get(.primary).?.pages;
    if (pages.viewport == .active) return null;
    const bar = pages.scrollbar();
    return .{ .row = bar.offset, .from_bottom = bar.total - bar.offset };
}

/// Show `keep.from_bottom` rows above the bottom of `t`'s primary screen,
/// as near as its history allows (history still arriving above).
fn placePrimaryFromBottom(t: *terminalpkg.Terminal, keep: *ViewportKeep) void {
    const screen = t.screens.get(.primary).?;
    const total = screen.pages.scrollbar().total;
    if (keep.from_bottom >= total) {
        screen.scroll(.{ .top = {} });
    } else {
        screen.scroll(.{ .row = total - keep.from_bottom });
    }
    keep.placed_active = screen.pages.viewport == .active;
}

/// The state we need to keep around only until we enter the IO
/// thread. Then we can throw it all away.
const ThreadEnterState = struct {
    arena: ArenaAllocator,

    /// Initial input to send to the subprocess after starting. This
    /// memory is freed once the subprocess start is attempted, even
    /// if it fails, because Exec only starts once.
    input: configpkg.io.RepeatableReadableIO,

    pub fn create(
        alloc: Allocator,
        config: *const configpkg.Config,
    ) !?*ThreadEnterState {
        // If we have no input then we have no thread enter state
        if (config.input.list.items.len == 0) return null;

        // Create our arena allocator
        var arena = ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();

        // Allocate our ThreadEnterState
        const ptr = try arena_alloc.create(ThreadEnterState);

        // Copy the input from the config
        const input = try config.input.cloneParsed(arena_alloc);

        // Return the initialized state
        ptr.* = .{
            .arena = arena,
            .input = input,
        };
        return ptr;
    }

    pub fn destroy(self: *ThreadEnterState) void {
        self.arena.deinit();
    }

    /// Prepare the inputs for use. Allocations happen on the arena.
    pub fn prepareInput(
        self: *ThreadEnterState,
    ) (Allocator.Error || error{InputNotFound})![]const Input {
        const alloc = self.arena.allocator();

        var inputs: std.ArrayList(Input) = try .initCapacity(
            alloc,
            self.input.list.items.len,
        );
        errdefer for (inputs.items) |item| item.deinit();

        for (self.input.list.items) |item| {
            inputs.appendAssumeCapacity(switch (item) {
                .raw => |v| .{ .string = v },
                .path => |path| file: {
                    const f = std.Io.Dir.cwd().openFile(
                        global.io(),
                        path,
                        .{},
                    ) catch |err| {
                        log.warn("failed to open input file={s} err={}", .{
                            path,
                            err,
                        });
                        return error.InputNotFound;
                    };

                    break :file .{ .file = f };
                },
            });
        }

        return inputs.items;
    }

    const Input = union(enum) {
        string: []const u8,
        file: std.Io.File,

        fn deinit(self: Input) void {
            switch (self) {
                .string => {},
                .file => |f| f.close(global.io()),
            }
        }
    };
};

/// The configuration for this IO that is derived from the main
/// configuration. This must be exported so that we don't need to
/// pass around Config pointers which makes memory management a pain.
/// Convert the vt-xt-checksum-extension config, whose values are named for
/// what they turn on, to the XTCHECKSUM bits, which turn things off.
fn xtChecksumFlags(
    ext: configpkg.Config.XtChecksumExtension,
) terminalpkg.xt_checksum.Flags {
    return .{
        .positive = !ext.negate,
        .no_attributes = !ext.attributes,
        .no_trim = !ext.trim,
        .undrawn = ext.undrawn,
        .full = ext.full,
    };
}

pub const DerivedConfig = struct {
    arena: ArenaAllocator,

    palette: terminalpkg.color.Palette,
    image_storage_limit: usize,
    scrollback_limit_bytes: ?usize,
    scrollback_limit_lines: ?usize,
    cursor_style: terminalpkg.CursorStyle,
    cursor_blink: ?bool,
    cursor_color: ?configpkg.Config.TerminalColor,
    foreground: configpkg.Config.Color,
    background: configpkg.Config.Color,
    osc_color_report_format: configpkg.Config.OSCColorReportFormat,
    clipboard_write: configpkg.ClipboardAccess,
    clipboard_write_limit: usize,
    enquiry_response: []const u8,
    xt_checksum_report: bool,
    xt_checksum_extension: terminalpkg.xt_checksum.Flags,

    pub fn init(
        alloc_gpa: Allocator,
        config: *const configpkg.Config,
    ) !DerivedConfig {
        var arena = ArenaAllocator.init(alloc_gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        const palette: terminalpkg.color.Palette = palette: {
            if (config.@"palette-generate") generate: {
                if (config.palette.mask.findFirstSet() == null) {
                    // If the user didn't set any values manually, then
                    // we're using the default palette and we don't need
                    // to apply the generation code to it.
                    break :generate;
                }

                break :palette terminalpkg.color.generate256Color(config.palette.value, config.palette.mask, config.background.toTerminalRGB(), config.foreground.toTerminalRGB(), config.@"palette-harmonious");
            }

            break :palette config.palette.value;
        };

        return .{
            .palette = palette,
            .image_storage_limit = config.@"image-storage-limit",
            .scrollback_limit_bytes = config.@"scrollback-limit-bytes".optional(),
            .scrollback_limit_lines = config.@"scrollback-limit-lines".optional(),
            .cursor_style = config.@"cursor-style",
            .cursor_blink = config.@"cursor-style-blink",
            .cursor_color = config.@"cursor-color",
            .foreground = config.foreground,
            .background = config.background,
            .osc_color_report_format = config.@"osc-color-report-format",
            .clipboard_write = config.@"clipboard-write",
            .clipboard_write_limit = config.@"clipboard-write-limit-bytes".value,
            .enquiry_response = try alloc.dupe(u8, config.@"enquiry-response"),
            .xt_checksum_report = config.@"vt-xt-checksum-report",
            .xt_checksum_extension = xtChecksumFlags(config.@"vt-xt-checksum-extension"),

            // This has to be last so that we copy AFTER the arena allocations
            // above happen (Zig assigns in order).
            .arena = arena,
        };
    }

    pub fn deinit(self: *DerivedConfig) void {
        self.arena.deinit();
    }
};

/// Initialize the termio state.
///
/// This will also start the child process if the termio is configured
/// to run a child process.
pub fn init(self: *Termio, alloc: Allocator, opts: termio.Options) !void {
    // The default terminal modes based on our config.
    const default_modes: terminalpkg.ModePacked = modes: {
        var modes: terminalpkg.ModePacked = .{};

        // Setup our initial grapheme cluster support if enabled. We use a
        // switch to ensure we get a compiler error if more cases are added.
        switch (opts.full_config.@"grapheme-width-method") {
            .unicode => modes.grapheme_cluster = true,
            .legacy => {},
        }

        // Set default cursor blink settings
        modes.cursor_blinking = opts.config.cursor_blink orelse true;

        break :modes modes;
    };

    // Create our terminal
    var term = try terminalpkg.Terminal.init(global.io(), alloc, opts: {
        const grid_size = opts.size.grid();
        break :opts .{
            .cols = grid_size.columns,
            .rows = grid_size.rows,
            .max_scrollback_bytes = opts.full_config.@"scrollback-limit-bytes".optional(),
            .max_scrollback_lines = opts.full_config.@"scrollback-limit-lines".optional(),
            .default_modes = default_modes,
            .default_cursor_style = opts.config.cursor_style,
            .default_cursor_blink = opts.config.cursor_blink,
            .default_xt_checksum = opts.config.xt_checksum_extension,
            .colors = .{
                .background = .init(opts.config.background.toTerminalRGB()),
                .foreground = .init(opts.config.foreground.toTerminalRGB()),
                .cursor = cursor: {
                    const color = opts.config.cursor_color orelse break :cursor .unset;
                    const rgb = color.toTerminalRGB() orelse break :cursor .unset;
                    break :cursor .init(rgb);
                },
                .palette = .default,
            },
            .kitty_image_storage_limit = opts.config.image_storage_limit,
            .kitty_image_loading_limits = kittyLoadingLimits(opts.backend),
        };
    });
    errdefer term.deinit(alloc);

    // The default palette may be an allocator-owned copy, so it is set
    // once the terminal owns its memory and can release it on deinit.
    try term.colors.palette.changeDefault(alloc, opts.config.palette);

    // Setup our terminal size in pixels for certain requests.
    term.width_px = term.cols * opts.size.cell.width;
    term.height_px = term.rows * opts.size.cell.height;

    // Setup our backend.
    var backend = opts.backend;
    backend.initTerminal(&term);

    // Create our stream handler. This points to memory in self so it
    // isn't safe to use until self.* is set.
    const handler: StreamHandler = .{
        .alloc = alloc,
        .termio_mailbox = &self.mailbox,
        .surface_mailbox = opts.surface_mailbox,
        .renderer_state = opts.renderer_state,
        .renderer_wakeup = opts.renderer_wakeup,
        .renderer_mailbox = opts.renderer_mailbox,
        .size = &self.size,
        .terminal = &self.terminal,
        .osc_color_report_format = opts.config.osc_color_report_format,
        .clipboard_write = opts.config.clipboard_write,
        .clipboard_write_limit = opts.config.clipboard_write_limit,
        .enquiry_response = opts.config.enquiry_response,
        .suppress_terminal_responses = opts.suppress_terminal_responses,
        .pwd_raw_url = opts.backend == .manual,
        .xt_checksum_report = opts.config.xt_checksum_report,
    };

    const thread_enter_state = try ThreadEnterState.create(
        alloc,
        opts.full_config,
    );

    self.* = .{
        .alloc = alloc,
        .terminal = term,
        .config = opts.config,
        .color_scheme = opts.color_scheme,
        .renderer_state = opts.renderer_state,
        .renderer_wakeup = opts.renderer_wakeup,
        .renderer_mailbox = opts.renderer_mailbox,
        .surface_mailbox = opts.surface_mailbox,
        .size = opts.size,
        .backend = backend,
        .mailbox = opts.mailbox,
        .terminal_stream = .init(.{
            .allocator = alloc,
            .handler = handler,
            // A manual backend encodes snapshots, which carry the bytes
            // of an unfinished escape sequence.
            .continuation_max_bytes = if (opts.backend == .manual)
                snapshot_continuation_max_bytes
            else
                null,
        }),
        .suppress_terminal_responses = opts.suppress_terminal_responses,
        .thread_enter_state = thread_enter_state,
    };
}

pub fn deinit(self: *Termio) void {
    self.backend.deinit();
    self.terminal.deinit(self.alloc);
    self.config.deinit();
    self.mailbox.deinit(self.alloc);

    // Clear any StreamHandler state
    self.terminal_stream.deinit();

    self.abandonSnapshotRestore();

    // Clear any initial state if we have it
    if (self.thread_enter_state) |v| v.destroy();
}

pub fn threadEnter(
    self: *Termio,
    thread: *termio.Thread,
    data: *ThreadData,
) !void {
    // Always free our thread enter state when we're done.
    defer if (self.thread_enter_state) |v| {
        v.destroy();
        self.thread_enter_state = null;
    };

    // If we have thread enter state then we're going to validate
    // and set that all up now so that we can error before we actually
    // start the command and pty.
    const inputs: ?[]const ThreadEnterState.Input = if (self.thread_enter_state) |v|
        try v.prepareInput()
    else
        null;
    defer if (inputs) |items| {
        for (items) |input| input.deinit();
    };

    data.* = .{
        .alloc = self.alloc,
        .loop = &thread.loop,
        .renderer_state = self.renderer_state,
        .surface_mailbox = self.surface_mailbox,
        .mailbox = &self.mailbox,
        .backend = undefined, // Backend must replace this on threadEnter
    };

    // Setup our backend
    try self.backend.threadEnter(self.alloc, self, data);
    errdefer self.backend.threadExit(data);

    // If we have inputs, then queue them all up.
    for (inputs orelse &.{}) |input| switch (input) {
        .string => |v| self.queueWrite(data, v, false) catch |err| {
            log.warn("failed to queue input string err={}", .{err});
            return error.InputFailed;
        },
        .file => |f| {
            const contents = compat_file.readToEndAlloc(
                f,
                self.alloc,
                10 * 1024 * 1024, // 10 MiB max
            ) catch |err| {
                log.warn("failed to read input file err={}", .{err});
                return error.InputFailed;
            };
            defer self.alloc.free(contents);

            self.queueWrite(data, contents, false) catch |err| {
                log.warn("failed to queue input file err={}", .{err});
                return error.InputFailed;
            };
        },
    };
}

pub fn threadExit(self: *Termio, data: *ThreadData) void {
    self.backend.threadExit(data);
}

/// Send a message to the mailbox. Depending on the mailbox type in use
/// this may process now or it may just enqueue and process later.
///
/// This will also notify the mailbox thread to process the message. If
/// you're sending a lot of messages, it may be more efficient to use
/// the mailbox directly and then call notify separately.
pub fn queueMessage(
    self: *Termio,
    msg: termio.Message,
    mutex: MutexState,
) void {
    switch (self.backend) {
        .manual => if (self.queueMessageManual(msg, mutex)) return,
        .exec => {},
    }

    self.mailbox.send(msg, switch (mutex) {
        .locked => self.renderer_state.mutex,
        .unlocked => null,
    });
    self.mailbox.notify();
}

/// Handle a message for a manual backend on the calling thread. Returns
/// false if the message must go through the mailbox instead.
///
/// A manual backend has no PTY to service, so the termio thread adds
/// nothing for input: the embedder gets encoded writes, focus reports and
/// the clear screen form feed synchronously, in call order, on the thread that produced them. A
/// resize applies to the terminal before the call returns, so an embedder
/// that orders resizes and processOutput calls on one thread knows which
/// bytes were parsed at which grid size.
///
/// Handlers that take the renderer state lock themselves (focus, resize,
/// clear screen) only run inline when the caller does not hold it; otherwise the
/// message takes the normal mailbox path.
fn queueMessageManual(
    self: *Termio,
    msg: termio.Message,
    mutex: MutexState,
) bool {
    var td = self.manualThreadData();
    switch (msg) {
        .write_small => |v| self.queueWriteManual(&td, v.data[0..v.len], mutex),
        .write_stable => |v| self.queueWriteManual(&td, v, mutex),
        .write_alloc => |v| {
            defer v.alloc.free(v.data);
            self.queueWriteManual(&td, v.data, mutex);
        },
        .focused => |v| {
            if (mutex == .locked) return false;
            self.focusGained(&td, v) catch |err| {
                log.warn("manual focus report failed err={}", .{err});
            };
        },
        .resize => |v| {
            if (mutex == .locked) return false;
            self.resize(&td, v) catch |err| {
                log.warn("manual resize failed err={}", .{err});
            };
        },
        // At a prompt this writes a form feed, which must stay in order
        // with the user input around it.
        .clear_screen => |v| {
            if (mutex == .locked) return false;
            self.clearScreen(&td, v.history) catch |err| {
                log.warn("manual clear screen failed err={}", .{err});
            };
        },
        else => return false,
    }

    return true;
}

/// Thread data for work a manual backend does outside the termio thread.
/// The manual backend never reads the event loop.
fn manualThreadData(self: *Termio) ThreadData {
    return .{
        .alloc = self.alloc,
        .loop = undefined,
        .renderer_state = self.renderer_state,
        .surface_mailbox = self.surface_mailbox,
        .backend = .{ .manual = .{} },
        .mailbox = &self.mailbox,
    };
}

fn queueWriteManual(
    self: *Termio,
    td: *ThreadData,
    data: []const u8,
    mutex: MutexState,
) void {
    // The termio thread tracks linefeed mode (LNM) from mailbox messages.
    // Inline writes read it from the terminal, which the parser updates
    // under the renderer state lock.
    const linefeed = linefeed: {
        if (mutex == .unlocked) self.renderer_state.mutex.lockUncancelable(global.io());
        defer if (mutex == .unlocked) self.renderer_state.mutex.unlock(global.io());
        break :linefeed self.terminal.modes.get(.linefeed);
    };

    self.queueWrite(td, data, linefeed) catch |err| {
        log.warn("manual write failed err={}", .{err});
    };
}

/// Queue a write directly to the pty.
///
/// If you're using termio.Thread, this must ONLY be called from the
/// mailbox thread. If you're not on the thread, use queueMessage with
/// mailbox messages instead.
///
/// If you're not using termio.Thread, this is not threadsafe.
pub inline fn queueWrite(
    self: *Termio,
    td: *ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    try self.backend.queueWrite(self.alloc, td, data, linefeed);
}

/// Update the configuration.
pub fn changeConfig(self: *Termio, td: *ThreadData, config: *DerivedConfig) !void {
    // The remainder of this function is modifying terminal state or
    // the read thread data, all of which requires holding the renderer
    // state lock.
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    // Deinit our old config. We do this in the lock because the
    // stream handler may be referencing the old config (i.e. enquiry resp)
    self.config.deinit();
    self.config = config.*;

    // Update our stream handler. The stream handler uses the same
    // renderer mutex so this is safe to do despite being executed
    // from another thread.
    self.terminal_stream.handler.changeConfig(&self.config);
    td.backend.changeConfig(&self.config);

    // Update the configuration that we know about.
    //
    // Specific things we don't update:
    //   - command, working-directory: we never restart the underlying
    //   process so we don't care or need to know about these.

    // Update the default palette. A config change must not fail here, so
    // if we can't allocate the copy of the configured palette we fall back
    // to the built-in default, which never allocates.
    self.terminal.colors.palette.changeDefault(
        self.alloc,
        config.palette,
    ) catch |err| {
        log.warn("error changing default palette, using built-in default err={}", .{err});
        self.terminal.colors.palette.resetDefault(self.alloc);
    };
    // No terminal dirty flag: the renderer's cells keep color references,
    // so it copies the new palette into its color table on the epoch
    // below and rebuilds no cells (renderer/ColorBlend.zig).

    // The renderer blends this color change with the surface's color
    // transition (renderer/ColorBlend.zig).
    self.renderer_state.color_config_epoch +%= 1;
    self.renderer_state.color_config_at = .now(global.io(), .awake);

    // Update all our other colors
    self.terminal.colors.background.default = config.background.toTerminalRGB();
    self.terminal.colors.foreground.default = config.foreground.toTerminalRGB();
    self.terminal.colors.cursor.default = cursor: {
        const color = config.cursor_color orelse break :cursor null;
        break :cursor color.toTerminalRGB() orelse break :cursor null;
    };

    // Set the image limits
    self.terminal.setKittyGraphicsSizeLimit(self.alloc, config.image_storage_limit);
    self.terminal.setKittyGraphicsLoadingLimits(kittyLoadingLimits(self.backend));

    // A manual backend applies the scrollback limits at runtime too: its
    // terminal is replaced by every snapshot restore, which takes these
    // limits rather than the owner's, so a new limit must hold for the
    // live terminal as well. (Exec surfaces keep upstream behavior: the
    // limits apply to new surfaces only.)
    if (self.backend == .manual) {
        self.terminal.setScrollbackMaxBytes(config.scrollback_limit_bytes);
        self.terminal.setScrollbackMaxLines(config.scrollback_limit_lines);
    }

    // The config could have changed any of our colors so update mode 2031.
    // This is written directly rather than queued as a color_scheme_report
    // message because we're on the io thread, the only reader of our
    // mailbox: if the mailbox were full, queueing would wait forever.
    self.colorSchemeReportLocked(td, false) catch |err| {
        log.warn("error sending color scheme report err={}", .{err});
    };
}

/// Update report state synchronously with the surface appearance callback.
/// The IO thread reads it under the same lock when it handles a queued query.
pub fn updateColorScheme(self: *Termio, scheme: configpkg.ConditionalState.Theme) void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.color_scheme = scheme;
}

/// The Kitty graphics transmission mediums the terminal may load from.
/// The output of a manual backend comes from a terminal on another
/// machine, so a file name, temporary file or shared memory object in it
/// does not name anything on this machine. Loading it would read local
/// files, unlink temporary files and leak which paths exist. A manual
/// backend loads only in-band (direct) image data.
fn kittyLoadingLimits(
    backend: termio.backend.Kind,
) terminalpkg.kitty.graphics.LoadingImage.Limits {
    return switch (backend) {
        .exec => .allWithTempDir(global.tmpDirPath()),
        .manual => .direct,
    };
}

/// Resize the terminal.
///
/// With a grid lock (see `setGrid`) only the pixel size changes: the
/// terminal keeps the locked grid and the renderer pads or crops it.
pub fn resize(
    self: *Termio,
    td: *ThreadData,
    size: renderer.Size,
) !void {
    // A mirror with a locked grid: a resize changes only the pixel size,
    // which nothing in the terminal reads (the owner answers size reports)
    // unless the cell size changed with it (a font size change). The
    // terminal is left alone: no reflow, no live-terminal change (a local
    // history restore keeps going), and synchronized output (mode 2026)
    // stays as the program set it: a pane drag no longer cuts a TUI's
    // update in half every frame. The main thread does not wait for the
    // lock behind a chunk being parsed.
    if (self.suppress_terminal_responses and self.grid_locked.load(.acquire)) pixels: {
        if (self.renderer_state.mutex.tryLock()) {
            defer self.renderer_state.mutex.unlock(global.io());
            self.applyPendingSizeLocked();
            if (!cellEql(self.size.cell, size.cell)) {
                // Fall through to the full path below (it takes the lock).
                break :pixels;
            }
            self.size = size;
        } else {
            const io = global.io();
            self.pending_size.mutex.lockUncancelable(io);
            defer self.pending_size.mutex.unlock(io);
            self.pending_size.value = size;
            self.pending_size.set.store(true, .release);
        }
        _ = self.renderer_mailbox.push(global.io(), .{ .resize = size }, .{ .forever = {} });
        self.renderer_wakeup.notify() catch {};
        return;
    }

    // Enter the critical area that we want to keep small
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // The stream handler and size reports read this under the lock,
        // and a manual backend resizes from the caller's thread.
        self.size = size;
        self.live_epoch +%= 1;

        // Resizing the pty can immediately wake the shell with SIGWINCH.
        // Hold the same lock used by processOutput before notifying it, so
        // its redraw cannot be parsed against the old terminal dimensions.
        // A manual backend has no pty.
        try self.backend.resize(size.grid(), size.terminal());

        // Update the size of our terminal state
        const grid_size = self.gridSizeLocked();
        try self.terminal.resize(
            self.alloc,
            .{
                .cols = grid_size.columns,
                .rows = grid_size.rows,
                .cell_size_px = .{
                    .width = self.size.cell.width,
                    .height = self.size.cell.height,
                },
                .reflow = !self.suppress_terminal_responses,
            },
        );

        // If we have size reporting enabled we need to send a report.
        if (self.terminal.modes.get(.in_band_size_reports)) {
            try self.sizeReportLocked(td, .mode_2048);
        }
    }

    // Mail the renderer so that it can update the GPU and re-render
    _ = self.renderer_mailbox.push(global.io(), .{ .resize = size }, .{ .forever = {} });
    self.renderer_wakeup.notify() catch {};
}

const PendingSize = struct {
    mutex: std.Io.Mutex = .init,
    value: ?renderer.Size = null,
    set: std.atomic.Value(bool) = .init(false),
};

fn cellEql(a: renderer.CellSize, b: renderer.CellSize) bool {
    return a.width == b.width and a.height == b.height;
}

/// Applies a pixel-only size a mirror's resize left for the lock holder.
/// A pending size whose cell size differs (a font change while the lock
/// was held) resizes the terminal's cell size too. Caller must hold
/// `renderer_state.mutex`.
fn applyPendingSizeLocked(self: *Termio) void {
    if (!self.pending_size.set.load(.acquire)) return;
    const io = global.io();
    const size = size: {
        self.pending_size.mutex.lockUncancelable(io);
        defer self.pending_size.mutex.unlock(io);
        self.pending_size.set.store(false, .release);
        const value = self.pending_size.value orelse return;
        self.pending_size.value = null;
        break :size value;
    };
    const cell_changed = !cellEql(self.size.cell, size.cell);
    self.size = size;
    if (cell_changed) {
        self.live_epoch +%= 1;
        const grid_size = self.gridSizeLocked();
        self.terminal.resize(self.alloc, .{
            .cols = grid_size.columns,
            .rows = grid_size.rows,
            .cell_size_px = .{ .width = size.cell.width, .height = size.cell.height },
            .reflow = !self.suppress_terminal_responses,
        }) catch |err| log.warn("pending resize failed err={}", .{err});
    }
}

/// The grid the terminal has: the locked grid, or what fits the view.
/// Caller must hold `renderer_state.mutex`.
fn gridSizeLocked(self: *const Termio) renderer.GridSize {
    if (self.grid_lock) |lock| return .{
        .columns = lock.cols,
        .rows = lock.rows,
    };
    return self.size.grid();
}

/// Lock the terminal grid to `cols` x `rows`, the grid of the terminal
/// core that owns the byte stream, independent of the view's pixel size.
/// Later resizes change only the pixel size. A mirror
/// (`suppress_terminal_responses`) never reflows: its owner reflows and
/// sends a snapshot. A manual (not mirror) terminal reflows like any
/// resize and sends the mode 2048 size report when it is enabled.
///
/// Returns false and changes nothing for an exec backend, a zero
/// dimension, a generation older than the current lock, or a failed
/// resize. The same grid with a newer generation only stores the
/// generation.
pub fn setGrid(
    self: *Termio,
    cols: terminalpkg.size.CellCountInt,
    rows: terminalpkg.size.CellCountInt,
    generation: u64,
) bool {
    if (self.backend != .manual) return false;
    if (cols == 0 or rows == 0) return false;

    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        if (self.grid_lock) |current| {
            if (generation < current.generation) return false;
        }
        self.applyPendingSizeLocked();
        self.live_epoch +%= 1;

        if (self.terminal.cols != cols or self.terminal.rows != rows) {
            self.terminal.resize(self.alloc, .{
                .cols = cols,
                .rows = rows,
                .cell_size_px = .{
                    .width = self.size.cell.width,
                    .height = self.size.cell.height,
                },
                .reflow = !self.suppress_terminal_responses,
            }) catch |err| {
                log.warn("set grid failed err={}", .{err});
                return false;
            };
        }

        self.grid_lock = .{
            .cols = cols,
            .rows = rows,
            .generation = generation,
        };
        self.grid_locked.store(true, .release);

        if (self.terminal.modes.get(.in_band_size_reports)) {
            var td = self.manualThreadData();
            self.sizeReportLocked(&td, .mode_2048) catch |err| {
                log.warn("set grid size report failed err={}", .{err});
            };
        }
    }

    self.renderer_wakeup.notify() catch {};
    return true;
}

/// The terminal's grid and its lock, read under the terminal lock.
pub const GridState = struct {
    /// True after a successful `setGrid`.
    locked: bool,
    cols: terminalpkg.size.CellCountInt,
    rows: terminalpkg.size.CellCountInt,

    /// The generation of the last accepted `setGrid`, 0 when unlocked.
    generation: u64,
};

pub fn gridState(self: *Termio) GridState {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    return .{
        .locked = self.grid_lock != null,
        .cols = self.terminal.cols,
        .rows = self.terminal.rows,
        .generation = if (self.grid_lock) |lock| lock.generation else 0,
    };
}

/// Replace the terminal state from a GHOSTSNP snapshot (upstream
/// libghostty-vt `snapshot`) that the terminal core owning the byte
/// stream encoded. Only a manual backend restores snapshots, on the
/// thread that calls `processOutput`.
///
/// `.ready` (and `.complete`): `bytes` start at the snapshot envelope and
/// hold at least the READY prefix. The prefix is decoded off the terminal
/// lock, then swapped in under it in one step: the renderer sees the old
/// terminal or the new one, never a mix. History bytes that follow READY
/// in the same buffer are applied like `.history`. A restore abandons the
/// history of an earlier snapshot that is still arriving.
///
/// `.history`: `bytes` continue the stream after READY, cut anywhere.
/// Complete history pages are prepended to their screens; an incomplete
/// record waits for the next call. FINISH ends the snapshot.
///
/// The restore writes nothing to the pty callback: the snapshot carries
/// no replies, and the unfinished sequence it carries (its continuation)
/// is replayed into the parser, which produces no actions for it.
///
/// The restored terminal keeps the snapshot's grid, modes and the
/// program's color overrides; a locked grid takes the snapshot's size and
/// keeps its generation. Local policy from this surface's config replaces
/// the owner's: the scrollback limits (`scrollback-limit-bytes`,
/// `scrollback-limit-lines`), so history beyond them is dropped from the
/// oldest end, the Kitty image storage limit, in-band (direct) image
/// loading only, the default palette (OSC 4 overrides stay), the default
/// background, foreground and cursor colors (OSC 10/11/12 overrides stay),
/// and the default cursor style and blink (a program's explicit DECSCUSR
/// stays until it selects the default again). While the cursor follows its
/// default, mode 12 (cursor blinking) follows the local default blink, and
/// every screen takes the local cursor style.
pub fn restoreSnapshot(
    self: *Termio,
    bytes: []const u8,
    phase: apprt.SurfaceSnapshotPhase,
) !void {
    if (self.backend != .manual) return error.NotManual;
    switch (phase) {
        .ready, .complete => {
            self.abandonSnapshotRestore();

            var reader: std.Io.Reader = .fixed(bytes);
            var decoder: terminalpkg.snapshot.Decoder = .init(&reader);
            var decoded = try decoder.ready(self.alloc, global.io(), .{
                .max_continuation_bytes = snapshot_continuation_max_bytes,
            });
            defer decoded.deinit(self.alloc);

            self.replaceTerminal(&decoded, &decoder);
            self.snapshot_restore = .{ .decoder = decoder };
            try self.applySnapshotHistory(bytes[reader.seek..]);
        },

        .history => {
            if (self.snapshot_restore == null) return error.NoSnapshotInProgress;
            try self.applySnapshotHistory(bytes);
        },
    }
}

/// Swap in a decoded terminal under the terminal lock.
fn replaceTerminal(
    self: *Termio,
    decoded: *terminalpkg.snapshot.Decoded,
    decoder: *terminalpkg.snapshot.Decoder,
) void {
    var new = decoded.toOwned();

    var old: terminalpkg.Terminal = undefined;
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        self.prepareRestoredTerminalLocked(&new);
        switch (decoder.state) {
            .history => |*history| {
                var it = history.generations.iterator();
                while (it.next()) |entry| {
                    entry.value.* = new.screens.generation(entry.key);
                }
            },
            else => {},
        }

        // The place the person reads: a place kept from an earlier
        // restore whose history did not arrive, else the live one.
        const kept = self.keptViewportLocked();
        const keep = kept orelse primaryViewport(&self.terminal);
        const total = if (self.arriving) |arriving|
            arriving.total
        else
            self.terminal.screens.get(.primary).?.pages.scrollbar().total;
        self.notePastRowsLocked(kept, keep != null);
        old = self.swapTerminalLocked(new, decoded.continuation);
        self.arriving = .{
            .keep = keep,
            .total = total,
            .rows = old.screens.get(.primary).?.pages.rows,
        };
        self.anchorFromBottomLocked(self.arriving.?.fromBottom());
        self.viewport_keep = keep;
        self.placeKeptViewportLocked();
    }

    // The old terminal is unreachable now; free it off the lock.
    old.deinit(self.alloc);
}

/// The live terminal is about to be replaced: keep what a row number read
/// from it needs (`past_rows`). The restored terminal will show `kept` (from
/// `keptViewportLocked`), else the live viewport, or, not `scrolled`, follow
/// the active area. Caller must hold `renderer_state.mutex`.
fn notePastRowsLocked(self: *Termio, kept: ?ViewportKeep, scrolled: bool) void {
    const pages = &self.terminal.screens.get(.primary).?.pages;
    const bar = pages.scrollbar();
    const viewport = if (scrolled) bar.offset else bar.total - bar.len;
    // Rows from the anchor of the last restore to the live viewport, and to
    // the next anchor. That is another row only for a kept place whose
    // history did not arrive.
    const shown = rowName(pages, viewport) -| self.restored_anchor;
    const anchor: i64 = anchor: {
        const arriving = self.arriving orelse break :anchor shown;
        const place = kept orelse break :anchor shown;
        break :anchor @as(i64, @intCast(place.row)) - @as(i64, @intCast(arriving.row()));
    };
    self.past_rows.replace(.{
        .dropped = pages.dropped_rows,
        .total = bar.total,
        .rows = bar.len,
        .viewport = viewport,
    }, anchor, shown -| anchor);
    self.arriving = null;
}

/// What names the row with index `index` whatever rows go or come above it
/// (`restored_anchor`).
fn rowName(pages: *const terminalpkg.PageList, index: usize) i64 {
    return @as(i64, @intCast(index)) +|
        @as(i64, @intCast(pages.dropped_rows)) -|
        @as(i64, @intCast(pages.prepended_rows));
}

/// The anchor of the live terminal is `from_bottom` rows above its bottom
/// (it need not have come in yet). Caller must hold `renderer_state.mutex`.
fn anchorFromBottomLocked(self: *Termio, from_bottom: usize) void {
    const pages = &self.terminal.screens.get(.primary).?.pages;
    self.restored_anchor = rowName(pages, pages.scrollbar().total) -|
        @as(i64, @intCast(from_bottom));
}

/// Prepare a terminal restored from the owner's snapshot to replace the
/// live one. Caller must hold `renderer_state.mutex`.
fn prepareRestoredTerminalLocked(self: *Termio, new: *terminalpkg.Terminal) void {
    // Local policy, from this surface's config (which the lock guards):
    // Kitty image limits, and the scrollback limits instead of the
    // owner's, so history that arrives later stops at the local limit
    // (the decoder drops a page that does not fit and every older page
    // after it). An alternate screen made later copies these from the
    // primary screen. Default colors and cursor style are this surface's
    // too, not the owner's.
    self.applyLocalPolicyLocked(new);

    // Every screen is new storage. Advance each generation past the old
    // terminal's, as a screen removal does, so references into the old
    // pages (selection gesture pins, search) are seen as stale. The
    // decoder applies history only to the generations it saw at READY,
    // so the caller updates those to the new values.
    const ScreenKey = @TypeOf(new.screens.active_key);
    for (std.enums.values(ScreenKey)) |key| {
        new.screens.generations.put(
            key,
            self.terminal.screens.generation(key) +% 1,
        );
    }
}

/// Make `new` the live terminal and return the old one, which the caller
/// frees after it releases the lock. Caller must hold
/// `renderer_state.mutex`.
fn swapTerminalLocked(
    self: *Termio,
    new: terminalpkg.Terminal,
    continuation: terminalpkg.snapshot.Continuation,
) terminalpkg.Terminal {
    const old = self.terminal;
    self.terminal = new;
    // The restored history is numbered anew: the count tells a row number
    // read from the old terminal's scrollbar from one of this terminal
    // (`past_rows`).
    self.terminal.screens.get(.primary).?.pages.continueDropped(
        &old.screens.get(.primary).?.pages,
    );
    // Surface configuration, not owner state: the restored terminal keeps
    // this surface's prompt clear policy.
    self.terminal.flags.prompt_redraw_waits_for_shell = old.flags.prompt_redraw_waits_for_shell;
    self.terminal.flags.resize_anchors_frame_bottom = old.flags.resize_anchors_frame_bottom;
    // The same program still runs: what this surface saw it do after a
    // resize holds for the restored terminal too, with its answer to the
    // last one, and an answer that comes after the swap still counts.
    const answer = old.programRepaintAnswer();
    self.terminal.flags.program_repaints_from_top = answer.from_top;
    self.terminal.flags.program_repaint_misses = answer.misses;
    self.terminal.program_redraw.resized = old.program_redraw.resized;

    // The parser state belonged to the old byte stream. The snapshot's
    // continuation is the unfinished sequence of the new one; replaying it
    // also restarts continuation tracking.
    self.resetStreamLocked();
    switch (continuation) {
        .ground => {},
        .bytes => |bytes| self.terminal_stream.nextSlice(bytes),
    }

    if (self.grid_lock) |*lock| {
        lock.cols = self.terminal.cols;
        lock.rows = self.terminal.rows;
    }

    // A snapshot cut inside a synchronized update (mode 2026) holds frames
    // until the owner's output ends it. The parser starts the safety timer
    // when it sees the mode set; a restored mode needs the same timer, or a
    // lost end would stop drawing for good.
    if (self.terminal.modes.get(.synchronized_output)) {
        self.queueMessage(.{ .start_synchronized_output = {} }, .locked);
    }

    // Redraw everything, images included.
    self.terminal.flags.dirty.clear = true;
    if (comptime terminalpkg.options.kitty_graphics) {
        var it = self.terminal.screens.all.iterator();
        while (it.next()) |entry| entry.value.*.kitty_images.markDirty();
    }
    self.terminal_stream.handler.queueRender() catch {};
    return old;
}

/// The result of `restoreSnapshotLocalHistory`.
pub const LocalHistoryResult = enum {
    /// The READY terminal with this surface's reflowed history.
    restored,

    /// The READY terminal without history: the local history did not
    /// match the owner's.
    mismatch,
};

/// Restore the READY prefix that the owner encoded directly after it
/// resized, and keep this surface's own primary history instead of
/// receiving the owner's. The caller contract is in ghostty.h
/// (ghostty_surface_restore_snapshot_local_history).
///
/// The terminal lock is held only for two swaps, never for O(history)
/// work. The renderer holds its frames (renderer.State.hold_frames) from
/// the first swap until the result, so no frame shows the READY terminal
/// without the local history and images:
/// 1. Under the lock, swap in the READY terminal (as a READY restore
///    does). The old terminal is private to this call from then on:
///    output arrives on this thread only.
/// 2. Without the lock, resize the old terminal to the snapshot's grid the
///    way the owner resized (Terminal.resize with the READY's prompt
///    redraw and wraparound, which reflows the primary screen) and compare
///    its history digest at the READY's seam with the owner's
///    (`terminalpkg.history_digest.matches`). `expected.seam_rows` is
///    ignored: the seam is the READY's own history row count.
/// 3. On a match, still without the lock, decode the READY again and copy
///    the old primary history above its own history rows
///    (`PageList.prependHistoryFrom`).
///    The old terminal's Kitty images and placements (moved by its
///    reflow) go along to the screens it keeps (ImageStorage.moveFrom).
/// 4. Under the lock, swap that terminal in, unless a main-thread action
///    (clear, reset, selection) changed the live READY terminal since
///    step 1; then the live terminal stays and the result is a mismatch.
///
/// `bytes` hold exactly the READY prefix; bytes after READY are an error.
/// Errors leave the terminal unchanged (an in-progress HISTORY restore is
/// abandoned). After a result the snapshot is complete: a later
/// `.history` restore fails with NoSnapshotInProgress.
pub fn restoreSnapshotLocalHistory(
    self: *Termio,
    bytes: []const u8,
    expected: terminalpkg.history_digest.Digest,
) !LocalHistoryResult {
    if (self.backend != .manual) return error.NotManual;
    self.abandonSnapshotRestore();

    var decoded = try self.decodeReadyExact(bytes);
    defer decoded.deinit(self.alloc);
    var new = decoded.toOwned();

    // What the old terminal's reflow and the comparison need from the
    // READY, read before the READY terminal becomes the live one: the
    // owner's resize settings (a resize does not change them; the owner
    // may use other defaults than this surface), the grid and the seam.
    const owner_redraw = new.flags.shell_redraws_prompt;
    const owner_wraparound = new.modes.get(.wraparound);
    const cols = new.cols;
    const rows = new.rows;
    const seam: u64 = seam: {
        const pages = &new.screens.get(.primary).?.pages;
        break :seam pages.total_rows - pages.rows;
    };
    var want = expected;
    want.seam_rows = seam;

    // 1. Swap in the READY terminal, under the lock.
    var old: terminalpkg.Terminal = undefined;
    var limit_bytes: ?usize = undefined;
    var limit_lines: ?usize = undefined;
    // The place the person reads, kept on the restored terminal: a place
    // kept from an earlier restore whose history did not arrive, else the
    // old terminal's viewport (after its reflow below).
    var keep: ?ViewportKeep = null;
    var prior_keep = false;
    // The row it showed first, kept or following the active area: what a row
    // number read from it is followed from (`past_rows`).
    var anchor: ?ViewportKeep = null;
    // The live terminal changed outside the byte stream between the swaps.
    var live_changed = false;
    const live: LiveTerminalState = live: {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        if (self.keptViewportLocked()) |kept| {
            keep = kept;
            prior_keep = true;
        }
        self.viewport_keep = null;
        self.local_restore_scroll = .{};
        // Whether a frame of the READY terminal alone would show less than
        // the person sees now: a viewport in the history (READY carries only
        // the newest history rows) or Kitty images (they move over at step
        // 3). Otherwise the READY terminal shows exactly the reflowed screen
        // at the new grid, so frames keep drawing while the history reflows
        // off the lock: a resize never freezes the terminal for the length
        // of a whole-scrollback reflow.
        const hold = keep != null or primaryViewport(&self.terminal) != null or
            terminalHasKittyImages(&self.terminal);
        self.prepareRestoredTerminalLocked(&new);
        self.notePastRowsLocked(keep, keep != null or primaryViewport(&self.terminal) != null);
        old = self.swapTerminalLocked(new, decoded.continuation);
        // Frames that would show the READY terminal without the local
        // history and images are held until step 4 or the mismatch result
        // (released by the defer below, in every outcome).
        self.renderer_state.hold_frames = hold;
        // The config is read under the lock; step 3 needs the limits.
        limit_bytes = self.config.scrollback_limit_bytes;
        limit_lines = self.config.scrollback_limit_lines;
        break :live self.liveStateLocked();
    };
    defer old.deinit(self.alloc);
    defer self.renderer_wakeup.notify() catch {};
    // Runs before the wakeup above: release the frame hold under the lock
    // and redraw. On a mismatch the READY terminal alone is shown now.
    defer {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        self.renderer_state.hold_frames = false;
        // Not restored: the READY terminal (or a terminal changed between
        // the swaps) stays without the local history. The place is kept
        // for the READY + history the IO asks for next, with the moves
        // made meanwhile; the person's own change of the live terminal
        // wins.
        if (self.local_restore_scroll) |pending| {
            self.local_restore_scroll = null;
            if (!live_changed) {
                const was = &old.screens.get(.primary).?.pages;
                const total = was.scrollbar().total;
                const start = pending.start(keep, anchor, total, was.rows);
                self.viewport_keep = pending.adjust(start, total, was.rows);
                self.placeKeptViewportLocked();
            }
            // A row number from the old terminal waits for that history too.
            const was = &old.screens.get(.primary).?.pages;
            self.arriving = .{ .keep = anchor, .total = was.scrollbar().total, .rows = was.rows };
            self.anchorFromBottomLocked(self.arriving.?.fromBottom());
        }
        self.terminal.flags.dirty.clear = true;
        self.terminal_stream.handler.queueRender() catch {};
    }

    // 2. Reflow and compare, without the lock. Whether the local limit
    // cut the history is decided before the reflow too: a wider resize
    // (line limit) or a narrower one with short lines (byte limit) leaves
    // a cut history far below the limit.
    const cut_before = cut: {
        const pages = &old.screens.get(.primary).?.pages;
        break :cut pages.history_truncated and pages.historyAtLimit();
    };
    old.flags.shell_redraws_prompt = owner_redraw;
    old.modes.set(.wraparound, owner_wraparound);
    if (!prior_keep) keep = primaryViewport(&old);
    const old_primary = &old.screens.get(.primary).?.pages;
    anchor = keep orelse .{ .row = old_primary.total_rows - old_primary.rows, .from_bottom = old_primary.rows };
    const top: ?*terminalpkg.Pin = if (keep == null)
        old_primary.trackPin(old_primary.getTopLeft(.active)) catch null
    else
        null;
    old.resize(self.alloc, .{ .cols = cols, .rows = rows, .reflow = true }) catch |err| {
        log.warn("local history resize failed err={}", .{err});
        return .mismatch;
    };
    // The reflow moved the viewport with its rows, as a Ghostty surface's
    // own resize does.
    if (!prior_keep) keep = primaryViewport(&old);
    const old_pages = &old.screens.get(.primary).?.pages;
    anchor = keep orelse anchor: {
        const pin = top orelse break :anchor null;
        if (pin.garbage) break :anchor null;
        const point = old_pages.pointFromPin(.screen, pin.*) orelse break :anchor null;
        const row: usize = point.screen.y;
        break :anchor .{ .row = row, .from_bottom = old_pages.total_rows - row };
    };
    if (!terminalpkg.history_digest.matches(
        terminalpkg.history_digest.pagesAtSeam(old_pages, seam),
        old_pages.history_truncated and (cut_before or old_pages.historyAtLimit()),
        want,
    )) return .mismatch;

    // 3. A second READY terminal with the old history, without the lock.
    var again = self.decodeReadyExact(bytes) catch |err| {
        log.warn("local history decode failed err={}", .{err});
        return .mismatch;
    };
    defer again.deinit(self.alloc);
    var full = again.toOwned();
    var full_owned = true;
    defer if (full_owned) full.deinit(self.alloc);

    // The copy stops at this surface's limits, not the owner's encoded
    // ones (step 4 applies the rest of the local policy).
    full.setScrollbackMaxBytes(limit_bytes);
    full.setScrollbackMaxLines(limit_lines);
    {
        const full_primary = full.screens.get(.primary).?;
        const copied = full_primary.pages.prependHistoryFrom(
            self.alloc,
            old_pages,
            seam,
        ) catch |err| {
            log.warn("local history copy failed err={}", .{err});
            return .mismatch;
        };
        if (copied.semantic_prompt) full_primary.semantic_prompt.seen = true;
    }

    // The old terminal's Kitty images and placements, which its reflow
    // moved as a resize does, go to the screens the restored terminal
    // keeps. Step 4 applies this surface's Kitty limits to them.
    if (comptime terminalpkg.options.kitty_graphics) {
        const ScreenKey = @TypeOf(full.screens.active_key);
        for (std.enums.values(ScreenKey)) |key| {
            const src = old.screens.get(key) orelse continue;
            const dst = full.screens.get(key) orelse continue;
            dst.kitty_images.moveFrom(global.io(), self.alloc, dst, &src.kitty_images, src);
        }
    }

    if (comptime builtin.is_test) {
        if (test_between_swaps) |hook| hook(self);
    }

    // 4. Swap it in, under the lock, if the live terminal is still the
    // READY terminal of step 1.
    var ready_terminal: terminalpkg.Terminal = undefined;
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        if (!std.meta.eql(self.liveStateLocked(), live)) {
            live_changed = true;
            return .mismatch;
        }
        self.prepareRestoredTerminalLocked(&full);
        ready_terminal = self.swapTerminalLocked(full, again.continuation);
        full_owned = false;

        // Every history row is in: the person sees the rows they read,
        // then the moves they made while the restore ran.
        const pending = self.local_restore_scroll orelse PendingScroll{};
        self.local_restore_scroll = null;
        const primary = self.terminal.screens.get(.primary).?;
        const bar = primary.pages.scrollbar();
        if (pending.start(keep, anchor, bar.total, bar.len)) |start| primary.scroll(.{ .row = start.row });
        // A row number from the old terminal is followed from the row it
        // showed first, and one from the READY terminal, which is the newest
        // rows of this one, from the active area.
        const last = bar.total - bar.len;
        const anchor_row = if (anchor) |a| a.row else last;
        self.restored_anchor = rowName(&primary.pages, anchor_row);
        const ready_pages = &ready_terminal.screens.get(.primary).?.pages;
        const ready_bar = ready_pages.scrollbar();
        self.past_rows.add(.{
            .dropped = ready_pages.dropped_rows,
            .total = ready_bar.total,
            .rows = ready_bar.len,
            .viewport = ready_bar.total - ready_bar.len,
        }, @as(i64, @intCast(last)) - @as(i64, @intCast(anchor_row)));
        pending.apply(&self.terminal);
    }
    ready_terminal.deinit(self.alloc);
    return .restored;
}

/// Apply a Kitty image replay stream (kitty.graphics.replay.apply) that
/// the owner encoded after a snapshot. The caller contract is in
/// ghostty.h (ghostty_surface_apply_kitty_replay). Holds the terminal
/// lock; the stream parser and its continuation are not touched and
/// nothing is written to the pty.
pub fn applyKittyReplay(self: *Termio, bytes: []const u8) !void {
    if (self.backend != .manual) return error.NotManual;
    if (comptime !terminalpkg.options.kitty_graphics) return error.KittyGraphicsDisabled;
    defer self.renderer_wakeup.notify() catch {};
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    defer {
        var it = self.terminal.screens.all.iterator();
        while (it.next()) |entry| entry.value.*.kitty_images.markDirty();
        self.terminal_stream.handler.queueRender() catch {};
    }
    try terminalpkg.kitty.graphics.replay.apply(global.io(), self.alloc, &self.terminal, bytes);
}

/// Tests only: called between the two swaps of a local history restore,
/// in place of a main-thread action.
var test_between_swaps: ?*const fn (*Termio) void = null;

/// Identity of the live terminal's primary screen, to see whether
/// anything changed it between two lock holds. Caller must hold
/// `renderer_state.mutex`.
fn liveStateLocked(self: *Termio) LiveTerminalState {
    const primary = self.terminal.screens.get(.primary).?;
    return .{
        .epoch = self.live_epoch,
        .cols = self.terminal.cols,
        .rows = self.terminal.rows,
        .active_key = self.terminal.screens.active_key,
        .primary = primary,
        .first = primary.pages.pages.first,
        .total_rows = primary.pages.total_rows,
        .generation = self.terminal.screens.generation(.primary),
        .primary_selection = primary.selection != null,
        .active_selection = self.terminal.screens.active.selection != null,
    };
}

/// `viewport_keep` unless the viewport was moved to follow the active
/// area since it was placed (then it is dropped). Caller must hold
/// `renderer_state.mutex`.
/// Whether any screen of `t` holds a Kitty image.
fn terminalHasKittyImages(t: *terminalpkg.Terminal) bool {
    if (comptime !terminalpkg.options.kitty_graphics) return false;
    const ScreenKey = @TypeOf(t.screens.active_key);
    for (std.enums.values(ScreenKey)) |key| {
        const screen = t.screens.get(key) orelse continue;
        if (screen.kitty_images.images.count() > 0) return true;
    }
    return false;
}

fn keptViewportLocked(self: *Termio) ?ViewportKeep {
    const keep = self.viewport_keep orelse return null;
    const pages = &self.terminal.screens.get(.primary).?.pages;
    if (pages.viewport == .active and !keep.placed_active) {
        self.viewport_keep = null;
        return null;
    }
    return keep;
}

/// Place the live terminal's viewport at `viewport_keep` while history
/// arrives. Caller must hold `renderer_state.mutex`.
fn placeKeptViewportLocked(self: *Termio) void {
    if (self.viewport_keep) |*keep| placePrimaryFromBottom(&self.terminal, keep);
}

/// The history is complete: the kept row is the viewport's first row.
/// Caller must hold `renderer_state.mutex`.
fn finishKeptViewportLocked(self: *Termio) void {
    if (self.arriving) |arriving| {
        // Rows from the top now, like the kept place (`ViewportKeep.row`).
        if (arriving.keep) |keep| self.restored_anchor = rowName(
            &self.terminal.screens.get(.primary).?.pages,
            keep.row,
        );
        self.arriving = null;
    }
    const keep = self.keptViewportLocked() orelse return;
    self.viewport_keep = null;
    self.terminal.screens.get(.primary).?.scroll(.{ .row = keep.row });
}

const LiveTerminalState = struct {
    epoch: u64,
    cols: terminalpkg.size.CellCountInt,
    rows: terminalpkg.size.CellCountInt,
    active_key: terminalpkg.ScreenSet.Key,
    primary: *terminalpkg.Screen,
    first: ?*terminalpkg.PageList.List.Node,
    total_rows: usize,
    generation: usize,
    primary_selection: bool,
    active_selection: bool,
};

/// Decode exactly one READY prefix: bytes after READY are an error.
fn decodeReadyExact(self: *Termio, bytes: []const u8) !terminalpkg.snapshot.Decoded {
    var reader: std.Io.Reader = .fixed(bytes);
    var decoder: terminalpkg.snapshot.Decoder = .init(&reader);
    var decoded = try decoder.ready(self.alloc, global.io(), .{
        .max_continuation_bytes = snapshot_continuation_max_bytes,
    });
    errdefer decoded.deinit(self.alloc);
    if (reader.seek != bytes.len) return error.TrailingSnapshotBytes;
    return decoded;
}

/// The history digest of the live terminal's primary screen
/// (`terminalpkg.history_digest`). Takes the terminal lock.
pub fn historyDigest(self: *Termio) !terminalpkg.history_digest.Digest {
    if (self.backend != .manual) return error.NotManual;
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    return terminalpkg.history_digest.terminal(&self.terminal);
}

/// The screen digest of the live terminal's active screen
/// (`terminalpkg.screen_digest`): the header, and the row hashes in
/// `out[0..rows]` when `out` holds the active rows (else false, `out`
/// untouched). Takes the terminal lock.
pub fn screenDigest(
    self: *Termio,
    out: []u64,
) !terminalpkg.screen_digest.Result {
    if (self.backend != .manual) return error.NotManual;
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    return terminalpkg.screen_digest.terminal(&self.terminal, out);
}

/// Apply the surface's config as local policy to a terminal of a manual
/// backend restored from the owner's snapshot: Kitty image storage and
/// in-band loading, the scrollback byte and line limits, the default
/// palette and default background, foreground and cursor colors, and the
/// default cursor style and blink. Lowering a scrollback limit frees the
/// oldest complete history pages, never a page of the active area. The
/// program's state stays: palette entries it set (the palette mask),
/// OSC 10/11/12 overrides, and an explicit DECSCUSR shape. Caller must
/// hold `renderer_state.mutex` when `t` is the live terminal.
fn applyLocalPolicyLocked(self: *Termio, t: *terminalpkg.Terminal) void {
    t.setKittyGraphicsSizeLimit(self.alloc, self.config.image_storage_limit);
    t.setKittyGraphicsLoadingLimits(kittyLoadingLimits(self.backend));
    t.setScrollbackMaxBytes(self.config.scrollback_limit_bytes);
    t.setScrollbackMaxLines(self.config.scrollback_limit_lines);

    // Colors, as changeConfig applies them. A restore must not fail
    // here, so an allocation failure falls back to the built-in palette.
    t.colors.palette.changeDefault(self.alloc, self.config.palette) catch |err| {
        log.warn("error applying the default palette after a snapshot restore, using built-in default err={}", .{err});
        t.colors.palette.resetDefault(self.alloc);
    };
    // The restored terminal is drawn again in full anyway (new screens);
    // a palette mark is needed only when its colors differ from the
    // terminal it replaces.
    for (t.colors.palette.current, self.terminal.colors.palette.current) |a, b| {
        if (!a.eql(b)) {
            t.flags.dirty.palette = true;
            break;
        }
    }
    t.colors.background.default = self.config.background.toTerminalRGB();
    t.colors.foreground.default = self.config.foreground.toTerminalRGB();
    t.colors.cursor.default = cursor: {
        const color = self.config.cursor_color orelse break :cursor null;
        break :cursor color.toTerminalRGB() orelse break :cursor null;
    };

    // Cursor defaults, as the stream handler's changeConfig applies them:
    // a cursor that follows its default takes this surface's style, and
    // mode 12 (cursor blinking) takes this surface's default blink.
    t.setDefaultCursorStyle(self.config.cursor_style);
    t.setDefaultCursorBlink(self.config.cursor_blink);

    // setCursorStyle changes only the active screen. A snapshot taken on
    // the alternate screen keeps the owner's shape on the primary one,
    // and leaving the alternate screen (DECRC) does not restore the
    // shape, so a cursor that follows its default takes the local shape
    // on every screen.
    if (t.cursor.is_default) {
        var it = t.screens.all.iterator();
        while (it.next()) |entry| entry.value.*.cursor.cursor_style = t.cursor.default_style;
    }
}

/// Return the parser to ground and drop unfinished sequence state.
/// Caller must hold `renderer_state.mutex`.
fn resetStreamLocked(self: *Termio) void {
    const stream = &self.terminal_stream;
    const osc_alloc = stream.parser.osc_parser.alloc;
    const osc_unknown_max_bytes = stream.parser.osc_parser.unknown_max_bytes;
    stream.parser.deinit();
    stream.parser = .init();
    stream.parser.osc_parser.alloc = osc_alloc;
    stream.parser.osc_parser.unknown_max_bytes = osc_unknown_max_bytes;
    stream.utf8decoder = .{};
    if (stream.continuation) |*tracker| tracker.reset();
    stream.handler.resetSequenceState();
}

/// Apply the complete history records in `bytes` (after any pending
/// bytes) and keep the start of an incomplete record for the next call.
///
/// The decoder reads one record header ahead after each PAGE (upstream
/// 1.4: to find the page's Kitty placements) and keeps it, or the error
/// reading it, for its next step. So each step reads from complete records
/// only: a read ahead then either takes a whole record's header (the
/// decoder holds it and its payload starts the kept bytes) or finds the end
/// of the complete records, which only means more bytes are coming, so that
/// EndOfStream is cleared rather than kept.
fn applySnapshotHistory(self: *Termio, bytes: []const u8) !void {
    const restore: *SnapshotRestore = if (self.snapshot_restore) |*v| v else return;
    errdefer self.abandonSnapshotRestore();

    try restore.pending.appendSlice(self.alloc, bytes);
    var reader: std.Io.Reader = .fixed(restore.pending.items);
    restore.decoder.source = &reader;

    var applied = false;
    defer if (applied) self.renderer_wakeup.notify() catch {};

    while (true) {
        // A truncated record fails with EndOfStream before it changes
        // the terminal (a page is decoded into its own allocation and
        // joined only when complete), so rewinding the decoder and the
        // reader to this point is exact.
        const saved = restore.decoder;
        const start = reader.seek;

        // The bytes come from another machine: refuse a record that
        // claims more than any history record holds, and tell a record
        // that is still arriving from one that is malformed (below).
        const complete = try completeSnapshotRecords(
            restore.pending.items[start..],
            snapshotHeldHeader(&restore.decoder),
        );

        // The decoder sees the complete records only.
        reader = .fixed(restore.pending.items[0 .. start + complete.bytes]);
        reader.seek = start;

        const progress = progress: {
            self.renderer_state.mutex.lockUncancelable(global.io());
            defer self.renderer_state.mutex.unlock(global.io());
            _ = self.keptViewportLocked();
            const step = restore.decoder.next(self.alloc, &self.terminal);
            if (step) |page| {
                if (page == null) self.finishKeptViewportLocked() else self.placeKeptViewportLocked();
            } else |_| {}
            break :progress step;
        } catch |err| switch (err) {
            error.EndOfStream => {
                // The reader holds complete records only, so a step that
                // needs a record still arriving stops at their end. Running
                // out of bytes before that end means a record's payload is
                // shorter than its contents: malformed. So does running
                // out with as many complete records as one step reads (two
                // HISTORY manifests, a PAGE or FINISH, its placements).
                if (reader.seek < start + complete.bytes or
                    complete.count >= max_records_per_history_step)
                {
                    return error.MalformedSnapshot;
                }
                restore.decoder = saved;
                reader.seek = start;
                break;
            },
            else => return err,
        };

        // The read ahead after a page reached the end of the complete
        // records: nothing was consumed, and the next bytes may hold the
        // record, so it is not an error yet.
        clearSnapshotLookaheadEnd(&restore.decoder);

        // FINISH: the snapshot is complete.
        const page = progress orelse {
            self.abandonSnapshotRestore();
            return;
        };
        switch (page) {
            .page => |p| if (p.rows > 0) {
                applied = true;
            },
            // Kitty image pixels: a manual surface's snapshot history
            // carries none (encodeSnapshot passes no Kitty plan).
            .image => {},
        }
    }

    // Keep only the incomplete record (after a header the decoder holds,
    // its payload).
    const consumed = reader.seek;
    const rest = restore.pending.items.len - consumed;
    @memmove(
        restore.pending.items[0..rest],
        restore.pending.items[consumed..],
    );
    restore.pending.shrinkRetainingCapacity(rest);
}

/// The record header the decoder read ahead and holds for its next step.
fn snapshotHeldHeader(decoder: *const terminalpkg.snapshot.Decoder) ?terminalpkg.snapshot.record.Header {
    return switch (decoder.state) {
        .history => |history| history.pending_header,
        else => null,
    };
}

/// Clear a read-ahead EndOfStream (see `applySnapshotHistory`).
fn clearSnapshotLookaheadEnd(decoder: *terminalpkg.snapshot.Decoder) void {
    switch (decoder.state) {
        .history => |*history| if (history.pending_error) |err| {
            if (err == error.EndOfStream) history.pending_error = null;
        },
        else => {},
    }
}

/// The most records one `Decoder.next` call reads: the HISTORY manifests
/// of both screens (when the first has no pages), one PAGE or FINISH, and
/// the Kitty placements pinned to that PAGE.
const max_records_per_history_step = 4;

/// The largest snapshot record payload a restore accepts. PAGE records
/// are the largest (one terminal page); this bounds the bytes a restore
/// buffers for an incomplete record.
const max_snapshot_record_payload = 64 * 1024 * 1024;

const CompleteSnapshotRecords = struct {
    /// Complete records, up to `max_records_per_history_step`.
    count: usize,
    /// Their bytes from the start of the buffer.
    bytes: usize,
};

/// Count the complete records at the start of `bytes`, up to
/// `max_records_per_history_step`, from their headers (u16 tag, u32
/// payload length, u32 CRC32C, little-endian). `held` is the header of a
/// record the decoder already read: its payload starts `bytes`. A PAGE
/// counts only once what follows it is known: the decoder reads the next
/// header right after a PAGE and, when it is the PAGE's Kitty placements
/// (`kitty_image_page_placements`), decodes them in the same step, so the
/// PAGE waits for that header and those placements. Fails for a payload
/// length over `max_snapshot_record_payload`.
fn completeSnapshotRecords(
    bytes: []const u8,
    held: ?terminalpkg.snapshot.record.Header,
) error{SnapshotRecordTooLarge}!CompleteSnapshotRecords {
    const header_len = 10;
    const page_tag: u16 = @backingInt(terminalpkg.snapshot.record.Tag.page);
    const placements_tag: u16 = @backingInt(terminalpkg.snapshot.record.Tag.kitty_image_page_placements);
    const tag_known = struct {
        fn f(tag: u16) bool {
            const t: terminalpkg.snapshot.record.Tag = @fromBackingInt(tag);
            return t.known();
        }
    }.f;
    var end: CompleteSnapshotRecords = .{ .count = 0, .bytes = 0 };
    // The last end where the decoder may stop: not right after a PAGE whose
    // follow-up header is unknown or is its placements.
    var safe = end;
    var last_tag: ?u16 = null;
    if (held) |header| {
        if (header.payload_len > max_snapshot_record_payload) return error.SnapshotRecordTooLarge;
        if (bytes.len < header.payload_len) return safe;
        end = .{ .count = 1, .bytes = header.payload_len };
        last_tag = @backingInt(header.tag);
    }
    while (true) {
        // Records of tags this build does not know (a newer sender's) are
        // skipped by the decoder wherever it reads a header, so they
        // neither count nor say what follows a PAGE.
        var skipped: usize = 0;
        var next_tag: ?u16 = null;
        var next_len: usize = 0;
        while (true) {
            const rest = bytes[end.bytes + skipped ..];
            if (rest.len < header_len) break;
            const payload_len = std.mem.readInt(u32, rest[2..6], .little);
            if (payload_len > max_snapshot_record_payload) return error.SnapshotRecordTooLarge;
            const record_len = header_len + @as(usize, payload_len);
            const tag = std.mem.readInt(u16, rest[0..2], .little);
            if (tag_known(tag)) {
                next_tag = tag;
                next_len = record_len;
                break;
            }
            if (rest.len < record_len) break;
            skipped += record_len;
        }
        const stops_cleanly = last_tag != page_tag or
            (next_tag != null and next_tag.? != placements_tag);
        if (stops_cleanly) safe = end;
        if (end.count >= max_records_per_history_step or next_tag == null) break;
        if (bytes.len - end.bytes - skipped < next_len) break;
        end.bytes += skipped + next_len;
        end.count += 1;
        last_tag = next_tag;
    }
    return safe;
}

/// Forget a snapshot whose history is still arriving.
fn abandonSnapshotRestore(self: *Termio) void {
    var restore = self.snapshot_restore orelse return;
    restore.pending.deinit(self.alloc);
    self.snapshot_restore = null;
}

/// Encode the terminal as a GHOSTSNP snapshot (upstream libghostty-vt
/// `snapshot`) into `writer`: the READY prefix, the history after it, or
/// both (`.complete`, the same bytes as `snapshot.encode`). Only a manual
/// backend encodes snapshots, on the thread that calls `processOutput`,
/// so the encoding matches the bytes parsed so far. Holds the terminal
/// lock for the whole encoding.
pub fn encodeSnapshot(
    self: *Termio,
    writer: *std.Io.Writer,
    phase: apprt.SurfaceSnapshotPhase,
) !void {
    if (self.backend != .manual) return error.NotManual;
    const snapshot = terminalpkg.snapshot;

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    // The unfinished escape sequence at the end of the parsed output.
    var continuation_bytes: std.Io.Writer.Allocating = .init(self.alloc);
    defer continuation_bytes.deinit();
    self.terminal_stream.writeContinuation(&continuation_bytes.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    const continuation: snapshot.Continuation = if (continuation_bytes.written().len == 0)
        .ground
    else
        .{ .bytes = continuation_bytes.written() };

    const t = &self.terminal;
    var stream: snapshot.record.Writer = .init(self.alloc, writer);
    defer stream.deinit();

    if (phase != .history) {
        try snapshot.continuation.validate(continuation);
        try snapshot.envelope.encode(stream.writer());
        try snapshot.terminal.encode(t, &stream);
        try snapshot.screen.encode(t.screens.get(.primary).?, .primary, &stream);
        if (t.screens.get(.alternate)) |alternate| {
            try snapshot.screen.encode(alternate, .alternate, &stream);
        }
        try snapshot.continuation.encode(continuation, &stream);
        try snapshot.checkpoint.encode(.ready, &stream);
    }

    if (phase != .ready) {
        try snapshot.history.encode(t.screens.get(.primary).?, .primary, &stream, null);
        if (t.screens.get(.alternate)) |alternate| {
            try snapshot.history.encode(alternate, .alternate, &stream, null);
        }
        try snapshot.checkpoint.encode(.finish, &stream);
    }
}

/// Make a size report.
pub fn sizeReport(self: *Termio, td: *ThreadData, style: termio.Message.SizeReport) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    try self.sizeReportLocked(td, style);
}

fn sizeReportLocked(self: *Termio, td: *ThreadData, style: termio.Message.SizeReport) !void {
    if (self.suppress_terminal_responses) return;
    const grid_size = self.gridSizeLocked();
    const report_size: terminalpkg.size_report.Size = .{
        .rows = grid_size.rows,
        .columns = grid_size.columns,
        .cell_width = self.size.cell.width,
        .cell_height = self.size.cell.height,
    };

    // 1024 bytes should be enough for size report since report
    // in columns and pixels.
    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.size_report.encode(
        &writer,
        style,
        report_size,
    );

    try self.queueWrite(td, writer.buffered(), false);
}

/// Reset the synchronized output mode. This is usually called by timer
/// expiration from the termio thread.
pub fn resetSynchronizedOutput(self: *Termio) void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.terminal.programSyncCut();
    self.terminal.modes.set(.synchronized_output, false);
    self.renderer_wakeup.notify() catch {};
}

/// Clear the screen.
pub fn clearScreen(self: *Termio, td: *ThreadData, history: bool) !void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // If we're on the alternate screen, we do not clear. Since this is an
        // emulator-level screen clear, this messes up the running programs
        // knowledge of where the cursor is and causes rendering issues. So,
        // for alt screen, we do nothing.
        if (self.terminal.screens.active_key == .alternate) return;
        self.live_epoch +%= 1;

        // Clear our selection
        self.terminal.screens.active.clearSelection();

        // Clear our scrollback
        if (history) self.terminal.eraseDisplay(.scrollback, false);

        // If we're not at a prompt, we just delete above the cursor.
        if (!self.terminal.cursorIsAtPrompt()) {
            if (self.terminal.screens.active.cursor.y > 0) {
                self.terminal.screens.active.eraseActive(
                    self.terminal.screens.active.cursor.y - 1,
                );
            }

            // Clear all Kitty graphics state for this screen. This copies
            // Kitty's behavior when Cmd+K deletes all Kitty graphics. I
            // didn't spend time researching whether it only deletes Kitty
            // graphics that are placed above the cursor or if it deletes
            // all of them. We delete all of them for now but if this behavior
            // isn't fully correct we should fix this later.
            self.terminal.screens.active.kitty_images.delete(
                self.terminal.io(),
                self.terminal.screens.active.alloc,
                &self.terminal,
                .{ .all = true },
            );

            return;
        }

        // At a prompt, we want to first fully clear the screen, and then after
        // send a FF (0x0C) to the shell so that it can repaint the screen.
        // Mark the current row as a not a prompt so we can properly
        // clear the full screen in the next eraseDisplay call.
        // TODO: fix this
        // self.terminal.markSemanticPrompt(.command);
        // assert(!self.terminal.cursorIsAtPrompt());
        self.terminal.eraseDisplay(.complete, false);
    }

    // If we reached here it means we're at a prompt, so we send a form-feed.
    try self.queueWrite(td, &[_]u8{0x0C}, false);
}

/// Scroll the viewport
pub fn scrollViewport(
    self: *Termio,
    scroll: terminalpkg.Terminal.ScrollViewport,
) void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        self.scrollViewportLocked(scroll);
    }
    // The termio thread applies scrolls the main thread handed over while
    // the lock was busy (Surface.scrollCallback): draw them.
    self.renderer_wakeup.notify() catch {};
}

/// Scroll the viewport for the person (the wheel, keys, a binding, the
/// scroller): every viewport move a person makes comes through here, so a
/// snapshot restore keeps it (`viewport_keep`, `local_restore_scroll`).
/// Caller must hold `renderer_state.mutex`.
pub fn scrollViewportLocked(
    self: *Termio,
    scroll: terminalpkg.Terminal.ScrollViewport,
) void {
    // The person's own move wins over a place kept for them.
    self.viewport_keep = null;
    if (self.local_restore_scroll) |*pending| {
        pending.add(scroll);
        // Between a local history restore's swaps the live terminal is the
        // READY one, with only its newest history rows: a frame of it
        // scrolled up would show those, then jump at the second swap. Hold
        // frames from here to the restore's result (released there in every
        // outcome) when the restore did not already.
        self.renderer_state.hold_frames = true;
    }
    self.terminal.scrollViewport(scroll);
}

/// `Surface.scrollToRow`: the viewport goes to the row that had number `row`
/// when `dropped` rows had been removed from the top, also when a snapshot
/// restore replaced the terminal since (`past_rows`). Caller must hold
/// `renderer_state.mutex`.
pub fn scrollToRowLocked(self: *Termio, row: u64, dropped: u64) terminalpkg.Scrollbar {
    const pages = &self.terminal.screens.active.pages;
    const primary = self.terminal.screens.active_key == .primary;
    if (primary) {
        switch (self.past_rows.find(row, dropped)) {
            .live => {},
            .bottom => {
                self.scrollViewportLocked(.bottom);
                return pages.scrollbar();
            },
            .offset => |offset| {
                self.scrollFromAnchorLocked(offset);
                return pages.scrollbar();
            },
        }
    }
    const target = pages.rowNow(
        std.math.cast(usize, row) orelse std.math.maxInt(usize),
        dropped,
    );
    // (With no scrollback the first row is the active area's top as well: the
    // viewport follows, it does not stay on the first row.)
    const last = pages.total_rows - pages.rows;
    if (target >= last) {
        self.scrollViewportLocked(.bottom);
    } else if (primary and self.local_restore_scroll != null) {
        // This is the READY terminal of a local history restore: the newest
        // rows of the one that replaces it, where the same row has another
        // index but is as far above the active area.
        self.scrollViewportLocked(.bottom);
        self.scrollViewportLocked(.{ .delta = -@as(isize, @intCast(last - target)) });
    } else if (primary and target == 0 and self.arriving != null) {
        // The oldest row so far. A viewport at the top would go up with every
        // page of history that comes in above it; this one stays on the row.
        self.scrollFromAnchorLocked(rowName(pages, 0) -| self.restored_anchor);
    } else {
        self.scrollViewportLocked(.{ .row = target });
    }
    return pages.scrollbar();
}

/// The viewport goes to the row `offset` rows below the place the live
/// terminal was restored at (`PastRows`). Caller must hold
/// `renderer_state.mutex`.
fn scrollFromAnchorLocked(self: *Termio, offset: i64) void {
    // Between the swaps of a local history restore: the move is made on the
    // restored terminal. It goes to one row, so no move before it counts. The
    // READY terminal need not have that row: it goes near it, and no frame
    // shows that (as for every move, `scrollViewportLocked`).
    if (self.local_restore_scroll) |*pending| {
        pending.* = .{ .from_anchor = offset };
        self.renderer_state.hold_frames = true;
        self.terminal.scrollViewport(.bottom);
        self.terminal.scrollViewport(.{ .delta = @intCast(offset) });
        return;
    }

    // The row may not have come in yet: it is the place that is kept now.
    if (self.arriving) |arriving| {
        const move: PendingScroll = .{ .from_anchor = offset };
        self.viewport_keep = move.start(null, arriving.keep, arriving.total, arriving.rows);
        if (self.viewport_keep) |*keep| {
            // Output since the restore is below that terminal's last row.
            const pages = &self.terminal.screens.get(.primary).?.pages;
            const output = rowName(pages, pages.scrollbar().total) -|
                self.restored_anchor -| @as(i64, @intCast(arriving.fromBottom()));
            keep.from_bottom += @intCast(@max(output, 0));
        }
        self.terminal.scrollViewport(.bottom);
        self.placeKeptViewportLocked();
        return;
    }

    const pages = &self.terminal.screens.get(.primary).?.pages;
    const bar = pages.scrollbar();
    const index = self.restored_anchor +| offset -| rowName(pages, 0);
    const last: i64 = @intCast(bar.total - bar.len);
    self.scrollViewportLocked(if (index >= last)
        .bottom
    else
        .{ .row = @intCast(@max(index, 0)) });
}

/// Applies a wheel scroll the main thread handed over (``Message.scroll_wheel``)
/// under the terminal lock, by the mode the terminal has now: the handoff
/// decided on what the renderer last saw, and output parsed since may have
/// turned on mouse reporting or alternate-screen arrow scrolling. Same
/// encodings as Surface.scrollCallback.
pub fn scrollWheel(self: *Termio, td: *ThreadData, w: termio.Message.ScrollWheel) void {
    if (w.delta_y == 0) return;
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        const t = &self.terminal;
        const up = w.delta_y > 0;
        const rows: usize = @intCast(@abs(w.delta_y));
        if (t.screens.active_key == .alternate and t.flags.mouse_event == .none and
            t.modes.get(.mouse_alternate_scroll))
        {
            t.screens.active.clearSelection();
            const seq: []const u8 = if (t.modes.get(.cursor_keys))
                (if (up) "\x1bOA" else "\x1bOB")
            else
                (if (up) "\x1b[A" else "\x1b[B");
            const linefeed = t.modes.get(.linefeed);
            for (0..rows) |_| self.queueWrite(td, seq, linefeed) catch |err| {
                log.warn("handed-over wheel scroll write failed err={}", .{err});
                return;
            };
        } else if (w.mouse_reporting and t.flags.mouse_event != .none) {
            t.screens.active.clearSelection();
            var opts: inputpkg.mouse_encode.Options = .fromTerminal(t, self.size);
            opts.any_button_pressed = w.any_button_pressed;
            const linefeed = t.modes.get(.linefeed);
            for (0..rows) |_| {
                var data: [64]u8 = undefined;
                var writer: std.Io.Writer = .fixed(&data);
                inputpkg.mouse_encode.encode(&writer, .{
                    .button = if (up) .four else .five,
                    .action = .press,
                    .mods = w.mods,
                    .pos = .{ .x = w.x, .y = w.y },
                }, opts) catch return;
                const written = writer.buffered();
                if (written.len == 0) continue;
                self.queueWrite(td, written, linefeed) catch |err| {
                    log.warn("handed-over wheel report write failed err={}", .{err});
                    return;
                };
            }
        } else {
            self.scrollViewportLocked(.{ .delta = w.delta_y * -1 });
        }
    }
    self.renderer_wakeup.notify() catch {};
}

/// Jump the viewport to the prompt.
pub fn jumpToPrompt(self: *Termio, delta: isize) !void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        self.live_epoch +%= 1;
        self.terminal.screens.active.scroll(.{ .delta_prompt = delta });
    }

    try self.renderer_wakeup.notify();
}

/// Called when focus is gained or lost (when focus events are enabled)
pub fn focusGained(self: *Termio, td: *ThreadData, focused: bool) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    const focus_event = self.renderer_state.terminal.modes.get(.focus_event);
    self.renderer_state.mutex.unlock(global.io());

    // If we have focus events enabled, we send the focus event.
    if (focus_event) {
        var buf: [terminalpkg.focus.max_encode_size]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        terminalpkg.focus.encode(&writer, if (focused) .gained else .lost) catch |err| {
            log.err("error encoding focus event err={}", .{err});
            return;
        };
        try self.queueWrite(td, writer.buffered(), false);
    }

    // We always notify our backend of focus changes.
    try self.backend.focusGained(td, focused);
}

/// Process output from the pty. This is the manual API that users can
/// call with pty data but it is also called by the read thread when using
/// an exec subprocess.
pub fn processOutput(self: *Termio, buf: []const u8) void {
    // We are modifying terminal state from here on out and we need
    // the lock to grab our read data.
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.processOutputLocked(buf);
}

/// Process output from readdata but the lock is already held.
fn processOutputLocked(self: *Termio, buf: []const u8) void {
    self.applyPendingSizeLocked();

    // Schedule a render. We can call this first because we have the lock.
    // A hidden renderer with its compression timer armed needs no wake
    // (renderer.State.output_wakes); it rebuilds everything when shown.
    if (self.renderer_state.output_wakes.load(.acquire)) {
        self.terminal_stream.handler.queueRender() catch unreachable;
    } else {
        _ = self.renderer_state.output_wakes_skipped.fetchAdd(1, .monotonic);
    }

    // Whenever a character is typed, we ensure the cursor is in the
    // non-blink state so it is rendered if visible. If we're under
    // HEAVY read load, we don't want to send a ton of these so we
    // use a timer under the covers
    const now = std.Io.Timestamp.now(global.io(), .awake);
    cursor_reset: {
        if (self.last_cursor_reset) |last| {
            if (last.durationTo(now).toMilliseconds() <= 500) {
                break :cursor_reset;
            }
        }

        self.last_cursor_reset = now;
        _ = self.renderer_mailbox.push(global.io(), .{
            .reset_cursor_blink = {},
        }, .{ .instant = {} });
    }

    // If we have an inspector, we enter SLOW MODE because we need to
    // process a byte at a time alternating between the inspector handler
    // and the termio handler. This is very slow compared to our optimizations
    // below but at least users only pay for it if they're using the inspector.
    if (self.renderer_state.inspector) |insp| {
        for (buf, 0..) |byte, i| {
            insp.recordPtyRead(
                self.alloc,
                &self.terminal,
                buf[i .. i + 1],
            ) catch |err| {
                log.err("error recording pty read in inspector err={}", .{err});
            };

            self.terminal_stream.next(byte);
        }
    } else {
        self.terminal_stream.nextSlice(buf);
    }

    // A picture the program drew without synchronized output is whole at
    // the end of a read (`Terminal.ProgramRedraw`, read by the renderer).
    if (buf.len > 0) self.terminal.programOutputEnd();

    // If our stream handling caused messages to be sent to the mailbox
    // thread, then we need to wake it up so that it processes them.
    if (self.terminal_stream.handler.termio_messaged) {
        self.terminal_stream.handler.termio_messaged = false;
        self.mailbox.notify();
    }
}

/// Sends a DSR response for the current color scheme to the pty.
/// Record a Kitty clipboard protocol session grant so future requests
/// carrying the password skip the permission prompt.
pub fn kittyClipboardGrant(
    self: *Termio,
    pw: []const u8,
    dir: terminalpkg.kitty.clipboard.Grants.Direction,
) error{OutOfMemory}!void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    try self.terminal_stream.handler.kittyClipboardGrant(pw, dir);
}

pub fn colorSchemeReport(self: *Termio, td: *ThreadData, force: bool) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    try self.colorSchemeReportLocked(td, force);
}

pub fn colorSchemeReportLocked(self: *Termio, td: *ThreadData, force: bool) !void {
    if (self.suppress_terminal_responses) return;
    if (!force and !self.renderer_state.terminal.modes.get(.report_color_scheme)) {
        return;
    }
    const scheme: terminalpkg.device_status.ColorScheme = switch (self.color_scheme) {
        .light => .light,
        .dark => .dark,
    };

    var buf: [terminalpkg.device_status.max_color_scheme_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.device_status.encodeColorSchemeReport(&writer, scheme);
    try self.queueWrite(td, writer.buffered(), false);
}

/// Sends a visibility report to the pty. Unforced reports are only sent while
/// DEC mode 2033 is enabled.
pub fn visibilityReport(
    self: *Termio,
    td: *ThreadData,
    visible: bool,
    force: bool,
) !void {
    if (self.suppress_terminal_responses) return;

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    if (!force and !self.renderer_state.terminal.modes.get(.report_visibility)) {
        return;
    }

    var buf: [terminalpkg.device_status.max_visibility_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.device_status.encodeVisibilityReport(
        &writer,
        if (visible) .potentially_visible else .not_visible,
    );
    try self.queueWrite(td, writer.buffered(), false);
}

/// ThreadData is the data created and stored in the termio thread
/// when the thread is started and destroyed when the thread is
/// stopped.
///
/// All of the fields in this struct should only be read/written by
/// the termio thread. As such, a lock is not necessary.
pub const ThreadData = struct {
    /// Allocator used for the event data
    alloc: Allocator,

    /// The event loop associated with this thread. This is owned by
    /// the Thread but we have a pointer so we can queue new work to it.
    loop: *xev.Loop,

    /// The shared render state
    renderer_state: *renderer.State,

    /// Mailboxes for different threads
    surface_mailbox: apprt.surface.Mailbox,

    /// Data associated with the backend implementation (i.e. pty/exec state)
    backend: termio.backend.ThreadData,
    mailbox: *termio.Mailbox,

    pub fn deinit(self: *ThreadData) void {
        self.backend.deinit(self.alloc);
        self.* = undefined;
    }
};

/// Get information about the process(es) attached to the backend. Returns
/// `null` if there was an error getting the information or the information is
/// not available on a particular platform.
pub fn getProcessInfo(self: *Termio, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
    return self.backend.getProcessInfo(info);
}

/// Collects io_write_cb bytes for the manual backend tests.
const TestSink = struct {
    out: std.ArrayList(u8) = .empty,

    fn cb(ud: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void {
        const self: *TestSink = @ptrCast(@alignCast(ud.?));
        self.out.appendSlice(std.testing.allocator, ptr[0..len]) catch
            @panic("OOM");
    }

    /// Check the bytes written since the last check, then forget them.
    /// (Clearing the list invalidates its old contents, so the check
    /// happens first.)
    fn expect(self: *TestSink, expected: []const u8) !void {
        defer self.out.clearRetainingCapacity();
        try std.testing.expectEqualStrings(expected, self.out.items);
    }
};

/// Pop and free every message queued for the termio thread.
fn testDrainMailbox(mailbox: *termio.Mailbox) usize {
    var n: usize = 0;
    while (mailbox.spsc.queue.pop(global.io())) |msg| {
        msg.deinit();
        n += 1;
    }
    return n;
}

/// Run `body` against a Termio with a manual backend. The surface
/// mailbox is not set up: nothing in these tests sends to it.
fn testManualTermio(
    mirror: bool,
    comptime body: anytype,
) !void {
    const testing = std.testing;
    const alloc = testing.allocator;

    var config: configpkg.Config = try .default(alloc);
    defer config.deinit();

    var sink: TestSink = .{};
    defer sink.out.deinit(alloc);

    var mutex: std.Io.Mutex = .init;
    var renderer_state: renderer.State = .{ .mutex = &mutex, .terminal = undefined };
    const renderer_mailbox = try renderer.Thread.Mailbox.create(alloc);
    defer renderer_mailbox.destroy(alloc);
    var renderer_wakeup = try xev.Async.init();
    defer renderer_wakeup.deinit();

    var io: Termio = undefined;
    try Termio.init(&io, alloc, .{
        .size = .{
            .screen = .{ .width = 800, .height = 480 },
            .cell = .{ .width = 10, .height = 20 },
            .padding = .{},
        },
        .full_config = &config,
        .config = try .init(alloc, &config),
        .color_scheme = .light,
        .backend = .{ .manual = try termio.Manual.init(alloc, .{
            .write_cb = TestSink.cb,
            .write_userdata = &sink,
            .mirror = mirror,
        }) },
        .suppress_terminal_responses = mirror,
        .mailbox = try termio.Mailbox.initSPSC(alloc),
        .renderer_state = &renderer_state,
        .renderer_wakeup = renderer_wakeup,
        .renderer_mailbox = renderer_mailbox,
        .surface_mailbox = undefined,
    });
    defer io.deinit();
    renderer_state.terminal = &io.terminal;

    try body(&io, &sink, mirror);
    while (renderer_mailbox.pop(global.io())) |_| {}
}

test "manual: queueMessage delivers input on the calling thread" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            io.queueMessage(.{ .write_stable = "a" }, .unlocked);
            try sink.expect("a");

            // A caller that holds the renderer state lock.
            {
                io.renderer_state.mutex.lockUncancelable(global.io());
                defer io.renderer_state.mutex.unlock(global.io());
                io.queueMessage(try termio.Message.writeReq(alloc, @as([]const u8, "b")), .locked);
            }
            try sink.expect("b");

            // An allocated write is delivered and freed (the testing
            // allocator checks for leaks).
            const long: []const u8 = &@as([80]u8, std.simd.repeat(80, "0123456789".*));
            io.queueMessage(try termio.Message.writeReq(alloc, long), .unlocked);
            try sink.expect(long);

            // Linefeed mode (LNM) from the output applies to input.
            io.terminal.modes.set(.linefeed, true);
            io.queueMessage(.{ .write_stable = "\r" }, .unlocked);
            try sink.expect("\r\n");
            io.terminal.modes.set(.linefeed, false);

            // Nothing went through the termio thread.
            try testing.expectEqual(@as(usize, 0), testDrainMailbox(&io.mailbox));
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: focus reports follow mode 1004" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;

            io.queueMessage(.{ .focused = true }, .unlocked);
            try sink.expect("");

            io.terminal.modes.set(.focus_event, true);
            io.queueMessage(.{ .focused = true }, .unlocked);
            try sink.expect("\x1b[I");
            io.queueMessage(.{ .focused = false }, .unlocked);
            try sink.expect("\x1b[O");

            // With the lock held the focus report takes the mailbox.
            {
                io.renderer_state.mutex.lockUncancelable(global.io());
                defer io.renderer_state.mutex.unlock(global.io());
                io.queueMessage(.{ .focused = true }, .locked);
            }
            try sink.expect("");
            try testing.expectEqual(@as(usize, 1), testDrainMailbox(&io.mailbox));
        }
    }.run;

    // User focus reports are input, so a mirror sends them too.
    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: resize applies before queueMessage returns" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, mirror: bool) !void {
            const testing = std.testing;

            try testing.expectEqual(@as(usize, 80), io.terminal.cols);
            io.terminal.modes.set(.in_band_size_reports, true);
            io.queueMessage(.{ .resize = .{
                .screen = .{ .width = 400, .height = 480 },
                .cell = .{ .width = 10, .height = 20 },
                .padding = .{},
            } }, .unlocked);
            try testing.expectEqual(@as(usize, 40), io.terminal.cols);

            // The mode 2048 size report is a report: only MANUAL sends it.
            if (mirror) {
                try sink.expect("");
            } else {
                try sink.expect("\x1b[48;24;40;480;400t");
            }
            try testing.expectEqual(@as(usize, 0), testDrainMailbox(&io.mailbox));
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: set_grid locks the grid and resizes change only pixels" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, mirror: bool) !void {
            const testing = std.testing;

            try testing.expect(!io.gridState().locked);
            try testing.expect(io.setGrid(20, 5, 7));
            try testing.expectEqual(GridState{
                .locked = true,
                .cols = 20,
                .rows = 5,
                .generation = 7,
            }, io.gridState());

            // A view resize keeps the locked grid and stores the pixels.
            io.queueMessage(.{ .resize = .{
                .screen = .{ .width = 400, .height = 480 },
                .cell = .{ .width = 10, .height = 20 },
                .padding = .{},
            } }, .unlocked);
            try testing.expectEqual(@as(usize, 20), io.terminal.cols);
            try testing.expectEqual(@as(usize, 5), io.terminal.rows);
            try testing.expectEqual(@as(u32, 400), io.size.screen.width);

            // Older generations and zero sizes are refused.
            try testing.expect(!io.setGrid(30, 6, 6));
            try testing.expect(!io.setGrid(0, 6, 8));
            try testing.expectEqual(@as(usize, 20), io.terminal.cols);
            try testing.expectEqual(@as(u64, 7), io.gridState().generation);

            // A newer generation with the same grid stores the generation.
            try testing.expect(io.setGrid(20, 5, 8));
            try testing.expectEqual(@as(u64, 8), io.gridState().generation);

            // The mode 2048 size report follows the grid: MANUAL only.
            io.terminal.modes.set(.in_band_size_reports, true);
            try testing.expect(io.setGrid(30, 6, 9));
            if (mirror) {
                try sink.expect("");
            } else {
                try sink.expect("\x1b[48;6;30;120;300t");
            }
            try testing.expectEqual(@as(usize, 0), testDrainMailbox(&io.mailbox));
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: a mirror never reflows" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, mirror: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(10, 3, 1));
            io.processOutput("0123456789AB");
            try testing.expect(io.setGrid(5, 3, 2));

            const str = try io.terminal.plainString(alloc);
            defer alloc.free(str);
            // MANUAL reflows the soft-wrapped line; a mirror clips it and
            // waits for the owner's snapshot.
            try testing.expectEqual(!mirror, std.mem.indexOf(u8, str, "56789") != null);
            try testing.expect(std.mem.startsWith(u8, str, "01234"));
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: a whole picture after a grid change marks the program drawn at that grid" {
    // cmux RESIZE P0 12/13: a host-size frame is program fresh only when the program drew a whole picture for the
    // terminal's grid after its last grid change (Target.program_fresh).
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            var buf: [8192]u8 = undefined;
            try testing.expect(!io.terminal.programDrewGrid());
            io.processOutput(try testGridPicture(&buf, io.terminal.cols, io.terminal.rows, true));
            try testing.expect(io.terminal.programDrewGrid());

            // A grid change clears it; a lock at the same grid does not.
            try testing.expect(io.setGrid(20, 5, 1));
            try testing.expect(!io.terminal.programDrewGrid());
            io.processOutput("");
            try testing.expect(!io.terminal.programDrewGrid());
            io.processOutput(try testGridPicture(&buf, 20, 5, true));
            try testing.expect(io.terminal.programDrewGrid());
            try testing.expect(io.setGrid(20, 5, 2));
            try testing.expect(io.terminal.programDrewGrid());

            // A pixel-only resize of a locked grid keeps it.
            io.queueMessage(.{ .resize = .{
                .screen = .{ .width = 400, .height = 480 },
                .cell = .{ .width = 10, .height = 20 },
                .padding = .{},
            } }, .unlocked);
            try testing.expect(io.terminal.programDrewGrid());
            try testing.expect(io.setGrid(30, 6, 3));
            try testing.expect(!io.terminal.programDrewGrid());
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: a view resize that changes the grid clears the program's output mark" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            var buf: [8192]u8 = undefined;
            io.processOutput(try testGridPicture(&buf, io.terminal.cols, io.terminal.rows, true));
            try testing.expect(io.terminal.programDrewGrid());
            io.queueMessage(.{ .resize = .{
                .screen = .{ .width = 400, .height = 480 },
                .cell = .{ .width = 10, .height = 20 },
                .padding = .{},
            } }, .unlocked);
            try testing.expectEqual(@as(usize, 40), io.terminal.cols);
            try testing.expect(!io.terminal.programDrewGrid());
            io.processOutput(try testGridPicture(&buf, io.terminal.cols, io.terminal.rows, true));
            try testing.expect(io.terminal.programDrewGrid());
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

/// A whole-screen picture for a COLSxROWS grid as the cmux resize films'
/// fixture draws it (scripts/journeys/pixel/tui_border.py): every row
/// addressed with CUP and filled to the grid's last column, in one
/// synchronized update (`sync`) or after a cursor home without one.
fn testGridPicture(buf: []u8, cols: usize, rows: usize, sync: bool) ![]const u8 {
    var len: usize = 0;
    const head: []const u8 = if (sync) "\x1b[?2026h" else "\x1b[H";
    @memcpy(buf[len..][0..head.len], head);
    len += head.len;
    for (0..rows) |r| len += (try testGridRow(buf[len..], r, cols)).len;
    if (sync) {
        const tail = "\x1b[?2026l";
        @memcpy(buf[len..][0..tail.len], tail);
        len += tail.len;
    }
    return buf[0..len];
}

/// Row R (0-based) of `testGridPicture`: CUP to its first column, then COLS cells.
fn testGridRow(buf: []u8, r: usize, cols: usize) ![]const u8 {
    const cup = try std.fmt.bufPrint(buf, "\x1b[{d};1H", .{r + 1});
    @memset(buf[cup.len..][0..cols], 'x');
    return buf[0 .. cup.len + cols];
}

test "manual: a picture drawn for the old grid after a grid change is not the program's redraw" {
    // cmux RESIZE P0 13: a program that redraws on its own (tui_border.py --fps 60, spinners, htop) writes frames at
    // the OLD grid that the embedder parses after the grid change. Such a frame must not make a host frame
    // READY_PROGRAM: the embedder would end its hold and show the old picture at the new size (bands of padding).
    // Only a whole picture for the new grid, begun after the change, does.
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            var buf: [8192]u8 = undefined;
            for ([_]bool{ false, true }) |wrap| {
                // tui_border.py turns autowrap off; programs that keep it on must not pass either.
                io.processOutput(if (wrap) "\x1b[?7h" else "\x1b[?7l");
                var gen: u64 = if (wrap) 100 else 0;
                gen += 1;
                try testing.expect(io.setGrid(20, 5, gen));
                io.processOutput(try testGridPicture(&buf, 20, 5, true));
                try testing.expect(io.terminal.programDrewGrid());

                // Each old grid, then the new grid: wider, narrower, taller, shorter.
                const steps = [_][4]u16{
                    .{ 20, 5, 30, 5 },
                    .{ 30, 5, 20, 5 },
                    .{ 20, 5, 20, 8 },
                    .{ 20, 8, 20, 5 },
                };
                for (steps) |step| {
                    gen += 1;
                    try testing.expect(io.setGrid(step[2], step[3], gen));
                    try testing.expect(!io.terminal.programDrewGrid());
                    io.processOutput(try testGridPicture(&buf, step[0], step[1], true));
                    try testing.expect(!io.terminal.programDrewGrid());
                    io.processOutput(try testGridPicture(&buf, step[2], step[3], true));
                    try testing.expect(io.terminal.programDrewGrid());
                }
            }
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: a synchronized update begun before a grid change is not the program's redraw at the new grid" {
    // cmux RESIZE P0 13: the program began its frame for the old grid; the grid changed in the middle of it (the
    // resize ends the update); the rest of the frame, even when it reaches the new grid's last row and column, is
    // still the old frame.
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            var buf: [8192]u8 = undefined;
            io.processOutput("\x1b[?7l");
            try testing.expect(io.setGrid(20, 5, 1));
            io.processOutput("\x1b[?2026h");
            io.processOutput(try testGridRow(&buf, 0, 20));
            io.processOutput(try testGridRow(&buf, 1, 20));
            try testing.expect(io.setGrid(30, 5, 2));
            for (2..5) |r| io.processOutput(try testGridRow(&buf, r, 30));
            io.processOutput("\x1b[?2026l");
            try testing.expect(!io.terminal.programDrewGrid());
            io.processOutput(try testGridPicture(&buf, 30, 5, true));
            try testing.expect(io.terminal.programDrewGrid());
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: output that is not a whole picture for the grid is not the program's redraw" {
    // cmux RESIZE P0 13: a line of shell output, a spinner tick or a frame cut in two by the reads is not a picture
    // for the new grid. A repaint without synchronized output counts once it began at the cursor home after the
    // change and, at the end of a read, reached the grid's last row and last column without going past them.
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            var buf: [8192]u8 = undefined;
            io.processOutput("\x1b[?7l");
            try testing.expect(io.setGrid(20, 5, 1));
            io.processOutput("ok\r\n");
            try testing.expect(!io.terminal.programDrewGrid());
            io.processOutput("\x1b[3;1H|");
            try testing.expect(!io.terminal.programDrewGrid());

            // A synchronized update cut by the reads is whole only at its end.
            io.processOutput("\x1b[?2026h");
            for (0..5) |r| io.processOutput(try testGridRow(&buf, r, 20));
            try testing.expect(!io.terminal.programDrewGrid());
            io.processOutput("\x1b[?2026l");
            try testing.expect(io.terminal.programDrewGrid());

            // Without synchronized output: the old grid's repaint does not count, the new grid's does.
            try testing.expect(io.setGrid(30, 5, 2));
            io.processOutput(try testGridPicture(&buf, 20, 5, false));
            try testing.expect(!io.terminal.programDrewGrid());
            const picture = try testGridPicture(&buf, 30, 5, false);
            io.processOutput(picture[0 .. picture.len / 2]);
            io.processOutput(picture[picture.len / 2 ..]);
            try testing.expect(io.terminal.programDrewGrid());
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: a repaint that homes the cursor again or erases to the edges is the program's redraw" {
    // cmux RESIZE P0 13 (lead review, recorded programs at a resize): vim and less clear the screen and print their
    // lines with CR LF, homing the cursor again after the clear; tmux homes again after its status line; nvim, less
    // and Ink erase to the end of a row or of the screen instead of printing to the last column; less after a grow
    // writes its lines up from the bottom row with no home and no clear. Each must still mark
    // the grid drawn, as any output did before (otherwise the embedder's hold runs to its bound: added lag).
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            try testing.expect(io.setGrid(20, 5, 1));

            // vim -u NONE: home, clear, home again, lines with CR LF, the cursor home at the end.
            try testing.expect(io.setGrid(30, 5, 2));
            io.processOutput("\x1b[H\x1b[2J\x1b[?25l\x1b[1;1H1\r\n2\r\n3\r\n4\r\n5\x1b[1;1H\x1b[?25h");
            try testing.expect(io.terminal.programDrewGrid());

            // tmux: home, rows erased to the end, the status line on the last row, then home again.
            try testing.expect(io.setGrid(20, 5, 3));
            io.processOutput("\x1b[H$ \x1b[K\r\n\x1b[K\r\n\x1b[K\r\n\x1b[K\r\n[0] status\x1b[K\x1b[1;3H\x1b[H$ \x1b[K");
            try testing.expect(io.terminal.programDrewGrid());

            // A synchronized update that erases below instead of printing to the edges (Ink, nvim).
            try testing.expect(io.setGrid(25, 6, 4));
            io.processOutput("\x1b[?2026h\x1b[H> prompt\x1b[K\r\n\x1b[J\x1b[?2026l");
            try testing.expect(io.terminal.programDrewGrid());

            // An old picture that went past the grid still does not count, erase or not.
            try testing.expect(io.setGrid(20, 4, 5));
            io.processOutput("\x1b[?2026h\x1b[H\x1b[J\x1b[6;1Hold\x1b[?2026l");
            try testing.expect(!io.terminal.programDrewGrid());

            // less after a grow: no home and no clear, its lines written up from the bottom row until they reach
            // the top, then its prompt erased to the end of the last row.
            try testing.expect(io.setGrid(20, 5, 6));
            io.processOutput("\x1b[?1049h\x1b[5;1H:");
            try testing.expect(io.setGrid(20, 8, 7));
            io.processOutput("...skipping...\r\n1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n:\x1b[K");
            try testing.expect(io.terminal.programDrewGrid());

            // The same pager writing only the lines of the old, shorter grid does not reach the top row.
            io.processOutput("\x1b[5;1H:");
            try testing.expect(io.setGrid(20, 9, 8));
            io.processOutput("...skipping...\r\n1\r\n2\r\n3\r\n4\r\n5\r\n:\x1b[K");
            try testing.expect(!io.terminal.programDrewGrid());
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: a repaint with line feeds for an old, taller grid is not the program's redraw" {
    // cmux RESIZE P0 13: a program that clears and prints its rows with CR LF (vim -u NONE, less) and draws a frame for
    // the OLD, taller grid after the change scrolls the new grid's whole screen: it went past the grid's last row.
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const row = "xxxxxxxxxxxxxxxxxxxx";
            const line = row ++ "\r\n";
            const old = "\x1b[H\x1b[2J" ++ line ++ line ++ line ++ line ++ line ++ line ++ line ++ row;
            const new = "\x1b[H\x1b[2J" ++ line ++ line ++ line ++ line ++ row;
            io.processOutput("\x1b[?1049h");
            try testing.expect(io.setGrid(20, 8, 1));
            try testing.expect(io.setGrid(20, 5, 2));
            io.processOutput(old);
            try testing.expect(!io.terminal.programDrewGrid());
            io.processOutput(new);
            try testing.expect(io.terminal.programDrewGrid());
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: a clear that begins a repaint is not the program's redraw until it drew the bottom rows" {
    // cmux RESIZE P0 16 (films of htop at a held-key resize, cmux21, 3 of 3 films): ncurses clears the screen and
    // then writes its new picture in several reads. A clear erases to the grid's last row and last column, so at
    // 8e881185b the first read's end (the clear and the meter rows only) marked the grid drawn: the embedder showed
    // that almost empty frame at once. fzf writes its clear in a read of its own. The clear blanks the grid; it does
    // not draw it: a picture begun at a clear covers the grid once the program printed on its last two rows.
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            try testing.expect(io.setGrid(20, 6, 1));
            io.processOutput("\x1b[?1049h");

            // htop: home, clear, the meters, then the rest of the picture in the next reads.
            try testing.expect(io.setGrid(30, 6, 2));
            io.processOutput("\x1b[H\x1b[2J\x1b[1;3HCPU[|| 2.0%]\x1b[2;3HMem[|  1G]\x1b[3;1H");
            try testing.expect(!io.terminal.programDrewGrid());
            io.processOutput("  PID USER\x1b[K\x1b[4;1H    1 root\x1b[K");
            try testing.expect(!io.terminal.programDrewGrid());
            io.processOutput("\x1b[5;1H    2 root\x1b[K\x1b[6;1HF1Help F10Quit\x1b[K");
            try testing.expect(io.terminal.programDrewGrid());

            // fzf: the clear (an erase below from the home position) in a read of its own, then the picture.
            try testing.expect(io.setGrid(25, 6, 3));
            io.processOutput("\x1b[?25l\x1b[H\x1b[J\x1b[?25h");
            try testing.expect(!io.terminal.programDrewGrid());
            io.processOutput("\x1b[6;1H> query\x1b[K\x1b[5;1H  2/2\x1b[K\x1b[4;1H  b\x1b[3;1H  a");
            try testing.expect(io.terminal.programDrewGrid());

            // vim: clear, its lines down to the row above the last, the command line left blank by the clear.
            try testing.expect(io.setGrid(30, 6, 4));
            io.processOutput("\x1b[H\x1b[2J\x1b[1;1H1\r\n2\r\n3\r\n4\r\n5\x1b[1;1H");
            try testing.expect(io.terminal.programDrewGrid());

            // An erase to the end after the picture (Ink, nvim) still reaches the edges.
            try testing.expect(io.setGrid(25, 6, 5));
            io.processOutput("\x1b[H> prompt\x1b[K\r\n\x1b[J");
            try testing.expect(io.terminal.programDrewGrid());
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: the shell is not assumed to redraw the prompt" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;

            // Both MANUAL and MANUAL_MIRROR match libghostty-vt's C API
            // default. EXEC surfaces keep Terminal's default of true.
            try testing.expectEqual(.false, io.terminal.flags.shell_redraws_prompt);

            // A shell can still opt in, as it can with libghostty-vt.
            io.processOutput("\x1b]133;A;redraw=1\x1b\\");
            try testing.expectEqual(.true, io.terminal.flags.shell_redraws_prompt);
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);

    // EXEC keeps upstream behavior: a new Terminal assumes the shell
    // redraws its prompt.
    const flags: @FieldType(terminalpkg.Terminal, "flags") = .{};
    try std.testing.expectEqual(.true, flags.shell_redraws_prompt);
}

test "manual: snapshot restore and encode round trip" {
    const S = struct {
        var complete: std.ArrayListUnmanaged(u8) = .empty;
        var ready: std.ArrayListUnmanaged(u8) = .empty;
        var history: std.ArrayListUnmanaged(u8) = .empty;
        /// The history arrives in slices of this many bytes; 0: one
        /// record per slice (a sender that flushes per record).
        var slice: usize = 997;
        /// The history bytes the restore receives (`history`, or it with a
        /// record of an unknown tag after each PAGE).
        var sent: []const u8 = &.{};
        var with_unknown: std.ArrayListUnmanaged(u8) = .empty;

        /// The length of the record at the start of `bytes` (or all of
        /// them when its header is cut).
        fn recordLen(bytes: []const u8) usize {
            if (bytes.len < 10) return bytes.len;
            return @min(bytes.len, 10 + @as(usize, std.mem.readInt(u32, bytes[2..6], .little)));
        }

        fn encode(io: *Termio, phase: apprt.SurfaceSnapshotPhase) ![]u8 {
            const alloc = std.testing.allocator;
            var out: std.Io.Writer.Allocating = .init(alloc);
            errdefer out.deinit();
            try io.encodeSnapshot(&out.writer, phase);
            return try out.toOwnedSlice();
        }

        /// A terminal with styled text, scrollback over several pages,
        /// and an unfinished escape sequence at the cut.
        fn source(io: *Termio, _: *TestSink, _: bool) !void {
            const alloc = std.testing.allocator;
            io.processOutput("\x1b[1;38;2;255;0;0mbold red\x1b[0m plain " ++
                "\x1b[4;48;5;33munderlined\x1b[m\r\n");
            var buf: [64]u8 = undefined;
            for (0..3000) |i| {
                io.processOutput(try std.fmt.bufPrint(&buf, "\x1b[3{d}mline {d}\x1b[m\r\n", .{ i % 8, i }));
            }
            // Output that messages the surface (title, bell) is left out:
            // these tests have no surface mailbox.
            io.processOutput("tail \x1b[");
            try std.testing.expect(io.terminal.screens.get(.primary).?.pages.totalPages() > 2);

            const c = try encode(io, .complete);
            defer alloc.free(c);
            const r = try encode(io, .ready);
            defer alloc.free(r);
            const h = try encode(io, .history);
            defer alloc.free(h);
            try complete.appendSlice(alloc, c);
            try ready.appendSlice(alloc, r);
            try history.appendSlice(alloc, h);
        }

        /// Restore READY, then the history in uneven slices, into a
        /// mirror that has other content, and encode it again.
        fn restore(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            io.processOutput("\x1b[2Jother content\x1b[5");
            try io.restoreSnapshot(ready.items, .ready);
            var rest = sent;
            while (rest.len > 0) {
                const n = if (slice == 0) recordLen(rest) else @min(rest.len, slice);
                try io.restoreSnapshot(rest[0..n], .history);
                rest = rest[n..];
            }
            try testing.expect(io.snapshot_restore == null);

            const again = try encode(io, .complete);
            defer alloc.free(again);
            try testing.expectEqualSlices(u8, complete.items, again);

            // The continuation was replayed: the cut SGR sequence
            // completes with the next output.
            io.processOutput("1mX");
            try testing.expect(io.terminal.screens.active.cursor.style.flags.bold);

            // A restore writes nothing to the pty callback.
            try sink.expect("");

            // A complete snapshot restores in one call too.
            try io.restoreSnapshot(complete.items, .complete);
            try testing.expect(io.snapshot_restore == null);
            const third = try encode(io, .complete);
            defer alloc.free(third);
            try testing.expectEqualSlices(u8, complete.items, third);
            try testing.expectEqual(@as(usize, 0), testDrainMailbox(&io.mailbox));
        }
    };
    const alloc = std.testing.allocator;
    defer S.complete.deinit(alloc);
    defer S.ready.deinit(alloc);
    defer S.history.deinit(alloc);

    try testManualTermio(true, S.source);
    const joined = try std.mem.concat(alloc, u8, &.{ S.ready.items, S.history.items });
    defer alloc.free(joined);
    try std.testing.expectEqualSlices(u8, S.complete.items, joined);
    // Uneven slices, single bytes, and one record per slice: the decoder
    // reads a header ahead after each page (Ghostty 1.4), so a slice that
    // ends at a record boundary must not end the restore.
    S.sent = S.history.items;
    for ([_]usize{ 997, 1, 0 }) |slice| {
        S.slice = slice;
        try testManualTermio(true, S.restore);
    }

    // A record of a tag this build does not know (a newer sender's) after
    // every PAGE is skipped, whatever the slicing.
    defer S.with_unknown.deinit(alloc);
    const record = terminalpkg.snapshot.record;
    const unknown_tag: record.Tag = @fromBackingInt(0x4000);
    var unknown: [10]u8 = undefined;
    std.mem.writeInt(u16, unknown[0..2], 0x4000, .little);
    std.mem.writeInt(u32, unknown[2..6], 0, .little);
    var checksum: record.Checksum = .init(unknown_tag, 0);
    std.mem.writeInt(u32, unknown[6..10], checksum.final(), .little);
    var rest: []const u8 = S.history.items;
    while (rest.len > 0) {
        const n = S.recordLen(rest);
        try S.with_unknown.appendSlice(alloc, rest[0..n]);
        if (std.mem.readInt(u16, rest[0..2], .little) == @backingInt(record.Tag.page)) {
            try S.with_unknown.appendSlice(alloc, &unknown);
        }
        rest = rest[n..];
    }
    S.sent = S.with_unknown.items;
    for ([_]usize{ 997, 1, 0 }) |slice| {
        S.slice = slice;
        try testManualTermio(true, S.restore);
    }
}

/// Change the surface config's scrollback byte limit the way
/// ghostty_surface_update_config does (null: unlimited).
fn testSetScrollbackLimit(io: *Termio, bytes: ?usize) !void {
    const alloc = std.testing.allocator;
    var config: configpkg.Config = try .default(alloc);
    defer config.deinit();
    config.@"scrollback-limit-bytes" = .{ .value = bytes orelse std.math.maxInt(usize) };
    var derived: DerivedConfig = try .init(alloc, &config);
    var td = io.manualThreadData();
    try io.changeConfig(&td, &derived);
}

/// The active screen as VT (contents, styles, cursor, modes), for tests
/// that compare what is on screen.
fn testActiveVt(io: *Termio) ![]u8 {
    const alloc = std.testing.allocator;
    const t = &io.terminal;
    const pages = &t.screens.active.pages;
    const top = pages.pin(.{ .active = .{} }).?;
    const bottom = pages.pin(.{ .active = .{ .x = t.cols - 1, .y = t.rows - 1 } }).?;
    var formatter: terminalpkg.formatter.TerminalFormatter = .init(t, .vt);
    formatter.content = .{ .selection = terminalpkg.Selection.init(top, bottom, false) };
    formatter.extra = .all;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try formatter.format(&out.writer);
    return try out.toOwnedSlice();
}

/// Change the surface config's scrollback line limit the way
/// ghostty_surface_update_config does (null: unlimited).
fn testSetScrollbackLines(io: *Termio, lines: ?usize) !void {
    const alloc = std.testing.allocator;
    var config: configpkg.Config = try .default(alloc);
    defer config.deinit();
    config.@"scrollback-limit-lines" = .{ .value = lines orelse std.math.maxInt(usize) };
    var derived: DerivedConfig = try .init(alloc, &config);
    var td = io.manualThreadData();
    try io.changeConfig(&td, &derived);
}

/// The terminal core that owns the byte stream in the local history
/// tests: a libghostty-vt Terminal with the viewer's parsing modes and
/// scrollback limits (the same defaults as a MANUAL surface).
const TestOwner = struct {
    t: terminalpkg.Terminal,
    stream: terminalpkg.TerminalStream,

    /// The owner starts at the viewer's view grid and then takes the
    /// locked grid the way the viewer's setGrid did (no reflow on a
    /// mirror), so both have the same pages from the start.
    fn init(self: *TestOwner, io: *Termio, cols: u16, rows: u16, max_lines: ?usize) !void {
        const alloc = std.testing.allocator;
        const view = io.size.grid();
        self.t = try .init(global.io(), alloc, .{
            .cols = view.columns,
            .rows = view.rows,
            .max_scrollback_bytes = io.config.scrollback_limit_bytes,
            .max_scrollback_lines = max_lines,
        });
        errdefer self.t.deinit(alloc);
        try self.t.resize(alloc, .{
            .cols = cols,
            .rows = rows,
            .reflow = !io.suppress_terminal_responses,
        });
        self.t.flags.shell_redraws_prompt = io.terminal.flags.shell_redraws_prompt;
        self.t.flags.prompt_redraw_waits_for_shell = io.terminal.flags.prompt_redraw_waits_for_shell;
        self.t.flags.resize_anchors_frame_bottom = io.terminal.flags.resize_anchors_frame_bottom;
        self.t.flags.program_repaints_from_top = io.terminal.flags.program_repaints_from_top;
        self.t.modes.set(.grapheme_cluster, io.terminal.modes.get(.grapheme_cluster));
        self.t.modes.set(.wraparound, io.terminal.modes.get(.wraparound));
        self.stream = self.t.vtStream();
    }

    fn deinit(self: *TestOwner) void {
        self.stream.deinit();
        self.t.deinit(std.testing.allocator);
    }

    /// The owner's resize, then its READY prefix and history digest, as
    /// the host encodes them under its lock at the resize.
    fn resizeAndEncode(self: *TestOwner, cols: u16, rows: u16) !struct { []u8, terminalpkg.history_digest.Digest } {
        try self.t.resize(std.testing.allocator, .{ .cols = cols, .rows = rows });
        return .{ try self.encodeReady(.ground), terminalpkg.history_digest.terminal(&self.t) };
    }

    /// The owner's history after a READY (HISTORY manifests, pages,
    /// FINISH), as the host sends it in chunks.
    fn encodeHistory(self: *TestOwner) ![]u8 {
        const alloc = std.testing.allocator;
        const snapshot = terminalpkg.snapshot;
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        {
            var stream: snapshot.record.Writer = .init(alloc, &out.writer);
            defer stream.deinit();
            try snapshot.history.encode(self.t.screens.get(.primary).?, .primary, &stream, null);
            if (self.t.screens.get(.alternate)) |alternate| {
                try snapshot.history.encode(alternate, .alternate, &stream, null);
            }
            try snapshot.checkpoint.encode(.finish, &stream);
        }
        return try out.toOwnedSlice();
    }

    /// The owner's READY prefix, with the given unfinished sequence as
    /// its continuation.
    fn encodeReady(self: *TestOwner, continuation: terminalpkg.snapshot.Continuation) ![]u8 {
        const alloc = std.testing.allocator;
        const snapshot = terminalpkg.snapshot;
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        {
            var stream: snapshot.record.Writer = .init(alloc, &out.writer);
            defer stream.deinit();
            try snapshot.envelope.encode(stream.writer());
            try snapshot.terminal.encode(&self.t, &stream);
            try snapshot.screen.encode(self.t.screens.get(.primary).?, .primary, &stream);
            if (self.t.screens.get(.alternate)) |alternate| {
                try snapshot.screen.encode(alternate, .alternate, &stream);
            }
            try snapshot.continuation.encode(continuation, &stream);
            try snapshot.checkpoint.encode(.ready, &stream);
        }
        return try out.toOwnedSlice();
    }
};

/// Feed the same bytes to the viewer and the owner.
fn testFeedBoth(io: *Termio, owner: *TestOwner, bytes: []const u8) void {
    io.processOutput(bytes);
    owner.stream.nextSlice(bytes);
}

/// 300 numbered lines (from `first`): every third one a 70-character line
/// that soft-wraps at 40 columns, some bold or colored.
fn testFeedLines(io: *Termio, owner: *TestOwner, first: usize, count: usize) !void {
    var buf: [160]u8 = undefined;
    for (first..first + count) |i| {
        const line = if (i % 3 == 0)
            try std.fmt.bufPrint(&buf, "\x1b[1mline {d:0>4}\x1b[m " ++ @as([60]u8, std.simd.repeat(60, "abcdefghij".*)) ++ "\r\n", .{i})
        else
            try std.fmt.bufPrint(&buf, "\x1b[3{d}mline {d:0>4}\x1b[m short\r\n", .{ i % 8, i });
        testFeedBoth(io, owner, line);
    }
}

/// The primary screen as plain text, history and active area, one row
/// per line, from history row `from` (0: the oldest row).
fn testPrimaryText(t: *terminalpkg.Terminal, from: usize) ![]const u8 {
    const alloc = std.testing.allocator;
    const primary = t.screens.get(.primary).?;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try primary.dumpString(&out.writer, .{
        .tl = primary.pages.pin(.{ .screen = .{ .y = @intCast(from) } }).?,
        .unwrap = false,
    });
    return try out.toOwnedSlice();
}

fn testExpectSamePrimary(io: *Termio, owner: *TestOwner) !void {
    const alloc = std.testing.allocator;
    const want = try testPrimaryText(&owner.t, 0);
    defer alloc.free(want);
    const got = try testPrimaryText(&io.terminal, 0);
    defer alloc.free(got);
    try std.testing.expectEqualStrings(want, got);
    // Page layouts differ after a splice, so compare at one seam (the
    // owner's own seam depends on its layout).
    const d = terminalpkg.history_digest;
    try std.testing.expect(d.pagesAtSeam(&io.terminal.screens.get(.primary).?.pages, 0)
        .eql(d.pagesAtSeam(&owner.t.screens.get(.primary).?.pages, 0)));
}

fn testHistoryRows(t: *terminalpkg.Terminal) usize {
    const pages = &t.screens.get(.primary).?.pages;
    return pages.total_rows - pages.rows;
}

/// The primary history rows a READY prefix itself carries: the rows
/// above the active area in the active area's first page. A restore that
/// has more history rows took the rest from the local terminal.
fn testReadyHistoryRows(ready: []const u8) !usize {
    const alloc = std.testing.allocator;
    var reader: std.Io.Reader = .fixed(ready);
    var decoder: terminalpkg.snapshot.Decoder = .init(&reader);
    var decoded = try decoder.ready(alloc, global.io(), .{
        .max_continuation_bytes = snapshot_continuation_max_bytes,
    });
    defer decoded.deinit(alloc);
    return testHistoryRows(&decoded.terminal.?);
}

test "manual: snapshot local history restore keeps the reflowed scrollback" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 7));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();

            // Enough history for several pages at 25 columns, so most of
            // it is older than the READY's first page.
            testFeedBoth(io, &owner, "\x1b[1;31mfirst styled line\x1b[m\r\n");
            try testFeedLines(io, &owner, 0, 3000);
            testFeedBoth(io, &owner, "prompt$ ");

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            try testing.expect(digest.history_rows > 2 * try testReadyHistoryRows(ready));

            try testing.expectEqual(
                LocalHistoryResult.restored,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );

            // The grid takes the snapshot's size and keeps its generation.
            try testing.expectEqual(@as(u16, 25), io.terminal.cols);
            try testing.expectEqual(@as(u16, 25), io.grid_lock.?.cols);
            try testing.expectEqual(@as(u64, 7), io.grid_lock.?.generation);

            // History and screen equal the owner's, from the earliest line,
            // with its style.
            try testExpectSamePrimary(io, &owner);
            {
                const text = try testPrimaryText(&io.terminal, 0);
                defer alloc.free(text);
                try testing.expect(std.mem.startsWith(u8, text, "first styled line"));
                const primary = io.terminal.screens.get(.primary).?;
                const pin = primary.pages.pin(.{ .screen = .{} }).?;
                try testing.expect(pin.style(pin.rowAndCell().cell).flags.bold);
            }

            // The snapshot is complete.
            try testing.expectError(error.NoSnapshotInProgress, io.restoreSnapshot(&.{}, .history));

            // Later output keeps both sides equal.
            try testFeedLines(io, &owner, 3000, 120);
            testFeedBoth(io, &owner, "done$ ");
            try testExpectSamePrimary(io, &owner);

            try sink.expect("");
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history restore with the alternate screen active" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();

            try testFeedLines(io, &owner, 0, 3000);
            // vim: alternate screen with a full-width status line.
            testFeedBoth(io, &owner, "\x1b[?1049h\x1b[H\x1b[2J~\r\n~\r\n\x1b[10;1H\x1b[7m" ++
                ("-- INSERT --" ++ @as([28]u8, @splat(' '))) ++ "\x1b[m\x1b[1;1H");

            const ready, const digest = try owner.resizeAndEncode(25, 12);
            defer alloc.free(ready);
            try testing.expect(digest.history_rows > 2 * try testReadyHistoryRows(ready));
            try testing.expectEqual(
                LocalHistoryResult.restored,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
            try testing.expectEqual(terminalpkg.ScreenSet.Key.alternate, io.terminal.screens.active_key);
            {
                const want = try owner.t.plainString(alloc);
                defer alloc.free(want);
                const got = try io.terminal.plainString(alloc);
                defer alloc.free(got);
                try testing.expectEqualStrings(want, got);
            }
            try testExpectSamePrimary(io, &owner);

            // Leaving vim shows the same primary screen and history.
            testFeedBoth(io, &owner, "\x1b[?1049l");
            try testing.expectEqual(terminalpkg.ScreenSet.Key.primary, io.terminal.screens.active_key);
            try testExpectSamePrimary(io, &owner);
            try testFeedLines(io, &owner, 3000, 40);
            try testExpectSamePrimary(io, &owner);

            try sink.expect("");
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history restore under a scrollback limit" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            // Both sides keep at most 2500 history lines, fewer than the
            // output: both dropped their oldest pages the same way.
            try testSetScrollbackLines(io, 2500);
            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, 2500);
            defer owner.deinit();

            try testFeedLines(io, &owner, 0, 4000);
            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);

            try testing.expectEqual(
                LocalHistoryResult.restored,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
            try testExpectSamePrimary(io, &owner);
            const text = try testPrimaryText(&io.terminal, 0);
            defer alloc.free(text);
            try testing.expect(std.mem.indexOf(u8, text, "line 0000") == null);
            try testing.expect(std.mem.indexOf(u8, text, "line 3999") != null);
            const pages = &io.terminal.screens.get(.primary).?.pages;
            try testing.expect(testHistoryRows(&io.terminal) <= pages.limits.max(.lines));
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history restore with a smaller viewer scrollback limit" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            // The viewer keeps at most 4000 history lines, the owner all
            // of them: 2000 soft-wrapped lines (6000 rows at 25 columns).
            try testSetScrollbackLines(io, 4000);
            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();

            var buf: [160]u8 = undefined;
            for (0..2000) |i| {
                testFeedBoth(io, &owner, try std.fmt.bufPrint(
                    &buf,
                    "\x1b[3{d}mline {d:0>4}\x1b[m " ++ @as([60]u8, std.simd.repeat(60, "abcdefghij".*)) ++ "\r\n",
                    .{ i % 8, i },
                ));
            }
            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);

            try testing.expectEqual(
                LocalHistoryResult.restored,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );

            // The viewer's history is the owner's newest history, from
            // the viewer's first complete line (the oldest line can be a
            // fragment that reflowed differently).
            const kept = testHistoryRows(&io.terminal);
            const owner_rows = testHistoryRows(&owner.t);
            try testing.expect(kept < owner_rows);
            try testing.expect(kept > try testReadyHistoryRows(ready));
            const got_all = try testPrimaryText(&io.terminal, 0);
            defer alloc.free(got_all);
            const first_line = std.mem.indexOf(u8, got_all, "line ").?;
            const got = got_all[first_line..];
            const want = try testPrimaryText(&owner.t, 0);
            defer alloc.free(want);
            try testing.expect(got.len > 64 * 25);
            try testing.expect(std.mem.endsWith(u8, want, got));
            try testing.expect(std.mem.indexOf(u8, got, "line 1999") != null);
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history restore reflows with the owner's prompt redraw" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            // The owner assumes the shell redraws its prompt (the Terminal
            // default); this MANUAL_MIRROR surface does not. The READY
            // carries the owner's value; the restore still matches and
            // takes it.
            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            owner.t.flags.shell_redraws_prompt = .true;
            try testing.expectEqual(.false, io.terminal.flags.shell_redraws_prompt);

            // Shell integration output with OSC 133 prompt marks. The
            // surface's stream handler sends OSC 133 to the surface
            // mailbox, which these tests do not have, so the viewer's
            // terminal parses through the libghostty-vt stream handler
            // directly (the same terminal state changes). Prompt redraw
            // clears only the prompt rows at the cursor, which are in the
            // active area that READY replaces, so this guards the match
            // and does not fail without the READY's value.
            {
                var viewer = io.terminal.vtStream();
                defer viewer.deinit();
                var buf: [200]u8 = undefined;
                for (0..1500) |i| {
                    const bytes = try std.fmt.bufPrint(
                        &buf,
                        "\x1b]133;A\x07~/src $ \x1b]133;B\x07make {d}\r\n\x1b]133;C\x07" ++
                            @as([51]u8, std.simd.repeat(51, "output abcdefghij".*)) ++ "\r\n\x1b]133;D;0\x07",
                        .{i},
                    );
                    viewer.nextSlice(bytes);
                    owner.stream.nextSlice(bytes);
                }
                const prompt = "\x1b]133;A\x07~/src $ \x1b]133;B\x07";
                viewer.nextSlice(prompt);
                owner.stream.nextSlice(prompt);
            }
            try testing.expect(io.terminal.screens.get(.primary).?.semantic_prompt.seen);

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            try testing.expect(digest.history_rows > 2 * try testReadyHistoryRows(ready));
            try testing.expectEqual(
                LocalHistoryResult.restored,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
            try testing.expectEqual(.true, io.terminal.flags.shell_redraws_prompt);
            try testExpectSamePrimary(io, &owner);
        }
    }.run;
    try testManualTermio(true, body);
}

/// A 50x76 PNG (src/terminal/kitty/testdata) and a 2x2 RGBA image, in
/// base64.
const test_kitty_png = "iVBORw0KGgoAAAANSUhEUgAAADIAAABMAQMAAAAV2XZDAAAAA1BMVEUrLzc5wwm5AAAADklEQVR4AWOgIRgFowAAAmAAATnED6oAAAAASUVORK5CYII=";
const test_kitty_rgba = "/wAA/wD/AP8AAP//ChQegA==";

/// The owner's images: PNG 10 placed at the top and pushed into the
/// scrollback by `scroll` lines; PNG 1 (number 7), placed with every
/// placement field; RGBA 20, placed with an internal ID, as a virtual
/// placement, and as a relative child of PNG 1's placement.
fn testKittyImages(sink: anytype, scroll: usize) void {
    sink.feed("\x1b_Ga=T,q=2,f=100,i=10,c=4,r=2,C=1;" ++ test_kitty_png ++ "\x1b\\");
    for (0..scroll) |_| sink.feed("scrolled line\r\n");
    sink.feed("\x1b_Ga=t,q=2,f=100,I=7;" ++ test_kitty_png ++ "\x1b\\");
    sink.feed("\x1b_Ga=t,q=2,f=32,s=2,v=2,i=20;" ++ test_kitty_rgba ++ "\x1b\\");
    sink.feed("\x1b[3;5H\x1b_Ga=p,q=2,i=1,p=5,c=4,r=2,z=-3,X=3,Y=4,x=1,y=2,w=20,h=30,C=1\x1b\\");
    sink.feed("\x1b[6;10H\x1b_Ga=p,q=2,i=20,c=2,r=1,z=4,C=1\x1b\\");
    sink.feed("\x1b_Ga=p,q=2,U=1,i=20,p=9,c=3,r=1\x1b\\");
    sink.feed("\x1b_Ga=p,q=2,i=20,p=11,P=1,Q=5,H=2,V=1,c=1,r=1\x1b\\");
    sink.feed("\x1b[9;1Hprompt$ ");
}

/// One placement, comparable across terminals: a pinned placement's row
/// is its distance from the screen's bottom row.
const TestKittyPlacement = extern struct {
    from_bottom: u64 = 0,
    image_id: u32,
    external: u32,
    kind: u32,
    x: u32 = 0,
    x_offset: u32,
    y_offset: u32,
    source_x: u32,
    source_y: u32,
    source_width: u32,
    source_height: u32,
    columns: u32,
    rows: u32,
    z: i32,
    parent_image: u32 = 0,
    parent_external: u32 = 0,
    h: i32 = 0,
    v: i32 = 0,
    _pad: u32 = 0,

    fn less(_: void, a: TestKittyPlacement, b: TestKittyPlacement) bool {
        return std.mem.order(u8, std.mem.asBytes(&a), std.mem.asBytes(&b)) == .lt;
    }
};

/// The placements of the images `ids` on screen `key`, sorted.
fn testKittyPlacements(
    t: *terminalpkg.Terminal,
    key: terminalpkg.ScreenSet.Key,
    ids: []const u32,
) ![]TestKittyPlacement {
    const alloc = std.testing.allocator;
    const screen = t.screens.get(key).?;
    var list: std.ArrayList(TestKittyPlacement) = .empty;
    errdefer list.deinit(alloc);
    var it = screen.kitty_images.placements.iterator();
    while (it.next()) |entry| {
        if (std.mem.indexOfScalar(u32, ids, entry.key_ptr.image_id) == null) continue;
        const p = entry.value_ptr.*;
        var d: TestKittyPlacement = .{
            .image_id = entry.key_ptr.image_id,
            .external = if (entry.key_ptr.placement_id.tag == .external) entry.key_ptr.placement_id.id else 0,
            .kind = 0,
            .x_offset = p.x_offset,
            .y_offset = p.y_offset,
            .source_x = p.source_x,
            .source_y = p.source_y,
            .source_width = p.source_width,
            .source_height = p.source_height,
            .columns = p.columns,
            .rows = p.rows,
            .z = p.z,
        };
        switch (p.location) {
            .pin => |pin| {
                const pt = screen.pages.pointFromPin(.screen, pin.*).?;
                d.x = pt.screen.x;
                d.from_bottom = screen.pages.total_rows - 1 - pt.screen.y;
            },
            .virtual => d.kind = 1,
            .relative => |rel| {
                d.kind = 2;
                d.parent_image = rel.parent.image_id;
                if (rel.parent.placement_id.tag == .external) d.parent_external = rel.parent.placement_id.id;
                d.h = rel.horizontal_offset;
                d.v = rel.vertical_offset;
            },
        }
        try list.append(alloc, d);
    }
    const items = try list.toOwnedSlice(alloc);
    std.mem.sort(TestKittyPlacement, items, {}, TestKittyPlacement.less);
    return items;
}

/// The viewer has exactly the images `ids` of the owner on screen `key`
/// (ID, number, size, pixels) and the same placements of them.
fn testExpectSameKitty(
    viewer: *terminalpkg.Terminal,
    owner: *terminalpkg.Terminal,
    key: terminalpkg.ScreenSet.Key,
    ids: []const u32,
) !void {
    const testing = std.testing;
    const alloc = testing.allocator;
    const got = &viewer.screens.get(key).?.kitty_images;
    const want = &owner.screens.get(key).?.kitty_images;
    // The same image IDs; images outside `ids` have no pixels in the
    // viewer (metadata only).
    try testing.expectEqual(want.images.count(), got.images.count());
    var all = want.images.iterator();
    while (all.next()) |entry| {
        const g = got.images.get(entry.key_ptr.*) orelse return error.TestExpectedImage;
        try testing.expectEqual(entry.value_ptr.number, g.number);
        if (std.mem.indexOfScalar(u32, ids, entry.key_ptr.*) == null) {
            try testing.expect(g.data.isPending());
        }
    }
    for (ids) |id| {
        const w = want.images.get(id).?;
        const g = got.images.get(id) orelse return error.TestExpectedImage;
        try testing.expectEqual(w.number, g.number);
        try testing.expectEqual(w.width, g.width);
        try testing.expectEqual(w.height, g.height);
        try testing.expectEqual(w.format, g.format);
        try testing.expectEqualSlices(u8, w.data.bytes().?, g.data.bytes().?);
    }
    const want_p = try testKittyPlacements(owner, key, ids);
    defer alloc.free(want_p);
    const got_p = try testKittyPlacements(viewer, key, ids);
    defer alloc.free(got_p);
    try testing.expect(want_p.len > 0);
    try testing.expectEqualSlices(TestKittyPlacement, want_p, got_p);
}

test "manual: Kitty replay after a READY restore recreates the owner's images" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;
            const replay = terminalpkg.kitty.graphics.replay;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();

            // Only the owner sees the images: the viewer joins later.
            const OwnerOnly = struct {
                o: *TestOwner,
                fn feed(self: @This(), bytes: []const u8) void {
                    self.o.stream.nextSlice(bytes);
                }
            };
            testKittyImages(OwnerOnly{ .o = &owner }, 30);

            const ready, _ = try owner.resizeAndEncode(40, 10);
            defer alloc.free(ready);
            var stream: std.Io.Writer.Allocating = .init(alloc);
            defer stream.deinit();
            const stats = try replay.encode(alloc, &owner.t, std.math.maxInt(u64), &stream.writer);

            // PNG 10 is only in scrollback: neither it nor its placement
            // goes. Every command is quiet.
            try testing.expectEqual(@as(u64, 2), stats.images);
            try testing.expectEqual(@as(u64, 4), stats.placements);
            try testing.expectEqual(@as(u64, 0), stats.skipped_images);
            try testing.expectEqual(@as(u64, stream.written().len), stats.bytes);
            try testing.expect(std.mem.indexOf(u8, stream.written(), "s=50,v=76,i=10,") != null);
            try testing.expect(std.mem.indexOf(u8, stream.written(), "o=z,s=50,v=76,i=10,") == null);

            try io.restoreSnapshot(ready, .ready);
            try io.applyKittyReplay(stream.written());

            try testExpectSameKitty(&io.terminal, &owner.t, .primary, &.{ 1, 20 });
            // The stream moved no cursor and wrote nothing to the pty.
            try testing.expectEqual(owner.t.screens.active.cursor.x, io.terminal.screens.active.cursor.x);
            try testing.expectEqual(owner.t.screens.active.cursor.y, io.terminal.screens.active.cursor.y);
            try sink.expect("");

            // A cap one byte below both images skips the oldest one (PNG 1)
            // with its placement and the relative child of that placement.
            var capped: std.Io.Writer.Allocating = .init(alloc);
            defer capped.deinit();
            const cut = try replay.encode(alloc, &owner.t, stats.image_bytes - 1, &capped.writer);
            try testing.expectEqual(@as(u64, 1), cut.images);
            try testing.expectEqual(@as(u64, 1), cut.skipped_images);
            try testing.expectEqual(@as(u64, 2), cut.placements);
            try testing.expect(std.mem.indexOf(u8, capped.written(), "o=z,s=50,v=76,i=1,") == null);
            try testing.expect(std.mem.indexOf(u8, capped.written(), "o=z,s=2,v=2,i=20,") != null);

            var none: std.Io.Writer.Allocating = .init(alloc);
            defer none.deinit();
            const zero = try replay.encode(alloc, &owner.t, 0, &none.writer);
            try testing.expectEqual(@as(u64, 0), zero.images);
            try testing.expectEqual(@as(u64, 2), zero.skipped_images);
            try testing.expectEqual(@as(u64, 0), zero.placements);
            try testing.expect(std.mem.indexOf(u8, none.written(), "o=z") == null);
        }
    }.run;
    try testManualTermio(true, body);
}

/// Feed the same bytes to the viewer and the owner (testKittyImages).
const TestBoth = struct {
    io: *Termio,
    o: *TestOwner,
    fn feed(self: TestBoth, bytes: []const u8) void {
        testFeedBoth(self.io, self.o, bytes);
    }
};

test "manual: snapshot local history restore keeps the Kitty images" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();

            try testFeedLines(io, &owner, 0, 600);
            testKittyImages(TestBoth{ .io = io, .o = &owner }, 3);
            try sink.expect("");

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            try testing.expectEqual(
                LocalHistoryResult.restored,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
            try testExpectSamePrimary(io, &owner);
            // Every image (the one in scrollback too) and every placement,
            // where the owner's own reflow put them.
            try testExpectSameKitty(&io.terminal, &owner.t, .primary, &.{ 1, 10, 20 });

            // A replay after the carry replaces them: nothing doubles
            // (the internal-ID placement included).
            var stream: std.Io.Writer.Allocating = .init(alloc);
            defer stream.deinit();
            const stats = try terminalpkg.kitty.graphics.replay.encode(alloc, &owner.t, std.math.maxInt(u64), &stream.writer);
            try io.applyKittyReplay(stream.written());
            var sent: std.ArrayList(u32) = .empty;
            defer sent.deinit(alloc);
            const viewer_storage = &io.terminal.screens.get(.primary).?.kitty_images;
            var images = viewer_storage.images.iterator();
            while (images.next()) |entry| {
                if (!entry.value_ptr.data.isPending()) try sent.append(alloc, entry.key_ptr.*);
            }
            try testing.expectEqual(stats.images, sent.items.len);
            try testing.expectEqual(stats.placements, viewer_storage.placements.count());
            try testExpectSameKitty(&io.terminal, &owner.t, .primary, sent.items);
            try sink.expect("");
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: program output cannot use the private replay keys" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            try testing.expect(io.setGrid(40, 10, 1));

            // J (number), E (screen) and M (metadata) are unknown keys in
            // program output: an ordinary image on the active screen.
            io.processOutput("\x1b_Ga=t,q=2,f=32,s=1,v=1,i=1,J=9,E=1,M=1;AAAAAA==\x1b\\");
            // An unknown key value never makes an old command fail.
            io.processOutput("\x1b_Ga=t,q=2,f=32,s=1,v=1,i=2,E=2;AAAAAA==\x1b\\");
            // B/L do not move the placement: it goes to the cursor. L
            // without B is not an error.
            io.processOutput("\x1b[3;5H\x1b_Ga=p,q=2,i=1,p=7,B=8,L=0,c=1,r=1,C=1\x1b\\");
            io.processOutput("\x1b_Ga=p,q=2,i=2,p=8,L=3,c=1,r=1,C=1\x1b\\");
            // R is no reset in program output.
            io.processOutput("\x1b_Ga=d,q=2,d=i,i=99,R=5\x1b\\");

            const storage = &io.terminal.screens.get(.primary).?.kitty_images;
            try testing.expectEqual(@as(usize, 2), storage.images.count());
            const one = storage.imageById(1).?;
            try testing.expectEqual(@as(u32, 0), one.number);
            try testing.expect(!one.data.isPending());
            try testing.expect(storage.imageById(2) != null);
            try testing.expectEqual(@as(usize, 2), storage.placements.count());
            var it = storage.placements.iterator();
            while (it.next()) |entry| {
                const pin = entry.value_ptr.location.pin;
                const pt = io.terminal.screens.get(.primary).?.pages.pointFromPin(.active, pin.*).?;
                try testing.expectEqual(@as(u32, 4), pt.active.x);
                try testing.expectEqual(@as(u32, 2), pt.active.y);
            }
            try sink.expect("");
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: a forged replay command gets the normal reply" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            try testing.expect(io.setGrid(40, 10, 1));
            const storage = &io.terminal.screens.get(.primary).?.kitty_images;
            const cursor = storage.imageIdCursor();

            // q=0: the forged keys are ignored and the reply is the
            // ordinary OK for image 3, with no number. MANUAL queues
            // replies for the termio thread.
            io.processOutput("\x1b_Ga=t,f=32,s=1,v=1,i=3,J=9,E=1,M=1;AAAAAA==\x1b\\");
            var reply: std.ArrayList(u8) = .empty;
            defer reply.deinit(testing.allocator);
            while (io.mailbox.spsc.queue.pop(global.io())) |msg| {
                defer msg.deinit();
                switch (msg) {
                    .write_small => |v| try reply.appendSlice(testing.allocator, v.data[0..v.len]),
                    .write_alloc => |v| try reply.appendSlice(testing.allocator, v.data),
                    .write_stable => |v| try reply.appendSlice(testing.allocator, v),
                    else => {},
                }
            }
            try testing.expectEqualStrings("\x1b_Gi=3;OK\x1b\\", reply.items);
            try testing.expectEqual(@as(u32, 0), storage.imageById(3).?.number);

            // A forged reset neither clears nor moves the ID cursor.
            io.processOutput("\x1b_Ga=d,q=2,d=i,i=99,R=5\x1b\\");
            try testing.expectEqual(cursor, storage.imageIdCursor());
            try testing.expect(storage.imageById(3) != null);
            try sink.expect("");
        }
    }.run;
    try testManualTermio(false, body);
}

test "manual: Kitty replay after a READY cut inside a sequence" {
    try testManualTermio(true, TestCutReplay("\x1b[3", "1mW").run);
    // OSC 8 (a hyperlink): the terminal handles it without a surface
    // message, which the test surface cannot take.
    try testManualTermio(true, TestCutReplay("\x1b]8;;http://ex", "ample\x07W\x1b]8;;\x07").run);
}

/// A READY cut inside `cut` (with a pending wrap), the replay, then
/// `rest` on both sides.
fn TestCutReplay(comptime cut: []const u8, comptime rest: []const u8) type {
    return struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;
            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();

            // Images, then a full last column (pending wrap), then an
            // unfinished sequence, all only on the owner.
            const OwnerOnly = struct {
                o: *TestOwner,
                fn feed(self: @This(), bytes: []const u8) void {
                    self.o.stream.nextSlice(bytes);
                }
            };
            testKittyImages(OwnerOnly{ .o = &owner }, 2);
            owner.stream.nextSlice("\x1b[10;40HZ");
            try testing.expect(owner.t.screens.active.cursor.pending_wrap);
            owner.stream.nextSlice(cut);

            const ready = try owner.encodeReady(.{ .bytes = cut });
            defer alloc.free(ready);
            var stream: std.Io.Writer.Allocating = .init(alloc);
            defer stream.deinit();
            _ = try terminalpkg.kitty.graphics.replay.encode(alloc, &owner.t, std.math.maxInt(u64), &stream.writer);

            try io.restoreSnapshot(ready, .ready);
            try io.applyKittyReplay(stream.written());
            try testing.expect(io.terminal.screens.active.cursor.pending_wrap);
            // Two lines do not scroll PNG 10 off the screen: all three go.
            try testExpectSameKitty(&io.terminal, &owner.t, .primary, &.{ 1, 10, 20 });

            // The rest of the sequence finishes on both sides alike.
            testFeedBoth(io, &owner, rest);
            const want = try owner.t.plainString(alloc);
            defer alloc.free(want);
            const got = try io.terminal.plainString(alloc);
            defer alloc.free(got);
            try testing.expectEqualStrings(want, got);
            try testing.expectEqual(owner.t.screens.active.cursor.x, io.terminal.screens.active.cursor.x);
            try testing.expectEqual(owner.t.screens.active.cursor.y, io.terminal.screens.active.cursor.y);
            try testing.expectEqualDeep(owner.t.screens.active.cursor.style, io.terminal.screens.active.cursor.style);
            try sink.expect("");
        }
    };
}

test "manual: an implicit-ID PNG survives two local-history resizes and a plain READY replay" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            // The dogfood case: about 35 rows, 400 short lines, then a PNG
            // through a=T with a c/r size, no i, no q, one chunk.
            try testing.expect(io.setGrid(110, 35, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 110, 35, null);
            defer owner.deinit();
            var buf: [32]u8 = undefined;
            for (0..400) |i| testFeedBoth(io, &owner, try std.fmt.bufPrint(&buf, "line {d}\r\n", .{i}));
            testFeedBoth(io, &owner, "\x1b_Gf=100,a=T,c=8,r=4;" ++ test_kitty_png ++ "\x1b\\");
            testFeedBoth(io, &owner, "prompt$ ");
            try testing.expectEqual(@as(usize, 1), io.terminal.screens.get(.primary).?.kitty_images.images.count());
            const id = blk: {
                var it = owner.t.screens.get(.primary).?.kitty_images.images.keyIterator();
                break :blk it.next().?.*;
            };

            // Narrower and shorter, then wider and taller: a local READY
            // each time, and the image stays where the owner has it.
            const sizes = [_][2]u16{ .{ 80, 22 }, .{ 130, 40 } };
            for (sizes) |size| {
                const ready, const digest = try owner.resizeAndEncode(size[0], size[1]);
                defer alloc.free(ready);
                try testing.expectEqual(
                    LocalHistoryResult.restored,
                    try io.restoreSnapshotLocalHistory(ready, digest),
                );
                try testExpectSamePrimary(io, &owner);
                try testExpectSameKitty(&io.terminal, &owner.t, .primary, &.{id});
            }

            // A plain READY restore (a reattach) and the owner's replay.
            const ready = try owner.encodeReady(.ground);
            defer alloc.free(ready);
            var stream: std.Io.Writer.Allocating = .init(alloc);
            defer stream.deinit();
            const stats = try terminalpkg.kitty.graphics.replay.encode(alloc, &owner.t, std.math.maxInt(u64), &stream.writer);
            try testing.expectEqual(@as(u64, 1), stats.images);
            try testing.expectEqual(@as(u64, 1), stats.placements);
            try io.restoreSnapshot(ready, .ready);
            try io.applyKittyReplay(stream.written());
            try testExpectSameKitty(&io.terminal, &owner.t, .primary, &.{id});
            try sink.expect("");
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history mismatch drops the Kitty images" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();

            try testFeedLines(io, &owner, 0, 600);
            testKittyImages(TestBoth{ .io = io, .o = &owner }, 3);
            owner.stream.nextSlice("a frame the viewer never got\r\n");
            try testFeedLines(io, &owner, 600, 300);

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            try testing.expectEqual(
                LocalHistoryResult.mismatch,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
            var it = io.terminal.screens.all.iterator();
            while (it.next()) |entry| {
                try testing.expectEqual(@as(usize, 0), entry.value.*.kitty_images.images.count());
                try testing.expectEqual(@as(usize, 0), entry.value.*.kitty_images.placements.count());
            }
            try sink.expect("");
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history restore refuses a diverged history" {
    const S = struct {
        /// The viewer misses one output frame before the resize.
        fn missedFrame(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();

            try testFeedLines(io, &owner, 0, 2000);
            owner.stream.nextSlice("a frame the viewer never got\r\n");
            try testFeedLines(io, &owner, 2000, 1000);

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            try expectReadyOnly(io, &owner, ready, digest);
            // The local history was discarded, not only the frame.
            try testing.expect(testHistoryRows(&io.terminal) < digest.history_rows / 2);
        }

        /// The owner parses graphemes as legacy codepoints; the viewer
        /// uses grapheme clusters (mode 2027).
        fn graphemeMode(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            try testing.expect(io.terminal.modes.get(.grapheme_cluster));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            owner.t.modes.set(.grapheme_cluster, false);

            for (0..100) |_| {
                testFeedBoth(io, &owner, "family \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} " ++
                    @as([40]u8, std.simd.repeat(40, "abcdefghij".*)) ++ "\r\n");
            }

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            try expectReadyOnly(io, &owner, ready, digest);
        }

        /// A mismatch restores the READY terminal without the local
        /// history: the screen and the rows the READY carries above it
        /// equal the owner's, and nothing older is kept.
        fn expectReadyOnly(
            io: *Termio,
            owner: *TestOwner,
            ready: []const u8,
            digest: terminalpkg.history_digest.Digest,
        ) !void {
            const testing = std.testing;
            const alloc = testing.allocator;
            try testing.expectEqual(
                LocalHistoryResult.mismatch,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
            try testing.expectEqual(@as(u16, 25), io.terminal.cols);

            const kept = testHistoryRows(&io.terminal);
            const owner_rows = testHistoryRows(&owner.t);
            try testing.expectEqual(try testReadyHistoryRows(ready), kept);
            const want = try testPrimaryText(&owner.t, owner_rows - kept);
            defer alloc.free(want);
            const got = try testPrimaryText(&io.terminal, 0);
            defer alloc.free(got);
            try testing.expectEqualStrings(want, got);

            // A plain READY restore keeps exactly the same rows.
            try io.restoreSnapshot(ready, .ready);
            try testing.expectEqual(kept, testHistoryRows(&io.terminal));
            io.abandonSnapshotRestore();

            // The caller then requests a new READY + HISTORY (or COMPLETE)
            // snapshot; this snapshot is complete.
            try testing.expectError(error.NoSnapshotInProgress, io.restoreSnapshot(&.{}, .history));
        }
    };
    try testManualTermio(true, S.missedFrame);
    try testManualTermio(true, S.graphemeMode);
}

/// Feed `count` soft-wrapped 70-character lines to both sides.
fn testFeedWrapped(io: *Termio, owner: *TestOwner, first: usize, count: usize) !void {
    var buf: [160]u8 = undefined;
    for (first..first + count) |i| {
        testFeedBoth(io, owner, try std.fmt.bufPrint(
            &buf,
            "\x1b[3{d}mline {d:0>4}\x1b[m " ++ @as([60]u8, std.simd.repeat(60, "abcdefghij".*)) ++ "\r\n",
            .{ i % 8, i },
        ));
    }
}

/// Feed `count` one-row lines to both sides.
fn testFeedShort(io: *Termio, owner: *TestOwner, first: usize, count: usize) !void {
    var buf: [64]u8 = undefined;
    for (first..first + count) |i| {
        testFeedBoth(io, owner, try std.fmt.bufPrint(&buf, "short {d:0>5}\r\n", .{i}));
    }
}

/// The owner's history row (0: oldest) that starts with `needle`.
fn testOwnerRowOf(owner: *TestOwner, needle: []const u8) !usize {
    const alloc = std.testing.allocator;
    const text = try testPrimaryText(&owner.t, 0);
    defer alloc.free(text);
    const at = std.mem.indexOf(u8, text, needle) orelse return error.TestUnexpectedResult;
    return std.mem.count(u8, text[0..at], "\n");
}

test "manual: snapshot local history restore checks the rows above the READY's own history" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            // A viewer with a smaller limit, whose history was cut, misses
            // one frame that ends up older than the newest 64 history
            // rows but inside or just above the rows the READY carries
            // itself: the rows the viewer would splice at.
            try testSetScrollbackLines(io, 4000);
            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();

            try testFeedWrapped(io, &owner, 0, 2000);
            owner.stream.nextSlice("missed frame\r\n");
            try testFeedShort(io, &owner, 0, 80);

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);

            // Preconditions of this layout: the frame is more than 64 rows
            // above the active area and at most 64 rows above the READY's
            // own history rows.
            const overlap = try testReadyHistoryRows(ready);
            const distance = digest.history_rows - try testOwnerRowOf(&owner, "missed frame");
            try testing.expect(distance > 64);
            try testing.expect(distance <= overlap + 64);

            try testing.expectEqual(
                LocalHistoryResult.mismatch,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
            try testing.expectEqual(overlap, testHistoryRows(&io.terminal));
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history restore after erased scrollback is not a cut history" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            // The viewer's limit cut its history, then both erase the
            // scrollback (CSI 3 J). Later the viewer misses one old frame:
            // fewer rows, far below the limit, is a divergence. After the
            // erase there is more than one page of history, so the window
            // above the seam is full and holds the same rows on both sides.
            try testSetScrollbackLines(io, 12000);
            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();

            try testFeedWrapped(io, &owner, 0, 7000);
            try testing.expect(io.terminal.screens.get(.primary).?.pages.history_truncated);
            testFeedBoth(io, &owner, "\x1b[3J");
            try testFeedShort(io, &owner, 0, 20);
            owner.stream.nextSlice("missed frame\r\n");
            try testFeedShort(io, &owner, 20, 3000);

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            const overlap = try testReadyHistoryRows(ready);
            try testing.expect(digest.history_rows > overlap + 64);
            try testing.expect(digest.history_rows - try testOwnerRowOf(&owner, "missed frame") > overlap + 64);
            try testing.expectEqual(
                LocalHistoryResult.mismatch,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: a MANUAL surface's history digest equals libghostty-vt's after the same resize" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;

            // A MANUAL surface as the host: set_grid reflows with the same
            // Terminal.resize as ghostty_terminal_resize.
            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            try testFeedLines(io, &owner, 0, 3000);
            try testing.expect(io.setGrid(25, 10, 2));
            try owner.t.resize(testing.allocator, .{ .cols = 25, .rows = 10 });

            // historyDigest is ghostty_surface_history_digest.
            const surface = try io.historyDigest();
            const lib = terminalpkg.history_digest.terminal(&owner.t);
            try testing.expect(surface.eql(lib));
            try testing.expect(surface.history_rows > surface.seam_rows + 64);
        }
    }.run;
    try testManualTermio(false, body);
}

/// Expect a RESTORED result whose history is the owner's newest history
/// from the viewer's first complete line starting with `prefix` (the
/// oldest line of a cut history can be a fragment).
fn testExpectRestoredCut(io: *Termio, owner: *TestOwner, ready: []const u8, digest: terminalpkg.history_digest.Digest, prefix: []const u8) !void {
    const testing = std.testing;
    const alloc = testing.allocator;
    try testing.expectEqual(
        LocalHistoryResult.restored,
        try io.restoreSnapshotLocalHistory(ready, digest),
    );
    const kept = testHistoryRows(&io.terminal);
    try testing.expect(kept < testHistoryRows(&owner.t));
    try testing.expect(kept > try testReadyHistoryRows(ready));
    const got_all = try testPrimaryText(&io.terminal, 0);
    defer alloc.free(got_all);
    const got = got_all[std.mem.indexOf(u8, got_all, prefix).?..];
    const want = try testPrimaryText(&owner.t, 0);
    defer alloc.free(want);
    try testing.expect(std.mem.endsWith(u8, want, got));
}

test "manual: snapshot local history restore keeps a cut history across a wider resize" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            // Line limit: at 25 columns the viewer's 6000-line limit cut its
            // history; at 80 columns the reflowed history has about a third
            // of the rows, far below the limit, and is still a cut history.
            try testSetScrollbackLines(io, 6000);
            try testing.expect(io.setGrid(25, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 25, 10, null);
            defer owner.deinit();

            try testFeedWrapped(io, &owner, 0, 4000);
            try testing.expect(io.terminal.screens.get(.primary).?.pages.history_truncated);

            const ready, const digest = try owner.resizeAndEncode(80, 10);
            defer alloc.free(ready);
            try testExpectRestoredCut(io, &owner, ready, digest, "line ");
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history restore keeps a cut history across a narrower resize" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            // Byte limit: at 80 columns the viewer keeps 20 pages; at 25
            // columns the same short lines fit in about a third of the
            // pages, far below the limit, and it is still a cut history.
            try testing.expect(io.setGrid(80, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 80, 10, null); // unlimited lines, 50 MB
            defer owner.deinit();
            const page_bytes = io.terminal.screens.get(.primary).?.pages.page_size;
            try testSetScrollbackLimit(io, 20 * page_bytes);

            try testFeedShort(io, &owner, 0, 30000);
            try testing.expect(io.terminal.screens.get(.primary).?.pages.history_truncated);

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            try testExpectRestoredCut(io, &owner, ready, digest, "short ");
        }
    }.run;
    try testManualTermio(true, body);
}

/// What a renderer frame between the two swaps of a local history
/// restore could show (test hook state).
var test_between_frame: struct {
    seen: bool = false,
    renderable: bool = true,
} = .{};

fn testRecordBetweenFrame(t: *Termio) void {
    t.renderer_state.mutex.lockUncancelable(global.io());
    defer t.renderer_state.mutex.unlock(global.io());
    test_between_frame = .{ .seen = true, .renderable = t.renderer_state.renderable() };
}

test "manual: no frame shows the READY terminal between the two swaps" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            try testFeedLines(io, &owner, 0, 600);
            testKittyImages(TestBoth{ .io = io, .o = &owner }, 3);

            // RESTORED: a frame forced between the swaps is held; the first
            // frame after the restore has the images and the history.
            {
                const ready, const digest = try owner.resizeAndEncode(25, 10);
                defer alloc.free(ready);
                test_between_frame = .{};
                test_between_swaps = &testRecordBetweenFrame;
                defer test_between_swaps = null;
                try testing.expectEqual(
                    LocalHistoryResult.restored,
                    try io.restoreSnapshotLocalHistory(ready, digest),
                );
                try testing.expect(test_between_frame.seen);
                try testing.expect(!test_between_frame.renderable);
                io.renderer_state.mutex.lockUncancelable(global.io());
                const after = io.renderer_state.renderable();
                io.renderer_state.mutex.unlock(global.io());
                try testing.expect(after);
                try testExpectSamePrimary(io, &owner);
                try testExpectSameKitty(&io.terminal, &owner.t, .primary, &.{ 1, 10, 20 });
            }

            // MISMATCH (a change between the swaps): held between them,
            // then the READY terminal alone is renderable.
            {
                const ready, const digest = try owner.resizeAndEncode(30, 10);
                defer alloc.free(ready);
                test_between_frame = .{};
                test_between_swaps = &struct {
                    fn hook(t: *Termio) void {
                        testRecordBetweenFrame(t);
                        // A jump changes the live terminal outside the
                        // byte stream (a scroll is kept instead: see
                        // "keeps a scroll made between the swaps").
                        t.jumpToPrompt(-1) catch {};
                    }
                }.hook;
                defer test_between_swaps = null;
                try testing.expectEqual(
                    LocalHistoryResult.mismatch,
                    try io.restoreSnapshotLocalHistory(ready, digest),
                );
                try testing.expect(!test_between_frame.renderable);
                io.renderer_state.mutex.lockUncancelable(global.io());
                const after = io.renderer_state.renderable();
                io.renderer_state.mutex.unlock(global.io());
                try testing.expect(after);
                try testing.expectEqual(try testReadyHistoryRows(ready), testHistoryRows(&io.terminal));
            }

            // MISMATCH (a diverged history, no hook): renderable after.
            {
                owner.stream.nextSlice("a frame the viewer never got\r\n");
                const ready, const digest = try owner.resizeAndEncode(25, 10);
                defer alloc.free(ready);
                try testing.expectEqual(
                    LocalHistoryResult.mismatch,
                    try io.restoreSnapshotLocalHistory(ready, digest),
                );
                io.renderer_state.mutex.lockUncancelable(global.io());
                const after = io.renderer_state.renderable();
                io.renderer_state.mutex.unlock(global.io());
                try testing.expect(after);
            }
            try sink.expect("");
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: a local history restore at the bottom draws the READY terminal between the swaps" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            try testFeedLines(io, &owner, 0, 3000);

            // At the bottom with no images: frames keep drawing while the
            // history reflows (the READY terminal is the reflowed screen),
            // and the restore keeps the history.
            {
                const ready, const digest = try owner.resizeAndEncode(25, 10);
                defer alloc.free(ready);
                test_between_frame = .{};
                test_between_swaps = &testRecordBetweenFrame;
                defer test_between_swaps = null;
                try testing.expectEqual(
                    LocalHistoryResult.restored,
                    try io.restoreSnapshotLocalHistory(ready, digest),
                );
                try testing.expect(test_between_frame.seen);
                try testing.expect(test_between_frame.renderable);
                try testExpectSamePrimary(io, &owner);
            }

            // At the bottom, but the person scrolls up between the swaps:
            // frames are held from that scroll on.
            {
                const ready, const digest = try owner.resizeAndEncode(28, 10);
                defer alloc.free(ready);
                test_between_frame = .{};
                test_between_swaps = &struct {
                    fn hook(t: *Termio) void {
                        t.renderer_state.mutex.lockUncancelable(global.io());
                        t.scrollViewportLocked(.{ .delta = -5 });
                        t.renderer_state.mutex.unlock(global.io());
                        testRecordBetweenFrame(t);
                    }
                }.hook;
                defer test_between_swaps = null;
                _ = try io.restoreSnapshotLocalHistory(ready, digest);
                try testing.expect(test_between_frame.seen);
                try testing.expect(!test_between_frame.renderable);
                io.renderer_state.mutex.lockUncancelable(global.io());
                const after = io.renderer_state.renderable();
                io.renderer_state.mutex.unlock(global.io());
                try testing.expect(after);
                io.renderer_state.mutex.lockUncancelable(global.io());
                io.terminal.scrollViewport(.{ .bottom = {} });
                io.renderer_state.mutex.unlock(global.io());
            }

            // Scrolled into the history: the READY terminal lacks the rows
            // shown, so frames are held between the swaps.
            {
                io.renderer_state.mutex.lockUncancelable(global.io());
                io.terminal.screens.get(.primary).?.scroll(.{ .delta_row = -20 });
                io.renderer_state.mutex.unlock(global.io());
                const ready, const digest = try owner.resizeAndEncode(30, 10);
                defer alloc.free(ready);
                test_between_frame = .{};
                test_between_swaps = &testRecordBetweenFrame;
                defer test_between_swaps = null;
                try testing.expectEqual(
                    LocalHistoryResult.restored,
                    try io.restoreSnapshotLocalHistory(ready, digest),
                );
                try testing.expect(test_between_frame.seen);
                try testing.expect(!test_between_frame.renderable);
            }
            try sink.expect("");
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: a mirror's pixel-only resize keeps the terminal and never waits for the lock" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            try testing.expect(io.setGrid(40, 10, 1));
            io.processOutput("hello\x1b[?2026h");
            const epoch = io.live_epoch;
            var td = io.manualThreadData();

            // A pane drag: new pixel sizes, same cell size. The program's
            // synchronized update stays open and the live terminal is not
            // changed (a local history restore would see no change).
            var size = io.size;
            size.screen = .{ .width = 640, .height = 400 };
            try io.resize(&td, size);
            try testing.expect(io.terminal.modes.get(.synchronized_output));
            try testing.expectEqual(epoch, io.live_epoch);
            try testing.expectEqual(@as(u32, 640), io.size.screen.width);
            try testing.expectEqual(@as(u16, 40), io.terminal.cols);

            // While the output queue holds the lock, the resize does not
            // wait: the next holder applies it.
            size.screen = .{ .width = 520, .height = 300 };
            io.renderer_state.mutex.lockUncancelable(global.io());
            try io.resize(&td, size);
            io.renderer_state.mutex.unlock(global.io());
            io.processOutput("x");
            try testing.expectEqual(@as(u32, 520), io.size.screen.width);
            try testing.expect(io.terminal.modes.get(.synchronized_output));
            try sink.expect("");
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: output does not wake a renderer that asked for no output wakes" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            io.processOutput("visible\r\n");
            try testing.expectEqual(@as(u64, 0), io.renderer_state.output_wakes_skipped.load(.monotonic));
            // A hidden renderer whose compression timer tracks output.
            io.renderer_state.output_wakes.store(false, .release);
            io.processOutput("hidden 1\r\n");
            io.processOutput("hidden 2\r\n");
            try testing.expectEqual(@as(u64, 2), io.renderer_state.output_wakes_skipped.load(.monotonic));
            // Still parsed: the renderer rebuilds from it when shown.
            try testing.expect(io.terminal.screens.active.cursor.y >= 3);
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: a handed-over wheel scroll follows the mode the terminal has when applied" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            var td = io.manualThreadData();
            const wheel = termio.Message.ScrollWheel{
                .delta_y = 1,
                .x = 5,
                .y = 5,
                .mods = .{},
                .any_button_pressed = false,
                .mouse_reporting = true,
            };
            try sink.expect("");

            // The main thread saw a plain scroll; output parsed since turned on
            // the alternate screen with alternate scroll: arrow keys, no scroll.
            io.processOutput("\x1b[?1049h\x1b[?1007h");
            try sink.expect("");
            io.scrollWheel(&td, wheel);
            try sink.expect("\x1b[A");

            // Mouse reporting (SGR) turned on instead: a wheel-down report.
            // (Set on the terminal directly: the mode's escape also tells the
            // surface's mailbox, which this harness has not.)
            io.processOutput("\x1b[?1049l");
            {
                io.renderer_state.mutex.lockUncancelable(global.io());
                defer io.renderer_state.mutex.unlock(global.io());
                io.terminal.flags.mouse_event = .normal;
                io.terminal.flags.mouse_format = .sgr;
            }
            try sink.expect("");
            var down = wheel;
            down.delta_y = -1;
            io.scrollWheel(&td, down);
            try testing.expect(std.mem.startsWith(u8, sink.out.items, "\x1b[<65;"));
            sink.out.clearRetainingCapacity();

            // Still plain: the viewport scrolls and nothing is written.
            {
                io.renderer_state.mutex.lockUncancelable(global.io());
                defer io.renderer_state.mutex.unlock(global.io());
                io.terminal.flags.mouse_event = .none;
                io.terminal.flags.mouse_format = .x10;
            }
            for (0..40) |_| io.processOutput("line\r\n");
            var up = wheel;
            up.delta_y = 3;
            io.scrollWheel(&td, up);
            try sink.expect("");
            io.renderer_state.mutex.lockUncancelable(global.io());
            defer io.renderer_state.mutex.unlock(global.io());
            try testing.expect(io.terminal.screens.active.pages.viewport != .active);
        }
    }.run;
    try testManualTermio(false, body);
}

test "manual: snapshot local history restore does not undo a change between the swaps" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            try testFeedLines(io, &owner, 0, 3000);

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);

            // The main thread jumps the live READY terminal to a prompt
            // between the two swaps.
            test_between_swaps = &struct {
                fn hook(t: *Termio) void {
                    t.jumpToPrompt(-1) catch {};
                }
            }.hook;
            defer test_between_swaps = null;
            try testing.expectEqual(
                LocalHistoryResult.mismatch,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
            try testing.expectEqual(try testReadyHistoryRows(ready), testHistoryRows(&io.terminal));
        }
    }.run;
    try testManualTermio(true, body);
}

/// The conformance reference for the viewport tests: a plain libghostty-vt
/// terminal that parses the same bytes and takes the same resizes and
/// scrolls directly, as a Ghostty surface with its own pty does. A mirror
/// must show what it shows, whatever snapshots it restored on the way.
const TestReference = struct {
    t: terminalpkg.Terminal,
    stream: terminalpkg.TerminalStream,

    fn init(self: *TestReference, io: *Termio, owner: *TestOwner) !void {
        const alloc = std.testing.allocator;
        self.t = try .init(global.io(), alloc, .{
            .cols = owner.t.cols,
            .rows = owner.t.rows,
            .max_scrollback_bytes = io.config.scrollback_limit_bytes,
        });
        errdefer self.t.deinit(alloc);
        self.t.flags.shell_redraws_prompt = owner.t.flags.shell_redraws_prompt;
        self.t.modes.set(.grapheme_cluster, owner.t.modes.get(.grapheme_cluster));
        self.t.modes.set(.wraparound, owner.t.modes.get(.wraparound));
        self.stream = self.t.vtStream();
    }

    fn deinit(self: *TestReference) void {
        self.stream.deinit();
        self.t.deinit(std.testing.allocator);
    }

    fn resize(self: *TestReference, cols: u16, rows: u16) !void {
        try self.t.resize(std.testing.allocator, .{ .cols = cols, .rows = rows });
    }
};

/// Feed the same bytes to the viewer, the owner and the reference.
fn testFeedAll(io: *Termio, owner: *TestOwner, ref: *TestReference, bytes: []const u8) void {
    testFeedBoth(io, owner, bytes);
    ref.stream.nextSlice(bytes);
}

/// `testFeedLines` for all three.
fn testFeedLinesAll(io: *Termio, owner: *TestOwner, ref: *TestReference, first: usize, count: usize) !void {
    var buf: [160]u8 = undefined;
    for (first..first + count) |i| {
        const line = if (i % 3 == 0)
            try std.fmt.bufPrint(&buf, "\x1b[1mline {d:0>4}\x1b[m " ++ @as([60]u8, std.simd.repeat(60, "abcdefghij".*)) ++ "\r\n", .{i})
        else
            try std.fmt.bufPrint(&buf, "\x1b[3{d}mline {d:0>4}\x1b[m short\r\n", .{ i % 8, i });
        testFeedAll(io, owner, ref, line);
    }
}

/// The primary viewport as plain text, one row per line.
fn testViewportText(t: *terminalpkg.Terminal) ![]const u8 {
    const alloc = std.testing.allocator;
    const primary = t.screens.get(.primary).?;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try primary.dumpString(&out.writer, .{
        .tl = primary.pages.pin(.{ .viewport = .{} }).?,
        .br = primary.pages.pin(.{ .viewport = .{ .x = t.cols - 1, .y = t.rows - 1 } }).?,
        .unwrap = false,
    });
    return try out.toOwnedSlice();
}

/// The viewer shows the reference's viewport: the same rows, and the
/// same place in the scrollback (the scroller reads this).
fn testExpectSameViewport(io: *Termio, ref: *terminalpkg.Terminal) !void {
    const alloc = std.testing.allocator;
    const want = try testViewportText(ref);
    defer alloc.free(want);
    const got = try testViewportText(&io.terminal);
    defer alloc.free(got);
    try std.testing.expectEqualStrings(want, got);
    const want_bar = ref.screens.get(.primary).?.pages.scrollbar();
    const got_bar = io.terminal.screens.get(.primary).?.pages.scrollbar();
    try std.testing.expectEqual(want_bar.total - want_bar.offset, got_bar.total - got_bar.offset);
    try std.testing.expectEqual(
        ref.screens.get(.primary).?.pages.viewport == .active,
        io.terminal.screens.get(.primary).?.pages.viewport == .active,
    );
}

test "manual: snapshot local history restore keeps a scrolled-back viewport" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            var ref: TestReference = undefined;
            try ref.init(io, &owner);
            defer ref.deinit();
            try testFeedLinesAll(io, &owner, &ref, 0, 3000);

            // The person reads the scrollback, well above the READY's
            // own history rows.
            io.scrollViewport(.{ .delta = -500 });
            ref.t.scrollViewport(.{ .delta = -500 });
            try testExpectSameViewport(io, &ref.t);

            // Narrower, wider, and back: each resize reaches the viewer as
            // a local-history READY; the viewport stays on the same rows.
            for ([_][2]u16{ .{ 25, 10 }, .{ 70, 14 }, .{ 40, 10 } }) |size| {
                const ready, const digest = try owner.resizeAndEncode(size[0], size[1]);
                defer alloc.free(ready);
                try ref.resize(size[0], size[1]);
                try testing.expectEqual(
                    LocalHistoryResult.restored,
                    try io.restoreSnapshotLocalHistory(ready, digest),
                );
                try testExpectSamePrimary(io, &owner);
                try testExpectSameViewport(io, &ref.t);
            }

            // Output while scrolled back keeps the viewport on its rows.
            try testFeedLinesAll(io, &owner, &ref, 3000, 50);
            try testExpectSameViewport(io, &ref.t);
            try sink.expect("");
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history restore follows the bottom when not scrolled back" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            var ref: TestReference = undefined;
            try ref.init(io, &owner);
            defer ref.deinit();
            try testFeedLinesAll(io, &owner, &ref, 0, 3000);

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            try ref.resize(25, 10);
            try testing.expectEqual(
                LocalHistoryResult.restored,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
            try testExpectSameViewport(io, &ref.t);
            try testing.expect(io.terminal.screens.get(.primary).?.pages.viewport == .active);
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history restore keeps a scroll made between the swaps" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            var ref: TestReference = undefined;
            try ref.init(io, &owner);
            defer ref.deinit();
            try testFeedLinesAll(io, &owner, &ref, 0, 3000);
            io.scrollViewport(.{ .delta = -500 });
            ref.t.scrollViewport(.{ .delta = -500 });

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            try ref.resize(25, 10);

            // The person keeps scrolling while the restore runs (frames
            // are held, so they still see the old terminal): the scroll
            // is kept, and the restore is not thrown away for it.
            test_between_swaps = &struct {
                fn hook(t: *Termio) void {
                    t.scrollViewport(.{ .delta = -7 });
                }
            }.hook;
            defer test_between_swaps = null;
            try testing.expectEqual(
                LocalHistoryResult.restored,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
            ref.t.scrollViewport(.{ .delta = -7 });
            try testExpectSamePrimary(io, &owner);
            try testExpectSameViewport(io, &ref.t);
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history restore keeps a wheel scroll made between the swaps" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            var ref: TestReference = undefined;
            try ref.init(io, &owner);
            defer ref.deinit();
            try testFeedLinesAll(io, &owner, &ref, 0, 3000);

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            try ref.resize(25, 10);

            // The wheel and the scroller (Surface) move the viewport under
            // the terminal lock, through scrollViewportLocked.
            test_between_swaps = &struct {
                fn hook(t: *Termio) void {
                    t.renderer_state.mutex.lockUncancelable(global.io());
                    defer t.renderer_state.mutex.unlock(global.io());
                    t.scrollViewportLocked(.{ .delta = -40 });
                    t.scrollViewportLocked(.{ .delta = 4 });
                }
            }.hook;
            defer test_between_swaps = null;
            try testing.expectEqual(
                LocalHistoryResult.restored,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
            ref.t.scrollViewport(.{ .delta = -36 });
            try testExpectSameViewport(io, &ref.t);
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot READY and history restore keeps a scrolled-back viewport" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            var ref: TestReference = undefined;
            try ref.init(io, &owner);
            defer ref.deinit();
            try testFeedLinesAll(io, &owner, &ref, 0, 3000);
            io.scrollViewport(.{ .delta = -500 });
            ref.t.scrollViewport(.{ .delta = -500 });

            // The viewer fell behind (or asked again): the owner sends a
            // READY, then its history in chunks, with live output between
            // the chunks.
            const ready = try owner.encodeReady(.ground);
            defer alloc.free(ready);
            const history = try owner.encodeHistory();
            defer alloc.free(history);
            try io.restoreSnapshot(ready, .ready);
            var rest = history;
            var line: usize = 3000;
            while (rest.len > 0) {
                const n = @min(rest.len, 4093);
                try io.restoreSnapshot(rest[0..n], .history);
                rest = rest[n..];
                try testFeedLinesAll(io, &owner, &ref, line, 2);
                line += 2;
            }
            try testing.expect(io.snapshot_restore == null);
            try testExpectSamePrimary(io, &owner);
            try testExpectSameViewport(io, &ref.t);

            // A scroll of the person's own wins over the kept place.
            io.scrollViewport(.{ .bottom = {} });
            ref.t.scrollViewport(.{ .bottom = {} });
            try io.restoreSnapshot(ready, .ready);
            try io.restoreSnapshot(history, .history);
            try testing.expect(io.terminal.screens.get(.primary).?.pages.viewport == .active);
            try sink.expect("");
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history mismatch keeps the viewport for the next READY" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            var ref: TestReference = undefined;
            try ref.init(io, &owner);
            defer ref.deinit();
            try testFeedLinesAll(io, &owner, &ref, 0, 3000);
            io.scrollViewport(.{ .delta = -500 });
            ref.t.scrollViewport(.{ .delta = -500 });

            // A short line only the owner (and the reference) got: the
            // local history no longer matches.
            owner.stream.nextSlice("a frame the viewer never got\r\n");
            ref.stream.nextSlice("a frame the viewer never got\r\n");
            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            try ref.resize(25, 10);
            try testing.expectEqual(
                LocalHistoryResult.mismatch,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );

            // The IO asks for READY + history; once it is in, the person
            // is back on the rows they read.
            const full = try owner.encodeReady(.ground);
            defer alloc.free(full);
            const history = try owner.encodeHistory();
            defer alloc.free(history);
            try io.restoreSnapshot(full, .ready);
            try io.restoreSnapshot(history, .history);
            try testExpectSamePrimary(io, &owner);
            try testExpectSameViewport(io, &ref.t);
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: snapshot local history restore errors leave the terminal unchanged" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            try testFeedLines(io, &owner, 0, 100);

            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            const before = try testPrimaryText(&io.terminal, 0);
            defer alloc.free(before);

            // Bytes after READY.
            const trailing = try std.mem.concat(alloc, u8, &.{ ready, "x" });
            defer alloc.free(trailing);
            try testing.expectError(
                error.TrailingSnapshotBytes,
                io.restoreSnapshotLocalHistory(trailing, digest),
            );
            // A truncated READY.
            if (io.restoreSnapshotLocalHistory(ready[0 .. ready.len - 1], digest)) |_| {
                return error.TestUnexpectedResult;
            } else |_| {}

            try testing.expectEqual(@as(u16, 40), io.terminal.cols);
            const after = try testPrimaryText(&io.terminal, 0);
            defer alloc.free(after);
            try testing.expectEqualStrings(before, after);
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: the config scrollback limit holds across snapshot restores" {
    const S = struct {
        var ready: std.ArrayListUnmanaged(u8) = .empty;
        var history: std.ArrayListUnmanaged(u8) = .empty;
        var screen: []u8 = &.{};
        var host_pages: usize = 0;

        /// The phone's limit: a third of the host's history bytes, so
        /// some history stays and the oldest pages go.
        var cap: usize = 0;

        fn encode(io: *Termio, phase: apprt.SurfaceSnapshotPhase, out: *std.ArrayListUnmanaged(u8)) !void {
            const alloc = std.testing.allocator;
            var w: std.Io.Writer.Allocating = .init(alloc);
            defer w.deinit();
            try io.encodeSnapshot(&w.writer, phase);
            try out.appendSlice(alloc, w.written());
        }

        /// The host: unlimited scrollback, many pages of history.
        fn host(io: *Termio, _: *TestSink, _: bool) !void {
            io.terminal.setScrollbackMaxBytes(null);
            var buf: [64]u8 = undefined;
            for (0..6000) |i| {
                io.processOutput(try std.fmt.bufPrint(&buf, "\x1b[3{d}mline {d}\x1b[m\r\n", .{ i % 8, i }));
            }
            io.processOutput("\x1b[41mbottom\x1b[m");
            const pages = &io.terminal.screens.get(.primary).?.pages;
            host_pages = pages.totalPages();
            cap = pages.page_size / 3;
            screen = try testActiveVt(io);
            try encode(io, .ready, &ready);
            try encode(io, .history, &history);
        }

        fn phone(io: *Termio, sink: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;
            try testSetScrollbackLimit(io, cap);

            try io.restoreSnapshot(ready.items, .ready);
            try io.restoreSnapshot(history.items, .history);
            try testing.expect(io.snapshot_restore == null);

            // The restored terminal has the surface config's limit, not
            // the host's (unlimited), and history stopped at it: the
            // oldest pages were dropped.
            const pages = &io.terminal.screens.get(.primary).?.pages;
            try testing.expectEqual(cap, pages.limits.bytes.explicit);
            try testing.expect(pages.totalPages() < host_pages);
            try testing.expect(pages.totalPages() > 1);
            try testing.expect(pages.page_size <= pages.limits.max(.bytes));

            // What is on screen equals the host's screen.
            {
                const vt = try testActiveVt(io);
                defer alloc.free(vt);
                try testing.expectEqualStrings(screen, vt);
            }

            // A later READY restore keeps the local limit too.
            try io.restoreSnapshot(ready.items, .ready);
            try testing.expectEqual(cap, io.terminal.screens.get(.primary).?.pages.limits.bytes.explicit);
            {
                const vt = try testActiveVt(io);
                defer alloc.free(vt);
                try testing.expectEqualStrings(screen, vt);
            }

            // A config change applies to the live terminal and to the
            // next restore.
            try testSetScrollbackLimit(io, 2 * cap);
            try testing.expectEqual(2 * cap, io.terminal.screens.get(.primary).?.pages.limits.bytes.explicit);
            try io.restoreSnapshot(ready.items, .ready);
            try testing.expectEqual(2 * cap, io.terminal.screens.get(.primary).?.pages.limits.bytes.explicit);

            try sink.expect("");
        }
    };
    const alloc = std.testing.allocator;
    defer S.ready.deinit(alloc);
    defer S.history.deinit(alloc);
    defer alloc.free(S.screen);

    try testManualTermio(true, S.host);
    try testManualTermio(true, S.phone);
}

test "manual: snapshot restores take this surface's colors and cursor defaults" {
    const S = struct {
        const host_red: terminalpkg.color.RGB = .{ .r = 0xaa, .g = 0x01, .b = 0x01 };
        const host_bg: terminalpkg.color.RGB = .{ .r = 0x10, .g = 0x20, .b = 0x30 };
        const host_fg: terminalpkg.color.RGB = .{ .r = 0x70, .g = 0x71, .b = 0x72 };
        const local_red: terminalpkg.color.RGB = .{ .r = 0xcc, .g = 0x02, .b = 0x02 };
        const local_bg: terminalpkg.color.RGB = .{ .r = 0x40, .g = 0x50, .b = 0x60 };
        const local_fg: terminalpkg.color.RGB = .{ .r = 0xe0, .g = 0xe1, .b = 0xe2 };
        const osc_green: terminalpkg.color.RGB = .{ .r = 0x11, .g = 0x22, .b = 0x33 };
        const osc_bg: terminalpkg.color.RGB = .{ .r = 0x05, .g = 0x06, .b = 0x07 };

        /// READY with the program's cursor at its default (taken on the
        /// alternate screen), then READY after an explicit DECSCUSR bar.
        var follows_default: std.ArrayListUnmanaged(u8) = .empty;
        var explicit: std.ArrayListUnmanaged(u8) = .empty;

        fn encode(io: *Termio, out: *std.ArrayListUnmanaged(u8)) !void {
            const alloc = std.testing.allocator;
            var w: std.Io.Writer.Allocating = .init(alloc);
            defer w.deinit();
            try io.encodeSnapshot(&w.writer, .ready);
            try out.appendSlice(alloc, w.written());
        }

        /// The owner: its own default palette, colors and cursor style
        /// (block_hollow, blinking), plus a program's overrides of palette
        /// index 2 and of the background (applied directly: these tests
        /// have no surface mailbox for the color_change message).
        fn host(io: *Termio, _: *TestSink, _: bool) !void {
            const alloc = std.testing.allocator;
            const t = &io.terminal;
            var palette = terminalpkg.color.default;
            palette[1] = host_red;
            try t.colors.palette.changeDefault(alloc, palette);
            t.colors.background.default = host_bg;
            t.colors.foreground.default = host_fg;
            t.setDefaultCursorStyle(.block_hollow);
            t.setDefaultCursorBlink(true);
            t.colors.palette.set(2, osc_green);
            t.colors.background.override = osc_bg;
            io.processOutput("prompt$ \x1b[?1049h");
            try std.testing.expect(t.cursor.is_default);
            try encode(io, &follows_default);
            io.processOutput("\x1b[6 q");
            try std.testing.expect(!t.cursor.is_default);
            try encode(io, &explicit);
        }

        /// This surface: palette 1, colors and a steady underline cursor
        /// from its own config.
        fn viewer(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;
            var config: configpkg.Config = try .default(alloc);
            defer config.deinit();
            config.palette.value[1] = local_red;
            config.palette.mask.set(1);
            config.background = .{ .r = local_bg.r, .g = local_bg.g, .b = local_bg.b };
            config.foreground = .{ .r = local_fg.r, .g = local_fg.g, .b = local_fg.b };
            config.@"cursor-style" = .underline;
            config.@"cursor-style-blink" = false;
            var derived: DerivedConfig = try .init(alloc, &config);
            var td = io.manualThreadData();
            try io.changeConfig(&td, &derived);

            try io.restoreSnapshot(follows_default.items, .ready);
            const t = &io.terminal;
            try testing.expectEqual(local_red, t.colors.palette.original[1]);
            try testing.expectEqual(local_red, t.colors.palette.current[1]);
            // The program's overrides survive the restore.
            try testing.expectEqual(osc_green, t.colors.palette.current[2]);
            try testing.expectEqual(osc_bg, t.colors.background.override.?);
            try testing.expectEqual(local_bg, t.colors.background.default.?);
            try testing.expectEqual(local_fg, t.colors.foreground.default.?);
            try testing.expectEqual(terminalpkg.CursorStyle.underline, t.cursor.default_style);
            try testing.expectEqual(terminalpkg.CursorStyle.underline, t.screens.active.cursor.cursor_style);
            try testing.expect(!t.modes.get(.cursor_blinking));

            // Back on the primary screen the cursor still follows this
            // surface's default (DECRC does not restore the shape).
            io.processOutput("\x1b[?1049l");
            try testing.expectEqual(terminalpkg.CursorStyle.underline, io.terminal.screens.active.cursor.cursor_style);

            // A program's explicit cursor shape stays; the default is ours.
            try io.restoreSnapshot(explicit.items, .ready);
            try testing.expectEqual(terminalpkg.CursorStyle.bar, io.terminal.screens.active.cursor.cursor_style);
            try testing.expectEqual(terminalpkg.CursorStyle.underline, io.terminal.cursor.default_style);
            try testing.expectEqual(local_bg, io.terminal.colors.background.default.?);

            // DECSCUSR 0 then selects this surface's default.
            io.processOutput("\x1b[0 q");
            try testing.expectEqual(terminalpkg.CursorStyle.underline, io.terminal.screens.active.cursor.cursor_style);
            try testing.expect(!io.terminal.modes.get(.cursor_blinking));
        }
    };
    const alloc = std.testing.allocator;
    defer S.follows_default.deinit(alloc);
    defer S.explicit.deinit(alloc);

    try testManualTermio(true, S.host);
    try testManualTermio(true, S.viewer);
}

test "manual: a config scrollback limit change trims the live terminal" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            io.terminal.setScrollbackMaxBytes(null);
            var buf: [64]u8 = undefined;
            for (0..6000) |i| {
                io.processOutput(try std.fmt.bufPrint(&buf, "line {d}\r\n", .{i}));
            }
            // A Kitty image placed on screen (in-band, 1x1 RGB).
            io.processOutput("\x1b_Ga=T,f=24,s=1,v=1,i=7;AAAA\x1b\\");
            const kitty = terminalpkg.options.kitty_graphics;
            const images = &io.terminal.screens.active.kitty_images;
            if (comptime kitty) {
                try testing.expectEqual(@as(usize, 1), images.images.count());
                try testing.expectEqual(@as(usize, 1), images.placements.count());
            }

            const pages = &io.terminal.screens.get(.primary).?.pages;
            const before = pages.totalPages();
            try testSetScrollbackLimit(io, pages.page_size / 3);
            try testing.expect(pages.totalPages() < before);

            // The on-screen image and its placement stay.
            if (comptime kitty) {
                try testing.expectEqual(@as(usize, 1), images.images.count());
                try testing.expectEqual(@as(usize, 1), images.placements.count());
            }

            // The active area is intact.
            const alloc = testing.allocator;
            const str = try io.terminal.plainString(alloc);
            defer alloc.free(str);
            try testing.expect(std.mem.indexOf(u8, str, "line 5999") != null);
        }
    }.run;

    try testManualTermio(true, body);
}

test "manual: scroll to a row by its number shows that row, whatever output pruned since" {
    const body = struct {
        /// The first row of the viewport, as text.
        fn topRow(io: *Termio) ![]const u8 {
            const alloc = std.testing.allocator;
            const text = try testViewportText(&io.terminal);
            defer alloc.free(text);
            const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
            return try alloc.dupe(u8, text[0..end]);
        }

        fn feed(io: *Termio, from: usize, count: usize) !void {
            var buf: [64]u8 = undefined;
            for (from..from + count) |i| {
                io.processOutput(try std.fmt.bufPrint(&buf, "line {d:0>6}\r\n", .{i}));
            }
        }

        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;
            const pages = &io.terminal.screens.get(.primary).?.pages;
            try testSetScrollbackLimit(io, 1);
            try feed(io, 0, 5000);
            try testing.expect(pages.dropped_rows > 0);
            // Up to the row that prunes the next page.
            var at: usize = 5000;
            while (pages.pages.last.?.rows() < pages.pages.last.?.capacity().rows) : (at += 1) try feed(io, at, 1);

            // The last report the host has, and the row a person is at.
            const held = pages.scrollbar();
            const row = held.total - held.len - 40;
            io.scrollViewport(.{ .row = row });
            const reading = try topRow(io);
            defer alloc.free(reading);

            // Output prunes a page of rows before the host asks again.
            while (pages.dropped_rows == held.dropped) : (at += 1) try feed(io, at, 1);
            const gone: usize = @intCast(pages.dropped_rows - held.dropped);
            try testing.expect(gone > 40);

            // The number alone is a row `gone` rows further on.
            io.scrollViewport(.{ .row = row });
            {
                const shown = try topRow(io);
                defer alloc.free(shown);
                try testing.expect(!std.mem.eql(u8, reading, shown));
            }
            // With its count it is the row the person was at.
            const now = io.scrollToRowLocked(row, held.dropped);
            {
                const shown = try topRow(io);
                defer alloc.free(shown);
                try testing.expectEqualStrings(reading, shown);
            }
            try testing.expectEqual(row - gone, now.offset);
            try testing.expect(now.eql(pages.scrollbar()));

            // A row that is gone: the oldest row held, and it stays.
            const oldest = io.scrollToRowLocked(gone / 2, held.dropped);
            try testing.expectEqual(@as(usize, 0), oldest.offset);
            try testing.expect(pages.viewport == .top);

            // The newest rows, by name, by a row among them, and by a number
            // from before the prune that is among them no more.
            try testing.expectEqual(now.total - now.len, io.scrollToRowLocked(std.math.maxInt(u64), 0).offset);
            try testing.expect(pages.viewport == .active);
            _ = io.scrollToRowLocked(row, held.dropped);
            try testing.expect(pages.viewport == .pin);
            _ = io.scrollToRowLocked(now.total - now.len, now.dropped);
            try testing.expect(pages.viewport == .active);
            _ = io.scrollToRowLocked(held.total - held.len, held.dropped);
            try testing.expect(pages.viewport == .pin);

            // Erased history (CSI 3 J) leaves only the active area, and the
            // viewport follows it: also from a row that is gone.
            io.processOutput("\x1b[3J");
            _ = io.scrollToRowLocked(row, held.dropped);
            try testing.expect(pages.viewport == .active);
        }
    }.run;

    try testManualTermio(true, body);
}

test "manual: a snapshot restore and a reset leave no row number of the terminal before them" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            var ready: std.Io.Writer.Allocating = .init(testing.allocator);
            defer ready.deinit();
            var buf: [64]u8 = undefined;
            for (0..300) |i| {
                io.processOutput(try std.fmt.bufPrint(&buf, "line {d}\r\n", .{i}));
            }
            try io.encodeSnapshot(&ready.writer, .ready);

            const before = io.terminal.screens.get(.primary).?.pages.scrollbar();
            try io.restoreSnapshot(ready.written(), .ready);
            const restored = io.terminal.screens.get(.primary).?.pages.scrollbar();
            try testing.expectEqual(before.dropped + before.total, restored.dropped);

            // What ESC c does to the terminal; its handler also messages the
            // surface, which this test has none of.
            io.terminal.fullReset();
            const reset = io.terminal.screens.get(.primary).?.pages.scrollbar();
            try testing.expectEqual(restored.dropped + restored.total, reset.dropped);
        }
    }.run;

    try testManualTermio(true, body);
}

/// A row number as a host holds it: from the scrollbar of the last report.
const TestRowNumber = struct {
    row: u64,
    dropped: u64,

    /// The number of the row `up` rows above the viewport's first.
    fn above(io: *Termio, up: usize) TestRowNumber {
        const bar = io.terminal.screens.get(.primary).?.pages.scrollbar();
        return .{ .row = bar.offset - up, .dropped = bar.dropped };
    }

    fn scroll(self: TestRowNumber, io: *Termio) void {
        io.renderer_state.mutex.lockUncancelable(global.io());
        defer io.renderer_state.mutex.unlock(global.io());
        _ = io.scrollToRowLocked(self.row, self.dropped);
    }
};

/// The number a hook between the swaps scrolls to.
var test_between_swaps_row: TestRowNumber = undefined;

fn testScrollBetweenSwaps(io: *Termio) void {
    test_between_swaps_row.scroll(io);
}

test "manual: a scroll by a row number read before a local history restore finds its row" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            var ref: TestReference = undefined;
            try ref.init(io, &owner);
            defer ref.deinit();
            try testFeedLinesAll(io, &owner, &ref, 0, 3000);
            defer test_between_swaps = null;

            // The person reads the scrollback, or follows the output. The
            // host scrolls by the number it holds between the two swaps, or
            // after the restore, before it heard of either.
            const sizes = [_][2]u16{ .{ 40, 14 }, .{ 40, 9 }, .{ 40, 12 }, .{ 40, 10 } };
            for ([_]isize{ -500, 0 }) |place| for ([_]bool{ true, false }) |between| {
                for (sizes) |size| {
                    io.scrollViewport(.{ .bottom = {} });
                    ref.t.scrollViewport(.{ .bottom = {} });
                    io.scrollViewport(.{ .delta = place });
                    ref.t.scrollViewport(.{ .delta = place });
                    const held: TestRowNumber = .above(io, 30);
                    // The reference goes to the row now, and keeps it.
                    ref.t.scrollViewport(.{ .delta = -30 });

                    const ready, const digest = try owner.resizeAndEncode(size[0], size[1]);
                    defer alloc.free(ready);
                    try ref.resize(size[0], size[1]);
                    test_between_swaps_row = held;
                    test_between_swaps = if (between) &testScrollBetweenSwaps else null;
                    try testing.expectEqual(
                        LocalHistoryResult.restored,
                        try io.restoreSnapshotLocalHistory(ready, digest),
                    );
                    if (!between) held.scroll(io);
                    try testExpectSamePrimary(io, &owner);
                    try testExpectSameViewport(io, &ref.t);

                    // The restored terminal's own numbers hold as they are.
                    TestRowNumber.above(io, 11).scroll(io);
                    ref.t.scrollViewport(.{ .delta = -11 });
                    try testExpectSameViewport(io, &ref.t);
                }
            };

            // Another column count wraps the rows anew: the number is
            // followed from the row on screen, which the restore keeps.
            const top: TestRowNumber = .above(io, 0);
            const ready, const digest = try owner.resizeAndEncode(25, 10);
            defer alloc.free(ready);
            try ref.resize(25, 10);
            test_between_swaps = null;
            try testing.expectEqual(
                LocalHistoryResult.restored,
                try io.restoreSnapshotLocalHistory(ready, digest),
            );
            top.scroll(io);
            try testExpectSameViewport(io, &ref.t);
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: a scroll by a row number read from the READY terminal of a local history restore finds its row" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            var ref: TestReference = undefined;
            try ref.init(io, &owner);
            defer ref.deinit();
            try testFeedLinesAll(io, &owner, &ref, 0, 3000);
            defer test_between_swaps = null;

            for ([_]bool{ true, false }) |between| {
                io.scrollViewport(.{ .bottom = {} });
                ref.t.scrollViewport(.{ .bottom = {} });
                const ready, const digest = try owner.resizeAndEncode(40, if (between) 12 else 10);
                defer alloc.free(ready);
                try ref.resize(40, if (between) 12 else 10);

                // The READY terminal draws and reports while the history
                // reflows; it holds the newest rows only.
                test_between_swaps = if (between) &struct {
                    fn hook(t: *Termio) void {
                        TestRowNumber.above(t, 3).scroll(t);
                    }
                }.hook else &struct {
                    fn hook(t: *Termio) void {
                        test_between_swaps_row = .above(t, 3);
                    }
                }.hook;
                try testing.expectEqual(
                    LocalHistoryResult.restored,
                    try io.restoreSnapshotLocalHistory(ready, digest),
                );
                if (!between) test_between_swaps_row.scroll(io);
                ref.t.scrollViewport(.{ .delta = -3 });
                try testExpectSameViewport(io, &ref.t);
            }
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: a scroll by a row number read before a READY keeps its row while the history arrives" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            var ref: TestReference = undefined;
            try ref.init(io, &owner);
            defer ref.deinit();
            try testFeedLinesAll(io, &owner, &ref, 0, 3000);
            var line: usize = 3000;

            // When the host scrolls: before any history, in the middle of it,
            // or once it is in.
            for ([_]isize{ -500, 0 }) |place| for (0..3) |when| {
                io.scrollViewport(.{ .bottom = {} });
                ref.t.scrollViewport(.{ .bottom = {} });
                io.scrollViewport(.{ .delta = place });
                ref.t.scrollViewport(.{ .delta = place });
                const held: TestRowNumber = .above(io, 30);
                ref.t.scrollViewport(.{ .delta = -30 });

                const ready = try owner.encodeReady(.ground);
                defer alloc.free(ready);
                const history = try owner.encodeHistory();
                defer alloc.free(history);
                try io.restoreSnapshot(ready, .ready);
                if (when == 0) held.scroll(io);
                var rest = history;
                while (rest.len > 0) {
                    const n = @min(rest.len, 4093);
                    try io.restoreSnapshot(rest[0..n], .history);
                    if (when == 1 and rest.len == history.len) held.scroll(io);
                    rest = rest[n..];
                    try testFeedLinesAll(io, &owner, &ref, line, 2);
                    line += 2;
                }
                try testing.expect(io.snapshot_restore == null);
                try testing.expect(io.arriving == null);
                if (when == 2) held.scroll(io);
                try testExpectSamePrimary(io, &owner);
                try testExpectSameViewport(io, &ref.t);
            };
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: a scroll by a row number to the first row of a READY stays there while the history arrives" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            try testFeedLines(io, &owner, 0, 3000);

            const ready = try owner.encodeReady(.ground);
            defer alloc.free(ready);
            const history = try owner.encodeHistory();
            defer alloc.free(history);
            try io.restoreSnapshot(ready, .ready);
            const bar = io.terminal.screens.get(.primary).?.pages.scrollbar();
            try testing.expect(bar.total > bar.len);
            (TestRowNumber{ .row = 0, .dropped = bar.dropped }).scroll(io);
            const first = try testViewportText(&io.terminal);
            defer alloc.free(first);

            try io.restoreSnapshot(history, .history);
            const after = try testViewportText(&io.terminal);
            defer alloc.free(after);
            try testing.expectEqualStrings(first, after);
            try testing.expect(io.terminal.screens.get(.primary).?.pages.scrollbar().offset > 0);
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: a scroll by a row number read before a local history mismatch waits for the next READY" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            try testing.expect(io.setGrid(40, 10, 1));
            var owner: TestOwner = undefined;
            try owner.init(io, 40, 10, null);
            defer owner.deinit();
            var ref: TestReference = undefined;
            try ref.init(io, &owner);
            defer ref.deinit();
            try testFeedLinesAll(io, &owner, &ref, 0, 3000);

            // When the host scrolls: after the mismatch, after the next
            // READY, or once the history is in.
            for (0..3) |when| {
                io.scrollViewport(.{ .bottom = {} });
                ref.t.scrollViewport(.{ .bottom = {} });
                io.scrollViewport(.{ .delta = -500 });
                ref.t.scrollViewport(.{ .delta = -500 });
                const held: TestRowNumber = .above(io, 30);
                ref.t.scrollViewport(.{ .delta = -30 });

                owner.stream.nextSlice("a frame the viewer never got\r\n");
                ref.stream.nextSlice("a frame the viewer never got\r\n");
                const rows: u16 = if (when % 2 == 0) 12 else 10;
                const ready, const digest = try owner.resizeAndEncode(40, rows);
                defer alloc.free(ready);
                try ref.resize(40, rows);
                try testing.expectEqual(
                    LocalHistoryResult.mismatch,
                    try io.restoreSnapshotLocalHistory(ready, digest),
                );
                if (when == 0) held.scroll(io);

                const full = try owner.encodeReady(.ground);
                defer alloc.free(full);
                const history = try owner.encodeHistory();
                defer alloc.free(history);
                try io.restoreSnapshot(full, .ready);
                if (when == 1) held.scroll(io);
                try io.restoreSnapshot(history, .history);
                if (when == 2) held.scroll(io);

                try testExpectSamePrimary(io, &owner);
                try testExpectSameViewport(io, &ref.t);
            }
        }
    }.run;
    try testManualTermio(true, body);
}

test "manual: moves made during a local history restore replay in order, prompt jumps included" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const Moves = [_]terminalpkg.Terminal.ScrollViewport{
        .{ .delta = -10 },
        .{ .delta_prompt = -1 },
        .{ .delta = 3 },
        .{ .delta_prompt = -1 },
        .{ .delta_prompt = -1 },
    };

    // Two terminals with the same prompts in their history: one gets the
    // moves directly, the other through PendingScroll.
    var direct = try terminalpkg.Terminal.init(testing.io, alloc, .{ .cols = 20, .rows = 5 });
    defer direct.deinit(alloc);
    var replayed = try terminalpkg.Terminal.init(testing.io, alloc, .{ .cols = 20, .rows = 5 });
    defer replayed.deinit(alloc);
    for ([_]*terminalpkg.Terminal{ &direct, &replayed }) |t| {
        for (0..40) |i| {
            if (i % 8 == 0) {
                try t.semanticPrompt(.init(.prompt_start));
                try t.printString("$ cmd");
                try t.semanticPrompt(.init(.end_prompt_start_input));
            } else try t.printString("output");
            t.carriageReturn();
            try t.linefeed();
        }
    }

    var pending: PendingScroll = .{};
    for (Moves) |move| {
        direct.scrollViewport(move);
        pending.add(move);
    }
    pending.apply(&replayed);

    const want = direct.screens.active.pages.scrollbar();
    const got = replayed.screens.active.pages.scrollbar();
    try testing.expectEqual(want.offset, got.offset);
}

test "manual: snapshot history scan skips records of unknown tags" {
    const testing = std.testing;
    const Tag = terminalpkg.snapshot.record.Tag;
    const header = struct {
        fn of(tag: u16, payload_len: u32) [10]u8 {
            var h: [10]u8 = @splat(0);
            std.mem.writeInt(u16, h[0..2], tag, .little);
            std.mem.writeInt(u32, h[2..6], payload_len, .little);
            return h;
        }
    }.of;
    const page = header(@backingInt(Tag.page), 0);
    const unknown = header(0x4000, 0);
    const placements = header(@backingInt(Tag.kitty_image_page_placements), 0);

    // A PAGE and then a record a newer sender added: what follows the PAGE
    // (its Kitty placements or not) is still unknown, so the PAGE waits.
    const waiting = page ++ unknown;
    const r1 = try completeSnapshotRecords(&waiting, null);
    try testing.expectEqual(@as(usize, 0), r1.bytes);

    // Its placements arrive after the unknown record: one step takes the
    // PAGE, the unknown record and the placements.
    const complete = page ++ unknown ++ placements;
    const r2 = try completeSnapshotRecords(&complete, null);
    try testing.expectEqual(complete.len, r2.bytes);

    // Unknown records do not count toward the records one step reads.
    const many = unknown ++ unknown ++ unknown ++ unknown ++ page ++ placements;
    const r3 = try completeSnapshotRecords(&many, null);
    try testing.expectEqual(many.len, r3.bytes);
    try testing.expectEqual(@as(usize, 2), r3.count);
}

test "manual: snapshot history refuses malformed and oversized records" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try io.encodeSnapshot(&out.writer, .ready);

            // A record header that claims a 4 GiB payload is refused at
            // once instead of buffering toward it.
            try io.restoreSnapshot(out.written(), .ready);
            try testing.expect(io.snapshot_restore != null);
            const huge = [_]u8{ 4, 0, 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0 };
            try testing.expectError(
                error.SnapshotRecordTooLarge,
                io.restoreSnapshot(&huge, .history),
            );
            try testing.expect(io.snapshot_restore == null);

            // Complete records whose payloads are too short for their
            // contents: malformed, not "still arriving".
            try io.restoreSnapshot(out.written(), .ready);
            const short: [30]u8 = std.simd.repeat(30, [_]u8{ 4, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            if (io.restoreSnapshot(&short, .history)) |_| {
                return error.TestExpectedError;
            } else |_| {}
            try testing.expect(io.snapshot_restore == null);
        }
    }.run;

    try testManualTermio(true, body);
}

test "manual: processOutput parses output and routes replies by mode" {
    const body = struct {
        fn run(io: *Termio, sink: *TestSink, mirror: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            io.processOutput("hello\x1b[c");
            const str = try io.terminal.plainString(alloc);
            defer alloc.free(str);
            try testing.expectEqualStrings("hello", str);

            // Parser replies never run on the calling thread. MANUAL
            // queues the DA reply for the termio thread; a mirror drops it.
            try sink.expect("");
            try testing.expectEqual(
                @as(usize, if (mirror) 0 else 1),
                testDrainMailbox(&io.mailbox),
            );
        }
    }.run;

    try testManualTermio(false, body);
    try testManualTermio(true, body);
}

test "manual: Kitty graphics load in-band data only" {
    const body = struct {
        fn run(io: *Termio, _: *TestSink, _: bool) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            // A file that a t=t load would read and then unlink.
            var tmp_dir = testing.tmpDir(.{});
            defer tmp_dir.cleanup();
            const name = "tty-graphics-protocol-image.data";
            try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = name, .data = "\x00\x00\x00" });
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = path_buf[0..try tmp_dir.dir.realPathFile(testing.io, name, &path_buf)];

            try expectRejected(io, path);

            // A config change keeps the manual limits.
            var td = io.manualThreadData();
            var config: configpkg.Config = try .default(alloc);
            defer config.deinit();
            var derived: DerivedConfig = try .init(alloc, &config);
            try io.changeConfig(&td, &derived);
            try expectRejected(io, path);

            // The file was neither read away nor unlinked.
            try tmp_dir.dir.access(testing.io, path, .{});
        }

        fn expectRejected(io: *Termio, path: []const u8) !void {
            const testing = std.testing;
            const alloc = testing.allocator;

            var b64: [std.fs.max_path_bytes * 2]u8 = undefined;
            const shm_name = "/ghostty-next-manual-test";
            const inputs = [_]struct { medium: []const u8, data: []const u8 }{
                .{ .medium = "t", .data = path },
                .{ .medium = "f", .data = path },
                .{ .medium = "s", .data = shm_name },
            };
            for (inputs) |input| {
                const cmd_str = try std.fmt.allocPrint(
                    alloc,
                    "a=t,t={s},f=24,s=1,v=1,i=5;{s}",
                    .{ input.medium, std.base64.standard.Encoder.encode(&b64, input.data) },
                );
                defer alloc.free(cmd_str);
                var cmd = try terminalpkg.kitty.graphics.CommandParser.parseString(alloc, cmd_str);
                defer cmd.deinit(alloc);
                const resp = io.terminal.kittyGraphics(global.io(), alloc, &cmd) orelse
                    return error.TestExpectedResponse;
                try testing.expect(!resp.ok());
            }
        }
    }.run;

    try testManualTermio(false, body);
}
