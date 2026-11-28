/* abi_check: load libjupynvim the way LuaJIT's FFI does (dlopen, dlsym)
 * and check its C ABI against include/jupynvim.h.
 *
 *   cc -std=gnu99 -Wall -Wextra -Werror -I core/native/include \
 *      tests/lib/native/abi_check.c -o abi_check        (add -ldl on Linux)
 *   abi_check LIB [VERSION]
 *
 * Every export is type-checked against the header's prototype at compile
 * time, so a header that drifts from this program fails to build. At run
 * time it checks the ABI major and minor, the version (when given), the
 * struct sizes, a call on the calling thread, the image kinds, the output
 * text kinds' docs
 * (the full one and the window of a request that points at the text), a
 * caught panic, the frame reader (frames cut inside a header and a
 * payload, NULL answers), the text store and the window kind over it
 * (appends, a borrowed text, a length below the store's, NULL answers), a
 * worker round trip through the wake fd, that jnv_close ends the wake fd
 * and frees the descriptors a context holds, that a fresh context's web
 * client is unconfigured and refuses a send until it has a config, every
 * NULL-handle answer, that no buffer is left, and that the library stays
 * mapped after dlclose (it must never be unloaded while its worker threads
 * may run). Prints "ok <check>" or "FAIL <check>" per check, then "ALL ABI
 * CHECKS PASSED" (exit 0) or "<n> ABI CHECKS FAILED" (exit 1). C99 plus
 * POSIX and RTLD_NOLOAD (an extension every target's libc has; on Linux it
 * needs _GNU_SOURCE, defined below).
 */
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE 1
#endif
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "jupynvim.h"

static uint32_t (*p_abi_version)(void);
static const char *(*p_version)(void);
static size_t (*p_sizeof)(uint32_t which);
static int32_t (*p_kind_supported)(uint32_t kind);
static uint64_t (*p_live_buffers)(void);
static void (*p_buf_free)(jnv_buf *buf);
static jnv_ctx *(*p_open)(uint32_t workers, jnv_buf **err);
static int32_t (*p_wake_fd)(jnv_ctx *ctx);
static uint32_t (*p_workers)(const jnv_ctx *ctx);
static void (*p_close)(jnv_ctx *ctx);
static int32_t (*p_call)(jnv_ctx *ctx, uint32_t kind, const char *data, size_t len, jnv_buf **out);
static int32_t (*p_submit)(jnv_ctx *ctx, uint32_t kind, uint32_t flags, const char *data, size_t len,
                           uint64_t *job);
static int32_t (*p_cancel)(jnv_ctx *ctx, uint64_t job);
static size_t (*p_poll)(jnv_ctx *ctx, jnv_done *out, size_t cap);
static jnv_frames *(*p_frames_new)(void);
static int32_t (*p_frames_push)(jnv_frames *f, const char *data, size_t len);
static int32_t (*p_frames_next)(jnv_frames *f, const uint8_t **ptr, size_t *len);
static void (*p_frames_free)(jnv_frames *f);
static jnv_text *(*p_text_new)(const char *borrowed, size_t len);
static int32_t (*p_text_append)(jnv_text *t, const char *data, size_t len);
static uint64_t (*p_text_len)(const jnv_text *t);
static void (*p_text_free)(jnv_text *t);
static int32_t (*p_web_config)(jnv_ctx *ctx, const char *text, size_t len);
static int32_t (*p_web_send)(jnv_ctx *ctx, uint32_t op, uint64_t view, uint32_t flags, const char *head,
                             size_t head_len, const char *body, size_t body_len, uint64_t *job);
static int32_t (*p_web_frame)(jnv_ctx *ctx, uint64_t frame, jnv_buf **out);
static int32_t (*p_web_state)(jnv_ctx *ctx, jnv_buf **out);
static int32_t (*p_web_stop)(jnv_ctx *ctx);

/* Each pointer above has exactly the type of the header's prototype: the
 * assignments only type-check (sizeof never evaluates its operand, so no
 * symbol is referenced) and an incompatible type is an error under -Werror.
 * clang notes that an unevaluated assignment has no effect, which is the
 * point here, so that one note is off for this function only. */
