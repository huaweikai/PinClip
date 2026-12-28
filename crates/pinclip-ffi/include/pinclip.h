#ifndef PINCLIP_FFI_H
#define PINCLIP_FFI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PinClipHandle PinClipHandle;

typedef void (*PinClipEventCallback)(const char *event_name_utf8, void *user_data);

/* Creates a new PinClipCore instance. If data_dir_utf8 is NULL or empty, uses OS default app data dir.
 * On failure returns NULL and writes a UTF-8 error message into *out_error (free with pinclip_string_free). */
PinClipHandle *pinclip_create(const char *data_dir_utf8, char **out_error);

/* Destroys a PinClipHandle, stopping background watchers cleanly. */
void pinclip_destroy(PinClipHandle *handle);

/* Registers or clears (pass NULL) a thread-safe callback invoked when core state changes
 * (e.g. "clipboard:changed", "translate:plugins-changed"). */
void pinclip_set_event_callback(PinClipHandle *handle, PinClipEventCallback callback, void *user_data);

/* Starts / stops the background OS clipboard watcher thread. */
void pinclip_start_clipboard_watcher(PinClipHandle *handle);
void pinclip_stop_clipboard_watcher(PinClipHandle *handle);

/* Invokes a core RPC action with an optional UTF-8 JSON payload.
 * Returns a newly allocated UTF-8 JSON envelope:
 *   {"ok":true,"data":...} or {"ok":false,"error":"..."}
 * Caller MUST free the returned pointer with pinclip_string_free(). */
char *pinclip_invoke(PinClipHandle *handle, const char *action_utf8, const char *payload_json_utf8);

/* Synchronously scans a frozen, top-down selection with tightly packed BGRA pixels.
 * Acquire and release selection_id with privacy_begin_selection/privacy_end_selection.
 * Pass NULL with zero length and dimensions to probe the cache. The result sets needs_pixels
 * when the requested work requires the image. The pixel buffer is borrowed only during the call.
 * Returns a newly allocated UTF-8 JSON envelope (free with pinclip_string_free). */
char *pinclip_privacy_scan_bgra(
    PinClipHandle *handle,
    uint64_t selection_id,
    const uint8_t *bgra,
    size_t buffer_len,
    uint32_t width,
    uint32_t height,
    bool include_text,
    bool include_avatars,
    const char *bundled_packs_dir
);

/* Feeds a top-down 32-bit BGRA frame directly into the active scrolling-screenshot session
 * with zero JSON/Base64/PNG round-trip overhead (legacy v1 ABI preserved for compatibility).
 * Returns a newly allocated UTF-8 JSON envelope (free with pinclip_string_free). */
char *pinclip_scroll_push_bgra(
    PinClipHandle *handle,
    const uint8_t *bgra,
    uint32_t width,
    uint32_t height,
    uint32_t stride
);

/* Versioned bounds-checked scrolling frame push bound to a specific per-handle `session_id`.
 * Verifies `stride >= width * 4`, `stride * height <= buffer_len`, and session ownership before reading.
 * Returns a newly allocated UTF-8 JSON envelope (free with pinclip_string_free). */
char *pinclip_scroll_push_bgra_v2(
    PinClipHandle *handle,
    uint64_t session_id,
    const uint8_t *bgra,
    size_t buffer_len,
    uint32_t width,
    uint32_t height,
    uint32_t stride,
    bool include_preview
);

/* Frees any UTF-8 C string returned by pinclip_ffi. Safe to pass NULL. */
void pinclip_string_free(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* PINCLIP_FFI_H */
