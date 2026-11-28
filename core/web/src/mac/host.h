/*
 * The macOS engine's host: offscreen WKWebView views driven from Rust
 * (core/web/src/engine/mac.rs).
 *
 * Every function runs on the main thread, except jnvw_mac_post and
 * jnvw_mac_after, which any thread may call. Results come back through
 * the callbacks given to jnvw_mac_init, always on the main thread and
 * always from the Cocoa run loop (never from inside a jnvw_mac_* call).
 */
#ifndef JNVW_MAC_HOST_H
#define JNVW_MAC_HOST_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct jnvw_cb {
  void *ctx;
  /* The view's document finished loading (ok 1) or failed (ok 0, err). */
  void (*loaded)(void *ctx, uint64_t view, int ok, const char *err);
  /* The page script posted `json` (UTF-8, `len` bytes, no NUL needed). */
  void (*page)(void *ctx, uint64_t view, const char *json, size_t len);
  /* Memory for a snapshot of `w` x `h` RGBA pixels; sets `*stride`.
     NULL when there is none. */
  uint8_t *(*alloc)(void *ctx, uint64_t token, uint32_t w, uint32_t h, uint32_t *stride);
  /* A snapshot ended: ok 1 with the pixels in the memory `alloc` gave for
     `token` (premultiplied RGBA, sRGB), or ok 0 with `err`. */
  void (*snapshot)(void *ctx, uint64_t view, uint64_t token, int ok, uint32_t w, uint32_t h, const char *err);
  /* The view's page process ended. */
  void (*crashed)(void *ctx, uint64_t view);
} jnvw_cb;

/* jnvw_mac_view_new's results. */
#define JNVW_OK 0
#define JNVW_EXISTS (-1)
#define JNVW_NO_SCALE_SPI (-2)
#define JNVW_FAILED (-3)
#define JNVW_NO_NETWORK_SPI (-4)

/* 1 when this process can run WKWebView here (a GUI session, WebKit with
   the scale override); else 0 with the reason in `why`. Starts nothing. */
int jnvw_mac_available(char *why, size_t n);
/* Once, on the main thread: the application (background only: never
   active, never the frontmost app; no state), the shared process pool,
   the page script (`bootstrap`, the transport prelude included) and the
   network block list compiled into a rule store under `tmpdir`. 0 on
   success, else -1 with the reason in `err`. */
int jnvw_mac_init(const jnvw_cb *cb, const char *bootstrap, size_t len, const char *tmpdir, char *err, size_t n);
/* After jnvw_mac_init: 1 when views keep their storage on disk under the
   temp dir, 0 when they keep it in memory. */
int jnvw_mac_store_on_disk(void);
/* 1 when WKPreferences can turn name prefetching off
   (_setDNSPrefetchingEnabled:), which views without the network get. */
int jnvw_mac_dns_prefetch_switch(void);
/* Run the Cocoa loop until jnvw_mac_quit. */
void jnvw_mac_run(void);
/* Run fn(arg) on the main thread soon (any thread). */
void jnvw_mac_post(void (*fn)(void *), void *arg);
/* Run fn(arg) on the main thread after `ms` milliseconds (any thread). */
void jnvw_mac_after(uint64_t ms, void (*fn)(void *), void *arg);
/* A view of css_w x css_h points (whole numbers: WebKit lays a view out at
   whole CSS pixels) at `scale`; `network` 0 blocks every
   load but the document and data:, blob:, about: URLs; `javascript` 0
   runs none of the document's own scripts (the page script still runs);
   `focused` 0 makes it without the focus (a live view). */
int jnvw_mac_view_new(uint64_t view, double css_w, double css_h, double scale, int network, int javascript, int focused);
void jnvw_mac_view_load(uint64_t view, const char *html, size_t len, const char *base_url);
/* The view's new size in whole points, and its scale. */
void jnvw_mac_view_resize(uint64_t view, double css_w, double css_h, double scale);
/* Run `src` in the page, fire and forget. */
void jnvw_mac_view_js(uint64_t view, const char *src, size_t len);
/* The frame of w x h device pixels at x, y of the view (its own pixels, at
   most one last column or row repeated where the view's surface ends
   inside it); ends with `snapshot`. */
void jnvw_mac_view_snapshot(uint64_t view, uint32_t x, uint32_t y, uint32_t w, uint32_t h, uint64_t token);
/* Mouse kinds of jnvw_mac_view_mouse. `button`: 0 left, 1 middle, 2 right. */
#define JNVW_MOUSE_DOWN 0
#define JNVW_MOUSE_UP 1
#define JNVW_MOUSE_MOVE 2
#define JNVW_MOUSE_DRAG 3
#define JNVW_MOUSE_WHEEL 4
/* x, y in CSS pixels from the view's top left; mods are
   NSEventModifierFlags; dx, dy the wheel's pixels (DOM signs). */
void jnvw_mac_view_mouse(uint64_t view, int kind, double x, double y, int button, int clicks, uint32_t mods, double dx, double dy);
/* A key down (1) or up (0) with a macOS virtual key code. */
void jnvw_mac_view_key(uint64_t view, int down, uint16_t keycode, const char *chars, const char *chars_nomod, uint32_t mods);
/* The view gets (1) or loses (0) the focus, in order with its input:
   its web view becomes the window's first responder, or none is; the
   window stays key. */
void jnvw_mac_view_focus(uint64_t view, int on);
/* The view's page process, or -1. */
int jnvw_mac_view_pid(uint64_t view);
/* The network process of the store on disk (0: none). */
int jnvw_mac_network_pid(void);
void jnvw_mac_view_free(uint64_t view);
/* Make jnvw_mac_run return (main thread). */
void jnvw_mac_quit(void);

/* Additions the engine needs beyond the views: */
/* Hold (1) or release (0) a user-initiated activity, so the system does
   not throttle live pages (App Nap). Idle system sleep stays allowed. */
void jnvw_mac_activity(int on);
/* WebKit's version into `out` (NUL-terminated). */
void jnvw_mac_version(char *out, size_t n);
/* WebKit's networking and GPU process ids (each > 0 when known) into
   `out`; how many were written. */
int jnvw_mac_aux_pids(int *out, int n);
/* The app's activation policy (NSApplicationActivationPolicy; -1 before
   jnvw_mac_init), whether it is active (1) or not (0), how often it
   became active and how many menus WebKit began that the helper cancelled
   since jnvw_mac_init (main thread). */
void jnvw_mac_app_state(int *policy, int *active, uint64_t *activations, uint64_t *menus_closed);

#ifdef __cplusplus
}
#endif

#endif
