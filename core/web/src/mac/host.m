/*
 * The macOS engine's host: offscreen WKWebView views for the helper.
 *
 * Each view is a WKWebView in a borderless window at (-10000, -10000) that
 * claims to be key, in a background-only application (never active, never
 * the frontmost app; no Dock icon, no menu, no saved state), the way
 * WebKit's own test runner renders offscreen.
 * WebKit's menus would open on the user's screen (a menu is placed on the
 * screen nearest its view), so the helper shows none: the page script
 * cancels a page's context menu and draws a select's options in the page
 * (which keeps WebKit from opening its popup); a context menu that still
 * comes is refused (the UI delegate answers no menu, as WebKitGTK's
 * context-menu signal is answered), and any menu WebKit still begins (a
 * select the page script cannot see, in a closed shadow root) is cancelled
 * before it reaches the screen.
 * Three private WebKit calls make that exact, each checked with
 * respondsToSelector: first: the device scale factor override (snapshots
 * of exactly css x scale pixels at any scale; required), turning window
 * occlusion detection off (an offscreen page stays visible, so its
 * animation frames run), and the page's process id (for DEBUG and crash
 * tests). The page background is transparent (drawsBackground NO).
 *
 * Nothing is stored under the user's home: the views' website data store
 * (`store_on_disk`) and the rule store of the network block list live
 * under the helper's temp dir, and window state is never saved
 * (ApplePersistenceIgnoreState).
 *
 * All of this runs on the main thread; results go back through jnvw_cb,
 * always from the run loop, never from inside a jnvw_mac_* call.
 */
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <WebKit/WebKit.h>

#include <math.h>
#include <string.h>

#include "host.h"

@interface WKWebView (JNVSPI)
- (void)_setOverrideDeviceScaleFactor:(CGFloat)scale;
- (void)_setWindowOcclusionDetectionEnabled:(BOOL)enabled;
- (pid_t)_webProcessIdentifier;
- (void)_doAfterProcessingAllPendingMouseEvents:(dispatch_block_t)action;
- (void)_doAfterProcessingAllPendingKeyEvents:(dispatch_block_t)action;
- (void)_doAfterNextPresentationUpdate:(dispatch_block_t)action;
@end

@interface WKWebsiteDataStore (JNVSPI)
- (pid_t)_networkProcessIdentifier;
- (instancetype)_initWithConfiguration:(id)configuration;
@end

@interface NSObject (JNVStoreConfig)
- (instancetype)initWithDirectory:(NSURL *)directory;
@end

@interface WKWebViewConfiguration (JNVSPI)
- (void)_setAllowedNetworkHosts:(NSSet<NSString *> *)hosts;
- (void)_setLoadsFromNetwork:(BOOL)loads;
@end

@interface WKPreferences (JNVSPI)
- (void)_setPeerConnectionEnabled:(BOOL)enabled;
- (void)_setDNSPrefetchingEnabled:(BOOL)enabled;
+ (NSArray *)_features;
- (void)_setEnabled:(BOOL)value forFeature:(id)feature;
@end

@interface WKProcessPool (JNVSPI)
- (pid_t)_gpuProcessIdentifier;
@end

/* Static renders block every load but these (decision 12): the document
   itself comes from loadData and is no network load. (A rule's url-filter
   has no alternation, so one rule per scheme.) */
static NSString *const kBlockRules =
    @"[{\"trigger\":{\"url-filter\":\".*\"},\"action\":{\"type\":\"block\"}},"
     "{\"trigger\":{\"url-filter\":\"^data:\"},\"action\":{\"type\":\"ignore-previous-rules\"}},"
     "{\"trigger\":{\"url-filter\":\"^blob:\"},\"action\":{\"type\":\"ignore-previous-rules\"}},"
     "{\"trigger\":{\"url-filter\":\"^about:\"},\"action\":{\"type\":\"ignore-previous-rules\"}}]";
static NSString *const kDefaultURL = @"https://jupynvim.invalid/doc";

static WKWebsiteDataStore *g_store;
static jnvw_cb g_cb;
static BOOL g_inited;
static NSString *g_script;
static WKProcessPool *g_pool;
static WKContentRuleList *g_rules;
static NSMutableDictionary *g_views; /* NSNumber -> JNVView */
/* Views freed while their scrolling may still have a timer pending, kept
   (hidden, idle) until it has fired: see jnvw_mac_view_free. */
static NSMutableSet *g_retiring;
static id<NSObject> g_activity;
static NSInteger g_event_number;
/* How often the app became active (NSApplicationDidBecomeActiveNotification;
   main thread only). A background-only app never does. */
static uint64_t g_activations;
static id<NSObject> g_active_observer;
/* How many menus WebKit began and the helper cancelled (main thread). */
static uint64_t g_menus_closed;
static id<NSObject> g_menu_observer;

static void copy_text(char *out, size_t n, NSString *s) {
  if (!out || n == 0) {
    return;
  }
  const char *c = s ? [s UTF8String] : "";
  if (!c) {
    c = "";
  }
  size_t k = strlen(c);
  if (k >= n) {
    k = n - 1;
  }
  memcpy(out, c, k);
  out[k] = 0;
}

/* A window that is always key, so its page is active and gets keys.
   The app itself is background only and never active; synthesized events
   reach the view through sendEvent: and its responder methods, which need
   no activation. The page's focus is its web view being the window's
   first responder: a live view starts without it and gets it, or loses it,
   only through jnvw_mac_view_focus (the window stays key either way).
   Without it the window's first responder is the view's blank (below).
   The window is a panel that never hides: WebKit keeps the page's
   selection when its view hands the first responder to a view in a panel
   (it clears it otherwise, and the focus coming back then puts an
   editor's caret at its start), as a browser window that loses the focus
   keeps it. */
@interface JNVWindow : NSPanel
@end

@implementation JNVWindow
- (BOOL)canBecomeKeyWindow {
  return YES;
}
- (BOOL)isKeyWindow {
  return YES;
}
/* A key the page has no use for comes back from the web view up the responder chain and ends here, where AppKit plays
   the system's alert sound. Nobody pressed a key in this window: the terminal's user would hear a beep for each. */
- (void)noResponderFor:(SEL)selector {
}
/* So does an Escape: a panel takes it as a wish to close, and one with no close button answers with the same sound. */
- (void)cancelOperation:(id)sender {
}
@end

/* The first responder of a view's window while its page lacks the focus:
   an empty view in the web view that takes no input. */
@interface JNVBlank : NSView
@end

@implementation JNVBlank
- (BOOL)acceptsFirstResponder {
  return YES;
}
- (NSView *)hitTest:(NSPoint)point {
  return nil;
}
@end

@class JNVView;

/* Input families: WebKit queues each on its own, so events of different
   families can reach the page out of order unless the next family waits
   for the last one's events to be handled. A focus change is a family of
   its own: WebKit tells the page apart from the input events.

   WebKit's own calls say when it has handled its queued mouse and key
   events, but not when the page got them: a key into an editable element
   first goes through the input method (handleEventByInputMethod:, an
   answer that comes later), and WebKit queues it only then, so its key
   call answers at once while the key is still on its way; a wheel goes
   through the scrolling thread before the page's main thread gets it.
   On a slow machine (the GitHub macOS runner) the page then saw a wheel
   sent after Enter before Enter, and a wheel sent before a keyup after
   it. So the page acknowledges its trusted keydown, keyup and wheel
   (window.__jnvAck: an {t:"iack",k} message from the frame that got it,
   as on the Linux WebKit engines and Chrome), and another family waits
   for WebKit's call and for every acknowledgement of the last family. A
   wheel also waits for the wheel before it: WebKit merges wheels it gets
   while one is being handled into one event, which would leave one
   acknowledgement short; wheels waiting here at the same place merge
   instead, as WebKit would merge them. Mouse events keep WebKit's call
   alone (WebKit queues each at once, so its call is exact). */
