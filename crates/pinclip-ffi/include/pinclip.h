#ifndef PINCLIP_FFI_H
#define PINCLIP_FFI_H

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

/* Frees any UTF-8 C string returned by pinclip_ffi. Safe to pass NULL. */
void pinclip_string_free(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* PINCLIP_FFI_H */
