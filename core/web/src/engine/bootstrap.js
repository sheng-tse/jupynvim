// The page script of every real engine: injected at document start, before
// the document's own scripts, after an engine-specific prelude that sets
// window.__jnvTransport (send one JSON string to the host),
// window.__jnvDebug (the helper logs at debug level) and
// window.__jnvPaintFrames (animation frames _painted waits once the
// viewport has its size: 2, 1 for an engine whose snapshot itself waits
// for the next rendering update, 0 for one whose snapshot waits for a
// frame drawn after it was asked for, WPE's), and on the Linux WebKit
// engines
// window.__jnvAck (post {t:"iack",k} for each trusted mousedown, mouseup,
// keydown, keyup and wheel, and for the window's own trusted focus and
// blur: the engine keeps its input order by them), on Chrome
// window.__jnvFocusPage (the page keeps a live view's focus itself, see
// _focus), on WPE
// window.__jnvFocusRepair (the page makes the focus change the view's
// blur and focus bring while the view has the focus, see _lose),
// window.__jnvDragSelect (a mouse drag extends the selection) and, before
// WPE WebKit 2.42, window.__jnvClickCount (the page counts presses: see the
// mouse a WPE view lacks), and on WebKitGTK
// window.__jnvScales ([wheel, ratio]: what the page gets instead of the
// engine's own, see _scales; with it the page sees the ratio through
// devicePixelRatio in every frame).
// Every engine injects it into every frame; in a frame below the top one
// it only acknowledges input, corrects wheels, answers devicePixelRatio,
// keeps the frame's focus where the page keeps it (__jnvFocus), blurs its
// focused element before the view loses the focus and focuses it again
// with the view's focus where the engine restyles neither (__jnvLose),
// gives an edited text field its change when its window
// loses the focus where the engine gives none, counts presses and extends a
// selection by a drag where the engine does neither, and keeps the engine's
// popups out of sight (popups, at the end).
//
// For page authors:
//   jupynvim.post(data)      send a JSON value to the host (an EV_MESSAGE)
//   jupynvim.onmessage = fn  called with each value the host posts; a
//                            'jupynvim-message' window event carries it too
//   jupynvim.ready(promise)  a static render waits for it (until its timeout)
//   jupynvim.dirty()         in a live view, report a change no observer sees
//
// For the host (tokens are its decimal strings, echoed unchanged):
//   _settle(token, measure, timeout_ms, w, h, zoom)
//                                        wait for the page, then two
//                                        animation frames and, when w and h
//                                        are above 0, on until the viewport
//                                        is w x h CSS px (all until
//                                        timeout_ms at most), then measure
//                                        it in that frame, or two frames
//                                        later when the viewport came late
//                                        (under a
//                                        page zoom other than 1 by its
//                                        boxes) and answer {cw, ch, vw, vh,
//                                        timed_out, sized, vframes, w, h,
//                                        walk_ms}:
//                                        the content's size, the viewport
//                                        it had, whether that was w x h,
//                                        the frames waited for it, and
//                                        walk_ms, the time the boxes took
//                                        (-1 when they were not read)
//   _painted(token, w, h)                once the viewport is w x h CSS px
//                                        (at most 60 frames) and has
//                                        painted, answer {sized, vw, vh, w,
//                                        h, frames}: whether it was, the
//                                        viewport it had, the size asked,
//                                        the frames waited for it; w or h
//                                        below 0 asks for the viewport as
//                                        it is when the call runs (Chrome,
//                                        once its metrics change applied:
//                                        sized at once, 0 frames)
//   _eval(token, source)                 run a script, answer its value
//   _recv(value)                         a value posted to the page
//   _live(on)                            report changes (live views)
//   _sized(w, h, k)                      answer {t:"sized",k} in the
//                                        second rendering update after the
//                                        first one whose viewport is w x h
//                                        CSS px
//   _markOnReady(color)                  the mark of color in the rendering
//                                        update where the next _settle
//                                        measures, in that one only
//   _mark(color, auto)                   show a 4 CSS px mark of #rrggbb
//                                        at the viewport's bottom right (with
//                                        auto, for one rendering update), or
//                                        hide it (null): the WPE engine's
//                                        frame sync; never seen as a change
//   _scales(wheel, ratio)                from now on a trusted wheel's DOM
//                                        deltas are the engine's times wheel
//                                        (the engine's differ from the CSS
//                                        pixels it sent by that constant),
//                                        and with __jnvScales a ratio above
//                                        0 is devicePixelRatio (a change
//                                        fires resize in the page and in
//                                        every same-origin frame below it:
//                                        no media query changes then); 0
//                                        leaves the native one
//   __scales()                           those two (how a frame reads the
//                                        top page's); not enumerable
//   _focus(on)                           with __jnvFocusPage: the view
//                                        gets or loses the focus, in this
//                                        frame and every frame below it a
//                                        script reaches (each frame's
//                                        window.__jnvFocus(on, quiet), not
//                                        enumerable: the frame that has the
//                                        focus blurs its focused element
//                                        natively and keeps it as its
//                                        active element, then gets its
//                                        window's blur, or gets its
//                                        window's focus, then focuses the
//                                        kept element natively again;
//                                        document.hasFocus() follows; quiet
//                                        changes only that), then posts
//                                        {t:"iack",k:"focus"|"blur"}
//   _lose()                              with __jnvFocusRepair: just before
//                                        the view loses the focus, in this
//                                        frame and every frame below it a
//                                        script reaches (each frame's
//                                        window.__jnvLose(), not
//                                        enumerable), the frame that has
//                                        the focus blurs its focused
//                                        element natively and keeps it as
//                                        its active element, with its
//                                        selection; the window's focus
//                                        focuses it natively again; posts
//                                        nothing (the engine's own blur
//                                        gives the window's)
(function () {
  'use strict';
  if (window.jupynvim && window.jupynvim.__jnv) {
    return;
  }
  var transport = window.__jnvTransport;
  var debug = !!window.__jnvDebug;
  var paintFrames = window.__jnvPaintFrames >= 0 ? Math.floor(window.__jnvPaintFrames) : 2;
  var ack = window.__jnvAck === true;
  var focusPage = window.__jnvFocusPage === true;
  var repair = window.__jnvFocusRepair === true;
  var clickCount = window.__jnvClickCount === true;
  var dragSelect = window.__jnvDragSelect === true;
  var prelude = window.__jnvScales;
  var hasScales = Array.isArray(prelude);
  var scales = hasScales ? [+prelude[0] || 1, +prelude[1] || 0] : [1, 0];
  try {
    delete window.__jnvTransport;
    delete window.__jnvDebug;
    delete window.__jnvPaintFrames;
    delete window.__jnvAck;
    delete window.__jnvFocusPage;
    delete window.__jnvFocusRepair;
    delete window.__jnvClickCount;
    delete window.__jnvDragSelect;
    delete window.__jnvScales;
  } catch (e) {}
  if (typeof transport !== 'function') {
    return;
  }
  var top = true;
  try {
    top = window.top === window;
  } catch (e) {}

  // ----- the page's scales -----

  // The top page's, which the engine keeps current; a frame's own (as the
  // engine set them for new documents) only when it cannot read the top's.
  function current() {
    if (top) {
      return scales;
    }
    try {
      var j = window.top.jupynvim;
      var s = j && typeof j.__scales === 'function' ? j.__scales() : null;
      return s || scales;
    } catch (x) {
      return scales;
    }
  }
  function own(e, k, v) {
    try {
      Object.defineProperty(e, k, { value: v, configurable: true, enumerable: true });
    } catch (x) {}
  }
  // The engine's deltas differ from the CSS pixels it sent by a constant,
  // so an event that stands for several wheels stays exact.
  function fixWheel(e) {
    var f = current()[0];
    if (f === 1) {
      return;
    }
    ['deltaX', 'deltaY', 'wheelDeltaX', 'wheelDeltaY'].forEach(function (k) {
      own(e, k, e[k] * f);
    });
    // As engines define it.
    own(e, 'wheelDelta', e.wheelDeltaY ? e.wheelDeltaY : e.wheelDeltaX);
  }
  if (hasScales) {
    try {
      var o = window, d = null;
      while (o && !d) {
        d = Object.getOwnPropertyDescriptor(o, 'devicePixelRatio');
        o = Object.getPrototypeOf(o);
      }
      var get = d && d.get;
      Object.defineProperty(window, 'devicePixelRatio', {
        get: function () {
          var r = current()[1];
          return r > 0 ? r : get ? get.call(window) : 1;
        },
        set: d && d.set,
        enumerable: true,
        configurable: true
      });
    } catch (e) {}
  }

  // ----- input acknowledgements (before any of the page's listeners) -----

  if (ack) {
    ['mousedown', 'mouseup', 'keydown', 'keyup', 'wheel'].forEach(function (k) {
      var m = '{"t":"iack","k":"' + k + '"}';
      window.addEventListener(k, function (e) {
        if (e.isTrusted) {
          if (k === 'wheel') {
            fixWheel(e);
          }
          try {
            transport(m);
          } catch (x) {}
        }
      }, { capture: true, passive: true });
    });
    // A focus change of the view: the window's own focus or blur.
    ['focus', 'blur'].forEach(function (k) {
      var m = '{"t":"iack","k":"' + k + '"}';
      window.addEventListener(k, function (e) {
        if (e.isTrusted && e.target === window) {
          try {
            transport(m);
          } catch (x) {}
        }
      }, true);
    });
  }

  // ----- the frame's focus where the page keeps it (Chrome) -----

  // The engine has no blur for a page a press focused, so the page keeps
  // the focus natively and this frame does what a browser's frame does
  // when its window loses or gets the focus. Only the frame that has the
  // focus (natively focused, its active element no frame) gets events.
  // On the loss its focused element is blurred natively (its change, blur
  // and focusout, and its focus ring, caret and :focus, :focus-visible and
  // :focus-within styles go as in an unfocused window) and kept: the frame
  // answers it as document.activeElement (and as the active element of
  // each shadow root it is in), as a browser keeps it; then its window's
  // blur, on which its lists close (popups). While the frame lacks the
  // focus, a focus the page makes (focus(), autofocus, a dialog) is kept
  // the same way, with no event, and a blur() of the kept element drops
  // it. On the gain its window's focus, then the kept element is focused
  // again natively (with its selection, without scrolling).
  // A frame's window outlives its first document when the next one has
  // its origin (a srcdoc frame's start): what this script put there is
  // replaced, never stacked, and the listeners of a replaced script do
  // nothing.
  if (focusPage) {
    var nativeOf = function (f) {
      return f && typeof f.__jnvNative === 'function' ? f.__jnvNative : f;
    };
    var withNative = function (f, n) {
      Object.defineProperty(f, '__jnvNative', { value: n });
      return f;
    };
    var nativeHas = nativeOf(Document.prototype.hasFocus);
    var docActive = Object.getOwnPropertyDescriptor(Document.prototype, 'activeElement');
    var rootActive = window.ShadowRoot ? Object.getOwnPropertyDescriptor(window.ShadowRoot.prototype, 'activeElement') : null;
    var docGet = docActive && nativeOf(docActive.get);
    var rootGet = rootActive && nativeOf(rootActive.get);
    // The element classes with focus() and blur(), and their own.
    var kinds = [window.HTMLElement, window.SVGElement, window.MathMLElement].filter(function (C) {
      return typeof C === 'function' && typeof C.prototype.blur === 'function' && typeof C.prototype.focus === 'function';
    }).map(function (C) {
      return { C: C, blur: nativeOf(C.prototype.blur), focus: nativeOf(C.prototype.focus) };
    });
    var kindOf = function (el) {
      for (var i = 0; i < kinds.length; i++) {
        if (el instanceof kinds[i].C) {
          return kinds[i];
        }
      }
      return null;
    };
    var blurred = false;
    var hadIt = false;
    // The element the frame's focus is on while the frame lacks it.
    var kept = null;
    // A focus the page made while the frame lacks it, being undone.
    var mute = false;
    // The kept element being focused again.
    var restoring = false;
    var isFrame = function (el) {
      return !!el && /^(IFRAME|FRAME|OBJECT|EMBED)$/.test(el.nodeName);
    };
    var nativeActive = function () {
      return docGet ? docGet.call(document) : document.activeElement;
    };
    // No element of this document has the native focus.
    var none = function () {
      var el = nativeActive();
      return !el || el === document.body || el === document.documentElement;
    };
    var element = function () {
      var el = nativeActive();
      return none() || isFrame(el) ? null : el;
    };
    // The innermost focused element a script reaches (open shadow roots).
    var deep = function (el) {
      try {
        while (el && el.shadowRoot && rootGet) {
          var inner = rootGet.call(el.shadowRoot);
          if (!inner) {
            break;
          }
          el = inner;
        }
      } catch (x) {}
      return el;
    };
    // The kept element as the tree `scope` sees it (the shadow host that
    // holds it there), or null when it is not in that tree.
    var keptIn = function (scope) {
      var n = kept;
      while (n && n.isConnected) {
        var r = n.getRootNode();
        if (r === scope) {
          return n;
        }
        n = r && r.host;
      }
      return null;
    };
    var fire = function (type, target, bubbles) {
      try {
        target.dispatchEvent(new window.FocusEvent(type, { bubbles: bubbles, composed: true, relatedTarget: null }));
      } catch (x) {}
    };
    var blurNow = function (el) {
      var k = kindOf(el);
      if (k) {
        k.blur.call(el);
      }
    };
    var change = function (on, quiet) {
      on = !!on;
      if (on !== blurred) {
        return;
      }
      if (!on) {
        var el = element();
        hadIt = nativeHas.call(document) && !isFrame(nativeActive());
        blurred = true;
        kept = null;
        if (hadIt && !quiet) {
          if (el) {
            // Its change, blur and focusout are the engine's own; a focus
            // its listeners make is kept (the guard below). Its scroll
            // stays where it was (a text field's blur scrolls it back to
            // its start; a browser's unfocused window keeps it).
            var b = deep(el);
            var scroll = [b.scrollLeft, b.scrollTop];
            kept = b;
            try {
              blurNow(b);
            } catch (x) {}
            try {
              if (b.scrollLeft !== scroll[0]) {
                b.scrollLeft = scroll[0];
              }
              if (b.scrollTop !== scroll[1]) {
                b.scrollTop = scroll[1];
              }
            } catch (x) {}
          }
          fire('blur', window, false);
        }
        return;
      }
      blurred = false;
      var k = kept;
      kept = null;
      if (hadIt && !quiet) {
        fire('focus', window, false);
      }
      var now = element();
      if (now && hadIt && !quiet) {
        fire('focus', now, false);
        fire('focusin', now, true);
      } else if (k && k.isConnected && none()) {
        var kind = kindOf(k);
        restoring = true;
        try {
          if (kind) {
            kind.focus.call(k, { preventScroll: true });
          }
        } catch (x) {} finally {
          restoring = false;
        }
      }
      hadIt = false;
    };
    Object.defineProperty(window, '__jnvFocus', { configurable: true, value: change });
    var ours = function () {
      return window.__jnvFocus === change;
    };
    // A focus the page makes while the frame lacks it: kept, undone
    // natively, and none of its events reach the page (a browser's
    // unfocused window fires none). A frame's focus is that frame's own.
    window.addEventListener('focus', function (e) {
      if (!blurred || restoring || mute || !e.isTrusted || e.target === window || isFrame(e.target) || !ours()) {
        return;
      }
      e.stopImmediatePropagation();
      var el = deep(e.target);
      kept = el;
      mute = true;
      try {
        blurNow(el);
      } catch (x) {} finally {
        mute = false;
      }
    }, true);
    ['blur', 'focusout', 'focusin', 'DOMFocusOut', 'DOMFocusIn'].forEach(function (t) {
      window.addEventListener(t, function (e) {
        if (mute && ours()) {
          e.stopImmediatePropagation();
        }
      }, true);
    });
    try {
      var hasFocus = function hasFocus() {
        return !blurred && nativeHas.call(this);
      };
      Object.defineProperty(Document.prototype, 'hasFocus', { configurable: true, writable: true, value: withNative(hasFocus, nativeHas) });
    } catch (x) {}
    try {
      if (docGet) {
        var activeElement = function () {
          var n = docGet.call(this);
          if (blurred && kept && this === document && none()) {
            return keptIn(document) || n;
          }
          return n;
        };
        Object.defineProperty(Document.prototype, 'activeElement', {
          configurable: true, enumerable: docActive.enumerable, get: withNative(activeElement, docGet)
        });
      }
      if (rootGet) {
        var rootActiveElement = function () {
          var n = rootGet.call(this);
          if (!n && blurred && kept) {
            return keptIn(this);
          }
          return n;
        };
        Object.defineProperty(window.ShadowRoot.prototype, 'activeElement', {
          configurable: true, enumerable: rootActive.enumerable, get: withNative(rootActiveElement, rootGet)
        });
      }
    } catch (x) {}
    kinds.forEach(function (k) {
      try {
        var blur = function blur() {
          if (blurred && kept && this instanceof window.Node && keptIn(this.getRootNode()) === this) {
            kept = null;
          }
          return k.blur.apply(this, arguments);
        };
        Object.defineProperty(k.C.prototype, 'blur', { configurable: true, writable: true, value: withNative(blur, k.blur) });
      } catch (x) {}
    });
  }

  // ----- a text field's change when its window loses the focus -----

  // A browser gives a text field the user edited its change when the field
  // loses the focus, by its window's blur too. An engine whose window blur
  // gives none (WPE WebKit 2.48) gets it here: at the field's trusted blur
  // with the page unfocused, when the user edited it since it got the
  // focus or its last change and its value differs, the field gets its
  // change before any listener of the page sees the blur. The engine still
  // owes that change, so the one it gives later with no edit between (at
  // the next blur in the page, an Enter) is stopped. Only where the engine
  // gives none: its own change comes before the blur and settles the edit.
  (function () {
    var hasNative = Document.prototype.hasFocus;
    if (hasNative && typeof hasNative.__jnvNative === 'function') {
      hasNative = hasNative.__jnvNative;
    }
    var mine = {};
    try {
      Object.defineProperty(window, '__jnvChange', { configurable: true, value: mine });
    } catch (x) {
      return;
    }
    var ours = function () {
      return window.__jnvChange === mine;
    };
    var fieldOf = function (e) {
      var t = null;
      try {
        t = e.composedPath()[0];
      } catch (x) {}
      return (window.HTMLInputElement && t instanceof window.HTMLInputElement) ||
        (window.HTMLTextAreaElement && t instanceof window.HTMLTextAreaElement) ? t : null;
    };
    // The field, its value at its focus or its last change (null: not
    // known), whether the user edited it since, and the field whose change
    // was given here while the engine still owes it.
    var field = null;
    var base = null;
    var edited = false;
    var owed = null;
    window.addEventListener('focus', function (e) {
      var f = e.isTrusted && ours() ? fieldOf(e) : null;
      if (f && f !== field) {
        field = f;
        base = f.value;
        edited = false;
      }
    }, true);
    window.addEventListener('input', function (e) {
      var f = e.isTrusted && ours() ? fieldOf(e) : null;
      if (!f) {
        return;
      }
      if (f !== field) {
        field = f;
        base = null;
      }
      edited = true;
      if (owed === f) {
        owed = null;
      }
    }, true);
    window.addEventListener('change', function (e) {
      var f = ours() ? fieldOf(e) : null;
      if (!f) {
        return;
      }
      if (e.isTrusted && owed === f) {
        owed = null;
        e.stopImmediatePropagation();
        return;
      }
      if (f === field) {
        base = f.value;
        edited = false;
      }
    }, true);
    window.addEventListener('blur', function (e) {
      var f = e.isTrusted && ours() ? fieldOf(e) : null;
      if (!f || f !== field || !edited || hasNative.call(document) || (base !== null && f.value === base)) {
        return;
      }
      try {
        f.dispatchEvent(new window.Event('change', { bubbles: true }));
      } catch (x) {}
      base = f.value;
      edited = false;
      owed = f;
    }, true);
  })();

  // ----- the focus a WPE view loses and gets back -----

  // WebKit restyles what a focus change affects by matching each rule before
  // the change (for a style that goes) or after it (for one that comes), and a
  // :focus, :focus-visible or :focus-within rule matches only while the view
  // has the focus. WPE gives the page the view's new focus state before the
  // focus change it brings, so at the view's blur the focused element's
  // ancestors up the composed tree, and whatever a rule styles through them,
  // keep the focus style they had (WPE WebKit 2.36 also keeps them matching
  // :focus-within), and a focus change while the view lacks the focus restyles
  // nothing either way. So the page makes the change while the view has the
  // focus. Just before the view loses it, the engine has each frame a script
  // reaches (_lose) blur the focused element of the frame that has the focus,
  // natively, the element's change and blur reaching the page as the engine's
  // own window blur gives them (no focusout), document.hasFocus() false from
  // then on; the frame keeps the element and answers it as
  // document.activeElement (and as the active element of each shadow root it
  // is in), as a browser keeps it, with a text field's scroll and the
  // selection in it, which is put back once the view has lost the focus
  // (WebKit focuses the editing host a selection is set in only while the view
  // has the focus), so the page sees it while unfocused and gets no
  // selectionchange for any of this. At its window's focus the frame focuses
  // the kept element natively, with no event reaching the page, so the
  // engine's own focus then gives the element's focus after the window's, and
  // an editing host keeps its selection. A later focus in the frame (the
  // user's or the page's), or a blur() of the kept element, drops it; a focus
  // the page makes while the view lacks the focus drops every other frame's
  // too. An editing host whose selection the page cannot read (in a shadow
  // tree, without Selection.getComposedRanges) is left focused: a blur would
  // lose its caret. A frame _lose does not reach (another origin) gets its
  // window's blur with its element focused: where WPE 2.36 leaves that element
  // matching :focus-within it is blurred natively then, its events kept from
  // the page, and kept. A frame's window outlives its first document when the
  // next one has its origin: what this script put there is replaced, never
  // stacked, and the listeners of a replaced script do nothing.
  if (repair && !focusPage) {
    (function () {
      var nativeOf = function (f) {
        return f && typeof f.__jnvNative === 'function' ? f.__jnvNative : f;
      };
      var withNative = function (f, n) {
        Object.defineProperty(f, '__jnvNative', { value: n });
        return f;
      };
      var docActive = Object.getOwnPropertyDescriptor(Document.prototype, 'activeElement');
      var rootActive = window.ShadowRoot ? Object.getOwnPropertyDescriptor(window.ShadowRoot.prototype, 'activeElement') : null;
      var docGet = docActive && nativeOf(docActive.get);
      var rootGet = rootActive && nativeOf(rootActive.get);
      var hasDesc = Object.getOwnPropertyDescriptor(Document.prototype, 'hasFocus');
      var hasGet = nativeOf(hasDesc && hasDesc.value);
      var selGet = nativeOf(Document.prototype.getSelection);
      var composed = !!(window.Selection && typeof window.Selection.prototype.getComposedRanges === 'function');
      // The element classes with focus() and blur(), and their own.
      var kinds = [window.HTMLElement, window.SVGElement, window.MathMLElement].filter(function (C) {
        return typeof C === 'function' && typeof C.prototype.blur === 'function' && typeof C.prototype.focus === 'function';
      }).map(function (C) {
        return { C: C, blur: nativeOf(C.prototype.blur), focus: nativeOf(C.prototype.focus) };
      });
      var kindOf = function (el) {
        for (var i = 0; i < kinds.length; i++) {
          if (el instanceof kinds[i].C) {
            return kinds[i];
          }
        }
        return null;
      };
      // The element the view's blur left, blurred natively here, and the
      // selection in it ([anchor node, offset, focus node, offset], or
      // null); whether the frame's focus is going; an element being
      // focused or blurred here, none of its events the page's (mute), or
      // being blurred with no focusout (quiet).
      var kept = null;
      var at = null;
      var losing = false;
      var mute = false;
      var quiet = null;
      // The element whose selection this changes and puts back, and its
      // selection then: until the user acts, a selectionchange that leaves
      // it so is not the page's.
      var held = null;
      var isFrame = function (el) {
        return !!el && /^(IFRAME|FRAME|OBJECT|EMBED)$/.test(el.nodeName);
      };
      var isText = function (el) {
        return (window.HTMLInputElement && el instanceof window.HTMLInputElement) ||
          (window.HTMLTextAreaElement && el instanceof window.HTMLTextAreaElement);
      };
      var nativeActive = function () {
        return docGet ? docGet.call(document) : document.activeElement;
      };
      // No element of this document has the native focus.
      var none = function () {
        var el = nativeActive();
        return !el || el === document.body || el === document.documentElement;
      };
      // The innermost focused element a script reaches (open shadow roots).
      var deep = function (el) {
        try {
          while (el && el.shadowRoot && rootGet) {
            var inner = rootGet.call(el.shadowRoot);
            if (!inner) {
              break;
            }
            el = inner;
          }
        } catch (x) {}
        return el;
      };
      // The kept element as the tree `scope` sees it (the shadow host that
      // holds it there), or null when it is not in that tree.
      var keptIn = function (scope) {
        var n = kept;
        while (n && n.isConnected) {
          var r = n.getRootNode();
          if (r === scope) {
            return n;
          }
          n = r && r.host;
        }
        return null;
      };
      // Whether `n` is `el` or in it, through open shadow roots.
      var within = function (el, n) {
        while (n) {
          if (n === el) {
            return true;
          }
          n = n.parentNode || n.host || null;
        }
        return false;
      };
      // The selection in `el`, or null when it has none the page could put
      // back; undefined when it may have one the page cannot read. A text
      // field keeps its own.
      var readSel = function (el) {
        var sel = null;
        try {
          sel = selGet.call(document);
        } catch (x) {}
        if (!sel || isText(el)) {
          return null;
        }
        try {
          if (sel.rangeCount > 0 && sel.anchorNode && sel.focusNode && within(el, sel.anchorNode) && within(el, sel.focusNode)) {
            return [sel.anchorNode, sel.anchorOffset, sel.focusNode, sel.focusOffset];
          }
        } catch (x) {}
        // The open shadow roots `el` is in, and its own: the document's
        // selection shows nothing inside them.
        var roots = [];
        try {
          if (el.shadowRoot) {
            roots.push(el.shadowRoot);
          }
          for (var r = el.getRootNode(); r && r.host; r = r.host.getRootNode()) {
            roots.push(r);
          }
        } catch (x) {}
        if (!roots.length) {
          return null;
        }
        if (composed) {
          try {
            // The roots as its options, or (WebKit before the options) as
            // its arguments.
            var g;
            try {
              g = sel.getComposedRanges({ shadowRoots: roots })[0];
            } catch (x) {
              g = sel.getComposedRanges.apply(sel, roots)[0];
            }
            if (!g || !within(el, g.startContainer) || !within(el, g.endContainer)) {
              return null;
            }
            if (sel.direction === 'backward') {
              return [g.endContainer, g.endOffset, g.startContainer, g.startOffset];
            }
            return [g.startContainer, g.startOffset, g.endContainer, g.endOffset];
          } catch (x) {}
        }
        return el.isContentEditable ? undefined : null;
      };
      var same = function (a, b) {
        return !!a && !!b && a[0] === b[0] && a[1] === b[1] && a[2] === b[2] && a[3] === b[3];
      };
      // A text field's own selection, or the selection in `el`.
      var snap = function (el) {
        if (!isText(el)) {
          return readSel(el);
        }
        try {
          return [el.selectionStart, el.selectionEnd, el.selectionDirection, null];
        } catch (x) {
          return null;
        }
      };
      var hold = function (el) {
        held = { el: el, s: snap(el) };
      };
      // The kept selection `s` set again in `el`, where it is still there.
      var putSel = function (el, s) {
        if (!s || !s[0].isConnected || !s[2].isConnected || !within(el, s[0]) || !within(el, s[2]) || same(readSel(el), s)) {
          return;
        }
        mute = true;
        try {
          selGet.call(document).setBaseAndExtent(s[0], s[1], s[2], s[3]);
        } catch (x) {} finally {
          mute = false;
        }
      };
      // `el` blurred natively, its scroll kept (a text field's blur scrolls
      // it back to its start); whether it is still the kept element.
      var blurKept = function (el, kind) {
        var scroll = [el.scrollLeft, el.scrollTop];
        try {
          kind.blur.call(el);
        } catch (x) {}
        if (kept !== el) {
          return false;
        }
        try {
          if (el.scrollLeft !== scroll[0]) {
            el.scrollLeft = scroll[0];
          }
          if (el.scrollTop !== scroll[1]) {
            el.scrollTop = scroll[1];
          }
        } catch (x) {}
        return true;
      };
      // Before the view loses the focus: the focused element blurred and
      // kept, its change and blur the page's.
      var lose = function () {
        if (kept || !hasGet || !hasGet.call(document)) {
          return;
        }
        var el = nativeActive();
        if (none() || isFrame(el)) {
          return;
        }
        el = deep(el);
        var kind = kindOf(el);
        var s = kind ? readSel(el) : undefined;
        if (s === undefined) {
          return;
        }
        kept = el;
        at = s;
        losing = true;
        hold(el);
        quiet = el;
        try {
          blurKept(el, kind);
        } finally {
          quiet = null;
        }
      };
      // At the window's focus: the kept element focused natively again,
      // where no element has the focus meanwhile, with its selection.
      var regain = function () {
        var k = kept;
        var s = at;
        kept = null;
        at = null;
        var kind = k && k.isConnected && none() ? kindOf(k) : null;
        if (!kind) {
          return;
        }
        mute = true;
        try {
          kind.focus.call(k, { preventScroll: true });
        } catch (x) {} finally {
          mute = false;
        }
        putSel(k, s);
      };
      var own = function () {
        lose();
      };
      try {
        Object.defineProperty(window, '__jnvLose', { configurable: true, value: own });
        Object.defineProperty(window, '__jnvDrop', {
          configurable: true,
          value: function () {
            if (ours()) {
              kept = null;
              at = null;
            }
          }
        });
      } catch (x) {
        return;
      }
      var ours = function () {
        return window.__jnvLose === own;
      };
      // Every other frame a script reaches drops its kept element: the
      // page focused an element here while the view lacks the focus, so
      // the view's focus comes back to that element, not to theirs.
      var dropOthers = function () {
        var root = window;
        try {
          root = window.top;
        } catch (x) {}
        (function walk(w) {
          try {
            if (w !== window && typeof w.__jnvDrop === 'function') {
              w.__jnvDrop();
            }
          } catch (x) {}
          var n = 0;
          try {
            n = w.frames.length;
          } catch (x) {}
          for (var i = 0; i < n; i++) {
            try {
              walk(w.frames[i]);
            } catch (x) {}
          }
        })(root);
      };
      // First, before the page's listeners and the ones below.
      ['blur', 'focusout', 'DOMFocusOut', 'focus', 'focusin', 'DOMFocusIn'].forEach(function (t) {
        var out = t === 'focusout' || t === 'DOMFocusOut';
        window.addEventListener(t, function (e) {
          var target = null;
          if (quiet && out) {
            try {
              target = e.composedPath()[0];
            } catch (x) {}
          }
          if (mute || (target && target === quiet)) {
            e.stopImmediatePropagation();
          }
        }, true);
      });
      // What this does to the selection is no change the page sees: the
      // selection cleared by the blur (an editor's), or as it was.
      window.addEventListener('selectionchange', function (e) {
        if (!held || !ours()) {
          return;
        }
        var s = snap(held.el);
        var b = held.s;
        if ((s === null && b === null) || same(s, b) || (s === null && !isText(held.el))) {
          e.stopImmediatePropagation();
        } else {
          held = null;
        }
      }, true);
      ['keydown', 'mousedown', 'pointerdown', 'touchstart', 'input'].forEach(function (t) {
        window.addEventListener(t, function (e) {
          if (e.isTrusted) {
            held = null;
          }
        }, true);
      });
      window.addEventListener('blur', function (e) {
        if (mute || !e.isTrusted || e.target !== window || !ours()) {
          return;
        }
        losing = false;
        if (kept) {
          putSel(kept, at);
          return;
        }
        // A frame _lose did not reach.
        var el = nativeActive();
        if (none() || isFrame(el)) {
          return;
        }
        el = deep(el);
        var stale = false;
        try {
          stale = !el.matches(':focus') && el.matches(':focus-within');
        } catch (x) {}
        var kind = stale ? kindOf(el) : null;
        var s = kind ? readSel(el) : undefined;
        if (s === undefined) {
          return;
        }
        kept = el;
        at = s;
        hold(el);
        mute = true;
        var still;
        try {
          still = blurKept(el, kind);
        } finally {
          mute = false;
        }
        if (still) {
          putSel(el, s);
        }
      }, true);
      // Any later focus of an element here drops the kept one, and one
      // while the view lacks the focus drops every other frame's.
      window.addEventListener('focus', function (e) {
        if (mute || !e.isTrusted || e.target === window || !ours()) {
          return;
        }
        kept = null;
        at = null;
        var t = null;
        try {
          t = e.composedPath()[0];
        } catch (x) {}
        if (held && t !== held.el) {
          held = null;
        }
        if (hasGet && !hasGet.call(document)) {
          dropOthers();
        }
      }, true);
      window.addEventListener('focus', function (e) {
        if (mute || !e.isTrusted || e.target !== window || !ours()) {
          return;
        }
        losing = false;
        regain();
      }, true);
      try {
        if (docGet) {
          var activeElement = function () {
            var n = docGet.call(this);
            if (kept && this === document && none()) {
              return keptIn(document) || n;
            }
            return n;
          };
          Object.defineProperty(Document.prototype, 'activeElement', {
            configurable: true, enumerable: docActive.enumerable, get: withNative(activeElement, docGet)
          });
        }
        if (rootGet) {
          var rootActiveElement = function () {
            var n = rootGet.call(this);
            if (!n && kept) {
              return keptIn(this);
            }
            return n;
          };
          Object.defineProperty(window.ShadowRoot.prototype, 'activeElement', {
            configurable: true, enumerable: rootActive.enumerable, get: withNative(rootActiveElement, rootGet)
          });
        }
        if (hasGet) {
          var hasFocus = function hasFocus() {
            if (losing && this === document && ours()) {
              return false;
            }
            return hasGet.apply(this, arguments);
          };
          Object.defineProperty(Document.prototype, 'hasFocus', {
            configurable: true, enumerable: hasDesc.enumerable, writable: true, value: withNative(hasFocus, hasGet)
          });
        }
      } catch (x) {}
      kinds.forEach(function (k) {
        try {
          var blur = function blur() {
            if (kept && this instanceof window.Node && keptIn(this.getRootNode()) === this) {
              kept = null;
              at = null;
            }
            return k.blur.apply(this, arguments);
          };
          Object.defineProperty(k.C.prototype, 'blur', { configurable: true, writable: true, value: withNative(blur, k.blur) });
        } catch (x) {}
      });
    })();
  }

  // ----- the mouse a WPE view lacks: click counts and drag selection -----

  // WPE WebKit is built without drag support, which is also what extends a
  // selection while the button is held, so a drag across text selects
  // nothing; before 2.42 it gives every press the click count 1, so a
  // double click is two single clicks. The page does here what WebKit does
  // in a browser, in every frame. With __jnvClickCount, presses are counted
  // as WPE 2.42 counts them: a press of the button of the last one, within
  // 500 ms of it (the events' times) and 5 device pixels of it on each axis,
  // counts up from it, and a move farther away or later ends the series;
  // the press, its release and its click carry the count as their detail,
  // the click of the second press is followed by a dblclick, and once the
  // press's own default ran, the second press selects the word under it
  // (the third and later the paragraph), unless the page stopped the press,
  // the press placed no caret there, or a range was already selected. With
  // __jnvDragSelect, after a press of the left button that the page did not
  // stop and that placed the caret (or, with shift or from a double click
  // on, a selection), each move with the button held that the page does not
  // stop moves the selection's end to the point, by words or paragraphs
  // after a double or triple click, until the release; in a text field to
  // the character the point falls on in a copy of the field's text laid
  // out as the field lays it out, made and removed within the move. Words
  // are ICU's word segments (Intl.Segmenter, as WebKit's word breaks) of
  // the paragraph WebKit finds (Selection.modify). What this does runs once
  // the event that asked for it is done: at the next input event, or in a
  // task.
  if (clickCount || dragSelect) {
    (function () {
      var setTo = window.setTimeout.bind(window);
      var clearTo = window.clearTimeout.bind(window);
      var styleOf = window.getComputedStyle.bind(window);
      var getSel = Document.prototype.getSelection;
      var crfp = Document.prototype.caretRangeFromPoint;
      var createEl = Document.prototype.createElement;
      var createRange = Document.prototype.createRange;
      var appendTo = Node.prototype.appendChild;
      var removeFrom = Node.prototype.removeChild;
      var rectOf = Element.prototype.getBoundingClientRect;
      var pathOf = Event.prototype.composedPath;
      var dispatch = EventTarget.prototype.dispatchEvent;
      var MouseEv = window.MouseEvent;
      var S = window.Selection ? window.Selection.prototype : null;
      var Input = window.HTMLInputElement;
      var Area = window.HTMLTextAreaElement;
      if (typeof crfp !== 'function' || !S || typeof S.modify !== 'function') {
        return;
      }
      var Seg = window.Intl && typeof window.Intl.Segmenter === 'function' ? window.Intl.Segmenter : null;
      var segmenter = null;
      // The last press, as WPE 2.42 keeps it, and the press of the left
      // button being held.
      var series = null;
      var press = null;
      // What runs once the current event is done.
      var pending = [];
      var timer = 0;
      var flush = function () {
        if (timer) {
          clearTo(timer);
          timer = 0;
        }
        while (pending.length) {
          try {
            pending.shift()();
          } catch (x) {}
        }
      };
      var later = function (f) {
        pending.push(f);
        if (!timer) {
          timer = setTo(function () {
            timer = 0;
            flush();
          }, 0);
        }
      };
      var sel = function () {
        try {
          return getSel.call(document);
        } catch (x) {
          return null;
        }
      };
      var setBE = function (s, a, ao, b, bo) {
        try {
          if (s.anchorNode !== a || s.anchorOffset !== ao || s.focusNode !== b || s.focusOffset !== bo) {
            S.setBaseAndExtent.call(s, a, ao, b, bo);
          }
        } catch (x) {}
      };
      var setRange = function (f, a, b, d) {
        try {
          if (f.selectionStart !== a || f.selectionEnd !== b || f.selectionDirection !== d) {
            (Area && f instanceof Area ? Area : Input).prototype.setSelectionRange.call(f, a, b, d);
          }
        } catch (x) {}
      };
      var path = function (e) {
        try {
          var p = pathOf.call(e);
          if (p && p.length) {
            return p;
          }
        } catch (x) {}
        return [e.target];
      };
      // The innermost focused element a script reaches.
      var deepActive = function () {
        var el = document.activeElement;
        try {
          while (el && el.shadowRoot && el.shadowRoot.activeElement) {
            el = el.shadowRoot.activeElement;
          }
        } catch (x) {}
        return el;
      };
      // The text field on `p` (an event's path) that has a selection and
      // the focus, or null.
      var fieldOf = function (p) {
        for (var i = 0; i < p.length; i++) {
          var el = p[i];
          if ((Input && el instanceof Input) || (Area && el instanceof Area)) {
            var s = null;
            try {
              s = el.selectionStart;
            } catch (x) {}
            return typeof s === 'number' && deepActive() === el ? el : null;
          }
        }
        return null;
      };
      // A form control on `p` that is no text field this section measures (a
      // number box, a button, a list): its own press handling stays.
      var control = function (p) {
        for (var i = 0; i < p.length; i++) {
          var n = p[i] && p[i].nodeName;
          if (n === 'INPUT' || n === 'TEXTAREA' || n === 'SELECT' || n === 'BUTTON') {
            return true;
          }
        }
        return false;
      };
      // WebKit's caret position at a point of the viewport (moved into it).
      var caretAt = function (x, y) {
        x = Math.min(Math.max(x, 0), Math.max(window.innerWidth - 1, 0));
        y = Math.min(Math.max(y, 0), Math.max(window.innerHeight - 1, 0));
        try {
          var r = crfp.call(document, x, y);
          return r ? [r.startContainer, r.startOffset] : null;
        } catch (x2) {
          return null;
        }
      };
      // Whether the press went to a node in a shadow tree: WebKit answers a
      // point there with the shadow host's place, so the section leaves its
      // text alone (a text field there is measured by its own value).
      var inShadow = function (p) {
        try {
          var n = p.path[0];
          return !!n && typeof n.getRootNode === 'function' && n.getRootNode() !== document;
        } catch (x) {
          return true;
        }
      };
      // The selection's focus is where a press at the point put the caret.
      var placed = function (s, x, y) {
        var at = caretAt(x, y);
        return !!at && s.focusNode === at[0] && Math.abs(s.focusOffset - at[1]) <= (at[0].nodeType === 3 ? 1 : 0);
      };
      // ICU's word segment of `text` that the character at `i` is in (the
      // last at the end), as [start, end].
      var wordIn = function (text, i) {
        var n = text.length;
        if (!n) {
          return [0, 0];
        }
        var k = Math.min(Math.max(i, 0), n - 1);
        var lo = Math.max(0, k - 512);
        var part = text.slice(lo, Math.min(n, k + 512));
        var at = k - lo;
        if (Seg) {
          try {
            if (!segmenter) {
              segmenter = new Seg(undefined, { granularity: 'word' });
            }
            var c = segmenter.segment(part).containing(at);
            if (c) {
              return [lo + c.index, lo + c.index + c.segment.length];
            }
          } catch (x) {}
        }
        // Without Intl.Segmenter: a run of letters, digits and marks, a run
        // of white space, or one other character.
        var kind = function (ch) {
          return /[\p{L}\p{N}\p{M}\p{Pc}]/u.test(ch) ? 1 : /\s/.test(ch) ? 2 : 0;
        };
        var t = kind(part[at]);
        var a = at;
        var b = at + 1;
        while (t && a > 0 && kind(part[a - 1]) === t) {
          a--;
        }
        while (t && b < part.length && kind(part[b]) === t) {
          b++;
        }
        return [lo + a, lo + b];
      };
      // A text field's paragraph at `i`: a text box's whole value, a text
      // area's line with its line break.
      var paraIn = function (f, v, i) {
        if (!(Area && f instanceof Area)) {
          return [0, v.length];
        }
        var a = v.lastIndexOf('\n', i - 1) + 1;
        var b = v.indexOf('\n', i);
        return [a, b < 0 ? v.length : b + 1];
      };
      // The paragraph at a position, by WebKit's own boundaries, with its
      // break when `brk`: [start node, offset, end node, offset]. It moves
      // the selection: the caller sets it after.
      var paraAt = function (s, node, offset, brk) {
        S.collapse.call(s, node, offset);
        S.modify.call(s, 'move', 'backward', 'paragraphboundary');
        var a = [s.focusNode, s.focusOffset];
        S.modify.call(s, 'extend', 'forward', 'paragraphboundary');
        if (brk) {
          S.modify.call(s, 'extend', 'forward', 'character');
        }
        return [a[0], a[1], s.focusNode, s.focusOffset];
      };
      // The word at a position, as `paraAt` (the selection moves), or null.
      var wordAt = function (s, node, offset) {
        if (!node || node.nodeType !== 3) {
          return null;
        }
        var p = paraAt(s, node, offset, false);
        var r = createRange.call(document);
        r.setStart(p[0], p[1]);
        r.setEnd(p[2], p[3]);
        var root = r.commonAncestorContainer;
        var parts = [];
        var text = '';
        var add = function (n) {
          var from = n === p[0] ? p[1] : 0;
          var to = n === p[2] ? p[3] : n.data.length;
          parts.push({ n: n, from: from, at: text.length });
          text += n.data.slice(from, to);
        };
        if (root.nodeType === 3) {
          add(root);
        } else {
          var w = document.createTreeWalker(root, 4);
          for (var t = w.nextNode(); t; t = w.nextNode()) {
            if (r.intersectsNode(t)) {
              add(t);
            }
          }
        }
        var i = -1;
        for (var k = 0; k < parts.length; k++) {
          if (parts[k].n === node) {
            i = parts[k].at + offset - parts[k].from;
          }
        }
        if (i < 0) {
          return null;
        }
        var wd = wordIn(text, i);
        var pos = function (j, end) {
          for (var q = 0; q < parts.length; q++) {
            var next = q + 1 < parts.length ? parts[q + 1].at : text.length;
            if (j < next || (j === next && (end || q + 1 === parts.length))) {
              return [parts[q].n, parts[q].from + j - parts[q].at];
            }
          }
          return null;
        };
        var a = pos(wd[0], false);
        var b = pos(wd[1], true);
        return a && b ? [a[0], a[1], b[0], b[1]] : null;
      };
      // The character of a text field's value a point falls on: measured on
      // a copy of the text laid out as the field lays it out, over the field,
      // that WebKit hit tests and that is gone before anything is drawn; null
      // when the point is not over the copy.
      var COPY = ['font-family', 'font-size', 'font-weight', 'font-style', 'font-variant', 'font-stretch',
        'font-feature-settings', 'font-variation-settings', 'font-kerning', 'letter-spacing', 'word-spacing',
        'text-transform', 'text-indent', 'text-align', 'direction', 'unicode-bidi', 'line-height', 'tab-size',
        '-webkit-text-security', 'text-rendering', 'white-space', 'word-break', 'overflow-wrap', 'hyphens'];
      var fieldIndex = function (f, x, y) {
        var cs = styleOf(f);
        var r = rectOf.call(f);
        var num = function (k) {
          return parseFloat(cs.getPropertyValue(k)) || 0;
        };
        var cx = r.left + num('border-left-width') + num('padding-left');
        var cy = r.top + num('border-top-width') + num('padding-top');
        var cw = Math.max(1, f.clientWidth - num('padding-left') - num('padding-right'));
        var ch = Math.max(1, f.clientHeight - num('padding-top') - num('padding-bottom'));
        var area = !!(Area && f instanceof Area);
        var v = f.value;
        var host = null;
        try {
          host = f.closest('dialog[open]') || document.documentElement;
        } catch (x) {
          host = document.documentElement;
        }
        if (!host) {
          return null;
        }
        var m = createEl.call(document, 'jnv-mirror');
        var set = function (k, val) {
          m.style.setProperty(k, val, 'important');
        };
        set('all', 'initial');
        COPY.forEach(function (k) {
          var val = cs.getPropertyValue(k);
          if (val) {
            set(k, val);
          }
        });
        if (!area) {
          set('white-space', 'pre');
        }
        set('display', 'block');
        set('position', 'fixed');
        set('box-sizing', 'content-box');
        set('left', cx + 'px');
        set('top', cy + 'px');
        set('width', cw + 'px');
        set('height', ch + 'px');
        set('margin', '0');
        set('padding', '0');
        set('border', '0');
        set('overflow', 'hidden');
        set('z-index', '2147483647');
        set('pointer-events', 'auto');
        set('visibility', 'visible');
        set('opacity', '0');
        // An empty last line of a text area holds a caret too.
        m.textContent = area && v.charAt(v.length - 1) === '\n' ? v + '​' : v;
        var i = null;
        try {
          appendTo.call(host, m);
          m.scrollLeft = f.scrollLeft;
          m.scrollTop = f.scrollTop;
          var px = Math.min(Math.max(x, cx), cx + cw - 1);
          var py = area ? Math.min(Math.max(y, cy), cy + ch - 1) : cy + 1;
          var hit = crfp.call(document, px, py);
          if (hit && hit.startContainer === m.firstChild) {
            i = hit.startOffset;
          } else if (hit && hit.startContainer === m) {
            i = hit.startOffset > 0 ? v.length : 0;
          }
        } catch (x) {} finally {
          try {
            if (m.parentNode) {
              removeFrom.call(m.parentNode, m);
            }
          } catch (x) {}
        }
        return i === null ? null : Math.min(i, v.length);
      };
      // A later press of the same button counts up from the last one when
      // neither 500 ms nor 5 device pixels apart, as WPE 2.42 counts.
      var far = function (a, e) {
        var d = 5 / (window.devicePixelRatio > 0 ? window.devicePixelRatio : 1);
        return e.timeStamp - a.time > 500 || Math.abs(e.clientX - a.x) > d || Math.abs(e.clientY - a.y) > d;
      };
      // What this section selected during a press: a text field's
      // {f, at: [start, end, direction]}, or the document's {at: [anchor
      // node, offset, focus node, offset]}.
      var made = function (p, f) {
        if (f) {
          p.made = { f: f, at: [f.selectionStart, f.selectionEnd, f.selectionDirection] };
          return;
        }
        var s = sel();
        p.made = s && s.rangeCount ? { f: null, at: [s.anchorNode, s.anchorOffset, s.focusNode, s.focusOffset] } : null;
      };
      // Whether a press at its point lands in the selected range: the press
      // then changes no selection, and its release takes it away.
      var inSelection = function (p) {
        var f = fieldOf(p.path);
        if (f) {
          return f.selectionStart !== f.selectionEnd;
        }
        var s = sel();
        if (!s || s.rangeCount !== 1 || s.isCollapsed) {
          return false;
        }
        var at = caretAt(p.x, p.y);
        try {
          return !!at && s.getRangeAt(0).comparePoint(at[0], at[1]) === 0;
        } catch (x) {
          return false;
        }
      };
      // After a double or triple press: the word or paragraph under it (a
      // second press keeps a range already selected).
      var selectAt = function (p) {
        if (p.e.defaultPrevented) {
          return;
        }
        var f = fieldOf(p.path);
        if (f) {
          var a = f.selectionStart;
          if (p.n === 2 && a !== f.selectionEnd) {
            return;
          }
          var r = p.n === 2 ? wordIn(f.value, a) : paraIn(f, f.value, a);
          setRange(f, r[0], r[1], 'forward');
          made(p, f);
          return;
        }
        var s = sel();
        if (!s || s.rangeCount !== 1 || inShadow(p) || control(p.path)) {
          return;
        }
        var node = s.focusNode;
        var offset = s.focusOffset;
        if (!s.isCollapsed) {
          var at = p.n > 2 && p.inSel ? caretAt(p.x, p.y) : null;
          if (!at) {
            return;
          }
          node = at[0];
          offset = at[1];
        } else if (!placed(s, p.x, p.y)) {
          return;
        }
        try {
          if (p.n === 2) {
            var w = wordAt(s, node, offset);
            if (w) {
              setBE(s, w[0], w[1], w[2], w[3]);
            } else {
              S.collapse.call(s, node, offset);
            }
          } else {
            var q = paraAt(s, node, offset, true);
            setBE(s, q[0], q[1], q[2], q[3]);
          }
          made(p, null);
        } catch (x) {}
      };
      // After a release that took away what this section selected during
      // its press (a press in the selected range): put back.
      var putBack = function (m) {
        var a = m.at;
        if (m.f) {
          if (m.f.isConnected && m.f.selectionStart === m.f.selectionEnd) {
            setRange(m.f, a[0], a[1], a[2]);
          }
          return;
        }
        var s = sel();
        if (s && (s.rangeCount === 0 || s.isCollapsed)) {
          setBE(s, a[0], a[1], a[2], a[3]);
        }
      };
      // At the first move with the button held: whether the press began a
      // selection the drag extends, and from where.
      var decide = function (p) {
        p.state = 2;
        if (!dragSelect || p.e.defaultPrevented) {
          return;
        }
        p.gran = p.n >= 3 ? 3 : p.n;
        var f = fieldOf(p.path);
        if (f) {
          var a = f.selectionStart;
          var b = f.selectionEnd;
          if (p.gran > 1) {
            p.r = [a, b];
          } else if (p.shift) {
            p.base = f.selectionDirection === 'backward' ? b : a;
          } else if (a === b) {
            p.base = a;
          } else {
            // A press in a selection drags it, which WPE has not.
            return;
          }
          p.field = f;
          p.state = 1;
          return;
        }
        var s = sel();
        if (!s || s.rangeCount !== 1 || inShadow(p) || control(p.path)) {
          return;
        }
        if (p.gran > 1) {
          var g = s.getRangeAt(0);
          var at = caretAt(p.x, p.y);
          if (!at || s.isCollapsed || g.comparePoint(at[0], at[1]) !== 0) {
            return;
          }
          p.r = [g.startContainer, g.startOffset, g.endContainer, g.endOffset];
        } else if (!(p.shift ? true : s.isCollapsed) || !placed(s, p.x, p.y)) {
          return;
        }
        p.base = [s.anchorNode, s.anchorOffset];
        p.state = 1;
      };
      // A move with the button held: the selection's end to its point.
      var extendTo = function (p, x, y) {
        var f = p.field;
        if (f) {
          if (!f.isConnected) {
            return;
          }
          var i = fieldIndex(f, x, y);
          if (i === null) {
            return;
          }
          if (p.gran === 1) {
            setRange(f, Math.min(p.base, i), Math.max(p.base, i), i < p.base ? 'backward' : 'forward');
          } else {
            var w = p.gran === 2 ? wordIn(f.value, i) : paraIn(f, f.value, i);
            if (i < p.r[0]) {
              setRange(f, w[0], p.r[1], 'backward');
            } else {
              setRange(f, p.r[0], Math.max(p.r[1], w[1]), 'forward');
            }
          }
          made(p, f);
          return;
        }
        var s = sel();
        var at = caretAt(x, y);
        if (!s || !at) {
          return;
        }
        try {
          if (p.gran === 1) {
            setBE(s, p.base[0], p.base[1], at[0], at[1]);
            made(p, null);
            return;
          }
          var g = createRange.call(document);
          g.setStart(p.r[0], p.r[1]);
          g.setEnd(p.r[2], p.r[3]);
          var before = g.comparePoint(at[0], at[1]) < 0;
          var e = p.gran === 2 ? wordAt(s, at[0], at[1]) : paraAt(s, at[0], at[1], true);
          if (before) {
            setBE(s, p.r[2], p.r[3], e ? e[0] : at[0], e ? e[1] : at[1]);
          } else {
            var end = e ? [e[2], e[3]] : at;
            if (g.comparePoint(end[0], end[1]) < 0 || (end[0] === p.r[2] && end[1] < p.r[3])) {
              end = [p.r[2], p.r[3]];
            }
            setBE(s, p.r[0], p.r[1], end[0], end[1]);
          }
          made(p, null);
        } catch (x) {}
      };
      var on = function (t, f) {
        window.addEventListener(t, function (e) {
          if (e.isTrusted) {
            flush();
            f(e);
          }
        }, true);
      };
      ['pointerdown', 'pointerup', 'pointermove', 'keydown', 'keyup', 'wheel', 'touchstart'].forEach(function (t) {
        on(t, function () {});
      });
      on('mousedown', function (e) {
        var n = e.detail || 1;
        if (clickCount) {
          n = series && series.button === e.button && !far(series, e) ? series.count + 1 : 1;
          series = { time: e.timeStamp, x: e.clientX, y: e.clientY, button: e.button, count: n };
          if (n > 1) {
            own(e, 'detail', n);
          }
        }
        press = null;
        if (e.button !== 0) {
          return;
        }
        var p = { e: e, x: e.clientX, y: e.clientY, n: n, shift: e.shiftKey, path: path(e), state: 0, made: null };
        p.inSel = inSelection(p);
        press = p;
        if (clickCount && n > 1) {
          later(function () {
            selectAt(p);
          });
        }
      });
      on('mousemove', function (e) {
        if (clickCount && series && far(series, e)) {
          series = null;
        }
        var p = press;
        if (!p) {
          return;
        }
        if (!(e.buttons & 1)) {
          press = null;
          return;
        }
        if (p.state === 0) {
          decide(p);
        }
        if (p.state === 1) {
          later(function () {
            if (press === p && !e.defaultPrevented) {
              extendTo(p, e.clientX, e.clientY);
            }
          });
        }
      });
      on('mouseup', function (e) {
        var p = press;
        if (e.button === 0) {
          press = null;
          // A press in the selected range has its release take the selection
          // away (WebKit's release after a press it saw as a drag of the
          // selection): what this section selected comes back after it.
          if (p && p.inSel && p.made) {
            var m = p.made;
            setTo(function () {
              putBack(m);
            }, 0);
          }
        }
        if (clickCount && series && series.count > 1 && series.button === e.button) {
          own(e, 'detail', series.count);
        }
      });
      on('click', function (e) {
        if (!clickCount || !series || series.count < 2 || series.button !== e.button) {
          return;
        }
        own(e, 'detail', series.count);
        if (series.count !== 2 || typeof MouseEv !== 'function') {
          return;
        }
        // WebKit follows the click of a second press with a dblclick.
        var target = path(e)[0];
        var init = {
          bubbles: true, cancelable: true, composed: true, view: window, detail: 2,
          screenX: e.screenX, screenY: e.screenY, clientX: e.clientX, clientY: e.clientY,
          ctrlKey: e.ctrlKey, shiftKey: e.shiftKey, altKey: e.altKey, metaKey: e.metaKey,
          button: e.button, buttons: e.buttons, relatedTarget: null
        };
        later(function () {
          try {
            dispatch.call(target, new MouseEv('dblclick', init));
          } catch (x) {}
        });
      });
    })();
  }

  // The engine's popups, in every frame; after the acknowledgements, so an
  // event a list takes (stopImmediatePropagation) is still acknowledged.
  var lists = popups();
  if (!top) {
    // A frame: the page script lives in the top document only.
    return;
  }
  var stringify = JSON.stringify;
  var raf = window.requestAnimationFrame.bind(window);
  var setT = window.setTimeout.bind(window);
  var clearT = window.clearTimeout.bind(window);
  var styleOf = window.getComputedStyle.bind(window);
  var now = window.performance.now.bind(window.performance);
  var P = Promise;

  function send(m) {
    var s;
    try {
      s = stringify(m);
    } catch (e) {
      return false;
    }
    if (typeof s !== 'string') {
      return false;
    }
    try {
      transport(s);
    } catch (e) {
      return false;
    }
    return true;
  }

  function text(e) {
    try {
      return String(e);
    } catch (x) {
      return 'an error that has no text';
    }
  }

  function frames(n) {
    return new P(function (resolve) {
      function step() {
        if (--n <= 0) {
          resolve();
        } else {
          raf(step);
        }
      }
      raf(step);
    });
  }

  // ----- readiness and measuring -----

  var readyList = [];

  function allReady() {
    var seen = 0;
    function more() {
      if (seen >= readyList.length) {
        return P.resolve();
      }
      var batch = readyList.slice(seen);
      seen = readyList.length;
      return P.allSettled(batch).then(more);
    }
    return more();
  }

  function loaded() {
    if (document.readyState === 'complete') {
      return P.resolve();
    }
    return new P(function (resolve) {
      window.addEventListener('load', function () { resolve(); }, { once: true });
    });
  }

  // The page's fonts, once it is `loaded`: `document.fonts.ready`, or the
  // document laid out (two animation frames on) with no font loading,
  // whichever comes first. WebKit settles `ready` only with the document's
  // load event, which it skips for a page that started a navigation while
  // it loaded (one the engine then refused): that page stays, complete and
  // laid out, and `ready` alone would hold it until its timeout.
  function fontsReady() {
    var f = document.fonts;
    if (!f) {
      return null;
    }
    return P.race([f.ready, frames(2).then(function () { return f.status === 'loaded' ? null : f.ready; })]);
  }

  // A scroll size is a whole number of pixels; the root's own box is
  // fractional. When the two agree within a pixel the fractional one is
  // the content's exact size; otherwise something overflows the root and
  // the scroll size is the content's. A pixel less the layout's own unit
  // (1/64): a box can read a hair above its size (93.0000076 for 93 at a
  // scale of 1.75), and a scroll size of 94 beside it is a box one pixel
  // past the root, which must stay in the frame.
  function exact(scroll, box) {
    return Math.abs(scroll - box) < 1 - 1 / 64 ? box : Math.max(scroll, box);
  }

  // Whether the viewport is w x h CSS px within a pixel (any viewport
  // when one of them is not above 0).
  function viewportIs(w, h) {
    return !(w > 0 && h > 0) || (Math.abs(window.innerWidth - w) < 1 && Math.abs(window.innerHeight - h) < 1);
  }

  // How long the measure read the document's boxes (-1: it did not).
  var walkMs = -1;

  // The content's height under a page zoom. There a scroll size is the
  // engine's rounding of zoomed lengths and can read a CSS pixel above the
  // content (a 93 px block at 1.5 reads 94), which would add a row to the
  // frame; the root's box is exact. So the box is the height when the
  // scroll size says no more. When it does, the boxes of the elements say
  // how far the content goes past the root's (a box placed below it, a
  // child that overflows; each cut where an ancestor clips it), and the
  // scroll size is taken only when it is beyond them by more than its
  // rounding can make it: whatever lies past the root's box stays in the
  // frame.
  function zoomedHeight(de, b, box, zoom) {
    var scroll = Math.max(de.scrollHeight, b ? b.scrollHeight : 0);
    var eps = 1 / 64;
    if (scroll <= box + eps) {
      return box;
    }
    var t0 = now();
    var sy = window.scrollY;
    var past = box;
    var all = document.querySelectorAll('body *');
    for (var i = 0; i < all.length; i++) {
      var bottom = all[i].getBoundingClientRect().bottom + sy;
      if (bottom > box + eps) {
        for (var a = all[i].parentElement; a && a !== de; a = a.parentElement) {
          var cs = styleOf(a);
          if (cs.overflowY !== 'visible' || /paint|strict|content/.test(cs.contain)) {
            bottom = Math.min(bottom, a.getBoundingClientRect().bottom + sy);
          }
        }
        if (bottom > past) {
          past = bottom;
        }
      }
    }
    walkMs = now() - t0;
    var h = Math.max(box, Math.min(scroll, past));
    return scroll - h <= 1 + 1 / zoom + eps ? h : scroll;
  }

  function measure(m, zoom) {
    var de = document.documentElement;
    var b = document.body;
    if (!de) {
      return [0, 0];
    }
    if (m === 'document' || !m) {
      var r = de.getBoundingClientRect();
      var sw = Math.max(de.scrollWidth, b ? b.scrollWidth : 0);
      if (zoom !== 1) {
        return [exact(sw, r.width), zoomedHeight(de, b, r.height, zoom)];
      }
      var sh = Math.max(de.scrollHeight, b ? b.scrollHeight : 0);
      return [exact(sw, r.width), exact(sh, r.height)];
    }
    var el = null;
    try {
      el = document.querySelector(m);
    } catch (e) {}
    var q = (el || de).getBoundingClientRect();
    return [q.right + window.scrollX, q.bottom + window.scrollY];
  }

  // ----- change reporting (live views) -----

  var live = false;
  var marked = false;
  var observer = null;
  // The sync mark of _mark: its own changes are never the page's.
  var markEl = null;

  function markOnly(records) {
    for (var i = 0; i < records.length; i++) {
      var r = records[i];
      if (r.target === markEl) {
        continue;
      }
      if (r.type === 'childList') {
        var nodes = Array.prototype.slice.call(r.addedNodes).concat(Array.prototype.slice.call(r.removedNodes));
        if (nodes.length > 0 && nodes.every(function (n) { return n === markEl; })) {
          continue;
        }
      }
      return false;
    }
    return true;
  }
  var captureEvents = ['load', 'error', 'scroll', 'transitionrun', 'transitionstart', 'transitionend',
    'animationstart', 'animationiteration', 'animationend', 'input', 'change', 'focus', 'blur'];

  function animating() {
    try {
      if (document.getAnimations && document.getAnimations().some(function (a) { return a.playState === 'running'; })) {
        return true;
      }
      var vs = document.getElementsByTagName('video');
      for (var i = 0; i < vs.length; i++) {
        if (!vs[i].paused && !vs[i].ended && vs[i].readyState > 2) {
          return true;
        }
      }
    } catch (e) {}
    return false;
  }

  // At most one {t:"dirty"} per animation frame, and every frame while an
  // animation runs or a video plays.
  function mark() {
    if (!live || marked) {
      return;
    }
    marked = true;
    raf(function () {
      marked = false;
      if (!live) {
        return;
      }
      send({ t: 'dirty' });
      if (animating()) {
        mark();
      }
    });
  }

  function onEvent() {
    mark();
  }
  // A select's option list changes nothing an observer of the document
  // sees (it lives in a closed shadow root).
  lists.notify = mark;

  function setLive(on) {
    on = !!on;
    if (on === live) {
      if (on) {
        mark();
      }
      return;
    }
    live = on;
    if (on) {
      observer = new MutationObserver(function (records) {
        if (!markEl || !markOnly(records)) {
          mark();
        }
      });
      observer.observe(document, { attributes: true, childList: true, subtree: true, characterData: true });
      captureEvents.forEach(function (t) { window.addEventListener(t, onEvent, true); });
      if (document.fonts && document.fonts.addEventListener) {
        document.fonts.addEventListener('loadingdone', onEvent);
      }
      mark();
    } else {
      if (observer) {
        observer.disconnect();
        observer = null;
      }
      captureEvents.forEach(function (t) { window.removeEventListener(t, onEvent, true); });
      if (document.fonts && document.fonts.removeEventListener) {
        document.fonts.removeEventListener('loadingdone', onEvent);
      }
    }
  }

  // Drawing that no observer sees: canvas 2D and WebGL calls, and the
  // page's own animation frame callbacks, mark the page while it is live.
  function wrap(proto, names) {
    if (!proto) {
      return;
    }
    names.forEach(function (n) {
      var f = proto[n];
      if (typeof f !== 'function') {
        return;
      }
      proto[n] = function () {
        if (live) {
          mark();
        }
        return f.apply(this, arguments);
      };
    });
  }
  wrap(window.CanvasRenderingContext2D && CanvasRenderingContext2D.prototype,
    ['fillRect', 'strokeRect', 'clearRect', 'fill', 'stroke', 'fillText', 'strokeText', 'drawImage', 'putImageData']);
  var gl = ['clear', 'drawArrays', 'drawElements', 'drawArraysInstanced', 'drawElementsInstanced', 'drawRangeElements'];
  wrap(window.WebGLRenderingContext && WebGLRenderingContext.prototype, gl);
  wrap(window.WebGL2RenderingContext && WebGL2RenderingContext.prototype, gl);
  window.requestAnimationFrame = function (cb) {
    return raf(function (t) {
      try {
        return cb(t);
      } finally {
        if (live) {
          mark();
        }
      }
    });
  };

  // ----- the API -----

  var api = {};
  function fixed(name, value) {
    Object.defineProperty(api, name, { value: value, writable: false, enumerable: name.charAt(0) !== '_', configurable: false });
  }
  fixed('__jnv', true);
  fixed('post', function (data) {
    return send({ t: 'msg', data: data === undefined ? null : data });
  });
  fixed('ready', function (p) {
    readyList.push(P.resolve(p));
    return p;
  });
  fixed('dirty', function () {
    mark();
  });
  api.onmessage = null;

  // A page measured at another viewport than the one the host expects
  // (the viewport of the render before) has a root at least that tall. So
  // the page is measured at the second animation frame after its work when
  // its viewport is the expected one then (the check costs no frame), and
  // at the page's own timeout when it never comes (timed out, not sized).
  // A page that saw its viewport late is measured two frames after the
  // first frame where it is the expected one: what the page does when its
  // viewport changes (in a resize listener, in a frame it asks for there,
  // in a ResizeObserver, which runs after the frame's callbacks) is in the
  // measure.
  fixed('_settle', function (token, m, timeoutMs, w, h, zoom) {
    var timer = null;
    var expired = false;
    var vframes = 0;
    var work = loaded()
      .then(fontsReady)
      .then(allReady)
      .then(function () { return false; }, function () { return false; });
    var limit = new P(function (resolve) {
      timer = setT(function () {
        expired = true;
        resolve(true);
      }, Math.max(0, +timeoutMs || 0));
    });
    P.race([work, limit]).then(function (late) {
      var n = 0;
      // The frame of the measure once a late viewport came (0: not yet).
      var due = 0;
      return new P(function (resolve) {
        function step() {
          n++;
          if (n >= 2) {
            var sized = viewportIs(w, h);
            var done = sized && (vframes === 0 || (due > 0 && n >= due));
            if (done || expired) {
              resolve([late || !sized, sized]);
              return;
            }
            if (!sized) {
              vframes++;
            } else if (due === 0) {
              due = n + 2;
            }
          }
          raf(step);
        }
        raf(step);
      });
    }).then(function (end) {
      clearT(timer);
      var s = measure(m, zoom);
      // The mark the engine asked for, drawn in the rendering update
      // this animation frame is in, and only in it.
      if (readyMark) {
        var c = readyMark;
        readyMark = null;
        showMark(c, 1);
      }
      send({ t: 'ready', token: token, cw: s[0], ch: s[1], vw: window.innerWidth, vh: window.innerHeight, timed_out: end[0],
        sized: end[1], vframes: vframes, w: w, h: h, walk_ms: walkMs });
    });
  });

  // An engine may apply a resize a frame or two after the host asked for
  // it: wait (at most a second's worth of frames) until the viewport is
  // the one the host expects, then for the paint. The answer says whether
  // it came (the host logs a viewport that stayed another size) and how
  // many frames that took. A w or h below 0 is the viewport as it is now:
  // Chrome asks only once its metrics change applied, whatever its
  // rounding made of the size.
  fixed('_painted', function (token, w, h) {
    var left = 60;
    if (w < 0 || h < 0) {
      w = window.innerWidth;
      h = window.innerHeight;
    }
    function wait() {
      var ok = viewportIs(w, h);
      if (ok || --left <= 0) {
        var m = { t: 'painted', token: token, sized: ok, frames: 60 - left, vw: window.innerWidth, vh: window.innerHeight, w: w, h: h };
        if (paintFrames > 0) {
          frames(paintFrames).then(function () { send(m); });
        } else {
          send(m);
        }
      } else {
        raf(wait);
      }
    }
    wait();
  });

  fixed('_eval', function (token, source) {
    function fail(e) {
      send({ t: 'eval', token: token, ok: false, error: text(e) });
    }
    var p;
    try {
      p = P.resolve((0, eval)(source));
    } catch (e) {
      fail(e);
      return;
    }
    p.then(function (v) {
      var s;
      try {
        s = stringify(v === undefined ? null : v);
      } catch (e) {
        s = undefined;
      }
      if (typeof s !== 'string') {
        send({ t: 'eval', token: token, ok: false, error: 'not serializable' });
        return;
      }
      try {
        transport('{"t":"eval","token":' + stringify(String(token)) + ',"ok":true,"value":' + s + '}');
      } catch (e) {}
    }, fail);
  });

  fixed('_recv', function (data) {
    var f = api.onmessage;
    if (typeof f === 'function') {
      try {
        f.call(api, data);
      } catch (e) {
        if (debug) {
          send({ t: 'console', level: 'error', text: 'jupynvim.onmessage threw: ' + text(e) });
        }
      }
    }
    try {
      window.dispatchEvent(new CustomEvent('jupynvim-message', { detail: data }));
    } catch (e) {}
  });

  fixed('_live', function (on) {
    setLive(on);
  });

  // This frame and every frame below it a script reaches, before the
  // view's focused state goes: no acknowledgement, the engine's own blur
  // gives the window's.
  fixed('_lose', function () {
    (function walk(w) {
      try {
        if (typeof w.__jnvLose === 'function') {
          w.__jnvLose();
        }
      } catch (x) {}
      var n = 0;
      try {
        n = w.frames.length;
      } catch (x) {}
      for (var i = 0; i < n; i++) {
        try {
          walk(w.frames[i]);
        } catch (x) {}
      }
    })(window);
  });

  // This frame and every frame below it a script reaches, then the
  // acknowledgement the engine's input order waits for.
  fixed('_focus', function (on) {
    (function walk(w) {
      try {
        if (typeof w.__jnvFocus === 'function') {
          w.__jnvFocus(!!on, false);
        }
      } catch (x) {}
      var n = 0;
      try {
        n = w.frames.length;
      } catch (x) {}
      for (var i = 0; i < n; i++) {
        try {
          walk(w.frames[i]);
        } catch (x) {}
      }
    })(window);
    try {
      transport(on ? '{"t":"iack","k":"focus"}' : '{"t":"iack","k":"blur"}');
    } catch (x) {}
  });

  // In the top layer where the page has one (a popover: no z-index,
  // overflow or transform of the page covers or moves it), else above
  // everything; appended to the root element, outside the body.
  var MARK_STYLE = 'all: initial; display: none; position: fixed; inset: auto 0 0 auto; margin: 0; padding: 0; border: 0; ' +
    'width: 4px; height: 4px; pointer-events: none; z-index: 2147483647';
  var markSeq = 0;

  function hideMark() {
    markEl.style.display = 'none';
    var open = false;
    try {
      open = markEl.matches(':popover-open');
    } catch (e) {}
    if (markEl.hidePopover && open) {
      markEl.hidePopover();
    }
  }
  // showMark(color, frames): show the mark (hide it for a null color);
  // with frames, it goes again in the animation frame that many frames
  // later. A rendering update runs its animation frames before it draws:
  // called outside one, 2 hides it in the update after the one that draws
  // it; called in an animation frame, 1 does (the frame after it is the
  // sync's).
  function showMark(color, frames) {
    try {
      if (!markEl) {
        markEl = document.createElement('jnv-mark');
        if (typeof HTMLElement.prototype.showPopover === 'function') {
          markEl.setAttribute('popover', 'manual');
        }
        markEl.setAttribute('style', MARK_STYLE);
      }
      var root = document.documentElement;
      if (root && markEl.parentNode !== root) {
        root.appendChild(markEl);
      }
      var seq = ++markSeq;
      if (color) {
        var open = false;
        try {
          open = markEl.matches(':popover-open');
        } catch (e) {}
        markEl.style.background = String(color);
        markEl.style.display = 'block';
        if (markEl.showPopover && !open) {
          markEl.showPopover();
        }
        var left = frames;
        var step = function () {
          if (seq !== markSeq) {
            return;
          }
          if (--left <= 0) {
            hideMark();
          } else {
            raf(step);
          }
        };
        if (left > 0) {
          raf(step);
        }
      } else {
        hideMark();
      }
    } catch (e) {}
  }
  // _mark(color, auto): called outside a rendering update; with auto, the
  // mark goes again in the update after the one that draws it.
  fixed('_mark', function (color, auto) {
    showMark(color, auto ? 2 : 0);
  });

  // On WPE a rendering update starts after the frame complete of the
  // frame drawn before it, which the engine sends once it copied that
  // frame. The first update at the size commits its layout while another
  // frame may still be in flight; the next update can start when that one
  // completes, the second only after the frame of the commit completed.
  // So when the answer comes the engine has that frame. At most ten
  // seconds of frames, then no answer (the engine's sync gives up).
  fixed('_sized', function (w, h, k) {
    var left = 600;
    function check() {
      if (Math.abs(window.innerWidth - w) < 1 && Math.abs(window.innerHeight - h) < 1) {
        frames(2).then(function () { send({ t: 'sized', k: String(k) }); });
      } else if (--left > 0) {
        raf(check);
      }
    }
    raf(check);
  });

  // A resize event in w and in every frame below it that this page can
  // reach (same-origin; any other throws and is passed over): what a frame
  // draws by the ratio draws again once the ratio changed, whatever resize
  // events of its own the engine sends it and when.
  function resizeAll(w) {
    try {
      w.dispatchEvent(new w.Event('resize'));
    } catch (e) {}
    var n = 0;
    try {
      n = w.frames.length;
    } catch (e) {}
    for (var i = 0; i < n; i++) {
      try {
        resizeAll(w.frames[i]);
      } catch (e) {}
    }
  }
  fixed('_scales', function (wheel, ratio) {
    var before = scales[1];
    scales = [+wheel || 1, +ratio || 0];
    if (hasScales && scales[1] !== before) {
      resizeAll(window);
    }
  });
  fixed('__scales', function () {
    return scales;
  });

  var readyMark = null;
  // The mark _settle shows in the frame where it measures (WPE).
  fixed('_markOnReady', function (color) {
    readyMark = color ? String(color) : null;
  });

  Object.defineProperty(window, 'jupynvim', { value: api, writable: false, enumerable: false, configurable: false });

  // ----- console, at debug level only -----

  if (debug) {
    ['log', 'info', 'warn', 'error', 'debug'].forEach(function (level) {
      var orig = console[level];
      console[level] = function () {
        var parts = [];
        for (var i = 0; i < arguments.length; i++) {
          parts.push(text(arguments[i]));
        }
        send({ t: 'console', level: level, text: parts.join(' ').slice(0, 4096) });
        if (typeof orig === 'function') {
          return orig.apply(console, arguments);
        }
      };
    });
    window.addEventListener('error', function (e) {
      send({ t: 'console', level: 'error', text: ('uncaught: ' + text(e.message) + ' at ' + text(e.filename) + ':' + e.lineno).slice(0, 4096) });
    });
  }

  // ----- the engine's popups: a select's options drawn in the page, no
  // context menu -----

  // An engine shows a select's options and its context menu in native
  // popups outside the page, which an offscreen view's frames never hold:
  // on macOS they would open on the user's screen, and a context menu the
  // Linux WebKits are told not to show leaves them holding the mouse as if
  // it were up (the right button's mouseup never comes; on WPE neither
  // does the next press). So in every frame, before the page's own
  // listeners run, the engine's own context menu is cancelled (the page's
  // contextmenu event goes on, and the page sees it as it left it), and so
  // are the press and the keys that open a select's popup; the options are
  // drawn in the page instead, where the frames show them, as a browser
  // shows its list: under the select (over it when the view has no room
  // above or below, its current option on the select, as a popup menu puts
  // its current item over its button), the current option marked, the
  // option under the pointer marked as it moves. A click, Enter or Space
  // picks one (input and change fire, as for a pick from the browser's
  // list); the release of the press that opened the list picks only once
  // the pointer went to another option or the press was held (so a click
  // leaves the list open, and a press dragged onto an option picks it).
  // Escape, Tab, a press elsewhere, a wheel outside the list or a scroll
  // closes it; a resize places it again. While it is open the page gets no
  // pointer, wheel or key event, as under a native popup. The page still
  // sees the press or key that opens it, with
  // defaultPrevented as it left it, and one that cancels it keeps the list
  // closed, as it keeps a popup closed. A list box (multiple, size above 1),
  // a disabled select and one the page draws itself (appearance:
  // base-select) are left alone, as are events the page makes. Returns
  // { notify }: the top frame sets notify to report each change of the list
  // (a live view's next frame).
  function popups() {
    var self = { notify: function () {} };
    var doc = document;
    var later = window.setTimeout.bind(window);
    var styleOf = window.getComputedStyle.bind(window);
    var mac = /^Mac/.test(String(navigator.platform || ''));
    var XHTML = 'http://www.w3.org/1999/xhtml';
    // The open list: { sel, host, list, rows, hi, typed, at, obs, from,
    // press }; press: the press that opened it, until its release:
    // { opt (the option under it), t (its timeStamp), shown, moved }.
    var cur = null;
    // An opening press or key still being dispatched: { e, sel, how, mine }.
    var pending = null;
    // The rest of a press the list took: its release, click and menu.
    var eat = null;
    var HOST = ['all:initial', 'position:fixed', 'inset:auto', 'margin:0', 'padding:0', 'border:0', 'background:transparent',
      'overflow:visible', 'width:auto', 'height:auto', 'max-width:none', 'max-height:none', 'display:block',
      'z-index:2147483647', 'pointer-events:auto', 'transform:none', 'opacity:1', 'filter:none'];
    // How long the press that opened the list is held before its release
    // picks the option under it where the pointer did not go to another
    // (GTK's menus wait as long).
    var HOLD_MS = 500;
    var perf = window.performance;
    var clock = perf && typeof perf.now === 'function' ? perf.now.bind(perf) : Date.now;
    var LIGHT = { bg: '#ffffff', fg: '#000000', line: '#a3a3a3', off: '#8c8c8c', hbg: '#1967d2', hfg: '#ffffff' };
    var DARK = { bg: '#2b2b2b', fg: '#f2f2f2', line: '#5c5c5c', off: '#8f8f8f', hbg: '#2f6fd9', hfg: '#ffffff' };

    function isList(s) {
      if (!s || s.nodeType !== 1 || s.localName !== 'select' || s.namespaceURI !== XHTML) {
        return false;
      }
      try {
        if (s.multiple || s.size > 1 || s.matches(':disabled')) {
          return false;
        }
        return styleOf(s).getPropertyValue('appearance') !== 'base-select';
      } catch (x) {
        return false;
      }
    }

    function first(e) {
      var p = e.composedPath ? e.composedPath() : null;
      return p && p.length ? p[0] : e.target;
    }

    // Cancels the engine's default (its popup) and gives the page its own
    // view of the event: defaultPrevented and returnValue tell only what
    // the page did.
    function claim(e) {
      var mine = { prevented: false };
      e.preventDefault();
      try {
        Object.defineProperty(e, 'defaultPrevented', { configurable: true, get: function () { return mine.prevented; } });
        Object.defineProperty(e, 'returnValue', {
          configurable: true,
          get: function () { return !mine.prevented; },
          set: function (v) { if (v === false && e.cancelable) { mine.prevented = true; } }
        });
        Object.defineProperty(e, 'preventDefault', {
          configurable: true,
          writable: true,
          value: function () { if (e.cancelable) { mine.prevented = true; } }
        });
      } catch (x) {}
      return mine;
    }

    function opening(e, sel, how) {
      var p = { e: e, sel: sel, how: how, mine: claim(e) };
      pending = p;
      // Once the event is dispatched: in the window's bubbling listener, or
      // at the next task when the page stopped it before the window. A
      // listener of the window's own that cancels it after the list opened
      // closes it again there.
      later(function () {
        settle(p);
        if (cur && cur.from === p && p.mine.prevented) {
          close();
        }
      }, 0);
    }

    function settle(p) {
      if (pending !== p) {
        return;
      }
      pending = null;
      if (p.mine.prevented || !p.sel.isConnected || !isList(p.sel)) {
        return;
      }
      if (p.how === 'mouse') {
        // The press the engine would have focused it with.
        try {
          p.sel.focus({ preventScroll: true });
        } catch (x) {}
      }
      open(p.sel, p);
    }

    function rowsOf(sel) {
      var rows = [];
      function add(o, group) {
        if (!o.hidden) {
          rows.push({ opt: o, text: o.label, off: o.disabled || !!(group && group.disabled), group: !!group });
        }
      }
      var kids = sel.children;
      for (var i = 0; i < kids.length; i++) {
        var k = kids[i];
        if (k.localName === 'option') {
          add(k, null);
        } else if (k.localName === 'optgroup' && !k.hidden) {
          rows.push({ head: true, text: k.label, off: true });
          for (var j = 0; j < k.children.length; j++) {
            if (k.children[j].localName === 'option') {
              add(k.children[j], k);
            }
          }
        }
      }
      return rows;
    }

    function css(el, decls) {
      for (var i = 0; i < decls.length; i++) {
        var d = decls[i];
        var c = d.indexOf(':');
        el.style.setProperty(d.slice(0, c), d.slice(c + 1), 'important');
      }
    }

    function paint(c, i) {
      var r = c.rows[i];
      var on = i === c.hi;
      r.el.style.setProperty('background', on ? c.pal.hbg : 'transparent', 'important');
      r.el.style.setProperty('color', on ? c.pal.hfg : r.off && !r.head ? c.pal.off : c.pal.fg, 'important');
    }

    function into(c, i, center) {
      var el = c.rows[i].el;
      var l = c.list;
      var t = el.offsetTop;
      var b = t + el.offsetHeight;
      if (center) {
        l.scrollTop = Math.max(0, t - (l.clientHeight - el.offsetHeight) / 2);
      } else if (t < l.scrollTop) {
        l.scrollTop = t;
      } else if (b > l.scrollTop + l.clientHeight) {
        l.scrollTop = b - l.clientHeight;
      }
    }

    function hilite(c, i, scroll) {
      if (i === c.hi || i < 0 || i >= c.rows.length || c.rows[i].off) {
        return;
      }
      var was = c.hi;
      c.hi = i;
      if (was >= 0) {
        paint(c, was);
      }
      paint(c, i);
      if (scroll) {
        into(c, i, false);
      }
      self.notify();
    }

    // The next row that can be picked, `step` rows on from `from` (the
    // last one there is when none is that far).
    function step(c, from, n) {
      var dir = n < 0 ? -1 : 1;
      var best = from;
      var left = Math.abs(n);
      for (var i = from + dir; i >= 0 && i < c.rows.length && left > 0; i += dir) {
        if (!c.rows[i].off) {
          best = i;
          left--;
        }
      }
      return best;
    }

    // Where the list goes: under the select when it fits there, else on the
    // side with more room; over the select, inside the view, when neither
    // side holds three rows, with row `at` on the select (the list scrolled
    // where the view cuts it), unless that leaves fewer than three of its
    // rows in the view: then it moves only as far as it must to show three.
    function place(c, at) {
      var list = c.list;
      var rows = c.rows;
      var cs = styleOf(c.sel);
      var box = c.sel.getBoundingClientRect();
      list.style.setProperty('min-width', Math.max(0, box.width) + 'px', 'important');
      list.style.setProperty('max-height', 'none', 'important');
      list.style.setProperty('max-width', 'none', 'important');
      var vw = window.innerWidth;
      var vh = window.innerHeight;
      var full = list.offsetHeight;
      var h = full;
      var rowH = 0;
      for (var i = 0; i < rows.length && !rowH; i++) {
        rowH = rows[i].el.offsetHeight;
      }
      var below = vh - box.bottom;
      var above = box.top;
      var down = h <= below || below >= above;
      var room = Math.max(0, down ? below : above);
      var over = room < Math.min(h, 3 * rowH + 10);
      var top;
      // The list's top as if it were not cut (over the select).
      var top0 = 0;
      if (over) {
        var el = at >= 0 ? rows[at].el : null;
        var need = Math.min(full, 3 * rowH + 10, vh);
        top0 = el ? box.top + (box.height - el.offsetHeight) / 2 - list.clientTop - el.offsetTop : box.top;
        top0 = Math.min(top0, vh - need);
        top0 = Math.max(top0, need - full);
        top = Math.max(0, top0);
        h = Math.min(vh, top0 + full) - top;
      } else {
        h = Math.min(h, room);
        top = down ? box.bottom : box.top - h;
      }
      list.style.setProperty('max-height', h + 'px', 'important');
      list.style.setProperty('max-width', vw + 'px', 'important');
      var w = list.offsetWidth;
      var left = cs.direction === 'rtl' ? box.right - w : box.left;
      left = Math.max(0, Math.min(left, vw - w));
      if (over) {
        list.scrollTop = top - top0;
      }
      css(c.host, ['left:' + left + 'px', 'top:' + top + 'px', 'visibility:visible']);
      if (!over && at >= 0) {
        into(c, at, true);
      }
    }

    function open(sel, from, press) {
      close();
      var rows = rowsOf(sel);
      if (!rows.some(function (r) { return !r.head; })) {
        return;
      }
      var cs = styleOf(sel);
      var scheme = String(cs.getPropertyValue('color-scheme') || '');
      var dark = /dark/.test(scheme) && (!/light/.test(scheme) || (window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches));
      var pal = dark ? DARK : LIGHT;
      // Rows of whole pixels, as a browser's list has.
      var lh = Math.max(1, Math.round((parseFloat(cs.fontSize) || 13) * 1.2));
      var host = doc.createElement('jnv-options');
      var root = host.attachShadow({ mode: 'closed' });
      var list = doc.createElement('div');
      css(list, ['all:initial', 'display:block', 'position:relative', 'box-sizing:border-box', 'overflow-x:hidden', 'overflow-y:auto',
        'margin:0', 'padding:4px 0', 'border:1px solid ' + pal.line, 'border-radius:4px', 'background:' + pal.bg, 'color:' + pal.fg,
        'box-shadow:0 2px 8px rgba(0,0,0,0.3)', 'cursor:default', 'user-select:none', '-webkit-user-select:none',
        'font-family:' + cs.fontFamily, 'font-size:' + cs.fontSize, 'font-weight:' + cs.fontWeight, 'font-style:' + cs.fontStyle,
        'line-height:' + lh + 'px', 'direction:' + cs.direction, 'text-align:start', 'white-space:pre']);
      list.setAttribute('role', 'listbox');
      var c = { sel: sel, host: host, list: list, rows: rows, hi: -1, typed: '', at: 0, pal: pal, from: from, obs: null, press: null };
      for (var i = 0; i < rows.length; i++) {
        var el = doc.createElement('div');
        var r = rows[i];
        css(el, ['all:initial', 'display:block', 'box-sizing:border-box', 'padding-block:1px', 'padding-inline:' + (r.group ? '22px' : '10px') + ' 10px',
          'white-space:pre', 'overflow:hidden', 'text-overflow:ellipsis', 'font:inherit', 'line-height:inherit',
          'font-weight:' + (r.head ? 'bold' : 'inherit'), 'cursor:default']);
        el.textContent = r.text || '\u00a0';
        r.el = el;
        list.appendChild(el);
      }
      root.appendChild(list);
      css(host, HOST.concat(['left:0px', 'top:0px', 'visibility:hidden']));
      if (typeof host.showPopover === 'function') {
        host.setAttribute('popover', 'manual');
      }
      var dlg = sel.closest ? sel.closest('dialog') : null;
      var parent = dlg && dlg.open ? dlg : doc.documentElement;
      if (!parent) {
        return;
      }
      parent.appendChild(host);
      try {
        if (host.showPopover) {
          host.showPopover();
        }
      } catch (x) {}
      cur = c;
      for (i = 0; i < rows.length; i++) {
        paint(c, i);
      }
      var at = -1;
      for (i = 0; i < rows.length; i++) {
        if (rows[i].opt && rows[i].opt.selected && !rows[i].off) {
          at = i;
        }
      }
      if (at < 0) {
        at = step(c, -1, 1);
      }
      if (at >= 0 && rows[at].off) {
        at = -1;
      }
      if (at >= 0) {
        hilite(c, at, false);
      }
      place(c, at);
      if (press !== undefined) {
        c.press = press;
      } else if (from && from.how === 'mouse') {
        var e0 = from.e;
        var r0 = rowAt(c, e0.clientX, e0.clientY);
        c.press = { opt: r0 >= 0 ? rows[r0].opt || null : null, t: e0.timeStamp, shown: clock(), moved: false };
      }
      try {
        c.obs = new MutationObserver(function () {
          if (cur !== c) {
            return;
          }
          if (!sel.isConnected || !isList(sel)) {
            close();
            return;
          }
          var keep = c.hi >= 0 ? c.rows[c.hi].opt : null;
          open(sel, c.from, c.press);
          if (cur && keep) {
            for (var k = 0; k < cur.rows.length; k++) {
              if (cur.rows[k].opt === keep) {
                hilite(cur, k, true);
              }
            }
          }
        });
        c.obs.observe(sel, { childList: true, subtree: true, attributes: true, characterData: true });
      } catch (x) {}
      self.notify();
    }

    function close() {
      var c = cur;
      if (!c) {
        return;
      }
      cur = null;
      if (c.obs) {
        c.obs.disconnect();
      }
      try {
        if (c.host.hidePopover && c.host.matches(':popover-open')) {
          c.host.hidePopover();
        }
      } catch (x) {}
      if (c.host.parentNode) {
        c.host.parentNode.removeChild(c.host);
      }
      self.notify();
    }

    function pick(i) {
      var c = cur;
      close();
      var r = c && c.rows[i];
      if (!r || r.off || !r.opt) {
        return;
      }
      var s = c.sel;
      try {
        s.focus({ preventScroll: true });
      } catch (x) {}
      if (s.options[r.opt.index] === r.opt && s.selectedIndex !== r.opt.index) {
        s.selectedIndex = r.opt.index;
        s.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
        s.dispatchEvent(new Event('change', { bubbles: true }));
      }
    }

    function rowAt(c, x, y) {
      for (var i = 0; i < c.rows.length; i++) {
        var b = c.rows[i].el.getBoundingClientRect();
        if (x >= b.left && x < b.right && y >= b.top && y < b.bottom) {
          return i;
        }
      }
      return -1;
    }

    function inside(c, e) {
      var b = c.list.getBoundingClientRect();
      return e.clientX >= b.left && e.clientX < b.right && e.clientY >= b.top && e.clientY < b.bottom;
    }

    function stop(e) {
      e.stopImmediatePropagation();
      // (A cancelled pointerdown would cancel the mouse events after it.)
      if (e.cancelable && e.type.indexOf('pointer') !== 0) {
        e.preventDefault();
      }
    }

    var CLICKS = { click: 1, dblclick: 1, auxclick: 1 };
    var UPS = { mouseup: 1, pointerup: 1 };

    function onMouse(e) {
      if (!e.isTrusted) {
        return;
      }
      var t = e.type;
      var down = t === 'mousedown' || t === 'pointerdown';
      var c = cur;
      if (!c) {
        if (eat && t === 'mousedown' && eat.down) {
          // The press that closed the list (its pointerdown came first).
          eat.down = false;
          stop(e);
        } else if (down) {
          eat = null;
          if (t === 'mousedown' && e.button === 0) {
            var s = first(e);
            if (isList(s)) {
              opening(e, s, 'mouse');
            }
          }
        } else if (eat && ((UPS[t] && eat.up) || (CLICKS[t] && eat.click) || (t === 'contextmenu' && eat.menu))) {
          if (CLICKS[t]) {
            eat.click = false;
          }
          stop(e);
        } else if (t === 'contextmenu') {
          // No engine menu; the page's own listeners still get the event.
          claim(e);
        }
        return;
      }
      var inList = inside(c, e);
      if (down) {
        // A new press: the one that opened the list was released.
        c.press = null;
        if (!inList) {
          // A press elsewhere (the select itself included) only closes it.
          close();
          eat = { down: t === 'pointerdown', up: true, click: true, menu: true };
        }
      } else if (t === 'mousemove' || t === 'pointermove') {
        if (inList) {
          var at = rowAt(c, e.clientX, e.clientY);
          if (at >= 0) {
            hilite(c, at, false);
            if (c.press && c.rows[at].opt !== c.press.opt) {
              c.press.moved = true;
            }
          }
        }
      } else if (t === 'mouseup' && e.button === 0) {
        var p = c.press;
        c.press = null;
        var r = inList ? rowAt(c, e.clientX, e.clientY) : -1;
        // The opening press's release picks only where the pointer went to
        // another option or the press was held: a click leaves the list
        // open, as a popup stays open after the click that opened it.
        if (r >= 0 && !c.rows[r].off && (!p || p.moved || c.rows[r].opt !== p.opt || held(p, e))) {
          pick(r);
          eat = { down: false, up: false, click: true, menu: false };
        }
      }
      stop(e);
    }

    // Whether the press `p` was held: its release `e` came HOLD_MS after
    // it by the events' own times and after the list showed (an engine
    // that stamps an event as it hands it to the page counts the time the
    // list took to build; the page's clock does not).
    function held(p, e) {
      var since = clock() - p.shown;
      var a = e.timeStamp - p.t;
      return Math.min(a >= 0 && a < 864e5 ? a : since, since) >= HOLD_MS;
    }

    function onWheel(e) {
      // Over the list it scrolls the list; elsewhere it closes the list
      // and goes to the page.
      if (cur && e.isTrusted) {
        if (inside(cur, e)) {
          e.stopImmediatePropagation();
        } else {
          close();
        }
      }
    }

    function opens(e) {
      if (e.ctrlKey || e.metaKey) {
        return false;
      }
      var k = e.key;
      if (k === ' ' || k === 'Spacebar') {
        return !e.altKey;
      }
      if (k === 'F4') {
        return !e.altKey;
      }
      if (k === 'ArrowDown' || k === 'ArrowUp' || k === 'Down' || k === 'Up') {
        return e.altKey || mac;
      }
      if (k === 'Enter') {
        return !mac && !e.altKey;
      }
      return false;
    }

    function onKey(e) {
      if (!e.isTrusted) {
        return;
      }
      var c = cur;
      if (!c) {
        if (eat && eat.key && e.type !== 'keydown') {
          if (e.type === 'keyup' && e.code === eat.key) {
            eat = null;
          }
          stop(e);
          return;
        }
        if (e.type === 'keydown') {
          eat = null;
          if (opens(e)) {
            var s = first(e);
            if (isList(s)) {
              opening(e, s, 'key');
            }
          }
        }
        return;
      }
      if (e.type !== 'keydown') {
        stop(e);
        return;
      }
      var k = e.key;
      var page = Math.max(1, Math.floor(c.list.clientHeight / Math.max(1, c.rows[0].el.offsetHeight)) - 1);
      if (k === 'Tab') {
        // It closes the list and moves the focus, as from a popup.
        close();
        return;
      }
      if (k === 'ArrowDown' || k === 'Down') {
        if (e.altKey) {
          pick(c.hi);
        } else {
          hilite(c, step(c, c.hi, 1), true);
        }
      } else if (k === 'ArrowUp' || k === 'Up') {
        if (e.altKey) {
          pick(c.hi);
        } else {
          hilite(c, step(c, c.hi, -1), true);
        }
      } else if (k === 'PageDown') {
        hilite(c, step(c, c.hi, page), true);
      } else if (k === 'PageUp') {
        hilite(c, step(c, c.hi, -page), true);
      } else if (k === 'Home') {
        hilite(c, step(c, -1, 1), true);
      } else if (k === 'End') {
        hilite(c, step(c, c.rows.length, -1), true);
      } else if (k === 'Enter' || k === ' ' || k === 'Spacebar' || k === 'F4') {
        pick(c.hi);
      } else if (k === 'Escape' || k === 'Esc') {
        close();
      } else if (k && k.length === 1 && !e.ctrlKey && !e.metaKey && !e.altKey) {
        // Type to find: the next option whose label starts with what was
        // typed in the last second.
        var t = Date.now();
        c.typed = (t - c.at < 1000 ? c.typed : '') + k.toLowerCase();
        c.at = t;
        var n = c.rows.length;
        var from = c.typed.length === 1 ? c.hi + 1 : c.hi;
        for (var i = 0; i < n; i++) {
          var j = ((from + i) % n + n) % n;
          var r = c.rows[j];
          if (!r.off && String(r.text).toLowerCase().indexOf(c.typed) === 0) {
            hilite(c, j, true);
            break;
          }
        }
      }
      if (!cur) {
        eat = { key: e.code };
      }
      stop(e);
    }

    function onBubble(e) {
      if (pending && pending.e === e) {
        settle(pending);
      }
    }

    function onScroll(e) {
      if (cur && first(e) !== cur.host) {
        close();
      }
    }

    try {
      ['mousedown', 'mouseup', 'click', 'dblclick', 'auxclick', 'contextmenu', 'mousemove', 'mouseover', 'mouseout',
        'mouseenter', 'mouseleave', 'pointerdown', 'pointerup', 'pointermove', 'pointerover', 'pointerout', 'pointerenter',
        'pointerleave', 'pointercancel'].forEach(function (t) {
        window.addEventListener(t, onMouse, true);
      });
      ['keydown', 'keypress', 'keyup'].forEach(function (t) {
        window.addEventListener(t, onKey, true);
      });
      window.addEventListener('mousedown', onBubble, false);
      window.addEventListener('keydown', onBubble, false);
      window.addEventListener('wheel', onWheel, { capture: true, passive: true });
      window.addEventListener('scroll', onScroll, true);
      // A resize (a view grown to give the list room, a new scale) places
      // it again, its marked option on the select where it goes over it.
      window.addEventListener('resize', function () {
        if (cur) {
          place(cur, cur.hi);
        }
      }, true);
      window.addEventListener('blur', function (e) {
        if (e.target === window) {
          close();
        }
      }, true);
      // A page that asks for the picker gets this list (the engine's own
      // would be a popup); what the list does not cover goes to the
      // engine, which also says why it shows none (no user activation).
      var proto = window.HTMLSelectElement && window.HTMLSelectElement.prototype;
      var native = proto && proto.showPicker;
      if (typeof native === 'function') {
        Object.defineProperty(proto, 'showPicker', {
          configurable: true,
          writable: true,
          value: function showPicker() {
            var ua = navigator.userActivation;
            if (!isList(this) || !this.isConnected || (ua && !ua.isActive)) {
              return native.apply(this, arguments);
            }
            open(this, null);
          }
        });
      }
    } catch (x) {}
    return self;
  }
})();