enum { FAM_NONE = 0, FAM_MOUSE = 1, FAM_KEY = 2, FAM_WHEEL = 3, FAM_FOCUS = 4 };

/* The events the page acknowledges. */
enum { ACK_NONE = -1, ACK_KEYDOWN = 0, ACK_KEYUP = 1, ACK_WHEEL = 2, ACK_KINDS = 3 };

/* How long the next family waits with no word from the page (a page that
   stopped answering, or an event the page never got, must not hold its
   input forever). Each acknowledgement the wait is for starts it again:
   a slow page that answers in order keeps its order, however long its
   events take in all (on a throttled machine, keys through the input
   method can take more than a second). */
static const int64_t kInputWaitMs = 1000;

@interface JNVInput : NSObject
@property(nonatomic) int family;
/* What the page acknowledges for it (ACK_NONE: nothing). */
@property(nonatomic) int ack;
@property(nonatomic, copy) void (^send)(JNVView *v);
/* A wheel (send is nil): its window point, modifiers and pixel deltas,
   which a wheel queued behind it at the same place adds to. */
@property(nonatomic) BOOL wheel;
@property(nonatomic) NSPoint at;
@property(nonatomic) uint32_t mods;
@property(nonatomic) int32_t dx;
@property(nonatomic) int32_t dy;
@end

@implementation JNVInput
@end

/* The page's message handler; weak, so the content controller (which
   retains its handlers) does not keep the view alive. */
@interface JNVWeakHandler : NSObject <WKScriptMessageHandler>
@property(nonatomic, weak) JNVView *target;
@end

@interface JNVView : NSObject <WKNavigationDelegate, WKUIDelegate> {
 @public
  /* Per acknowledged kind: sent, and acknowledged by the page (never
     above sent: an acknowledgement nothing waits for is dropped). */
  uint64_t acksSent[ACK_KINDS];
  uint64_t acksGot[ACK_KINDS];
}
@property(nonatomic) uint64_t vid;
@property(nonatomic, strong) JNVWindow *window;
@property(nonatomic, strong) WKWebView *web;
@property(nonatomic, strong) JNVBlank *blank;
@property(nonatomic, strong) WKWebsiteDataStore *store;
@property(nonatomic) double scale;
@property(nonatomic) double cssW;
@property(nonatomic) double cssH;
/* The load in progress, and whether its navigation is still to be
   allowed. */
@property(nonatomic, strong) WKNavigation *nav;
@property(nonatomic) BOOL ownLoadPending;
/* A blank document loaded first (see jnvw_mac_view_load), and the load
   that waits for it. */
@property(nonatomic, strong) WKNavigation *blankNav;
@property(nonatomic, strong) NSData *queuedHTML;
@property(nonatomic, strong) NSURL *queuedBase;
/* Input waiting to be sent, in order; the family sent last; whether the
   queue waits for that family's events to be handled. */
@property(nonatomic, strong) NSMutableArray *inputs;
@property(nonatomic) int lastFamily;
@property(nonatomic) BOOL waiting;
@property(nonatomic) uint64_t waitGen;
/* The bound of the wait now: each acknowledgement it is for moves it. */
@property(nonatomic) uint64_t boundGen;
/* The wait for WebKit's call is over (or there is none). */
@property(nonatomic) BOOL barrierDone;

/* Whether the pointer is inside the view, as its last move left it (NO
   until the first move). */
@property(nonatomic) BOOL pointerIn;
/* When the last wheel went to the page (systemUptime; 0: none yet). */
@property(nonatomic) NSTimeInterval lastWheel;
@end

static void report_loaded(uint64_t vid, int ok, NSString *err) {
  g_cb.loaded(g_cb.ctx, vid, ok, err ? [err UTF8String] : NULL);
}

static void report_snapshot_error(uint64_t vid, uint64_t token, NSString *why) {
  g_cb.snapshot(g_cb.ctx, vid, token, 0, 0, 0, [why UTF8String]);
}

/* Run `b` on the main thread from the run loop (never inside the caller). */
static void later(dispatch_block_t b) {
  dispatch_async(dispatch_get_main_queue(), b);
}

static void input_acked(JNVView *v, int kind);

/* The kind an acknowledgement names ({"t":"iack","k":"<kind>"}, the page
   script's own text), ACK_NONE for one this engine does not count (a
   press, a release, a focus change) or for any other message. */
static int ack_kind(NSString *body) {
  static NSString *const head = @"{\"t\":\"iack\",\"k\":\"";
  if (![body hasPrefix:head]) {
    return ACK_NONE;
  }
  NSString *rest = [body substringFromIndex:head.length];
  if ([rest isEqualToString:@"keydown\"}"]) {
    return ACK_KEYDOWN;
  }
  if ([rest isEqualToString:@"keyup\"}"]) {
    return ACK_KEYUP;
  }
  if ([rest isEqualToString:@"wheel\"}"]) {
    return ACK_WHEEL;
  }
  return ACK_NONE;
}

@implementation JNVWeakHandler
- (void)userContentController:(WKUserContentController *)ucc didReceiveScriptMessage:(WKScriptMessage *)m {
  JNVView *v = self.target;
  if (!v || ![m.body isKindOfClass:[NSString class]]) {
    return;
  }
  /* An acknowledgement comes from the frame that got the event, any
     frame; it is this engine's own and never reaches the host. */
  if ([(NSString *)m.body hasPrefix:@"{\"t\":\"iack\""]) {
    int k = ack_kind((NSString *)m.body);
    if (k != ACK_NONE) {
      input_acked(v, k);
    }
    return;
  }
  if (!m.frameInfo.isMainFrame) {
    return;
  }
  NSData *d = [(NSString *)m.body dataUsingEncoding:NSUTF8StringEncoding];
  if (d) {
    g_cb.page(g_cb.ctx, v.vid, (const char *)d.bytes, d.length);
  }
}
@end

static NSString *without_fragment(NSURL *u) {
  NSString *s = u.absoluteString ?: @"";
  NSRange r = [s rangeOfString:@"#"];
  return r.location == NSNotFound ? s : [s substringToIndex:r.location];
}

static void start_load(JNVView *v, NSData *d, NSURL *base);
static void start_queued_load(JNVView *v);

@implementation JNVView
/* The main frame navigates only for the loads the host asked for (and
   within the same document); a page cannot navigate itself away or open
   windows. Subframes load as the rule list allows. */
