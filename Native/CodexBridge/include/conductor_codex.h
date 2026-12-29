#ifndef CONDUCTOR_CODEX_H
#define CONDUCTOR_CODEX_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    CONDUCTOR_CODEX_OK = 0,
    CONDUCTOR_CODEX_AGAIN = 1,
    CONDUCTOR_CODEX_TOO_SMALL = 2,
    CONDUCTOR_CODEX_CLOSED = -1,
    CONDUCTOR_CODEX_INVALID = -2,
    CONDUCTOR_CODEX_INTERNAL = -3,
    CONDUCTOR_CODEX_MAX_FRAME = 64 * 1024 * 1024
};

uint32_t conductor_codex_abi_version(void);

// Returns zero on startup failure. Keep this library loaded for the lifetime
// of the process. Close every nonzero handle, including after terminal errors.
uint64_t conductor_codex_open(void);

// Serialize sends per handle. Pass one UTF-8 JSON frame with optional final LF.
// No pointer is retained. AGAIN means the frame was not queued; retry in order.
int32_t conductor_codex_send(uint64_t handle, const uint8_t *bytes, size_t len);

// Use one reader per handle, independent of the writer. AGAIN means no frame
// arrived before timeout_ms (zero polls). OK copies one frame without LF or NUL
// and sets *length. TOO_SMALL sets *length and keeps the frame for the next call.
// Supply a writable size_t separate from the buffer. NULL buffer requires zero
// capacity. The caller owns all storage throughout.
int32_t conductor_codex_recv(uint64_t handle, uint8_t *buffer, size_t capacity,
                             size_t *length, uint32_t timeout_ms);

// Invalidates the handle and requests cancellation without joining active turns.
// Concurrent calls already in flight may finish. Repeated close returns CLOSED.
int32_t conductor_codex_close(uint64_t handle);

// Optional, repeatable wait after close. OK means upstream shutdown finished.
// AGAIN means still running at timeout_ms (zero polls). INVALID for open handles.
// Never wait on a UI thread. Independent sessions can continue during the wait.
int32_t conductor_codex_wait_for_exit(uint64_t handle, uint32_t timeout_ms);

#ifdef __cplusplus
}
#endif
#endif