#ifdef __clang__
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunevaluated-expression"
#endif
static void typecheck(void) {
    (void)sizeof(p_abi_version = jnv_abi_version);
    (void)sizeof(p_version = jnv_version);
    (void)sizeof(p_sizeof = jnv_sizeof);
    (void)sizeof(p_kind_supported = jnv_kind_supported);
    (void)sizeof(p_live_buffers = jnv_live_buffers);
    (void)sizeof(p_buf_free = jnv_buf_free);
    (void)sizeof(p_open = jnv_open);
    (void)sizeof(p_wake_fd = jnv_wake_fd);
    (void)sizeof(p_workers = jnv_workers);
    (void)sizeof(p_close = jnv_close);
    (void)sizeof(p_call = jnv_call);
    (void)sizeof(p_submit = jnv_submit);
    (void)sizeof(p_cancel = jnv_cancel);
    (void)sizeof(p_poll = jnv_poll);
    (void)sizeof(p_frames_new = jnv_frames_new);
    (void)sizeof(p_frames_push = jnv_frames_push);
    (void)sizeof(p_frames_next = jnv_frames_next);
    (void)sizeof(p_frames_free = jnv_frames_free);
    (void)sizeof(p_text_new = jnv_text_new);
    (void)sizeof(p_text_append = jnv_text_append);
    (void)sizeof(p_text_len = jnv_text_len);
    (void)sizeof(p_text_free = jnv_text_free);
    (void)sizeof(p_web_config = jnv_web_config);
    (void)sizeof(p_web_send = jnv_web_send);
    (void)sizeof(p_web_frame = jnv_web_frame);
    (void)sizeof(p_web_state = jnv_web_state);
    (void)sizeof(p_web_stop = jnv_web_stop);
}
#ifdef __clang__
#pragma clang diagnostic pop
#endif

static int failures = 0;

static void check(int cond, const char *what) {
    if (cond) {
        printf("ok %s\n", what);
    } else {
        printf("FAIL %s\n", what);
        failures++;
    }
}

/* dlsym into a function pointer without a cast between object and function
 * pointers (POSIX guarantees they have the same representation). */
#define LOAD(var, name)                                                   \
    do {                                                                  \
        void *sym_ = dlsym(lib, name);                                    \
        check(sym_ != NULL, "dlsym " name);                               \
        if (sym_ != NULL) memcpy(&(var), &sym_, sizeof(var));             \
        else missing++;                                                   \
    } while (0)

/* The buffer holds exactly the len bytes of s. */
static int buf_is(const jnv_buf *b, const char *s, size_t len) {
    return b != NULL && b->ptr != NULL && b->len == len && memcmp(b->ptr, s, len) == 0;
}

/* The buffer's bytes contain the NUL-terminated needle. */
static int buf_contains(const jnv_buf *b, const char *needle) {
    size_t n = strlen(needle);
    if (b == NULL || b->ptr == NULL || b->len < n) return 0;
    for (size_t i = 0; i + n <= b->len; i++) {
        if (memcmp(b->ptr + i, needle, n) == 0) return 1;
    }
    return 0;
}

/* Open descriptors of this process, counted over 0 to 4095 (a new
 * descriptor takes the lowest free number). */
static int open_fds(void) {
    int n = 0;
    for (int fd = 0; fd < 4096; fd++) {
        if (fcntl(fd, F_GETFD) != -1) n++;
    }
    return n;
}

/* Read fd until end of file: 1 when it came, 0 when ms passed with nothing
 * to read. Wake bytes still in the socket are read and skipped on the way. */
static int reads_eof_within(int fd, int ms) {
    char buf[64];
    for (int i = 0; i < 64; i++) {
        struct pollfd pfd = {fd, POLLIN, 0};
        int ready = poll(&pfd, 1, ms);
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0) return 0;
        ssize_t n = read(fd, buf, sizeof buf);
        if (n == 0) return 1;
        if (n < 0 && errno != EINTR) return 0;
    }
    return 0;
}

static int finish(void) {
    if (failures == 0) {
        printf("ALL ABI CHECKS PASSED\n");
        return 0;
    }
    printf("%d ABI CHECKS FAILED\n", failures);
    return 1;
}

