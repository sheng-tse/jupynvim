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
 * Input given to jnv_submit without JNV_FLAG_COPY, and the head and body
 * given to jnv_web_send, are read in place by the library's threads: the
 * caller keeps them alive and unchanged until jnv_poll has returned that
 * job's jnv_done, or for the rest of the process after jnv_close. The text
 * a submitted kind 1537 request points at follows that rule with or
 * without JNV_FLAG_COPY, which copies the request only. A call that fails
 * keeps nothing.
 *
 * The text store (jnv_text_*, ABI 1.3) holds a text that grows, for the jobs
 * of kind 1538 (JNV_KIND_OUTTEXT_STORE_WINDOW). It is a handle of its own and
 * needs no context. jnv_text_new(borrowed, len) lends the library len bytes
 * without copying them: they stay alive and unchanged until jnv_text_free, or
 * until the first jnv_text_append and the jnv_done of every job submitted
 * before that append have been polled (the first append copies them once).
 * jnv_text_append copies the bytes it is given during the call; it never
 * writes below the length a job was given, so appends while a job runs are
 * allowed, and the job reads the first len bytes its request names (len is at
 * most jnv_text_len at the time of the submit). A store stays alive until the
 * jnv_done of every job submitted over it has been polled (for the rest of the
 * process after jnv_close, as for any submitted input). jnv_text_new returns
 * NULL for NULL bytes with a length, a length past 0xffffffff (the largest
 * text a doc can hold) or when it cannot allocate; jnv_text_append returns 0,
 * -1 for a NULL store or NULL data with a length, and -2 when the text would
 * pass 0xffffffff bytes or memory ran out (nothing was added);
 * jnv_text_len(NULL) is 0; jnv_text_free(NULL) does nothing. A kind 1538 job
 * over a NULL store, a length past the store's or a request of another size
 * ends with JNV_ERR and the message as the result.
 *
 * The frame reader (jnv_frames_*, ABI 1.3) is a handle of its own and needs
 * no context. jnv_frames_push copies the bytes it is given during the call.
 * The payload jnv_frames_next gives points into the reader's buffer: read it
 * in place and do not write to it; it stays valid until the next
 * jnv_frames_push or jnv_frames_next on that reader, or jnv_frames_free.
 * jnv_frames_new returns NULL when it cannot make a reader; jnv_frames_push
 * returns 0, or -1 for a NULL reader or NULL data with a length;
 * jnv_frames_next returns 1 with *ptr and *len set to a payload (a frame of
 * 0 bytes included), 0 with *ptr NULL and *len 0 when no frame is complete,
 * and -1 for a NULL reader, ptr or len; jnv_frames_free(NULL) does nothing.
 *
 * Threads: call every function from one thread. Submitted jobs run on the
 * library's worker threads; a finished batch writes one byte to the wake fd
 * and jnv_poll collects the results. The library never writes to stdout or
 * stderr and never unwinds into the caller: a panic becomes JNV_PANIC with
 * its message as the result.
 *
 * Job kinds by range: 0x0001-0x00ff diagnostics (below); later features
 * take 0x0100 painter, 0x0200 markdown, 0x0300 tables, 0x0400 widgets,
 * 0x0500 images (JNV_KIND_IMAGE_PROBE and the nine after it, ABI 1.5: bytes
 * in, bytes out; the formats are in the library's image::wire), 0x0600
 * output text (JNV_KIND_OUTTEXT and
 * JNV_KIND_OUTTEXT_WINDOW, ABI 1.2; text, or a request pointing at it, in;
 * a doc of src/outtext out; JNV_KIND_OUTTEXT_STORE_WINDOW, ABI 1.3, a request
 * pointing at a jnv_text in, the same window doc out), 0x0700 RPC framing
 * (reserved; the framer is the jnv_frames functions, not a job), 0x0800 palette
 * (JNV_KIND_PALETTE and the two after it, ABI 1.1; text in, text out),
 * 0x0900 web (JNV_KIND_WEB and JNV_KIND_WEB_EVENT, ABI 1.4: the
 * completion kinds of the web engine, never pool jobs: jnv_kind_supported
 * answers 0 for them).
 *
 * The web engine (ABI 1.4). A helper process, jupynvim-web, renders HTML
 * to pixels; the library starts it on the first request, talks to it on
 * two threads of its own and hands every result to jnv_poll. Calls never
 * wait for the helper.
 *
 * jnv_web_config takes key=value lines: helper=<absolute path> (required),
 * log=<path> (the helper's stderr, appended, created with mode 0600 by the
 * library before each start; its directory must exist, else the engine is
 * unavailable with a reason that names the log), cache_bytes=<n> (100663296),
 * idle_exit_ms=<n> (600000; 0 never), request_timeout_ms=<n> (30000),
 * crash_limit=<n> (3), crash_window_ms=<n> (60000) and hello=<one JSON
 * line> (required; sent to the helper as its hello, untouched). An unknown
 * key, a missing required key, a key given twice, a line without =, a
 * value that is not a number where one is due, a limit of 0, a NUL or a
 * relative helper path is JNV_EINVAL. It never starts anything. Calling it
 * again replaces the config for the next start, applies the cache budget
 * and the library's timers at once, and clears a stopped state with a
 * reason (unavailable or failing); a running helper keeps running. The
 * environment the helper gets is the caller's, as it was at this call.
 *
 * jnv_web_send reads head and body in place, never copying them, as
 * jnv_submit without JNV_FLAG_COPY reads its input: the caller keeps both
 * alive and unchanged until jnv_poll has returned the request's jnv_done,
 * or for the rest of the process after jnv_close (a refused call keeps
 * neither). It puts the request in the library's queue and returns JNV_OK
 * with *job, an id from the same counter as jnv_submit's. JNV_EINVAL for a
 * NULL context or job, NULL data
 * with a length, an op not listed in JNV_WEB_*, view 0 for a view op, a
 * flag other than JNV_WEB_CACHE, JNV_WEB_CACHE on anything but
 * JNV_WEB_RENDER, a head above 4 MiB or a request above 256 MiB, or no
 * config yet. The completion comes through jnv_poll with kind
 * JNV_KIND_WEB: status JNV_OK with the reply JSON, JNV_ERR with an error
 * JSON {"error":..,"code":..}, or JNV_CANCELLED with
 * {"error":"cancelled","code":"cancelled"}. A reply with a frame gets
 * "frame":<id> and "cached":<bool> added. A JNV_WEB_RENDER with
 * JNV_WEB_CACHE whose bytes equal an earlier one's is answered from the
 * frame cache with "cached":true, without the helper (and without starting
 * it), in any state: while a helper starts, while restarts pause, or
 * when the helper is unavailable. A view op on a view while no helper
 * runs fails code bad_request.
 * Error codes the library adds: stopped (jnv_web_stop), crashed (the
 * helper died twice with the request), failing (restarts paused after too
 * many crashes, or the helper is unavailable: refused the hello, cannot
 * be started, or its log cannot be opened), no_reply (the helper answered
 * pings but not the request) and engine (a frame that cannot be mapped, or
 * a reply that is not a JSON object).
 *
 * Events come through jnv_poll with job 0, kind JNV_KIND_WEB_EVENT, status
 * JNV_OK and a JSON object with "event": "frame" (a live view changed; it
 * has "frame":<id>), "message" (a page posted a value), "view_lost" (the
 * view is gone: reason "engine restarted" after a crash, "stopped" after
 * jnv_web_stop, or the helper's own), or "engine" with "state" one of
 * started, stopped (reason stop or idle; only for a helper that posted
 * started), crashed, failing or unavailable, and "pid", "engine" (the
 * engine's name once the helper's hello succeeded, else null) and
 * "reason" (null for started). An event the library cannot pass on (a head
 * that is not a JSON object, a frame event without a usable frame) is
 * counted in the state's dropped_events and logged (the first 100); a view
 * the helper lost that way still gets view_lost, reason "the web helper
 * lost the view".
 *
 * jnv_web_frame gives a buffer over a frame's pixels: RGBA, 8 bits each,
 * straight alpha, sRGB, rows of width x 4 bytes, or, for a render asked
 * with format png, the PNG's bytes; read in place and freed with
 * jnv_buf_free. It stays valid after the frame is evicted and after
 * jnv_close. JNV_ENOJOB when the frame is unknown or evicted. Frames live
 * in one store bounded by cache_bytes, oldest first out, except the latest
 * frame of each open live view, which stays while the view is open
 * whatever its size and the budget (even 0). The frame a reply names
 * stays, whatever the budget, at least until the next jnv_poll call after
 * the one that returned that reply: fetch it while handling the reply. A
 * frame event's frame stays while it is its view's latest (the event of a
 * newer one follows). A live frame leaves the store once its view's newer
 * frame replaced it and no unhandled reply names it, so an animating view
 * never pushes static renders out of the cache: to use a live frame later,
 * take its buffer while handling its reply or event. A closed or lost
 * view's last frame stays until the budget takes it.
 *
 * jnv_web_state gives a JSON object: state (unconfigured, stopped,
 * starting, running, failing, unavailable or closed), reason, pid, hello
 * (the helper's hello reply, or its refusal), starts, crashes, inflight,
 * queued, views, cache_bytes, cache_budget, cache_entries, frames,
 * dropped_events, late_reads, deferred, kept, held and log. deferred counts the
 * completions that waited until the library had finished reading their
 * request's bytes (a completion is never posted while they are read);
 * kept counts the helper's replies held back until the library had
 * finished sending their request; late_reads counts requests found
 * completed past that rule, a check of the library that is always 0. A
 * failing state reads stopped once its pause is over.
 *
 * jnv_web_stop stops the helper now and never waits: every request not yet
 * answered fails code stopped, and each open view gets view_lost reason
 * stopped. The next request starts a new helper.
 *
 * jnv_cancel also cancels web requests: one still queued completes
 * JNV_CANCELLED at once; one the helper has is cancelled there and
 * completes when the helper answers. jnv_close shuts the web engine down
 * first, without waiting: the helper sees its connection end and exits.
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
typedef struct jnv_frames jnv_frames;
typedef struct jnv_text jnv_text;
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
enum {
  JNV_KIND_IMAGE_PROBE = 1280, JNV_KIND_IMAGE_PREPARE = 1281, JNV_KIND_IMAGE_UNLINK = 1282,
  JNV_KIND_IMAGE_QUERY = 1283, JNV_KIND_TMUX_WRAP = 1284, JNV_KIND_TTY_SIZE = 1285,
  JNV_KIND_B64_ENCODE = 1286, JNV_KIND_IMAGE_SHM_STAT = 1287, JNV_KIND_DISPLAY_SCALE = 1288,
  JNV_KIND_FONT_DIR = 1289
};
enum { JNV_KIND_OUTTEXT = 1536, JNV_KIND_OUTTEXT_WINDOW = 1537, JNV_KIND_OUTTEXT_STORE_WINDOW = 1538 };
typedef struct jnv_outtext_req { uint64_t text; uint64_t len; uint32_t head; uint32_t tail; } jnv_outtext_req;
typedef struct jnv_outtext_store_req { uint64_t text; uint64_t len; uint32_t head; uint32_t tail; } jnv_outtext_store_req;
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
jnv_frames *jnv_frames_new(void);
int32_t jnv_frames_push(jnv_frames *f, const char *data, size_t len);
int32_t jnv_frames_next(jnv_frames *f, const uint8_t **ptr, size_t *len);
void jnv_frames_free(jnv_frames *f);
jnv_text *jnv_text_new(const char *borrowed, size_t len);
int32_t jnv_text_append(jnv_text *t, const char *data, size_t len);
uint64_t jnv_text_len(const jnv_text *t);
void jnv_text_free(jnv_text *t);
enum { JNV_KIND_WEB = 2304, JNV_KIND_WEB_EVENT = 2305 };
enum {
  JNV_WEB_RENDER = 2, JNV_WEB_VIEW_OPEN = 3, JNV_WEB_VIEW_LOAD = 4, JNV_WEB_VIEW_RESIZE = 5,
  JNV_WEB_VIEW_INPUT = 6, JNV_WEB_VIEW_POST = 7, JNV_WEB_VIEW_EVAL = 8, JNV_WEB_VIEW_CAPTURE = 9,
  JNV_WEB_VIEW_VISIBLE = 10, JNV_WEB_VIEW_CLOSE = 11, JNV_WEB_PING = 13, JNV_WEB_DEBUG = 15
};
enum { JNV_WEB_CACHE = 4 };
int32_t jnv_web_config(jnv_ctx *ctx, const char *text, size_t len);
int32_t jnv_web_send(jnv_ctx *ctx, uint32_t op, uint64_t view, uint32_t flags, const char *head, size_t head_len, const char *body, size_t body_len, uint64_t *job);
int32_t jnv_web_frame(jnv_ctx *ctx, uint64_t frame, jnv_buf **out);
int32_t jnv_web_state(jnv_ctx *ctx, jnv_buf **out);
int32_t jnv_web_stop(jnv_ctx *ctx);
/* JNV-CDEF-END */
#ifdef __cplusplus
}
#endif
#endif