- (void)webView:(WKWebView *)w
    decidePolicyForNavigationAction:(WKNavigationAction *)a
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
  if (!a.targetFrame) {
    decide(WKNavigationActionPolicyCancel);
    return;
  }
  if (!a.targetFrame.isMainFrame) {
    decide(WKNavigationActionPolicyAllow);
    return;
  }
  if (self.ownLoadPending) {
    self.ownLoadPending = NO;
    decide(WKNavigationActionPolicyAllow);
    return;
  }
  NSURL *u = a.request.URL;
  BOOL same = u.fragment != nil && w.URL != nil && [without_fragment(u) isEqualToString:without_fragment(w.URL)];
  decide(same ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

- (void)webView:(WKWebView *)w didFinishNavigation:(WKNavigation *)n {
  if (n != nil && n == self.blankNav) {
    start_queued_load(self);
    return;
  }
  if (n != self.nav) {
    return;
  }
  self.nav = nil;
  report_loaded(self.vid, 1, nil);
}

- (void)failed:(WKNavigation *)n error:(NSError *)e {
  if (n != nil && n == self.blankNav) {
    /* The blank document is only a step: the load goes on (a page process
       that died is reported as a crash anyway). */
    if ([e.domain isEqualToString:WKErrorDomain] && e.code == WKErrorWebContentProcessTerminated) {
      self.blankNav = nil;
      self.queuedHTML = nil;
      self.queuedBase = nil;
      return;
    }
    start_queued_load(self);
    return;
  }
  if (n != self.nav) {
    return;
  }
  self.nav = nil;
  /* A page process that died is reported as a crash, not as a failed
     load. */
  if ([e.domain isEqualToString:WKErrorDomain] && e.code == WKErrorWebContentProcessTerminated) {
    return;
  }
  report_loaded(self.vid, 0, [NSString stringWithFormat:@"the document did not load: %@", e.localizedDescription]);
}

- (void)webView:(WKWebView *)w didFailNavigation:(WKNavigation *)n withError:(NSError *)e {
  [self failed:n error:e];
}

- (void)webView:(WKWebView *)w didFailProvisionalNavigation:(WKNavigation *)n withError:(NSError *)e {
  [self failed:n error:e];
}

/* A page's context menu: none. (The page script cancels it first; should
   one still come, WebKit asks its UI delegate for the menu it is about to
   show, and with no menu it shows nothing.) The second and third are the
   older forms. */
- (void)_webView:(WKWebView *)w
    getContextMenuFromProposedMenu:(NSMenu *)menu
                        forElement:(id)element
                          userInfo:(id)userInfo
                 completionHandler:(void (^)(NSMenu *))done {
  done(nil);
}

- (NSMenu *)_webView:(WKWebView *)w contextMenu:(NSMenu *)menu forElement:(id)element userInfo:(id)userInfo {
  return nil;
}

- (NSMenu *)_webView:(WKWebView *)w contextMenu:(NSMenu *)menu forElement:(id)element {
  return nil;
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)w {
  self.nav = nil;
  self.blankNav = nil;
  self.queuedHTML = nil;
  self.queuedBase = nil;
  g_cb.crashed(g_cb.ctx, self.vid);
}
@end

static JNVView *find_view(uint64_t view) {
  return g_views ? g_views[@(view)] : nil;
}

int jnvw_mac_available(char *why, size_t n) {
  @autoreleasepool {
    CFDictionaryRef s = CGSessionCopyCurrentDictionary();
    if (!s) {
      copy_text(why, n, @"no macOS desktop session here (not logged in at the console, or a remote shell)");
      return 0;
    }
    CFRelease(s);
    Class c = NSClassFromString(@"WKWebView");
    if (!c) {
      copy_text(why, n, @"WebKit.framework did not load");
      return 0;
    }
    if (![c instancesRespondToSelector:@selector(_setOverrideDeviceScaleFactor:)]) {
      copy_text(why, n, @"this WebKit has no device scale override (_setOverrideDeviceScaleFactor:)");
      return 0;
    }
    copy_text(why, n, @"the system WebKit");
    return 1;
  }
}

/* Views keep their storage on disk, in the temp dir and gone with it:
   WebKit's memory store loses a Cache once the last handle to it goes (a
   reload of the page is enough) and then drops each put of a key it held.
   The configuration's initWithDirectory: came in macOS 15.2; before it
   views keep the memory store of nonPersistentDataStore, one each. */
static WKWebsiteDataStore *store_on_disk(NSString *dir) {
  Class c = NSClassFromString(@"_WKWebsiteDataStoreConfiguration");
  if (!c || ![c instancesRespondToSelector:@selector(initWithDirectory:)] ||
      ![WKWebsiteDataStore instancesRespondToSelector:@selector(_initWithConfiguration:)]) {
    return nil;
  }
  NSURL *url = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"store"] isDirectory:YES];
  if (![[NSFileManager defaultManager] createDirectoryAtURL:url withIntermediateDirectories:YES attributes:nil error:NULL]) {
    return nil;
  }
  return [[WKWebsiteDataStore alloc] _initWithConfiguration:[[c alloc] initWithDirectory:url]];
}

int jnvw_mac_init(const jnvw_cb *cb, const char *bootstrap, size_t len, const char *tmpdir, char *err, size_t n) {
  @autoreleasepool {
    if (g_inited) {
      copy_text(err, n, @"the engine is already set up");
      return -1;
    }
    g_cb = *cb;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults registerDefaults:@{
      @"ApplePersistenceIgnoreState" : @YES,
      @"NSQuitAlwaysKeepsWindows" : @NO,
    }];
    /* Overlay scrollers whatever the system setting or pointing device:
       a legacy scroller would take its width from the viewport (a 1 px tall
       measuring viewport always overflows). The argument domain wins over
       the user's global setting and is never written to disk; WebKit hands
       the style to its page processes. */
    @try {
      NSMutableDictionary *args = [[defaults volatileDomainForName:NSArgumentDomain] mutableCopy] ?: [NSMutableDictionary new];
      args[@"AppleShowScrollBars"] = @"WhenScrolling";
      [defaults removeVolatileDomainForName:NSArgumentDomain];
      [defaults setVolatileDomain:args forName:NSArgumentDomain];
    } @catch (NSException *x) {
      copy_text(err, n, [NSString stringWithFormat:@"cannot set the scroller style: %@", x.reason]);
      return -1;
    }
    [NSApplication sharedApplication];
    /* Background only (the embedded Info.plist says LSBackgroundOnly too):
       an app that may become active takes the frontmost position, and the
       user's keys with it, for a moment at its launch. */
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    if (NSApp.activationPolicy != NSApplicationActivationPolicyProhibited) {
      copy_text(err, n,
                [NSString stringWithFormat:@"cannot make the helper a background-only app (activation policy %ld)",
                                           (long)NSApp.activationPolicy]);
      return -1;
    }
    /* Any menu WebKit begins: cancelled at the next turn of the main
       queue, while it is still being set up (its window is made then, and
       reaches the window server only after that turn; cancelled in the
       notification itself, a select's menu still opens, untracked, and
       stays). */
    if (!g_menu_observer) {
      g_menu_observer = [[NSNotificationCenter defaultCenter] addObserverForName:NSMenuDidBeginTrackingNotification
                                                                          object:nil
                                                                           queue:nil
                                                                      usingBlock:^(NSNotification *note) {
                                                                        NSMenu *menu = note.object;
                                                                        dispatch_async(dispatch_get_main_queue(), ^{
                                                                          g_menus_closed++;
                                                                          [menu cancelTrackingWithoutAnimation];
                                                                        });
                                                                      }];
    }
    if (!g_active_observer) {
      g_active_observer = [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidBecomeActiveNotification
                                                                            object:nil
                                                                             queue:nil
                                                                        usingBlock:^(NSNotification *note) {
                                                                          g_activations++;
                                                                        }];
    }
    g_script = [[NSString alloc] initWithBytes:bootstrap length:len encoding:NSUTF8StringEncoding];
    if (!g_script) {
      copy_text(err, n, @"the page script is not UTF-8");
      return -1;
    }
    g_pool = [WKProcessPool new];
    g_views = [NSMutableDictionary new];
    NSString *dir = tmpdir ? [NSString stringWithUTF8String:tmpdir] : nil;
    if (!dir) {
      copy_text(err, n, @"no temp dir for the rule store");
      return -1;
    }
    NSURL *url = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"rules"] isDirectory:YES];
    NSError *e = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtURL:url withIntermediateDirectories:YES attributes:nil error:&e]) {
      copy_text(err, n, [NSString stringWithFormat:@"cannot make the rule store %@: %@", url.path, e.localizedDescription]);
      return -1;
    }
    WKContentRuleListStore *store = [WKContentRuleListStore storeWithURL:url];
    __block BOOL done = NO;
    __block NSString *why = nil;
    [store compileContentRuleListForIdentifier:@"jupynvim-block"
                        encodedContentRuleList:kBlockRules
                             completionHandler:^(WKContentRuleList *list, NSError *ce) {
                               g_rules = list;
                               why = ce.localizedDescription;
                               done = YES;
                             }];
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:10];
    while (!done && limit.timeIntervalSinceNow > 0) {
      [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    if (!g_rules) {
      copy_text(err, n, [NSString stringWithFormat:@"cannot compile the network block list: %@", why ?: @"no answer in 10 s"]);
      return -1;
    }
    g_store = store_on_disk(dir);
    g_inited = YES;
    return 0;
  }
}

