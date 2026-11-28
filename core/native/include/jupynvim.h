/* jupynvim.h: the C ABI of libjupynvim, the in-process library.
 *
 * Versioning: jnv_abi_version() returns (major << 16) | minor. A loader
 * accepts a library whose major equals its own and whose minor is at least
 * the one it needs. Adding a function, a job kind, a status or a flag bumps
 * the minor; changing or removing anything declared here bumps the major.
 * The library's version (jnv_version) also equals the plugin's.
 *
 * Memory: every jnv_buf the library returns belongs to the caller until it
 * calls jnv_buf_free. Input given to jnv_call is read during the call only,
 * and so is the text a kind 1537 request points at (jnv_outtext_req, below).
 * Input given to jnv_submit without JNV_FLAG_COPY is read in place by a
 * worker: the caller keeps it alive and unchanged until jnv_poll has
 * returned that job's jnv_done, or for the rest of the process after
 * jnv_close. The text a submitted kind 1537 request points at follows that
 * rule with or without JNV_FLAG_COPY, which copies the request only.
 *
 * Threads: call every function from one thread. Submitted jobs run on the
 * library's worker threads; a finished batch writes one byte to the wake fd
 * and jnv_poll collects the results. The library never writes to stdout or
 * stderr and never unwinds into the caller: a panic becomes JNV_PANIC with
 * its message as the result.
 *
 * Job kinds by range: 0x0001-0x00ff diagnostics (below); later features
 * take 0x0100 painter, 0x0200 markdown, 0x0300 tables, 0x0400 widgets,
 * 0x0500 images, 0x0600 output text (JNV_KIND_OUTTEXT and
 * JNV_KIND_OUTTEXT_WINDOW, ABI 1.2; text, or a request pointing at it, in;
 * a doc of src/outtext out), 0x0700 RPC framing, 0x0800 palette
 * (JNV_KIND_PALETTE and the two after it, ABI 1.1; text in, text out).
 */
#ifndef JUPYNVIM_H
#define JUPYNVIM_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* JNV-CDEF-BEGIN */
typedef struct jnv_ctx jnv_ctx;
typedef struct jnv_buf { const uint8_t *ptr; size_t len; } jnv_buf;
typedef struct jnv_done { uint64_t job; uint32_t kind; int32_t status; jnv_buf *result; } jnv_done;
enum {
  JNV_OK = 0, JNV_ERR = 1, JNV_PANIC = 2, JNV_CANCELLED = 3,
  JNV_EINVAL = 4, JNV_EKIND = 5, JNV_ESHUTDOWN = 6, JNV_ENOJOB = 7
};
enum { JNV_PRIO_VISIBLE = 0, JNV_PRIO_NORMAL = 1, JNV_PRIO_BACKGROUND = 2, JNV_FLAG_COPY = 256 };
enum {
  JNV_KIND_NOP = 1, JNV_KIND_ECHO = 2, JNV_KIND_BYTESUM = 3, JNV_KIND_PTR = 4,
  JNV_KIND_SLEEP = 5, JNV_KIND_PANIC = 6, JNV_KIND_FILL = 7
};
enum { JNV_KIND_OUTTEXT = 1536, JNV_KIND_OUTTEXT_WINDOW = 1537 };
typedef struct jnv_outtext_req { uint64_t text; uint64_t len; uint32_t head; uint32_t tail; } jnv_outtext_req;
enum { JNV_KIND_PALETTE = 2048, JNV_KIND_PALETTE_SCHEMA = 2049, JNV_KIND_PALETTE_READABLE = 2050 };
enum { JNV_SIZEOF_BUF = 1, JNV_SIZEOF_DONE = 2 };
uint32_t jnv_abi_version(void);
const char *jnv_version(void);
size_t jnv_sizeof(uint32_t which);
int32_t jnv_kind_supported(uint32_t kind);
uint64_t jnv_live_buffers(void);
void jnv_buf_free(jnv_buf *buf);
jnv_ctx *jnv_open(uint32_t workers, jnv_buf **err);
int32_t jnv_wake_fd(jnv_ctx *ctx);
uint32_t jnv_workers(const jnv_ctx *ctx);
void jnv_close(jnv_ctx *ctx);
int32_t jnv_call(jnv_ctx *ctx, uint32_t kind, const char *data, size_t len, jnv_buf **out);
int32_t jnv_submit(jnv_ctx *ctx, uint32_t kind, uint32_t flags, const char *data, size_t len, uint64_t *job);
int32_t jnv_cancel(jnv_ctx *ctx, uint64_t job);
size_t jnv_poll(jnv_ctx *ctx, jnv_done *out, size_t cap);
/* JNV-CDEF-END */
#ifdef __cplusplus
}
#endif
#endif
