// Ghostty's internal embedder API, a.k.a. "libghostty-internal".
//
// The only consumer of this API is the macOS app, and while it is fairly
// comprehensive, it is tailored to the needs of the macOS app and not designed
// for external use, hence why most functions are undocumented and some are
// macOS-specific (e.g. ones dealing with the Metal graphics API).
// 
// External embedders should instead use `libghostty-vt` or other related
// packages, which are extensively documented and designed from the ground up
// to be used in other software. Header files for which can be found in
// `include/ghostty/`.
#ifndef GHOSTTY_H
#define GHOSTTY_H

#ifdef __cplusplus
extern "C" {
#endif

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef _MSC_VER
#include <BaseTsd.h>
typedef SSIZE_T ssize_t;
#else
#include <sys/types.h>
#endif

//-------------------------------------------------------------------
// Macros

#define GHOSTTY_SUCCESS 0

// Symbol visibility for shared library builds. On Windows, functions
// are exported from the DLL when building and imported when consuming.
// On other platforms with GCC/Clang, functions are marked with default
// visibility so they remain accessible when the library is built with
// -fvisibility=hidden. For static library builds, define GHOSTTY_STATIC
// before including this header to make this a no-op.
#ifndef GHOSTTY_API
#if defined(GHOSTTY_STATIC)
  #define GHOSTTY_API
#elif defined(_WIN32) || defined(_WIN64)
  #ifdef GHOSTTY_BUILD_SHARED
    #define GHOSTTY_API __declspec(dllexport)
  #else
    #define GHOSTTY_API __declspec(dllimport)
  #endif
#elif defined(__GNUC__) && __GNUC__ >= 4
  #define GHOSTTY_API __attribute__((visibility("default")))
#else
  #define GHOSTTY_API
#endif
#endif

// Pointers in this header are non-null unless marked otherwise, so importers
// such as Swift can enforce it. GHOSTTY_NULLABLE marks a pointer that may be
// null. GHOSTTY_NULL_UNSPECIFIED marks a field of a struct that callers
// zero-initialize before libghostty fills it in. GHOSTTY_NONNULL is only needed
// for nested pointers, which the default doesn't cover.
#if defined(__clang__)
  #define GHOSTTY_NONNULL _Nonnull
  #define GHOSTTY_NULLABLE _Nullable
  #define GHOSTTY_NULL_UNSPECIFIED _Null_unspecified
  #pragma clang assume_nonnull begin
#else
  #define GHOSTTY_NONNULL
  #define GHOSTTY_NULLABLE
  #define GHOSTTY_NULL_UNSPECIFIED
#endif

//-------------------------------------------------------------------
// Types

// Opaque types
typedef void* ghostty_app_t;
typedef void* ghostty_config_t;
typedef void* ghostty_surface_t;
typedef void* ghostty_inspector_t;

// All the types below are fully defined and must be kept in sync with
// their Zig counterparts. Any changes to these types MUST have an associated
// Zig change.
typedef enum {
  GHOSTTY_PLATFORM_INVALID,
  GHOSTTY_PLATFORM_MACOS,
  GHOSTTY_PLATFORM_IOS,
} ghostty_platform_e;

typedef enum {
  GHOSTTY_CLIPBOARD_STANDARD,
  GHOSTTY_CLIPBOARD_SELECTION,
  GHOSTTY_CLIPBOARD_PRIMARY,
} ghostty_clipboard_e;

// One representation of clipboard contents. The data is binary-safe with
// an explicit length; it is not necessarily null-terminated.
typedef struct {
  const char *mime;
  const char *data;
  size_t len;
} ghostty_clipboard_content_s;

// The payload for completing a clipboard read request. See
// ghostty_surface_complete_clipboard_request.
typedef struct {
  const ghostty_clipboard_content_s *GHOSTTY_NULLABLE contents;
  size_t contents_len;
  const char *const GHOSTTY_NONNULL *GHOSTTY_NULLABLE available;
  size_t available_len;
  bool confirmed;
  bool remember;
} ghostty_clipboard_complete_s;

// The payload of a clipboard read confirmation request: the would-be
// completion contents plus the information shown in the permission
// prompt. See ghostty_runtime_confirm_read_clipboard_cb.
typedef struct {
  const ghostty_clipboard_content_s *GHOSTTY_NULLABLE contents;
  size_t contents_len;
  const char *const GHOSTTY_NONNULL *GHOSTTY_NULLABLE available;
  size_t available_len;
  const char *GHOSTTY_NULLABLE name;
  bool can_remember;
} ghostty_clipboard_confirm_s;

typedef enum {
  GHOSTTY_CLIPBOARD_REQUEST_PASTE,
  GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ,
  GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE,
  GHOSTTY_CLIPBOARD_REQUEST_KITTY_READ,
  GHOSTTY_CLIPBOARD_REQUEST_KITTY_WRITE,
  GHOSTTY_CLIPBOARD_REQUEST_LIST,
} ghostty_clipboard_request_e;

// apprt.ClipboardReadResult
typedef enum {
  GHOSTTY_CLIPBOARD_READ_STARTED,
  GHOSTTY_CLIPBOARD_READ_UNAVAILABLE,
  GHOSTTY_CLIPBOARD_READ_UNSUPPORTED,
} ghostty_clipboard_read_result_e;

typedef enum {
  GHOSTTY_MOUSE_RELEASE,
  GHOSTTY_MOUSE_PRESS,
} ghostty_input_mouse_state_e;

typedef enum {
  GHOSTTY_MOUSE_UNKNOWN,
  GHOSTTY_MOUSE_LEFT,
  GHOSTTY_MOUSE_RIGHT,
  GHOSTTY_MOUSE_MIDDLE,
  GHOSTTY_MOUSE_FOUR,
  GHOSTTY_MOUSE_FIVE,
  GHOSTTY_MOUSE_SIX,
  GHOSTTY_MOUSE_SEVEN,
  GHOSTTY_MOUSE_EIGHT,
  GHOSTTY_MOUSE_NINE,
  GHOSTTY_MOUSE_TEN,
  GHOSTTY_MOUSE_ELEVEN,
} ghostty_input_mouse_button_e;

typedef enum {
  GHOSTTY_MOUSE_MOMENTUM_NONE,
  GHOSTTY_MOUSE_MOMENTUM_BEGAN,
  GHOSTTY_MOUSE_MOMENTUM_STATIONARY,
  GHOSTTY_MOUSE_MOMENTUM_CHANGED,
  GHOSTTY_MOUSE_MOMENTUM_ENDED,
  GHOSTTY_MOUSE_MOMENTUM_CANCELLED,
  GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN,
} ghostty_input_mouse_momentum_e;

typedef enum {
  GHOSTTY_COLOR_SCHEME_LIGHT = 0,
  GHOSTTY_COLOR_SCHEME_DARK = 1,
} ghostty_color_scheme_e;

// This is a packed struct (see src/input/mouse.zig) but the C standard
// afaik doesn't let us reliably define packed structs so we build it up
// from scratch.
typedef int ghostty_input_scroll_mods_t;

typedef enum {
  GHOSTTY_MODS_NONE = 0,
  GHOSTTY_MODS_SHIFT = 1 << 0,
  GHOSTTY_MODS_CTRL = 1 << 1,
  GHOSTTY_MODS_ALT = 1 << 2,
  GHOSTTY_MODS_SUPER = 1 << 3,
  GHOSTTY_MODS_CAPS = 1 << 4,
  GHOSTTY_MODS_NUM = 1 << 5,
  GHOSTTY_MODS_SHIFT_RIGHT = 1 << 6,
  GHOSTTY_MODS_CTRL_RIGHT = 1 << 7,
  GHOSTTY_MODS_ALT_RIGHT = 1 << 8,
  GHOSTTY_MODS_SUPER_RIGHT = 1 << 9,
} ghostty_input_mods_e;

typedef enum {
  GHOSTTY_BINDING_FLAGS_CONSUMED = 1 << 0,
  GHOSTTY_BINDING_FLAGS_ALL = 1 << 1,
  GHOSTTY_BINDING_FLAGS_GLOBAL = 1 << 2,
  GHOSTTY_BINDING_FLAGS_PERFORMABLE = 1 << 3,
} ghostty_binding_flags_e;

typedef enum {
  GHOSTTY_ACTION_RELEASE,
  GHOSTTY_ACTION_PRESS,
  GHOSTTY_ACTION_REPEAT,
} ghostty_input_action_e;

// Based on: https://www.w3.org/TR/uievents-code/
typedef enum {
  GHOSTTY_KEY_UNIDENTIFIED,

  // "Writing System Keys" § 3.1.1
  GHOSTTY_KEY_BACKQUOTE,
  GHOSTTY_KEY_BACKSLASH,
  GHOSTTY_KEY_BRACKET_LEFT,
  GHOSTTY_KEY_BRACKET_RIGHT,
  GHOSTTY_KEY_COMMA,
  GHOSTTY_KEY_DIGIT_0,
  GHOSTTY_KEY_DIGIT_1,
  GHOSTTY_KEY_DIGIT_2,
  GHOSTTY_KEY_DIGIT_3,
  GHOSTTY_KEY_DIGIT_4,
  GHOSTTY_KEY_DIGIT_5,
  GHOSTTY_KEY_DIGIT_6,
  GHOSTTY_KEY_DIGIT_7,
  GHOSTTY_KEY_DIGIT_8,
  GHOSTTY_KEY_DIGIT_9,
  GHOSTTY_KEY_EQUAL,
  GHOSTTY_KEY_INTL_BACKSLASH,
  GHOSTTY_KEY_INTL_RO,
  GHOSTTY_KEY_INTL_YEN,
  GHOSTTY_KEY_A,
  GHOSTTY_KEY_B,
  GHOSTTY_KEY_C,
  GHOSTTY_KEY_D,
  GHOSTTY_KEY_E,
  GHOSTTY_KEY_F,
  GHOSTTY_KEY_G,
  GHOSTTY_KEY_H,
  GHOSTTY_KEY_I,
  GHOSTTY_KEY_J,
  GHOSTTY_KEY_K,
  GHOSTTY_KEY_L,
  GHOSTTY_KEY_M,
  GHOSTTY_KEY_N,
  GHOSTTY_KEY_O,
  GHOSTTY_KEY_P,
  GHOSTTY_KEY_Q,
  GHOSTTY_KEY_R,
  GHOSTTY_KEY_S,
  GHOSTTY_KEY_T,
  GHOSTTY_KEY_U,
  GHOSTTY_KEY_V,
  GHOSTTY_KEY_W,
  GHOSTTY_KEY_X,
  GHOSTTY_KEY_Y,
  GHOSTTY_KEY_Z,
  GHOSTTY_KEY_MINUS,
  GHOSTTY_KEY_PERIOD,
  GHOSTTY_KEY_QUOTE,
  GHOSTTY_KEY_SEMICOLON,
  GHOSTTY_KEY_SLASH,

  // "Functional Keys" § 3.1.2
  GHOSTTY_KEY_ALT_LEFT,
  GHOSTTY_KEY_ALT_RIGHT,
  GHOSTTY_KEY_BACKSPACE,
  GHOSTTY_KEY_CAPS_LOCK,
  GHOSTTY_KEY_CONTEXT_MENU,
  GHOSTTY_KEY_CONTROL_LEFT,
  GHOSTTY_KEY_CONTROL_RIGHT,
  GHOSTTY_KEY_ENTER,
  GHOSTTY_KEY_META_LEFT,
  GHOSTTY_KEY_META_RIGHT,
  GHOSTTY_KEY_SHIFT_LEFT,
  GHOSTTY_KEY_SHIFT_RIGHT,
  GHOSTTY_KEY_SPACE,
  GHOSTTY_KEY_TAB,
  GHOSTTY_KEY_CONVERT,
  GHOSTTY_KEY_KANA_MODE,
  GHOSTTY_KEY_NON_CONVERT,

  // "Control Pad Section" § 3.2
  GHOSTTY_KEY_DELETE,
  GHOSTTY_KEY_END,
  GHOSTTY_KEY_HELP,
  GHOSTTY_KEY_HOME,
  GHOSTTY_KEY_INSERT,
  GHOSTTY_KEY_PAGE_DOWN,
  GHOSTTY_KEY_PAGE_UP,

  // "Arrow Pad Section" § 3.3
  GHOSTTY_KEY_ARROW_DOWN,
  GHOSTTY_KEY_ARROW_LEFT,
  GHOSTTY_KEY_ARROW_RIGHT,
  GHOSTTY_KEY_ARROW_UP,

  // "Numpad Section" § 3.4
  GHOSTTY_KEY_NUM_LOCK,
  GHOSTTY_KEY_NUMPAD_0,
  GHOSTTY_KEY_NUMPAD_1,
  GHOSTTY_KEY_NUMPAD_2,
  GHOSTTY_KEY_NUMPAD_3,
  GHOSTTY_KEY_NUMPAD_4,
  GHOSTTY_KEY_NUMPAD_5,
  GHOSTTY_KEY_NUMPAD_6,
  GHOSTTY_KEY_NUMPAD_7,
  GHOSTTY_KEY_NUMPAD_8,
  GHOSTTY_KEY_NUMPAD_9,
  GHOSTTY_KEY_NUMPAD_ADD,
  GHOSTTY_KEY_NUMPAD_BACKSPACE,
  GHOSTTY_KEY_NUMPAD_CLEAR,
  GHOSTTY_KEY_NUMPAD_CLEAR_ENTRY,
  GHOSTTY_KEY_NUMPAD_COMMA,
  GHOSTTY_KEY_NUMPAD_DECIMAL,
  GHOSTTY_KEY_NUMPAD_DIVIDE,
  GHOSTTY_KEY_NUMPAD_ENTER,
  GHOSTTY_KEY_NUMPAD_EQUAL,
  GHOSTTY_KEY_NUMPAD_MEMORY_ADD,
  GHOSTTY_KEY_NUMPAD_MEMORY_CLEAR,
  GHOSTTY_KEY_NUMPAD_MEMORY_RECALL,
  GHOSTTY_KEY_NUMPAD_MEMORY_STORE,
  GHOSTTY_KEY_NUMPAD_MEMORY_SUBTRACT,
  GHOSTTY_KEY_NUMPAD_MULTIPLY,
  GHOSTTY_KEY_NUMPAD_PAREN_LEFT,
  GHOSTTY_KEY_NUMPAD_PAREN_RIGHT,
  GHOSTTY_KEY_NUMPAD_SUBTRACT,
  GHOSTTY_KEY_NUMPAD_SEPARATOR,
  GHOSTTY_KEY_NUMPAD_UP,
  GHOSTTY_KEY_NUMPAD_DOWN,
  GHOSTTY_KEY_NUMPAD_RIGHT,
  GHOSTTY_KEY_NUMPAD_LEFT,
  GHOSTTY_KEY_NUMPAD_BEGIN,
  GHOSTTY_KEY_NUMPAD_HOME,
  GHOSTTY_KEY_NUMPAD_END,
  GHOSTTY_KEY_NUMPAD_INSERT,
  GHOSTTY_KEY_NUMPAD_DELETE,
  GHOSTTY_KEY_NUMPAD_PAGE_UP,
  GHOSTTY_KEY_NUMPAD_PAGE_DOWN,

  // "Function Section" § 3.5
  GHOSTTY_KEY_ESCAPE,
  GHOSTTY_KEY_F1,
  GHOSTTY_KEY_F2,
  GHOSTTY_KEY_F3,
  GHOSTTY_KEY_F4,
  GHOSTTY_KEY_F5,
  GHOSTTY_KEY_F6,
  GHOSTTY_KEY_F7,
  GHOSTTY_KEY_F8,
  GHOSTTY_KEY_F9,
  GHOSTTY_KEY_F10,
  GHOSTTY_KEY_F11,
  GHOSTTY_KEY_F12,
  GHOSTTY_KEY_F13,
  GHOSTTY_KEY_F14,
  GHOSTTY_KEY_F15,
  GHOSTTY_KEY_F16,
  GHOSTTY_KEY_F17,
  GHOSTTY_KEY_F18,
  GHOSTTY_KEY_F19,
  GHOSTTY_KEY_F20,
  GHOSTTY_KEY_F21,
  GHOSTTY_KEY_F22,
  GHOSTTY_KEY_F23,
  GHOSTTY_KEY_F24,
  GHOSTTY_KEY_F25,
  GHOSTTY_KEY_FN,
  GHOSTTY_KEY_FN_LOCK,
  GHOSTTY_KEY_PRINT_SCREEN,
  GHOSTTY_KEY_SCROLL_LOCK,
  GHOSTTY_KEY_PAUSE,

  // "Media Keys" § 3.6
  GHOSTTY_KEY_BROWSER_BACK,
  GHOSTTY_KEY_BROWSER_FAVORITES,
  GHOSTTY_KEY_BROWSER_FORWARD,
  GHOSTTY_KEY_BROWSER_HOME,
  GHOSTTY_KEY_BROWSER_REFRESH,
  GHOSTTY_KEY_BROWSER_SEARCH,
  GHOSTTY_KEY_BROWSER_STOP,
  GHOSTTY_KEY_EJECT,
  GHOSTTY_KEY_LAUNCH_APP_1,
  GHOSTTY_KEY_LAUNCH_APP_2,
  GHOSTTY_KEY_LAUNCH_MAIL,
  GHOSTTY_KEY_MEDIA_PLAY_PAUSE,
  GHOSTTY_KEY_MEDIA_SELECT,
  GHOSTTY_KEY_MEDIA_STOP,
  GHOSTTY_KEY_MEDIA_TRACK_NEXT,
  GHOSTTY_KEY_MEDIA_TRACK_PREVIOUS,
  GHOSTTY_KEY_POWER,
  GHOSTTY_KEY_SLEEP,
  GHOSTTY_KEY_AUDIO_VOLUME_DOWN,
  GHOSTTY_KEY_AUDIO_VOLUME_MUTE,
  GHOSTTY_KEY_AUDIO_VOLUME_UP,
  GHOSTTY_KEY_WAKE_UP,

  // "Legacy, Non-standard, and Special Keys" § 3.7
  GHOSTTY_KEY_COPY,
  GHOSTTY_KEY_CUT,
  GHOSTTY_KEY_PASTE,
} ghostty_input_key_e;

typedef struct {
  ghostty_input_action_e action;
  ghostty_input_mods_e mods;
  ghostty_input_mods_e consumed_mods;
  // The platform's native keycode: a Mac virtual keycode on macOS, and on
  // iOS the USB HID keyboard usage that UIKit reports as UIKey.keyCode
  // (UIKeyboardHIDUsage, for example 0x04 for A).
  uint32_t keycode;
  const char* GHOSTTY_NULLABLE text;
  uint32_t unshifted_codepoint;
  bool composing;
} ghostty_input_key_s;

typedef enum {
  GHOSTTY_TRIGGER_PHYSICAL,
  GHOSTTY_TRIGGER_UNICODE,
  GHOSTTY_TRIGGER_CATCH_ALL,
} ghostty_input_trigger_tag_e;

typedef union {
  ghostty_input_key_e physical;
  uint32_t unicode;
  // catch_all has no payload
} ghostty_input_trigger_key_u;

typedef struct {
  ghostty_input_trigger_tag_e tag;
  ghostty_input_trigger_key_u key;
  ghostty_input_mods_e mods;
} ghostty_input_trigger_s;

typedef struct {
  const char* action_key;
  const char* action;
  const char* title;
  const char* description;
} ghostty_command_s;

typedef enum {
  GHOSTTY_BUILD_MODE_DEBUG,
  GHOSTTY_BUILD_MODE_RELEASE_SAFE,
  GHOSTTY_BUILD_MODE_RELEASE_FAST,
  GHOSTTY_BUILD_MODE_RELEASE_SMALL,
} ghostty_build_mode_e;

typedef struct {
  ghostty_build_mode_e build_mode;
  const char* version;
  uintptr_t version_len;
} ghostty_info_s;

typedef struct {
  const char* message;
} ghostty_diagnostic_s;

typedef struct {
  const char* GHOSTTY_NULLABLE ptr;
  uintptr_t len;
  bool sentinel;
} ghostty_string_s;

typedef struct {
  const char* GHOSTTY_NULL_UNSPECIFIED path;
  uintptr_t line;
} ghostty_config_source_s;

typedef struct {
  double tl_px_x;
  double tl_px_y;
  uint32_t offset_start;
  uint32_t offset_len;
  const char* GHOSTTY_NULL_UNSPECIFIED text;
  uintptr_t text_len;
} ghostty_text_s;

typedef enum {
  GHOSTTY_POINT_ACTIVE,
  GHOSTTY_POINT_VIEWPORT,
  GHOSTTY_POINT_SCREEN,
  GHOSTTY_POINT_SURFACE,
} ghostty_point_tag_e;

typedef enum {
  GHOSTTY_POINT_COORD_EXACT,
  GHOSTTY_POINT_COORD_TOP_LEFT,
  GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
} ghostty_point_coord_e;

typedef struct {
  ghostty_point_tag_e tag;
  ghostty_point_coord_e coord;
  uint32_t x;
  uint32_t y;
} ghostty_point_s;

typedef struct {
  ghostty_point_s top_left;
  ghostty_point_s bottom_right;
  bool rectangle;
} ghostty_selection_s;

typedef struct {
  const char* key;
  const char* value;
} ghostty_env_var_s;

typedef struct {
  void* GHOSTTY_NULLABLE nsview;
} ghostty_platform_macos_s;

typedef struct {
  void* GHOSTTY_NULLABLE uiview;
} ghostty_platform_ios_s;

typedef union {
  ghostty_platform_macos_s macos;
  ghostty_platform_ios_s ios;
} ghostty_platform_u;

typedef enum {
  GHOSTTY_SURFACE_CONTEXT_WINDOW = 0,
  GHOSTTY_SURFACE_CONTEXT_TAB = 1,
  GHOSTTY_SURFACE_CONTEXT_SPLIT = 2,
} ghostty_surface_context_e;

// Who owns the terminal byte stream of a surface.
//
// EXEC: Ghostty starts the command in a pty it owns (the default).
//
// MANUAL: the embedder owns the byte stream, for example a session host
// that owns the pty on another machine. Ghostty starts no subprocess,
// opens no pty and runs no read thread; command, working_directory and
// env_vars are ignored. Output arrives through
// ghostty_surface_process_output. Everything Ghostty would write to a
// pty goes to io_write_cb: encoded user input and the replies the parser
// generates (device attributes, status reports, ...). Kitty graphics
// load only in-band (t=d) data: file, temporary file and shared memory
// names in remote output do not name anything on this machine.
//
// MANUAL_MIRROR: like MANUAL, for a surface that mirrors the output of
// another terminal core that owns the terminal protocol. That core
// answers queries, so Ghostty drops every reply it would generate in
// answer to the output (DA, DSR, CPR, XTVERSION, DECRQM, DECRQSS,
// XTGETTCAP, Kitty keyboard and graphics replies, OSC 4/10/11/12 color
// replies, ENQ, CSI 21 t title reports, OSC 52 and OSC 5522 clipboard
// reads, OSC 5522 write status), and the size (mode 2048, CSI 14/16/18
// t), color scheme (mode 2031) and visibility (mode 2033) reports. Only
// user input reaches io_write_cb: keys, text, IME commits, paste
// (bracketed when the mirrored output enabled mode 2004), mouse reports
// (per the mirrored mouse modes) and focus reports (when the mirrored
// output enabled mode 1004). Clipboard writes (OSC 52 and OSC 5522)
// still reach the runtime's clipboard callbacks because they are not
// replies. The grid belongs to the owning core, so the clear_screen and
// reset binding actions do not change it and return false (not
// performed); the embedder asks the owner instead. The global `input`
// config is not sent; only an explicit initial_input is.
//
// In MANUAL mode the clear_screen action clears the local grid and, at a
// prompt, writes a form feed to io_write_cb in order with user input.
typedef enum {
  GHOSTTY_SURFACE_IO_EXEC = 0,
  GHOSTTY_SURFACE_IO_MANUAL = 1,
  GHOSTTY_SURFACE_IO_MANUAL_MIRROR = 2,
} ghostty_surface_io_mode_e;

// Receives bytes for the pty in the MANUAL and MANUAL_MIRROR modes:
// (io_write_userdata, bytes, length). The bytes are valid only during
// the call; copy them.
//
// Threading contract for a surface in a manual mode:
//
// - Call every surface function on the main (app) thread, including
//   ghostty_surface_set_size, except the output functions:
//   ghostty_surface_process_output, ghostty_surface_set_grid,
//   ghostty_surface_restore_snapshot, ghostty_surface_encode_snapshot
//   and ghostty_surface_screen_digest.
// - Call the output functions from one serial queue that is not the
//   main thread, in the order of the owner's byte stream.
// - Never wait synchronously for that queue from the main thread or from
//   io_write_cb. Output parsing can wait for the main thread to drain
//   the app mailbox (ghostty_app_tick), so such a wait can deadlock.
// - Stop calling ghostty_surface_process_output, and let every call
//   return, before ghostty_surface_free.
//
// Blocking: no surface function waits for the renderer thread or for a
// GPU completion, except ghostty_surface_draw (a synchronous draw that
// waits for a free frame) and ghostty_surface_free (it joins the
// renderer thread). ghostty_surface_process_output, set_grid, set_size,
// set_content_scale, set_focus, set_occlusion, update_config and font
// size changes post their renderer work and return: when the renderer is
// behind, its mailbox grows instead of blocking, and a newer size, focus
// or visibility replaces an older pending one. The remaining waits are
// short lock holds and one queue:
// - The terminal lock. The renderer thread holds it while it copies the
//   terminal state for a frame (CPU work), and the output queue holds it
//   for one 64 KiB slice of output, one snapshot restore swap or history
//   page, one snapshot encode, or one screen digest. Main thread input and resize calls
//   take it. One exception reaches the GPU: when Kitty image placements
//   changed (or a snapshot was restored), the frame copy also takes the
//   draw lock, which a synchronous draw (ghostty_surface_draw, or the
//   layer's display pass on the main thread) holds while it waits for a
//   free frame.
// - The termio mailbox. Configuration changes and replies that a
//   manual surface does not handle on the caller's thread go to the
//   surface's IO thread, which never waits for the renderer.
// - The app mailbox. Output parsing that messages the app (title, bell,
//   clipboard, ...) waits while that mailbox is full, until the main
//   thread drains it in ghostty_app_tick (see the deadlock rule above).
//
// io_write_cb is called:
//
// - Synchronously, before the input call returns, on the thread that
//   called ghostty_surface_key, ghostty_surface_text,
//   ghostty_surface_text_input, ghostty_surface_mouse_*,
//   ghostty_surface_set_focus or ghostty_surface_binding_action
//   (clear_screen in MANUAL mode), and ghostty_surface_set_size for the
//   MANUAL mode 2048 size report. That is the main thread.
// - MANUAL mode only, on the main thread from ghostty_app_tick: replies
//   the surface sends for the parser (CSI 21 t title reports, OSC 52
//   clipboard reads, OSC 5522 clipboard replies and write status).
// - On the surface's IO thread: initial_input, and in MANUAL mode only,
//   the parser's direct replies (DA, DSR, ...) and the color scheme and
//   visibility reports.
//
// Calls for one surface never overlap. The callback may run while
// Ghostty holds the surface's terminal lock, so it must not call back
// into the surface. It can be called until ghostty_surface_free returns.
typedef void (*ghostty_io_write_cb)(void* GHOSTTY_NULLABLE,
                                    const char*,
                                    uintptr_t);

// Font binding actions reported after Ghostty applied them (increase,
// decrease, reset, set). The callback runs synchronously on the surface's
// GUI thread and must not free or reenter the surface.
typedef enum {
  GHOSTTY_FONT_SIZE_ACTION_INCREASE = 0,
  GHOSTTY_FONT_SIZE_ACTION_DECREASE = 1,
  GHOSTTY_FONT_SIZE_ACTION_RESET = 2,
  GHOSTTY_FONT_SIZE_ACTION_SET = 3,
} ghostty_font_size_action_e;
// Whether `len` bytes of `text` (not NUL-terminated), a regex link under the
// pointer, are a link. False: no hover underline, no pointer change, no
// mouse-over-link and no open. OSC 8 links and always-highlighted links are
// not asked. Called on the renderer thread and on the app thread with the
// terminal lock held, so it answers from what it already knows and never
// calls into Ghostty; to change an answer, the embedder sends the pointer
// position again (ghostty_surface_mouse_pos) or refreshes.
typedef bool (*ghostty_surface_link_filter_cb)(void* GHOSTTY_NULLABLE userdata,
                                               const char* text,
                                               uintptr_t len);
typedef void (*ghostty_font_size_action_cb)(
    void* GHOSTTY_NULLABLE userdata,
    ghostty_font_size_action_e action,
    float previous_points,
    float current_points,
    bool previous_adjusted,
    bool current_adjusted);

typedef struct {
  ghostty_platform_e platform_tag;
  ghostty_platform_u platform;
  void* GHOSTTY_NULLABLE userdata;
  double scale_factor;
  float font_size;
  const char* GHOSTTY_NULLABLE working_directory;
  const char* GHOSTTY_NULLABLE command;
  ghostty_env_var_s* GHOSTTY_NULLABLE env_vars;
  size_t env_var_count;
  const char* GHOSTTY_NULLABLE initial_input;
  bool wait_after_command;
  ghostty_surface_context_e context;
  // See ghostty_surface_io_mode_e. Surfaces that Ghostty asks the
  // embedder to create (new tab or split actions) do not inherit these
  // fields; they start in EXEC mode.
  ghostty_surface_io_mode_e io_mode;
  ghostty_io_write_cb GHOSTTY_NULLABLE io_write_cb;
  void* GHOSTTY_NULLABLE io_write_userdata;
} ghostty_surface_config_s;

typedef struct {
  uint16_t columns;
  uint16_t rows;
  uint32_t width_px;
  uint32_t height_px;
  uint32_t cell_width_px;
  uint32_t cell_height_px;
} ghostty_surface_size_s;

// Grid geometry in the embedder's logical (point) coordinates. The cursor
// fields name the canonical cursor cell (a wide glyph's lead) and are zero
// with cursor_in_viewport false when the cursor is scrolled out of view.
typedef struct {
  uint16_t columns;
  uint16_t rows;
  uint16_t cursor_column;
  uint16_t cursor_row;
  uint16_t cursor_width_cells;
  bool cursor_in_viewport;
  double cell_width;
  double cell_height;
  double padding_left;
  double padding_top;
  // The alternate screen is active (a full-screen program).
  bool alternate_screen;
} ghostty_surface_grid_metrics_s;

// The terminal grid of a surface, see ghostty_surface_grid.
typedef struct {
  // True after ghostty_surface_set_grid locked the grid.
  bool locked;
  uint16_t columns;
  uint16_t rows;
  // The generation of the last accepted ghostty_surface_set_grid, 0
  // while the grid is not locked.
  uint64_t generation;
} ghostty_surface_grid_s;

// The length-independent part of a surface's screen digest, see
// ghostty_surface_screen_digest.
#define GHOSTTY_SURFACE_SCREEN_DIGEST_VERSION 1
typedef struct {
  // The digest algorithm version, GHOSTTY_SURFACE_SCREEN_DIGEST_VERSION
  // (equal to GHOSTTY_TERMINAL_SCREEN_DIGEST_VERSION).
  uint32_t version;
  // The active screen is the alternate screen.
  bool alternate;
  // The active screen's grid.
  uint16_t columns;
  uint16_t rows;
  // The cursor within the active area (not the viewport).
  uint16_t cursor_x;
  uint16_t cursor_y;
} ghostty_surface_screen_digest_s;

// The most curve samples a ghostty_color_transition_s carries.
#define GHOSTTY_COLOR_TRANSITION_MAX_SAMPLES 64

// Where a color transition mixes two colors.
typedef enum {
  GHOSTTY_COLOR_TRANSITION_OKLAB = 0,
  GHOSTTY_COLOR_TRANSITION_SRGB = 1,
} ghostty_color_transition_space_e;

// How a surface's colors animate when a config change sets them, see
// ghostty_surface_set_color_transition.
typedef struct {
  // Seconds; 0 or less is instant.
  double duration;
  ghostty_color_transition_space_e space;
  // Curve progress at sample_count evenly spaced time fractions, from 0
  // (the first sample) to 1 (the last). Fewer than 2 samples: linear.
  // At most GHOSTTY_COLOR_TRANSITION_MAX_SAMPLES are read.
  uint32_t sample_count;
  float samples[GHOSTTY_COLOR_TRANSITION_MAX_SAMPLES];
} ghostty_color_transition_s;

// Renderer frame counters, see ghostty_surface_render_counters.
typedef struct {
  // Frames drawn.
  uint64_t frames;
  // Frame updates that rebuilt at least one row of cells.
  uint64_t cell_rebuilds;
  // Frames drawn while a color transition ran.
  uint64_t blend_frames;
  // Frame updates, whether or not they rebuilt cells.
  uint64_t frame_updates;
  // Full rebuilds (every row) by cause: the terminal's palette changed
  // (OSC 4, a snapshot restore), the config changed what cells hold (not
  // only colors), a new font grid, anything else (resize, screen clear).
  uint64_t full_palette;
  uint64_t full_config;
  uint64_t full_font;
  uint64_t full_other;
  // Full rebuilds because the drawn terminal changed (a snapshot restore
  // swapped it, the reflow preview started or ended), or its grid size.
  uint64_t full_swap;
  uint64_t full_resize;
  // macOS: Core Animation display passes of the surface's layer. Host-sized
  // surfaces (ghostty_surface_set_host_sized), per display pass of a new
  // size: frames the main thread drew itself (the first frame,
  // or a surface that is not host-sized), frames the renderer thread drew at
  // the new size with cells rebuilt for it and the pass presented in its
  // transaction, and passes that kept the last frame because that frame was
  // not ready within 4 ms of the size change (it lands at the next pass).
  uint64_t host_display_passes;
  // ghostty_surface_present_host_frame calls.
  uint64_t host_present_calls;
  uint64_t host_main_draws;
  uint64_t host_fresh_presents;
  uint64_t host_late_presents;
  // Content-only frames of a host-sized surface (the drawable size
  // unchanged) that went to the screen from the renderer's GPU completion
  // thread, in their own Core Animation transaction, without the main thread.
  uint64_t host_off_main_presents;
  // Wakes of the surface's threads by source, for what a surface costs
  // while it is hidden. Renderer thread: its wakeup async (output, mailbox
  // messages, a cursor tick that draws), its draw-now async (the display
  // link), and its cursor blink, animation and scrollback-compression
  // timers. Termio thread: its wakeup async (mailbox messages) and its
  // timers (resize coalesce, synchronized-output reset, selection scroll).
  uint64_t renderer_wakeups;
  uint64_t renderer_draw_now;
  uint64_t renderer_cursor_timer_fires;
  uint64_t renderer_animation_timer_fires;
  uint64_t renderer_compression_timer_fires;
  uint64_t io_wakeups;
  uint64_t io_timer_fires;
  // Frames that found every buffer of the swap chain in use (the GPU draws
  // into it, the layer shows it, it waits to be shown, or the system still
  // reads it) and waited for one, at most 4 ms. Of those: frames put off to
  // the next display refresh, and frames that got a new buffer in place of
  // one that stayed in use, because the main thread drew them or no other
  // frame was on its way for 50 ms. A replaced buffer is freed once its last
  // use ends; with three of those left, the frame is drawn into a buffer that
  // is still in use after 100 ms, never the one the layer shows.
  uint64_t renderer_buffer_waits;
  uint64_t renderer_frames_put_off;
  uint64_t renderer_overdue_draws;
} ghostty_surface_render_counters_s;

// Config types

// config.Path
typedef struct {
  const char* GHOSTTY_NULL_UNSPECIFIED path;
  bool optional;
} ghostty_config_path_s;

// config.Color
typedef struct {
  uint8_t r;
  uint8_t g;
  uint8_t b;
} ghostty_config_color_s;

// config.WindowPadding.C (window-padding-x, window-padding-y), in points
typedef struct {
  uint32_t top_left;
  uint32_t bottom_right;
} ghostty_config_window_padding_s;

// config.ColorList
typedef struct {
  const ghostty_config_color_s* GHOSTTY_NULL_UNSPECIFIED colors;
  size_t len;
} ghostty_config_color_list_s;

// config.RepeatableCommand
typedef struct {
  const ghostty_command_s* GHOSTTY_NULL_UNSPECIFIED commands;
  size_t len;
} ghostty_config_command_list_s;

// config.Palette
typedef struct {
  ghostty_config_color_s colors[256];
} ghostty_config_palette_s;

// config.QuickTerminalSize
typedef enum {
  GHOSTTY_QUICK_TERMINAL_SIZE_NONE,
  GHOSTTY_QUICK_TERMINAL_SIZE_PERCENTAGE,
  GHOSTTY_QUICK_TERMINAL_SIZE_PIXELS,
} ghostty_quick_terminal_size_tag_e;

typedef union {
  float percentage;
  uint32_t pixels;
} ghostty_quick_terminal_size_value_u;

typedef struct {
  ghostty_quick_terminal_size_tag_e tag;
  ghostty_quick_terminal_size_value_u value;
} ghostty_quick_terminal_size_s;

typedef struct {
  ghostty_quick_terminal_size_s primary;
  ghostty_quick_terminal_size_s secondary;
} ghostty_config_quick_terminal_size_s;

// config.Fullscreen
typedef enum {
  GHOSTTY_CONFIG_FULLSCREEN_FALSE,
  GHOSTTY_CONFIG_FULLSCREEN_TRUE,
  GHOSTTY_CONFIG_FULLSCREEN_NON_NATIVE,
  GHOSTTY_CONFIG_FULLSCREEN_NON_NATIVE_VISIBLE_MENU,
  GHOSTTY_CONFIG_FULLSCREEN_NON_NATIVE_PADDED_NOTCH,
} ghostty_config_fullscreen_e;

// apprt.Target.Key
typedef enum {
  GHOSTTY_TARGET_APP,
  GHOSTTY_TARGET_SURFACE,
} ghostty_target_tag_e;

typedef union {
  ghostty_surface_t GHOSTTY_NULLABLE surface;
} ghostty_target_u;

typedef struct {
  ghostty_target_tag_e tag;
  ghostty_target_u target;
} ghostty_target_s;

// apprt.action.SplitDirection
typedef enum {
  GHOSTTY_SPLIT_DIRECTION_RIGHT,
  GHOSTTY_SPLIT_DIRECTION_DOWN,
  GHOSTTY_SPLIT_DIRECTION_LEFT,
  GHOSTTY_SPLIT_DIRECTION_UP,
} ghostty_action_split_direction_e;

// apprt.action.GotoSplit
typedef enum {
  GHOSTTY_GOTO_SPLIT_PREVIOUS,
  GHOSTTY_GOTO_SPLIT_NEXT,
  GHOSTTY_GOTO_SPLIT_UP,
  GHOSTTY_GOTO_SPLIT_LEFT,
  GHOSTTY_GOTO_SPLIT_DOWN,
  GHOSTTY_GOTO_SPLIT_RIGHT,
} ghostty_action_goto_split_e;

// apprt.action.GotoWindow
typedef enum {
  GHOSTTY_GOTO_WINDOW_PREVIOUS,
  GHOSTTY_GOTO_WINDOW_NEXT,
} ghostty_action_goto_window_e;

// apprt.action.ResizeSplit.Direction
typedef enum {
  GHOSTTY_RESIZE_SPLIT_UP,
  GHOSTTY_RESIZE_SPLIT_DOWN,
  GHOSTTY_RESIZE_SPLIT_LEFT,
  GHOSTTY_RESIZE_SPLIT_RIGHT,
} ghostty_action_resize_split_direction_e;

// apprt.action.ResizeSplit
typedef struct {
  uint16_t amount;
  ghostty_action_resize_split_direction_e direction;
} ghostty_action_resize_split_s;

// apprt.action.MoveTab
typedef struct {
  ssize_t amount;
} ghostty_action_move_tab_s;

// apprt.action.GotoTab
typedef enum {
  GHOSTTY_GOTO_TAB_PREVIOUS = -1,
  GHOSTTY_GOTO_TAB_NEXT = -2,
  GHOSTTY_GOTO_TAB_LAST = -3,
} ghostty_action_goto_tab_e;

// apprt.action.Fullscreen
typedef enum {
  GHOSTTY_FULLSCREEN_NATIVE,
  GHOSTTY_FULLSCREEN_MACOS_NON_NATIVE,
  GHOSTTY_FULLSCREEN_MACOS_NON_NATIVE_VISIBLE_MENU,
  GHOSTTY_FULLSCREEN_MACOS_NON_NATIVE_PADDED_NOTCH,
} ghostty_action_fullscreen_e;

// apprt.action.FloatWindow
typedef enum {
  GHOSTTY_FLOAT_WINDOW_ON,
  GHOSTTY_FLOAT_WINDOW_OFF,
  GHOSTTY_FLOAT_WINDOW_TOGGLE,
} ghostty_action_float_window_e;

// apprt.action.SecureInput
typedef enum {
  GHOSTTY_SECURE_INPUT_ON,
  GHOSTTY_SECURE_INPUT_OFF,
  GHOSTTY_SECURE_INPUT_TOGGLE,
} ghostty_action_secure_input_e;

// apprt.action.Inspector
typedef enum {
  GHOSTTY_INSPECTOR_TOGGLE,
  GHOSTTY_INSPECTOR_SHOW,
  GHOSTTY_INSPECTOR_HIDE,
} ghostty_action_inspector_e;

// apprt.action.ExportTerminalIO.C
typedef struct {
  const char* contents;
  size_t len;
} ghostty_action_export_terminal_io_s;

// apprt.action.QuitTimer
typedef enum {
  GHOSTTY_QUIT_TIMER_START,
  GHOSTTY_QUIT_TIMER_STOP,
} ghostty_action_quit_timer_e;

// apprt.action.Readonly
typedef enum {
  GHOSTTY_READONLY_OFF,
  GHOSTTY_READONLY_ON,
} ghostty_action_readonly_e;

// apprt.action.DesktopNotification.C
typedef struct {
  const char* title;
  const char* body;
} ghostty_action_desktop_notification_s;

// apprt.action.SetTitle.C
typedef struct {
  const char* title;
} ghostty_action_set_title_s;

// apprt.action.PromptTitle
typedef enum {
  GHOSTTY_PROMPT_TITLE_SURFACE,
  GHOSTTY_PROMPT_TITLE_TAB,
  GHOSTTY_PROMPT_TITLE_WINDOW,
} ghostty_action_prompt_title_e;

// apprt.action.Pwd.C
typedef struct {
  const char* pwd;
} ghostty_action_pwd_s;

// apprt.action.OpenConfig
typedef enum {
  // Open the config in the OS default editor.
  GHOSTTY_ACTION_OPEN_CONFIG_OS_OPEN,
  // Open the config in a new window using $EDITOR or $VISUAL
  GHOSTTY_ACTION_OPEN_CONFIG_NEW_WINDOW,
} ghostty_action_open_config_e;

// terminal.MouseShape
typedef enum {
  GHOSTTY_MOUSE_SHAPE_DEFAULT,
  GHOSTTY_MOUSE_SHAPE_CONTEXT_MENU,
  GHOSTTY_MOUSE_SHAPE_HELP,
  GHOSTTY_MOUSE_SHAPE_POINTER,
  GHOSTTY_MOUSE_SHAPE_PROGRESS,
  GHOSTTY_MOUSE_SHAPE_WAIT,
  GHOSTTY_MOUSE_SHAPE_CELL,
  GHOSTTY_MOUSE_SHAPE_CROSSHAIR,
  GHOSTTY_MOUSE_SHAPE_TEXT,
  GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT,
  GHOSTTY_MOUSE_SHAPE_ALIAS,
  GHOSTTY_MOUSE_SHAPE_COPY,
  GHOSTTY_MOUSE_SHAPE_MOVE,
  GHOSTTY_MOUSE_SHAPE_NO_DROP,
  GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED,
  GHOSTTY_MOUSE_SHAPE_GRAB,
  GHOSTTY_MOUSE_SHAPE_GRABBING,
  GHOSTTY_MOUSE_SHAPE_ALL_SCROLL,
  GHOSTTY_MOUSE_SHAPE_COL_RESIZE,
  GHOSTTY_MOUSE_SHAPE_ROW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_N_RESIZE,
  GHOSTTY_MOUSE_SHAPE_E_RESIZE,
  GHOSTTY_MOUSE_SHAPE_S_RESIZE,
  GHOSTTY_MOUSE_SHAPE_W_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NE_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_SE_RESIZE,
  GHOSTTY_MOUSE_SHAPE_SW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_EW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NS_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NESW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NWSE_RESIZE,
  GHOSTTY_MOUSE_SHAPE_ZOOM_IN,
  GHOSTTY_MOUSE_SHAPE_ZOOM_OUT,
} ghostty_action_mouse_shape_e;

// apprt.action.MouseVisibility
typedef enum {
  GHOSTTY_MOUSE_VISIBLE,
  GHOSTTY_MOUSE_HIDDEN,
} ghostty_action_mouse_visibility_e;

// apprt.action.MouseOverLink
typedef struct {
  const char* url;
  size_t len;
} ghostty_action_mouse_over_link_s;

// apprt.action.SizeLimit
typedef struct {
  uint32_t min_width;
  uint32_t min_height;
  uint32_t max_width;
  uint32_t max_height;
} ghostty_action_size_limit_s;

// apprt.action.InitialSize
typedef struct {
  uint32_t width;
  uint32_t height;
} ghostty_action_initial_size_s;

// apprt.action.ResizeWindow
typedef struct {
  uint32_t width;
  uint32_t height;
} ghostty_action_resize_window_s;

// apprt.action.CellSize
typedef struct {
  uint32_t width;
  uint32_t height;
} ghostty_action_cell_size_s;

// renderer.Health
typedef enum {
  GHOSTTY_RENDERER_HEALTH_HEALTHY,
  GHOSTTY_RENDERER_HEALTH_UNHEALTHY,
} ghostty_action_renderer_health_e;

// apprt.action.KeySequence
typedef struct {
  bool active;
  ghostty_input_trigger_s trigger;
} ghostty_action_key_sequence_s;

// apprt.action.KeyTable.Tag
typedef enum {
  GHOSTTY_KEY_TABLE_ACTIVATE,
  GHOSTTY_KEY_TABLE_DEACTIVATE,
  GHOSTTY_KEY_TABLE_DEACTIVATE_ALL,
} ghostty_action_key_table_tag_e;

// apprt.action.KeyTable.CValue
typedef union {
  struct {
    const char *name;
    size_t len;
  } activate;
} ghostty_action_key_table_u;

// apprt.action.KeyTable.C
typedef struct {
  ghostty_action_key_table_tag_e tag;
  ghostty_action_key_table_u value;
} ghostty_action_key_table_s;

// apprt.action.ColorKind
typedef enum {
  GHOSTTY_ACTION_COLOR_KIND_FOREGROUND = -1,
  GHOSTTY_ACTION_COLOR_KIND_BACKGROUND = -2,
  GHOSTTY_ACTION_COLOR_KIND_CURSOR = -3,
} ghostty_action_color_kind_e;

// apprt.action.ColorChange
typedef struct {
  ghostty_action_color_kind_e kind;
  uint8_t r;
  uint8_t g;
  uint8_t b;
} ghostty_action_color_change_s;

// apprt.action.ConfigChange
typedef struct {
  ghostty_config_t config;
} ghostty_action_config_change_s;

// apprt.action.ReloadConfig
typedef struct {
  bool soft;
} ghostty_action_reload_config_s;

// apprt.action.WindowTheme
typedef enum {
  GHOSTTY_ACTION_WINDOW_THEME_CONFIG,
  GHOSTTY_ACTION_WINDOW_THEME_SYSTEM,
  GHOSTTY_ACTION_WINDOW_THEME_LIGHT,
  GHOSTTY_ACTION_WINDOW_THEME_DARK,
} ghostty_action_window_theme_e;

// apprt.action.OpenUrlKind
typedef enum {
  GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN,
  GHOSTTY_ACTION_OPEN_URL_KIND_TEXT,
  GHOSTTY_ACTION_OPEN_URL_KIND_HTML,
  GHOSTTY_ACTION_OPEN_URL_KIND_OSC8,
} ghostty_action_open_url_kind_e;

// apprt.action.OpenUrl.C
typedef struct {
  ghostty_action_open_url_kind_e kind;
  const char* url;
  uintptr_t len;
} ghostty_action_open_url_s;

// apprt.action.CloseTabMode
typedef enum {
  GHOSTTY_ACTION_CLOSE_TAB_MODE_THIS,
  GHOSTTY_ACTION_CLOSE_TAB_MODE_OTHER,
  GHOSTTY_ACTION_CLOSE_TAB_MODE_RIGHT,
} ghostty_action_close_tab_mode_e;

// apprt.surface.Message.ChildExited
typedef struct {
  uint32_t exit_code;
  uint64_t timetime_ms;
} ghostty_surface_message_childexited_s;

// terminal.osc.Command.ProgressReport.State
typedef enum {
  GHOSTTY_PROGRESS_STATE_REMOVE,
  GHOSTTY_PROGRESS_STATE_SET,
  GHOSTTY_PROGRESS_STATE_ERROR,
  GHOSTTY_PROGRESS_STATE_INDETERMINATE,
  GHOSTTY_PROGRESS_STATE_PAUSE,
} ghostty_action_progress_report_state_e;

// terminal.osc.Command.ProgressReport.C
typedef struct {
  ghostty_action_progress_report_state_e state;
  // -1 if no progress was reported, otherwise 0-100 indicating percent
  // completeness.
  int8_t progress;
} ghostty_action_progress_report_s;

// apprt.action.CommandFinished.C
typedef struct {
  // -1 if no exit code was reported, otherwise 0-255
  int16_t exit_code;
  // number of nanoseconds that command was running for
  uint64_t duration;
} ghostty_action_command_finished_s;

// apprt.action.StartSearch.C
typedef struct {
  const char* needle;
} ghostty_action_start_search_s;

// apprt.action.SearchTotal
typedef struct {
  ssize_t total;
} ghostty_action_search_total_s;

// apprt.action.SearchSelected
typedef struct {
  ssize_t selected;
} ghostty_action_search_selected_s;

// terminal.Scrollbar
typedef struct {
  // Rows of the screen, its scrollback included.
  uint64_t total;
  // The viewport's top row (0 = the oldest row held).
  uint64_t offset;
  // The viewport's rows.
  uint64_t len;
  // Rows removed from the top so far: pruned to keep within the scrollback
  // limits, erased (CSI 3 J), or all of them (a reset, a snapshot restore).
  // It only goes up, and a rise of n moves the number of every row that is
  // left down by n. Two changes of the row numbers are not in it: a change of
  // the column count (the rows are numbered anew) and the older rows that a
  // snapshot's HISTORY phase puts back above the first. A screen without
  // scrollback (the alternate screen) reports 0, and the primary screen its
  // own count again after it.
  uint64_t dropped;
} ghostty_action_scrollbar_s;

// apprt.Action.Key
typedef enum {
  GHOSTTY_ACTION_QUIT,
  GHOSTTY_ACTION_NEW_WINDOW,
  GHOSTTY_ACTION_NEW_TAB,
  GHOSTTY_ACTION_CLOSE_TAB,
  GHOSTTY_ACTION_NEW_SPLIT,
  GHOSTTY_ACTION_CLOSE_ALL_WINDOWS,
  GHOSTTY_ACTION_TOGGLE_MAXIMIZE,
  GHOSTTY_ACTION_TOGGLE_FULLSCREEN,
  GHOSTTY_ACTION_TOGGLE_TAB_OVERVIEW,
  GHOSTTY_ACTION_TOGGLE_WINDOW_DECORATIONS,
  GHOSTTY_ACTION_TOGGLE_QUICK_TERMINAL,
  GHOSTTY_ACTION_TOGGLE_COMMAND_PALETTE,
  GHOSTTY_ACTION_TOGGLE_VISIBILITY,
  GHOSTTY_ACTION_TOGGLE_BACKGROUND_OPACITY,
  GHOSTTY_ACTION_MOVE_TAB,
  GHOSTTY_ACTION_GOTO_TAB,
  GHOSTTY_ACTION_GOTO_SPLIT,
  GHOSTTY_ACTION_GOTO_WINDOW,
  GHOSTTY_ACTION_RESIZE_SPLIT,
  GHOSTTY_ACTION_EQUALIZE_SPLITS,
  GHOSTTY_ACTION_TOGGLE_SPLIT_ZOOM,
  GHOSTTY_ACTION_PRESENT_TERMINAL,
  GHOSTTY_ACTION_SIZE_LIMIT,
  GHOSTTY_ACTION_RESET_WINDOW_SIZE,
  GHOSTTY_ACTION_INITIAL_SIZE,
  GHOSTTY_ACTION_CELL_SIZE,
  GHOSTTY_ACTION_SCROLLBAR,
  GHOSTTY_ACTION_RENDER,
  GHOSTTY_ACTION_INSPECTOR,
  GHOSTTY_ACTION_SHOW_GTK_INSPECTOR,
  GHOSTTY_ACTION_RENDER_INSPECTOR,
  GHOSTTY_ACTION_EXPORT_TERMINAL_IO,
  GHOSTTY_ACTION_DESKTOP_NOTIFICATION,
  GHOSTTY_ACTION_SET_TITLE,
  GHOSTTY_ACTION_SET_TAB_TITLE,
  GHOSTTY_ACTION_SET_WINDOW_TITLE,
  GHOSTTY_ACTION_PROMPT_TITLE,
  GHOSTTY_ACTION_PWD,
  GHOSTTY_ACTION_MOUSE_SHAPE,
  GHOSTTY_ACTION_MOUSE_VISIBILITY,
  GHOSTTY_ACTION_MOUSE_OVER_LINK,
  GHOSTTY_ACTION_RENDERER_HEALTH,
  GHOSTTY_ACTION_OPEN_CONFIG,
  GHOSTTY_ACTION_QUIT_TIMER,
  GHOSTTY_ACTION_FLOAT_WINDOW,
  GHOSTTY_ACTION_SECURE_INPUT,
  GHOSTTY_ACTION_KEY_SEQUENCE,
  GHOSTTY_ACTION_KEY_TABLE,
  GHOSTTY_ACTION_COLOR_CHANGE,
  GHOSTTY_ACTION_RELOAD_CONFIG,
  GHOSTTY_ACTION_CONFIG_CHANGE,
  GHOSTTY_ACTION_CLOSE_WINDOW,
  GHOSTTY_ACTION_RING_BELL,
  GHOSTTY_ACTION_SELECTION_CHANGED,
  GHOSTTY_ACTION_UNDO,
  GHOSTTY_ACTION_REDO,
  GHOSTTY_ACTION_CHECK_FOR_UPDATES,
  GHOSTTY_ACTION_OPEN_URL,
  GHOSTTY_ACTION_SHOW_CHILD_EXITED,
  GHOSTTY_ACTION_PROGRESS_REPORT,
  GHOSTTY_ACTION_SHOW_ON_SCREEN_KEYBOARD,
  GHOSTTY_ACTION_COMMAND_FINISHED,
  GHOSTTY_ACTION_START_SEARCH,
  GHOSTTY_ACTION_END_SEARCH,
  GHOSTTY_ACTION_SEARCH_TOTAL,
  GHOSTTY_ACTION_SEARCH_SELECTED,
  GHOSTTY_ACTION_READONLY,
  GHOSTTY_ACTION_COPY_TITLE_TO_CLIPBOARD,
  GHOSTTY_ACTION_MOVE_TAB_TO_NEW_WINDOW,
  GHOSTTY_ACTION_RESIZE_WINDOW,
  GHOSTTY_ACTION_SET_WINDOW_THEME,
} ghostty_action_tag_e;

typedef union {
  ghostty_action_split_direction_e new_split;
  ghostty_action_fullscreen_e toggle_fullscreen;
  ghostty_action_move_tab_s move_tab;
  ghostty_action_goto_tab_e goto_tab;
  ghostty_action_goto_split_e goto_split;
  ghostty_action_goto_window_e goto_window;
  ghostty_action_resize_split_s resize_split;
  ghostty_action_size_limit_s size_limit;
  ghostty_action_initial_size_s initial_size;
  ghostty_action_resize_window_s resize_window;
  ghostty_action_cell_size_s cell_size;
  ghostty_action_scrollbar_s scrollbar;
  ghostty_action_inspector_e inspector;
  ghostty_action_export_terminal_io_s export_terminal_io;
  ghostty_action_desktop_notification_s desktop_notification;
  ghostty_action_set_title_s set_title;
  ghostty_action_set_title_s set_tab_title;
  ghostty_action_prompt_title_e prompt_title;
  ghostty_action_pwd_s pwd;
  ghostty_action_mouse_shape_e mouse_shape;
  ghostty_action_mouse_visibility_e mouse_visibility;
  ghostty_action_mouse_over_link_s mouse_over_link;
  ghostty_action_renderer_health_e renderer_health;
  ghostty_action_quit_timer_e quit_timer;
  ghostty_action_float_window_e float_window;
  ghostty_action_secure_input_e secure_input;
  ghostty_action_key_sequence_s key_sequence;
  ghostty_action_key_table_s key_table;
  ghostty_action_color_change_s color_change;
  ghostty_action_reload_config_s reload_config;
  ghostty_action_config_change_s config_change;
  ghostty_action_open_url_s open_url;
  ghostty_action_close_tab_mode_e close_tab_mode;
  ghostty_surface_message_childexited_s child_exited;
  ghostty_action_progress_report_s progress_report;
  ghostty_action_command_finished_s command_finished;
  ghostty_action_start_search_s start_search;
  ghostty_action_search_total_s search_total;
  ghostty_action_search_selected_s search_selected;
  ghostty_action_readonly_e readonly;
  ghostty_action_open_config_e open_config;
  ghostty_action_window_theme_e set_window_theme;
} ghostty_action_u;

typedef struct {
  ghostty_action_tag_e tag;
  ghostty_action_u action;
} ghostty_action_s;

typedef void (*ghostty_runtime_wakeup_cb)(void* GHOSTTY_NULLABLE);
typedef ghostty_clipboard_read_result_e (*ghostty_runtime_read_clipboard_cb)(
    void* GHOSTTY_NULLABLE,
    ghostty_clipboard_e,
    void*,
    const char* const GHOSTTY_NONNULL* GHOSTTY_NONNULL,
    size_t,
    bool);
typedef void (*ghostty_runtime_confirm_read_clipboard_cb)(
    void* GHOSTTY_NULLABLE,
    const ghostty_clipboard_confirm_s*,
    void*,
    ghostty_clipboard_request_e);
typedef void (*ghostty_runtime_write_clipboard_cb)(void* GHOSTTY_NULLABLE,
                                                   ghostty_clipboard_e,
                                                   const ghostty_clipboard_content_s*,
                                                   size_t,
                                                   bool);
typedef void (*ghostty_runtime_close_surface_cb)(void* GHOSTTY_NULLABLE, bool);
typedef bool (*ghostty_runtime_action_cb)(ghostty_app_t,
                                          ghostty_target_s,
                                          ghostty_action_s);

typedef struct {
  void* GHOSTTY_NULLABLE userdata;
  bool supports_selection_clipboard;
  ghostty_runtime_wakeup_cb wakeup_cb;
  ghostty_runtime_action_cb action_cb;
  ghostty_runtime_read_clipboard_cb read_clipboard_cb;
  ghostty_runtime_confirm_read_clipboard_cb confirm_read_clipboard_cb;
  ghostty_runtime_write_clipboard_cb write_clipboard_cb;
  ghostty_runtime_close_surface_cb GHOSTTY_NULLABLE close_surface_cb;
} ghostty_runtime_config_s;

// apprt.ipc.Target.Key
typedef enum {
  GHOSTTY_IPC_TARGET_CLASS,
  GHOSTTY_IPC_TARGET_DETECT,
} ghostty_ipc_target_tag_e;

typedef union {
  char *GHOSTTY_NULLABLE klass;
} ghostty_ipc_target_u;

typedef struct {
  ghostty_ipc_target_tag_e tag;
  ghostty_ipc_target_u target;
} chostty_ipc_target_s;

// apprt.ipc.Action.NewWindow
typedef struct {
  // This should be a null terminated list of strings.
  const char *GHOSTTY_NULLABLE *GHOSTTY_NULLABLE arguments;
} ghostty_ipc_action_new_window_s;

typedef union {
  ghostty_ipc_action_new_window_s new_window;
} ghostty_ipc_action_u;

// apprt.ipc.Action.Key
typedef enum {
  GHOSTTY_IPC_ACTION_NEW_WINDOW,
  GHOSTTY_IPC_ACTION_NEW_TAB,
  GHOSTTY_IPC_ACTION_TOGGLE_QUICK_TERMINAL,
} ghostty_ipc_action_tag_e;

//-------------------------------------------------------------------
// Published API

GHOSTTY_API int ghostty_init(uintptr_t, char* GHOSTTY_NULLABLE* GHOSTTY_NONNULL);
GHOSTTY_API void ghostty_cli_try_action(void);
GHOSTTY_API ghostty_info_s ghostty_info(void);
GHOSTTY_API const char* ghostty_translate(const char*);
GHOSTTY_API void ghostty_string_free(ghostty_string_s);

GHOSTTY_API ghostty_config_t GHOSTTY_NULLABLE ghostty_config_new();
GHOSTTY_API void ghostty_config_free(ghostty_config_t GHOSTTY_NULLABLE);
GHOSTTY_API ghostty_config_t GHOSTTY_NULLABLE ghostty_config_clone(ghostty_config_t);
GHOSTTY_API void ghostty_config_load_cli_args(ghostty_config_t);
GHOSTTY_API void ghostty_config_load_file(ghostty_config_t, const char*);
GHOSTTY_API void ghostty_config_load_string(ghostty_config_t, const char*, uintptr_t, const char*);
GHOSTTY_API void ghostty_config_load_default_files(ghostty_config_t);
GHOSTTY_API void ghostty_config_load_recursive_files(ghostty_config_t);
GHOSTTY_API void ghostty_config_finalize(ghostty_config_t);
GHOSTTY_API bool ghostty_config_get(ghostty_config_t, void*, const char*, uintptr_t);
GHOSTTY_API ghostty_input_trigger_s ghostty_config_trigger(ghostty_config_t,
                                                              const char*,
                                                              uintptr_t);
GHOSTTY_API bool ghostty_config_key_is_binding(ghostty_config_t, ghostty_input_key_s);
GHOSTTY_API uint32_t ghostty_config_diagnostics_count(ghostty_config_t);
GHOSTTY_API ghostty_diagnostic_s ghostty_config_get_diagnostic(ghostty_config_t, uint32_t);
GHOSTTY_API ghostty_string_s ghostty_config_open_path(void);
// Config introspection (ghostty-next). Keys: `ghostty_config_key_name`
// returns a static NUL-terminated name for 0 ..< key_count, NULL past it.
// Sources: the file and 1-based line of a key's last assignment; false when
// the key is at its default, came from the command line, or is unknown. The
// path and the loaded-file strings are owned by the config.
GHOSTTY_API uintptr_t ghostty_config_key_count(void);
GHOSTTY_API const char* GHOSTTY_NULLABLE ghostty_config_key_name(uintptr_t);
GHOSTTY_API bool ghostty_config_key_source(ghostty_config_t,
                                           const char*,
                                           uintptr_t,
                                           ghostty_config_source_s*);
GHOSTTY_API uintptr_t ghostty_config_loaded_file_count(ghostty_config_t);
GHOSTTY_API const char* GHOSTTY_NULLABLE ghostty_config_loaded_file(ghostty_config_t,
                                                                  uintptr_t);

GHOSTTY_API ghostty_app_t GHOSTTY_NULLABLE ghostty_app_new(const ghostty_runtime_config_s*,
                                             ghostty_config_t);
GHOSTTY_API void ghostty_app_free(ghostty_app_t);
GHOSTTY_API void ghostty_app_tick(ghostty_app_t);
GHOSTTY_API void* GHOSTTY_NULLABLE ghostty_app_userdata(ghostty_app_t);
GHOSTTY_API void ghostty_app_set_focus(ghostty_app_t, bool);
GHOSTTY_API bool ghostty_app_key(ghostty_app_t, ghostty_input_key_s);
GHOSTTY_API void ghostty_app_keyboard_changed(ghostty_app_t);
GHOSTTY_API void ghostty_app_open_config(ghostty_app_t);
GHOSTTY_API void ghostty_app_update_config(ghostty_app_t, ghostty_config_t);
GHOSTTY_API bool ghostty_app_needs_confirm_quit(ghostty_app_t);
GHOSTTY_API bool ghostty_app_has_global_keybinds(ghostty_app_t);
GHOSTTY_API void ghostty_app_set_color_scheme(ghostty_app_t, ghostty_color_scheme_e);

GHOSTTY_API ghostty_surface_config_s ghostty_surface_config_new();

GHOSTTY_API ghostty_surface_t GHOSTTY_NULLABLE ghostty_surface_new(ghostty_app_t,
                                                     const ghostty_surface_config_s*);
GHOSTTY_API void ghostty_surface_free(ghostty_surface_t);
GHOSTTY_API void* GHOSTTY_NULLABLE ghostty_surface_userdata(ghostty_surface_t);
GHOSTTY_API ghostty_app_t ghostty_surface_app(ghostty_surface_t);
GHOSTTY_API ghostty_surface_config_s ghostty_surface_inherited_config(ghostty_surface_t, ghostty_surface_context_e);
GHOSTTY_API void ghostty_surface_update_config(ghostty_surface_t, ghostty_config_t);
GHOSTTY_API bool ghostty_surface_needs_confirm_quit(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_process_exited(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_refresh(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_draw(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_set_content_scale(ghostty_surface_t, double, double);
GHOSTTY_API void ghostty_surface_set_focus(ghostty_surface_t, bool);
GHOSTTY_API void ghostty_surface_set_occlusion(ghostty_surface_t, bool);
// Install a per-surface callback for performed font binding actions. Call
// once after ghostty_surface_new; a second call returns false. Not inherited
// by child surfaces. userdata must stay valid until ghostty_surface_free
// returns.
GHOSTTY_API bool ghostty_surface_set_font_size_action_callback(
    ghostty_surface_t,
    ghostty_font_size_action_cb GHOSTTY_NULLABLE,
    void* GHOSTTY_NULLABLE userdata);
// Installs the link filter for this surface; a NULL callback removes it.
// userdata must stay valid until the filter is removed or
// ghostty_surface_free returns.
GHOSTTY_API void ghostty_surface_set_link_filter(
    ghostty_surface_t,
    ghostty_surface_link_filter_cb GHOSTTY_NULLABLE,
    void* GHOSTTY_NULLABLE userdata);
GHOSTTY_API void ghostty_surface_set_size(ghostty_surface_t, uint32_t, uint32_t);
// macOS: with enabled true the renderer draws at the pixel size of the last
// ghostty_surface_set_size, not at the view's bounds. While the view's
// bounds change and the embedder holds its size (a divider drag), nothing
// is drawn or allocated: the layer keeps the last frame at its top-left
// corner (clip the view to keep it inside), and new output still draws at the
// held size. Each new size draws at once on the renderer thread, with the
// cells rebuilt for it (the reflow preview included); the next display pass
// presents that frame in its Core Animation transaction, waiting for it at
// most 4 ms after the size was set, and otherwise keeps the last frame (the
// new one lands at the following pass). The main thread draws only the first
// frame. A hidden surface's display pass draws nothing. Until the first
// ghostty_surface_set_size the target follows the bounds.
// Default false (the target follows the bounds). No effect on iOS, where the
// target always follows ghostty_surface_set_size. Main thread.
GHOSTTY_API void ghostty_surface_set_host_sized(ghostty_surface_t, bool);
// macOS, host-sized surfaces: present the frame the renderer thread draws
// for the last ghostty_surface_set_size (cells rebuilt at that size) in the
// caller's Core Animation transaction, waiting for it at most 4 ms after the
// size was set; otherwise keep the last frame (the new one lands later).
// For an embedder whose layer gets no display pass for a size change: call
// it once per size change, after every surface of the transaction got its
// size (so their renderers build in parallel) and before the commit, e.g. in
// a run-loop observer ahead of Core Animation's. Returns false when there is
// nothing to present this way (not host-sized, nothing shown yet, iOS); true
// otherwise. Never draws on the calling thread. A surface shown again
// (ghostty_surface_set_occlusion true) counts as a size change: call it in
// that turn too, and its frame is waited for from the reveal. Main thread.
GHOSTTY_API bool ghostty_surface_present_host_frame(ghostty_surface_t);
// ghostty_surface_present_host_frame without waiting: presents the frame at
// the host size only if the renderer thread already drew it, otherwise keeps
// the last frame (counted in host_late_presents) and the new frame lands when
// it completes. Never blocks the main thread.
GHOSTTY_API bool ghostty_surface_present_host_frame_ready(ghostty_surface_t);
// macOS, host-sized surfaces: who shows the frame of a new host size.
typedef enum {
  // The renderer (default): see ghostty_surface_set_host_sized.
  GHOSTTY_HOST_PRESENT_RENDERER = 0,
  // The embedder, with ghostty_surface_host_frame, in the Core Animation
  // transaction that gives the view its new bounds, so a commit never
  // carries new pixels in the old bounds or old pixels in the new bounds.
  // A new size asks for no display pass and a display pass never waits.
  // The renderer still draws each new size at once on its renderer thread
  // (cells rebuilt for it, the reflow preview included) and keeps that frame
  // for the embedder, but never shows a frame of another size than the one
  // the layer shows, unless the view's bounds already have that size (the
  // embedder set them without a present). A frame at the shown size still
  // reaches the screen off the main thread, and a first frame (nothing
  // shown yet) presents itself. ghostty_surface_draw (a synchronous draw the
  // embedder asks for) still shows its frame at once; it and the first
  // frame's display pass wait on the main thread for a free frame and the
  // GPU, as they do by default. In this mode
  // ghostty_surface_present_host_frame(_ready) are ghostty_surface_host_frame
  // with present true (no wait). From the start of the mode, and after the
  // main thread changed the size of the frame the layer shows (a present, a
  // first frame, a new-size frame shown on main), every frame goes through
  // the main thread until ghostty_surface_host_frame_committed: Ghostty cannot
  // see the main thread's commit, and a frame committed off the main thread
  // could reach the screen ahead of the view's new bounds. An off-main present
  // never commits while it holds [CATransaction lock]. Going back to the
  // renderer shows a frame drawn for the host size at once.
  GHOSTTY_HOST_PRESENT_EMBEDDER = 1,
} ghostty_host_present_e;
// Default GHOSTTY_HOST_PRESENT_RENDERER. No effect on iOS or on a surface
// that is not host-sized. Main thread.
GHOSTTY_API void ghostty_surface_set_host_present(ghostty_surface_t,
                                                  ghostty_host_present_e);
// What ghostty_surface_host_frame found for the host size (the size of the
// last ghostty_surface_set_size).
typedef enum {
  // Nothing to keep: not host-sized, iOS, or no frame shown yet (the first
  // frame presents itself). Give the view its new bounds now.
  GHOSTTY_HOST_FRAME_NONE = 0,
  // The surface does not draw (occluded). No frame comes until it is shown
  // again (ghostty_surface_set_occlusion true), which arms the present for
  // its host size.
  GHOSTTY_HOST_FRAME_HIDDEN = 1,
  // The layer shows a frame at the host size: nothing is left to present.
  GHOSTTY_HOST_FRAME_SHOWN = 2,
  // present false: the renderer drew the host size's frame; it is not shown
  // yet. A call with present true shows it.
  GHOSTTY_HOST_FRAME_READY = 3,
  // present true: that frame is the layer's contents now, in the caller's
  // Core Animation transaction. Give the view its new bounds in the same
  // transaction.
  GHOSTTY_HOST_FRAME_PRESENTED = 4,
  // Not drawn yet: the layer keeps the frame it shows. Keep the view's old
  // bounds and call again before a later commit.
  GHOSTTY_HOST_FRAME_PENDING = 5,
  // Frame updates are held (synchronized output, a snapshot restore): no
  // frame can come now, and the layer keeps the frame it shows.
  GHOSTTY_HOST_FRAME_HELD = 6,
  // present false: the renderer drew the host size's frame after the
  // program's PTY output at that size's grid (the program redrew for it); it
  // is not shown yet. A call with present true shows it (PRESENTED). READY
  // is then a frame of the size only (the program's last picture clipped or
  // padded): an embedder may keep its old frame and bounds for a bounded
  // time. A frame is drawn after the program's output when, after the
  // terminal's last grid change, the program drew a whole picture for that
  // grid (a synchronized update, or a repaint from the cursor home, that
  // reached the grid's last row and column and went past neither; output
  // for the old grid does not count) and the grid is the grid that fits the
  // host size; a reflow preview never is. While the embedder
  // presents host sizes, such a frame also wakes the main run loop when it
  // completes, so a pre-commit observer can present it in that display
  // refresh.
  GHOSTTY_HOST_FRAME_READY_PROGRAM = 7,
} ghostty_host_frame_e;
// macOS, a surface whose new host sizes the embedder presents
// (ghostty_surface_set_host_present): what it can show for its host size.
// With present false the layer does not change (a query: for example to
// present a group of surfaces together or not at all). With present true,
// a READY frame becomes the layer's contents in the caller's Core Animation
// transaction (PRESENTED); call it after every surface of the transaction
// got its size (their renderers draw in parallel) and before the commit, for
// example from a main run-loop observer that runs just before Core
// Animation's commit. A frame that reaches the main thread later never
// replaces a newer one. Never waits and never draws. Counted in
// host_present_calls (present true), host_fresh_presents (PRESENTED) and
// host_late_presents (PENDING or HELD with present true). A view whose
// bounds were given without a present shows a frame that completes after that
// by itself; a frame whose completion already left its present to the
// embedder (it completed while the bounds were old) waits for a present: after
// giving bounds without a present, call with present true when it returns
// READY. Until the frame shows, or while the bounds stay old, call again until
// it returns SHOWN, NONE or HIDDEN. READY does not reserve the frame: a hide can
// drop it before the present (HIDDEN then), and a change of the host size
// drops it too, even back to an equal size after another one (A->B->A): a
// frame kept for a present before that change is not presented for the new
// size (the renderer draws a new size at once; while it holds its frames, the
// layer keeps its last frame).
// Call it with present true, and give the view its bounds, in one explicit
// [CATransaction lock] span. An open transaction, a layout pass or a display
// pass alone is not such a span. No off-main present runs its checks or sets
// its frame in between, and none holds the lock while it commits. In the
// span, never commit or flush, and never draw: not ghostty_surface_draw, and
// not a display pass of a surface with nothing shown (a first frame draws on
// main). A draw waits for a free frame, and the GPU completion thread that
// frees it needs the lock. Each of these can deadlock against a commit that
// waits for the lock. Main thread.
GHOSTTY_API ghostty_host_frame_e ghostty_surface_host_frame(ghostty_surface_t,
                                                            bool present);
// The embedder's transaction that carried its last present or bounds change
// was committed (for example: called after each commit while the embedder
// presents host sizes; a call with nothing pending does nothing). Frames at
// the shown size go to the screen off the main thread again, which keeps a
// terminal echo off the main thread. Without the call they go through main
// (correct, slower). No effect outside GHOSTTY_HOST_PRESENT_EMBEDDER. Main
// thread.
GHOSTTY_API void ghostty_surface_host_frame_committed(ghostty_surface_t);
// Why a frame reached the layer (ghostty_surface_present_s).
typedef enum {
  // The frame has the pixel size of the frame the layer showed before it:
  // only its content changed (output, an echo, a scroll, the cursor).
  GHOSTTY_PRESENT_CONTENT = 0,
  // The frame has another pixel size than the frame the layer showed before
  // it (a resize, a new content scale), or it is the first frame.
  GHOSTTY_PRESENT_RESIZE = 1,
} ghostty_present_reason_e;
// One frame that became the surface layer's contents.
typedef struct {
  // The frame's size in pixels.
  uint32_t width_px;
  uint32_t height_px;
  ghostty_present_reason_e reason;
  // The renderer's present sequence number: it grows with each frame the
  // renderer thread completes, so a larger number is a newer frame. 0 for a
  // frame drawn on the main thread (a display pass, ghostty_surface_draw).
  uint64_t seq;
  // mach_absolute_time() just after the frame became the layer's contents.
  uint64_t host_time;
} ghostty_surface_present_s;
// Called once for each frame that becomes the surface layer's contents, on
// the thread that sets them: the GPU completion thread for a frame that goes
// to the screen off the main thread (after its Core Animation transaction
// committed), the main thread otherwise (the frame is in the main thread's
// open transaction and commits with it). The struct is valid only during the
// call. The callback must return at once: no lock waits, no call into
// Ghostty. Frames that never reach the layer (dropped at a wrong size,
// superseded by a newer frame) are not reported.
typedef void (*ghostty_surface_present_cb)(
    void* GHOSTTY_NULLABLE userdata,
    const ghostty_surface_present_s* present);
// Installs the present callback of this surface, replacing the one before; a
// NULL callback removes it. Opt-in: without it nothing is called. Every
// userdata given here must stay valid until ghostty_surface_free returns: a
// frame that completes while the callback changes may still report to the
// one before. No effect on a renderer without a Core Animation layer. Main
// thread.
GHOSTTY_API void ghostty_surface_set_present_callback(
    ghostty_surface_t,
    ghostty_surface_present_cb GHOSTTY_NULLABLE,
    void* GHOSTTY_NULLABLE userdata);
GHOSTTY_API ghostty_surface_size_s ghostty_surface_size(ghostty_surface_t);
// Fills the grid metrics. Returns false while a resize of an unlocked grid
// is in flight; with a host-locked grid (ghostty_surface_set_grid) the
// metrics describe the locked grid. Takes the terminal lock briefly.
GHOSTTY_API bool ghostty_surface_grid_metrics(ghostty_surface_t,
                                              ghostty_surface_grid_metrics_s*);
// The grid a view of width x height pixels would fit, with the surface's
// current cell size and configured window padding: the grid
// ghostty_surface_set_size would give that size (ghostty_surface_size
// columns and rows), without resizing anything. An embedder whose view
// will take a size later (a layout animation's final frame) reports the
// final grid to the PTY owner now. Returns false, and writes nothing,
// before the font is loaded or when no whole cell fits. Main thread.
GHOSTTY_API bool ghostty_surface_fit_grid(ghostty_surface_t,
                                          uint32_t width,
                                          uint32_t height,
                                          uint16_t* cols,
                                          uint16_t* rows);
// Lock the terminal grid of a MANUAL or MANUAL_MIRROR surface to
// cols x rows, the grid of the terminal core that owns the byte stream,
// independent of the view's pixel size. Call it from the output queue
// (see ghostty_io_write_cb), in order with ghostty_surface_process_output.
//
// After the lock, ghostty_surface_set_size and font size changes set
// only the pixel size; ghostty_surface_size still reports how many cells
// would fit the view (the embedder's viewport proposal to the owner).
// The grid is drawn from the top-left corner of the view, after the
// configured window padding. In a larger view the rest is padding in
// the background color. In a smaller view the grid is cropped: the
// columns and rows beyond the right and bottom edges are not drawn.
//
// A MANUAL_MIRROR surface never reflows on its own: a grid change, and
// any resize, clips or pads the lines, and the owner follows its own
// reflow with a snapshot (ghostty_surface_restore_snapshot). A MANUAL
// surface reflows like any resize and sends the mode 2048 size report
// when the output enabled it.
//
// generation is the owner's grid generation. A call with a generation
// older than the current lock is refused. Returns false, and changes
// nothing, for an EXEC surface, a zero dimension, an older generation or
// a failed allocation.
GHOSTTY_API bool ghostty_surface_set_grid(ghostty_surface_t,
                                          uint16_t cols,
                                          uint16_t rows,
                                          uint64_t generation);
// With enabled true, a MANUAL_MIRROR surface whose locked grid does not
// fit the view (the owner has not answered a resize yet) draws a reflow
// preview: a copy of its renderable state and newest history, reflowed to
// the grid that fits the view with the same Terminal.resize the owner
// runs (the prompt is kept, not cleared for a redraw). The live terminal
// is not changed; output, snapshots and set_grid apply to it as before,
// and the next frame redraws the preview from it. When the owner's grid
// equals the view's grid the live terminal is drawn again; its rows equal
// the preview's except prompt rows that the owner cleared for its shell
// to redraw. The preview draws no selection, search highlights or Kitty
// images; mouse hit tests use the live grid. The live terminal is drawn,
// clipped or padded, while the alternate screen is active, Kitty images
// are on the screen or the viewport is scrolled into history. Default
// false. Main thread.
GHOSTTY_API void ghostty_surface_set_reflow_preview(ghostty_surface_t, bool);
// The grid of the terminal the renderer's last frame update drew: the
// reflow preview's or the live terminal's. Returns false before the first
// frame. Any thread (diagnostics).
GHOSTTY_API bool ghostty_surface_drawn_grid(ghostty_surface_t,
                                            uint16_t* cols,
                                            uint16_t* rows);
// The terminal's current grid and its lock. Any thread may call it,
// except from io_write_cb (it takes the terminal lock).
GHOSTTY_API ghostty_surface_grid_s ghostty_surface_grid(ghostty_surface_t);
GHOSTTY_API uint64_t ghostty_surface_foreground_pid(ghostty_surface_t);
GHOSTTY_API ghostty_string_s ghostty_surface_tty_name(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_set_color_scheme(ghostty_surface_t,
                                                     ghostty_color_scheme_e);
// How the surface's colors animate when a config change sets them
// (ghostty_surface_update_config, ghostty_app_update_config,
// ghostty_surface_set_color_scheme): the palette, the default
// foreground, background and cursor colors, and the selection, search,
// cursor text and bold colors of the config. Each frame of a transition
// changes only a table of colors the shaders look up: no cell is rebuilt.
// A change during a transition starts from the colors on screen. A color
// a program sets (OSC 4, 10, 11, 12) and a true color (direct RGB) in a
// cell switch at once. Set it before the config call; null or a duration
// of 0 is instant (the default). Main thread.
GHOSTTY_API void ghostty_surface_set_color_transition(
    ghostty_surface_t,
    const ghostty_color_transition_s* GHOSTTY_NULLABLE);
// The renderer's frame counters since the surface started. Any thread
// (diagnostics).
GHOSTTY_API ghostty_surface_render_counters_s ghostty_surface_render_counters(
    ghostty_surface_t);
GHOSTTY_API ghostty_input_mods_e ghostty_surface_key_translation_mods(ghostty_surface_t,
                                                                         ghostty_input_mods_e);
GHOSTTY_API bool ghostty_surface_key(ghostty_surface_t, ghostty_input_key_s);
GHOSTTY_API bool ghostty_surface_key_is_binding(ghostty_surface_t,
                                                   ghostty_input_key_s,
                                                   ghostty_binding_flags_e* GHOSTTY_NULLABLE);
GHOSTTY_API void ghostty_surface_text(ghostty_surface_t, const char*, uintptr_t);
// Send committed text, such as typed text or an IME commit, as if typed.
// Unlike ghostty_surface_text (a paste), there is no bracketed paste and
// no paste protection, and LF becomes CR like the Enter key.
GHOSTTY_API void ghostty_surface_text_input(ghostty_surface_t,
                                            const char*,
                                            uintptr_t);
GHOSTTY_API void ghostty_surface_paste_text(ghostty_surface_t, const char*, uintptr_t);
GHOSTTY_API void ghostty_surface_preedit(ghostty_surface_t, const char* GHOSTTY_NULLABLE, uintptr_t);
// Parse terminal output as if it was read from the pty and render it.
// This is how a MANUAL or MANUAL_MIRROR surface receives output; for an
// EXEC surface it does nothing. See ghostty_io_write_cb for the thread
// rules. The bytes are parsed in 64 KiB slices, each under one hold of
// the surface's terminal lock, so a call blocks while the renderer or
// the main thread holds that lock.
//
// Until ghostty_surface_set_grid locks the grid,
// ghostty_surface_set_size (and a font size change) in the MANUAL modes
// resizes the local grid before it returns. It takes the terminal lock,
// so the resize lands between two slices of output. The resize does what
// the terminal does for any resize: in MANUAL mode the primary screen
// reflows soft-wrapped lines when wraparound (DECAWM) is on (a
// MANUAL_MIRROR surface never reflows), the alternate screen is clipped
// or padded without reflow, and synchronized output (mode 2026) ends. No pty is resized and nothing is written, except the
// mode 2048 size report in MANUAL mode. The terminal core that owns the
// pty resizes and reflows its own grid. Both grids stay identical only
// when the local resize lands at the same point in the byte stream as
// the owner's: stop feeding output at that point, let the output queue
// drain (wait asynchronously, never block the main thread on it), call
// ghostty_surface_set_size on the main thread, then resume feeding.
// Otherwise resync the mirror from the owner.
GHOSTTY_API void ghostty_surface_process_output(ghostty_surface_t,
                                                const char*,
                                                uintptr_t);
GHOSTTY_API bool ghostty_surface_mouse_captured(ghostty_surface_t);

// Which part of a GHOSTSNP terminal snapshot (the libghostty-vt snapshot
// format, see ghostty/vt/snapshot.h) a surface restores or encodes.
//
// READY: the renderable prefix, from the envelope through the READY
// marker: terminal state, both screens, and the unfinished escape
// sequence at the cut (the continuation).
// HISTORY: the records after READY: scrollback pages, through FINISH.
// COMPLETE: READY followed by HISTORY, one complete snapshot.
typedef enum {
  GHOSTTY_SURFACE_SNAPSHOT_READY = 0,
  GHOSTTY_SURFACE_SNAPSHOT_HISTORY = 1,
  GHOSTTY_SURFACE_SNAPSHOT_COMPLETE = 2,
} ghostty_surface_snapshot_phase_e;

// Receives an encoded snapshot: (userdata, bytes, length). The bytes are
// valid only during the call; copy them.
typedef void (*ghostty_surface_snapshot_write_cb)(void* GHOSTTY_NULLABLE,
                                                  const uint8_t*,
                                                  size_t);

// Replace the terminal state of a MANUAL or MANUAL_MIRROR surface from a
// snapshot that the terminal core owning the byte stream encoded. Call
// it from the output queue (see ghostty_io_write_cb), in order with
// ghostty_surface_process_output: output that follows the snapshot cut
// is fed after it.
//
// READY (or COMPLETE): bytes start at the snapshot envelope and hold at
// least the READY prefix. The prefix is decoded without the terminal
// lock, then swapped in atomically: the renderer draws the old terminal
// or the new one, never a mix. History bytes after READY in the same
// buffer are applied as with HISTORY. A READY restore abandons the
// history of an earlier snapshot that is still arriving.
//
// HISTORY: bytes continue the same snapshot after READY and may be cut
// anywhere. Complete scrollback pages are prepended above the restored
// screens (newest first, as the snapshot orders them); an incomplete
// record waits for the next call; FINISH ends the snapshot. Pages are
// dropped, not applied, when output since READY changed the width or
// replaced the screen.
//
// The restore emits nothing to io_write_cb. The restored terminal takes
// the snapshot's grid, modes (except mode 12, cursor blinking, while the
// cursor follows its default: it takes the local cursor-style-blink) and
// the program's color overrides; a grid
// locked with ghostty_surface_set_grid takes the snapshot's size and
// keeps its generation. The surface's own config replaces the owner's
// local policy: the scrollback limits (scrollback-limit-bytes,
// scrollback-limit-lines), so HISTORY pages beyond them are dropped from
// the oldest end, the Kitty image storage limit, in-band only image
// loading, the default palette (OSC 4 overrides stay), the default
// background, foreground and cursor colors (OSC 10/11/12 overrides
// stay), and the default cursor style and blink (cursor-style,
// cursor-style-blink; a program's explicit DECSCUSR stays). In the
// MANUAL modes, ghostty_surface_update_config applies new scrollback
// limits to the live terminal too: the oldest complete history pages
// are freed, never the screen or the Kitty images on it. Snapshot format version 1 carries no Kitty
// images: a READY restore leaves no images. The owner then sends the
// stream of ghostty_terminal_kitty_replay_encode (libghostty-vt), which
// the caller applies with ghostty_surface_apply_kitty_replay after the
// restore (after HISTORY for placements above the screen). Never pass
// that stream to ghostty_surface_process_output.
//
// A restored synchronized update (mode 2026) gets the same safety
// timeout as one the output starts.
//
// Returns false for an EXEC surface, an unknown phase, a malformed or
// unsupported snapshot, a record longer than 64 MiB, or HISTORY with no
// snapshot in progress. A failed READY leaves the terminal unchanged (it
// still abandons the history of an earlier snapshot); a failed HISTORY
// keeps the pages applied so far and ends the restore.
GHOSTTY_API bool ghostty_surface_restore_snapshot(
    ghostty_surface_t,
    const uint8_t* GHOSTTY_NULLABLE,
    size_t,
    ghostty_surface_snapshot_phase_e);

// Results of ghostty_surface_restore_snapshot_local_history.
typedef enum {
  GHOSTTY_SURFACE_LOCAL_HISTORY_ERROR = -1,
  GHOSTTY_SURFACE_LOCAL_HISTORY_RESTORED = 0,
  GHOSTTY_SURFACE_LOCAL_HISTORY_MISMATCH = 1,
} ghostty_surface_local_history_result_e;

// The length and algorithm version of a history digest
// (ghostty_terminal_history_digest in ghostty/vt/terminal.h; equal to
// GHOSTTY_TERMINAL_HISTORY_DIGEST_LEN and _VERSION).
#define GHOSTTY_SURFACE_HISTORY_DIGEST_LEN 32
#define GHOSTTY_SURFACE_HISTORY_DIGEST_VERSION 2

// Restore a READY snapshot prefix into a MANUAL_MIRROR (or MANUAL)
// surface and keep this surface's own scrollback, reflowed, instead of
// receiving the history from the owner. Use it after an owner resize so
// the owner does not resend all history.
//
// Caller contract. The owner resizes its terminal (Terminal.resize, reflow
// on), then, under its terminal lock and before it parses more output,
// encodes the READY prefix and calls ghostty_terminal_history_digest on
// the same terminal (expected_history_rows, expected_digest; nothing may
// change the terminal between the two, because the digest window is
// placed by the page layout that READY encodes). Both sides keep
// resize_pull_scrollback at its default (true): GHOSTSNP v1 does not
// carry it. The mirror calls this function from the output queue (see
// ghostty_io_write_cb) exactly at that point in the byte stream: it has
// parsed the same bytes as the owner up to the resize, at the OLD grid,
// its terminal started from a COMPLETE snapshot of the owner (so its
// parsing modes, such as grapheme clustering, are the owner's), and it
// has not called ghostty_surface_set_grid for the new size (that clips or
// pads a mirror). On any doubt (a cut that is not a resize, a lost frame,
// a restart, different config) send READY + HISTORY with
// ghostty_surface_restore_snapshot instead.
//
// bytes hold exactly the READY prefix: from the snapshot envelope through
// the READY marker. Bytes after READY are an error (history records go to
// ghostty_surface_restore_snapshot). digest_len must be
// GHOSTTY_SURFACE_HISTORY_DIGEST_LEN.
//
// The READY's first primary page holds the owner's newest S history rows
// (the seam). The surface swaps in the READY terminal under the terminal
// lock (the old terminal is then private to the call), then, without the
// lock, resizes its old terminal to the
// snapshot's grid with Terminal.resize, using the READY's prompt redraw
// and wraparound (the primary screen reflows soft-wrapped lines when
// wraparound is on; this surface's scrollback limits apply as in any
// resize), and computes the digest of the result at the seam S (H_local
// rows). It is a match when the digest equals expected_digest and either
// H_local == expected_history_rows, or H_local < expected_history_rows,
// both have at least 64 rows above the seam, and this surface's
// scrollback limit cut its primary history: it dropped the oldest rows
// and the history is within one page of the line or byte limit before or
// after the reflow (a mirror with a smaller limit than the owner; a wider
// resize or short lines can leave a cut history far below the limit). Anything else is a
// mismatch. The digest covers the 64 rows above the seam; older rows are
// checked by the row count only, and not at all when the local limit cut
// the history. With a cut oldest part the oldest kept logical line can be
// a fragment whose reflowed rows differ from the owner's; every newer row
// is the owner's.
//
// Returns GHOSTTY_SURFACE_LOCAL_HISTORY_RESTORED (0) on a match: without
// the lock, the old terminal's reflowed primary history older than the
// seam is copied above the primary history of a second decode of the
// READY terminal (screens, modes, colors and cursor defaults from local
// policy, continuation, as a READY restore), which is then swapped in
// under the lock. The terminal lock is never held for work that grows
// with the history. The copy stops at this surface's scrollback limits
// (the oldest pages are dropped). An allocation failure while copying
// also drops the oldest pages instead of failing. The renderer can draw
// the READY terminal without the older history for a moment.
//
// Kitty images on a match: the old terminal's stored images and
// placements, which its reflow moved as a resize moves them, go to the
// restored terminal for each screen it has (primary and alternate). A
// pinned placement keeps its distance from the bottom row; one whose row
// the restored terminal does not have is dropped. This surface's Kitty
// limits apply after the move. On a mismatch the images are dropped with
// the history.
//
// When the owner sends the Kitty replay stream
// (ghostty_terminal_kitty_replay_encode, applied with
// ghostty_surface_apply_kitty_replay):
// - after a plain READY restore or a local-history MISMATCH: always, when
//   the owner has images;
// - after a local-history match (RESTORED): not, unless this viewer's
//   Kitty image limits are smaller than the owner's (then the kept images
//   may differ from the owner's after eviction).
// The stream first clears each screen's images, so a replay after a
// RESTORED result never doubles an image or placement.
//
// Returns GHOSTTY_SURFACE_LOCAL_HISTORY_MISMATCH (1) for a mismatch, a
// failed local reflow, or a main-thread change of the live terminal
// between the two swaps (clear screen, reset, resize, set_grid, viewport
// scroll, jump to prompt, a new selection): the READY terminal stays,
// WITHOUT the older history (the old history is discarded), and the
// snapshot is complete. The caller then requests a NEW READY + HISTORY
// (or COMPLETE) snapshot from the owner and applies it with
// ghostty_surface_restore_snapshot.
//
// Returns GHOSTTY_SURFACE_LOCAL_HISTORY_ERROR (-1) for an EXEC surface, a
// malformed or unsupported READY prefix, bytes after READY, a bad digest
// length or a failed decode allocation. It abandons an in-progress
// HISTORY restore; otherwise it changes nothing.
//
// After 0 or 1 a later HISTORY restore returns false. A locked grid takes
// the snapshot's size and keeps its generation. The swap, redraw and
// generation rules are those of a READY restore. Nothing is written to
// io_write_cb.
GHOSTTY_API int ghostty_surface_restore_snapshot_local_history(
    ghostty_surface_t,
    const uint8_t* GHOSTTY_NULLABLE bytes,
    size_t len,
    uint64_t expected_history_rows,
    const uint8_t* GHOSTTY_NULLABLE expected_digest,
    size_t digest_len);

// Apply a Kitty image replay stream that the owning libghostty-vt
// terminal wrote with ghostty_terminal_kitty_replay_encode (see
// include/ghostty/vt/terminal.h for the stream). MANUAL modes only; call
// it on the output lane (the thread that calls
// ghostty_surface_process_output), after the snapshot restore and before
// later output. It holds the terminal lock, uses its own trusted parser
// (the output parser and an unfinished sequence that a READY restored
// stay as they are), writes nothing to io_write_cb, and changes only the
// Kitty image storage: each screen's images and placements are replaced
// by the owner's, under this surface's Kitty limits. Only transmit (inline
// data), display and the replay reset run; a placement never moves the
// cursor, and an upload the stream leaves unfinished is destroyed.
//
// Returns false for an EXEC surface, a NULL pointer with a non-zero
// length, an allocation failure, an unfinished upload, or a stream with
// skipped parts (bytes
// outside Kitty APC commands, other commands, malformed or truncated
// commands); the valid commands before and after those still ran.
GHOSTTY_API bool ghostty_surface_apply_kitty_replay(
    ghostty_surface_t,
    const uint8_t* GHOSTTY_NULLABLE,
    size_t);

// The history digest of a MANUAL or MANUAL_MIRROR surface's primary
// screen: the same value as ghostty_terminal_history_digest computes for
// a libghostty-vt terminal (see ghostty/vt/terminal.h). Call it from the
// output queue; it takes the terminal lock. out_len must be
// GHOSTTY_SURFACE_HISTORY_DIGEST_LEN. Returns false, and writes nothing,
// for an EXEC surface, a NULL pointer or a wrong length.
GHOSTTY_API bool ghostty_surface_history_digest(
    ghostty_surface_t,
    uint64_t* GHOSTTY_NULLABLE history_rows,
    uint8_t* GHOSTTY_NULLABLE out,
    size_t out_len);

// The screen digest of a MANUAL or MANUAL_MIRROR surface's active screen:
// the same values as ghostty_terminal_screen_digest computes for a
// libghostty-vt terminal (see ghostty/vt/terminal.h). The digest names what
// the active area (not the viewport) shows, cell by cell, with no colors,
// styles or cursor style, so a mirror can compare it with its owner's
// although it applies its own color and cursor policy: the active screen
// (primary or alternate), its grid, the cursor and one 64-bit hash per
// active row, top to bottom.
//
// This is an output function (see the threading contract above): call it
// from the output queue, so the digest describes the output parsed so far,
// in the order of the owner's byte stream. It takes the terminal lock.
//
// out receives the header. row_hashes receives the row hashes when
// row_hashes_len is at least out->rows. Returns true when both were
// written. Returns false for an EXEC surface, a NULL out, or a NULL
// row_hashes with a nonzero row_hashes_len (nothing written), and for a row_hashes too short for the active rows: out is
// written then, and row_hashes is left alone, so the caller can call again
// with out->rows entries.
GHOSTTY_API bool ghostty_surface_screen_digest(
    ghostty_surface_t,
    ghostty_surface_screen_digest_s* GHOSTTY_NULLABLE out,
    uint64_t* GHOSTTY_NULLABLE row_hashes,
    size_t row_hashes_len);

// Encode the terminal of a MANUAL or MANUAL_MIRROR surface as a snapshot
// (READY prefix, HISTORY records, or COMPLETE) and pass the bytes to
// write_cb, once, before returning. Call it from the output queue so the
// snapshot matches the output parsed so far. The terminal lock is held
// while encoding, not while write_cb runs. COMPLETE equals the READY
// bytes followed by the HISTORY bytes. Returns false for an EXEC
// surface, an unknown phase, or when the unfinished escape sequence is
// longer than 1 MiB.
GHOSTTY_API bool ghostty_surface_encode_snapshot(
    ghostty_surface_t,
    ghostty_surface_snapshot_write_cb GHOSTTY_NULLABLE,
    void* GHOSTTY_NULLABLE,
    ghostty_surface_snapshot_phase_e);

// The GHOSTSNP format version that ghostty_surface_restore_snapshot
// accepts and ghostty_surface_encode_snapshot writes.
GHOSTTY_API uint16_t ghostty_surface_snapshot_version(void);
GHOSTTY_API bool ghostty_surface_mouse_button(ghostty_surface_t,
                                                 ghostty_input_mouse_state_e,
                                                 ghostty_input_mouse_button_e,
                                                 ghostty_input_mods_e);
GHOSTTY_API void ghostty_surface_mouse_pos(ghostty_surface_t,
                                              double,
                                              double,
                                              ghostty_input_mods_e);
GHOSTTY_API void ghostty_surface_mouse_scroll(ghostty_surface_t,
                                                 double,
                                                 double,
                                                 ghostty_input_scroll_mods_t);
GHOSTTY_API void ghostty_surface_mouse_pressure(ghostty_surface_t, uint32_t, double);
GHOSTTY_API void ghostty_surface_ime_point(ghostty_surface_t, double*, double*, double*, double*);
GHOSTTY_API void ghostty_surface_request_close(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_split(ghostty_surface_t, ghostty_action_split_direction_e);
GHOSTTY_API void ghostty_surface_split_focus(ghostty_surface_t,
                                                ghostty_action_goto_split_e);
GHOSTTY_API void ghostty_surface_split_resize(ghostty_surface_t,
                                                 ghostty_action_resize_split_direction_e,
                                                 uint16_t);
GHOSTTY_API void ghostty_surface_split_equalize(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_binding_action(ghostty_surface_t, const char*, uintptr_t);
// Moves the viewport so the row that had number `row` when `dropped` rows had
// been removed (both from one ghostty_action_scrollbar_s) is its top row,
// whatever was removed since: the `scroll_to_row` binding action takes the
// number the row has now, which a caller cannot know while output arrives.
// A number from before a snapshot restore holds too: the row is found by its
// distance from the row the viewport showed, which the restore keeps (at
// another column count the rows wrap anew, so it is the row that many rows
// away). With its history still to come, the viewport goes there as it comes.
// A row that is gone: the oldest row held. A row at or below the active
// area's top, and UINT64_MAX: the active area, which the viewport then
// follows. Both are one step under the terminal lock. Returns the scrollbar
// as it is after the move, ahead of the GHOSTTY_ACTION_SCROLLBAR that the
// next frame reports. The frame is drawn asynchronously. Main thread, never
// from io_write_cb (it takes the terminal lock).
GHOSTTY_API ghostty_action_scrollbar_s ghostty_surface_scroll_to_row(ghostty_surface_t,
                                                                     uint64_t row,
                                                                     uint64_t dropped);
GHOSTTY_API void ghostty_surface_complete_clipboard_request(
    ghostty_surface_t,
    const ghostty_clipboard_complete_s*,
    void*);
GHOSTTY_API void ghostty_surface_deny_clipboard_request(ghostty_surface_t,
                                                           void*);
GHOSTTY_API bool ghostty_surface_has_selection(ghostty_surface_t);
// Keyboard copy mode on upstream selections: a one-cell selection is the
// copy cursor, and the binding action "adjust_selection:<direction>"
// (ghostty_surface_binding_action) moves its end and scrolls it into view.
// Move without selecting: adjust, read the end, then select that cell.
// Linewise: call ghostty_surface_select_lines after every adjust.
typedef struct {
  // Row relative to the viewport's top row; negative above the viewport,
  // rows or more below it.
  int32_t row;
  // Column of the end cell's glyph lead.
  uint16_t column;
  // 2 for a wide glyph, 1 otherwise.
  uint16_t width_cells;
  bool in_viewport;
} ghostty_surface_selection_end_s;
// Select one visible cell (a wide glyph resolves to its lead). Returns
// false outside the viewport.
GHOSTTY_API bool ghostty_surface_select_viewport_cell(ghostty_surface_t,
                                                      uint16_t column,
                                                      uint16_t row);
// The active selection's moving end. Returns false without a selection.
GHOSTTY_API bool ghostty_surface_selection_end(
    ghostty_surface_t,
    ghostty_surface_selection_end_s*);
// Widen the active selection to whole rows (anchor row to end row), keeping
// its direction. Returns false without a selection.
GHOSTTY_API bool ghostty_surface_select_lines(ghostty_surface_t);
// Clear the active selection. Returns false when there was none.
GHOSTTY_API bool ghostty_surface_clear_selection(ghostty_surface_t);
// Publish the active selection to the standard clipboard as plain text,
// plus HTML when it also fits, each formatted into at most max_bytes. The
// selection is not cleared. Returns false when there is no selection, the
// selection spans more than max_bytes / 4 cells, or its plain text exceeds
// max_bytes.
GHOSTTY_API bool ghostty_surface_copy_selection_to_clipboard_bounded(
    ghostty_surface_t,
    uintptr_t max_bytes);
GHOSTTY_API bool ghostty_surface_read_selection(ghostty_surface_t, ghostty_text_s*);
GHOSTTY_API bool ghostty_surface_read_text(ghostty_surface_t,
                                              ghostty_selection_s,
                                              ghostty_text_s*);
GHOSTTY_API void ghostty_surface_free_text(ghostty_surface_t, ghostty_text_s*);

#ifdef __APPLE__
GHOSTTY_API void ghostty_surface_set_display_id(ghostty_surface_t, uint32_t);
GHOSTTY_API void* GHOSTTY_NULLABLE ghostty_surface_quicklook_font(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_quicklook_word(ghostty_surface_t, ghostty_text_s*);
#endif

GHOSTTY_API ghostty_inspector_t GHOSTTY_NULLABLE ghostty_surface_inspector(ghostty_surface_t);
GHOSTTY_API void ghostty_inspector_free(ghostty_surface_t);
GHOSTTY_API void ghostty_inspector_set_focus(ghostty_inspector_t, bool);
GHOSTTY_API void ghostty_inspector_set_content_scale(ghostty_inspector_t, double, double);
GHOSTTY_API void ghostty_inspector_set_size(ghostty_inspector_t, uint32_t, uint32_t);
GHOSTTY_API void ghostty_inspector_mouse_button(ghostty_inspector_t,
                                                   ghostty_input_mouse_state_e,
                                                   ghostty_input_mouse_button_e,
                                                   ghostty_input_mods_e);
GHOSTTY_API void ghostty_inspector_mouse_pos(ghostty_inspector_t, double, double);
GHOSTTY_API void ghostty_inspector_mouse_scroll(ghostty_inspector_t,
                                                   double,
                                                   double,
                                                   ghostty_input_scroll_mods_t);
GHOSTTY_API void ghostty_inspector_key(ghostty_inspector_t,
                                          ghostty_input_action_e,
                                          ghostty_input_key_e,
                                          ghostty_input_mods_e);
GHOSTTY_API void ghostty_inspector_text(ghostty_inspector_t, const char*);

#ifdef __APPLE__
GHOSTTY_API bool ghostty_inspector_metal_init(ghostty_inspector_t, void*);
GHOSTTY_API void ghostty_inspector_metal_render(ghostty_inspector_t, void*, void*);
GHOSTTY_API bool ghostty_inspector_metal_shutdown(ghostty_inspector_t);
#endif

// APIs I'd like to get rid of eventually but are still needed for now.
// Don't use these unless you know what you're doing.
GHOSTTY_API void ghostty_set_window_background_blur(ghostty_app_t, void*);

// Benchmark API, if available.
GHOSTTY_API bool ghostty_benchmark_cli(const char*, const char*);

#if defined(__clang__)
  #pragma clang assume_nonnull end
#endif

#ifdef __cplusplus
}
#endif

#endif /* GHOSTTY_H */