int jnvw_mac_store_on_disk(void) {
  return g_store != nil;
}

int jnvw_mac_dns_prefetch_switch(void) {
  return [WKPreferences instancesRespondToSelector:@selector(_setDNSPrefetchingEnabled:)] ? 1 : 0;
}

void jnvw_mac_run(void) {
  @autoreleasepool {
    [NSApp run];
  }
}

void jnvw_mac_post(void (*fn)(void *), void *arg) {
  dispatch_async_f(dispatch_get_main_queue(), arg, fn);
}

void jnvw_mac_after(uint64_t ms, void (*fn)(void *), void *arg) {
  dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * NSEC_PER_MSEC)), dispatch_get_main_queue(), arg, fn);
}

int jnvw_mac_view_new(uint64_t view, double css_w, double css_h, double scale, int network, int javascript, int focused) {
  @autoreleasepool {
    if (!g_inited) {
      return JNVW_FAILED;
    }
    if (find_view(view)) {
      return JNVW_EXISTS;
    }
    if (![WKWebView instancesRespondToSelector:@selector(_setOverrideDeviceScaleFactor:)]) {
      return JNVW_NO_SCALE_SPI;
    }
    JNVView *v = [JNVView new];
    v.vid = view;
    v.scale = scale;
    v.cssW = css_w;
    v.cssH = css_h;
    v.store = g_store ?: [WKWebsiteDataStore nonPersistentDataStore];

    WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
    cfg.processPool = g_pool;
    cfg.websiteDataStore = v.store;
    WKUserContentController *ucc = [WKUserContentController new];
    /* In every frame: a frame's select draws its options in that frame
       (below the top one the page script does nothing else here). */
    [ucc addUserScript:[[WKUserScript alloc] initWithSource:g_script
                                              injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                           forMainFrameOnly:NO]];
    JNVWeakHandler *h = [JNVWeakHandler new];
    h.target = v;
    [ucc addScriptMessageHandler:h name:@"jupynvim"];
    if (!network) {
      [ucc addContentRuleList:g_rules];
      // The content rules see a page's loads, not everything WebKit opens
      // for it: a link the page clicks gets a connection ahead of any load
      // (WebKit's server preconnect). A page with no allowed host has
      // neither.
      if ([cfg respondsToSelector:@selector(_setAllowedNetworkHosts:)]) {
        [cfg _setAllowedNetworkHosts:[NSSet set]];
      } else if ([cfg respondsToSelector:@selector(_setLoadsFromNetwork:)]) {
        [cfg _setLoadsFromNetwork:NO];
      } else {
        return JNVW_NO_NETWORK_SPI;
      }
      // A page's name prefetching (a dns-prefetch hint, the links a
      // document holds) asks the system for names outside every load.
      if ([cfg.preferences respondsToSelector:@selector(_setDNSPrefetchingEnabled:)]) {
        [cfg.preferences _setDNSPrefetchingEnabled:NO];
      }
      // These two go over UDP, which neither of the above holds.
      if ([cfg.preferences respondsToSelector:@selector(_setPeerConnectionEnabled:)]) {
        [cfg.preferences _setPeerConnectionEnabled:NO];
      }
      if ([WKPreferences respondsToSelector:@selector(_features)] &&
          [cfg.preferences respondsToSelector:@selector(_setEnabled:forFeature:)]) {
        for (id f in [WKPreferences _features]) {
          if ([f respondsToSelector:NSSelectorFromString(@"key")] &&
              [[f valueForKey:@"key"] isEqual:@"WebTransportEnabled"]) {
            [cfg.preferences _setEnabled:NO forFeature:f];
          }
        }
      }
    }
    cfg.userContentController = ucc;
    cfg.defaultWebpagePreferences.allowsContentJavaScript = javascript ? YES : NO;

    JNVWindow *win = [[JNVWindow alloc] initWithContentRect:NSMakeRect(-10000, -10000, css_w, css_h)
                                                  styleMask:NSWindowStyleMaskBorderless
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
    win.releasedWhenClosed = NO;
    win.restorable = NO;
    win.colorSpace = [NSColorSpace sRGBColorSpace];
    win.acceptsMouseMovedEvents = YES;
    win.ignoresMouseEvents = YES;
    win.excludedFromWindowsMenu = YES;
    win.animationBehavior = NSWindowAnimationBehaviorNone;
    win.hidesOnDeactivate = NO;

    WKWebView *web = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, css_w, css_h) configuration:cfg];
    if ([web respondsToSelector:@selector(_setWindowOcclusionDetectionEnabled:)]) {
      [web _setWindowOcclusionDetectionEnabled:NO];
    }
    [web _setOverrideDeviceScaleFactor:scale];
    @try {
      [web setValue:@NO forKey:@"drawsBackground"];
    } @catch (NSException *x) {
      return JNVW_FAILED;
    }
    web.navigationDelegate = v;
    web.UIDelegate = v;
    web.allowsBackForwardNavigationGestures = NO;
    web.allowsMagnification = NO;
    JNVBlank *blank = [[JNVBlank alloc] initWithFrame:NSZeroRect];
    [web addSubview:blank];
    win.contentView = web;
    [win orderBack:nil];
    [win makeFirstResponder:(focused ? (NSView *)web : (NSView *)blank)];
    v.window = win;
    v.web = web;
    v.blank = blank;
    g_views[@(view)] = v;
    return JNVW_OK;
  }
}

void jnvw_mac_view_load(uint64_t view, const char *html, size_t len, const char *base_url) {
  @autoreleasepool {
    JNVView *v = find_view(view);
    if (!v) {
      later(^{
        report_loaded(view, 0, @"no such view");
      });
      return;
    }
    NSString *b = base_url ? [NSString stringWithUTF8String:base_url] : nil;
    NSURL *base = b ? [NSURL URLWithString:b] : nil;
    if (!base) {
      base = [NSURL URLWithString:kDefaultURL];
    }
    NSData *d = [NSData dataWithBytes:html length:len];
    v.queuedHTML = nil;
    v.queuedBase = nil;
    v.blankNav = nil;
    /* A document whose URL has a fragment, on a view that shows that URL
       but for its fragment: the WebKit of macOS 15 (20621) takes such a
       load of data for a navigation to the fragment within the shown
       document, so the view keeps the old document and the load never
       finishes (macOS 27's, 22625, never makes a load of data one). A
       blank document goes first, so the view shows another URL. */
    NSURL *shown = v.web.URL;
    if (base.fragment != nil && shown != nil && [without_fragment(shown) isEqualToString:without_fragment(base)]) {
      v.queuedHTML = d;
      v.queuedBase = base;
      v.nav = nil;
      v.ownLoadPending = YES;
      v.blankNav = [v.web loadData:[NSData data] MIMEType:@"text/html" characterEncodingName:@"utf-8" baseURL:[NSURL URLWithString:@"about:blank"]];
      if (v.blankNav) {
        return;
      }
      v.queuedHTML = nil;
      v.queuedBase = nil;
    }
    start_load(v, d, base);
  }
}

static void start_load(JNVView *v, NSData *d, NSURL *base) {
  uint64_t view = v.vid;
  v.ownLoadPending = YES;
  v.nav = [v.web loadData:d MIMEType:@"text/html" characterEncodingName:@"utf-8" baseURL:base];
  if (!v.nav) {
    v.ownLoadPending = NO;
    later(^{
      report_loaded(view, 0, @"WebKit refused to load the document");
    });
  }
}

/* The blank document is in (or failed): the load that waited for it. */
static void start_queued_load(JNVView *v) {
  NSData *d = v.queuedHTML;
  NSURL *base = v.queuedBase;
  v.blankNav = nil;
  v.queuedHTML = nil;
  v.queuedBase = nil;
  if (d && base && v.web) {
    start_load(v, d, base);
  }
}

