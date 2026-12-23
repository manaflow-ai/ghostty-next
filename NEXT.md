# ghostty-next

ghostty-next is the Ghostty fork that the cmux iOS app embeds. The iOS app
shows remote terminals only: a cmux-tui session host on a Mac, Mac mini or
Cloud VM owns the PTY and the canonical grid. The app renders, encodes input
and sends it back. The design is in the cmux repository,
`plans/cmux-next/ghostty-next.md`.

The desktop cmux app keeps using `manaflow-ai/ghostty`. The two forks do not
share branches.

## Base

`main` = upstream `ghostty-org/ghostty` `main` merged up to the commit in
`next/UPSTREAM_BASE`, plus the patch stack below. Every patch is one
self-describing commit. To move the base, merge upstream `main` into a sync
branch (`sync/upstream-<date>`), update `next/UPSTREAM_BASE` in the same
branch, and land it with a pull request; CI then publishes a new
GhosttyNextKit. Do not rebase `main`: cmux pins `main` commits (the
`ghostty-next` gitlink in cmux and the commits of published GhosttyNextKit
releases), and a pinned commit must stay an ancestor of `main` or
`git submodule update` breaks for every checkout. When the stack needs a
clean replay, rebase it on a side branch and record the old tip as an
ancestor with `git merge -s ours <old main>` before it lands. Never merge
`manaflow-ai/ghostty` into this repo; port a patch from it as a new commit
that names the source commit.

Never push to, or open a pull request against, `ghostty-org/ghostty`. In a
local clone, keep the upstream remote fetch-only:
`git remote set-url --push upstream DISABLED-never-push-upstream`.

## Patch stack

| Commit subject | Why |
| --- | --- |
| build: restore iOS slices in GhosttyKit.xcframework | Upstream stopped building the full library for iOS (7a171895dd); this repo needs it. |
| build: add the ios xcframework target | `-Dxcframework-target=ios`: iOS device, iOS simulator and a native macOS slice for host tests. |
| ci: ghostty-next GhosttyKit pipeline | Replaces the upstream workflows with `next-xcframework.yml`. |
| build: enable blocks when translating Apple SDK headers | iOS 26.5 SDK CoreGraphics headers use blocks. |
| ci: zero archive dates and add a link smoke | `ZERO_AR_DATE=1`; `next/smoke.sh` links every slice and runs macOS (and the simulator when one is given). |
| termio: add the manual backend | Remote IO: no PTY, no subprocess, no read thread. Output comes in through `Termio.processOutput`; writes, focus reports and resizes run on the caller thread. Ported from manaflow-ai/ghostty d631f36cea and 22fa801f88. |
| termio: suppress replies for mirror renderers | Remote IO: the session host answers terminal queries, so a mirror drops parser replies (DA, DSR, CPR, XTVERSION, mode reports, OSC color queries, Kitty graphics and clipboard replies, title and clipboard reads) and size, color scheme and visibility reports. Ported from manaflow-ai/ghostty 581dbf264f. |
| embedded: expose manual and manual-mirror surface IO | Remote IO C API, same names and values as manaflow-ai/ghostty: `ghostty_surface_io_mode_e`, `ghostty_surface_config_s.io_mode`/`io_write_cb`/`io_write_userdata`, `ghostty_io_write_cb`, `ghostty_surface_process_output`. Threading and resize semantics are documented in `ghostty.h`. |
| embedded: add committed text input | `ghostty_surface_text_input`: typed text and IME commits without paste semantics (no bracketed paste, LF to CR), as the iOS app sends them. Ported from manaflow-ai/ghostty 22fa801f88. |
| ci: run the remote IO unit tests | `next-xcframework.yml` runs `zig build test` with filters for the patch tests before the GhosttyKit build. |
| termio: manual backends load only in-band Kitty graphics | Remote output names files, temporary files and shared memory on another machine. Loading them would read or unlink local files and leak which paths exist, so a manual backend uses the direct-only limits at init and on config change. |
| remote IO: leave clear_screen and reset of a mirror to its owner | In MANUAL_MIRROR the clear_screen and reset binding actions return false (not performed) and leave the grid to the owning terminal core. In MANUAL, clear_screen runs on the caller thread so its form feed stays in order with user input. |
| termio: deliver Kitty clipboard writes to mirrors without the reply | OSC 5522 writes now behave like OSC 52 in MANUAL_MIRROR: the surface applies the write, and a `reply` flag on the request suppresses the status packet. `isReplyRequest` is exhaustive. |
| embedded: tighten manual surface input and output | `process_output` is a no-op for exec surfaces and parses in 64 KiB slices with one terminal lock hold each. New surfaces do not inherit a manual surface working directory. A mirror sends only an explicit `initial_input`, not the global `input` config. `text_input` turns CRLF into one CR. |
| ghostty.h: manual IO threading contract | Every surface call except `process_output` on the main thread, `process_output` on one serial queue, no synchronous wait on that queue from main or `io_write_cb`, `process_output` stopped before `ghostty_surface_free`. Lists which thread calls `io_write_cb` for each kind of write. |
| test: manual IO byte corpus and queueMessage tests | Feeds every query class through `Stream.nextSlice` with suppression on and off, and drives `Termio.queueMessage` on a manual backend (locked and unlocked writes, `write_alloc` free, LNM, focus with mode 1004, resize, `processOutput`, Kitty limits). The none runtime gets a no-op `wakeup` so the tests can use a real app mailbox. |

