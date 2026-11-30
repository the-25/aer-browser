#ifndef AER_CORE_H
#define AER_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AerBuffer {
    uint8_t *data;
    size_t len;
} AerBuffer;

/*
 * Open a local SQLite file using an explicit UTF-8 path (no trailing NUL).
 * The handle owns its connection and must be closed exactly once.
 * Initialization errors are retained in the handle: a subsequent call returns
 * {"ok":false,"data":null,"error":"..."}. An unexpected internal panic may
 * return NULL, which can also be passed to aer_core_call for an error envelope.
 * Parent directories must already exist. An existing database is never reset.
 * Input is limited to 1 MiB; bytes must point to len readable bytes.
 */
void *aer_core_open(const uint8_t *bytes, size_t len);

/*
 * Execute a JSON command with the `op` discriminator. Success always includes
 * the complete snapshot: {"ok":true,"data":{...},"error":null}.
 * Failure returns {"ok":false,"data":null,"error":"..."}.
 * Commands: snapshot; save_session(pages,activeID); visit(url,title);
 * bookmark_toggle(url,title); bookmark_add(url,title); bookmark_remove(id); preferences_save(preferences);
 * history_clear; bookmarks_clear. bookmark_remove is idempotent for missing IDs.
 * Snapshot fields: pages, activeID, bookmarks, history, preferences.
 * Input is UTF-8, limited to 1 MiB, and is never retained after the call.
 * A NULL bytes pointer is only valid for len == 0. A NULL handle yields an error.
 * Call/open/close operations for a handle MUST be serialized on one queue;
 * no operation may overlap aer_core_close, and closed handles cannot be reused.
 * The returned bytes are not NUL-terminated. Copy len bytes and release the
 * buffer exactly once with aer_core_buffer_free. Never use free/delete on it.
 */
AerBuffer aer_core_call(void *handle, const uint8_t *bytes, size_t len);

/* Only pass the exact, unmodified buffer returned by aer_core_call, once.
 * The zero-initialized {NULL,0} buffer is accepted as a no-op. */
void aer_core_buffer_free(AerBuffer buffer);

/* NULL is accepted as a no-op. All other handles must come from aer_core_open. */
void aer_core_close(void *handle);

#ifdef __cplusplus
}
#endif

#endif