void jnvw_mac_view_resize(uint64_t view, double css_w, double css_h, double scale) {
  @autoreleasepool {
    JNVView *v = find_view(view);
    if (!v) {
      return;
    }
    if (scale != v.scale) {
      v.scale = scale;
      [v.web _setOverrideDeviceScaleFactor:scale];
    }
    v.cssW = css_w;
    v.cssH = css_h;
    [v.window setFrame:[v.window frameRectForContentRect:NSMakeRect(-10000, -10000, css_w, css_h)] display:NO];
  }
}

void jnvw_mac_view_js(uint64_t view, const char *src, size_t len) {
  @autoreleasepool {
    JNVView *v = find_view(view);
    if (!v) {
      return;
    }
    NSString *s = [[NSString alloc] initWithBytes:src length:len encoding:NSUTF8StringEncoding];
    if (s) {
      [v.web evaluateJavaScript:s completionHandler:nil];
    }
  }
}

/* The CGImage of the image's largest representation (its pixels as they
   are, never resampled to a point size). */
static CGImageRef largest_cgimage(NSImage *img) {
  NSImageRep *best = nil;
  for (NSImageRep *r in img.representations) {
    if (!best || r.pixelsWide > best.pixelsWide) {
      best = r;
    }
  }
  CGImageRef cg = best ? [best CGImageForProposedRect:NULL context:nil hints:nil] : NULL;
  return cg ? cg : [img CGImageForProposedRect:NULL context:nil hints:nil];
}

/* How WebKit sizes and paints a snapshot (measured, macOS 27, scales 1 to
   3.5): the image of a rect of w by h points is trunc(trunc(w) x s) by
   trunc(trunc(h) x s) pixels, computed in float, and shows the enclosing
   whole-point rect painted from its top left at the larger of image width
   over rect width and image height over rect height. So the image is the
   view's own device pixels only for a whole-point rect whose origin times
   the scale is whole and one of whose sides times the scale is whole: any
   other rect gives the page drawn a little smaller, or from another
   origin. A rect past the view's bounds is painted too (the page's
   background there). */

/* The most points a rect is moved or grown by to make a product whole. */
static const long kWholeSteps = 128;

/* Whether `points` times the scale is a whole number of device pixels. */
static BOOL whole_at(long points, double s) {
  double p = (double)points * s;
  return fabs(p - round(p)) <= 1e-4;
}

/* The pixels WebKit gives a snapshot side of `points` at scale `s`. */
static long snapshot_px(long points, double s) {
  return (long)((float)points * (float)s);
}

/* Whether a snapshot side of `points` is exactly `points` times the scale
   in pixels (a whole product that WebKit's float does not cut short). */
static BOOL exact_side(long points, double s) {
  return whole_at(points, s) && snapshot_px(points, s) == lround((double)points * s);
}

/* The points to grow a side of `points` by for an exact one, or -1 when
   none of the next kWholeSteps is. */
static long exact_growth(long points, double s) {
  for (long k = 0; k <= kWholeSteps; k++) {
    if (exact_side(points + k, s)) {
      return k;
    }
  }
  return -1;
}

/* The last whole point at or before `points` whose device position is
   whole (0 when none of the kWholeSteps before it is). */
static long whole_origin(long points, double s) {
  for (long k = 0; k <= kWholeSteps && k <= points; k++) {
    if (whole_at(points - k, s)) {
      return points - k;
    }
  }
  return 0;
}

/* The frame is the w by h device pixels at x, y of the view (Rust's
   device_clip against round(points x scale) each way), cut out of a
   snapshot that holds the view's own device pixels (see above): of a
   whole-point rect from an origin whose device position is whole, at or
   before the clip's, to the clip's end, one side grown (past the view if
   need be) until its pixels are exact. Only the columns and rows that lie
   wholly inside the view are taken: where the view's surface ends inside
   the frame's last column or row (93 points at 1.5 are 139.5 pixels), that
   one repeats its neighbour. Every pixel of the frame is written. */
void jnvw_mac_view_snapshot(uint64_t view, uint32_t x, uint32_t y, uint32_t w, uint32_t h, uint64_t token) {
  @autoreleasepool {
    JNVView *v = find_view(view);
    if (!v) {
      later(^{
        report_snapshot_error(view, token, @"no such view");
      });
      return;
    }
    double s = v.scale;
    /* The view's whole device pixels, and the frame's end inside them. */
    long sw = (long)floor(v.cssW * s + 1e-6), sh = (long)floor(v.cssH * s + 1e-6);
    long fx = (long)x, fy = (long)y, fw = (long)w, fh = (long)h;
    long endx = MIN(fx + fw, sw), endy = MIN(fy + fh, sh);
    if (fw < 1 || fh < 1 || fx + fw > sw + 1 || fy + fh > sh + 1 || endx <= fx || endy <= fy) {
      later(^{
        report_snapshot_error(view, token,
                              [NSString stringWithFormat:@"the clip is %ld x %ld pixels at %ld,%ld and the view drew %ld x %ld", fw, fh, fx,
                                                         fy, sw, sh]);
      });
      return;
    }
    long px0 = whole_origin((long)floor((double)fx / s + 1e-9), s), py0 = whole_origin((long)floor((double)fy / s + 1e-9), s);
    long ox = lround((double)px0 * s), oy = lround((double)py0 * s);
    long pw = MAX(1, (long)ceil((double)endx / s - 1e-9) - px0), ph = MAX(1, (long)ceil((double)endy / s - 1e-9) - py0);
    while (snapshot_px(pw, s) < endx - ox) {
      pw++;
    }
    while (snapshot_px(ph, s) < endy - oy) {
      ph++;
    }
    long gw = exact_growth(pw, s), gh = exact_growth(ph, s);
    if (gw >= 0 && (gh < 0 || gw * ph <= gh * pw)) {
      pw += gw;
    } else if (gh >= 0) {
      ph += gh;
    }
    /* (A scale with no exact side within kWholeSteps: the image covers the
       frame and is the page drawn less than a pixel smaller over all.) */
    WKSnapshotConfiguration *c = [WKSnapshotConfiguration new];
    c.rect = CGRectMake((CGFloat)px0, (CGFloat)py0, (CGFloat)pw, (CGFloat)ph);
    c.snapshotWidth = @(pw);
    c.afterScreenUpdates = YES;
    [v.web takeSnapshotWithConfiguration:c
                       completionHandler:^(NSImage *img, NSError *e) {
                         if (!img) {
                           report_snapshot_error(view, token, [NSString stringWithFormat:@"WebKit took no snapshot: %@",
                                                                                         e.localizedDescription ?: @"no reason"]);
                           return;
                         }
                         CGImageRef cg = largest_cgimage(img);
                         if (!cg) {
                           report_snapshot_error(view, token, @"the snapshot has no bitmap");
                           return;
                         }
                         long W = (long)CGImageGetWidth(cg), H = (long)CGImageGetHeight(cg);
                         /* The frame's origin in the image, and what the image
                            holds of the frame inside the view. */
                         long dx = fx - ox, dy = fy - oy;
                         long have_w = MIN(fw, MIN(W, sw - ox) - dx), have_h = MIN(fh, MIN(H, sh - oy) - dy);
                         if (have_w < 1 || have_h < 1 || have_w < fw - 1 || have_h < fh - 1) {
                           report_snapshot_error(
                               view, token,
                               [NSString stringWithFormat:@"the snapshot is %ld x %ld pixels from %ld,%ld and the clip is %ld x %ld at %ld,%ld", W,
                                                          H, ox, oy, fw, fh, fx, fy]);
                           return;
                         }
                         uint32_t stride = 0;
                         uint8_t *mem = g_cb.alloc(g_cb.ctx, token, (uint32_t)fw, (uint32_t)fh, &stride);
                         if (!mem) {
                           report_snapshot_error(view, token, @"no memory for the snapshot");
                           return;
                         }
                         CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                         CGContextRef ctx = CGBitmapContextCreate(mem, (size_t)fw, (size_t)fh, 8, stride, srgb,
                                                                  kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
                         CGColorSpaceRelease(srgb);
                         if (!ctx) {
                           report_snapshot_error(view, token, @"cannot draw the snapshot");
                           return;
                         }
                         /* The image at its own size, its pixel dx, dy at the
                            frame's top left: a copy, never a scaling. */
                         CGContextSetBlendMode(ctx, kCGBlendModeCopy);
                         CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
                         CGContextDrawImage(ctx, CGRectMake((CGFloat)-dx, (CGFloat)(fh - H + dy), (CGFloat)W, (CGFloat)H), cg);
                         CGContextRelease(ctx);
                         if (have_w < fw) {
                           for (long r = 0; r < have_h; r++) {
                             uint8_t *row = mem + (size_t)r * stride;
                             memcpy(row + (size_t)have_w * 4, row + (size_t)(have_w - 1) * 4, 4);
                           }
                         }
                         if (have_h < fh) {
                           memcpy(mem + (size_t)have_h * stride, mem + (size_t)(have_h - 1) * stride, (size_t)fw * 4);
                         }
                         g_cb.snapshot(g_cb.ctx, view, token, 1, (uint32_t)fw, (uint32_t)fh, NULL);
                       }];
  }
}

static void input_pump(JNVView *v);

static int ack_kinds_of(int family, int *kinds) {
  if (family == FAM_KEY) {
    kinds[0] = ACK_KEYDOWN;
    kinds[1] = ACK_KEYUP;
    return 2;
  }
  if (family == FAM_WHEEL) {
    kinds[0] = ACK_WHEEL;
    return 1;
  }
  return 0;
}

/* Whether the page acknowledged every event of `family` sent so far. */
static BOOL family_acked(JNVView *v, int family) {
  int kinds[2];
  int n = ack_kinds_of(family, kinds);
  for (int i = 0; i < n; i++) {
    if (v->acksGot[kinds[i]] < v->acksSent[kinds[i]]) {
      return NO;
    }
  }
  return YES;
}

/* The wait is over: WebKit's call came (or there is none) and every
   acknowledgement of the last family came, or the bound passed
   (`bound`): then what is missing is forgotten, so later waits ask only
   for what is sent after this, and the host logs it. */
static void input_wait_over(JNVView *v, BOOL bound) {
  if (bound) {
    int kinds[2];
    int n = ack_kinds_of(v.lastFamily, kinds);
    BOOL missing = NO;
    for (int i = 0; i < n; i++) {
      missing = missing || v->acksGot[kinds[i]] < v->acksSent[kinds[i]];
      v->acksGot[kinds[i]] = v->acksSent[kinds[i]];
    }
    if (missing) {
      static const char kBound[] = "{\"t\":\"ibound\"}";
      g_cb.page(g_cb.ctx, v.vid, kBound, sizeof kBound - 1);
    }
  }
  v.waiting = NO;
  v.lastFamily = FAM_NONE;
  input_pump(v);
}

/* The bound of the wait `gen`, kInputWaitMs from now. */
static void arm_bound(JNVView *v, uint64_t gen) {
  uint64_t bg = ++v.boundGen;
  __weak JNVView *weak = v;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kInputWaitMs * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    JNVView *sv = weak;
    if (sv && sv.waiting && sv.waitGen == gen && sv.boundGen == bg) {
      input_wait_over(sv, YES);
    }
  });
}