Differences from manaflow-ai/ghostty in the remote IO mode: MANUAL_MIRROR
sends user focus reports (mode 1004) to `io_write_cb`; the desktop fork
drops them. `io_write_cb` gets user input synchronously on the caller
thread. New tab and split surfaces do not inherit the IO fields.
| build: name the ios xcframework and module GhosttyNextKit | Avoids a module collision with the desktop GhosttyKit in shared workspaces; flavor `ios-v2`; the smoke test also compiles `import GhosttyNextKit` in Swift. |
| test: iOS simulator render smoke that requires non-black pixels | `next/ios-render-smoke.sh` (build host, `nx-remote --sim`): one MANUAL_MIRROR surface, 24-bit red fill through `process_output`; requires the renderer layer at the view's size, red pixels in its IOSurface, and a screenshot at least 20% red. |
| renderer: size the iOS layer from ghostty_surface_set_size | On iOS the IOSurfaceLayer is a sublayer of the embedder's view and kept zero bounds, so every frame was skipped (black screen). `set_size` and `set_content_scale` now size it (top-left, points = pixels / scale) on the main thread. |
| formatter: replay the cursor relative to origin margins | libghostty-vt VT replay (cmux-tui session host): the screen cursor CUP is emitted relative to the emitted origin margins and saturates at them instead of using DECSC/DECRC, so replay never overwrites the saved cursor. Upstream already emits the cursor after terminal state (997a2aff2a). Ported from manaflow-ai/ghostty 5543a00ff..533c27ae1c (9e49174be, d6fdb42e1, 6fd6762a9, b1d0adddd, 28b6fc6f4, 2bba4149b, e57ffa985, 9ddb1ab57). |
| formatter: keep trailing and styled blank rows in VT replay | libghostty-vt VT replay: when the cursor is replayed, trailing blank rows are kept (all row breaks but the final one, which is carried to the next page) so the replay target does not scroll; fully styled blank rows are content for styled output; blank cells after a styled cell close the style first. Ported from manaflow-ai/ghostty a3e9304c5d, 3429f20e9f, 9961d09be3, 9d8d40319, 2439e8e7c and 51c8da0ced. |
| test: OSC dynamic color resets follow later C API defaults | Regression test from manaflow-ai/ghostty d6f611a30: after OSC 110/111/112 resets, the terminal and the render state follow C API default changes. The fix itself is upstream (7cd2f65f5); only the test is ported. |
| lib-vt: expose the effective cursor visual state | `GHOSTTY_TERMINAL_DATA_CURSOR_VISUAL_STYLE` (43, `GhosttyTerminalCursorStyle`) and `GHOSTTY_TERMINAL_DATA_CURSOR_BLINKING` (44, `bool`) on the terminal, appended after upstream values. Ported from manaflow-ai/ghostty 9a614e570. |
| lib-vt: expose cursor semantic activity | `GHOSTTY_TERMINAL_DATA_CURSOR_ACTIVITY` (45, `uint64_t`): an opaque token that advances on DECSCUSR, DEC mode 12, alternate screen dispatches, full reset and configured cursor-default changes, so a replay producer sees cursor changes that leave the visual unchanged. Ported from manaflow-ai/ghostty 71ed4f8f6. |
| lib-vt: bounded Kitty graphics state for replay producers | Per-screen image and placement count limits (`GHOSTTY_TERMINAL_OPT/DATA_KITTY_IMAGE_COUNT_LIMIT` 44/46, `..._KITTY_PLACEMENT_COUNT_LIMIT` 45/47), the storage dirty flag (`GHOSTTY_KITTY_GRAPHICS_DATA_DIRTY` 3, `ghostty_kitty_graphics_set` with `GHOSTTY_KITTY_GRAPHICS_OPTION_DIRTY` 0), image enumeration (`ghostty_kitty_graphics_image_iterator_new/_free`, `ghostty_kitty_graphics_image_next`), number aliases (`ghostty_kitty_graphics_image_by_number`, `ghostty_kitty_graphics_image_set_number`) and `GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_IS_INTERNAL` (13). Count eviction reuses upstream byte-limit eviction (allocation-free). API-bearing part of manaflow-ai/ghostty b7feeea5c; its eviction, pin and loader hardening is superseded by upstream. |
| lib-vt: expose Kitty replay image ID cursors | `GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_ID_CURSORS` (46, `GhosttyTerminalKittyImageIdCursors*`) and `GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_ID_CURSORS` (48, `GhosttyTerminalKittyImageIdCursorState`): the implicit image-ID cursor of both screens, with the replay cursor of an in-flight chunked implicit upload. Upstream allocates numbered images at the lowest free ID, so only implicit transmissions use the cursor. Ported from manaflow-ai/ghostty a6d4bd584. |
| ci: run the libghostty-vt patch tests | The "Patch unit tests" step also runs `zig build test-lib-vt` with filters for the VT replay formatter, terminal C API and Kitty graphics patch tests. |
| embedded: lock the terminal grid with ghostty_surface_set_grid | The session host owns the grid. `set_grid(cols, rows, generation)` locks it, independent of the view's pixel size; `set_size` then sets only pixels and `ghostty_surface_size` still reports what would fit. The grid is drawn top-left: padding in a larger view, cropped in a smaller one. A MANUAL_MIRROR terminal never reflows (`Terminal.Resize.reflow`). Older generations are refused; `ghostty_surface_grid` returns the grid, the lock and its generation. |
| embedded: restore and encode GHOSTSNP snapshots | `ghostty_surface_restore_snapshot(surface, bytes, len, phase)`: READY swaps in a decoded terminal under the terminal lock (screen generations advance so old pins are stale; the parser resets and replays the snapshot's continuation); HISTORY prepends pages from bytes cut anywhere. `ghostty_surface_encode_snapshot` writes READY, HISTORY or COMPLETE for the phone side of fidelity checks, and `ghostty_surface_snapshot_version` reports the format version. Manual backends track the stream continuation (up to 1 MiB). No replies are emitted. |
| termio: snapshot history refuses malformed records; restored mode 2026 gets its timeout | History bytes come from another machine. A record header claiming more than 64 MiB is refused, and running out of bytes while three complete records are buffered is a malformed record, not one still arriving, so a bad host cannot make the restore buffer without limit. A snapshot cut inside a synchronized update starts the same safety timer the parser starts for `?2026h`. |
| renderer: surface calls never block on a full renderer mailbox | The renderer mailbox was a 64-slot queue whose producers waited when it was full, so `set_size`, `set_focus`, `set_occlusion`, config and font changes on the main thread, and output parsing, waited for a renderer stuck on the GPU. Waiting pushes now spill into an ordered overflow list; latest-wins state messages (size, focus, visibility, cursor blink, display id, presentation health) replace their older copy. `ghostty.h` documents the remaining lock holds. |
| renderer: GPU completions never wait for the app mailbox | `frameCompleted` pushed the renderer health change to the app mailbox with `.forever` before releasing the frame. With the app mailbox full, the completion thread waited for the main thread, which could be in a synchronous draw waiting for that frame. The push is now `.instant`, and the health value is stored only when queued, so a dropped change is sent with the next frame. From the same fix in manaflow-ai/ghostty 90bbff12ad. |
| font: 72 DPI on iOS | `font.face.default_dpi` was 72 only on macOS, so iOS glyphs and padding were 96/72 (1.33x) too large. Apple platforms use 72 points per inch; the content scale gives the pixel density. Ported from manaflow-ai/ghostty 90bbff12ad. |
| renderer: detach the iOS IOSurfaceLayer before freeing the renderer | On iOS the IOSurfaceLayer is a sublayer of the embedder's view and keeps raw pointers to the renderer in its ivars. Renderer deinit now first clears the callback, the contents and the sublayer link on the main queue, only while they still name this renderer, so a later Core Animation pass cannot call freed memory. Ported from manaflow-ai/ghostty adee7043fc and dd726a9a60. |
| renderer: bounded wait when hiding releases the swap chain | `setVisible(false)` released the swap chain on every platform and waited without bound for frames in flight. iOS holds back GPU completions while the app moves to the background, so the render thread (and every waiter on its draw lock) could hang. Hiding now waits at most 100 ms; on timeout the swap chain is kept and released at the next hide or at teardown. |
| test: simulator smoke for set_grid, snapshot restore, 72 DPI and occlusion | `next/ios-render-smoke.sh` runs the app once per check, with output calls on a serial queue: `fill` (red fill, cells at 72 DPI, red again after an occlusion cycle), `grid` (a grid larger than the view crops; a 10x5 grid is red inside its area only; a stale generation is refused), `snapshot` (encode READY and HISTORY, clear, restore: red again). |
| build: flavor ios-v4 | First release with `ghostty_surface_set_grid`, `ghostty_surface_restore_snapshot`, `ghostty_surface_encode_snapshot`, the non-blocking renderer mailbox and the iOS renderer ports. |
| termio: the surface's scrollback limits hold across snapshot restores | A restored terminal took the session host's scrollback limits from the snapshot, so a phone that restores READY only had to re-encode its own state to trim history, dropping scrollback and on-screen Kitty images. A manual backend now applies its config's `scrollback-limit-bytes` and `scrollback-limit-lines` to every restored terminal (HISTORY pages beyond them are dropped from the oldest end) and, through `ghostty_surface_update_config`, to the live terminal (oldest complete pages freed, never the screen or its images). No new C API: the existing config key holds across restores because the restore reads it from the surface config. Exec surfaces keep upstream behavior (limits apply to new surfaces only). |
| test: render smoke restores under a surface scrollback limit | The `snapshot` check sets `scrollback-limit-bytes = 65536` on the surface with `ghostty_surface_update_config` before it restores READY and HISTORY (about 380 KB of history); the restore succeeds and the red fill is back. |
| build: flavor ios-v5 | First release where restored terminals keep the surface's scrollback limits. |
| ci: release labels are never reused and docs-only pushes do not publish | `next/release_plan.py` + tests; plan job gates build and publish (coordinator decision 2026-10-03). |
| lib-vt: Kitty cell offsets do not shrink c/r placements | In libghostty-vt a placement sized by columns/rows keeps its full cell size; X/Y offsets only move it (the size the cmux-tui session host renders, as manaflow-ai/ghostty does). The Ghostty app keeps upstream c5a3c7e2e, where offsets move the near edge inward. |
| lib-vt: report associated text produced by a consumed Alt | libghostty-vt Kitty key encoding keeps the associated text when Alt was consumed to produce it (an Option-generated character), as manaflow-ai/ghostty does. The Ghostty app keeps upstream behavior. Ported from manaflow-ai/ghostty 14d4d041b8 and 7e091b0efb. |
| lib-vt: word selection endpoints stay on wide glyph leads | `ghostty_terminal_select_word` moves an endpoint off a wide-character spacer onto its glyph lead: a word that begins with a wrapped wide glyph starts on the next row, and a word that ends with a wide glyph ends on its lead, as manaflow-ai/ghostty reports them. `Screen.selectWord` (upstream a3e80a685, used by the app) is unchanged. |
| test: VT replay restores pending wrap under origin mode | Regression test: with DECOM and margins, the formatter alone restores the cursor cell and the pending wrap. A consumer must not reprint the cursor cell again. |
| ci: run the round-2 libghostty-vt patch tests | Filters for the cell-offset sizing, consumed-Alt text, word-selection and pending-wrap tests, in both the app (`zig build test`) and libghostty-vt (`zig build test-lib-vt`) runs, so both artifacts are proven. |
| formatter: lib-vt returns from tabstops with a carriage return | Tabstop serialization moves only the column (CHA), so libghostty-vt ends it with CR instead of CUP home. A consumer that writes a selection after its own earlier rows (the cmux-tui segmented replay) no longer has the following rows moved to the top of the screen. The Ghostty app keeps upstream e523cf810. |
| termio: manual surfaces do not assume the shell redraws the prompt | MANUAL and MANUAL_MIRROR terminals start with `shell_redraws_prompt = false`, matching libghostty-vt embedder terminals (see "Behavior that differs from upstream"). EXEC surfaces are unchanged. |
| termio: manual surfaces keep the raw OSC 7 URL | MANUAL and MANUAL_MIRROR store the OSC 7 URL as libghostty-vt does, with no local-host check, and decode the path on read (see "Behavior that differs from upstream"). EXEC is unchanged. |
| Add config load string C API | `ghostty_config_load_string(config, bytes, len, path)`: config lines from memory; `path` names them in diagnostics and resolves relative paths. The cmux-next Mac app loads theme, keybind and padding lines with it. Cherry-picked from manaflow-ai/ghostty f7880c4731. |
| config: c_get returns window-padding-x/-y as ghostty_config_window_padding_s | `ghostty_config_get` fills `{top_left, bottom_right}` points for the padding keys. Cherry-picked from manaflow-ai/ghostty b1a49b6015. |
| embedded: report performed font binding actions to the embedder | `ghostty_surface_set_font_size_action_callback`: one-shot per-surface callback on the GUI thread after increase, decrease, reset or set font size, with previous and current points and adjusted flags (per-tab zoom records). Ported from manaflow-ai/ghostty bc1d15f1b9. |
| embedded: ghostty_surface_grid_metrics | Grid, canonical cursor cell, cell size and padding in points. With a host-locked grid (`set_grid`) the metrics describe the locked grid; an unlocked grid refuses a resize in flight. Ported from manaflow-ai/ghostty aeed68c443; the canonical-cell helper is private to the embedded apprt, so libghostty-vt is unchanged. |
| embedded: bounded selection copy and clear selection | `ghostty_surface_copy_selection_to_clipboard_bounded` (plain text required, HTML only when it fits, selection kept) and `ghostty_surface_clear_selection`. Adapted from manaflow-ai/ghostty 7a5d08b7c3. |
| embedded: keyboard copy mode on upstream selections | `ghostty_surface_select_viewport_cell` (one-cell selection = copy cursor, wide glyphs resolve to the lead), `ghostty_surface_selection_end` (moving end in viewport rows, also above or below it) and `ghostty_surface_select_lines` (widen to whole rows). Movement is upstream `adjust_selection`; scrolling and prompt jumps are upstream binding actions. Replaces the desktop fork's keyboard copy API (about 2,800 lines in `Screen`/`Selection`); this one adds about 160 lines outside the terminal core, so libghostty-vt is unchanged. |
| build: flavor apple-v6 with a universal macOS slice | The `ios` xcframework target ships `macos-arm64_x86_64` (upstream's macOS universal library) instead of the host-native macOS arm64 slice. The cmux-next Mac app ships for Apple silicon and Intel and links this GhosttyNextKit (coordinator decision 2026-10-04). The smoke links both macOS architectures. |
| terminal: OSC 133 prompts start on their own logical line | An OSC 133;A or 133;P primary prompt that arrives after a padded partial line (zsh PROMPT_SP) starts a new logical line and drops the padding that forced a wrap, so the prompt stays at column 0 across a resize; a continuation prompt keeps its soft wrap. Parser behavior, so the cmux-tui session host (libghostty-vt) and every viewer get it from one port. Cherry-picked from manaflow-ai/ghostty 315d78b99b, e1b8bf5f47, f1906ae5a6, 1975783f42, 33620abfb1, c318e78253 (coordinator decision 2026-10-04). Not ported: 2d6e944e31 (stale prompt marks; the print path it patches was rewritten upstream) and 431f5fea06 (clear_screen order; a binding on EXEC surfaces, and mirrors leave clear_screen to the owner). |
| input: iOS native keycodes are USB HID usages | On iOS `ghostty_input_key_s.keycode` is the USB HID keyboard usage (`UIKeyboardHIDUsage`, what `UIKey.keyCode` reports) instead of a Mac virtual keycode, so the iOS app passes hardware keys through without a table. Consumer-page entries get no iOS native code. macOS, Windows and Linux are unchanged. `keycodes.entriesFor(os)` makes the per-platform tables testable on one host. Requested by the iOS keyboard lead (2026-10-04). |
| config: key list, key sources and loaded files | `ghostty_config_key_count`/`ghostty_config_key_name` (every key of the linked libghostty), `ghostty_config_key_source` (file and 1-based line of a key's last assignment, `ghostty_config_source_s`) and `ghostty_config_loaded_file_count`/`ghostty_config_loaded_file` (config files, includes and theme files read). Replay steps carry the location of each argument (`Replay.Step.location`), so sources survive clone, theme load and light/dark replays, and replayed diagnostics keep their file and line. The cmux-next Mac app shows each Ghostty key with its source and watches the loaded files (cmux R92, plans/cmux-next/ghostty-config.md). |
| lib-vt: deferred OSC 52 clipboard reads | The clipboard_read callback may answer `GHOSTTY_CLIPBOARD_READ_RESULT_DEFERRED` (5); the embedder later calls `ghostty_terminal_clipboard_read_complete(terminal, token, reply)`, which writes the reply with the request's selector and terminator (empty for anything but success, also a timeout). `GhosttyClipboardRead.token` is appended to the sized struct. A token completes once, at most 16 reads wait per terminal, pending reads are freed with the terminal; Kitty OSC 5522 reads cannot be deferred (EPERM). The cmux-tui session host asks the user on the viewer Mac before it answers (cmux R92 bug 1). |
| embedded + lib-vt: snapshot restore that keeps the local reflowed history | After a host resize a MANUAL_MIRROR no longer needs the history again. The host resizes (`ghostty_terminal_resize`), encodes READY and calls `ghostty_terminal_history_digest` (version 2: H = rows above the active area, and SHA-256 of the 64 history rows directly above the seam, the newest rows that READY carries in its first page; codepoints, graphemes, width markers, wrap flags; no styles; H not hashed) with nothing in between. The mirror calls `ghostty_surface_restore_snapshot_local_history(surface, ready, len, rows, digest, 32)`: it swaps in READY under the terminal lock, then without the lock reflows its old (now private) terminal with the same `Terminal.resize` (READY's prompt redraw and wraparound) and compares at the READY's seam (equal digests and equal row counts, or fewer local rows because the mirror's own smaller limit cut its history: `PageList.history_truncated` and `PageList.historyAtLimit` before or after the reflow); on a match (0) it copies its older history above the history of a second READY decode, still without the lock (`PageList.prependHistoryFrom`: page copies newest first into the new pool, stopping at the local limits), and swaps that in under the lock unless `live_epoch` (clear, reset, resize, set_grid, jump to prompt) or the live screen state changed (a scroll is kept, not a change: see the viewport row). The lock is held only for the two swaps (100k lines, 166k rows: before about 35 ms of reflow and copy under the lock in a release build, now under 1 ms). A mismatch (1) keeps READY without the older history and the caller requests a new READY + HISTORY (or COMPLETE) snapshot; an error (-1) only abandons an in-progress HISTORY restore. `ghostty_surface_history_digest` reports a surface's digest. Both sides keep `resize_pull_scrollback` true. |
| lib-vt + embedded: Kitty image replay after a snapshot | GHOSTSNP v1 carries no images. `ghostty_terminal_kitty_replay_encode(terminal, max_image_bytes, writer, stats)` writes a quiet (q=2) Kitty APC stream: a reset per screen (clear images, placements and upload; owner's implicit ID cursor), every owner image oldest first (pixels for the images that showing placements use, as zlib o=z RGB/RGBA in 4096-byte chunks, newest first under a cap on decoded bytes; metadata only for the rest, so IDs stay equal), then the placements that show on the primary active area and the alternate screen with the same IDs, numbers, z, offsets, source rects and sizes. The viewer applies it ONLY with `ghostty_terminal_kitty_replay_apply` (lib-vt) or `ghostty_surface_apply_kitty_replay` (MANUAL surfaces, output lane, under the lock): a trusted parser per command, only a=t (inline), a=p and the reset, no replies, the VT parser and a restored continuation untouched. The private keys (E screen, J number, B/L position, R reset, M metadata) are ignored in program output. `ghostty_terminal_kitty_image_generation` changes on any image or placement change (process-local values). A local-history match moves the old terminal's images and reflowed placements into the restored terminal; a mismatch drops them. Resend rule in ghostty.h: always after a plain READY or a MISMATCH when the owner has images; after a match only when the viewer's Kitty limits are smaller. |
| renderer: a texture marked for unload comes back with its image | `prepImage` returned early on an equal image generation even when an earlier update had marked the entry for unload, so the next upload freed the texture of an image that is placed again. A local-history restore does this: its first swap shows the READY terminal without images, its second swap brings the moved images back with their generations, and a renderer update between the swaps hid the image until it changed (cmux-next S3k dogfood). `Image.cancelUnload` takes the entry back. |
| renderer + embedded: no frame between the two local-history swaps | `renderer.State.hold_frames` (checked with synchronized output in `State.renderable()`) is set at the first swap of `restoreSnapshotLocalHistory` and cleared under the lock at the result (restored or mismatch, every path), followed by a full redraw. The renderer keeps its last frame meanwhile, so no frame shows the READY terminal without the local history and images. Frames are held only when such a frame would show less: the viewport is in the history (or a kept place waits) or a screen has Kitty images. At the bottom with no images the READY terminal is exactly the reflowed screen, so frames keep drawing while the old history reflows off the lock (a resize used to freeze the terminal for a whole-scrollback reflow at every owner grid step). The lock is still held only for the two swaps. Test: `manual: a local history restore at the bottom draws the READY terminal between the swaps`. |
| libghostty-vt: program status protocol (OSC 7501) | Dropped at the v1.4.0 merge: upstream 1.4.0 ships the protocol (bae2c3cdb, revision 0.4 in b7207b2ef, id checks in dcaf6984e), so the merge takes upstream's parser, handler and C API whole. `GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS` is upstream's 46 again (the fork had 47), and the support query now answers `?:states=...:kinds=...` as revision 0.4 says. The terminfo `Pst` capability (97f843dd9) stays. |
| renderer: minimum contrast uses the glass background | With a macOS glass style (`background-blur = macos-glass-regular` or `macos-glass-clear`) `updateFrame` zeroes the background uniform's alpha so the host paints it, and the Metal `cell_text` vertex shader premultiplied that to black before `minimum-contrast` ran: on a light theme dark text failed the check against black and was drawn white (invisible). `updateFrame` now sets a Metal-only `bools.host_paints_background` uniform where it zeroes the alpha, and the text shader treats `bg_color` as opaque for contrast and linear correction when it is set; the fill is still skipped. `bools` stays the last member of `Uniforms` (size 144) with the same field order in Zig and MSL; GLSL is unchanged (`@hasField` guards OpenGL). Ported from manaflow-ai/ghostty 2b3fdc58e (#269); this fork has no `macos-background-from-layer`. The next row extends the flag to `background-opacity = 0`. Covered by cmux-next `GhosttyGlassMinimumContrastTests`. |
| renderer: minimum contrast uses the background at background-opacity 0 | cmux-next draws a translucent window (`background-opacity` below 1, no glass) by giving its surfaces `background-opacity = 0` and painting the background itself, so the text shader again ran `minimum-contrast` against black and turned dark text white on a light theme (cmux-next cx-d07pp). `bools.host_paints_background` is now set whenever the background uniform's alpha is zero on macOS (glass, or an opacity that rounds to 0), not only for the glass styles. See "Behavior that differs from upstream". Covered by cmux-next `GhosttyGlassMinimumContrastTests`. |
| renderer + embedded: a host-sized macOS target holds its last frame while the view resizes | `ghostty_surface_set_host_sized(surface, true)` (macOS; default false): the Metal target follows the size of the last `ghostty_surface_set_size`, not the layer bounds (`Metal.surfaceSize`), the layer stops redrawing on a bounds change (`needsDisplayOnBoundsChange` false) and `setSurfaceCallback` checks frames against that size. While cmux-next holds a pane's size during a divider drag, no frame allocates or draws: the layer shows the last frame from its top-left corner (`contentsGravity`), clipped by the view, and new output still draws at the held size. Each new size draws at once on the renderer thread (`Thread.flags.resized`: not at the next display-link tick) with the cells rebuilt for that size (the reflow preview included; `Target.cells_fresh` records whether a frame's cells were built at its size). The display pass of the new size never draws on the main thread with the previous size's cells (that frame showed the old text at the new size and blocked main on the GPU per surface): `Metal.presentHostSized` presents the renderer thread's fresh frame at that size in the same Core Animation transaction, waiting for it on a futex at most 4 ms after the size was set (the renderer started when the size was set, so N surfaces build in parallel and main waits once), and otherwise keeps the last frame, which the late frame replaces at the next pass. The main thread draws only the first frame (nothing presented yet). A hidden surface's display pass draws nothing (it used to rebuild the released swap chain). `ghostty_surface_render_counters` reports `host_display_passes`, `host_present_calls`, `host_main_draws`, `host_fresh_presents` and `host_late_presents`. An embedder whose layer gets no display pass for a size change (cmux-next measured 0 display passes in a divider drag) calls `ghostty_surface_present_host_frame` from a run-loop observer ahead of Core Animation's commit: the same present, outside a display pass. iOS is unchanged (its target already follows `set_size`). |
| renderer + termio: a hidden surface's output does not wake its renderer per chunk | `renderer.State.output_wakes` is false while the renderer is hidden and its scrollback-compression timer is armed (or compression is off); `Termio.processOutputLocked` then skips its renderer wake (`output_wakes_skipped` counts them). That timer already rechecks the terminal every 250 ms while output changes it, and a hidden renderer draws nothing, so a busy hidden terminal (an agent's spinner) woke its renderer thread hundreds of times a second for no work; now about 4. Shown again, the `.visible` message rebuilds everything. Test: `manual: output does not wake a renderer that asked for no output wakes`. |
| renderer + embedded: a host-locked mirror draws a reflow preview while its grid does not fit the view | `ghostty_surface_set_reflow_preview(surface, true)` (default false): while the grid locked by `set_grid` differs from the grid that fits the view (`Size.grid()`), `updateFrame` draws `renderer/ReflowPreview.zig` instead of the live terminal. At most once per frame, and only when the fit grid changed or a second `RenderState` of the live terminal reports a change, it encodes READY of the live terminal under the terminal lock, copies the newest source pages that hold `rows * (ceil(new cols / old cols) + 1) + 64` history rows (`prependHistoryFrom` under a line limit set to exactly those pages), and runs `Terminal.resize` with reflow off the lock (prompt redraw off: the owner's shell redraws its prompt; `resize_pull_scrollback` copied from the live terminal). The live terminal never changes; when the owner's grid reaches the fit grid it is drawn again with the same rows, except prompt rows the owner cleared for the shell's redraw. The preview draws no selection, search highlights or images; mouse hit tests use the live grid. `ghostty_surface_drawn_grid` reports the grid the last frame drew (diagnostics). No preview on the alternate screen, with Kitty images on the screen, or with a scrolled viewport. cmux-next turns it on for the pane that owns the PTY size, so the text follows a divider drag on the same frame instead of after the owner's round trip. |
| renderer + embedded: theme colors blend on the GPU | Cells keep the source of each color (`renderer/ColorBlend.zig`): `CellText.color_ref` (its 2 spare bytes) and `CellBg.ref` name a palette entry, a default color (foreground, background, cursor) or a config color (cursor text, selection, search, bold); `direct` keeps a true color. The shaders draw `Uniforms.palette[ref]` (268 colors) with the cell's alpha. A config color change (`Termio.changeConfig` bumps `State.color_config_epoch`; the renderer's own `changeConfig` sets a flag) blends with the transition set by `ghostty_surface_set_color_transition` (seconds, curve samples, OKLab or sRGB; default instant): each frame mixes the table once on the CPU from the colors shown when the change came, and the cells are not rebuilt; `animationWake` asks for draw-only wakes until the blend ends. A change during a blend starts from the colors on screen. A program's colors (OSC 4/10/11/12) and true colors switch at once. `ghostty_surface_render_counters` reports frames, cell rebuilds and blend frames (diagnostics). cmux-next sets its color transition, so terminal text and backgrounds blend with the window on a theme change. |
| renderer + Surface: a color-only config change rebuilds no cells | Because cells keep color references, `Termio.changeConfig` no longer marks the palette dirty: the renderer copies the live palette into its color table on `State.color_config_epoch`. The renderer's `changeConfig` redoes the shaper and rebuilds the rows only when `DerivedConfig.cells_key` changes (fonts and shaping, cell alphas, padding, which config colors follow a cell, links); a color change that padding extension or a bold true color equal to the foreground reads still rebuilds. `Surface.setFontSize` sends no font grid when the config resolves to the grid the renderer has. `ghostty_surface_render_counters` adds frame updates and full rebuilds by cause (palette, config, font, other). |
| renderer + termio: a font change rebuilds the cells once | When only the drawn terminal changed (a snapshot restore swapped the live terminal, or the reflow preview started or ended) at the same grid, colors and font, `rebuildCells` keeps each row whose content key (`rowKey`: cells without their page-relative style id, styles, graphemes, selection, highlights, the cursor column) is unchanged. A restore marks the palette dirty only when its palette differs. Render counters add `full_swap` and `full_resize`. |
| renderer: the cell size follows the font grid only | `setScreenSize` keeps the cell size of the renderer's font grid; a resize that arrives before a new grid (a font size change) does not lay out the new grid with the old glyphs, so a font change is one full rebuild. |
| renderer: a cursor blink tick wakes nothing when the cursor cannot blink | `cursorTimerCallback` notified the renderer every 600 ms while focused, so a focused idle terminal ran a frame update and a draw per tick even with a hidden cursor (DECTCEM off, as agent TUIs keep it) or a steady one. It now notifies only when the last frame update's cursor blinks and is visible (`blinkTickDraws`; the renderer thread owns `terminal_state`). Test: `renderer thread: a blink tick draws only a visible blinking cursor`. |
| renderer: one early frame per refresh interval while the display link runs | With the link running (output arriving, a fast typist), a frame update waited for the next CVDisplayLink tick, so an echo's frame came on average half a refresh late (fork 1fb7d17 drew at once only the first frame after idle). Now the first update of each refresh interval draws at once and later ones wait for the tick (`Thread.flags.drawn_since_tick`, reset by each tick's draw): at most one early frame per interval. Test: `renderer thread: one early frame per refresh interval while the link runs`. |
| Surface + renderer + termio: a wheel scroll never waits for output parsing on the main thread | `scrollCallback` took the terminal lock on the main thread per wheel event, so while the output queue parsed a chunk under that lock a fling over a busy terminal blocked main (cmux sweep: 41 dropped frames in 40 wheel events, main 32 ms, macOS 27). Now it `tryLock`s; when the lock is busy and the renderer's last frame update saw a plain viewport scroll (`renderer.State.scroll_plain`: no mouse reporting, no alternate-screen arrow keys), the scroll goes to the termio thread as `.scroll_viewport`, which applies it under the lock and wakes the renderer. Otherwise it waits as before. The termio thread applies it under the lock by the mode the terminal has then (`Termio.scrollWheel`): a viewport scroll, alternate-screen arrow keys, or mouse reports with the pointer, modifiers and button state the main thread passed (`Message.ScrollWheel`), so a mode turned on by output parsed since is honored. Test: `manual: a handed-over wheel scroll follows the mode the terminal has when applied`. Guard: cmux `bench-terminal-resize.py --layouts scroll-output` (main ms per wheel event on a flooding terminal). |
| shell-integration: bash forks nothing per command on 5.3 and nothing at start for PROMPT_COMMAND | `__ghostty_preexec_hook` read the last history entry with `$(...)` before every command; on bash 5.3 it is defined through `eval` with `${ HISTTIMEFORMAT= builtin history 1; }` (same shell; older bash never parses it; no `LC_ALL=C`, which in `${ }` would switch this shell's locale twice per command). The PROMPT_COMMAND array check uses `${PROMPT_COMMAND@a}` (bash 4.4+) instead of `$(declare -p ...)`. On bash 4.4-5.2 the hook still runs in PS0's command substitution (1 fork per command; a DEBUG-trap preexec would take the user's DEBUG trap), but it reads the history entry through a file in a directory only the user owns (`XDG_RUNTIME_DIR`, or `TMPDIR` as macOS sets it; `-O` checked) instead of a nested `$(...)`: 1 fork per command, not 2. Without such a directory it falls back to `$(...)`. cmux tests it: cmux-tui `shell_integration/fork_count_tests.rs` and `scripts/cmux-next/shell-integration-bench.py` (0 startup forks, 0 per prompt cycle on bash 5.3, 1 on bash 4.4-5.2). |
| termio: a mirror's pixel-only resize leaves the terminal alone | A MANUAL_MIRROR surface with a locked grid gets pixel sizes its terminal never reads. `Termio.resize` now stores the size under `tryLock`, or leaves it for the next lock holder (`pending_size`, applied by `processOutput` and `setGrid`), and sends the renderer its resize. No `Terminal.resize`: synchronized output (mode 2026) survives a pane drag, `live_epoch` stays (a local-history restore in flight keeps its history), and the main thread never waits behind a chunk being parsed. A cell size change takes the full path. Test: `manual: a mirror's pixel-only resize keeps the terminal and never waits for the lock`. |
| termio: CSI 996 reports the surface's runtime color scheme | `CSI ? 996 n` and mode 2031 reports read `Termio.color_scheme`, seeded in `Surface.init` from the surface's conditional state and set under `renderer_state.mutex` in `colorSchemeCallback`. They used to read the config's `_conditional_state`, which a config only follows when `.theme` is in `_conditional_set` (a light/dark pair with different sides), so a plain theme (`theme = Dracula`) in dark mode answered light. `DerivedConfig.conditional_state` is gone. See "Behavior that differs from upstream". Ported from manaflow-ai/ghostty fca69640e (#270). Covered by cmux-next `GhosttyColorSchemeQueryTests`. |
| termio + Surface: a snapshot restore keeps the person's place in the scrollback | A snapshot carries no viewport and every restore swaps in a new terminal, so a mirror moved a person reading the scrollback to the bottom at each owner resize (local-history READY), resync and mismatch (cmux-next: "Claude is resized wrong when I scroll up"). Every viewport move a person makes (wheel, keys, bindings, `scroll_to_row`) goes through `Termio.scrollViewportLocked`. A local-history restore puts the restored terminal's viewport on the rows the old terminal's reflow moved it to, then applies the moves made between its two swaps (`local_restore_scroll`; frames are held, so they were made on the old terminal); a scroll no longer makes it a mismatch. A READY whose history arrives later keeps the place in `viewport_keep`: a distance from the bottom while history chunks arrive, the row from the top once FINISH is in (a lagging mirror misses only the newest rows). A mismatch keeps it for the READY + history the caller asks for next. The person's own move, or output that erased the display (viewport back on the active area), drops it. Tests: `manual: snapshot ... viewport`, `... keeps a scroll made between the swaps`, `... keeps a wheel scroll made between the swaps`, against a plain libghostty-vt reference fed the same bytes, resizes and scrolls. |
| embedded: the grid a size will fit, and the alternate screen in the grid metrics | `ghostty_surface_fit_grid(surface, w, h, &cols, &rows)` gives the grid `ghostty_surface_set_size` would give a w x h pixel view (`Surface.fitGrid`: configured padding, current cell size; balanced padding never changes the grid), and resizes nothing. cmux-next reports a pane's FINAL grid to the PTY owner when its split or close animation starts, so the program in the terminal redraws at the new size during the animation, not after it; a pane that shrinks does not have its final size yet. `ghostty_surface_grid_metrics_s.alternate_screen` (new last field) says a full-screen program is on the alternate screen, which pins the terminal to the top of a pane that grows. Test: `fitGrid gives the grid resize gives the same screen`. |
| embedded: a host-size present that never waits | `ghostty_surface_present_host_frame_ready` is `ghostty_surface_present_host_frame` without the bounded wait (`Metal.presentHostSizedWait(false)`): it presents the renderer thread's frame at the host size in the caller's Core Animation transaction only if that frame is already published, otherwise it keeps the last frame (counted in `host_late_presents`) and the new frame lands through `setSurface` when it completes. cmux-next measured the waiting present at up to 4 ms of main per drag frame (main p95 20.5 -> 24.1 ms, more dropped frames), so it calls only this one, from one observer just before the commit. |
| renderer: a content-only frame goes to the screen without the main thread | A frame of a host-sized surface whose drawable size is the host size and equals the frame the layer shows (no geometry change pending) is presented from the GPU completion thread in its own `CATransaction` (`IOSurfaceLayer.setSurfaceOffMain`), not by a `dispatch_async` to main: a terminal echo reaches the screen while the app's main thread is busy (cmux-next G9). A frame for a new size still goes through main with its geometry. Frames are numbered in completion order (`Metal.present_seq`) and both paths check the number under the Core Animation lock, so a late main-thread present never replaces a newer frame. Counted in `host_off_main_presents`. Covered by cmux-next `TerminalEchoOffMainTests`. |
| input: one compiled link regex per pattern for the whole process | `input/link_regex.zig`: surfaces and their renderers share each compiled link regex, counted by its users; up to 16 unused patterns stay compiled. A new surface compiled the URL regex twice on the main thread (Surface `DerivedConfig` and the renderer `link.Set`, about 0.5 ms each: cmux workspace switch trace, 6.3 ms of `onig_compile` per switch). Oniguruma 6.9.9 search never writes to a `regex_t`, so one regex serves every thread. |
| renderer + embedded: the embedder presents a new host size with its bounds | `ghostty_surface_set_host_present(surface, GHOSTTY_HOST_PRESENT_EMBEDDER)` (macOS, host-sized surfaces; default `GHOSTTY_HOST_PRESENT_RENDERER`): the renderer still draws each new host size at once with cells rebuilt for it and keeps that frame (`Metal.fresh`, with its present sequence), but never shows a frame of another size than the shown one itself: `setHostDrawableSize` asks for no display pass, a display pass never waits (`displayWhileEmbedderPresents`), and `setSurfaceCallback` refuses such a frame unless the layer's bounds already have its size. `ghostty_surface_host_frame(surface, present)` (`Metal.hostFrame`) answers NONE, HIDDEN, SHOWN, READY, PRESENTED, PENDING or HELD; with `present` a READY frame becomes the layer's contents in the caller's Core Animation transaction (`IOSurfaceLayer.setSurfacePresented`, ordered by the present sequence, so a late main-thread frame never replaces it). cmux-next (frame owner refactor S4) changes a terminal view's bounds only in the transaction that shows the frame at the new size, or keeps both: before, a new-size frame landed in the old bounds 2-4 refreshes after the geometry. Frames at the shown size still go off main (an off-main present never commits while it holds the Core Animation lock: that deadlocked against main's commit in cmux's S4 films), except from the mode's start and after a main-thread change of the shown size until the embedder reports its commit (`ghostty_surface_host_frame_committed`: Ghostty cannot see the main thread's commit); a first frame presents itself; `ghostty_surface_present_host_frame(_ready)` follow the same ordered present in this mode. A frame that the embedder shows itself (one of the host size, kept for its present, while the view keeps bounds of another size; checked under the Core Animation lock and then `fresh.mutex`, while the kept frame is still this one, `Metal.embedderShowsKeptFrame`) goes to no main-queue block: `setSurfaceCallback` dropped it there, one main-thread wake per moving terminal and frame in cmux-next's held key resize. A first frame, a frame for bounds the embedder already set and a frame of a size the host no longer has (not kept anywhere; main rechecks the host size) still go through main. Tests: `host present:` in `renderer/Metal.zig` and `renderer/metal/IOSurfaceLayer.zig` (real layer and IOSurfaces, no GPU). |
| renderer + embedded: the embedder hears each frame the layer shows | `ghostty_surface_set_present_callback(surface, cb, userdata)` (opt-in; NULL removes it): `cb(userdata, ghostty_surface_present_s*)` is called once for each frame that becomes the surface layer's contents, with its pixel size, the reason (`GHOSTTY_PRESENT_CONTENT`: the same size as the frame shown before it; `GHOSTTY_PRESENT_RESIZE`: another size, or the first frame), the renderer's present sequence (0 for a main-thread draw) and `mach_absolute_time` just after the set. It runs on the presenting thread: the GPU completion thread after its own transaction committed (`setSurfaceOffMain`), the main thread otherwise (`setSurfaceCallback`, `setSurfacePresented`, `setSurfaceSync`); the report is read under the Core Animation lock and called after it is released. Frames dropped at a wrong size or superseded are not reported. The renderer's `prepareDeinit` removes the callback first, so no frame is reported after `ghostty_surface_free` returns (a frame queued for main before the free can still reach the layer the embedder keeps; off-main frames in flight finish before free returns). It replaces cmux-next's `setContents:` swizzle on the `IOSurfaceLayer` class (typing probe, echo-prediction retire; ghostty-integration P23). Upstream candidate: Ghostty.app has no present hook either. Tests: `present callback:` in `renderer/Metal.zig` and `apprt/structs.zig`. |
| embedded + lib-vt: the screen digest, a mirror's idle drift check | `terminal/screen_digest.zig` (version 1): the active screen key (primary or alternate), its cols and rows, the cursor x and y in the active area, and one `std.hash.Wyhash` (fixed seed) per active row over the wrap and wrap-continuation flags and each cell's width marker, first codepoint (0 for empty or background-only) and grapheme codepoints: the cell bytes of the history digest, with no styles, colors or cursor style, so a mirror that applies its own color and cursor policy compares equal with its owner. `ghostty_terminal_screen_digest(terminal, &GhosttyTerminalScreenDigest, rows, len)` (sized struct; GHOSTTY_OUT_OF_SPACE with the header when `len` < rows) for the cmux-tui host's idle `digest`; `ghostty_surface_screen_digest(surface, &ghostty_surface_screen_digest_s, rows, len)`, an output function (output queue, terminal lock), for the mirror. Per-row hashes let the mirror log which rows drifted before it asks for a snapshot. |
| terminal: a row resize keeps the end of a frame drawn below the cursor at the bottom | `GHOSTTY_TERMINAL_OPT_RESIZE_ANCHORS_FRAME_BOTTOM` (1029, default false; `Terminal.flags.resize_anchors_frame_bottom`, `PageList.Resize.anchor_frame_bottom`, primary screen only). When a row below the cursor row has text, fewer rows never trim the first blank row below that text, and more rows pull scrollback when at most one blank row is below the text. A program that draws its whole picture on the primary screen, parks the cursor above the picture's end and repaints only the visible rows after a resize then finds every other row in scrollback once; before, each shrink dropped one row of the picture and each grow left rows both on screen and in scrollback. A shell prompt and a frame shorter than the screen keep the rules they had. A MANUAL surface turns it on (`Manual.initTerminal`), and the reflow preview's copy takes the live terminal's value. The pull stops below the last row a shell marked as its prompt (OSC 133) and blank rows fill the rest, so only rows the running command drew come back, and a program that clears the screen and paints a picture shorter than the new row count erases nothing older. Tradeoff: with no prompt mark above the picture (a shell without OSC 133), older rows come back too and such a repaint drops them from scrollback. |
| terminal + embedded: rows dropped from the top are counted, and a scroll by a row number that survives them | `PageList.dropped_rows` counts the rows that left the top of the scrollback: the byte-limit prune in `grow`, `Limits.enforce`, `ESC[3J` (`eraseRows` of the history) and a reset. It never goes down while a surface lives: a snapshot restore continues the replaced terminal's numbers (`continueDropped` in `Termio.swapTerminalLocked`), so a number says which terminal it was read from. A number from before a restore is followed from the row the viewport showed, the one place a restore finds again (`termio/past_rows.zig`, up to 8 restores back): in the restored terminal of a local-history restore, between its two swaps (applied to the second terminal like every other move), and while a READY's history arrives (`viewport_keep`). A reflow, a trim of blank rows at the bottom and history put in front of the rows are not drops. The scrollbar report carries it as its last field, `ghostty_action_scrollbar_s.dropped` (0 on the alternate screen and without a scrollback). `ghostty_surface_scroll_to_row(surface, row, dropped)` shows the row that had number `row` when `dropped` rows had been dropped, in one step under the terminal lock, and returns the scrollbar as it is then: a row that is gone gives the first row, a row at or below the top of the active area (or `UINT64_MAX`) the active area. The `scroll_to_row` binding action is unchanged: its number is off by the rows dropped between the report and the scroll. `GhosttyTerminalScrollbar` of the vt API keeps its three fields. Tests: `PageList dropped rows: `, `past rows: `, `manual: scroll to a row by its number`, `manual: a scroll by a row number`, `manual: a scroll to the first row of a READY`, `ghostty.h scrollbar`, `C headers match Zig ABI types`. |
| renderer: never draw into a buffer that is on screen or about to be | The swap chain gave out its three buffers in turn once the GPU was done, so with a frame dropped or waiting for the main thread it drew into the IOSurface on screen. `renderer/swap_slots.zig` picks the least recently drawn buffer that the layer does not show and did not show until its last change (`IOSurfaceLayer.setContents`, `showing`), that waits for no present (`IOSurface.retainInUse`: main-queue blocks, `Metal.fresh`) and that the system does not read (`IOSurfaceIsInUse`). With none free a draw waits at most 4 ms, then the frame is put off to the next refresh (`frame_put_off`: the display link keeps running; without one the animation timer draws it) with its scrollbar report, for as long as another frame is on its way (on the GPU, or waiting for the main thread: `IOSurfaceLayer.handOver`). With none on its way for 50 ms, something else holds a buffer (a second layer, a screen capture), maybe for good: the frame gets a new target in place of it (`replaceTarget`), so the terminal waits once and not for every frame. A main-thread draw is never put off: it takes the frame that waits for the main thread at once (its present number keeps the older one off the screen), else, after the 4 ms, a new target too, because the main thread may have replaced the picture on the glass in a transaction it has not committed. Memory: the three buffers as before, plus the replaced ones while something else still uses them, at most three (`retired`, freed at the next draw after that); with three of those a frame put off for 100 ms is drawn into a held buffer, never the layer's own. `ghostty_surface_render_counters` reports `renderer_buffer_waits`, `renderer_frames_put_off` and `renderer_overdue_draws`. Tests: `swap slots: `, `swap chain: `, `put off: `. |

Next in the stack (tracked in the design): Kitty image replay after a snapshot, and a
local scrollback window limit for restored snapshots.

## Upstream sync to c7f68a7f4 (2026-11-04)

`sync/upstream-20261104` first merges the cmux release line
`release/cmux-9ce9b7d0-e2` (7d43bb68b, fork PRs #66, #69, #70, #71) into
`main`, so the commit cmux-next pins stays an ancestor of `main`. That merge
was clean. A second merge takes the line's newer head bd7ff2687 (PRs #72,
#73), also clean. It then merges upstream `main` at c7f68a7f4 (2026-11-03, 241
commits after v1.4.0). Zig stays 0.17.0. `next/UPSTREAM_BASE` is c7f68a7f4.

Why now: cmux-next NIGHTLY froze with the main thread in `pthread_join` on a
renderer stuck in `CVDisplayLinkStop` (manaflow-ai/cmux#35300). Upstream's
fix ffaaf5d7a came in with v1.4.0 on `main`, but cmux-next still pinned the
pre-1.4.0 release line.

Conflicts:
- `.github/workflows/test.yml`: stays deleted (the fork replaced it with
  `next-xcframework.yml`).
- `include/ghostty.h`: kept the fork's `ghostty_surface_process_output`
  declaration and docs, and took upstream's whole nullability change
  (0e067ded7): the header is in `#pragma clang assume_nonnull`, so every
  pointer is non-null unless it is marked `GHOSTTY_NULLABLE` (or
  `GHOSTTY_NULL_UNSPECIFIED` for a field the caller zero-initializes). The
  fork's declarations are annotated to match the Zig side:
  - Nullable returns: `ghostty_config_key_name` and
    `ghostty_config_loaded_file` (null out of range).
  - Nullable userdata: every fork callback typedef (`ghostty_io_write_cb`,
    `ghostty_surface_link_filter_cb`, `ghostty_font_size_action_cb`,
    `ghostty_surface_snapshot_write_cb`), `io_write_userdata`, and the
    userdata parameters of `ghostty_surface_set_font_size_action_callback`,
    `ghostty_surface_set_link_filter` and `ghostty_surface_encode_snapshot`.
  - Nullable callbacks: `ghostty_surface_config_s.io_write_cb` (input is
    dropped) and the callback parameters of the three setters above (NULL
    removes the link filter; the others return false).
  - Nullable inputs: `ghostty_surface_set_color_transition` (NULL is
    instant), the bytes of `ghostty_surface_restore_snapshot`,
    `ghostty_surface_restore_snapshot_local_history` (and its digest) and
    `ghostty_surface_apply_kitty_replay` (NULL is allowed with length 0),
    and both out pointers of `ghostty_surface_history_digest`.
  - `ghostty_config_source_s.path` is `GHOSTTY_NULL_UNSPECIFIED`, like
    upstream's `ghostty_text_s.text`.
  The byte pointers that callbacks receive, the `const char*` + length
  inputs (`ghostty_config_load_string`, `ghostty_surface_text_input`,
  `ghostty_surface_process_output`), config keys and the out structs of
  the grid and selection queries stay non-null.
- `src/terminal/Screen.zig` `clearRows`: kept both. The fork's wrap break
  across the cleared range's edges (`breakWrapAbove`, fork PR #68 line) runs in
  a `defer`; upstream's blank-row fast path (`blank_zero`) resets the same
  row metadata, so the edge breaks still apply.
- `src/termio/stream_handler.zig`: kept the fork's reply tests and
  `osc7Path`; added upstream's tmux `active_window` test. Upstream's
  `osc7Host` (no RFC 1123 host check) merged without conflict.

## Upstream sync to v1.4.0 (2026-10-28)

`main` merged upstream tag `v1.4.0` (83fb95624) with a merge commit, not a
rebase: every pinned commit stays an ancestor. `next/UPSTREAM_BASE` is
83fb95624; the previous base was f96c9711b (2026-10-04). Upstream 1.4.0
needs Zig 0.17, so `next/toolchain.env` pins Zig 0.17.0 (aarch64-macos
sha256 from ziglang.org's index) and the flavor stays `apple-v6`: the
source and the toolchain changed, not the build flags.

Patches dropped because upstream now has them:
- OSC 7501 program status (see the table above).
- Hidden GPU release and display link sleep were never fork patches on
  `main`: c4e16970a (release GPU resources for hidden surfaces), 6688aa072
  (park the display link while idle) and 72cf50855 were already in the
  f96c9711b base. The open fork branch `cp/p07-memory-036`
  (`ghostty_surface_set_gpu_resident`, PR 56) duplicates c4e16970a for an
  occluded surface; cmux keeps one owner, Ghostty's occlusion release
  (cmux `docs/ghostty-fork.md`).

Conflicts and how each was resolved (45 files):
- 12 upstream workflows (`flatpak`, `nix`, `release-tag`, `release-tip`,
  `snap`, `test`, `update-colorschemes`, five `vouch-*`): upstream changed
  them, this repo deleted them (patch "ci: ghostty-next GhosttyKit
  pipeline"). Kept deleted.
- `build.zig.zon`, `build.zig.zon.json`, `.nix`, `.txt`,
  `flatpak/zig-packages.json`, `pkg/fontconfig` and `pkg/translate-c`
  zon: the fork pointed codeberg, codeload and freedesktop dependencies at
  the `deps-mirror-2026-10-05` release (7416ba07d). Upstream 1.4.0 moved
  every one of them (uucode, arocc, translate-c 2.0, fontconfig) to new
  versions on `deps.files.ghostty.org`, which the mirror does not hold, so
  the merge takes upstream's manifests whole. The mirror is unused until
  it is refreshed for the new versions.
- `include/ghostty/vt/terminal.h`, `src/terminal/c/terminal.zig`: upstream
  1.4.0 assigned options 44-47 (`XT_CHECKSUM_REPORT`,
  `XT_CHECKSUM_EXTENSION`, `PROGRAM_STATUS`, `RESIZE_WINDOW`), the numbers
  the fork's additions used. The fork's options moved to 1024 and up so an
  upstream number never collides again: `KITTY_IMAGE_COUNT_LIMIT` 1024,
  `KITTY_PLACEMENT_COUNT_LIMIT` 1025, `KITTY_IMAGE_ID_CURSORS` 1026,
  `SHELL_REDRAWS_PROMPT` 1027 (`PROMPT_REDRAW_WAITS_FOR_SHELL` 1028 came
  later, see the fork changes list). The fork's `GhosttyTerminalData` values
  moved the same way, 43-48 to 1024-1029. This is an ABI change for
  libghostty-vt embedders: cmux-tui's bindgen reads the names from the
  header, so a rebuild against the new header is enough; nothing may
  hard-code the numbers.
- `include/ghostty/vt/kitty_graphics.h`, `src/terminal/c/main.zig`,
  `src/lib_vt.zig`, `src/terminal/c/render.zig`, `src/terminal/Terminal.zig`,
  `src/terminal/formatter.zig` (tests): both sides added declarations,
  exports or tests at the same place; kept both.
- `src/terminal/kitty/graphics_storage.zig`, `src/terminal/Screen.zig`:
  upstream made `ImageStorage.dirty` a change counter (88fb0f8f6) and added
  pending images; the fork added count limits. Kept both. The C API's
  `GHOSTTY_KITTY_GRAPHICS_DATA_DIRTY` / `OPTION_DIRTY` keep their bool
  contract on top of the counter: `c_dirty_cleared` remembers the counter
  value the embedder cleared, and the storage reads dirty while they differ.
  Fork callers that set `dirty = true` call `markDirty()`.
- `src/renderer/image.zig`, `src/renderer/generic.zig`: upstream positions
  Kitty placements in the render state (`kittyUpdate(alloc, t,
  render_state)`); the fork renders `drawn` (the live terminal or its reflow
  preview). The merge passes `drawn` and the render state, and the
  animation tick reads `drawn`'s storage. The fork's image test now updates
  a render state first.
- `src/renderer/generic.zig` display link: upstream moved CVDisplayLink
  start, stop and retarget to the main thread (ffaaf5d7a,
  `renderer/DisplayLink.zig`). The fork's iOS CADisplayLink
  (`IosDisplayLink.zig`) now has the same surface (`create(alloc,
  Userdata, callback, draw_now)`, `setRunning`, `setDisplay`, `isRunning`,
  `close`) and `DisplayLink` selects it on iOS; `loopExit` still closes the
  iOS link because it ticks the thread's `draw_now`.
- `src/renderer/generic.zig` other hunks: kept the fork's `cells_screen`
  and upstream's `images_rebuilt`; kept the fork's glass/opacity-0 block
  with `builtin.target`.
- `src/terminal/stream.zig`, `src/terminal/stream_terminal.zig`: took
  upstream's action list (xt_checksum, soft_reset, resize_window) and
  upstream's origin-relative CHA/VPA/HPR/VPR (82df0be2c), keeping the fork's
  `recordCursorActivity` on cursor style.
- `src/terminal/formatter.zig`: upstream added origin-mode CUP replay
  (`cursor_origin`, x/y); the fork had its own (top/left, `cursorOrigin()`).
  Took upstream's, dropped the fork's. Blank rows keep both rules (the
  fork's styled blank row and upstream's background-only row), and blank
  cells close both the open style (fork) and the open hyperlink (upstream).
  Two fork tests asserted the old bytes (spaces); upstream now steps over a
  gap with CUF and erases a background run with ECH, so they check the
  replayed cells instead.
- `src/Surface.zig`: upstream scoped the exec env's errdefer
  (`termio_env`) and takes `DerivedConfig` before `Termio.init`; kept the
  fork's manual backend switch around it.
- `src/termio/Termio.zig`: `changeConfig` keeps the fork's Kitty loading
  limits and manual scrollback limits and takes upstream's direct mode 2031
  report (297507f49, no self-queued message); the report still reads the
  surface's `color_scheme` (fork behavior, CSI 996 below), so upstream's
  `DerivedConfig.conditional_state` was not added. `resize` resizes the pty
  under the terminal lock (upstream f2571a3ec) after the fork's mirror
  pixel-only path. Snapshot callers pass upstream's new Kitty plan argument
  (null: a manual surface's snapshot carries no Kitty pixels) and read the
  decoder's new `Progress` union. Upstream's decoder reads one record
  header ahead after each PAGE and keeps it (or the error reading it) for
  its next step, so `applySnapshotHistory` gives each step complete records
  only (a PAGE counts once the known header after it is in), counts a held
  header's payload as a record, skips records of unknown tags in its scan
  as the decoder does, and clears a read-ahead `EndOfStream` at the end of
  the complete records. Restore scroll moves (`PendingScroll`) keep row
  moves and prompt jumps (`delta_prompt`, new in 1.4) in order. (Review of
  PR 64: the merge failed a history sent one record or one byte at a time.)
- `src/termio/stream_handler.zig`, `src/apprt/embedded.zig`,
  `include/ghostty.h`: kept both sides (fork `pwd_raw_url`,
  `suppress_terminal_responses`, `textInputCallback`; upstream
  `xt_checksum_report`, `pasteText` / `ghostty_surface_paste_text`).
- `src/build/*.zig`, `src/font/face.zig`, `src/input/*.zig`: fork logic
  with upstream's Zig 0.17 spelling (`builtin.target.os`, `.source_tree`).
- Zig 0.17.0's std cannot build an iOS slice: `Io.Threaded.processReplace`
  reaches `spawnDarwin`, whose `getDevNullFd` reads a `NullFile.fd` iOS does
  not have. Zig master fixed it in 0bfd34342b (2026-10-03, after 0.17.0);
  `next/install-zig.sh` applies that one-line change to the pinned Zig's
  `lib/std/Io/Threaded.zig`, checked by sha256 before and after
  (`toolchain.env`), and the manifest records the patched file's sha256.
  Drop it at the first Zig release that has 0bfd34342b.
- Zig 0.17 atomics: `futexWait`/`futexWake` take plain `u32`s, so the fork's
  host-frame wait in `renderer/Metal.zig` waits on `fresh.seq.raw` (upstream
  did the same in ef349f7f6).
- Zig 0.17 in fork-only code: `**` on arrays is gone (tests use
  `std.simd.repeat`/`@splat`), `dupeZ` is `dupeSentinel`, `std.meta.fields`
  is `@typeInfo(T).@"enum".field_names`.

## Behavior that differs from upstream

The next upstream sync must keep these behaviors, or change them in a
reviewed commit that says why.

- zsh and fish prompt marks carry `redraw=1` (`133;A;redraw=1`), as the
  bash script's carry `redraw=last`. Upstream's zsh and fish scripts send
  no `redraw=` because the Ghostty app defaults to redraw. Why:
  libghostty-vt defaults to no redraw (an embedder may run shells without
  the integration), and cmux's PTY daemon injects these scripts into
  libghostty-vt terminals; without the option a narrowing resize left the
  prompt's first row behind (cmux#21341). The app is unchanged.
- Scrollback viewport across snapshot restores (MANUAL modes): a restore
  keeps the viewer's scrolled-back viewport on the rows it showed, and
  keeps viewport moves made while a local-history restore runs. Upstream
  has no snapshot restore. Why: a mirror restores at every owner resize,
  and a plain Ghostty surface keeps the viewport across its own resize.
- Color scheme reports (`CSI ? 996 n`, mode 2031): the reply follows the
  scheme the embedder set on the surface (`ghostty_surface_set_color_scheme`)
  whatever the theme. Upstream reads the config's conditional state, which
  stays light unless the config has a light/dark theme pair with different
  sides. Why: cmux-next users with a plain theme in dark mode got a light
  reply, and programs picked light colors.
- Minimum contrast at `background-opacity = 0` (macOS, Metal): text is
  checked against the configured `background` as if it were opaque, the
  way the glass styles are, instead of against the black that a zero
  alpha premultiplies to. Upstream contrasts with black. Why: cmux-next
  gives its surfaces opacity 0 when the host window paints the background,
  so the text really lands on that color.
- OSC 7 working directory in the MANUAL modes: MANUAL and MANUAL_MIRROR
  surfaces store the raw OSC 7 URL (for example
  `file://localhost/Users/dev/project0`), the same form libghostty-vt
  stores. They also skip the local-host check. Upstream keeps only the
  decoded path and drops URLs whose host is not local, and EXEC surfaces
  here keep that. Why: the PTY belongs to a remote session host, so the
  viewer's own host name means nothing there, and the stored form must
  match the host terminal so the pwd keeps its form across snapshot
  restores. Readers that need a path decode it on read (`termio.osc7Path`):
  the pwd action, `Surface.pwd`, relative path opening and the pwd window
  title. Tests: `OSC 7: manual surfaces keep the raw URL and skip the host
  check`, `osc7Path decodes file and kitty-shell-cwd URLs without a host
  check`.
- OSC 133 prompt placement (all modes, and libghostty-vt): a primary
  prompt (133;A, or 133;P with k=i or no k) after a partial line padded to the
  margin starts its own logical line, and the padding that forced the wrap
  is dropped. Upstream leaves the prompt soft-wrapped onto the padded line,
  so a resize reflows it away from column 0. Tests: `Terminal: OSC133...`.
- Prompt redraw in the MANUAL modes: MANUAL and MANUAL_MIRROR surfaces
  create their terminal with `shell_redraws_prompt = false`, the value
  that libghostty-vt's C API (`ghostty_terminal_new`) gives every embedder
  terminal. Upstream surfaces assume the shell redraws its prompt on
  resize, and EXEC surfaces here keep that. Why: the phone mirrors a
  session host's libghostty-vt terminal. With the same value, both
  terminals reflow alike and their GHOSTSNP TERMINAL records match byte
  for byte. A shell can still opt in with OSC 133;A;redraw=1, which both
  parse. Test: `manual: the shell is not assumed to redraw the prompt`.
- Scrollback limits in the MANUAL modes: when the embedder calls
  `ghostty_surface_update_config` on a MANUAL or MANUAL_MIRROR surface,
  `scrollback-limit-bytes` and `scrollback-limit-lines` apply to the live
  terminal at once. Upstream applies these keys to new surfaces only, and
  EXEC surfaces here keep the upstream behavior. Every
  `ghostty_surface_restore_snapshot` (READY and HISTORY) also uses the
  surface config's limits, not the limits in the host's snapshot. Why: the
  iOS app restores host snapshots and must keep its own memory budget.
  Source: PR 8 (`74e97632d40a`), release ios-v5.
  - Trimming frees the oldest complete history pages and keeps the active
    rows and the Kitty images placed on them. So a configured limit can stay
    unmet when the history boundary shares a page with active rows, and the
    line limit always permits at least one standard history page.
    Exception: `scrollback-limit-bytes = 0` erases all history
    (`Terminal.setScrollbackMaxBytes` calls `eraseHistory`), which can remove
    only the history part of a page that it shares with active rows.
  - Test coverage: the Zig restore test covers `scrollback-limit-bytes`
    through a READY restore, a second restore and a live config change; a
    second test covers a live trim that keeps an on-screen Kitty image. No
    test covers `scrollback-limit-lines` on restore yet. The iOS simulator
    smoke checks only that a restore under a byte limit succeeds and draws.

## GhosttyNextKit releases

A push to `main` runs `.github/workflows/next-xcframework.yml` on a remote
macOS runner. It runs `next/build-xcframework.sh`, which pins Zig and Xcode
from `next/toolchain.env`, builds with fixed flags and packages with
`next/package_xcframework.py`. The release tag is
`xcframework-<commit>-<flavor>` (flavor `ios-v2` and later; `ios-v3` is the first with a drawing iOS renderer; `ios-v4` adds `set_grid`, snapshot restore and encode, and non-blocking surface calls; `ios-v5` keeps the surface's scrollback limits across restores; `apple-v6` replaces the host-native macOS arm64 slice with a universal macOS arm64 + x86_64 slice, so the cmux-next Mac app links the same GhosttyNextKit as iOS) and holds:

- `GhosttyNextKit.xcframework.zip`: deterministic zip. Its sha256 is also the
  SwiftPM checksum.
- `SHA256SUMS`: sha256 of the zip and of the manifest.
- `manifest.json`: commit, upstream base, toolchain versions, flags, and the
  sha256 of each slice library.

A build provenance attestation covers the zip:
`gh attestation verify GhosttyNextKit.xcframework.zip --repo manaflow-ai/ghostty-next`.
A release is never replaced, and a label is never reused: each release is labeled `<flavor>+<12-char sha>` (for example `ios-v5+74e97632d40a`) and tagged `xcframework-<sha>-<flavor>`; the publish job refuses when that tag exists. A push that changes no build input since the newest ancestor release (only `*.md`, `docs/`, issue and discussion templates, LICENSE, CODEOWNERS, VOUCHED) publishes nothing. `next/release_plan.py` decides both; `next/test_release_plan.py` tests them. Pin by URL and sha256, never by label alone. A dispatch with `verify_reproducible` rebuilds
on a second runner without caches and compares slice hashes. Known
difference before this check can pass: C objects compiled from Zig packages
embed the per-build global cache path (`~/.cache/zig/b/<hash>`).

The xcframework and its Swift module are named `GhosttyNextKit` (only
for `-Dxcframework-target=ios`; the other targets keep upstream's
`GhosttyKit`), so the iOS app and the desktop app can share one Xcode
workspace without a module collision. Releases with flavor `ios-v1` use the
old name `GhosttyKit`; do not pin them.

Builds never run on a developer Mac.

## Pinning from the iOS app

The app pins one release in its package manifest:

```swift
.binaryTarget(
    name: "GhosttyNextKit",
    url: "https://github.com/manaflow-ai/ghostty-next/releases/download/xcframework-<commit>-<flavor>/GhosttyNextKit.xcframework.zip",
    checksum: "<sha256 from SHA256SUMS>"
)
```

SwiftPM downloads the public asset without credentials and refuses a
checksum mismatch. A pin change is one reviewed commit in the app that
changes both values. Swift code imports the module with
`import GhosttyNextKit`; the C API names (`ghostty_*`) are unchanged.
