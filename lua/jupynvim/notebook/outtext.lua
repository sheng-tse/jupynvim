-- Output text: the rows a notebook output shows, with their colors.
--
-- The text of a stream, a result or an error goes in, rows come out: escape
-- sequences are removed, carriage returns resolved, and the SGR sequences
-- (colors, bold, ...) become spans over the row's bytes. Two builders make
-- the same rows:
--
--   * libjupynvim's (ABI 1.2): one linear scan in Rust on a worker thread of
--     the library's pool. Kind 1536 builds every row; kind 1537 builds only
--     the rows a capped output shows (the first `head` rows and the last
--     `tail` rows) and carries the colors through the hidden rows exactly.
--     The doc it answers with is read in place through the FFI, only the rows
--     that show turn into Lua strings. It also gives the spans. Nothing here
--     ever calls the library on the UI thread, and a first use only starts
--     loading it away from the UI thread.
--   * the Lua builder below, with no spans: the rows of the row rule and the
--     escape grammar of core/native/src/outtext/mod.rs and scan.rs, written
--     out branch by branch, lazy per row. It answers while the library is not
--     loaded, while a job is still running and when a job failed.
--
-- The rows are byte for byte the same either way: a buffer holds output rows
-- as real lines, and Neovim refuses an undo file whose text hash differs, so
-- the text an output shows must never depend on whether the library is
-- loaded or a job has finished. tests/spec/outputs/outtext_spec.lua holds the two equal on
-- a corpus of real and hand written outputs and on random input.
--
-- The row rule. The text splits at every "\n" into pieces, one row each (n
-- line feeds give n + 1 rows). Inside a piece, an escape sequence is removed
-- (an SGR one also sets the style of the text after it, and the style
-- carries over from one piece to the next). A "\r" marks the row's content as
-- overwritable: the first visible byte after it starts the row over. A "\r"
-- with nothing visible after it overwrites nothing, so "abc\r" is "abc",
-- "abc\rX" is "X" and "\rabc" is "abc". A visible byte is any byte that is
-- no control and not part of an escape sequence: the tab and bytes of 0x80 and
-- up are text. A "\b" takes the character before it off the row, a whole UTF-8
-- character ("abc\b" is "ab", "-\b \bdone" is "done"), with nothing to take at
-- the row start or right after a "\r" ("abc\r\b" is "abc"). The other C0
-- controls but the tab, and DEL, are removed. An erase empties the row where the
-- cursor is known to take all of it: after a "\r" an erase to the end of the row or of
-- the row itself ("abc\r ESC [ K" is empty), and before a "\r", with no visible
-- byte between, an erase of the row or to the cursor ("abc ESC [ 2 K \r" is
-- empty). Elsewhere it is removed with no effect ("abc ESC [ 2 K def" is
-- "abcdef": the rule has no columns).
--
-- Records. An output keeps one record per (slot, kind of build) in a weak
-- table keyed by the output itself:
--
--   local rec = OT.get(o, slot, text, head, tail)   -- slot: "s", "r", "m", "t"
--   rec:n()        the number of rows (pieces) of the text
--   rec:last()     the last row with a visible byte (0 for none)
--   rec:has(i)     false only for a row a window record hides (between its
--                  head and its tail); true for every other i
--   rec:row(i)     row i (1-based), nil out of range. From the arrived doc,
--                  else from the Lua builder. A hidden row is read from the
--                  Lua builder (counted in _stats.hidden_reads).
--   rec:spans(i)   nil, or a list of { start, stop, groups } for row i (byte
--                  columns of the row, 0-based, stop exclusive), from the
--                  arrived doc only
--   rec.doc        nil while the job is pending, false when it failed or its
--                  doc was refused, else the wrapped doc
--
-- head nil asks for every row (kind 1536); a number asks for the window: the
-- first head rows and the last tail rows, with the region rule below. The
-- record is the same for the same output, slot, text, head and tail (text
-- compared with ==, which is a pointer comparison for strings). A new text, or
-- a new head or tail, replaces the record: at most one full and one window
-- record stay per output and slot. Records are collected with their output.
--
-- Everything that builds is an asynchronous pool job: priority visible, raw
-- result, inline completion (OT.await finishes it), the text anchored until
-- the job is dispatched, a window job's 24-byte request (which points at the
-- text) held by the record until the library has copied it. The doc is read
-- in place and freed by the collector with the record. A text of OT.AWAIT_MIN bytes or more whose job is pending
-- waits up to OT.AWAIT_LARGE_MS for it before it is read (the Lua builder's
-- walk of a text that long costs more than the job); smaller texts never wait.
--
-- Stream outputs and stores. A stream output grows by appends, and a frame that
-- shows it must not read its whole text: libjupynvim (ABI 1.3) keeps the text of
-- a stream in a growing store (jnv_text, kind 1538) that a job reads in place,
-- extending what it learned from the bytes it read before (the carry of the
-- colors, the line count), so a window over a 50 MB stream after an append costs
-- the append, the rows that show and a bounded part of the rest.
--
--   OT.append(o, chunk)           the stream output o grows by chunk: its text and, when
--                                 it has one, its store (a text with no store stays a
--                                 string and grows by concatenation as before)
--   OT.get_stream(o, head, tail)  the record of the stream output o, with the API of
--                                 OT.get (n, last, has, row, spans), from kind 1538. The
--                                 store is made at the first request: borrowed from a
--                                 string text (nothing is copied), or, for a list of
--                                 chunks, the chunks joined once into one string that
--                                 o.text = { s } keeps. It is freed by the collector and
--                                 anchored by every job submitted over it. A record is
--                                 keyed by the store, the length and the window: an
--                                 append makes a new record, the old one still holds its
--                                 length. Without the library (or without kind 1538) it is
--                                 OT.get(o, "s", the joined text, head, tail).
--   OT.last_byte(o)               the last byte of the text, nil for none
--   OT.stream_shows_text(o)       does a row of the text hold more than spaces and tabs
--                                 (not is_blank of the text), from the arrived record's
--                                 last row when it can say, else from a scan
--   OT.text_key(o)                a value that changes with the text, in constant time
--   OT.text_of(o)                 the joined text (reads all of it: copy, yank, a text
--                                 with no library)
--
-- A store holds exactly what o.text holds. Each change of o.text goes through OT.append;
-- a text replaced from outside (another string, a list that grew) is noticed by the
-- check every request makes (the text's identity and, for a list, its length) and the
-- store is made again from the new text.
--
-- groups is what lua/jupynvim/notebook/ansi.lua makes of a style (a list of
-- highlight group names). One groups value is shared by all spans of one style
-- in a doc: do not change it.
--
-- The region rule (core/native/src/outtext/window.rs region, kept equal): for
-- a text of n rows whose last row with a visible byte is k, h = min(head, n);
-- tail 0 or k <= h gives (h, 0); otherwise t0 = max(h + 1, k - tail + 1), and
-- t0 == h + 1 gives (k, 0) (head and tail touch: nothing is hidden), else
-- (h, t0). Rows 1..head_rows and, when tail_first > 0, tail_first..k are
-- built; the rows between are hidden; rows after k are empty.

-- jupynvim.native is required on first use, not when this file loads: the notebook
-- module requires this one, and setup() must leave the library module unloaded
-- (the library loads when something asks for an output's rows).
local native = setmetatable({}, {
  __index = function(t, k)
    local real = require("jupynvim.native")
    setmetatable(t, { __index = real })
    return real[k]
  end,
})

local has_ffi, ffi = pcall(require, "ffi")
if not has_ffi then ffi = nil end

local find, sub, byte, match = string.find, string.sub, string.byte, string.match
local concat = table.concat
local floor, min, max = math.floor, math.min, math.max

local M = {}

M.KIND = 1536
M.KIND_WINDOW = 1537
M.KIND_STORE = 1538
-- Tests: the kind numbers the library is asked for (anything it does not
-- know makes the job fail, which must fall back).
M._kind = 1536
M._kind_window = 1537
M._kind_store = 1538
-- A text this long (bytes) with its job pending waits for the doc, for at
-- most AWAIT_LARGE_MS, before it is read.
M.AWAIT_MIN = 65536
M.AWAIT_LARGE_MS = 100

-- Tests and the health check read these. styles: how many styles were turned
-- into groups (a doc does it once per style that a span uses, never for a
-- style only an overwritten run used).
M._stats = { submits = 0, arrivals = 0, failures = 0, broken = 0, fallback_docs = 0, hidden_reads = 0, styles = 0, stores = 0 }
local stats = M._stats

-- ── state ────────────────────────────────────────────────────────────────

local S = {
  armed = false,    -- a load is waited for, or the library is ready
  settled = false,  -- the last wait ended (ready or not)
  ready = false,    -- the library can build outputs
  window = false,   -- and the window kind (1537) with its 24-byte request
  store = false,    -- and the store kind (1538, ABI 1.3) with its 24-byte request and jnv_text_*
  gen = 0,          -- goes up each time the library builder becomes usable
  on_ready = {},
  on_doc = {},
  doc_scheduled = false,
}
local forced = nil -- nil, "fallback" (no library), "nowindow" (full docs only) or "nostore" (no stores)

local function dbg(msg)
  pcall(function() require("jupynvim.log").debug("outtext: " .. msg) end)
end

--- Does the loaded library build this kind? (Tests replace it to stand in
--- for a library without the window kind.)
function M._kind_supported(kind)
  return tonumber(native.lib().jnv_kind_supported(kind)) == 1
end

--- The size of the window request as the FFI declares it; the library reads
--- 24 bytes. (Tests replace it.)
function M._req_size()
  return ffi.sizeof("jnv_outtext_req")
end

--- The size of the store window request (kind 1538), also 24 bytes. (Tests replace it.)
function M._store_req_size()
  return ffi.sizeof("jnv_outtext_store_req")
end

-- The library has loaded (ok) or not. It builds outputs with kind 1536, and
-- window records use kind 1537 only when that kind is built and the request
-- is the 24 bytes the library reads; otherwise they ask for full docs.
local function on_loaded(ok)
  if ok then
    local okc, full, window, store = pcall(function()
      local f = native.has_abi(2) and M._kind_supported(M.KIND)
      local w = f and M._kind_supported(M.KIND_WINDOW) and M._req_size() == 24
      local s = w and native.has_abi(3) and M._kind_supported(M.KIND_STORE) and M._store_req_size() == 24
      if s then
        local lib = native.lib()
        local _ = lib.jnv_text_new, lib.jnv_text_append, lib.jnv_text_len, lib.jnv_text_free -- a missing symbol raises
      end
      return f, w, s
    end)
    if okc and full then
      S.ready = true
      S.window = window == true
      S.store = store == true
      S.gen = S.gen + 1
      local n = #S.on_ready
      for i = 1, n do
        local okf, err = pcall(S.on_ready[i])
        if not okf then dbg("an on_ready function failed: " .. tostring(err)) end
      end
    else
      dbg("the library has no output builder (ABI 1.2 and kind " .. M.KIND .. " are needed)")
    end
  end
  S.armed = S.ready
  S.settled = true
end

--- Tests: judge the loaded library again (after replacing _kind_supported or
--- _req_size).
M._on_loaded = on_loaded

-- Start the library's load, once (again only after it was found missing and
-- the missing library was forgotten, as after an install). Never loads it
-- on this thread: native.warm() opens it away from the UI thread and
-- when_ready calls back on the main loop.
local function start()
  if S.armed then return end
  if not has_ffi then
    S.settled = true
    return
  end
  if S.settled and native.status().state ~= "unloaded" then return end -- nothing more to learn
  S.armed, S.settled = true, false
  native.warm()
  native.when_ready(on_loaded)
end

--- Start the library load (safe to call often, cheap once started).
function M.warm()
  start()
end

--- Is the library's builder in use?
function M.native_ready()
  return S.ready and forced ~= "fallback"
end

--- Goes up by one each time the library builder becomes usable.
function M.gen()
  return S.gen
end

--- fn() runs (under pcall) after the generation went up. The same function
--- registered twice runs once.
function M.on_ready(fn)
  if type(fn) ~= "function" then return end
  for _, f in ipairs(S.on_ready) do
    if f == fn then return end
  end
  S.on_ready[#S.on_ready + 1] = fn
end

--- fn() runs (under pcall) once per main loop tick in which docs arrived. The
--- same function registered twice runs once.
function M.on_doc(fn)
  if type(fn) ~= "function" then return end
  for _, f in ipairs(S.on_doc) do
    if f == fn then return end
  end
  S.on_doc[#S.on_doc + 1] = fn
end

--- Tests: "fallback" makes the Lua builder the only one (a get submits
--- nothing), "nowindow" makes window records ask for full docs, "nostore" makes a
--- stream's record a window over its joined text as before the stores, nil undoes it.
function M._force(mode)
  if mode ~= nil and mode ~= "fallback" and mode ~= "nowindow" and mode ~= "nostore" then
    error("outtext._force: the mode is \"fallback\", \"nowindow\", \"nostore\" or nil", 2)
  end
  forced = mode
end

--- Tests: wait until the library is ready or the load failed; true when ready.
function M._wait_ready(ms)
  start()
  if not S.settled then vim.wait(ms or 10000, function() return S.settled end, 5) end
  return S.ready
end

-- ── styles ───────────────────────────────────────────────────────────────

-- The groups of a style: the list of highlight group names ansi.lua makes of
-- it (the same list for the same style).
local ansi_mod
local function style_groups(fg, bg, ul, attrs)
  stats.styles = stats.styles + 1
  if not ansi_mod then ansi_mod = require("jupynvim.notebook.ansi") end
  return ansi_mod.groups(fg, bg, ul, attrs)
end

-- ── the region rule ──────────────────────────────────────────────────────

--- (head_rows, tail_first) for a text of n rows whose last row with a visible
--- byte is k, with a head cap and a tail cap (see the top of this file).
function M.region(n, k, head, tail)
  local h = min(head, n)
  if tail == 0 or k <= h then return h, 0 end
  local t0 = max(h + 1, k + 1 - tail)
  if t0 == h + 1 then return k, 0 end
  return h, t0
end
local region = M.region

-- ── the library's docs ───────────────────────────────────────────────────

-- The docs (core/native/src/outtext/mod.rs and window.rs), little-endian u32
-- fields after the four magic bytes:
--   JNO1  0 magic, 4 nrows, 8 nspans, 12 nstyles, 16 text_len, 20 flags (bit 0 blank)
--   JNOW  the same, then 24 npieces, 28 head_rows, 32 tail_first, 36 last
--   rows[nrows]    { text_off, text_len, span_first, span_count }
--   spans[nspans]  { start, end, style }
--   styles[nstyles]  { fg, bg, ul, attrs }
--   text[text_len]
-- In u32 indexes: the rows start at 6 (JNO1) or 10 (JNOW), the spans
-- 4 * nrows after, the styles 3 * nspans after those, and the text 4 *
-- nstyles after those, in bytes. A JNOW doc has an entry for each of the rows
-- 1..head_rows and for tail_first..last; the others are hidden (between the
-- head and the tail) or empty (after last).
local ROW_BYTES, SPAN_BYTES, STYLE_BYTES = 16, 12, 16

-- A doc over len bytes at ptr (a pointer or an array), or nil and why. keep is
-- what must stay alive for the bytes to (the result buffer). Each accessor
-- that reads the bytes (row, spans, last) holds it, so the doc holds it through
-- them, and an accessor kept after its doc was dropped still reads live memory.
-- expect is "JNO1" or "JNOW" when one kind only is acceptable. Every invariant
-- of the header is checked up front (the lengths, and for a window doc the
-- piece counts, tail_first, the number of entries, the text of the entry at
-- last and none after it); each row and span read is checked against the
-- tables when it is read, so a doc the library got wrong cannot make this
-- read outside its bytes (that row reads as empty, that span as none).
local function wrap(ptr, len, keep, expect)
  if not has_ffi then return nil, "no FFI" end
  if len < 24 then return nil, ("%d bytes is shorter than the header"):format(len) end
  local u8 = ffi.cast("const uint8_t *", ptr)
  local window
  if u8[0] == 0x4A and u8[1] == 0x4E and u8[2] == 0x4F and u8[3] == 0x31 then
    window = false
  elseif u8[0] == 0x4A and u8[1] == 0x4E and u8[2] == 0x4F and u8[3] == 0x57 then
    window = true
  else
    return nil, "wrong magic"
  end
  if expect == "JNO1" and window then return nil, "a window doc where a full doc was asked for" end
  if expect == "JNOW" and not window then return nil, "a full doc where a window doc was asked for" end
  local hdr = window and 40 or 24
  if len < hdr then return nil, ("%d bytes is shorter than the header"):format(len) end
  if tonumber(ffi.cast("uintptr_t", u8)) % 4 ~= 0 then return nil, "the doc is not 4-byte aligned" end
  local u = ffi.cast("const uint32_t *", ptr)
  local nrows, nspans, nstyles, tlen = u[1], u[2], u[3], u[4]
  if not window and nrows < 1 then return nil, "no rows" end
  local want = hdr + ROW_BYTES * nrows + SPAN_BYTES * nspans + STYLE_BYTES * nstyles + tlen
  if want ~= len then return nil, ("the doc is %d bytes, its header says %d"):format(len, want) end
  local rb = hdr / 4 -- the rows, as a u32 index
  local spans_base = rb + 4 * nrows
  local styles_base = spans_base + 3 * nspans
  local text = u8 + 4 * (styles_base + 4 * nstyles)

  local npieces, head_rows, tail_first, last = nrows, nrows, 0, 0
  if window then
    npieces, head_rows, tail_first, last = u[6], u[7], u[8], u[9]
    if npieces < 1 then return nil, "no pieces" end
    if head_rows > npieces then return nil, ("head_rows %d past the %d pieces"):format(head_rows, npieces) end
    if last > npieces then return nil, ("last %d past the %d pieces"):format(last, npieces) end
    if tail_first ~= 0 and not (head_rows + 1 < tail_first and tail_first <= last) then
      return nil, ("tail_first %d with head_rows %d and last %d"):format(tail_first, head_rows, last)
    end
    local tail_rows = tail_first > 0 and (last - tail_first + 1) or 0
    if nrows ~= head_rows + tail_rows then
      return nil, ("%d entries but head_rows %d and last %d make %d"):format(nrows, head_rows, last, head_rows + tail_rows)
    end
    -- the entry of piece last holds text, and no entry of a later piece does
    if last > 0 then
      local e
      if last <= head_rows then e = last elseif tail_first > 0 then e = head_rows + (last - tail_first) + 1 end
      if e and u[rb + 4 * (e - 1) + 1] == 0 then return nil, ("the row at last (%d) is empty"):format(last) end
    end
    for e = min(last, head_rows) + 1, head_rows do
      if u[rb + 4 * (e - 1) + 1] ~= 0 then return nil, ("entry %d holds text after last (%d)"):format(e, last) end
    end
  end

  local rows = {}      -- the rows read, by piece
  local spans_memo = {} -- the spans read, by piece (false: none)
  local groups = {}    -- style id -> groups
  local bad = false
  local function corrupt(what)
    if not bad then
      bad = true
      dbg("the library's doc is wrong (" .. what .. "); the entry reads as empty")
    end
  end

  -- Where piece i is: its entry (1-based), 0 for an empty row after last,
  -- -1 for a hidden row.
  local function locate(i)
    if not window or i <= head_rows then return i end
    if tail_first > 0 and i >= tail_first then
      if i <= last then return head_rows + (i - tail_first) + 1 end
      return 0
    end
    if i <= last then return -1 end
    return 0
  end

  local doc = { kind = window and "JNOW" or "JNO1", n = npieces, entries = nrows }
  if window then
    doc.head_rows, doc.tail_first, doc.k = head_rows, tail_first, last
  else
    doc.blank = u[5] % 2 == 1
  end

  local last_memo = window and last or nil
  --- The last row with a visible byte, 0 for none.
  function doc.last()
    if last_memo == nil then
      local _ = keep -- this accessor holds the bytes it reads
      last_memo = 0
      for i = nrows, 1, -1 do
        if u[rb + 4 * (i - 1) + 1] > 0 then
          last_memo = i
          break
        end
      end
    end
    return last_memo
  end

  --- false for a hidden row, true for every other i (out of range too).
  function doc.has(i)
    if type(i) ~= "number" or i < 1 or i > npieces or i % 1 ~= 0 then return true end
    return locate(i) >= 0
  end

  --- Row i, nil out of range and for a hidden row.
  function doc.row(i)
    if type(i) ~= "number" or i < 1 or i > npieces or i % 1 ~= 0 then return nil end
    local r = rows[i]
    if r then return r end
    local _ = keep -- this accessor holds the bytes it reads
    local e = locate(i)
    if e < 0 then return nil end
    if e == 0 then
      r = ""
    else
      local b = rb + 4 * (e - 1)
      local off, rl = u[b], u[b + 1]
      if off + rl > tlen then
        corrupt("a row outside the text")
        r = ""
      else
        r = ffi.string(text + off, rl)
      end
    end
    rows[i] = r
    return r
  end

  --- The spans of row i: nil or a list of { start, stop, groups }.
  function doc.spans(i)
    if type(i) ~= "number" or i < 1 or i > npieces or i % 1 ~= 0 then return nil end
    local memo = spans_memo[i]
    if memo ~= nil then return memo or nil end
    local _ = keep -- this accessor holds the bytes it reads
    local e = locate(i)
    if e <= 0 then
      spans_memo[i] = false
      return nil
    end
    local b = rb + 4 * (e - 1)
    local count = u[b + 3]
    if count == 0 then
      spans_memo[i] = false
      return nil
    end
    local first = u[b + 2]
    if first + count > nspans then
      corrupt("spans outside the span table")
      spans_memo[i] = false
      return nil
    end
    local rl = u[b + 1]
    local sb = spans_base + 3 * first
    local out, k, prev = nil, 0, 0
    for s = 0, count - 1 do
      local q = sb + 3 * s
      local a, en, st = u[q], u[q + 1], u[q + 2]
      if a >= prev and en > a and en <= rl and st < nstyles then
        local g = groups[st]
        if g == nil then
          local p = styles_base + 4 * st
          g = style_groups(u[p], u[p + 1], u[p + 2], u[p + 3])
          groups[st] = g
        end
        if out == nil then out = {} end
        k = k + 1
        out[k] = { a, en, g }
        prev = en
      else
        corrupt("a span that does not fit its row or the style table")
      end
    end
    spans_memo[i] = out or false
    return out
  end

  return doc
end
M._wrap = wrap

-- ── the Lua builder ──────────────────────────────────────────────────────

-- Where the escape sequence that starts at p[i] (an ESC byte) ends: the
-- index of the first byte after it, for a piece of L bytes (1-based, so L + 1
-- is "past the end"). The grammar is core/native/src/outtext/scan.rs esc_at,
-- branch for branch; the colors are not needed here, only where it ends.
local function esc_end(p, i, L)
  local j = i + 1
  if j > L then return L + 1 end -- ESC at the end of the row: removed
  local c = byte(p, j)
  if c == 0x5B then -- CSI, ESC [
    local _, e = find(p, "^[\48-\63]*", j + 1) -- parameter bytes 0x30 to 0x3F
    local k = e + 1
    _, e = find(p, "^[\32-\47]*", k) -- intermediate bytes 0x20 to 0x2F
    k = e + 1
    if k <= L then
      local f = byte(p, k)
      if f >= 0x40 and f <= 0x7E then return k + 1 end -- a final byte: complete
    end
    return k -- malformed or cut: what was taken goes, the next byte is read next
  end
  if c == 0x5D or c == 0x50 or c == 0x58 or c == 0x5E or c == 0x5F then -- OSC, DCS, SOS, PM, APC
    local s = find(p, "[\7\27\r]", j + 1)
    if not s then return L + 1 end -- unterminated: removed to the end of the row
    local d = byte(p, s)
    if d == 7 then return s + 1 end -- BEL ends it
    if d == 27 then
      if s < L and byte(p, s + 1) == 0x5C then return s + 2 end -- ST ends it
      return s -- another ESC cuts it short and is read next
    end
    return s -- CR cuts it short and is read next
  end
  if c >= 0x20 and c <= 0x2F then -- nF: ESC ( B, ESC # 8, ...
    local _, e = find(p, "^[\32-\47]*", j)
    local k = e + 1
    if k <= L then
      local f = byte(p, k)
      if f >= 0x30 and f <= 0x7E then return k + 1 end
    end
    return k
  end
  if c >= 0x30 and c <= 0x7E then return j + 1 end -- a two byte escape: ESC 7, ESC M, ESC c, ESC =, ESC \
  return j -- ESC then a control, DEL or a byte of 0x80 and up: the ESC alone
end

-- What of the cursor's row the sequence p[s..e-1] takes: 0 from the cursor to the
-- end of the row, 1 from its start to the cursor, 2 all of it, nil for anything
-- else (a sequence cut short ends in a parameter byte, never in K or J). The rule
-- is scan.rs Erase::of: CSI K and CSI J, the first parameter decides.
local function erase_kind(p, s, e)
  if byte(p, s + 1) ~= 0x5B then return nil end
  local f = byte(p, e - 1)
  if f ~= 0x4B and f ~= 0x4A then return nil end
  local params = sub(p, s + 2, e - 2)
  local c = find(params, ";", 1, true)
  if c then params = sub(params, 1, c - 1) end
  local n = match(params, "^0*(%d?)$")
  if n == "" then return 0 end
  if n == "1" then return 1 end
  if n == "2" then return 2 end
  return nil
end

-- The bytes the row rule reads itself: the C0 controls but the tab, and DEL
-- (scan.rs is_control). The ones no pattern below names are removed.
local CONTROL = "[%z\1-\8\10-\31\127]"

-- What the row rule makes of p (the bytes of a piece, or a part of one), as
-- core/native/src/outtext/mod.rs says it: the row, and whether p had any effect on
-- it. cr: a CR and no visible byte since, the cursor is at the row start. erased: an
-- erase took what stands before the cursor, at the end of what the row holds, and no
-- visible byte since (RowMarks in mod.rs). after_cr: a CR comes right before p, and
-- before_cr: one comes right after it; the row before p is not p's, so the first
-- answer is "" when p had no effect. The row is kept as ranges of p, so that a
-- backspace only moves the end of the last one: it costs the bytes it takes, however
-- long the row is.
local function row_of(p, after_cr, before_cr)
  local L = #p
  local pos, n, a, z, cr, erased, effect = 1, 0, {}, {}, after_cr, false, false
  local s = find(p, CONTROL) or (L + 1)
  while true do
    if s > pos then -- a run of visible bytes
      if cr then n, cr = 0, false end -- a CR came before: the row starts over
      erased, effect = false, true
      n = n + 1
      a[n], z[n] = pos, s - 1
    end
    if s > L then break end
    local c = byte(p, s)
    if c == 27 then
      local e = esc_end(p, s, L) -- the sequence is removed
      local k = erase_kind(p, s, e)
      if k then
        if cr then
          if k ~= 1 then n, effect = 0, true end -- at the row start: the row goes
        elseif k ~= 0 then
          erased = true
        end
      end
      pos = e
    else
      if c == 13 then
        if erased then n, erased, effect = 0, false, true end -- the program is done with the row it erased
        cr = true -- CR: the content so far may be overwritten
      elseif c == 8 and not cr then
        -- a backspace takes the character before it: its continuation bytes and the
        -- byte they follow (DocWriter::pop_char); after a CR there is none
        while n > 0 do
          local e = z[n]
          local b = byte(p, e)
          if e == a[n] then n = n - 1 else z[n] = e - 1 end
          if b < 0x80 or b >= 0xC0 then break end
        end
      end
      pos = s + 1
    end
    if pos > L then break end
    s = find(p, CONTROL, pos) or (L + 1)
  end
  if before_cr and erased then n, effect = 0, true end
  if n == 0 then return "", effect end
  if n == 1 then return sub(p, a[1], z[1]), effect end
  local out = {}
  for i = 1, n do out[i] = sub(p, a[i], z[i]) end
  return concat(out), effect
end

-- The row of one piece (the bytes between two line feeds). A piece with no control
-- byte is its own row.
local function fallback_row(p)
  if not find(p, CONTROL) then return p end
  return (row_of(p, false, false))
end
M._fallback_row = fallback_row

-- The pieces of a text: n line feeds make n + 1 of them.
local function split_lines(text)
  local out, n, pos = {}, 0, 1
  while true do
    local e = find(text, "\n", pos, true)
    n = n + 1
    if not e then
      out[n] = sub(text, pos)
      return out, n
    end
    out[n] = sub(text, pos, e - 1)
    pos = e + 1
  end
end

-- The Lua builder's doc of a text, lazy per row and memoized. With head (and
-- tail) it also answers has(i) by the region rule, as a window doc does (it
-- still reads a hidden row when asked, which is what a record does for one).
local function lua_doc(text, head, tail)
  local raw, n = split_lines(text)
  local rows = {}
  local doc = { kind = "LUA", n = n }
  local last_memo, hr, tf

  function doc.row(i)
    if type(i) ~= "number" or i < 1 or i > n or i % 1 ~= 0 then return nil end
    local r = rows[i]
    if r == nil then
      r = fallback_row(raw[i])
      rows[i] = r
    end
    return r
  end

  function doc.spans()
    return nil
  end

  function doc.last()
    if last_memo == nil then
      last_memo = 0
      for i = n, 1, -1 do
        if raw[i] ~= "" and doc.row(i) ~= "" then
          last_memo = i
          break
        end
      end
    end
    return last_memo
  end

  function doc.has(i)
    if head == nil or type(i) ~= "number" or i < 1 or i > n or i % 1 ~= 0 then return true end
    if hr == nil then hr, tf = region(n, doc.last(), head, tail) end
    if i <= hr then return true end
    if tf > 0 and i >= tf then return true end
    return i > last_memo
  end

  return doc
end

-- ── records ──────────────────────────────────────────────────────────────

local Rec = {}
Rec.__index = Rec

local CACHE = setmetatable({}, { __mode = "k" }) -- output -> { [slot] = { full, window } }
local PEND = {}                                  -- job id -> record, until it arrives
local npend = 0

--- Tests: how many jobs have not arrived.
function M._pending()
  return npend
end

local function as_text(text)
  if type(text) == "string" then return text end
  if type(text) == "number" then return tostring(text) end
  return ""
end

-- head and tail as the library takes them: whole numbers of 0 to 2^32 - 1.
local function clampu(v)
  if type(v) ~= "number" or v ~= v or v <= 0 then return 0 end
  if v >= 4294967295 then return 4294967295 end
  return floor(v)
end

local function new_rec(text, head, tail)
  return setmetatable({ text = text, head = head, tail = tail }, Rec)
end

-- Run the on_doc functions once for all the docs that arrived this tick.
local function notify()
  if S.doc_scheduled or #S.on_doc == 0 then return end
  S.doc_scheduled = true
  vim.schedule(function()
    S.doc_scheduled = false
    local fns = {}
    for i, f in ipairs(S.on_doc) do fns[i] = f end
    for _, f in ipairs(fns) do
      local ok, err = pcall(f)
      if not ok then dbg("an on_doc function failed: " .. tostring(err)) end
    end
  end)
end

-- Does the window kind answer this record's request? Judged when the job is
-- submitted, and again by the same rule for a doc that comes without a job.
local function window_job(rec)
  return rec.head ~= nil and S.window and forced ~= "nowindow"
end

-- A job's completion (or a doc offered by a test through M._arrive): the
-- record gets its doc, or false when the job failed or the doc breaks an
-- invariant. Never renders; on_doc functions run once per tick.
local function arrive(rec, ok, v, status)
  local id = rec.job
  if id then
    rec.job = nil
    if PEND[id] then
      PEND[id] = nil
      npend = npend - 1
    end
  end
  if ok and type(v) == "cdata" then
    local window = rec.sent_window
    if window == nil then window = window_job(rec) end
    local doc, why = wrap(v.ptr, tonumber(v.len), v, window and "JNOW" or "JNO1")
    if doc and window then
      -- the window the doc holds is the one the request asks for
      local hr, tf = region(doc.n, doc.k, rec.head, rec.tail)
      if doc.head_rows ~= hr or doc.tail_first ~= tf then
        why = ("the window is (%d, %d), the request makes (%d, %d)"):format(doc.head_rows, doc.tail_first, hr, tf)
        doc = nil
      end
    end
    if doc then
      rec.doc = doc
      rec.lua = nil -- rows read before it came; Rec:_lua makes it again for a hidden row
      stats.arrivals = stats.arrivals + 1
      notify()
      return
    end
    stats.broken = stats.broken + 1
    dbg("the library's doc was refused: " .. tostring(why))
  elseif not ok then
    dbg(("the job failed (%s): %s"):format(tostring(status), tostring(v)))
  else
    dbg("the job gave no buffer")
  end
  rec.doc = false
  stats.failures = stats.failures + 1
end
M._arrive = arrive

local JOB_OPTS = { priority = "visible", raw = true, inline = true }

-- The 24-byte window request for the record's text (which it points at).
local function window_req(text, head, tail)
  local req = ffi.new("jnv_outtext_req[1]")
  req[0].text = ffi.cast("uintptr_t", ffi.cast("const char *", text))
  req[0].len = #text
  req[0].head = head
  req[0].tail = tail
  return req
end

-- Queue the record's build in the pool. The text is anchored by the pool
-- entry until the completion is dispatched. A window request, which points at
-- the text, is copied by the library inside native.submit_ptr; until that
-- call returns the record holds it (rec._req), since the pointer the call
-- takes does not keep its memory alive and a collection on the way (a debug
-- hook, any allocation) would free it while it is still to be read.
local function store_req(st, len, head, tail)
  local req = ffi.new("jnv_outtext_store_req[1]")
  req[0].text = ffi.cast("uintptr_t", st.ptr)
  req[0].len = len
  req[0].head = head
  req[0].tail = tail
  return req
end

local function submit(rec)
  local text = rec.text
  stats.submits = stats.submits + 1
  local function cb(ok, v, status)
    local okc, err = pcall(arrive, rec, ok, v, status)
    if not okc then
      local id = rec.job
      if id and PEND[id] then
        PEND[id] = nil
        npend = npend - 1
      end
      rec.job = nil
      rec.doc = false
      stats.failures = stats.failures + 1
      dbg("arrival failed: " .. tostring(err))
    end
  end
  local window = rec.store ~= nil or window_job(rec)
  rec.sent_window = window
  local okc, id, why
  if rec.store then
    -- the store is the anchor: it stays alive until the completion is dispatched, which is
    -- the memory rule of jnv_text (a store lives until its jobs are polled done)
    local okr, req = pcall(store_req, rec.store, rec.len, rec.head, rec.tail)
    if okr then
      rec._req = req
      okc, id, why = pcall(native.submit_ptr, M._kind_store, ffi.cast("const char *", req), 24, rec.store, JOB_OPTS, cb)
      rec._req = nil
    else
      okc, id = false, req
    end
  elseif window then
    local okr, req = pcall(window_req, text, rec.head, rec.tail)
    if okr then
      rec._req = req
      okc, id, why = pcall(native.submit_ptr, M._kind_window, ffi.cast("const char *", req), 24, text, JOB_OPTS, cb)
      rec._req = nil -- copied by the library (or refused): no longer read
    else
      okc, id = false, req
    end
  else
    okc, id, why = pcall(native.submit, M._kind, text, JOB_OPTS, cb)
  end
  if not okc then id, why = nil, id end
  if id == nil then
    rec.doc = false
    stats.failures = stats.failures + 1
    dbg("the job was not accepted: " .. tostring(why))
    return
  end
  rec.job = id
  PEND[id] = rec
  npend = npend + 1
end

--- The record of an output's text (see the top of this file). Creates and
--- submits it when missing, only once the library is ready (and not forced to
--- the Lua builder); never blocks. o nil (or not a table): an uncached record
--- that never submits.
function M.get(o, slot, text, head, tail)
  text = as_text(text)
  if head ~= nil then
    head = clampu(head)
    tail = clampu(tail)
  else
    tail = nil
  end
  start()
  if type(o) ~= "table" then return new_rec(text, head, tail) end
  if slot == nil then slot = "" end
  local per = CACHE[o]
  if not per then
    per = {}
    CACHE[o] = per
  end
  local ent = per[slot]
  if not ent then
    ent = {}
    per[slot] = ent
  end
  local which = head == nil and 1 or 2
  local rec = ent[which]
  if not (rec and rec.text == text and rec.head == head and rec.tail == tail) then
    rec = new_rec(text, head, tail)
    ent[which] = rec
  end
  if rec.doc == nil and rec.job == nil and S.ready and forced ~= "fallback" then submit(rec) end
  return rec
end

--- M.get without reading the record (the output event submits at once).
function M.prefetch(o, slot, text, head, tail)
  return M.get(o, slot, text, head, tail)
end

-- ── stream outputs on stores ─────────────────────────────────────────────

local STORES = setmetatable({}, { __mode = "k" }) -- output -> the state of its text (see make_state)
-- output -> the list its text is when this file made that list or added to it: a text joined
-- for its store (make_native) or grown by M.append. The list form is then this file's and no
-- file's or backend's (see M.model_text).
local OWNED = setmetatable({}, { __mode = "k" })
-- output -> the form of the list a store joined (make_native), while the text is still that
-- one string: { list = the one-string list, lines = true } when the list was the text cut after
-- each line feed (nbformat's form), else { list = ..., orig = the list itself }. M.append drops
-- it: a text that grew is one string in the backend.
local FORMS = setmetatable({}, { __mode = "k" })

-- Is the list t the text cut after each line feed: no empty piece, every piece but the last
-- ends with the only line feed it holds, and the last holds none but at its end?
local function cut_at_lines(t)
  local n = #t
  for i = 1, n do
    local c = t[i]
    if type(c) ~= "string" or c == "" then return false end
    local e = find(c, "\n", 1, true)
    if i < n then
      if e ~= #c then return false end
    elseif e ~= nil and e ~= #c then
      return false
    end
  end
  return true
end

-- The pieces of s cut after each line feed (each keeps its line feed).
local function keep_lines(s)
  local out, n, pos, len = {}, 0, 1, #s
  while pos <= len do
    local e = find(s, "\n", pos, true) or len
    n = n + 1
    out[n] = sub(s, pos, e)
    pos = e + 1
  end
  return out
end

--- The joined text of a stream output (all of it: for the readers that need it all).
function M.text_of(o)
  local t = o.text
  if type(t) == "string" then return t end
  if type(t) == "table" then
    if #t == 1 and type(t[1]) == "string" then return t[1] end
    return concat(t)
  end
  return ""
end
local text_of = M.text_of

-- The state of a stream output's text: o.text is the string or the list of chunks it was
-- made over (with as many chunks as it had) and len is its size in bytes, kept in step by
-- M.append. It makes the key of the text (M.text_key) constant time, and a native store
-- (ptr) may hang on it. nil when the text is no longer what the state was made over: it is
-- dropped, and made again from the text as it is.
local function live_state(o)
  local st = STORES[o]
  if st == nil then return nil end
  local t = o.text
  if st.str ~= nil then
    if t == st.str then return st end
  elseif t == st.list and #t == st.nch then
    return st
  end
  STORES[o] = nil
  return nil
end

--- Tests: the native store of an output, nil when it has none (or not a live one).
function M._store_of(o)
  if type(o) ~= "table" then return nil end
  local st = live_state(o)
  return st and st.ptr and st or nil
end

-- The state of the text as it is: its size is read once (the sum over a list of chunks).
-- nil when the text is no text (nothing, JSON null) or a chunk is not one.
local function make_state(o)
  local t = o.text
  local st
  if type(t) == "string" then
    st = { str = t, len = #t }
  elseif type(t) == "table" then
    local n = 0
    for i = 1, #t do
      local c = t[i]
      if type(c) == "string" then
        n = n + #c
      elseif type(c) == "number" then
        n = n + #tostring(c)
      else
        return nil
      end
    end
    st = { list = t, nch = #t, len = n }
  else
    return nil
  end
  STORES[o] = st
  return st
end

-- Makes the native store of the state: a string text is borrowed as it is; a list is joined
-- once into one string that o.text = { s } keeps. ptr is the jnv_text, freed by the
-- collector; borrowed is the string it reads until its first append, kept alive for as long
-- as the state is. nil when there is no library.
local function make_native(o, st)
  if st.ptr then return st end
  local lib = native.lib()
  if not lib then return nil end
  local s
  if st.str ~= nil then
    s = st.str
  else
    local t = st.list
    if #t == 1 and type(t[1]) == "string" then
      s = t[1]
    else
      s = concat(t)
      -- the file's list (not one this file grew) is given back as it was (M.model_text)
      local form = nil
      if not rawequal(OWNED[o], t) then
        form = cut_at_lines(t) and { lines = true } or { orig = t }
      end
      t = { s }
      o.text = t
      OWNED[o] = t
      if form then
        form.list = t
        FORMS[o] = form
      end
      st.list, st.nch = t, 1
    end
  end
  local p = lib.jnv_text_new(s, #s)
  if p == nil then return nil end
  st.ptr = ffi.gc(p, lib.jnv_text_free)
  st.lib = lib
  st.len = #s
  st.borrowed = s
  stats.stores = stats.stores + 1
  return st
end

--- The stream output o grows by chunk. Its text grows (a string by concatenation while it
--- has no store, a list of chunks once it has one) and so does its store. Everything that
--- changes a stream's text goes through here.
function M.append(o, chunk)
  if type(chunk) ~= "string" then chunk = chunk ~= nil and tostring(chunk) or "" end
  if chunk == "" then return end
  FORMS[o] = nil
  local st = live_state(o)
  local t = o.text
  if st == nil then
    if type(t) == "string" then
      o.text = t .. chunk
    elseif type(t) == "table" then
      t[#t + 1] = chunk
      OWNED[o] = t
    else
      o.text = chunk
    end
    return
  end
  if st.str ~= nil then
    if not st.ptr then
      t = t .. chunk
      o.text, st.str = t, t
      st.len = st.len + #chunk
      return
    end
    t = { t }
    o.text = t
    st.str, st.list = nil, t
  end
  t[#t + 1] = chunk
  OWNED[o] = t
  st.nch = #t
  st.len = st.len + #chunk
  if st.ptr then
    local rc = st.lib.jnv_text_append(st.ptr, chunk, #chunk)
    if rc ~= 0 then
      -- the library took nothing (memory, or the text outgrew its 32-bit offsets): no store
      -- for this text any more, the builders read the joined text
      STORES[o] = nil
      dbg("a store append failed (" .. tostring(rc) .. ")")
    end
  end
end

--- The text of a stream output in the form the notebook holds it, for a model that leaves the
--- editor (Notebook:to_model): the file's list when a store joined it and it did not grow
--- since, one string when its list is otherwise this file's (pieces M.append added: the
--- backend holds a text that grew in its session as one string), else the text as it is (a
--- string, or a list as the file had it).
function M.model_text(o)
  local t = o.text
  if type(t) ~= "table" or not rawequal(OWNED[o], t) then return t end
  local form = FORMS[o]
  if form and rawequal(form.list, t) and #t == 1 then
    if form.orig then return form.orig end
    return keep_lines(t[1])
  end
  return text_of(o)
end

--- A value that changes with every change of the text of a stream output, in constant time
--- (the text's size in bytes, which a store's joining of the chunks does not move).
function M.text_key(o)
  local st = live_state(o) or make_state(o)
  if st then return "b" .. st.len end
  return 0
end

--- The last byte of the text, nil for none.
function M.last_byte(o)
  local t = o.text
  if type(t) == "string" then return byte(t, -1) end
  if type(t) ~= "table" then return nil end
  for i = #t, 1, -1 do
    local c = t[i]
    if type(c) == "string" and #c > 0 then return byte(c, -1) end
  end
  return nil
end

-- Does the text of the output hold only blanks? Read from the front: the rows before the
-- last line feed of a prefix are final whatever follows it, so the first prefix (of 1, 2, 4,
-- ... chunks) whose complete rows show settles it; a text that shows nothing there is read
-- whole.
local function text_blank(o)
  local t = o.text
  if type(t) ~= "table" or #t < 2 then return M.is_blank(text_of(o)) end
  local n, k = #t, 1
  while k < n do
    local pre = concat(t, "", 1, k)
    local cut = find(pre, "\n[^\n]*$")
    if cut and not M.is_blank(sub(pre, 1, cut - 1)) then return false end
    k = k * 2
  end
  return M.is_blank(text_of(o))
end

--- Does the text of a stream output show more than blank lines (not is_blank of its
--- text)? From the last row of the arrived record of the text as it is now when that row
--- shows something, or when the record says no row holds anything; else from a scan.
function M.stream_shows_text(o)
  local per = CACHE[o]
  local ent = per and per.s
  if ent then
    local st = live_state(o)
    local t = o.text
    for which = 1, 2 do
      local rec = ent[which]
      local d = rec and rec.doc
      if type(d) == "table" then
        local current
        if rec.store ~= nil then
          current = st ~= nil and rec.store == st and rec.len == st.len
        else
          current = type(t) == "string" and rec.text == t
        end
        if current then
          local k = d.last()
          if k == 0 then return false end
          local row = d.row(k)
          if row and find(row, "[^ \t]") then return true end
          break
        end
      end
    end
  end
  return not text_blank(o)
end

--- The record of a stream output's text (see the top of this file), a window over its
--- store when the library builds kind 1538, else OT.get over the joined text. head nil asks
--- for every row.
function M.get_stream(o, head, tail)
  if type(o) ~= "table" then return M.get(o, "s", "", head, tail) end
  start()
  if not (S.ready and S.store and forced == nil) then
    return M.get(o, "s", text_of(o), head, tail)
  end
  local st = live_state(o) or make_state(o)
  st = st and make_native(o, st)
  if not st then return M.get(o, "s", text_of(o), head, tail) end
  if head ~= nil then
    head = clampu(head)
    tail = clampu(tail)
  else
    head, tail = 4294967295, 0
  end
  local per = CACHE[o]
  if not per then
    per = {}
    CACHE[o] = per
  end
  local ent = per.s
  if not ent then
    ent = {}
    per.s = ent
  end
  local which = head == 4294967295 and tail == 0 and 1 or 2
  local rec = ent[which]
  local len = st.len
  if not (rec and rec.store == st and rec.len == len and rec.head == head and rec.tail == tail) then
    rec = setmetatable({ store = st, len = len, src = st.str or st.list, head = head, tail = tail }, Rec)
    ent[which] = rec
  end
  if rec.doc == nil and rec.job == nil then submit(rec) end
  return rec
end

--- Tests: the cached full and window records of an output and slot.
function M._cached(o, slot)
  local per = type(o) == "table" and CACHE[o]
  local ent = per and per[slot]
  if not ent then return nil end
  return ent[1], ent[2]
end

--- Wait up to budget_ms for every pending job; true when none is pending.
function M.await(budget_ms)
  if npend == 0 then return true end
  local ids = {}
  for id in pairs(PEND) do ids[id] = true end
  return native.await(ids, tonumber(budget_ms) or 0)
end

-- The arrived doc, after waiting for a large text's pending job; nil when
-- there is none (pending and small, failed, or no job). The wait happens once
-- per record: a job that is still running after AWAIT_LARGE_MS is not waited
-- for again by each of the many rows a build reads, the Lua builder answers
-- until the doc arrives.
function Rec:_doc()
  local d = self.doc
  if d then return d end
  if d == nil and self.job and not self.waited and (self.len or #self.text) >= M.AWAIT_MIN then
    self.waited = true
    native.await({ [self.job] = true }, M.AWAIT_LARGE_MS)
    return self.doc or nil
  end
  return nil
end

-- The text the record is of. A store record has the length of its store at the time, and
-- the source it was made over (a string, or the list of chunks, which only grows): the text
-- is the first len bytes of it, joined when the Lua builder needs it.
function Rec:_text()
  local t = self.text
  if t ~= nil then return t end
  local src = self.src
  t = type(src) == "string" and src or concat(src)
  if #t > self.len then t = sub(t, 1, self.len) end
  return t
end

-- The Lua builder's doc of the text, made once.
function Rec:_lua()
  local l = self.lua
  if not l then
    l = lua_doc(self:_text(), self.head, self.tail)
    self.lua = l
    stats.fallback_docs = stats.fallback_docs + 1
  end
  return l
end

--- The number of rows (pieces) of the text.
function Rec:n()
  local d = self:_doc()
  if d then return d.n end
  return self:_lua().n
end

--- The last row with a visible byte, 0 for none.
function Rec:last()
  local d = self:_doc()
  if d then return d.last() end
  return self:_lua().last()
end

--- false only for a row a window record hides (between its head and tail).
function Rec:has(i)
  local d = self:_doc()
  if d then return d.has(i) end
  return self:_lua().has(i)
end

--- Row i, nil out of range. A hidden row comes from the Lua builder.
function Rec:row(i)
  local d = self:_doc()
  if d then
    local r = d.row(i)
    if r ~= nil then return r end
    if d.has(i) then return nil end
    stats.hidden_reads = stats.hidden_reads + 1
    return self:_lua().row(i)
  end
  local l = self:_lua()
  if not l.has(i) then stats.hidden_reads = stats.hidden_reads + 1 end
  return l.row(i)
end

--- nil, or the spans of row i: a list of { start, stop, groups }. From the
--- arrived doc only; never waits.
function Rec:spans(i)
  local d = self.doc
  if not d then return nil end
  return d.spans(i)
end

-- ── texts without records ────────────────────────────────────────────────

--- Every row of a text, from the Lua builder (a list).
function M.rows(text)
  local d = lua_doc(as_text(text))
  local rows = {}
  for i = 1, d.n do rows[i] = d.row(i) end
  return rows
end

-- ROW_BYTE: a byte a row can hold, or an ESC (a sequence starts there). NONBLANK: the
-- same, and no space or tab.
local ROW_BYTE = "[^%z\1-\8\10-\26\28-\31\127]"
local NONBLANK = "[^%z\1-\26\28-\32\127]"

-- What the row shows when the row rule has read a part of it with no CR in it,
-- and the parts after it hold no run: 0 this part leaves the row as it was
-- (empty, or escapes only), 1 only spaces and tabs or nothing (it erased the row),
-- 2 a byte that is neither. after_cr: a CR comes right before the part; before_cr:
-- one comes right after it. The runs are the row bytes between escapes and the
-- erases read as row_of reads them; with no CR after it, it stops at the first run
-- that shows. A part with a backspace (has_bs: it may hold one) can take back
-- whatever it wrote, so row_of reads it whole.
local function part_shows(p, after_cr, before_cr, has_bs)
  if has_bs and find(p, "\8", 1, true) then
    local row, effect = row_of(p, after_cr, before_cr)
    if not effect then return 0 end
    return find(row, "[^ \t]") and 2 or 1
  end
  local L, pos, st = #p, 1, 0
  local wiped, erased = false, false
  while pos <= L do
    local s = find(p, "\27", pos, true) or (L + 1)
    local y = s > pos and find(p, ROW_BYTE, pos)
    if y and y < s then -- a run of row bytes
      local x = find(p, NONBLANK, y)
      if x and x < s then
        if not before_cr then return 2 end
        st = 2
      elseif st == 0 then
        st = 1
      end
      erased = false
    end
    if s > L then break end
    local e = esc_end(p, s, L)
    local k = erase_kind(p, s, e)
    if k then
      if st == 0 and after_cr then
        wiped = wiped or k ~= 1
      elseif k ~= 0 then
        erased = true
      end
    end
    pos = e
  end
  if st == 0 then return wiped and 1 or 0 end
  if before_cr and erased then return 1 end
  return st
end

-- Does the row text[a..b] (no line feed in it, text[a] not blank) show a byte
-- that is not blank: the answer of find(fallback_row(row), "[^ \t]"), never
-- building the row. c is the first CR of text[a..b], nil for none, and has_bs tells
-- whether a backspace can be in it. A CR starts the row over at the next run of
-- bytes, and no escape takes a CR (esc_end stops at one), so the row is the last
-- part between CRs that has a run, unless an erase or a backspace took it; a backspace
-- takes nothing beyond its part, which starts the row over. Those parts are looked
-- for from the row's end: a progress bar's row is thousands of CR updates, and only
-- its last one is read. Only blanks come before text[a], so reading the first part
-- as if no CR came before it gives the same answer.
local function row_shows(text, a, b, c, has_bs)
  if not c then
    -- one part: a first byte that is no escape shows, and nothing overwrites it
    -- unless a backspace takes it
    if byte(text, a) ~= 27 and not has_bs then return true end
    return part_shows(sub(text, a, b), false, false, has_bs) == 2
  end
  local hi, before_cr = b, false
  while true do
    local r = 0 -- the last CR in text[a..hi], 0 for none (hi < c, the first one)
    if hi >= c then
      r = hi
      while byte(text, r) ~= 13 do r = r - 1 end
    end
    local lo = r > 0 and r + 1 or a
    if hi >= lo then
      local st = part_shows(sub(text, lo, hi), r > 0, before_cr, has_bs)
      if st ~= 0 then return st == 2 end
    end
    if r == 0 then return false end
    hi, before_cr = r - 1, true
  end
end

--- Does no row of the text hold anything but spaces and tabs (the library's blank
--- flag)? The Lua builder's rows, read only up to the first row that shows: a plain
--- text costs a few searches in C, never a Lua pattern over all of it (the cell
--- builder asks it of every output after a stream the cap cuts, on each build). The
--- next CR and the next backspace are searched once for all the rows they lie past,
--- so a text of many rows that show nothing is read once, not once per row.
function M.is_blank(text)
  text = as_text(text)
  local pos, len = 1, #text
  local cr, bs = 0, 0 -- the next one at or after the row being read, nil for none
  while true do
    -- The first byte that can show. The rows before its row and the bytes before
    -- it in its row show only blanks, whatever CR among them starts a row over, so
    -- its row from it on shows something exactly when the whole row does.
    local v = find(text, NONBLANK, pos)
    if not v then return true end
    local e = find(text, "\n", v, true)
    local b = e and e - 1 or len
    if cr and cr < v then cr = find(text, "\r", v, true) end
    if bs and bs < v then bs = find(text, "\8", v, true) end
    if row_shows(text, v, b, cr and cr <= b and cr or nil, bs ~= nil and bs <= b) then return false end
    if not e then return true end
    pos = e + 1
  end
end

return M