static void input_handled(JNVView *v, uint64_t gen) {
  if (!v.waiting || v.waitGen != gen) {
    return;
  }
  v.barrierDone = YES;
  if (family_acked(v, v.lastFamily)) {
    input_wait_over(v, NO);
  }
}

static void input_acked(JNVView *v, int kind) {
  if (v->acksGot[kind] >= v->acksSent[kind]) {
    return;
  }
  v->acksGot[kind]++;
  if (!v.waiting) {
    return;
  }
  if (v.barrierDone && family_acked(v, v.lastFamily)) {
    input_wait_over(v, NO);
    return;
  }
  int kinds[2];
  int n = ack_kinds_of(v.lastFamily, kinds);
  for (int i = 0; i < n; i++) {
    if (kinds[i] == kind) {
      arm_bound(v, v.waitGen);
      return;
    }
  }
}

static NSEvent *ns_from_cg(CGEventRef cg, NSPoint p, uint32_t mods);

/* A wheel's event, made as it goes (its deltas may have grown while it
   waited). */
static void send_wheel(JNVView *v, JNVInput *in) {
  CGEventRef cg = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, -in.dy, -in.dx);
  if (!cg) {
    return;
  }
  NSEvent *e = ns_from_cg(cg, in.at, in.mods);
  if (e) {
    v.lastWheel = [NSProcessInfo processInfo].systemUptime;
    [v.web scrollWheel:e];
  }
}

/* Whether the page gets `in` and acknowledges it: a key only while the web
   view has the window's focus (else it goes to the view's blank), a wheel
   that moves and lands in the view. */
static BOOL acknowledged(JNVView *v, JNVInput *in) {
  if (in.ack == ACK_NONE) {
    return NO;
  }
  if (in.family == FAM_KEY) {
    return v.window.firstResponder == v.web;
  }
  if (in.wheel) {
    return (in.dx != 0 || in.dy != 0) && NSPointInRect(in.at, NSMakeRect(0, 0, v.cssW, v.cssH));
  }
  return YES;
}

/* Send what can go now: events of the family sent last go at once (WebKit
   keeps their order), but a wheel waits for the page's acknowledgement of
   the wheel before it; another family first waits until WebKit has handed
   every pending event of the last one on and the page acknowledged them
   all. */
static void input_pump(JNVView *v) {
  while (v.inputs.count > 0 && !v.waiting && v.web) {
    JNVInput *in = v.inputs.firstObject;
    BOOL other = v.lastFamily != FAM_NONE && in.family != v.lastFamily;
    BOOL wheel_after = in.family == FAM_WHEEL && v.lastFamily == FAM_WHEEL && !family_acked(v, FAM_WHEEL);
    if (other || wheel_after) {
      v.waiting = YES;
      v.barrierDone = !other;
      uint64_t gen = ++v.waitGen;
      __weak JNVView *weak = v;
      dispatch_block_t done = ^{
        JNVView *sv = weak;
        if (sv) {
          input_handled(sv, gen);
        }
      };
      WKWebView *web = v.web;
      if (!other) {
        /* Only the acknowledgement: input_acked ends the wait. */
      } else if (v.lastFamily == FAM_MOUSE && [web respondsToSelector:@selector(_doAfterProcessingAllPendingMouseEvents:)]) {
        [web _doAfterProcessingAllPendingMouseEvents:done];
      } else if (v.lastFamily == FAM_KEY && [web respondsToSelector:@selector(_doAfterProcessingAllPendingKeyEvents:)]) {
        [web _doAfterProcessingAllPendingKeyEvents:done];
      } else if ([web respondsToSelector:@selector(_doAfterNextPresentationUpdate:)]) {
        /* Wheel events and focus changes have no such call: the next
           rendering update comes after the page took them. */
        [web _doAfterNextPresentationUpdate:done];
      } else {
        later(done);
      }
      arm_bound(v, gen);
      return;
    }
    [v.inputs removeObjectAtIndex:0];
    v.lastFamily = in.family;
    if (acknowledged(v, in)) {
      v->acksSent[in.ack]++;
    }
    if (in.wheel) {
      send_wheel(v, in);
    } else {
      in.send(v);
    }
  }
}

static void input_queue(JNVView *v, JNVInput *in) {
  if (!v.inputs) {
    v.inputs = [NSMutableArray new];
  }
  [v.inputs addObject:in];
  input_pump(v);
}

