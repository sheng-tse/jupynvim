-- Stream outputs on stores: a stream output that grows by appends keeps its
-- text in a growing store of libjupynvim (kind 1538, ABI 1.3) and every frame
-- asks for a window over it, instead of joining its text and building the
-- window of a new string. Lua side: lua/jupynvim/notebook/outtext.lua
-- (OT.append, OT.get_stream, OT.last_byte, OT.stream_shows_text, OT.text_key),
-- init.lua (apply_output_event, _stream_rows, _more_after, prefetch, _out_key)
-- and widgets.lua (output_block).
--
--   nvim --headless -u NONE -c "luafile tests/spec/outputs/stream_text_spec.lua" -c "cquit 3"
--
-- A  the store API: made at the first request (borrowed from a string, a list
--    joined once), appended with the output, dropped when the text was replaced
--    from outside, kept alive by a running job, a library without kind 1538
-- B  equality: the T5 family as Lua appends (cuts inside an escape, a UTF-8
--    character, between CR and LF, after ESC; progress frames and erases; a
--    piece over 4 KiB; trailing blank pieces; every branch of the region rule;
--    a borrowed text then appended; an empty text; the carry with and without
--    full resets across the 64 KiB checkpoints), for a cell and for an Output
--    widget, with a later output of each kind: the lines, the colors and the
--    marks of the store path equal the library's window of the joined text (the
--    path before the stores) and the Lua builder's rows
-- C  the members of the rule (no per-frame path reads a stream's whole text):
--    _more_after and OT.stream_shows_text answer as is_blank of the joined text,
--    OT.last_byte, _out_key never repeats, prefetch and _stream_rows
-- D  B4 (CO-04): a 50 MB stream output. (a) growing by 4 KiB appends: the
--    UI-thread time per frame (append, window request, wait for the doc, rows
--    read, lines built), median and p95 of 100 appends, under 2 ms, and the
--    worker time per build under 2 ms; (b) loaded, the cell's lines with the
--    doc arrived under 2 ms, as a string and as a list of chunks; (c) the rows
--    byte-equal to the Lua builder's
-- E  B5 (G1-148, G1-153): the 52 MB log of outtext_spec B2e (a color set
--    field by field, no full reset) loaded and built, then built again with
--    the same cap, with another cap and with one row appended: every later
--    build at most a tenth of the full build
-- F  the library unloaded (OT._force("fallback")) gives the same rows
--
-- The load rule of every timed check: a run within its limit passes; one over
-- it fails only when the 1-minute load average before and after it was at most
-- the CPU count, else it is measured again (3 tries) and then reported
-- UNDECIDED and passed, unless JNV_COALESCE_DECIDE=1 (every proof run sets it),
-- which makes it a failure. Counts always decide.
--
-- Beside other sections of a parallel suite (JNV_SECTION_QUIET names a
-- file, given by tests/lib/suite/sections.sh) the host is never quiet: a
-- run over its limit is not judged there but deferred, and when no check
-- failed the spec names the deferred checks in that file and ends 0, so
-- the suite runs it again alone, where the rule above decides.
-- JNV_COALESCE_FORCE_OVER=1 makes every timed run read as over its limit
-- (the tests of this rule only: tests/spec/suite/timed_beside_spec.sh).
--
-- It needs the library, which section 1 of tests/run_all.sh builds: cd core
-- && cargo build --release. A missing one is a failure, never a skip.

local fails = 0
local QUIET = vim.env.JNV_SECTION_QUIET or ""
local FORCE_OVER = vim.env.JNV_COALESCE_FORCE_OVER == "1"
local deferred = {}
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
local function finish()
  if fails == 0 and #deferred > 0 then
    local f = assert(io.open(QUIET, "w"))
    f:write(("%d timing check(s) over their limit beside other sections: %s\n"):format(#deferred,
      table.concat(deferred, "; ")))
    f:close()
    io.write(("\n%d TIMING CHECK(S) DEFERRED: the suite runs this spec again alone\n"):format(#deferred))
    vim.cmd("qa!")
  elseif fails == 0 then
    io.write("\nALL STREAM TEXT CHECKS PASSED\n")
    vim.cmd("qa!")
  else
    io.write(("\n%d STREAM TEXT CHECKS FAILED\n"):format(fails))
    vim.cmd("cquit 1")
  end
end
local function section(title) io.write("\n-- " .. title .. "\n") end

local REPO = vim.fn.getcwd()
vim.opt.runtimepath:prepend(REPO)
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path
local hrtime = vim.uv.hrtime
local E = "\27"
local ffi = require("ffi")

-- A join of a megabyte or more is a read of a whole stream text: counted, so
-- that a check can say "none happened". Installed before the modules load, so
-- that the ones that keep table.concat in a local keep this one.
local real_concat = table.concat
local BIG_JOINS = 0
table.concat = function(t, sep, i, j)
  local r = real_concat(t, sep, i, j)
  if #r >= 1048576 then BIG_JOINS = BIG_JOINS + 1 end
  return r
end
local concat = real_concat

-- ── the load rule ────────────────────────────────────────────────────────
-- (an absolute limit is held at this machine's speed: L(ms) is it times the run's machine factor,
-- tests/lib/suite/machine_factor.lua, 1.00 on the M3 Max the limits were set on)
local MF = dofile((vim.env.JNV_REPO or vim.fn.getcwd()) .. "/tests/lib/suite/machine_factor.lua")
local function L(ms) return MF.limit(ms) end
local NCPU = vim.uv.available_parallelism()
local DECIDE = vim.env.JNV_COALESCE_DECIDE == "1"
local function load1() return (vim.uv.loadavg()) end
-- measure() gives pass (bool) and a detail; the check passes on a run within its limit, fails
-- on an over-limit run at a load within the CPU count, and after 3 undecided tries passes
-- with a note (fails with JNV_COALESCE_DECIDE=1).
local function budget(name, measure)
  local last = ""
  for try_n = 1, 3 do
    local l0 = load1()
    local pass, detail = measure()
    if FORCE_OVER then pass = false; detail = detail .. " (JNV_COALESCE_FORCE_OVER=1)" end
    local l1 = load1()
    last = ("%s (load %.1f then %.1f on %d CPUs)"):format(detail, l0, l1, NCPU)
    if pass then chk(name .. ": " .. detail, true); return true end
    if QUIET ~= "" then
      io.write(("  DEFERRED beside other sections (run again alone): %s %s\n"):format(name, last))
      deferred[#deferred + 1] = name
      return true
    end
    if l0 <= NCPU and l1 <= NCPU then chk(name, false, last); return false end
    io.write(("  try %d over its limit at a load above the CPU count: %s\n"):format(try_n, last))
  end
  if DECIDE then
    chk(name, false, "UNDECIDED (JNV_COALESCE_DECIDE=1): " .. last)
    return false
  end
  io.write(("  UNDECIDED (load %.1f on %d CPUs), passed: %s %s\n"):format(load1(), NCPU, name, last))
  chk(name .. " (undecided at this load)", true)
  return true
end

-- ── modules ──────────────────────────────────────────────────────────────
local okO, OT = pcall(require, "jupynvim.notebook.outtext")
local okN, NB = pcall(require, "jupynvim.notebook")
local native = okO and require("jupynvim.native")
chk("the output modules load", okO and okN and type(OT) == "table" and type(NB) == "table", tostring(OT) .. " " .. tostring(NB))
if not (okO and okN) then finish() return end
chk("the library becomes ready", OT._wait_ready(15000) == true, vim.inspect(native.status()))
if not OT.native_ready() then finish() return end

-- the kinds the pool is asked for through submit_ptr
local KINDS = {}
do
  local real_ptr = native.submit_ptr
  native.submit_ptr = function(kind, ...)
    KINDS[kind] = (KINDS[kind] or 0) + 1
    return real_ptr(kind, ...)
  end
end

local HAS_STORES = type(OT.get_stream) == "function" and type(OT.append) == "function"
  and type(OT.last_byte) == "function" and type(OT.stream_shows_text) == "function"
chk("the store API is there (OT.append, OT.get_stream, OT.last_byte, OT.stream_shows_text)", HAS_STORES)

-- The path before the stores: the library's window kind over the joined text. On a tree
-- without the stores it is the only path (no mode to ask for).
local OLD = HAS_STORES and "nostore" or nil
local function text_of(o) if type(o.text) == "string" then return o.text end return concat(o.text) end
local function stream(text, name) return { output_type = "stream", name = name or "stdout", text = text } end
local CELLN = 0
local function code(outs)
  CELLN = CELLN + 1
  return { id = "st" .. CELLN, cell_type = "code", source = "", outputs = outs, execution_count = 1 }
end
local function ev(text, name) return { kind = "stream", name = name or "stdout", text = text } end
local function eq(a, b) return vim.deep_equal(a, b) end
local function settle(ms) return OT.await(ms or 30000) end

-- The lines, the resolved colors and the marks of a cell, once the docs of its records
-- have arrived (the way the real flow reads them: prefetch, then the build).
local function frame(cell)
  NB.prefetch(cell)
  settle()
  local lines = NB.output_lines(cell)
  settle() -- the records the build itself asked for (an Output widget's streams)
  return lines, NB.output_ansi(cell), NB.output_marks(cell)
end

local function apply_cfg(cell, cfg)
  cell._output_limit = cfg.limit
  cell._output_expanded = cfg.expanded and true or nil
  return cell
end

-- What a later output is, for the cell's builder.
local LATER = {
  none = function() return {} end,
  blank = function() return { stream("  \n\t\n", "stderr") } end,
  text = function() return { stream("warning: " .. E .. "[33mlater" .. E .. "[0m", "stderr") } end,
  result = function() return { { output_type = "execute_result", execution_count = 1, metadata = {}, data = { ["text/plain"] = "r" } } } end,
  blank_result = function() return { { output_type = "execute_result", execution_count = 1, metadata = {}, data = { ["text/plain"] = "  " } } } end,
}

-- The path before the stores (the library's window kind over the joined text), and the
-- Lua builder's, for the same text and cut.
local function oracle(text, mode, cfg, later)
  if mode == "nostore" then mode = OLD end
  OT._force(mode)
  local outs = { stream(text) }
  for _, o in ipairs((LATER[later or "none"])()) do outs[#outs + 1] = o end
  local c = apply_cfg(code(outs), cfg)
  local l, a, m = frame(c)
  OT._force(nil)
  return l, a, m
end

local function first_diff(a, b)
  if #a ~= #b then return ("%d against %d lines"):format(#a, #b) end
  for i = 1, #a do
    if a[i] ~= b[i] then return ("line %d: %q against %q"):format(i, tostring(a[i]):sub(1, 60), tostring(b[i]):sub(1, 60)) end
  end
  return "equal lines"
end

-- ── A. the store API ─────────────────────────────────────────────────────
section("A. the store API")
if HAS_STORES then
  local st0 = OT._stats.stores
  -- a store is made at the first request, not before
  local o = stream("hello\nworld\n")
  OT.append(o, "more\n")
  chk("A1 an append before any request makes no store and keeps a string a string",
      o.text == "hello\nworld\nmore\n" and OT._store_of(o) == nil and OT._stats.stores == st0, tostring(o.text))
  local rec = OT.get_stream(o, 507, 5)
  chk("A1 the first request makes the store, borrowed from the string (the model is unchanged)",
      OT._stats.stores == st0 + 1 and OT._store_of(o) ~= nil and o.text == "hello\nworld\nmore\n" and rec.store ~= nil and rec.len == #o.text,
      tostring(OT._stats.stores))
  chk("A1 a job was submitted for the record (kind 1538)", rec.job ~= nil or rec.doc ~= nil)
  chk("A1 the doc arrives and has the rows", settle() == true and rec.doc and rec:n() == 4 and rec:row(1) == "hello" and rec:row(3) == "more"
      and rec:row(4) == "", vim.inspect(rec.doc))
  local lib = native.lib()
  local st = OT._store_of(o)
  chk("A1 the store holds the text (the library's length)", tonumber(lib.jnv_text_len(st.ptr)) == #o.text, tostring(lib.jnv_text_len(st.ptr)))
  chk("A1 the same request again is the same record, no new job", OT.get_stream(o, 507, 5) == rec)
  -- an append with a store: the model becomes a list, the store grows with it
  OT.append(o, "tail")
  chk("A2 an append with a store: the text is a list of chunks, the store's length follows",
      type(o.text) == "table" and #o.text == 2 and o.text[1] == "hello\nworld\nmore\n" and o.text[2] == "tail"
      and tonumber(lib.jnv_text_len(st.ptr)) == #o.text[1] + 4 and OT._store_of(o) == st)
  local rec2 = OT.get_stream(o, 507, 5)
  chk("A2 the next request is a new record over the grown store, the old one still holds its length",
      rec2 ~= rec and rec2.len == rec.len + 4 and rec.len == #"hello\nworld\nmore\n" and settle() == true and rec2:n() == 4
      and rec2:row(4) == "tail" and rec:row(4) == "", rec2:row(4))
  OT.append(o, "")
  chk("A2 an empty chunk changes nothing", #o.text == 2 and OT.get_stream(o, 507, 5) == rec2)
  -- an old record whose doc is not there (a failed job) reads the Lua builder over the first len
  -- bytes of the text, not over what it has grown to
  do
    local og = stream({ "a\n", "b" }) -- a list: the record's source is the list, which grows
    local old = OT.get_stream(og, 507, 5)
    settle()
    OT.append(og, "\nc\nd")
    old.doc, old.lua = false, nil
    chk("A2b a record of an earlier length with no doc is the Lua builder's rows of that length",
        old:n() == 2 and old:row(1) == "a" and old:row(2) == "b" and old:last() == 2 and old:spans(1) == nil,
        tostring(old:n()))
    local grown = OT.get_stream(og, 507, 5)
    settle()
    chk("A2b ...and the record of the grown text has its rows", grown:n() == 4 and grown:row(4) == "d")
  end

  -- a store append the library refuses: the text keeps the chunk and the next request makes a new store
  do
    local oa = stream("one\n")
    local ra = OT.get_stream(oa, 507, 5)
    settle()
    local st = OT._store_of(oa)
    local real_lib = st.lib
    st.lib = { jnv_text_append = function() return -2 end }
    OT.append(oa, "two\n")
    st.lib = real_lib
    chk("A10 an append the library refuses leaves the text with the chunk and no live store",
        type(oa.text) == "table" and concat(oa.text) == "one\ntwo\n" and OT._store_of(oa) == nil)
    local rb = OT.get_stream(oa, 507, 5)
    settle()
    chk("A10 ...and the next request is a new store with the whole text",
        OT._store_of(oa) ~= nil and OT._store_of(oa) ~= st and rb:n() == 3 and rb:row(2) == "two" and rb ~= ra, tostring(rb:n()))
  end

  -- a text that is a list (a saved notebook's lines, or chunks made with no store): joined once
  local lo = stream({ "ab", "c\n", "d" })
  local j0 = BIG_JOINS
  local recl = OT.get_stream(lo, 507, 5)
  chk("A3 a list of chunks is joined once: the model keeps one chunk, the store has the whole text",
      type(lo.text) == "table" and #lo.text == 1 and lo.text[1] == "abc\nd" and recl.len == 5 and settle() == true
      and recl:n() == 2 and recl:row(1) == "abc" and recl:row(2) == "d", vim.inspect(lo.text))
  local st_l = OT._store_of(lo)
  OT.get_stream(lo, 507, 5)
  OT.get_stream(lo, 3, 2)
  chk("A3 a later request joins nothing and keeps the store", OT._store_of(lo) == st_l and #lo.text == 1)
  -- the text replaced from outside: the store is dropped, no stale rows
  lo.text = "replaced\nby\nhand"
  local recr = OT.get_stream(lo, 507, 5)
  chk("A4 a text replaced from outside is a new store (no stale rows)",
      OT._store_of(lo) ~= st_l and settle() == true and recr:n() == 3 and recr:row(1) == "replaced" and recr:row(3) == "hand", tostring(recr:n()))
  local lo2 = stream({ "x", "y" })
  OT.get_stream(lo2, 507, 5)
  lo2.text[#lo2.text + 1] = "z" -- the list changed behind the store's back
  local recr2 = OT.get_stream(lo2, 507, 5)
  chk("A4 a list that grew behind the store's back is a new store", settle() == true and recr2:row(1) == "xyz", recr2:row(1))
  -- appends to a list with no store, then the first request
  local ls = stream("a")
  local ls_chunks = {}
  for i = 1, 5 do ls_chunks[i] = "b" .. i .. "\n" end
  chk("A5 an output of the model's own form: a string text with no store is appended by concatenation", (function()
    for _, c in ipairs(ls_chunks) do OT.append(ls, c) end
    return ls.text == "ab1\nb2\nb3\nb4\nb5\n"
  end)(), vim.inspect(ls.text))
  -- an output whose text is nil or not text: an empty text
  local no = { output_type = "stream", name = "stdout" }
  OT.append(no, "first")
  chk("A5 an output with no text takes the first chunk as its text", no.text == "first", vim.inspect(no.text))
  local nb2 = { output_type = "stream", name = "stdout", text = vim.NIL }
  local okn = pcall(OT.append, nb2, "x")
  chk("A5 an output whose text is JSON null takes the chunk", okn and nb2.text == "x", vim.inspect(nb2.text))

  -- the request a record sends: kind 1538, 24 bytes, the store as the anchor
  local kinds = {}
  local real_ptr = native.submit_ptr
  native.submit_ptr = function(kind, req, len, anchor, ...)
    kinds[#kinds + 1] = { kind = kind, len = len, anchor = anchor }
    return real_ptr(kind, req, len, anchor, ...)
  end
  local o5 = stream("one\ntwo")
  local r5 = OT.get_stream(o5, 507, 5)
  native.submit_ptr = real_ptr
  chk("A6 a store record asks for kind 1538 with a 24-byte request and the store as its anchor",
      #kinds == 1 and kinds[1].kind == 1538 and kinds[1].len == 24 and kinds[1].anchor == OT._store_of(o5), vim.inspect(kinds))
  settle()
  -- a running job keeps its store: drop everything and collect
  do
    local big = ("row of a stream with some words in it\n"):rep(200000)
    local o6 = stream(big)
    local r6 = OT.get_stream(o6, 507, 5)
    local nrows = 200001
    o6, r6 = nil, nil
    collectgarbage(); collectgarbage()
    local waited = settle(30000)
    chk("A7 a job whose output, record and store were all dropped still completes (the job anchors its store)",
        waited == true and OT._pending() == 0)
    big = nil
  end
  -- a library without kind 1538 (ABI 1.2) asks for windows over the text
  do
    local real_ks = OT._kind_supported
    OT._kind_supported = function(k) if k == 1538 then return false end return real_ks(k) end
    OT._on_loaded(true)
    local kinds2 = {}
    local rp = native.submit_ptr
    native.submit_ptr = function(kind, ...) kinds2[#kinds2 + 1] = kind; return rp(kind, ...) end
    local o7 = stream("a\nb\nc")
    local r7 = OT.get_stream(o7, 507, 5)
    native.submit_ptr = rp
    chk("A8 a library without kind 1538: the window kind over the text, no store", #kinds2 == 1 and kinds2[1] == 1537 and r7.store == nil
        and OT._store_of(o7) == nil, vim.inspect(kinds2))
    settle()
    chk("A8 ...and the same rows", r7:n() == 3 and r7:row(2) == "b")
    OT._kind_supported = real_ks
    OT._on_loaded(true)
    local o8 = stream("a\nb\nc")
    chk("A8 the store kind is used again once the library is judged again", OT.get_stream(o8, 507, 5).store ~= nil)
    settle()
  end
  -- nostore: the test seam for the path before the stores
  OT._force("nostore")
  local o9 = stream("p\nq")
  local r9 = OT.get_stream(o9, 507, 5)
  OT._force(nil)
  chk("A9 OT._force(\"nostore\") asks for the window over the text", r9.store == nil and OT._store_of(o9) == nil and settle() == true and r9:row(2) == "q")
end

-- ── B. equality: the T5 family as Lua appends ────────────────────────────
section("B. equality with the path before the stores")
local CFGS = {
  { name = "cap 3 (head 3, tail 5)", limit = 3 },
  { name = "default cap (500)" },
  { name = "no cap (every row)", expanded = true },
}
local compared, diffs = 0, {}
local fail0, broken0, kind1538_0 = OT._stats.failures, OT._stats.broken, KINDS[1538] or 0
local function note_diff(label, why)
  if #diffs < 12 then diffs[#diffs + 1] = label .. ": " .. why end
end

-- Grows a cell's stream by chunks through apply_output_event, asks for the frame after
-- each of the steps in `at` (every step when nil) and compares it.
local function grow(label, chunks, cfg, later, at, via_append)
  -- an event joins the LAST output: with a later output the stream grows by OT.append
  if later ~= nil and later ~= "none" then via_append = true end
  local outs
  local applied = {}
  local cell
  local function lastout() return cell.outputs[1] end
  for k, chunk in ipairs(chunks) do
    applied[#applied + 1] = chunk
    if k == 1 then
      outs = { stream(chunk) }
      for _, o in ipairs((LATER[later or "none"])()) do outs[#outs + 1] = o end
      cell = apply_cfg(code(outs), cfg)
    elseif via_append then
      OT.append(lastout(), chunk)
    else
      cell.outputs = NB.apply_output_event(cell.outputs, ev(chunk))
    end
    if at == nil or at[k] then
      local joined = concat(applied)
      local l1, a1, m1 = frame(cell)
      local l2, a2, m2 = oracle(joined, "nostore", cfg, later)
      local l3, _, m3 = oracle(joined, "fallback", cfg, later)
      compared = compared + 1
      if not (eq(l1, l2) and eq(a1, a2) and eq(m1, m2)) then
        note_diff(label, ("step %d, %s, later %s: store path against the library's window: %s; colors equal %s; marks equal %s")
          :format(k, cfg.name, tostring(later), first_diff(l1, l2), tostring(eq(a1, a2)), tostring(eq(m1, m2))))
      elseif not (eq(l1, l3) and eq(m1, m3)) then
        note_diff(label, ("step %d, %s: store path against the Lua builder: %s"):format(k, cfg.name, first_diff(l1, l3)))
      end
    end
  end
end

local function rows_text(n, f) local t = {} for i = 1, n do t[i] = f(i) end return t end

if HAS_STORES then
  -- every cut of a text, as two chunks
  local function every_cut(label, text, cfgs)
    for _, cfg in ipairs(cfgs) do
      for k = 0, #text do grow(label .. " cut " .. k, { text:sub(1, k), text:sub(k + 1) }, cfg) end
    end
  end
  local ALL = CFGS
  local ONE = { CFGS[1] }
  local before = compared
  every_cut("escape", "a" .. E .. "[31;1mred" .. E .. "[0m\nb" .. E .. "[38;5;196mc" .. E .. "[38;2;1;2;3md\n" .. E .. "]0;title\7" .. "e", ALL)
  every_cut("osc", E .. "]8;;http://x" .. E .. "\\link" .. E .. "]8;;" .. E .. "\\\nz" .. E .. "[2K\nq", ONE)
  every_cut("utf8", "caf\195\169 \230\151\165\230\156\172\n\240\159\152\128 \195\169\r\n\195\169", ALL)
  every_cut("crlf", "x\r\ny\r\n\r\nz\r", ALL)
  every_cut("esc-end", "abc" .. E, ONE)
  every_cut("esc-then", E .. "[31mred" .. E .. "[0m" .. E, ONE)
  chk(("B1 every cut inside an escape, a UTF-8 character, between CR and LF and after ESC (%d frames compared)"):format(compared - before),
      #diffs == 0, diffs[1])

  -- progress frames and erases in the open piece
  before = compared
  do
    local frames = {}
    for i = 1, 30 do frames[i] = ("\r%3d%%|%s%s| %d/30"):format(math.floor(i * 100 / 30), ("#"):rep(i), (" "):rep(30 - i), i) end
    frames[#frames + 1] = "\ndone\nnext row"
    for _, cfg in ipairs(ALL) do grow("progress", frames, cfg) end
    local erased = { "abc\r", E .. "[K", "def\r", E .. "[2K", "x", "\r", "y\n", "\r  ", "\nz" }
    for _, cfg in ipairs(ALL) do grow("erase", erased, cfg) end
    local colored = {}
    for i = 1, 20 do colored[i] = E .. "[3" .. (i % 8) .. "m\rtqdm " .. i .. E .. "[39m" end
    colored[#colored + 1] = "\n"
    for _, cfg in ipairs(ONE) do grow("colored progress", colored, cfg) end
  end
  chk(("B2 the open piece with CR frames and with an erase after CR (%d frames compared)"):format(compared - before), #diffs == 0, diffs[1])

  -- a completed piece longer than 4 KiB, and a text of a piece that long
  before = compared
  do
    local long = {}
    for i = 1, 8 do long[i] = E .. "[3" .. (i % 8) .. "m" .. ("w" .. i):rep(700) .. E .. "[0m" end
    local chunks = { "head row\n" }
    for i = 1, 8 do chunks[#chunks + 1] = long[i] end
    chunks[#chunks + 1] = "\ntail row 1\ntail row 2\n"
    for _, cfg in ipairs(ALL) do grow("long piece", chunks, cfg) end
    local two = { ("a"):rep(5000), "\n", ("b"):rep(6000), "\n", "end" }
    for _, cfg in ipairs(ALL) do grow("two long pieces", two, cfg) end
    local single = { ("z"):rep(3000), ("y"):rep(3000), ("x"):rep(3000) }
    for _, cfg in ipairs(ONE) do grow("one long piece", single, cfg) end
  end
  chk(("B3 a completed piece longer than 4 KiB, in the head, hidden and in the tail (%d frames compared)"):format(compared - before),
      #diffs == 0, diffs[1])

  -- trailing blank pieces
  before = compared
  do
    local blank = { "a\n", "\n", "  \n", "\t", "\n", "\n\n", "b", "\n  \n", "\r", "\n" }
    for _, cfg in ipairs(ALL) do
      for _, later in ipairs({ "none", "blank", "text", "result", "blank_result" }) do grow("blank", blank, cfg, later) end
    end
  end
  chk(("B4 trailing blank pieces, with a later output of each kind (%d frames compared)"):format(compared - before), #diffs == 0, diffs[1])

  -- every branch of the region rule: rows added one at a time under a cap of 3 (fit 9)
  before = compared
  do
    local rows = {}
    for i = 1, 24 do rows[i] = (i % 5 == 0 and "" or ("row " .. i)) .. "\n" end
    for _, cfg in ipairs(ALL) do
      grow("region rows", rows, cfg)
      grow("region rows with blank tail", { "r1\n", "r2\n\n\n\n\n\n\n\n\n\n\n\n", "r3\n", "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n" }, cfg)
    end
    local colored = rows_text(30, function(i) return E .. "[3" .. (i % 8) .. "mcolored " .. i .. "\n" end)
    for _, cfg in ipairs(ALL) do grow("region colored (no reset)", colored, cfg) end
  end
  chk(("B5 every branch of the region rule: no tail, head and tail touching, a hidden run (%d frames compared)"):format(compared - before),
      #diffs == 0, diffs[1])

  -- a borrowed text then appended, an empty text, requests only now and then
  before = compared
  do
    local loaded = ("loaded row\n"):rep(40)
    for _, cfg in ipairs(ALL) do
      grow("borrowed", { loaded, "x\n", "y" .. E .. "[31m", "z\n", loaded }, cfg)
      grow("empty", { "", "", "a", "", "b\n", "" }, cfg)
      grow("empty then rows", { "", concat(rows_text(12, function(i) return "r" .. i .. "\n" end)) }, cfg)
    end
    -- a request after several appends (the text is a string, then a list, with no store between)
    local seven = {}
    for i = 1, 7 do seven[i] = "chunk " .. i .. "\n" end
    for _, cfg in ipairs(ALL) do grow("sparse requests", seven, cfg, "none", { [3] = true, [7] = true }) end
    -- the appends made through OT.append directly (a later output follows the stream)
    for _, cfg in ipairs(ALL) do
      for _, later in ipairs({ "blank", "text", "result" }) do grow("direct append", seven, cfg, later, nil, true) end
    end
  end
  chk(("B6 a borrowed text then appended, an empty text, requests only now and then, a later output (%d frames compared)"):format(compared - before),
      #diffs == 0, diffs[1])

  -- the carry across the 64 KiB checkpoints, with and without full resets
  before = compared
  do
    local function log(reset)
      local rows = {}
      for i = 1, 14000 do
        rows[i] = E .. "[3" .. (i % 8) .. "mrow " .. i .. " of the training log" .. (reset and (E .. "[0m") or (E .. "[39m"))
      end
      return concat(rows, "\n") .. "\n"
    end
    for _, reset in ipairs({ false, true }) do
      local text = log(reset)
      local chunks, pos, k = {}, 1, 0
      local sizes = { 7919, 70001, 3, 65536, 12345, 131071, 977 }
      while pos <= #text do
        k = k + 1
        local n = sizes[(k - 1) % #sizes + 1]
        chunks[k] = text:sub(pos, pos + n - 1)
        pos = pos + n
      end
      grow("carry " .. (reset and "with" or "without") .. " resets", chunks, CFGS[1])
      grow("carry " .. (reset and "with" or "without") .. " resets", chunks, CFGS[2])
    end
  end
  chk(("B7 the carry with and without full resets across 64 KiB checkpoints (%d frames compared)"):format(compared - before), #diffs == 0, diffs[1])

  -- the real flow: events one after another (a few hundred bytes each), a frame every few
  before = compared
  do
    local events = {}
    for i = 1, 240 do
      events[i] = (E .. "[3" .. (i % 8) .. "mepoch %d loss %.4f" .. E .. "[39m\n"):format(i, 1 / i)
    end
    local at = {}
    for i = 1, 240, 7 do at[i] = true end
    at[240] = true
    for _, cfg in ipairs({ CFGS[1], CFGS[2] }) do grow("events", events, cfg, "none", at) end
  end
  chk(("B8 240 events of one stream with a frame every seventh (%d frames compared)"):format(compared - before), #diffs == 0, diffs[1])
end

-- random texts of the row rule's tokens, cut into chunks anywhere, under every cap and with a
-- later output of every kind
if HAS_STORES then
  local before = compared
  local TOKS = { " ", "\t", "\n", "\n", "\n", "\r", "\r\n", "x", "row", "word ", "\195\169", "\230\151\165", "\8", "\0", "\127",
    E .. "[31m", E .. "[0m", E .. "[", E .. "[3", E .. "[2K", E .. "[K", E .. "[38;5;196m", E .. "[38;2;1;2;3m", E .. "[1;4m",
    E .. "]0;t\7", E .. "]8;;", E .. "]0;t" .. E .. "\\", E .. "P1", E .. "_x", E .. "(B", E, E .. "\r", E .. "\n" }
  local seed = 4242
  local function rnd(m) seed = (seed * 1103515245 + 12345) % 2147483648; return seed % m + 1 end
  local laters = { "none", "blank", "text", "result", "blank_result" }
  for round = 1, 400 do
    local parts = {}
    for k = 1, rnd(30) do parts[k] = TOKS[rnd(#TOKS)] end
    local text = concat(parts)
    local cuts = { 0, #text }
    for _ = 1, rnd(5) - 1 do cuts[#cuts + 1] = rnd(#text + 1) - 1 end
    table.sort(cuts)
    local chunks = {}
    for k = 1, #cuts - 1 do chunks[k] = text:sub(cuts[k] + 1, cuts[k + 1]) end
    grow("fuzz " .. round, chunks, CFGS[rnd(#CFGS)], laters[rnd(#laters)])
  end
  chk(("B12 400 random texts of the row rule's tokens, cut into chunks anywhere (%d frames compared)"):format(compared - before), #diffs == 0, diffs[1])
end

-- ── B (widget). the same for an Output widget ────────────────────────────
section("B. equality for an Output widget")
if HAS_STORES then
  local okJ, J = pcall(require, "jupynvim")
  local okW, W = pcall(require, "jupynvim.notebook.widgets")
  chk("B9 the plugin and the widget module load", okJ and okW, tostring(J) .. tostring(W))
  if okJ and okW then
    local saved_q = J._queue_output_sync
    J._queue_output_sync = function() end -- no deferred sync while the spec reads cells directly
    local OUTPUT_MOD = "@jupyter-widgets/output"
    local WN = 0
    local function widget_cell(model_outputs)
      WN = WN + 1
      local sid = "stream-text-spec-" .. WN
      local buf = vim.api.nvim_create_buf(false, true)
      local view = { output_type = "execute_result", execution_count = 1, metadata = vim.empty_dict(),
        data = { ["text/plain"] = "unused", [W.VIEW_MIME] = { model_id = "om", version_major = 2, version_minor = 0 } } }
      local nb = NB.create(buf, sid .. ".ipynb", sid, {
        cells = { { id = "wc", cell_type = "code", source = "wc", metadata = vim.empty_dict(), execution_count = 1, outputs = { view } } },
        widgets = { { model_id = "om", model_name = "OutputModel", model_module = OUTPUT_MOD, model_module_version = "1.0.0",
          state = { msg_id = "", outputs = model_outputs or {} }, buffers = {}, live = true } },
      })
      return nb, sid
    end
    local function out_event(sid, text)
      W.handle_event({ session_id = sid, event = { kind = "output", model_id = "om", event = ev(text) }, buffers = {} })
    end
    local wb = compared
    for _, cfg in ipairs(CFGS) do
      local cases = {
        { "widget rows", rows_text(24, function(i) return (i % 5 == 0 and "" or ("row " .. i)) .. "\n" end) },
        { "widget escape cuts", { "a" .. E .. "[31", ";1mred" .. E, "[0m\nb", "\r\n", "c\r", "d" } },
        { "widget progress", rows_text(12, function(i) return ("\r%3d%%|%s|"):format(i * 8, ("#"):rep(i)) end) },
        { "widget long piece", { ("q"):rep(3000), ("r"):rep(3000), "\nend\n" } },
        { "widget loaded text then appends", { ("loaded\n"):rep(30), "x\n", "y\n" } },
      }
      for _, c in ipairs(cases) do
        local nb, sid = widget_cell()
        local cell = nb.cells[1]
        apply_cfg(cell, cfg)
        local applied = {}
        for _, chunk in ipairs(c[2]) do
          applied[#applied + 1] = chunk
          out_event(sid, chunk)
          local joined = concat(applied)
          local l1, a1, m1 = frame(cell)
          local l2, a2, m2 = oracle(joined, "nostore", cfg)
          local l3, _, m3 = oracle(joined, "fallback", cfg)
          compared = compared + 1
          if not (eq(l1, l2) and eq(a1, a2) and eq(m1, m2)) then
            note_diff(c[1], ("%s: widget against the library's window: %s; colors equal %s; marks equal %s")
              :format(cfg.name, first_diff(l1, l2), tostring(eq(a1, a2)), tostring(eq(m1, m2))))
          elseif not (eq(l1, l3) and eq(m1, m3)) then
            note_diff(c[1], ("%s: widget against the Lua builder: %s"):format(cfg.name, first_diff(l1, l3)))
          end
        end
        -- the model's stream is one output that kept its text as chunks
        NB.remove(nb.buf)
        pcall(vim.api.nvim_buf_delete, nb.buf, { force = true })
      end
    end
    -- an Output widget whose stream is followed by another output: the stream grows by OT.append
    -- (an event joins the last output only), the later output decides about the trailing blank rows
    do
      local rows = rows_text(20, function(i) return (i % 4 == 0 and "" or ("row " .. i)) .. "\n" end)
      rows[#rows + 1] = "\n\n\n\n\n\n\n\n\n\n\n\n"
      for _, cfg in ipairs({ CFGS[1], CFGS[2] }) do
        for _, later in ipairs({ "blank", "text" }) do
          local nb, sid = widget_cell({ stream(rows[1]), LATER[later]()[1] })
          local cell = nb.cells[1]
          apply_cfg(cell, cfg)
          local applied = { rows[1] }
          for k = 1, #rows do
            if k > 1 then
              applied[#applied + 1] = rows[k]
              OT.append(W.get(sid, "om").state.outputs[1], rows[k])
              cell._widget_rev = (cell._widget_rev or 0) + 1
            end
            local joined = concat(applied)
            local l1, a1, m1 = frame(cell)
            local l2, a2, m2 = oracle(joined, "nostore", cfg, later)
            compared = compared + 1
            if not (eq(l1, l2) and eq(a1, a2) and eq(m1, m2)) then
              note_diff("widget later", ("step %d, %s, later %s: widget against the library's window: %s"):format(k, cfg.name, later, first_diff(l1, l2)))
            end
          end
          NB.remove(nb.buf)
          pcall(vim.api.nvim_buf_delete, nb.buf, { force = true })
        end
      end
    end
    -- a saved Output widget (outputs that arrive whole, text as a list of lines) then an event
    do
      local lines = rows_text(40, function(i) return "saved line " .. i .. "\n" end)
      local nb, sid = widget_cell({ { output_type = "stream", name = "stdout", text = lines } })
      local cell = nb.cells[1]
      local cfg = CFGS[1]
      apply_cfg(cell, cfg)
      local joined = concat(lines)
      local l1, a1, m1 = frame(cell)
      local l2, a2, m2 = oracle(joined, "nostore", cfg)
      chk("B10 an Output widget whose text arrived as a list of lines shows the rows of the joined text",
          eq(l1, l2) and eq(a1, a2) and eq(m1, m2), first_diff(l1, l2))
      out_event(sid, "appended after load\n")
      joined = joined .. "appended after load\n"
      l1, a1, m1 = frame(cell)
      l2, a2, m2 = oracle(joined, "nostore", cfg)
      chk("B10 ...and after an event is appended to it", eq(l1, l2) and eq(a1, a2) and eq(m1, m2), first_diff(l1, l2))
      NB.remove(nb.buf)
      pcall(vim.api.nvim_buf_delete, nb.buf, { force = true })
    end
    J._queue_output_sync = saved_q
  end
  chk(("B11 an Output widget's stream, appended through the widget's own event path (%d frames compared in all)"):format(compared),
      #diffs == 0, diffs[1])
  chk("B13 the frames above were built by kind 1538 jobs (at least one per frame compared) and none failed or was refused",
      (KINDS[1538] or 0) - kind1538_0 >= compared and OT._stats.failures == fail0 and OT._stats.broken == broken0,
      ("kind 1538 jobs %d, frames %d, failures %d, refused %d"):format((KINDS[1538] or 0) - kind1538_0, compared,
        OT._stats.failures - fail0, OT._stats.broken - broken0))
end

-- ── C. the members of the rule ───────────────────────────────────────────
section("C. the members: _more_after, last_byte, the key, prefetch, _stream_rows")
if HAS_STORES then
  -- OT.stream_shows_text answers as `not is_blank(joined text)`, from the record when its doc
  -- is there and from a scan when it is not
  local E_ = E
  local TOK = { " ", "\t", "\v", "\f", "\n", "\r", "\r\n", "x", "\195\169", "\8", "\0", "\127",
    E_ .. "[31m", E_ .. "[", E_ .. "[3", E_ .. "[2K", E_ .. "[38;5;196m", E_ .. "[ q", E_ .. "[3\r",
    E_ .. "]0;t\7", E_ .. "]8;;", E_ .. "]0;t" .. E_ .. "\\", E_ .. "]0;\r", E_ .. "P1", E_ .. "_x", E_ .. "^",
    E_ .. "\\", E_ .. "(B", E_ .. "(", E_ .. "(\r", E_, E_ .. "\r", E_ .. E_, E_ .. "\n", E_ .. "\t" }
  local seed = 987
  local function rnd(m) seed = (seed * 1103515245 + 12345) % 2147483648; return seed % m + 1 end
  local bad, n_blank, n_show = {}, 0, 0
  for round = 1, 3000 do
    local parts = {}
    for k = 1, rnd(12) - 1 do parts[k] = TOK[rnd(#TOK)] end
    local t = concat(parts)
    local want = not OT.is_blank(t)
    if want then n_show = n_show + 1 else n_blank = n_blank + 1 end
    -- chunks: cut the text at two places
    local a, b = rnd(#t + 1) - 1, rnd(#t + 1) - 1
    if a > b then a, b = b, a end
    local forms = {
      { "string", stream(t) },
      { "list", stream({ t:sub(1, a), t:sub(a + 1, b), t:sub(b + 1) }) },
    }
    for _, f in ipairs(forms) do
      local o = f[2]
      -- no record yet: the scan
      local got = OT.stream_shows_text(o)
      if got ~= want and #bad < 5 then bad[#bad + 1] = { form = f[1], state = "no record", t = t, want = want } end
      -- the record's doc arrived
      OT.get_stream(o, 507, 5)
      settle()
      got = OT.stream_shows_text(o)
      if got ~= want and #bad < 5 then bad[#bad + 1] = { form = f[1], state = "doc", t = t, want = want } end
    end
  end
  chk(("C1 OT.stream_shows_text is `not is_blank(text)` on 3,000 generated texts, as a string and as chunks, with no record and with the doc (%d show, %d blank)")
      :format(n_show, n_blank), #bad == 0 and n_show > 200 and n_blank > 200, vim.inspect(bad))

  -- the record of another length is not the text's: a stale doc never answers
  do
    local o = stream("   ")
    OT.get_stream(o, 507, 5)
    settle()
    local before_ = OT.stream_shows_text(o)
    OT.append(o, "now text")
    local after_ = OT.stream_shows_text(o)
    chk("C2 after an append the answer is the grown text's, not the arrived record's", before_ == false and after_ == true, tostring(before_) .. tostring(after_))
    -- a stale record that says the text shows, and a stale one that says it has no byte
    local o2 = stream("abc")
    OT.get_stream(o2, 507, 5)
    settle()
    local shows1 = OT.stream_shows_text(o2)
    OT.append(o2, "\r   ") -- a carriage return and spaces overwrite the row with blanks
    local shows2 = OT.stream_shows_text(o2)
    local o3 = stream("")
    OT.get_stream(o3, 507, 5)
    settle()
    local shows3 = OT.stream_shows_text(o3)
    OT.append(o3, "x")
    local shows4 = OT.stream_shows_text(o3)
    chk("C2 a record that said the text shows does not say so after an append that blanks it, nor one that said it was empty after the first byte",
        shows1 == true and shows2 == false and shows3 == false and shows4 == true,
        vim.inspect({ shows1, shows2, shows3, shows4 }))
  end

  -- _more_after through a cell: a later stream, blank or not, as a string and as chunks
  do
    local function more(outs, i) return NB._more_after(outs, i) end
    local function pair(first, second_text)
      return { stream(first), stream(second_text, "stderr") }
    end
    local o1 = pair("a", "  \n\t")
    chk("C3 _more_after: a later blank stream shows nothing", more(o1, 1) == false)
    local o2 = pair("a", { "  ", "\n", "x" })
    chk("C3 _more_after: a later stream as chunks that shows text", more(o2, 1) == true)
    NB.prefetch(code(o2))
    settle()
    chk("C3 ...and after its doc arrived", more(o2, 1) == true and OT._stats.fallback_docs >= 0)
    local o3 = pair("a", { "abc\r", "   " })
    NB.prefetch(code(o3))
    settle()
    chk("C3 a later stream `abc\\r   ` is blank (the doc says the last row has a visible byte, the scan reads it blank)", more(o3, 1) == false)
    chk("C3 a vim.NIL in the list shows nothing", more({ vim.NIL }, 0) == false)
  end

  -- OT.last_byte
  chk("C4 OT.last_byte: a string, chunks with empty ones last, an empty text and no text",
      OT.last_byte(stream("ab\n")) == 10 and OT.last_byte(stream({ "ab", "c\n", "", "" })) == 10 and OT.last_byte(stream({ "ab", "" })) == 98
      and OT.last_byte(stream("")) == nil and OT.last_byte(stream({})) == nil and OT.last_byte({ output_type = "stream" }) == nil)

  -- _out_key never repeats for a changed text, also when the store joins the chunks
  do
    local cell = code({ stream({ "a\n", "b\n", "c\n" }) })
    local l0 = NB.output_lines(cell) -- joins the three chunks into one, makes the store
    OT.append(cell.outputs[1], "d\n")
    OT.append(cell.outputs[1], "e\n")
    local l1 = NB.output_lines(cell)
    chk("C5 the memo of a cell whose chunks the store joined does not answer for the text after two more appends (the key moves with the text)",
        eq(l0, { "  a", "  b", "  c" }) and eq(l1, { "  a", "  b", "  c", "  d", "  e" }), vim.inspect(l1))
    -- the key is the same before and after the build that makes the store (a memo entry that
    -- is not the cell's own right after its build would repaint and rebuild for nothing)
    for _, text in ipairs({ "one\ntwo", { "one\n", "two" } }) do
      local c3 = code({ stream(text) })
      local lines = NB.output_lines(c3)
      local e = NB._peek(c3)
      chk("C5 the memo entry is current right after the first build (" .. (type(text) == "table" and "chunks" or "a string") .. ")",
          e ~= nil and e.lines == lines and OT._store_of(c3.outputs[1]) ~= nil)
    end
    local keys = {}
    local c2 = code({ stream("x\n") })
    local bad_key
    for i = 1, 60 do
      local before_k = OT.text_key(c2.outputs[1])
      OT.get_stream(c2.outputs[1], 507, 5) -- a store from the first request on
      OT.append(c2.outputs[1], "row " .. i .. "\n")
      local k = OT.text_key(c2.outputs[1])
      if keys[k] then bad_key = i end
      keys[k] = true
    end
    chk("C5 OT.text_key never repeats over 60 appends", bad_key == nil, tostring(bad_key))
  end

  -- a stream output with no text (nothing, JSON null) shows what an empty text shows
  do
    local want = NB.output_lines(code({ stream("") }))
    local none = NB.output_lines(code({ { output_type = "stream", name = "stdout" } }))
    local null = NB.output_lines(code({ { output_type = "stream", name = "stdout", text = vim.NIL } }))
    chk("C7 a stream output with no text, or a JSON null text, shows what an empty text shows", eq(none, want) and eq(null, want),
        vim.inspect({ want, none, null }))
    local okm = pcall(NB._more_after, { stream("a"), { output_type = "stream", name = "stderr" } }, 1)
    chk("C7 _more_after reads a later stream with no text", okm)
  end

  -- _stream_rows takes the output when it is a stream output, the text when it is not
  do
    local o = stream({ "r1\n", "r2\n", "r3\n" })
    local rows, mark, hidden, refs = NB._stream_rows(nil, nil, nil, o)
    chk("C6 _stream_rows(nil, cap, more, o) reads the output's text", eq(rows, { "r1", "r2", "r3" }) and mark == nil and #refs == 3, vim.inspect(rows))
    local rows2 = NB._stream_rows("r1\nr2\nr3\n", nil, nil, {})
    chk("C6 _stream_rows(text, cap, more, {}) still takes the text it is given", eq(rows2, { "r1", "r2", "r3" }), vim.inspect(rows2))
    local cap = { head = 2, tail = 1, fit = 4 }
    local big = {}
    for i = 1, 20 do big[i] = "line " .. i .. "\n" end
    local ob = stream(big)
    local r3, m3, h3 = NB._stream_rows(nil, cap, function() return false end, ob)
    chk("C6 under a cap: the first rows, the marker, the last row",
        #r3 == 4 and m3 == 3 and h3 == 17 and r3[1] == "line 1" and r3[2] == "line 2" and r3[4] == "line 20", vim.inspect({ r3, m3, h3 }))
  end
end

-- ── D. B4: a 50 MB stream output (CO-04) ─────────────────────────────────
section("D. B4: a 50 MB stream output")
local function fifty_mb(row)
  local N = 2000000
  local parts, k = {}, 0
  local rows = {}
  for i = 1, N do
    rows[i] = row(i)
    if i % 4096 == 0 then k = k + 1; parts[k] = concat(rows, "\n", i - 4095, i) end
  end
  local rest_from = k * 4096 + 1
  if rest_from <= N then k = k + 1; parts[k] = concat(rows, "\n", rest_from, N) end
  rows = nil
  local TEXT = concat(parts, "\n")
  parts = nil
  collectgarbage()
  return TEXT, N
end
-- the B2e log of outtext_spec: a color set field by field, never a full reset
local TEXT, N = fifty_mb(function(i) return "\27[3" .. (i % 8) .. "mrow " .. i .. " text\27[39m" end)
chk(("the log is %d MB of %d colored rows with no full reset"):format(math.floor(#TEXT / 1e6), N), #TEXT >= 50e6, #TEXT)
local function percentile(sorted, p)
  local i = math.max(1, math.min(#sorted, math.ceil(#sorted * p)))
  return sorted[i]
end

-- The 4 KiB chunks that continue the log: rows N + 1 on, cut every 4096 bytes wherever that falls.
local APPENDS = 100
local CHUNKS
do
  local rows = {}
  for i = 1, 16000 do rows[i] = "\27[3" .. ((N + i) % 8) .. "mrow " .. (N + i) .. " text\27[39m" end
  local more = "\n" .. concat(rows, "\n")
  CHUNKS = {}
  for k = 1, APPENDS do CHUNKS[k] = more:sub((k - 1) * 4096 + 1, k * 4096) end
end

do
  -- (a) growing by 4 KiB appends
  local frames_ms, build_ms, appended = {}, {}, nil
  local function measure_a()
    frames_ms, build_ms = {}, {}
    local cell = code({ stream(TEXT) })
    -- the first build of the loaded text (not part of the budget)
    local t_first = hrtime()
    NB.prefetch(cell)
    settle()
    NB.output_lines(cell)
    local first_ms = (hrtime() - t_first) / 1e6
    -- the first frame after a long wait: nothing more to do than a window over an append
    collectgarbage()
    local joined_before = BIG_JOINS
    for k = 1, APPENDS do
      local t0 = hrtime()
      cell.outputs = NB.apply_output_event(cell.outputs, ev(CHUNKS[k]))
      NB.prefetch(cell)
      local t1 = hrtime()
      settle()
      local t2 = hrtime()
      NB.output_lines(cell)
      local t3 = hrtime()
      frames_ms[k] = (t3 - t0) / 1e6
      build_ms[k] = (t2 - t1) / 1e6
    end
    appended = { cell = cell, joins = BIG_JOINS - joined_before, first_ms = first_ms }
    local fs, bs = { unpack(frames_ms) }, { unpack(build_ms) }
    table.sort(fs)
    table.sort(bs)
    local med, p95 = percentile(fs, 0.5), percentile(fs, 0.95)
    local bmed, bp95 = percentile(bs, 0.5), percentile(bs, 0.95)
    local lim = L(2)
    local ok = med <= lim and p95 <= lim and bmed <= lim and bp95 <= lim
    return ok, ("frame median %.3f ms p95 %.3f ms max %.3f ms, worker wait median %.3f p95 %.3f ms (limit %g ms each%s; first build of the loaded text %.1f ms)")
      :format(med, p95, fs[#fs], bmed, bp95, lim, MF.note(), first_ms)
  end
  budget("D1 B4(a) a 50 MB stream growing by 4 KiB appends: the time per frame and the worker time per build", measure_a)
  chk("D1 B4(a) no frame joined a megabyte of text or made a Lua doc of it", appended and appended.joins == 0, appended and appended.joins)
  -- (c) the rows, byte-equal to the Lua builder's
  if appended then
    local cell = appended.cell
    local l1, a1, m1 = NB.output_lines(cell), NB.output_ansi(cell), NB.output_marks(cell)
    local joined = text_of(cell.outputs[1])
    chk("D3 B4(c) the text after the appends is the log and the chunks", #joined == #TEXT + APPENDS * 4096 and joined:sub(1, #TEXT) == TEXT)
    OT._force("fallback")
    local c2 = code({ stream(joined) })
    local l2, m2 = NB.output_lines(c2), NB.output_marks(c2)
    OT._force(nil)
    chk("D3 B4(c) the rows of the grown cell are byte for byte the Lua builder's rows of the joined text", eq(l1, l2) and eq(m1, m2),
        first_diff(l1, l2))
    OT._force(OLD)
    local c3 = code({ stream(joined) })
    local l3, a3 = frame(c3)
    OT._force(nil)
    chk("D3 B4(c) ...and the colors of those rows are the library window's over the joined text", eq(l1, l3) and eq(a1, a3), first_diff(l1, l3))
    chk("D3 B4(c) the cell shows 500 rows, the marker with the hidden count of the whole text, and 5 rows",
        l1[501]:find("lines hidden", 1, true) ~= nil and #l1 == 506, tostring(l1[501]))
  end
  appended = nil
  collectgarbage(); collectgarbage()

  -- (b) loaded: a string, and a list of chunks (a text a store has not joined yet)
  local function rebuild_ms(cell)
    local ts = {}
    for k = 1, 21 do
      cell._widget_rev = (cell._widget_rev or 0) + 1
      local t0 = hrtime()
      NB.output_lines(cell)
      ts[k] = (hrtime() - t0) / 1e6
    end
    table.sort(ts)
    return ts[11], ts[#ts]
  end
  local function measure_b_string()
    local cell = code({ stream(TEXT) })
    NB.prefetch(cell)
    settle()
    NB.output_lines(cell)
    local med, max = rebuild_ms(cell)
    return med <= L(2), ("median %.3f ms of 21 rebuilds (max %.3f ms), limit %g ms%s"):format(med, max, L(2), MF.note())
  end
  budget("D2 B4(b) a loaded 50 MB stream: the cell's lines with its doc arrived (a string text)", measure_b_string)
  local pieces = {}
  do
    local pos, k = 1, 0
    while pos <= #TEXT do k = k + 1; pieces[k] = TEXT:sub(pos, pos + 4095); pos = pos + 4096 end
  end
  local function measure_b_list()
    local copy = {} -- a fresh list each try: the first request joins it
    for i = 1, #pieces do copy[i] = pieces[i] end
    local cell = code({ stream(copy) })
    local j0 = BIG_JOINS
    local t0 = hrtime()
    NB.prefetch(cell)
    settle()
    NB.output_lines(cell)
    local first_ms = (hrtime() - t0) / 1e6
    local joins = BIG_JOINS - j0
    local med, max = rebuild_ms(cell)
    local j1 = BIG_JOINS
    local more = NB._more_after({ stream("a"), cell.outputs[1] }, 1)
    local pre = hrtime()
    for _ = 1, 20 do NB.prefetch(cell) end
    local pre_ms = (hrtime() - pre) / 1e6 / 20
    local mpre = hrtime()
    for _ = 1, 20 do NB._more_after({ stream("a"), cell.outputs[1] }, 1) end
    local more_ms = (hrtime() - mpre) / 1e6 / 20
    local rows = hrtime()
    for _ = 1, 20 do NB._stream_rows(nil, { head = 500, tail = 5, fit = 506 }, function() return false end, cell.outputs[1]) end
    local rows_ms = (hrtime() - rows) / 1e6 / 20
    local later = BIG_JOINS - j1
    local ok = med <= L(2) and joins <= 1 and later == 0 and pre_ms <= L(1) and more_ms <= L(1) and rows_ms <= L(2) and more == true
    return ok, ("lines median %.3f ms (max %.3f), the first request joined %d time(s) in %.1f ms, later joins %d, prefetch %.3f ms, _more_after %.3f ms, _stream_rows %.3f ms (limits %g, %g, %g, %g ms%s)")
      :format(med, max, joins, first_ms, later, pre_ms, more_ms, rows_ms, L(2), L(1), L(1), L(2), MF.note())
  end
  budget("D2 B4(b) a loaded 50 MB stream as a list of 4 KiB chunks: joined once, then no whole-text read per frame", measure_b_list)
  pieces = nil
  collectgarbage(); collectgarbage()
end

-- ── E. B5: the 52 MB log, carry cached, no full reset (G1-148, G1-153) ───
section("E. B5: the carry of a 52 MB log with no full reset")
do
  -- the full build the bound is a tenth of (outtext_spec B2e's explicit call, best of 3)
  local function full_build_ms()
    local best = math.huge
    for _ = 1, 3 do
      local t0 = hrtime()
      local st, buf = native.call_raw(1536, TEXT)
      local dt = (hrtime() - t0) / 1e6
      if buf ~= nil then native.free(buf) end
      if st ~= 0 then return nil end
      best = math.min(best, dt)
    end
    return best
  end
  local full_ms = full_build_ms()
  chk("E0 the full build of the log (kind 1536) succeeds", full_ms ~= nil)
  full_ms = full_ms or 1
  io.write(("  full build %.2f ms, a tenth of it %.2f ms\n"):format(full_ms, full_ms / 10))

  local function build_ms_of(cell)
    local t0 = hrtime()
    NB.prefetch(cell)
    settle()
    return (hrtime() - t0) / 1e6
  end
  local cell, subs0
  local function measure_first()
    cell = code({ stream(TEXT) })
    local ms = build_ms_of(cell)
    NB.output_lines(cell)
    return true, ("the first build of the loaded log %.2f ms (the carry is read once)"):format(ms)
  end
  budget("E1 B5 the loaded log is built", measure_first)

  budget("E2 B5 built again with the same cap: no new build, at most a tenth of the full build", function()
    subs0 = OT._stats.submits
    local ms = build_ms_of(cell)
    local l = NB.output_lines(cell)
    return ms <= full_ms / 10 and OT._stats.submits == subs0 and #l == 506,
      ("%.3f ms (limit %.2f ms), jobs submitted %d"):format(ms, full_ms / 10, OT._stats.submits - subs0)
  end)

  budget("E3 B5 another cap on the same loaded log (the carry is cached): at most a tenth of the full build", function()
    local worst = 0
    for _, limit in ipairs({ 100, 10, 1000, 30 }) do
      cell._output_limit = limit
      local ms = build_ms_of(cell)
      NB.output_lines(cell)
      worst = math.max(worst, ms)
    end
    cell._output_limit = nil
    return worst <= full_ms / 10, ("worst of four caps %.3f ms (limit %.2f ms)"):format(worst, full_ms / 10)
  end)

  budget("E4 B5 one row appended, built again, 30 times: every build at most a tenth of the full build", function()
    local worst, sum = 0, 0
    local row = "\27[3%dmrow %d text\27[39m\n"
    local joins0 = BIG_JOINS
    for k = 1, 30 do
      cell.outputs = NB.apply_output_event(cell.outputs, ev(row:format(k % 8, N + k)))
      local ms = build_ms_of(cell)
      NB.output_lines(cell)
      worst = math.max(worst, ms)
      sum = sum + ms
    end
    return worst <= full_ms / 10 and BIG_JOINS == joins0,
      ("worst %.3f ms, mean %.3f ms (limit %.2f ms), whole-text joins %d"):format(worst, sum / 30, full_ms / 10, BIG_JOINS - joins0)
  end)

  local l1, a1 = NB.output_lines(cell), NB.output_ansi(cell)
  local joined = text_of(cell.outputs[1])
  OT._force(OLD)
  local c2 = code({ stream(joined) })
  local l2, a2 = frame(c2)
  OT._force(nil)
  chk("E5 B5 the rows and the colors after the appends are the window's over the joined log", eq(l1, l2) and eq(a1, a2), first_diff(l1, l2))
  local last = l1[#l1]
  chk("E5 ...the last row is the last row appended, with the color the hidden rows leave", last == ("  row %d text"):format(N + 30)
      and a1[#l1] ~= nil, tostring(last))
  cell, joined, c2 = nil, nil, nil
  collectgarbage(); collectgarbage()
end

-- ── F. the library unloaded ──────────────────────────────────────────────
section("F. OT._force(\"fallback\")")
if HAS_STORES then
  local texts = {
    ("alpha\n"):rep(40) .. "last",
    "a" .. E .. "[31mred" .. E .. "[0m\r\nb\r\rc\n",
    ("x"):rep(5000) .. "\n\n\n",
  }
  for _, cfg in ipairs(CFGS) do
    local sub0 = OT._stats.submits
    OT._force("fallback")
    local fb = {}
    for i, text in ipairs(texts) do
      -- grown the way events grow it, with no library
      local cell = apply_cfg(code({ stream(text:sub(1, 10)) }), cfg)
      cell.outputs = NB.apply_output_event(cell.outputs, ev(text:sub(11)))
      NB.prefetch(cell)
      fb[i] = { NB.output_lines(cell), NB.output_marks(cell), OT._store_of(cell.outputs[1]) }
    end
    local submitted = OT._stats.submits - sub0
    OT._force(nil)
    local same, whynot = true, nil
    for i, text in ipairs(texts) do
      local cell = apply_cfg(code({ stream(text:sub(1, 10)) }), cfg)
      cell.outputs = NB.apply_output_event(cell.outputs, ev(text:sub(11)))
      local l, _, m = frame(cell)
      if not (eq(l, fb[i][1]) and eq(m, fb[i][2])) then same, whynot = false, first_diff(l, fb[i][1]) end
    end
    chk(("F1 %s: with the library unloaded nothing is submitted, no store is made and the rows are the store path's"):format(cfg.name),
        same and submitted == 0 and fb[1][3] == nil and fb[2][3] == nil and fb[3][3] == nil, tostring(whynot) .. " submitted " .. submitted)
  end
end

NB.max_output_lines = 500
table.concat = real_concat
finish()