int main(int argc, char **argv) {
    typecheck();
    if (argc < 2 || argc > 3) {
        fprintf(stderr, "usage: %s LIB [VERSION]\n", argv[0]);
        return 2;
    }
    const char *path = argv[1];
    const char *want_version = argc == 3 ? argv[2] : NULL;
    char what[256];

    void *lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (lib == NULL) {
        printf("FAIL dlopen %s: %s\n", path, dlerror());
        failures++;
        return finish();
    }
    printf("ok dlopen %s\n", path);

    int missing = 0;
    LOAD(p_abi_version, "jnv_abi_version");
    LOAD(p_version, "jnv_version");
    LOAD(p_sizeof, "jnv_sizeof");
    LOAD(p_kind_supported, "jnv_kind_supported");
    LOAD(p_live_buffers, "jnv_live_buffers");
    LOAD(p_buf_free, "jnv_buf_free");
    LOAD(p_open, "jnv_open");
    LOAD(p_wake_fd, "jnv_wake_fd");
    LOAD(p_workers, "jnv_workers");
    LOAD(p_close, "jnv_close");
    LOAD(p_call, "jnv_call");
    LOAD(p_submit, "jnv_submit");
    LOAD(p_cancel, "jnv_cancel");
    LOAD(p_poll, "jnv_poll");
    LOAD(p_frames_new, "jnv_frames_new");
    LOAD(p_frames_push, "jnv_frames_push");
    LOAD(p_frames_next, "jnv_frames_next");
    LOAD(p_frames_free, "jnv_frames_free");
    LOAD(p_text_new, "jnv_text_new");
    LOAD(p_text_append, "jnv_text_append");
    LOAD(p_text_len, "jnv_text_len");
    LOAD(p_text_free, "jnv_text_free");
    LOAD(p_web_config, "jnv_web_config");
    LOAD(p_web_send, "jnv_web_send");
    LOAD(p_web_frame, "jnv_web_frame");
    LOAD(p_web_state, "jnv_web_state");
    LOAD(p_web_stop, "jnv_web_stop");
    if (missing > 0) return finish();

    uint32_t abi = p_abi_version();
    snprintf(what, sizeof what, "ABI major 1 (library 0x%08x)", (unsigned)abi);
    check(abi >> 16 == 1, what);
    snprintf(what, sizeof what, "ABI minor at least 5, the web functions and the image kinds (library 0x%08x)", (unsigned)abi);
    check((abi & 0xffff) >= 5, what);

    const char *version = p_version();
    if (want_version != NULL) {
        snprintf(what, sizeof what, "version %s (library %s)", want_version, version ? version : "(null)");
        check(version != NULL && strcmp(version, want_version) == 0, what);
    } else {
        check(version != NULL && version[0] != '\0', "version is a non-empty string");
    }

    snprintf(what, sizeof what, "jnv_sizeof(JNV_SIZEOF_BUF) == sizeof(jnv_buf) == %zu (library %zu)",
             sizeof(jnv_buf), p_sizeof(JNV_SIZEOF_BUF));
    check(p_sizeof(JNV_SIZEOF_BUF) == sizeof(jnv_buf), what);
    snprintf(what, sizeof what, "jnv_sizeof(JNV_SIZEOF_DONE) == sizeof(jnv_done) == %zu (library %zu)",
             sizeof(jnv_done), p_sizeof(JNV_SIZEOF_DONE));
    check(p_sizeof(JNV_SIZEOF_DONE) == sizeof(jnv_done), what);

    check(p_kind_supported(JNV_KIND_ECHO) == 1, "jnv_kind_supported(ECHO) == 1");
    check(p_kind_supported(0) == 0, "jnv_kind_supported(0) == 0");
    check(p_kind_supported(JNV_KIND_IMAGE_PROBE) == 1 && p_kind_supported(JNV_KIND_IMAGE_PREPARE) == 1 &&
              p_kind_supported(JNV_KIND_IMAGE_UNLINK) == 1 && p_kind_supported(JNV_KIND_IMAGE_QUERY) == 1 &&
              p_kind_supported(JNV_KIND_TMUX_WRAP) == 1 && p_kind_supported(JNV_KIND_TTY_SIZE) == 1 &&
              p_kind_supported(JNV_KIND_B64_ENCODE) == 1 && p_kind_supported(JNV_KIND_IMAGE_SHM_STAT) == 1 &&
              p_kind_supported(JNV_KIND_DISPLAY_SCALE) == 1 && p_kind_supported(JNV_KIND_FONT_DIR) == 1,
          "jnv_kind_supported is 1 for the ten image kinds");
    check(p_kind_supported(JNV_KIND_OUTTEXT) == 1, "jnv_kind_supported(OUTTEXT) == 1");
    check(p_kind_supported(JNV_KIND_OUTTEXT_WINDOW) == 1, "jnv_kind_supported(OUTTEXT_WINDOW) == 1");
    check(sizeof(jnv_outtext_req) == 24, "sizeof(jnv_outtext_req) == 24");
    check(p_kind_supported(JNV_KIND_WEB) == 0 && p_kind_supported(JNV_KIND_WEB_EVENT) == 0,
          "jnv_kind_supported(JNV_KIND_WEB, JNV_KIND_WEB_EVENT) == 0 (completion kinds, not pool jobs)");

    jnv_buf *err = NULL;
    jnv_ctx *ctx = p_open(1, &err);
    if (ctx == NULL) {
        if (err != NULL) {
            printf("FAIL jnv_open(1): %.*s\n", (int)err->len, (const char *)err->ptr);
            p_buf_free(err);
        } else {
            printf("FAIL jnv_open(1) returned NULL without a message\n");
        }
        failures++;
    } else {
        check(err == NULL, "jnv_open(1) leaves *err NULL");
        check(p_workers(ctx) == 1, "jnv_workers == 1");

        jnv_buf *out = NULL;
        int32_t st = p_call(ctx, JNV_KIND_ECHO, "abc", 3, &out);
        check(st == JNV_OK && buf_is(out, "abc", 3), "jnv_call ECHO \"abc\"");
        p_buf_free(out);

        out = NULL;
        st = p_call(ctx, JNV_KIND_TMUX_WRAP, "a\033b", 3, &out);
        check(st == JNV_OK && buf_is(out, "\033Ptmux;a\033\033b\033\\", 13), "jnv_call TMUX_WRAP doubles the ESC");
        p_buf_free(out);

        out = NULL;
        st = p_call(ctx, JNV_KIND_B64_ENCODE, "abcd", 4, &out);
        check(st == JNV_OK && buf_is(out, "YWJjZA==", 8), "jnv_call B64_ENCODE \"abcd\"");
        p_buf_free(out);

        out = NULL;
        st = p_call(ctx, JNV_KIND_PANIC, "boom", 4, &out);
        snprintf(what, sizeof what, "jnv_call PANIC caught (status %d, message %.*s)", (int)st,
                 out ? (int)(out->len > 120 ? 120 : out->len) : 0, out ? (const char *)out->ptr : "");
        check(st == JNV_PANIC && buf_contains(out, "boom"), what);
        p_buf_free(out);

        /* Output text: "a" is one row of one byte, 24 + 16 + 1 bytes in
         * the doc, which begins with its magic and is 4-byte aligned. */
        out = NULL;
        st = p_call(ctx, JNV_KIND_OUTTEXT, "a", 1, &out);
        snprintf(what, sizeof what, "jnv_call OUTTEXT \"a\" gives a doc of 24 + 16 + 1 bytes (status %d, length %zu)",
                 (int)st, out ? out->len : (size_t)0);
        check(st == JNV_OK && out != NULL && out->len == 24 + 16 + 1 && memcmp(out->ptr, "JNO1", 4) == 0 &&
                  ((uintptr_t)out->ptr % 4) == 0,
              what);
        p_buf_free(out);

        /* The window kind: a request that points at the text, head 1 and
         * tail 1 over "a\nb\nc". Three pieces, the first and the last
         * shown: a doc of 40 + 2 * 16 + 2 bytes ("ac") that begins with
         * its magic. */
        {
            static const char text[] = "a\nb\nc";
            jnv_outtext_req req;
            memset(&req, 0, sizeof req);
            req.text = (uint64_t)(uintptr_t)text;
            req.len = sizeof text - 1;
            req.head = 1;
            req.tail = 1;
            out = NULL;
            st = p_call(ctx, JNV_KIND_OUTTEXT_WINDOW, (const char *)&req, sizeof req, &out);
            snprintf(what, sizeof what, "jnv_call OUTTEXT_WINDOW over \"a\\nb\\nc\" gives a JNOW doc of 74 bytes (status %d, length %zu)",
                     (int)st, out ? out->len : (size_t)0);
            check(st == JNV_OK && out != NULL && out->len == 74 && memcmp(out->ptr, "JNOW", 4) == 0 &&
                      ((uintptr_t)out->ptr % 4) == 0,
                  what);
            if (out != NULL && out->len >= 40) {
                uint32_t w[10];
                memcpy(w, out->ptr, sizeof w);
                snprintf(what, sizeof what,
                         "the window doc: nrows %u, npieces %u, head_rows %u, tail_first %u, last %u", (unsigned)w[1],
                         (unsigned)w[6], (unsigned)w[7], (unsigned)w[8], (unsigned)w[9]);
                check(w[1] == 2 && w[6] == 3 && w[7] == 1 && w[8] == 3 && w[9] == 3, what);
                check(out->len == 74 && memcmp((const char *)out->ptr + 72, "ac", 2) == 0,
                      "the window doc's text is \"ac\"");
            } else {
                check(0, "the window doc has a header");
            }
            p_buf_free(out);

            /* A request of the wrong size is an error with a message. */
            out = NULL;
            st = p_call(ctx, JNV_KIND_OUTTEXT_WINDOW, (const char *)&req, sizeof req - 1, &out);
            check(st == JNV_ERR && out != NULL && buf_contains(out, "outtext"), "jnv_call OUTTEXT_WINDOW with 23 bytes is JNV_ERR");
            p_buf_free(out);
        }

        int32_t fd = p_wake_fd(ctx);
        check(fd >= 0, "jnv_wake_fd returns the read end");
        check(p_wake_fd(ctx) == -1, "jnv_wake_fd a second time is -1");
        uint64_t job = 0;
        st = p_submit(ctx, JNV_KIND_ECHO, JNV_PRIO_NORMAL, "xyz", 3, &job);
        check(st == JNV_OK && job >= 1, "jnv_submit ECHO \"xyz\"");
        if (fd >= 0 && st == JNV_OK) {
            struct pollfd pfd = {fd, POLLIN, 0};
            int ready = poll(&pfd, 1, 2000);
            check(ready > 0, "the wake fd becomes readable within 2 s");
            char byte;
            check(ready > 0 && read(fd, &byte, 1) == 1, "one wake byte read");
            jnv_done done[4];
            memset(done, 0, sizeof done);
            size_t n = ready > 0 ? p_poll(ctx, done, 4) : 0;
            check(n == 1 && done[0].job == job && done[0].kind == JNV_KIND_ECHO && done[0].status == JNV_OK &&
                      buf_is(done[0].result, "xyz", 3),
                  "jnv_poll returns the job with \"xyz\"");
            for (size_t i = 0; i < n && i < 4; i++) p_buf_free(done[i].result);
        }
        /* The window kind through a submit: a worker reads the caller's
         * text, which stays alive until the completion is polled, and gives
         * the doc jnv_call gives (74 bytes, JNOW). With JNV_FLAG_COPY the
         * request is copied and the text still stays. */
        if (fd >= 0) {
            static const char wtext[] = "a\nb\nc";
            for (int copy = 0; copy < 2; copy++) {
                jnv_outtext_req wreq;
                memset(&wreq, 0, sizeof wreq);
                wreq.text = (uint64_t)(uintptr_t)wtext;
                wreq.len = sizeof wtext - 1;
                wreq.head = 1;
                wreq.tail = 1;
                uint64_t wjob = 0;
                st = p_submit(ctx, JNV_KIND_OUTTEXT_WINDOW, JNV_PRIO_VISIBLE | (copy ? JNV_FLAG_COPY : 0),
                              (const char *)&wreq, sizeof wreq, &wjob);
                snprintf(what, sizeof what, "jnv_submit OUTTEXT_WINDOW%s over \"a\\nb\\nc\" is queued (status %d)",
                         copy ? " with JNV_FLAG_COPY" : "", (int)st);
                check(st == JNV_OK && wjob >= 1, what);
                if (st != JNV_OK) continue;
                struct pollfd wpfd = {fd, POLLIN, 0};
                int wready = poll(&wpfd, 1, 2000);
                char wbyte;
                check(wready > 0 && read(fd, &wbyte, 1) == 1, "the wake fd announces the window job");
                jnv_done wdone[4];
                memset(wdone, 0, sizeof wdone);
                size_t wn = wready > 0 ? p_poll(ctx, wdone, 4) : 0;
                snprintf(what, sizeof what,
                         "jnv_poll returns the submitted window job: status %d, a JNOW doc of 74 bytes (%zu polled, length %zu)",
                         wn > 0 ? (int)wdone[0].status : -1, wn, wn > 0 && wdone[0].result ? wdone[0].result->len : (size_t)0);
                check(wn == 1 && wdone[0].job == wjob && wdone[0].kind == JNV_KIND_OUTTEXT_WINDOW &&
                          wdone[0].status == JNV_OK && wdone[0].result != NULL && wdone[0].result->len == 74 &&
                          memcmp(wdone[0].result->ptr, "JNOW", 4) == 0,
                      what);
                for (size_t i = 0; i < wn && i < 4; i++) p_buf_free(wdone[i].result);
            }
        }
        /* The web client of a fresh context: unconfigured, and a send
         * before a config is refused without a job id. */
        jnv_buf *ws = NULL;
        st = p_web_state(ctx, &ws);
        snprintf(what, sizeof what, "jnv_web_state on a fresh context is unconfigured (status %d, %.*s)", (int)st,
                 ws ? (int)(ws->len > 160 ? 160 : ws->len) : 0, ws ? (const char *)ws->ptr : "");
        check(st == JNV_OK && buf_contains(ws, "\"state\":\"unconfigured\""), what);
        p_buf_free(ws);
        const char *wh = "{\"width\":10}";
        uint64_t wjob = 0;
        st = p_web_send(ctx, JNV_WEB_RENDER, 0, JNV_WEB_CACHE, wh, strlen(wh), "x", 1, &wjob);
        check(st == JNV_EINVAL && wjob == 0, "jnv_web_send before a config == JNV_EINVAL");
        jnv_buf *wf = (jnv_buf *)1;
        check(p_web_frame(ctx, 1, &wf) == JNV_ENOJOB && wf == NULL, "jnv_web_frame of an unknown frame == JNV_ENOJOB");
        check(p_web_stop(ctx) == JNV_OK, "jnv_web_stop with nothing running == JNV_OK");
        const char *bad = "hello={}\n";
        check(p_web_config(ctx, bad, strlen(bad)) == JNV_EINVAL, "jnv_web_config without a helper == JNV_EINVAL");

        /* jnv_close closes the wake socket's write end: the read end the
         * caller took reaches end of file. */
        p_close(ctx);
        if (fd >= 0) {
            check(reads_eof_within(fd, 1000), "the wake fd reads end of file after jnv_close");
            close(fd);
        }

        /* A context whose wake fd was never taken holds descriptors until
         * jnv_close frees it with them. */
        int before = open_fds();
        jnv_ctx *idle = p_open(1, NULL);
        int held = open_fds();
        if (idle != NULL) p_close(idle);
        int after = open_fds();
        snprintf(what, sizeof what,
                 "jnv_close frees the context's descriptors (%d before jnv_open, %d open, %d after jnv_close)",
                 before, held, after);
        check(idle != NULL && held > before && after == before, what);
    }
    snprintf(what, sizeof what, "jnv_live_buffers() == 0 (library %llu)", (unsigned long long)p_live_buffers());
    check(p_live_buffers() == 0, what);

    /* The text store (ABI 1.3) and kind 1538: a store that starts empty and
     * grows, one over borrowed bytes, a length below the store's, and the
     * NULL answers. The window over a store is the doc kind 1537 gives over
     * the same bytes. */
    {
        static const char text[] = "a\nb\nc";
        jnv_text *store = p_text_new(NULL, 0);
        check(store != NULL && p_text_len(store) == 0, "jnv_text_new(NULL, 0) is an empty store");
        check(p_text_append(store, text, 3) == 0 && p_text_len(store) == 3, "jnv_text_append adds 3 bytes");
        check(p_text_append(store, text + 3, sizeof text - 1 - 3) == 0 && p_text_len(store) == sizeof text - 1,
              "and the rest");
        jnv_outtext_store_req sreq;
        memset(&sreq, 0, sizeof sreq);
        sreq.text = (uint64_t)(uintptr_t)store;
        sreq.len = sizeof text - 1;
        sreq.head = 1;
        sreq.tail = 1;
        jnv_buf *sout = NULL;
        int32_t sst = p_call(ctx, JNV_KIND_OUTTEXT_STORE_WINDOW, (const char *)&sreq, sizeof sreq, &sout);
        snprintf(what, sizeof what, "jnv_call OUTTEXT_STORE_WINDOW over a store of \"a\\nb\\nc\" gives a JNOW doc of 74 bytes (status %d)", (int)sst);
        check(sst == JNV_OK && sout != NULL && sout->len == 74 && memcmp(sout->ptr, "JNOW", 4) == 0 &&
                  ((uintptr_t)sout->ptr % 4) == 0 && memcmp((const char *)sout->ptr + 72, "ac", 2) == 0,
              what);
        p_buf_free(sout);
        /* The same over the first 3 bytes ("a\nb"): two pieces, both shown. */
        sreq.len = 3;
        sout = NULL;
        sst = p_call(ctx, JNV_KIND_OUTTEXT_STORE_WINDOW, (const char *)&sreq, sizeof sreq, &sout);
        {
            jnv_outtext_req wreq;
            memset(&wreq, 0, sizeof wreq);
            wreq.text = (uint64_t)(uintptr_t)text;
            wreq.len = 3;
            wreq.head = 1;
            wreq.tail = 1;
            jnv_buf *wout = NULL;
            int32_t wst = p_call(ctx, JNV_KIND_OUTTEXT_WINDOW, (const char *)&wreq, sizeof wreq, &wout);
            check(sst == JNV_OK && wst == JNV_OK && sout != NULL && wout != NULL && sout->len == wout->len &&
                      memcmp(sout->ptr, wout->ptr, sout->len) == 0,
                  "a store window of a length below the store's equals kind 1537's doc over those bytes");
            p_buf_free(wout);
        }
        p_buf_free(sout);
        /* A length past the store's, a NULL store and a request of the wrong size are errors. */
        sreq.len = sizeof text;
        sout = NULL;
        sst = p_call(ctx, JNV_KIND_OUTTEXT_STORE_WINDOW, (const char *)&sreq, sizeof sreq, &sout);
        check(sst == JNV_ERR && sout != NULL && buf_contains(sout, "past"), "a length past the store's is JNV_ERR with a message");
        p_buf_free(sout);
        sreq.len = 3;
        sout = NULL;
        sst = p_call(ctx, JNV_KIND_OUTTEXT_STORE_WINDOW, (const char *)&sreq, sizeof sreq - 1, &sout);
        check(sst == JNV_ERR && sout != NULL && buf_contains(sout, "outtext"), "a request of 23 bytes is JNV_ERR");
        p_buf_free(sout);
        sreq.text = 0;
        sout = NULL;
        sst = p_call(ctx, JNV_KIND_OUTTEXT_STORE_WINDOW, (const char *)&sreq, sizeof sreq, &sout);
        check(sst == JNV_ERR && sout != NULL && buf_contains(sout, "outtext"), "a NULL store is JNV_ERR");
        p_buf_free(sout);
        p_text_free(store);
        check(1, "jnv_text_free returns");

        /* Borrowed bytes: read in place, copied by the first append. */
        char *lent = strdup("line one\nline two\n");
        jnv_text *b = p_text_new(lent, strlen(lent));
        check(b != NULL && p_text_len(b) == strlen(lent), "jnv_text_new(bytes, len) holds len bytes");
        check(p_text_append(b, "line three", 10) == 0 && p_text_len(b) == strlen(lent) + 10, "appending to a borrowed text works");
        memset(lent, 'X', strlen(lent));
        free(lent);
        {
            jnv_outtext_store_req breq;
            memset(&breq, 0, sizeof breq);
            breq.text = (uint64_t)(uintptr_t)b;
            breq.len = 28;
            breq.head = 0;
            breq.tail = 3;
            jnv_buf *bout = NULL;
            int32_t bst = p_call(ctx, JNV_KIND_OUTTEXT_STORE_WINDOW, (const char *)&breq, sizeof breq, &bout);
            check(bst == JNV_OK && bout != NULL && buf_contains(bout, "line one") && buf_contains(bout, "line three"),
                  "the window over a borrowed text that was appended to, after the lent bytes were freed, has its rows");
            p_buf_free(bout);
        }
        p_text_free(b);
        check(p_text_append(NULL, "a", 1) == -1, "jnv_text_append(NULL store) == -1");
        check(p_text_append(NULL, NULL, 0) == -1, "jnv_text_append(NULL store, NULL, 0) == -1");
        jnv_text *t2 = p_text_new(NULL, 0);
        check(p_text_append(t2, NULL, 1) == -1 && p_text_append(t2, NULL, 0) == 0, "jnv_text_append(NULL data): -1 with a length, 0 without");
        p_text_free(t2);
        check(p_text_len(NULL) == 0, "jnv_text_len(NULL) == 0");
        check(p_text_new(NULL, 5) == NULL, "jnv_text_new(NULL, 5) is NULL");
        p_text_free(NULL);
        check(1, "jnv_text_free(NULL) returns");
    }

    /* The frame reader (ABI 1.3): frames cut inside a header and inside a
     * payload, a frame of 0 bytes, and every NULL answer. */
    jnv_frames *fr = p_frames_new();
    check(fr != NULL, "jnv_frames_new returns a reader");
    if (fr != NULL) {
        static const char stream[] = "\0\0\0\5hello\0\0\0\0\0\0\0\3abc";
        const size_t stream_len = sizeof stream - 1;
        const uint8_t *fp = (const uint8_t *)1;
        size_t fn = 99;
        check(p_frames_next(fr, &fp, &fn) == 0 && fp == NULL && fn == 0, "jnv_frames_next with nothing pushed is 0, NULL, 0");
        check(p_frames_push(fr, stream, 2) == 0 && p_frames_next(fr, &fp, &fn) == 0, "a push cut inside a header gives no frame");
        check(p_frames_push(fr, stream + 2, 5) == 0 && p_frames_next(fr, &fp, &fn) == 0, "nor one cut inside a payload");
        check(p_frames_push(fr, stream + 7, 4) == 0, "the rest of the first frame and a header's start are pushed");
        check(p_frames_next(fr, &fp, &fn) == 1 && fn == 5 && memcmp(fp, "hello", 5) == 0, "jnv_frames_next gives \"hello\"");
        check(p_frames_next(fr, &fp, &fn) == 0, "the second header is not all here");
        check(p_frames_push(fr, stream + 11, stream_len - 11) == 0, "the rest is pushed");
        check(p_frames_next(fr, &fp, &fn) == 1 && fn == 0 && fp != NULL, "a frame of 0 bytes is a frame, with a pointer");
        check(p_frames_next(fr, &fp, &fn) == 1 && fn == 3 && memcmp(fp, "abc", 3) == 0, "jnv_frames_next gives \"abc\"");
        check(p_frames_next(fr, &fp, &fn) == 0 && fp == NULL && fn == 0, "and then nothing");
        check(p_frames_push(fr, NULL, 0) == 0 && p_frames_push(fr, NULL, 4) == -1, "jnv_frames_push(NULL data): 0 with no length, -1 with one");
        check(p_frames_next(fr, NULL, &fn) == -1 && p_frames_next(fr, &fp, NULL) == -1, "jnv_frames_next(NULL ptr or len) == -1");
        p_frames_free(fr);
        check(1, "jnv_frames_free returns");
    }
    check(p_frames_push(NULL, "a", 1) == -1, "jnv_frames_push(NULL reader) == -1");
    {
        const uint8_t *np = NULL;
        size_t nn = 0;
        check(p_frames_next(NULL, &np, &nn) == -1, "jnv_frames_next(NULL reader) == -1");
    }
    p_frames_free(NULL);
    check(1, "jnv_frames_free(NULL) returns");

    /* Every export that takes a context, given NULL. */
    check(p_wake_fd(NULL) == -1, "jnv_wake_fd(NULL) == -1");
    check(p_workers(NULL) == 0, "jnv_workers(NULL) == 0");
    p_close(NULL);
    check(1, "jnv_close(NULL) returns");
    jnv_buf *nout = NULL;
    check(p_call(NULL, JNV_KIND_ECHO, "a", 1, &nout) == JNV_EINVAL && nout == NULL, "jnv_call(NULL) == JNV_EINVAL");
    uint64_t njob = 0;
    check(p_submit(NULL, JNV_KIND_ECHO, JNV_PRIO_NORMAL, "a", 1, &njob) == JNV_EINVAL,
          "jnv_submit(NULL) == JNV_EINVAL");
    check(p_cancel(NULL, 1) == JNV_EINVAL, "jnv_cancel(NULL) == JNV_EINVAL");
    jnv_done nd[1];
    check(p_poll(NULL, nd, 1) == 0, "jnv_poll(NULL) == 0");
    check(p_web_config(NULL, "a=b", 3) == JNV_EINVAL, "jnv_web_config(NULL) == JNV_EINVAL");
    uint64_t nwjob = 0;
    check(p_web_send(NULL, JNV_WEB_RENDER, 0, 0, "{}", 2, NULL, 0, &nwjob) == JNV_EINVAL && nwjob == 0,
          "jnv_web_send(NULL) == JNV_EINVAL");
    jnv_buf *nwb = (jnv_buf *)1;
    check(p_web_frame(NULL, 1, &nwb) == JNV_EINVAL && nwb == NULL, "jnv_web_frame(NULL) == JNV_EINVAL");
    nwb = (jnv_buf *)1;
    check(p_web_state(NULL, &nwb) == JNV_EINVAL && nwb == NULL, "jnv_web_state(NULL) == JNV_EINVAL");
    check(p_web_stop(NULL) == JNV_EINVAL, "jnv_web_stop(NULL) == JNV_EINVAL");

    /* The library is never unloaded: still mapped after dlclose. */
    dlclose(lib);
    void *again = dlopen(path, RTLD_NOW | RTLD_NOLOAD);
    check(again != NULL, "still mapped after dlclose");
    return finish();
}