static void input_enqueue(JNVView *v, int family, int ack, void (^send)(JNVView *)) {
  JNVInput *in = [JNVInput new];
  in.family = family;
  in.ack = ack;
  in.send = send;
  input_queue(v, in);
}

/* The height of the primary display in points (Cocoa's screen y is
   measured up from its bottom, Quartz's down from its top). */
static CGFloat primary_height(void) {
  return CGDisplayBounds(CGMainDisplayID()).size.height;
}

/* A Quartz event whose location, as a window-less NSEvent, reads as the
   window point `p` (a window-less event's locationInWindow is its screen
   location, and the view converts it from window coordinates). */
static NSEvent *ns_from_cg(CGEventRef cg, NSPoint p, uint32_t mods) {
  CGEventSetLocation(cg, CGPointMake(p.x, primary_height() - p.y));
  CGEventSetFlags(cg, (CGEventFlags)mods);
  NSEvent *e = [NSEvent eventWithCGEvent:cg];
  CFRelease(cg);
  return e;
}

/* The owners of the view's tracking areas that ask for `option`, each
   once, that answer `sel`. */
static NSArray *tracking_owners(WKWebView *w, NSTrackingAreaOptions option, SEL sel) {
  NSMutableArray *owners = [NSMutableArray array];
  for (NSTrackingArea *a in w.trackingAreas) {
    id o = a.owner;
    if ((a.options & option) && o && ![owners containsObject:o] && [o respondsToSelector:sel]) {
      [owners addObject:o];
    }
  }
  return owners;
}

/* An entered or exited event at the move `e`'s place and time. */
static NSEvent *crossing(NSEventType t, NSEvent *e) {
  return [NSEvent enterExitEventWithType:t
                                location:e.locationInWindow
                           modifierFlags:e.modifierFlags
                               timestamp:e.timestamp
                            windowNumber:e.windowNumber
                                 context:nil
                             eventNumber:++g_event_number
                          trackingNumber:0
                                userData:NULL];
}

/* A move with no button held, delivered as AppKit delivers the pointer's
   moves: to the owner of each of the view's tracking areas that asks for
   moves, after an entered event when the pointer comes into the view, and
   as an exited event (no move) when it goes out of it, where a browser
   ends the page's hover (mouseout, mouseleave). WKWebView takes these only
   that way: it has no mouseMoved:, mouseEntered: or mouseExited: of its own
   (its tracking areas' owner, an observer object, hands them to WebKit), so
   one sent to the view itself goes up the responder chain and is lost,
   while its presses, releases and drags have methods of their own; and
   WebKit drops a move outside the view. */
static void deliver_move(JNVView *v, NSEvent *e) {
  WKWebView *w = v.web;
  BOOL in = NSPointInRect([w convertPoint:e.locationInWindow fromView:nil], w.bounds);
  if (in != v.pointerIn) {
    v.pointerIn = in;
    SEL sel = in ? @selector(mouseEntered:) : @selector(mouseExited:);
    NSEvent *c = crossing(in ? NSEventTypeMouseEntered : NSEventTypeMouseExited, e);
    for (id o in c ? tracking_owners(w, NSTrackingMouseEnteredAndExited, sel) : @[]) {
      if (in) {
        [o mouseEntered:c];
      } else {
        [o mouseExited:c];
      }
    }
  }
  if (in) {
    for (id o in tracking_owners(w, NSTrackingMouseMoved, @selector(mouseMoved:))) {
      [o mouseMoved:e];
    }
  }
}

void jnvw_mac_view_mouse(uint64_t view, int kind, double x, double y, int button, int clicks, uint32_t mods, double dx, double dy) {
  @autoreleasepool {
    JNVView *v = find_view(view);
    if (!v) {
      return;
    }
    NSPoint p = NSMakePoint(x, v.cssH - y);
    if (kind == JNVW_MOUSE_WHEEL) {
      int32_t wx = (int32_t)lround(dx), wy = (int32_t)lround(dy);
      JNVInput *last = v.inputs.lastObject;
      /* Queued behind another input (a wait) after a wheel at the same
         place: one wheel, as WebKit merges the wheels it gets while it
         handles one. */
      if (last && last.wheel && NSEqualPoints(last.at, p) && last.mods == mods) {
        last.dx += wx;
        last.dy += wy;
        return;
      }
      JNVInput *in = [JNVInput new];
      in.family = FAM_WHEEL;
      in.ack = ACK_WHEEL;
      in.wheel = YES;
      in.at = p;
      in.mods = mods;
      in.dx = wx;
      in.dy = wy;
      input_queue(v, in);
      return;
    }
    /* Mouse events go to the web view's own responder methods (a move
       with no button to its tracking areas' owner, deliver_move): NSWindow's
       routing drops a synthesized click that comes soon after the first
       load (and every one while the window ignores the mouse). */
    if (button == 1) {
      /* The middle button has no NSEvent constructor of its own. */
      CGEventType t = kind == JNVW_MOUSE_DOWN ? kCGEventOtherMouseDown
                      : kind == JNVW_MOUSE_UP ? kCGEventOtherMouseUp
                      : kind == JNVW_MOUSE_DRAG ? kCGEventOtherMouseDragged
                                                : kCGEventMouseMoved;
      CGEventRef cg = CGEventCreateMouseEvent(NULL, t, CGPointZero, kCGMouseButtonCenter);
      if (!cg) {
        return;
      }
      CGEventSetIntegerValueField(cg, kCGMouseEventClickState, clicks);
      NSEvent *e = ns_from_cg(cg, p, mods);
      if (!e) {
        return;
      }
      input_enqueue(v, FAM_MOUSE, ACK_NONE, ^(JNVView *x) {
        switch (kind) {
          case JNVW_MOUSE_DOWN:
            [x.web otherMouseDown:e];
            break;
          case JNVW_MOUSE_UP:
            [x.web otherMouseUp:e];
            break;
          case JNVW_MOUSE_DRAG:
            [x.web otherMouseDragged:e];
            break;
          default:
            deliver_move(x, e);
            break;
        }
      });
      return;
    }
    BOOL right = button == 2;
    NSEventType t;
    switch (kind) {
      case JNVW_MOUSE_DOWN:
        t = right ? NSEventTypeRightMouseDown : NSEventTypeLeftMouseDown;
        break;
      case JNVW_MOUSE_UP:
        t = right ? NSEventTypeRightMouseUp : NSEventTypeLeftMouseUp;
        break;
      case JNVW_MOUSE_DRAG:
        t = right ? NSEventTypeRightMouseDragged : NSEventTypeLeftMouseDragged;
        break;
      default:
        t = NSEventTypeMouseMoved;
        break;
    }
    BOOL pressed = kind == JNVW_MOUSE_DOWN || kind == JNVW_MOUSE_DRAG;
    NSEvent *e = [NSEvent mouseEventWithType:t
                                    location:p
                               modifierFlags:mods
                                   timestamp:[NSProcessInfo processInfo].systemUptime
                                windowNumber:v.window.windowNumber
                                     context:nil
                                 eventNumber:++g_event_number
                                  clickCount:kind == JNVW_MOUSE_MOVE ? 0 : clicks
                                    pressure:pressed ? 1.0f : 0.0f];
    if (!e) {
      return;
    }
    input_enqueue(v, FAM_MOUSE, ACK_NONE, ^(JNVView *x) {
      WKWebView *w = x.web;
      switch (t) {
        case NSEventTypeLeftMouseDown:
          [w mouseDown:e];
          break;
        case NSEventTypeLeftMouseUp:
          [w mouseUp:e];
          break;
        case NSEventTypeLeftMouseDragged:
          [w mouseDragged:e];
          break;
        case NSEventTypeRightMouseDown:
          [w rightMouseDown:e];
          break;
        case NSEventTypeRightMouseUp:
          [w rightMouseUp:e];
          break;
        case NSEventTypeRightMouseDragged:
          [w rightMouseDragged:e];
          break;
        default:
          deliver_move(x, e);
          break;
      }
    });
  }
}

void jnvw_mac_view_focus(uint64_t view, int on) {
  @autoreleasepool {
    JNVView *v = find_view(view);
    if (!v) {
      return;
    }
    input_enqueue(v, FAM_FOCUS, ACK_NONE, ^(JNVView *x) {
      [x.window makeFirstResponder:(on ? (NSView *)x.web : (NSView *)x.blank)];
    });
  }
}

void jnvw_mac_view_key(uint64_t view, int down, uint16_t keycode, const char *chars, const char *chars_nomod, uint32_t mods) {
  @autoreleasepool {
    JNVView *v = find_view(view);
    if (!v) {
      return;
    }
    NSString *c = chars ? [NSString stringWithUTF8String:chars] : nil;
    NSString *cn = chars_nomod ? [NSString stringWithUTF8String:chars_nomod] : nil;
    if (!c) {
      c = @"";
    }
    if (!cn) {
      cn = c;
    }
    NSEvent *e = [NSEvent keyEventWithType:down ? NSEventTypeKeyDown : NSEventTypeKeyUp
                                  location:NSZeroPoint
                             modifierFlags:mods
                                 timestamp:[NSProcessInfo processInfo].systemUptime
                              windowNumber:v.window.windowNumber
                                   context:nil
                                characters:c
               charactersIgnoringModifiers:cn
                                 isARepeat:NO
                                   keyCode:keycode];
    if (e) {
      input_enqueue(v, FAM_KEY, down ? ACK_KEYDOWN : ACK_KEYUP, ^(JNVView *x) {
        [x.window sendEvent:e];
      });
    }
  }
}

int jnvw_mac_view_pid(uint64_t view) {
  @autoreleasepool {
    JNVView *v = find_view(view);
    if (!v || ![v.web respondsToSelector:@selector(_webProcessIdentifier)]) {
      return -1;
    }
    pid_t p = [v.web _webProcessIdentifier];
    return p > 0 ? (int)p : -1;
  }
}

/* How long after its last wheel a freed view lives on before its web view
   is released. Each wheel without a phase (every one the helper sends)
   starts a 100 ms timer on WebKit's scrolling thread (the scrollend timer
   of ScrollingEffectsController in the WebKit of macOS 27, 22625; on older
   WebKit a scroll snap's, on a page that snaps) whose callback reaches the
   scrolling tree without checking that it is still there. A web view torn
   down while one is pending can crash the helper: the callback runs on
   the "WebCore: Scrolling" thread while -[WKWebView dealloc] takes the
   tree apart on the main thread, a read at 0x10 (two helper crashes on a
   loaded machine, a view closed right after its wheel). WebKit main checks
   the tree and hands the timers to the scrolling thread to destroy
   (ThreadedScrollingTreeScrollingNodeDelegate::createTimer, destroyTimer);
   the installed WebKit does not. So a view freed within this of its last
   wheel is only hidden then, its page's media suspended, and released
   once the timer has long fired: ten times its delay, which a throttled
   machine's late timers stay well within. */
static const int64_t kWheelSettleMs = 1000;

/* The web view's own release: the window lets it go and the pool it is
   in (the caller's) deallocates it. */
static void release_view(JNVView *v) {
  v.window.contentView = nil;
  [v.window close];
  v.web = nil;
  v.window = nil;
}

void jnvw_mac_view_free(uint64_t view) {
  @autoreleasepool {
    JNVView *v = find_view(view);
    if (!v) {
      return;
    }
    [g_views removeObjectForKey:@(view)];
    [v.inputs removeAllObjects];
    v.waiting = NO;
    v.nav = nil;
    v.blankNav = nil;
    v.queuedHTML = nil;
    v.queuedBase = nil;
    v.web.navigationDelegate = nil;
    v.web.UIDelegate = nil;
    [v.web stopLoading];
    [v.web.configuration.userContentController removeScriptMessageHandlerForName:@"jupynvim"];
    [v.window orderOut:nil];
    NSTimeInterval since = [NSProcessInfo processInfo].systemUptime - v.lastWheel;
    int64_t wait_ms = v.lastWheel > 0 ? kWheelSettleMs - (int64_t)(since * 1000.0) : 0;
    if (wait_ms <= 0) {
      release_view(v);
      return;
    }
    /* macOS 12 and later (checked by the selector: the helper links no
       runtime for @available). */
    if ([v.web respondsToSelector:@selector(setAllMediaPlaybackSuspended:completionHandler:)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
      [v.web setAllMediaPlaybackSuspended:YES completionHandler:nil];
#pragma clang diagnostic pop
    }
    if (!g_retiring) {
      g_retiring = [NSMutableSet new];
    }
    [g_retiring addObject:v];
    uint64_t freed_at_ms = (uint64_t)(since * 1000.0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, wait_ms * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      @autoreleasepool {
        release_view(v);
        [g_retiring removeObject:v];
        char note[96];
        int n = snprintf(note, sizeof note, "{\"t\":\"irelease\",\"after_wheel_ms\":%llu,\"held_ms\":%lld}", (unsigned long long)freed_at_ms, (long long)wait_ms);
        if (n > 0 && (size_t)n < sizeof note) {
          g_cb.page(g_cb.ctx, view, note, (size_t)n);
        }
      }
    });
  }
}

void jnvw_mac_quit(void) {
  @autoreleasepool {
    [NSApp stop:nil];
    NSEvent *e = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                    location:NSZeroPoint
                               modifierFlags:0
                                   timestamp:0
                                windowNumber:0
                                     context:nil
                                     subtype:0
                                       data1:0
                                       data2:0];
    [NSApp postEvent:e atStart:YES];
  }
}

void jnvw_mac_activity(int on) {
  @autoreleasepool {
    if (on && !g_activity) {
      g_activity = [[NSProcessInfo processInfo] beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                                                                  reason:@"live web views"];
    } else if (!on && g_activity) {
      [[NSProcessInfo processInfo] endActivity:g_activity];
      g_activity = nil;
    }
  }
}

void jnvw_mac_version(char *out, size_t n) {
  @autoreleasepool {
    NSBundle *b = [NSBundle bundleForClass:[WKWebView class]];
    NSString *v = [b objectForInfoDictionaryKey:@"CFBundleVersion"] ?: [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    copy_text(out, n, [NSString stringWithFormat:@"WebKit %@", v ?: @"unknown"]);
  }
}

int jnvw_mac_network_pid(void) {
  @autoreleasepool {
    if (g_store && [g_store respondsToSelector:@selector(_networkProcessIdentifier)]) {
      return (int)[g_store _networkProcessIdentifier];
    }
    return 0;
  }
}

int jnvw_mac_aux_pids(int *out, int n) {
  @autoreleasepool {
    __block int k = 0;
    NSMutableSet *seen = [NSMutableSet new];
    void (^add)(pid_t) = ^(pid_t p) {
      if (p > 0 && k < n && ![seen containsObject:@(p)]) {
        [seen addObject:@(p)];
        out[k++] = (int)p;
      }
    };
    for (JNVView *v in g_views.allValues) {
      if ([v.store respondsToSelector:@selector(_networkProcessIdentifier)]) {
        add([v.store _networkProcessIdentifier]);
      }
    }
    if (g_pool && [g_pool respondsToSelector:@selector(_gpuProcessIdentifier)]) {
      add([g_pool _gpuProcessIdentifier]);
    }
    return k;
  }
}

void jnvw_mac_app_state(int *policy, int *active, uint64_t *activations, uint64_t *menus_closed) {
  @autoreleasepool {
    if (policy) {
      *policy = NSApp ? (int)NSApp.activationPolicy : -1;
    }
    if (active) {
      *active = (NSApp && NSApp.isActive) ? 1 : 0;
    }
    if (activations) {
      *activations = g_activations;
    }
    if (menus_closed) {
      *menus_closed = g_menus_closed;
    }
  }
}
