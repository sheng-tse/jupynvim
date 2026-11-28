-- The output text records seen from Lua: lua/jupynvim/notebook/outtext.lua,
-- which turns the text of a notebook output into rows (escape sequences and
-- carriage returns resolved) and color spans. Every production build is a
-- job of libjupynvim's pool (kind 1536 for every row, kind 1537 for the rows
-- a capped output shows: head, tail), asked for through OT.get and read from
-- the record when the doc has arrived; until then, and with no library, the
-- Lua builder gives the same rows (and no spans).
--
--   nvim --headless -u NONE -c "luafile tests/spec/outputs/outtext_spec.lua" -c "cquit 3"
--
-- A  the library: ready (never loaded on the UI thread by a first get), kinds
--    1536 and 1537, the request size 24, the generation, on_ready, warm, a
--    record made before the library was ready that submits once it is; the
--    window kind used only when 1537 is built and the request is 24 bytes
-- B  canonical rows through both builders (full and window records): the row
--    rule of the Rust builder's own tests, spans, the Status repr, the blank
--    flag (a vertical tab is blank)
-- C  the corpus (tests/fixtures/ansi/corpus.json: kernel captures and hand
--    written forms): full and window records for seven (head, tail) pairs,
--    equal rows on every row a record has, equal n and last, the window
--    header equal to OT.region, the Lua builder's has equal; the carry cases
--    of the hidden rows' colors
-- D  fuzz: 20,000 random strings, every ESC followed by one or two bytes of a
--    41-byte alphabet, every string of up to four row rule tokens (with and
--    without backspaces) and 5,000 strings of backspaces, full and
--    window records, zero differences
-- E  cache and memory (one record per key, two per output and slot, spans
--    only after arrival, no output without a record cached, the jobs'
--    arguments, the window request alive until the library copied it, live
--    buffers back to baseline, a doc's accessors holding its buffer), E2 a
--    doc that breaks an invariant
-- F  failures: a job the library refuses, the forced Lua builder
-- G  budgets B2, B2b, B2d's T2 part and B2e (also on a store: the 52 MB log as a stream
--    output that grows, every build after the first at most a tenth of the full build)
-- H  50 records at once, on_doc once per tick and never for a failure, the
--    wait for a large text (from OT.AWAIT_MIN bytes on), spans never waiting,
--    call counters
--
-- Spans are lists of { start, stop, groups } (byte columns, 0-based, end
-- exclusive); groups is the list of highlight group names that
-- lua/jupynvim/notebook/ansi.lua makes of the span's style, and the checks
-- below name them (JupynvimAnsiF_i1 for color 1, JupynvimAnsiA_1 for bold).
--
-- It needs the library, which section 1 of tests/run_all.sh builds: cd core
-- && cargo build --release. A missing one is a failure, never a skip.

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
local function finish()
  if fails == 0 then
    io.write("\nALL OUTTEXT CHECKS PASSED\n")
    vim.cmd("qa!")
  else
    io.write(("\n%d OUTTEXT CHECKS FAILED\n"):format(fails))
    vim.cmd("cquit 1")
  end
end
local function section(title) io.write("\n-- " .. title .. "\n") end

local REPO = vim.fn.getcwd()
vim.opt.runtimepath:prepend(REPO)
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path
local EXT = jit.os == "OSX" and "dylib" or "so"
local LIB = REPO .. "/core/target/release/libjupynvim." .. EXT
local FX = REPO .. "/tests/fixtures/ansi/"

local ffi = require("ffi")
local bit = require("bit")
local hrtime = vim.uv.hrtime
local E = "\27"
local function esc(s) return (s:gsub("<E>", E)) end

-- ── the JIT ──────────────────────────────────────────────────────────────
-- Section G assumes LuaJIT's compiler. jit.status() can say on while this
-- process compiles nothing: Neovim 0.11.5's LuaJIT on arm64 macOS sometimes
-- cannot get memory for machine code, every trace then aborts, and the
-- budget would time the interpreter. A fresh hot loop must finish a trace;
-- when it does not, the whole spec runs again in a fresh Neovim, up to three
-- tries (JNV_OUTTEXT_SPEC_FAKE_NOMCODE=1 makes the first try report none).
do
  local TRY = tonumber(os.getenv("JNV_OUTTEXT_SPEC_TRY") or "1") or 1
  local stops, reason = 0, nil
  local okv, vmdef = pcall(require, "jit.vmdef")
  local function on_trace(what, _, _, _, otr, oex)
    if what == "stop" then
      stops = stops + 1
    elseif what == "abort" and not reason then
      local f = okv and type(vmdef) == "table" and type(vmdef.traceerr) == "table" and vmdef.traceerr[otr]
      local okf, text = pcall(string.format, tostring(f or "trace error %s"), oex or otr)
      reason = okf and text or tostring(f)
    end
  end
  jit.attach(on_trace, "trace")
  local okl, err = pcall(function() load("local a = 0 for i = 1, 100000 do a = a + i % 7 end return a")() end)
  jit.attach(on_trace)
  local mcode, why = okl and stops > 0, okl and (reason or "no trace started") or ("the probe failed: " .. tostring(err))
  if os.getenv("JNV_OUTTEXT_SPEC_FAKE_NOMCODE") == "1" and TRY == 1 then
    mcode, why = false, "JNV_OUTTEXT_SPEC_FAKE_NOMCODE=1"
  end
  if not mcode and TRY < 3 then
    io.write(("this LuaJIT compiled no machine code in this process (%s); running the whole spec again"
      .. " in a fresh Neovim (try %d of 3)\n"):format(why, TRY + 1))
    local r = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-c", "luafile " .. REPO .. "/tests/spec/outputs/outtext_spec.lua",
      "-c", "cquit 3" }, { cwd = REPO, env = { JNV_OUTTEXT_SPEC_TRY = tostring(TRY + 1) }, text = true }):wait(900000)
    io.write(r.stdout or "")
    if (r.stderr or "") ~= "" then io.stderr:write(r.stderr) end
    if r.code == 0 then vim.cmd("qa!") else vim.cmd("cquit " .. tostring(r.code)) end
    return
  end
  chk("this process compiles machine code (a fresh hot loop finished a trace)", mcode, why)
end

-- ── A. the library ───────────────────────────────────────────────────────
section("A. the library")
chk("the library is built (" .. LIB .. ")", vim.uv.fs_stat(LIB) ~= nil, "build it: cd core && cargo build --release")
local okO, OT = pcall(require, "jupynvim.notebook.outtext")
chk("require(\"jupynvim.notebook.outtext\") works", okO and type(OT) == "table", OT)
if not okO or type(OT) ~= "table" then finish() return end
local native = require("jupynvim.native")
local NS = debug.getregistry().jupynvim_native
chk("M.KIND is 1536 and M.KIND_WINDOW is 1537", OT.KIND == 1536 and native.KIND.OUTTEXT == 1536 and OT.KIND_WINDOW == 1537
    and native.KIND.OUTTEXT_WINDOW == 1537, ("%s %s"):format(tostring(OT.KIND), tostring(OT.KIND_WINDOW)))
chk("the large text bounds are 65536 bytes and 100 ms", OT.AWAIT_MIN == 65536 and OT.AWAIT_LARGE_MS == 100,
    ("%s %s"):format(tostring(OT.AWAIT_MIN), tostring(OT.AWAIT_LARGE_MS)))
chk("nothing is ready at require", OT.native_ready() == false and OT.gen() == 0, ("ready %s gen %s"):format(tostring(OT.native_ready()), tostring(OT.gen())))
chk("the records API is there", type(OT.get) == "function" and type(OT.prefetch) == "function" and type(OT.await) == "function"
    and type(OT.on_doc) == "function" and type(OT.rows) == "function" and type(OT.is_blank) == "function"
    and type(OT.region) == "function" and type(OT._stats) == "table")
if type(OT.get) ~= "function" or type(OT.await) ~= "function" or type(OT.region) ~= "function" then
  io.write("the records API (OT.get, OT.await, OT.region) is missing; nothing further can run\n")
  finish()
  return
end

-- A first get must not load the library on the UI thread: it starts the load
-- (warm) and answers with the Lua builder, and submits nothing.
local early_o, early_text, early_rec = {}, esc("<E>[31mred<E>[0m"), nil
do
  early_rec = OT.get(early_o, "s", early_text)
  chk("a first get before the library is ready has no doc and no job", early_rec.doc == nil and early_rec.job == nil)
  chk("and gives the rows from the Lua builder, no spans", early_rec:n() == 1 and early_rec:row(1) == "red" and early_rec:has(1) == true
      and early_rec:last() == 1 and early_rec:spans(1) == nil, early_rec:row(1))
  chk("no job was submitted", OT._stats.submits == 0 and OT._pending() == 0, OT._stats.submits)
  chk("the first get did not load the library (it starts the load away from the UI thread)",
      native.status().state == "unloaded", native.status().state)
  chk("OT.await with nothing pending is true at once", OT.await(0) == true)
end

local fired = 0
local function on_ready_fn() fired = fired + 1 end
OT.on_ready(function() error("an on_ready function that fails") end)
OT.on_ready(on_ready_fn)
OT.on_ready(on_ready_fn)
OT.warm()
OT.warm()
chk("the library becomes ready (_wait_ready)", OT._wait_ready(10000) == true, vim.inspect(native.status()))
chk("native_ready() is true", OT.native_ready() == true)
chk("the generation went up", OT.gen() >= 1, OT.gen())
chk("an on_ready function ran once, though it was registered twice and another one before it failed", fired == 1, fired)
local gen1 = OT.gen()
OT.warm()
OT._wait_ready(100)
chk("warm() again changes nothing (generation, callbacks)", OT.gen() == gen1 and fired == 1, ("gen %d fired %d"):format(OT.gen(), fired))
chk("the library supports kinds 1536 and 1537 at ABI 1.2", native.has_abi(2) and tonumber(native.lib().jnv_kind_supported(1536)) == 1
    and tonumber(native.lib().jnv_kind_supported(1537)) == 1)
chk("the request struct is 24 bytes", ffi.sizeof("jnv_outtext_req") == 24, ffi.sizeof("jnv_outtext_req"))
do
  local ok = pcall(OT.on_ready, "not a function")
  chk("on_ready ignores a value that is not a function", ok)
end
do
  -- the record made before the library was ready submits when it is asked for again
  local again = OT.get(early_o, "s", early_text)
  chk("the same key gives the same record after the library became ready", rawequal(again, early_rec))
  chk("which now has a job", again.job ~= nil and OT._stats.submits == 1 and OT._pending() == 1, OT._stats.submits)
  chk("the job arrives (OT.await)", OT.await(5000) == true and again.doc ~= nil and again.doc ~= false and OT._pending() == 0)
  chk("and the record has its spans", again:row(1) == "red" and again:spans(1) ~= nil and #again:spans(1) == 1)
end

-- The window kind is used only when the library builds kind 1537 and the
-- request is the 24 bytes the library reads; otherwise a window record asks
-- for a full doc (every row). The readiness check asks OT._kind_supported and
-- OT._req_size; OT._on_loaded judges the loaded library again.
do
  local seams = type(OT._kind_supported) == "function" and type(OT._req_size) == "function" and type(OT._on_loaded) == "function"
  chk("the readiness seams are there (OT._kind_supported, OT._req_size, OT._on_loaded)", seams)
  if seams then
    chk("they answer from the library: 1536 and 1537 built, the request 24 bytes, 9999 not built",
        OT._kind_supported(1536) == true and OT._kind_supported(1537) == true and OT._kind_supported(9999) == false
        and OT._req_size() == 24)
    local real_ks, real_rs = OT._kind_supported, OT._req_size
    local text = ("row\n"):rep(30) .. "last"
    -- judge the library again with what the seams say, then make a window record
    local function judged(ks, rs)
      local kinds = {}
      local real_submit, real_ptr = native.submit, native.submit_ptr
      native.submit = function(kind, ...) kinds[#kinds + 1] = kind; return real_submit(kind, ...) end
      native.submit_ptr = function(kind, ...) kinds[#kinds + 1] = kind; return real_ptr(kind, ...) end
      local g0 = OT.gen()
      OT._kind_supported, OT._req_size = ks, rs
      local ok, err = pcall(OT._on_loaded, true)
      OT._kind_supported, OT._req_size = real_ks, real_rs
      local r = ok and OT.get({}, "s", text, 2, 1)
      local arrived = OT.await(5000)
      native.submit, native.submit_ptr = real_submit, real_ptr
      return { ok = ok, err = err, gen = OT.gen() - g0, ready = OT.native_ready(), r = r, arrived = arrived, kinds = kinds }
    end
    local function full_doc(j)
      return j.ok and j.ready and j.gen == 1 and j.arrived and #j.kinds == 1 and j.kinds[1] == 1536 and type(j.r.doc) == "table"
        and j.r.doc.kind == "JNO1" and j.r:has(10) and j.r:row(10) == "row" and j.r:n() == 31 and j.r:last() == 31
    end
    local function why(j)
      return ("ok %s %s gen +%s ready %s kinds %s doc %s"):format(tostring(j.ok), tostring(j.err), tostring(j.gen), tostring(j.ready),
        vim.inspect(j.kinds), j.r and type(j.r.doc) == "table" and j.r.doc.kind or tostring(j.r and j.r.doc))
    end
    local no1537 = judged(function(kind) return kind ~= 1537 and real_ks(kind) end, real_rs)
    chk("a library without kind 1537 stays ready, and a window record asks for a full doc (kind 1536) with every row",
        full_doc(no1537), why(no1537))
    local wrongsize = judged(real_ks, function() return 32 end)
    chk("a request that is not 24 bytes: a window record asks for a full doc (kind 1536) with every row",
        full_doc(wrongsize), why(wrongsize))
    local back = judged(real_ks, real_rs)
    chk("with both again, a window record is a window job (kind 1537) whose doc hides the middle rows",
        back.ok and back.ready and back.gen == 1 and back.arrived and #back.kinds == 1 and back.kinds[1] == 1537
        and type(back.r.doc) == "table" and back.r.doc.kind == "JNOW" and not back.r:has(10) and back.r:row(31) == "last", why(back))
  end
end

-- ── helpers ──────────────────────────────────────────────────────────────
local function live()
  return tonumber(native.lib().jnv_live_buffers())
end
local CALLS = NS.ctx.stats.calls

-- A record from the library (not yet arrived: OT.await settles) and from the
-- Lua builder (forced), each for a fresh output.
local function new_nat(text, head, tail, slot)
  OT._force(nil)
  return OT.get({}, slot or "s", text, head, tail)
end
local function new_lua(text, head, tail, slot)
  OT._force("fallback")
  local r = OT.get({}, slot or "s", text, head, tail)
  OT._force(nil)
  return r
end
local function settle(ms)
  return OT.await(ms or 30000)
end

-- Every row a record has, its spans and what it hides.
local function rows_of(rec)
  local out, n = {}, rec:n()
  for i = 1, n do out[i] = rec:row(i) end
  return out
end

local function same(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do if a[i] ~= b[i] then return false end end
  return true
end

local function blank_of(rows)
  return table.concat(rows):find("[^ \t\v\f]") == nil
end

-- {{start, stop}, ...} of a row's spans (nil for none).
local function flat(spans)
  if spans == nil then return nil end
  local out = {}
  for i, s in ipairs(spans) do out[i] = { s[1], s[2] } end
  return out
end

local function spans_eq(a, b)
  if a == nil or b == nil then return a == b end
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i][1] ~= b[i][1] or a[i][2] ~= b[i][2] or not vim.deep_equal(a[i][3], b[i][3]) then return false end
  end
  return true
end

-- ansi.lua makes the groups of a span.
local okA, A = pcall(require, "jupynvim.notebook.ansi")
chk("lua/jupynvim/notebook/ansi.lua loads and makes the groups of a style", okA and type(A) == "table" and type(A.groups) == "function", A)
if not (okA and type(A) == "table" and type(A.groups) == "function") then finish() return end

-- Check the groups of a span: the list of names the style (fg, bg, ul, attrs as
-- the library encodes them) gives in ansi.groups, and the names when given.
local function style_ok(g, names, raw)
  raw = raw or {}
  return type(g) == "table" and vim.deep_equal(g, A.groups(raw.fg or 0, raw.bg or 0, raw.ul or 0, raw.attrs or 0))
    and (names == nil or vim.deep_equal(g, names))
end
local IDX = 0x01000000
local RGB = 0x02000000

-- Compare a record from the library (nr) with the Lua builder's record of
-- the same key (lr) and, for the spans, with the library's full record of the
-- same text (fr, nil when nr is that one). nil when they agree, else why.
local function compare(nr, lr, fr, head, tail)
  if not nr.doc then return "no library doc (" .. tostring(nr.doc) .. ")" end
  local want_kind = head ~= nil and "JNOW" or "JNO1"
  if nr.doc.kind ~= want_kind then return ("the doc is %s, not %s"):format(tostring(nr.doc.kind), want_kind) end
  if lr.doc ~= nil then return "the Lua record has a doc" end
  local n, k = nr:n(), nr:last()
  if n ~= lr:n() then return ("n %d against %d"):format(n, lr:n()) end
  if k ~= lr:last() then return ("last %d against %d"):format(k, lr:last()) end
  local hr, tf
  if head ~= nil then
    hr, tf = OT.region(n, k, head, tail)
    if nr.doc.head_rows ~= hr or nr.doc.tail_first ~= tf then
      return ("header head_rows %s tail_first %s, region gives %d %d"):format(tostring(nr.doc.head_rows), tostring(nr.doc.tail_first), hr, tf)
    end
  end
  for i = 1, n do
    local hn, hl = nr:has(i), lr:has(i)
    if hn ~= hl then return ("has(%d) %s against %s"):format(i, tostring(hn), tostring(hl)) end
    if head ~= nil then
      local hidden = i > hr and i <= k and not (tf > 0 and i >= tf)
      if hn == hidden then return ("has(%d) is %s, the region rule hides it: %s"):format(i, tostring(hn), tostring(hidden)) end
    end
    if hn then
      local a, b = nr:row(i), lr:row(i)
      if a ~= b then return ("row %d: %s against %s"):format(i, vim.inspect(a), vim.inspect(b)) end
      if a:find("[\27\r\n]") then return ("row %d holds ESC, CR or LF"):format(i) end
      local sa = nr:spans(i)
      if lr:spans(i) ~= nil then return ("the Lua record has spans at row %d"):format(i) end
      if fr and not spans_eq(sa, fr:spans(i)) then
        return ("spans of row %d differ from the full record's: %s against %s"):format(i, vim.inspect(flat(sa)), vim.inspect(flat(fr:spans(i))))
      end
      local prev = 0
      for _, s in ipairs(sa or {}) do
        if not (s[1] >= prev and s[2] > s[1] and s[2] <= #a) then return ("a span of row %d does not fit it"):format(i) end
        prev = s[2]
      end
    end
  end
  return nil
end

-- ── B. canonical rows ────────────────────────────────────────────────────
section("B. canonical rows through both builders")
local calls0 = { [1536] = CALLS[1536] or 0, [1537] = CALLS[1537] or 0 }
local CANON = {
  -- row counts follow the line feeds
  { "", { "" } }, { "\n", { "", "" } }, { "a\nb\n", { "a", "b", "" } }, { "\n\n\n", { "", "", "", "" } }, { "one", { "one" } },
  -- carriage returns overwrite only when something visible follows
  { "abc\r", { "abc" } }, { "abc\rX", { "X" } }, { "abc\r\r", { "abc" } }, { "\rabc", { "abc" } },
  { "a\r<E>[0m", { "a" } }, { "a\r\n", { "a", "" } }, { "0\r1\r2\r", { "2" } }, { "a\r<E>[2Kb", { "b" } },
  { "abc\r\ndef\r\n", { "abc", "def", "" } }, { "abc\r\r\ndef", { "abc", "def" } },
  { "\r 10%|\u{2588}         | 1/10\r 20%|\u{2588}\u{2588}        | 2/10", { " 20%|\u{2588}\u{2588}        | 2/10" } },
  { "x\ry\rz\nw", { "z", "w" } },
  -- a program that clears its row: an erase at the row start, or a whole-row erase and then a carriage return
  { "\rprocessing 0\rprocessing 2\r<E>[K", { "" } }, { "abc\r<E>[0K", { "" } }, { "abc\r<E>[00K", { "" } }, { "abc\r<E>[2K", { "" } },
  { "abc\r<E>[J", { "" } }, { "abc\r<E>[0J", { "" } }, { "abc\r<E>[2J", { "" } }, { "abc\r<E>[K\n", { "", "" } },
  { "kept\nabc\r<E>[K\n", { "kept", "", "" } }, { "abc\r<E>[K\nnext\n", { "", "next", "" } }, { "abc\r<E>[Kdone\n", { "done", "" } },
  { "abc\r\r<E>[K", { "" } }, { "abc\r<E>[0m<E>[K", { "" } }, { "abc\r<E>[K<E>[0m", { "" } }, { "abc\r<E>[?25h<E>[K", { "" } }, { "abc\r<E>[K\r", { "" } },
  { "abc<E>[2K\r", { "" } }, { "abc<E>[1K\r", { "" } }, { "abc<E>[2J\r", { "" } }, { "abc<E>[1J\r", { "" } }, { "abc<E>[2K\r\n", { "", "" } },
  { "kept\nabc<E>[2K\r\n", { "kept", "", "" } }, { "abc<E>[2K<E>[0m\r", { "" } }, { "abc<E>[2K\rdef", { "def" } },
  { "<E>[2K\rp1<E>[2K\rp2", { "p2" } }, { "<E>[2K\rp1<E>[2K\rp2<E>[2K\r", { "" } }, { "a\rabc<E>[2K\r", { "" } },
  -- what is no row erase stays what it was
  { "abc<E>[2Kdef", { "abcdef" } }, { "abc<E>[2Kdef\r", { "abcdef" } }, { "abc<E>[1Kdef\r", { "abcdef" } }, { "abc<E>[2K", { "abc" } }, { "abc<E>[2K\n", { "abc", "" } },
  { "abc<E>[K\r", { "abc" } }, { "abc<E>[0K\r", { "abc" } }, { "abc<E>[J\r", { "abc" } }, { "\rabc<E>[K\rdef<E>[K", { "def" } },
  { "abc\r<E>[1K", { "abc" } }, { "abc\r<E>[1J", { "abc" } }, { "abc\r<E>[3J", { "abc" } }, { "abc\r<E>[3K", { "abc" } }, { "abc\r<E>[12K", { "abc" } },
  { "abc\r<E>[?2K", { "abc" } }, { "abc\r<E>[ K", { "abc" } }, { "abc\r<E>[1;2K", { "abc" } }, { "abc\r<E>[0;2K", { "" } }, { "abc<E>[3J\r", { "abc" } }, { "abc<E>[?2K\r", { "abc" } },
  { "abc\r<E>K", { "abc" } }, { "abc\r<E>]0;<E>[K", { "" } }, { "abc\r<E>]0;[K\a", { "abc" } },
  -- escapes are removed
  { "a<E>[2Kb", { "ab" } }, { "a<E>[?25lb<E>[?25h", { "ab" } },
  { "<E>]8;;http://x.y/\alink<E>]8;;\a", { "link" } }, { "<E>]8;;http://x.y/<E>\\link<E>]8;;<E>\\", { "link" } },
  { "<E>[2~k", { "k" } }, { "<E>(Bplain", { "plain" } }, { "<E>7a<E>8b<E>Mc", { "abc" } },
  { "a<E>Pq#0<E>\\b", { "ab" } }, { "a<E>_Ga=T;AAAA<E>\\b", { "ab" } },
  { "a<E>", { "a" } }, { "a<E><E>[31mb", { "ab" } }, { "<E>[31", { "" } }, { "<E>[31\nm", { "", "m" } },
  { "<E>]0;title", { "" } }, { "x<E>]0;title\ny", { "x", "y" } },
  { "<E>]0;t<E>[31mx", { "x" } }, { "<E>]0;t\rx", { "x" } }, { "<E>[3<E>[31mx", { "x" } },
  { "<E>[ 1mx", { "1mx" } }, { "<E>(\1x", { "x" } }, { "<E>\1x", { "x" } }, { "<E>\xc3\xa9", { "\xc3\xa9" } },
  -- other C0 controls, DEL and C1 bytes stay text
  { "a\0b\1c\127d\ae\vf\fg\14h\15i\26j\28k\31l", { "abcdefghijkl" } }, { "a\tb", { "a\tb" } }, { "<E>[3\am", { "m" } }, { "\xc2\x9b" .. "31m", { "\xc2\x9b" .. "31m" } },
  -- text that is not ASCII is intact
  { "caf\xc3\xa9 \u{6f22}\u{5b57} \u{1f600} \u{5e9}\u{5dc}\u{5d5}\u{5dd} e\u{301}", { "caf\xc3\xa9 \u{6f22}\u{5b57} \u{1f600} \u{5e9}\u{5dc}\u{5d5}\u{5dd} e\u{301}" } },
  { "<E>[31m\u{6f22}\u{5b57}<E>[0m\u{1f600}", { "\u{6f22}\u{5b57}\u{1f600}" } },
  -- a backspace takes the character before it, whole; nothing at the row start or right after a CR
  { "abc\8", { "ab" } }, { "ab\8c", { "ac" } }, { "abc\8\8\8", { "" } }, { "ab\8\8\8\8c", { "c" } }, { "\8abc", { "abc" } }, { "a\nb\8\8\nc", { "a", "", "c" } },
  { "a\u{e9}\8", { "a" } }, { "a\u{6f22}\8", { "a" } }, { "a\u{1f600}\8b", { "ab" } }, { "e\u{301}\8", { "e" } },
  { "Installing ... -\8 \8\\\8 \8done", { "Installing ... done" } }, { "Solving: /\8-\8\\\8|\8done", { "Solving: done" } },
  { "  0%\8\8\8\8    \8\8\8\8  3%\8\8\8\8", { "" } }, { "abc\8 \8", { "ab" } }, { "b\8bo\8ol\8ld\8d", { "bold" } }, { "_\8u", { "u" } },
  { "1/3 [=>]\8\8\8\8\8\8\8\8\r2/3 [==>] done\n", { "2/3 [==>] done", "" } }, { "\8\8\8\8\r1/3\8\8\8\8\8\r2/3\8\8\8\r3/3", { "3/3" } },
  { "abc\8\8\8\r", { "" } }, { "ab\8\r", { "a" } }, { "abc\r\8", { "abc" } }, { "abc\r\8\8X", { "X" } }, { "abc\rde\8", { "d" } }, { "abc\rde\8\8\8", { "" } },
  { "abc\8<E>[K", { "ab" } }, { "abc<E>[2K\8\r", { "" } }, { "abc\r\8<E>[K", { "" } }, { "abc<E>[2K\8d\r", { "abd" } },
  { "a<E>[31mb<E>[0m\8\8c", { "c" } }, { "<E>]0;title\8\aa", { "a" } }, { "\a", { "" } }, { "\0", { "" } }, { "\8", { "" } },
  -- colors never change the text
  { "<E>[31mred<E>[0m and <E>[1;32mbold green<E>[0m", { "red and bold green" } },
  { "<E>[1m\n\n<E>[0mz", { "", "", "z" } },
  { "<E>[7;38;2;1;2;3;48;5;200mx", { "x" } }, { "a<E>[31m", { "a" } },
}
do
  local recs = {}
  for idx, c in ipairs(CANON) do
    local input = esc(c[1])
    recs[idx] = { input = input, want = c[2], n = new_nat(input), w = new_nat(input, 2, 1), l = new_lua(input), lw = new_lua(input, 2, 1) }
  end
  chk("every canonical record arrives", settle() == true and OT._pending() == 0)
  local nb_ok, nb_bad = 0, 0
  for _, r in ipairs(recs) do
    local nrows, frows = rows_of(r.n), rows_of(r.l)
    local ok = r.n.doc and r.n.doc.kind == "JNO1" and r.l.doc == nil and same(nrows, r.want) and same(frows, r.want)
      and r.n.doc.blank == blank_of(r.want) and OT.is_blank(r.input) == blank_of(r.want)
    -- the window record agrees on every row it has
    local wproblem = compare(r.w, r.lw, r.n, 2, 1)
    if ok and not wproblem then nb_ok = nb_ok + 1
    else
      nb_bad = nb_bad + 1
      chk("canonical " .. vim.inspect(r.input), false, ("native %s fallback %s want %s blank %s native? %s window: %s"):format(
        vim.inspect(nrows), vim.inspect(frows), vim.inspect(r.want), tostring(r.n.doc and r.n.doc.blank), tostring(r.n.doc ~= nil), tostring(wproblem)))
    end
  end
  chk(("all %d canonical inputs give the expected rows and blank flag in both builders (full and window records)"):format(#CANON),
      nb_bad == 0 and nb_ok == #CANON, ("%d wrong"):format(nb_bad))
end

-- OT.rows is the Lua builder.
do
  local text = esc("a\n<E>[31mb<E>[0m\n\rc\rd")
  local rows = OT.rows(text)
  chk("OT.rows(text) gives every row of the Lua builder", same(rows, { "a", "b", "d" }), vim.inspect(rows))
  chk("OT.rows(\"\") is one empty row", same(OT.rows(""), { "" }))
  chk("a text that is not a string reads as empty", pcall(OT.rows, nil) and same(OT.rows(nil), { "" }) and pcall(OT.get, {}, "s", nil))
end

-- The region rule of Rust's window::region, copied: values worked out by hand.
do
  local R = {
    { { 10, 10, 3, 2 }, { 3, 9 } }, { { 5, 5, 2, 3 }, { 5, 0 } }, { { 10, 2, 3, 2 }, { 3, 0 } }, { { 10, 10, 3, 0 }, { 3, 0 } },
    { { 3, 3, 507, 5 }, { 3, 0 } }, { { 100, 100, 0, 2 }, { 0, 99 } }, { { 20000, 20000, 507, 5 }, { 507, 19996 } },
    { { 1, 0, 1, 1 }, { 1, 0 } }, { { 4, 0, 0, 0 }, { 0, 0 } }, { { 4, 4, 0, 4 }, { 4, 0 } }, { { 5, 5, 1, 4 }, { 5, 0 } },
    { { 6, 6, 1, 4 }, { 1, 3 } }, { { 7, 7, 1, 4 }, { 1, 4 } }, { { 7, 6, 1, 4 }, { 1, 3 } }, { { 7, 6, 1, 5 }, { 6, 0 } }, { { 9, 9, 4294967295, 1 }, { 9, 0 } },
  }
  local bad = {}
  for _, c in ipairs(R) do
    local a, b = OT.region(c[1][1], c[1][2], c[1][3], c[1][4])
    if a ~= c[2][1] or b ~= c[2][2] then bad[#bad + 1] = ("%s -> %s %s, want %s"):format(vim.inspect(c[1]), tostring(a), tostring(b), vim.inspect(c[2])) end
  end
  chk(("OT.region gives the pinned (head_rows, tail_first) for %d cases"):format(#R), #bad == 0, table.concat(bad, "; "))
end

-- Private and intermediate forms are removed and never style.
do
  local bad, recs = {}, {}
  local seqs = { "<E>[?1m", "<E>[>4;1m", "<E>[<1m", "<E>[=1m", "<E>[1 m", "<E>[1\"m", "<E>[!p" }
  for i, seq in ipairs(seqs) do recs[i] = { seq, new_nat(esc(seq .. "x")), new_lua(esc(seq .. "x")) } end
  settle()
  for _, r in ipairs(recs) do
    if not (same(rows_of(r[2]), { "x" }) and same(rows_of(r[3]), { "x" }) and r[2]:spans(1) == nil) then bad[#bad + 1] = r[1] end
  end
  chk("private and intermediate CSI forms are removed and do not style", #bad == 0, vim.inspect(bad))
end

-- Blank flag.
do
  -- a removed control shows nothing, also where the rows are walked (a text with an escape or a CR)
  local blank_yes = { "", "  \t", "<E>[31m<E>[0m", "abc\r   ", " \n\t\n", "\v\f", "<E>[1m  <E>[0m\n\t", "<E>[31m\v<E>[0m",
    "\v\r", "<E>[2m\f\v\t<E>[0m\n\v", "\0", "\a\127", "<E>[31m\a<E>[0m", "\a\r\0", "<E>[K\1", " \1 ",
    -- rows a backspace took back
    "a\8", "\u{1f600}\8", "-\8 \8", "abc\8\8\8\r", "<E>[31mab\8\8<E>[0m", "x\rab\8\8", "ab\8\8\8\n\8 ", "a\ra\8\n", "abc<E>[2K\8\r", "abc\r\8<E>[K",
    -- rows the program cleared, whatever the piece held
    "abc\r<E>[K", "abc\r<E>[2K\n", "\rp 1\rp 2\r<E>[K", "abc<E>[2K\r", "abc<E>[1K\r\n", "a\rabc<E>[2K\r", "abc<E>[2K\r<E>[0m", "abc\r<E>[0m<E>[J",
    "abc\r<E>[K\r", "  \rabc\r<E>[K\n\tx\r<E>[2J", "abc\r<E>[K\r\r", "x<E>[2K\r\r  " }
  local blank_no = { "a", "  \na", "\xc2\xa0", "<E>[31m  x", "\xff", "\r\r0", "ab\8", "\8a", "abc\r\8", "\u{e9}a\8", "\aa\0", "a\r\8\8", "a\8b", "-\8x", "x\r\a",
    "<E>[31m\ax<E>[0m", "abc<E>[2K\8d\r", "abc\rde\8", "a\rb\8\rc",
    "abc\r<E>[1K", "abc<E>[2Kd", "abc<E>[K\r", "abc<E>[2K", "abc\r<E>[K\ndef", "abc\r<E>[Kx", "abc<E>[2K\rx", "abc\r<E>[0m", "abc\r\r<E>[3J",
    "abc<E>[2Kd\r", "x\r<E>[K\r<E>[0m y", "abc\r<E>[2K\rd<E>[2K" }
  local bad, recs = {}, {}
  for _, s in ipairs(blank_yes) do recs[#recs + 1] = { esc(s), true } end
  for _, s in ipairs(blank_no) do recs[#recs + 1] = { esc(s), false } end
  for _, r in ipairs(recs) do r[3] = new_nat(r[1]) end
  settle()
  for _, r in ipairs(recs) do
    if not (r[3].doc and r[3].doc.blank == r[2] and OT.is_blank(r[1]) == r[2] and blank_of(OT.rows(r[1])) == r[2]) then bad[#bad + 1] = r[1] end
  end
  chk("the doc's blank flag, is_blank and the rows agree on blank and non blank texts", #bad == 0, vim.inspect(bad))
  chk("is_blank: a vertical tab between escapes or before a CR is blank, a letter after it is not",
      OT.is_blank(esc("<E>[31m\v<E>[0m")) == true and OT.is_blank("\v\r") == true and OT.is_blank(esc("<E>[31m\v<E>[0mx")) == false)
  -- Texts whose rows show nothing are read once, not once per row: each row looks for its
  -- CR and backspace with one search for all the rows that search lies past.
  local function timed(text)
    local t0 = vim.uv.hrtime()
    local v = OT.is_blank(text)
    return v, (vim.uv.hrtime() - t0) / 1e6
  end
  local b1, ms1 = timed(esc(("<E>[0m"):rep(2000) .. "\n"):rep(1000))
  local b2, ms2 = timed(("ab\8\8\n"):rep(200000))
  local b3, ms3 = timed(esc(("<E>[0m\n"):rep(200000)) .. "\8")
  io.write(("  is_blank: 8 MB of long escape rows %.1f ms, 200,000 rows a backspace takes back %.1f ms, 200,000 escape rows %.1f ms\n"):format(ms1, ms2, ms3))
  chk("is_blank is linear on rows that show nothing (long escape rows, backspaces, short escape rows)",
      b1 == true and b2 == true and b3 == true and ms1 < 500 and ms2 < 500 and ms3 < 500, { ms1, ms2, ms3 })
  chk("is_blank is the Lua builder's and never calls the library", (CALLS[1536] or 0) == calls0[1536] and (CALLS[1537] or 0) == calls0[1537])
  local big = ("   \t \n"):rep(100000) .. esc("<E>[31m  <E>[0m")
  chk("is_blank of a long blank text and of one with a letter at the end", OT.is_blank(big) == true and OT.is_blank(big .. "x") == false)
  chk("is_blank of a text that is not a string", OT.is_blank(nil) == true and OT.is_blank(12) == false)
end

-- Spans: where they start and stop, merged runs, carry over rows.
do
  local cases = {
    { "<E>[31mred<E>[0m and <E>[1;32mbold green<E>[0m", { { { 0, 3 }, { 8, 18 } } } },
    { "<E>[31mabc\rdef", { { { 0, 3 } } } },
    { "<E>[31ma\nb<E>[0m", { { { 0, 1 } }, { { 0, 1 } } } },
    { "<E>[31mabc\r<E>[0mdef", { false } },
    { "<E>[31mab<E>[31mcd", { { { 0, 4 } } } },
    { "<E>[31mab<E>[0m<E>[31mcd", { { { 0, 4 } } } },
    { "<E>[31mab<E>[32mcd", { { { 0, 2 }, { 2, 4 } } } },
    { "<E>[31mab<E>[0mcd<E>[31mef", { { { 0, 2 }, { 4, 6 } } } },
    { "a<E>[31m", { false } },
    { "<E>[1m\n\n<E>[0mz", { false, false, false } },
    { "<E>[1m\nb\nc<E>[0md", { false, { { 0, 1 } }, { { 0, 1 } } } },
    { "<E>[7;38;2;1;2;3;48;5;200mx", { { { 0, 1 } } } },
    { "plain\ntext", { false, false } },
    { "<E>[4:3mcurly<E>[4:0m and <E>[4:9mx", { { { 0, 5 }, { 10, 11 } } } },
    { "<E>[38;5;256mx<E>[38;2;1;2mx<E>[99999999mx", { false } },
    { "<E>[31m\u{6f22}\u{5b57}<E>[0m\u{1f600}", { { { 0, 6 } } } },
  }
  local recs = {}
  for i, c in ipairs(cases) do recs[i] = new_nat(esc(c[1])) end
  settle()
  local bad = {}
  for i, c in ipairs(cases) do
    for r, want in ipairs(c[2]) do
      local got = flat(recs[i]:spans(r))
      if not vim.deep_equal(got, want or nil) then bad[#bad + 1] = ("%s row %d: got %s want %s"):format(vim.inspect(c[1]), r, vim.inspect(got), vim.inspect(want or nil)) end
    end
  end
  chk("spans start and stop where the text is colored (merged, across rows, after carriage returns)", #bad == 0, table.concat(bad, "; "))
  local lr = new_lua(esc("<E>[31mred<E>[0m"))
  chk("the Lua builder gives no spans", lr:spans(1) == nil and lr:row(1) == "red")

  -- the Status repr of the reference render
  local st = new_nat(esc("<E>[31mred<E>[0m and <E>[1;32mbold green<E>[0m"))
  settle()
  local sp = {}
  for i = 1, 2 do sp[i] = st:spans(1) and st:spans(1)[i] end
  chk("the Status() repr is one row, red and bold green", st:n() == 1 and st:row(1) == "red and bold green", st:row(1))
  chk("its spans are 0..3 and 8..18", vim.deep_equal(flat(st:spans(1)), { { 0, 3 }, { 8, 18 } }), vim.inspect(flat(st:spans(1))))
  chk("the first span is color 1", sp[1] and style_ok(sp[1][3], { "JupynvimAnsiF_i1" }, { fg = IDX + 1 }), vim.inspect(sp[1]))
  chk("the second is color 2 and bold (bold does not brighten)",
      sp[2] and style_ok(sp[2][3], { "JupynvimAnsiF_i2", "JupynvimAnsiA_1" }, { fg = IDX + 2, attrs = 1 }), vim.inspect(sp[2]))
  local s2 = new_nat(esc("<E>[7;38;2;1;2;3;48;5;200mx"))
  settle()
  local sp2 = s2:spans(1)
  chk("reverse, an rgb foreground and an indexed background make one style",
      sp2 and style_ok(sp2[1][3], { "JupynvimAnsiF_x010203", "JupynvimAnsiB_i200", "JupynvimAnsiA_16" },
        { fg = RGB + 0x010203, bg = IDX + 200, attrs = 16 }), vim.inspect(sp2 and sp2[1]))
  -- How a style is read from the library's style table: colors, the attribute bits
  -- (bold 1, dim 2, italic 4, strike 8, reverse 16, underline style in bits 8 to 10).
  local STYLES = {
    { "<E>[1;2;3;9mx", { attrs = 15 } },
    { "<E>[4:3mx", { attrs = 768 } },
    { "<E>[21mx", { attrs = 512 } },
    { "<E>[4mx", { attrs = 256 } },
    { "<E>[58;2;1;2;3;4mx", { ul = RGB + 0x010203, attrs = 256 } },
    { "<E>[58;5;196;4mx", { ul = IDX + 196, attrs = 256 } },
    { "<E>[38:2::10:20:30mx", { fg = RGB + 0x0a141e } },
    { "<E>[48;5;21;1mx", { bg = IDX + 21, attrs = 1 } },
    { "<E>[91;102mx", { fg = IDX + 9, bg = IDX + 10 } },
    { "<E>[38;5;196;48;2;4;5;6;7mx", { fg = IDX + 196, bg = RGB + 0x040506, attrs = 16 } },
  }
  local srecs = {}
  for i, c in ipairs(STYLES) do srecs[i] = new_nat(esc(c[1])) end
  settle()
  local bad_styles = {}
  for i, c in ipairs(STYLES) do
    local s = srecs[i]:spans(1)
    if not (s and #s == 1 and s[1][1] == 0 and s[1][2] == 1 and style_ok(s[1][3], nil, c[2])) then
      bad_styles[#bad_styles + 1] = vim.inspect(c[1]) .. " -> " .. vim.inspect(s)
    end
  end
  chk("a style is read from the library's table (colors, attribute bits, underline style and color)", #bad_styles == 0, table.concat(bad_styles, "; "))
  -- Groups are made for the styles that spans use: not for a style that only
  -- an overwritten run (a progress bar's earlier frame) wore.
  do
    local s0 = OT._stats.styles
    local r = new_nat(esc("<E>[31mabc\r<E>[0mdef\n<E>[32m<E>[0mx"))
    settle()
    r:spans(1); r:spans(2)
    chk("a style only an overwritten run used makes no groups", OT._stats.styles == s0 and r:spans(1) == nil and r:spans(2) == nil,
        ("%d styles made"):format(OT._stats.styles - s0))
    s0 = OT._stats.styles
    local r3 = new_nat(esc("<E>[31ma<E>[0m b <E>[31mc\n<E>[31md"))
    settle()
    for i = 1, r3:n() do r3:spans(i); r3:spans(i) end
    chk("a style that three spans use makes its groups once per record", OT._stats.styles == s0 + 1, OT._stats.styles - s0)
    -- Two spans of one style share their group list (the style is looked up once per doc).
    local sp3 = r3:spans(1)
    chk("two spans of one style share one group value", sp3 and #sp3 == 2 and rawequal(sp3[1][3], sp3[2][3]))
    chk("a row's spans are memoized (the same table twice)", rawequal(r3:spans(1), r3:spans(1)))
  end
end

-- ── C. the corpus ────────────────────────────────────────────────────────
section("C. the corpus")
local corpus
do
  local f = io.open(FX .. "corpus.json", "rb")
  chk("tests/fixtures/ansi/corpus.json exists", f ~= nil)
  if f then
    local raw = f:read("*a")
    f:close()
    local ok, v = pcall(vim.json.decode, raw)
    chk("it parses", ok and type(v) == "table", v)
    if ok then corpus = v end
  end
end
local PAIRS = { { 1, 1 }, { 3, 2 }, { 507, 5 }, { 0, 0 }, { 0, 1 }, { 2, 1 }, { 1, 3 } }
if corpus then
  -- source: "captured" (the python kernel, by capture.py), "authored" (by hand), or "<kernel> capture"
  -- (a real Julia or R kernel, by hand: "IJulia 1.12 capture", "IRkernel capture")
  local names, captured, authored, real, bad_shape = {}, 0, 0, 0, {}
  for _, e in ipairs(corpus) do
    local is_real = type(e.source) == "string" and e.source:find("^%S.* capture$") ~= nil
    if type(e.name) ~= "string" or type(e.text) ~= "string" or (e.source ~= "captured" and e.source ~= "authored" and not is_real) then
      bad_shape[#bad_shape + 1] = tostring(e.name)
    end
    names[e.name] = (names[e.name] or 0) + 1
    if e.source == "captured" then captured = captured + 1 elseif is_real then real = real + 1 else authored = authored + 1 end
  end
  local dup = {}
  for n, c in pairs(names) do if c > 1 then dup[#dup + 1] = n end end
  chk("every entry has a name, a source (captured, authored or <kernel> capture) and a text", #bad_shape == 0 and #corpus > 0, vim.inspect(bad_shape))
  chk("entry names are unique", #dup == 0, vim.inspect(dup))
  chk(("the corpus has captured, real-kernel and authored entries (%d captured, %d from real Julia and R kernels, %d authored)")
      :format(captured, real, authored), captured >= 30 and real >= 15 and authored >= 100)
  do
    -- the IJulia and IRkernel forms are recordings of the kernels, not hand written: no authored entry bears their names
    local bad_prov = {}
    local nj, nr = 0, 0
    for _, e in ipairs(corpus) do
      if e.name:find("^ijulia_") then
        nj = nj + 1
        if e.source ~= "IJulia 1.12 capture" or type(e.code) ~= "string" or e.code == "" or type(e.channel) ~= "string" then bad_prov[#bad_prov + 1] = e.name end
      elseif e.name:find("^irkernel_") then
        nr = nr + 1
        if e.source ~= "IRkernel capture" or type(e.code) ~= "string" or e.code == "" or type(e.channel) ~= "string" then bad_prov[#bad_prov + 1] = e.name end
      elseif e.source ~= "captured" and e.source ~= "authored" then
        bad_prov[#bad_prov + 1] = e.name
      end
    end
    chk(("the ijulia_ (%d) and irkernel_ (%d) entries are real captures with their cell and channel, and no other entry is one"):format(nj, nr),
        #bad_prov == 0 and nj >= 8 and nr >= 7, vim.inspect(bad_prov))
  end
  local has_esc = 0
  for _, e in ipairs(corpus) do if e.text:find(E, 1, true) then has_esc = has_esc + 1 end end
  chk("most entries hold real ESC bytes", has_esc >= 100, has_esc)

  local byname = {}
  for _, e in ipairs(corpus) do byname[e.name] = e end

  -- every entry: a full record and a window record for each of seven (head, tail) pairs, from the library and the Lua builder
  local items = {}
  for ei, e in ipairs(corpus) do
    local it = { e = e, full = new_nat(e.text), lfull = new_lua(e.text), win = {}, lwin = {} }
    for pi, p in ipairs(PAIRS) do
      it.win[pi] = new_nat(e.text, p[1], p[2])
      it.lwin[pi] = new_lua(e.text, p[1], p[2])
    end
    items[ei] = it
  end
  chk(("all %d records of the corpus arrive"):format(#corpus * (1 + #PAIRS)), settle() == true and OT._pending() == 0)
  local diffs, count_diff, blank_diff, rows_diff = {}, {}, {}, {}
  local nrecs, windows_hidden = 0, 0
  for _, it in ipairs(items) do
    local e = it.e
    local p = compare(it.full, it.lfull, nil, nil, nil)
    nrecs = nrecs + 1
    if p then diffs[#diffs + 1] = e.name .. " full: " .. p end
    local rows = rows_of(it.full)
    local want_n = select(2, e.text:gsub("\n", "")) + 1
    if it.full:n() ~= want_n or it.lfull:n() ~= want_n then count_diff[#count_diff + 1] = e.name end
    if it.full.doc and (it.full.doc.blank ~= blank_of(rows) or OT.is_blank(e.text) ~= blank_of(rows)) then blank_diff[#blank_diff + 1] = e.name end
    if not same(OT.rows(e.text), rows) then rows_diff[#rows_diff + 1] = e.name end
    for pi, pr in ipairs(PAIRS) do
      local pw = compare(it.win[pi], it.lwin[pi], it.full, pr[1], pr[2])
      nrecs = nrecs + 1
      if pw then diffs[#diffs + 1] = ("%s window (%d, %d): %s"):format(e.name, pr[1], pr[2], pw) end
      if it.win[pi].doc and it.win[pi].doc.head_rows and it.win[pi].doc.tail_first and it.win[pi].doc.tail_first > 0 then
        windows_hidden = windows_hidden + 1
      end
    end
  end
  chk(("rows, n, last, has and spans agree between the library and the Lua builder for %d records (%d entries, full and %d windows each)")
      :format(nrecs, #corpus, #PAIRS), #diffs == 0, vim.inspect({ unpack(diffs, 1, 5) }))
  chk("some windows of the corpus do hide rows (the 300-row and long entries)", windows_hidden >= 1, windows_hidden)
  chk("the row count is the number of line feeds plus one", #count_diff == 0, vim.inspect(count_diff))
  chk("the blank flag, is_blank and the rows agree", #blank_diff == 0, vim.inspect(blank_diff))
  chk("OT.rows gives the rows of the record", #rows_diff == 0, vim.inspect(rows_diff))

  -- The reference repr of the proposal's ANSI render.
  local st = byname.status_repr
  chk("the status repr entry exists", st ~= nil)
  if st then
    local r = new_nat(st.text)
    settle()
    local rows, spans = rows_of(r), r:spans(1)
    chk("the status repr is one row, red and bold green", #rows == 1 and rows[1] == "red and bold green", vim.inspect(rows))
    chk("its spans are 0..3 and 8..18", vim.deep_equal(flat(spans), { { 0, 3 }, { 8, 18 } }), vim.inspect(flat(spans)))
    chk("red is color 1", spans and style_ok(spans[1][3], { "JupynvimAnsiF_i1" }, { fg = IDX + 1 }), vim.inspect(spans and spans[1]))
    chk("bold green is color 2 and bold",
        spans and style_ok(spans[2][3], { "JupynvimAnsiF_i2", "JupynvimAnsiA_1" }, { fg = IDX + 2, attrs = 1 }), vim.inspect(spans and spans[2]))
  end

  -- The IPython traceback (the colors Jupyter shows, which stripping lost).
  local tb = byname.ipython_zero_division_traceback
  chk("the IPython traceback entry exists", tb ~= nil and tb.text:find(E, 1, true) ~= nil)
  if tb then
    local r = new_nat(tb.text)
    settle()
    local rows, spans = rows_of(r), {}
    for i = 1, #rows do spans[i] = r:spans(i) end
    chk("the traceback has six rows", #rows == 6, vim.inspect(rows))
    local colored = 0
    for i = 1, #rows do
      for _, s in ipairs(spans[i] or {}) do
        local g = s[3]
        local has_f = false
        for _, name in ipairs(g) do if name:find("^JupynvimAnsiF_i") then has_f = true end end
        if has_f then colored = colored + 1 end
      end
    end
    chk("a traceback row has a span with an indexed foreground color", colored >= 1, colored)
    chk("no traceback row holds ESC", (function() for _, row in ipairs(rows) do if row:find(E, 1, true) then return false end end return true end)())
    chk("the dashes are one red span", vim.deep_equal(flat(spans[1]), { { 0, #rows[1] } }) and rows[1]:find("^%-+$") ~= nil, vim.inspect(flat(spans[1])))
    chk("the error name is red, the rest of the row plain", vim.deep_equal(flat(spans[2]), { { 0, 17 } }) and rows[2]:find("^ZeroDivisionError ") ~= nil,
        vim.inspect(flat(spans[2])))
    chk("the cell line is cyan then green", rows[3] == "Cell In[1], line 1" and vim.deep_equal(flat(spans[3]), { { 0, 5 }, { 5, 18 } }),
        vim.inspect({ rows[3], flat(spans[3]) }))
    chk("the code line colors the arrow green and the division on a yellow background",
        rows[4] == "----> 1 1/0" and vim.deep_equal(flat(spans[4]), { { 0, 7 }, { 8, 9 }, { 9, 10 }, { 10, 11 } }), vim.inspect({ rows[4], flat(spans[4]) }))
    if spans[4] and spans[4][2] and spans[4][3] then
      chk("the 1 is green on yellow, the / is on yellow alone",
          style_ok(spans[4][2][3], { "JupynvimAnsiF_i2", "JupynvimAnsiB_i3" }, { fg = IDX + 2, bg = IDX + 3 })
          and style_ok(spans[4][3][3], { "JupynvimAnsiB_i3" }, { bg = IDX + 3 }), vim.inspect({ spans[4][2], spans[4][3] }))
    end
    chk("the last row is the error name in red and then plain text", rows[6] == "ZeroDivisionError: division by zero"
        and vim.deep_equal(flat(spans[6]), { { 0, 17 } }), vim.inspect({ rows[6], flat(spans[6]) }))
  end

  -- A few more entries whose rows are known.
  local known = {
    carriage_return_counter = { "4" },
    erase_line_and_column = { "done", "" },
    shell_printf = { "ok", "" },
    osc8_link_ended_by_bel = { "link a after", "" },
    osc8_link_ended_by_st = { "link b after", "" },
    kitty_graphics_apc = { "AB", "" },
    tput_sgr0 = { "bold plain", "" },
    crlf_line_endings = { "one", "two", "" },
    window_title_osc = { "shown", "" },
    cut_esc_alone = { "abc" },
    cut_osc_title = { "abc" },
    ijulia_error_message = { "LoadError: boom" },
    irkernel_cli_hyperlink_and_styles = { "cli bold italic br ", "" },
  }
  local bad = {}
  for name, want in pairs(known) do
    local e = byname[name]
    local got = e and rows_of(new_lua(e.text))
    if not got or not same(got, want) then bad[#bad + 1] = name .. " " .. vim.inspect(got) end
  end
  chk("rows of known entries (carriage returns, links, erase, APC, cut sequences, IJulia, cli)", #bad == 0, table.concat(bad, "; "))

  -- What real Julia and R kernels sent (tests/fixtures/ansi/README.md): the rows and the colors of each, from the library
  -- (the Lua builder gives the same rows by the corpus loop above). A span is { start, stop, names, raw }: the byte
  -- columns of the row, the groups and the style the library encodes (ANSI index n is IDX + n, bold 1, italic 4, underline 256).
  do
    local function F(n) return { "JupynvimAnsiF_i" .. n, fg = IDX + n } end
    local BOLD, ITALIC, UNDER = { "JupynvimAnsiA_1", attrs = 1 }, { "JupynvimAnsiA_4", attrs = 4 }, { "JupynvimAnsiA_256", attrs = 256 }
    -- sp(start, stop, part...): one span whose style is the union of the parts
    local function sp(a, b, ...)
      local names, raw = {}, {}
      for _, part in ipairs({ ... }) do
        names[#names + 1] = part[1]
        for k, v in pairs(part) do if k ~= 1 then raw[k] = (raw[k] or 0) + v end end
      end
      return { a, b, names, raw }
    end
    local function real_case(name, rows, spans_of_row)
      local e = byname[name]
      if not e then chk("real capture " .. name .. " exists", false) return end
      local r = new_nat(e.text)
      settle()
      local got = rows_of(r)
      local lua_rows = rows_of(new_lua(e.text))
      local good, why = same(got, rows) and same(lua_rows, rows), nil
      if not good then why = vim.inspect({ got, lua_rows }) end
      for i = 1, #rows do
        local want, have = spans_of_row[i], r:spans(i)
        if want == nil then
          if have ~= nil then good, why = false, ("row %d has spans %s"):format(i, vim.inspect(have)) end
        elseif have == nil or #have ~= #want then
          good, why = false, ("row %d: %s"):format(i, vim.inspect(have))
        else
          for k, w in ipairs(want) do
            local h = have[k]
            if h[1] ~= w[1] or h[2] ~= w[2] or not style_ok(h[3], w[3], w[4]) then
              good, why = false, ("row %d span %d: want %s, have %s"):format(i, k, vim.inspect(w), vim.inspect(h))
            end
          end
        end
      end
      chk("real capture " .. name .. ": rows and colors", good, why)
    end
    -- real ipykernel captures of cells that clear their own row
    real_case("progress_row_cleared", { "" }, {})
    real_case("progress_row_cleared_then_text", { "done", "" }, {})
    real_case("row_cleared_before_carriage_return", { "" }, {})
    -- backspaces as real tools write them: 7-Zip's counter and pip's spinner through
    -- IPython's `!`, which runs them on a pty, and the frames keras writes
    real_case("sevenzip_progress", { "", "7-Zip [64] 17.05 : Copyright (c) 1999-2021 Igor Pavlov : 2017-08-28",
      "p7zip Version 17.05 (locale=utf8,Utf16=on,HugeFiles=on,64 bits,16 CPUs LE)", "", "Scanning the drive:", "1 file, 40000000 bytes (39 MiB)", "",
      "Creating archive: out.7z", "", "Items to compress: 1", "", "", "Files read from disk: 1", "Archive size: 40002239 bytes (39 MiB)", "Everything is Ok", "" }, {})
    real_case("pip_spinner", { "Processing ./pkg", "  Preparing metadata (pyproject.toml) ... done", "Building wheels for collected packages: pkg",
      "  Building wheel for pkg (pyproject.toml) ... done",
      "  Created wheel for pkg: filename=pkg-1.0-py3-none-any.whl size=868 sha256=f31d2b6af649ffac8f07613d1f9fd66de92276fd2b8520e79008d7fe09bb956d",
      "  Stored in directory: /cache/wheels", "Successfully built pkg", "Installing collected packages: pkg", "Successfully installed pkg-1.0", "" }, {})
    real_case("keras_style_progress", { "3/3 [===>] - 3s - loss: 0.6", "" }, {})
    real_case("bell_in_text", { "ding dong", "", "" }, {})
    real_case("c0_controls_removed", { "acdefg" }, {})
    real_case("conda_spinner", { "Solving environment: done", "" }, {})
    real_case("overstrike_bold_and_underline", { "bold und", "" }, {})
    real_case("rubout", { "ad", "" }, {})
    real_case("backspace_through_colors", { "red gbold", "" }, { { sp(0, 3, F(1)), sp(3, 5, F(2)), sp(5, 9, BOLD) } })
    real_case("backspace_over_wide_characters", { "\u{6f22}x", "" }, { { sp(0, 3, F(1)) } })
    real_case("more_backspaces_than_the_row_holds", { "", "cd", "" }, {})
    real_case("ijulia_printstyled_red", { "red", "" }, { { sp(0, 3, F(1)) } })
    real_case("ijulia_printstyled_bold", { "bold", "" }, { { sp(0, 4, BOLD) } })
    real_case("ijulia_error_traceback", { "boom", "", "Stacktrace:", " [1] top-level scope", "   @ In[3]:1" },
      { [5] = { sp(0, 4, F(8)), sp(5, 12, F(8), UNDER) } })
    real_case("ijulia_error_message", { "LoadError: boom" }, {})
    real_case("ijulia_matrix_result", { "2\u{d7}2 Matrix{Int64}:", " 1  2", " 3  4" }, {})
    real_case("ijulia_warn_macro", { "\u{250c} Warning: deprecated", "\u{2514} @ Main In[5]:1", "" },
      { { sp(0, 13, F(3), BOLD) }, { sp(0, 4, F(3), BOLD), sp(4, 18, F(8)) } })
    real_case("ijulia_info_macro", { "[ Info: note", "" }, { { sp(0, 8, F(6), BOLD) } })
    real_case("ijulia_nested_error_traceback",
      { "deep", "", "Stacktrace:", " [1] g(x::Int64)", "   @ Main ./In[7]:2", " [2] f(x::Int64)", "   @ Main ./In[7]:1", " [3] top-level scope", "   @ In[7]:3" },
      { [4] = { sp(5, 7, BOLD), sp(7, 8, F(8)), sp(15, 16, BOLD) },
        [5] = { sp(0, 4, F(8)), sp(5, 9, F(5)), sp(10, 12, F(8)), sp(12, 19, F(8), UNDER) },
        [6] = { sp(5, 7, BOLD), sp(7, 8, F(8)), sp(15, 16, BOLD) },
        [7] = { sp(0, 4, F(8)), sp(5, 9, F(5)), sp(10, 12, F(8)), sp(12, 19, F(8), UNDER) },
        [9] = { sp(0, 4, F(8)), sp(5, 12, F(8), UNDER) } })
    -- A DataFrame (DataFrames 1.8.2, PrettyTables 3.5.1), #42's own example: the title, each header cell bold, the type
    -- cells and the `missing` cells ANSI 8 (90), the bars and the data plain. The bytes of the multi-byte characters
    -- count (the sign of the size 2, the vertical bar 3, the table rules 3), and the runs of the header cells and of the
    -- type cells, which the kernel closes and opens again, are one span each (adjacent bytes of one style).
    real_case("ijulia_dataframe_result",
      { "3\u{d7}2 DataFrame", " Row \u{2502} a      b      ", "     \u{2502} Int64  String ",
        "\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{253c}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}",
        "   1 \u{2502}     1  x", "   2 \u{2502}     2  y", "   3 \u{2502}     3  z" },
      { [1] = { sp(0, 14, BOLD) },
        [2] = { sp(0, 5, BOLD), sp(8, 23, BOLD) },
        [3] = { sp(0, 5, BOLD), sp(8, 23, F(8)) } })
    real_case("ijulia_dataframe_missing_result",
      { "2\u{d7}2 DataFrame", " Row \u{2502} a        b       ", "     \u{2502} Int64?   String? ",
        "\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{253c}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}",
        "   1 \u{2502}       1  x", "   2 \u{2502} missing  missing " },
      { [1] = { sp(0, 14, BOLD) },
        [2] = { sp(0, 5, BOLD), sp(8, 26, BOLD) },
        [3] = { sp(0, 5, BOLD), sp(8, 26, F(8)) },
        [6] = { sp(8, 26, F(8)) } })
    -- A frame too long or too wide for the kernel's display: the cells it leaves out are plain ellipsis cells, and a cyan
    -- (ANSI 6, 36) line says how many. The vertical ellipsis and the midline ellipsis are 3 bytes each.
    local function rule(a, b) return ("\u{2500}"):rep(a) .. "\u{253c}" .. ("\u{2500}"):rep(b) end
    local long_rows = { "1000\u{d7}2 DataFrame", "  Row \u{2502} a      b      ", "      \u{2502} Int64  String ", rule(6, 15) }
    local function long_row(n) long_rows[#long_rows + 1] = ("%5d \u{2502} %5d  %d"):format(n, n, n) end
    for n = 1, 11 do long_row(n) end
    long_rows[#long_rows + 1] = "  \u{22ee}   \u{2502}   \u{22ee}      \u{22ee}"
    for n = 991, 1000 do long_row(n) end
    long_rows[#long_rows + 1] = "      979 rows omitted"
    real_case("ijulia_dataframe_long_result", long_rows,
      { [1] = { sp(0, 17, BOLD) },
        [2] = { sp(0, 6, BOLD), sp(9, 24, BOLD) },
        [3] = { sp(0, 6, BOLD), sp(9, 24, F(8)) },
        [27] = { sp(0, 22, F(6)) } })
    real_case("ijulia_dataframe_wide_result",
      { "3\u{d7}40 DataFrame",
        " Row \u{2502} x1     x2     x3     x4     x5     x6     x7     x8     x9     x10    x \u{22ef}",
        "     \u{2502}" .. (" Int64 "):rep(10) .. " I \u{22ef}",
        rule(5, 74),
        "   1 \u{2502}     1      4      7     10     13     16     19     22     25     28    \u{22ef}",
        "   2 \u{2502}     2      5      8     11     14     17     20     23     26     29",
        "   3 \u{2502}     3      6      9     12     15     18     21     24     27     30",
        (" "):rep(62) .. "30 columns omitted" },
      { [1] = { sp(0, 15, BOLD) },
        [2] = { sp(0, 5, BOLD), sp(8, 80, BOLD) },
        [3] = { sp(0, 5, BOLD), sp(8, 80, F(8)) },
        [8] = { sp(0, 80, F(6)) } })
    real_case("irkernel_cat_red", { "red", "" }, { { sp(0, 3, F(1)) } })
    real_case("irkernel_message", { "note", "", "" }, {})
    real_case("irkernel_stop_message", { "ERROR: Error: boom", "" }, {})
    real_case("irkernel_cli_alerts", { "\u{2714} Done", "", "\u{2139} note", "", "! careful", "", "\u{2716} failed", "", "" },
      { [1] = { sp(0, 3, F(2)) }, [3] = { sp(0, 3, F(6)) }, [5] = { sp(0, 1, F(3)) }, [7] = { sp(0, 3, F(1)) } })
    real_case("irkernel_cli_hyperlink_and_styles", { "cli bold italic br ", "" },
      { { sp(4, 8, BOLD), sp(9, 15, ITALIC), sp(16, 18, F(9)) } })
    real_case("irkernel_warning", { "Warning message:", "\u{201c}careful\u{201d}", "" }, {})
    -- the IRkernel error text has no colors at all: no span in any row, and the Jupyter message is plain
    local tbe = byname.irkernel_stop_traceback
    local ok_tb = tbe ~= nil
    if tbe then
      local r = new_nat(tbe.text)
      settle()
      for i = 1, r:n() do if r:spans(i) ~= nil then ok_tb = false end end
      ok_tb = ok_tb and r:n() == 11 and r:row(1) == "Error: boom"
    end
    chk("real capture irkernel_stop_traceback: eleven plain rows", ok_tb)
  end
  do
    local tq = byname.tqdm_to_stdout and rows_of(new_lua(byname.tqdm_to_stdout.text))
    chk("a tqdm bar shows its last state in one row", tq and #tq == 2 and tq[1]:find("^100%%|") ~= nil and tq[2] == "", vim.inspect(tq))
    local pip = byname.pip_style_progress and rows_of(new_lua(byname.pip_style_progress.text))
    chk("a progress bar of carriage returns shows its last frame", pip and #pip == 3 and pip[1]:find(" 360 kB$") ~= nil
        and pip[2] == "Successfully installed pkg-1.0", vim.inspect(pip))
  end
end

-- The colors the hidden rows leave to the first tail row (T1w's carry cases):
-- the window record's tail row has exactly the style the full record gives it.
section("C2. the carry through the hidden rows")
do
  local function carry_case(label, hidden_row, want, head, tail)
    local text = "h\n" .. esc(hidden_row) .. "x\n" .. ("x\n"):rep(100) .. "tail"
    local w, f = new_nat(text, head or 1, tail or 1), new_nat(text)
    settle()
    local n = w:n()
    local want_n = select(2, text:gsub("\n", "")) + 1
    local ok = w.doc and w.doc.kind == "JNOW" and n == want_n and n >= 103 and w:has(n) and not w:has(50) and w:row(n) == "tail"
    local sp = w:spans(n)
    local good
    if want == false then
      good = sp == nil
    else
      good = sp and #sp == 1 and sp[1][1] == 0 and sp[1][2] == 4 and style_ok(sp[1][3], want.names, want.raw)
    end
    chk("carry " .. label, ok and good and spans_eq(sp, f:spans(n)), vim.inspect({ n, w:row(n), sp }))
  end
  carry_case("(a) a red set in a hidden row colors the tail", "<E>[31m", { raw = { fg = IDX + 1 }, names = { "JupynvimAnsiF_i1" } })
  carry_case("(c) a background set in a hidden row", "<E>[44m", { raw = { bg = IDX + 4 } })
  carry_case("(c) an underline color set in a hidden row", "<E>[58;5;3m", { raw = { ul = IDX + 3 } })
  carry_case("(c) bold", "<E>[1m", { raw = { attrs = 1 } })
  carry_case("(c) dim", "<E>[2m", { raw = { attrs = 2 } })
  carry_case("(c) italic", "<E>[3m", { raw = { attrs = 4 } })
  carry_case("(c) strikethrough", "<E>[9m", { raw = { attrs = 8 } })
  carry_case("(c) reverse", "<E>[7m", { raw = { attrs = 16 } })
  carry_case("(c) a curly underline", "<E>[4:3m", { raw = { attrs = 768 } })
  carry_case("(c) a double underline", "<E>[21m", { raw = { attrs = 512 } })
  carry_case("(f) a title OSC cut short by the escape of an SGR leaves the red", "<E>]0;title<E>[31m", { raw = { fg = IDX + 1 } })
  carry_case("(f) an OSC whose text looks like an SGR leaves nothing", "<E>]8;;http://x/[31m\a", false)
  carry_case("(b) a reset in a later hidden row clears it", "<E>[31m\n<E>[0m", false)
  -- (h) a 3 MiB hidden region whose only SGR is on its first row
  local big = "h\n" .. esc("<E>[31mx\n") .. ("x\n"):rep(1572864) .. "tail"
  local w, f = new_nat(big, 1, 1), new_nat(big)
  settle()
  local n = w:n()
  local sp = w:spans(n)
  chk(("carry (h) a 3 MiB hidden region (%d bytes) whose only SGR is on its first row: the tail is red"):format(#big),
      w.doc and w.doc.kind == "JNOW" and w:row(n) == "tail" and sp and #sp == 1 and style_ok(sp[1][3], { "JupynvimAnsiF_i1" }, { fg = IDX + 1 })
      and spans_eq(sp, f:spans(n)), vim.inspect({ n, sp }))
  big, w, f = nil, nil, nil
  collectgarbage()
end

-- ── D. fuzz ──────────────────────────────────────────────────────────────
section("D. fuzz: records from the library equal the Lua builder's")
local function xorshift(seed)
  local x = seed
  return function()
    x = bit.bxor(x, bit.lshift(x, 13))
    x = bit.bxor(x, bit.rshift(x, 17))
    x = bit.bxor(x, bit.lshift(x, 5))
    return bit.band(x, 0x7fffffff)
  end
end
do
  local rnd = xorshift(0x5eed)
  local TWO = { "[", "]", "P", "X", "^", "_", "\\" }
  local TWO_PCT = { ";", ":", "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "?", ">", "m", "A", "K", "H", "(", "B" }
  local LETTERS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ "
  local function random_input()
    local n = rnd() % 301
    local out, len = {}, 0
    local k = 0
    while len < n do
      local r = rnd() % 100
      local piece
      if r <= 14 then piece = E
      elseif r <= 35 then piece = TWO[math.floor((r - 15) / 3) + 1]
      elseif r <= 75 then piece = TWO_PCT[math.floor((r - 36) / 2) + 1]
      elseif r <= 79 then piece = "\r"
      elseif r <= 83 then piece = "\n"
      elseif r <= 85 then piece = "\a"
      elseif r == 86 then piece = "\0"
      elseif r <= 89 then piece = "\8"
      elseif r == 90 then piece = "\127"
      elseif r == 91 then piece = "\xa9"
      elseif r == 92 then piece = "\xc3\xa9"
      elseif r == 93 then piece = "\u{6f22}"
      elseif r == 94 then piece = "\u{1f600}"
      else
        local c = rnd() % #LETTERS + 1
        piece = LETTERS:sub(c, c)
      end
      k = k + 1
      out[k] = piece
      len = len + #piece
    end
    return table.concat(out)
  end

  local diffs, shown, non_native, total, windows, bytes_total = 0, 0, 0, 0, 0, 0
  local batch = {}
  local function flush()
    if #batch == 0 then return end
    local items = {}
    for i, b in ipairs(batch) do
      items[i] = { b = b, full = new_nat(b.text), lfull = new_lua(b.text), win = new_nat(b.text, b.head, b.tail), lwin = new_lua(b.text, b.head, b.tail) }
    end
    if not settle() then diffs = diffs + 1 end
    for _, it in ipairs(items) do
      total = total + 2
      windows = windows + 1
      if not (it.full.doc and it.win.doc) then non_native = non_native + 1 end
      local p = compare(it.full, it.lfull, nil, nil, nil) or compare(it.win, it.lwin, it.full, it.b.head, it.b.tail)
      if p then
        diffs = diffs + 1
        if shown < 5 then
          shown = shown + 1
          io.write(("FAIL difference %s on %s (head %s tail %s)\n      %s\n"):format(it.b.label, vim.inspect(it.b.text), tostring(it.b.head), tostring(it.b.tail), p))
        end
      end
      if OT.is_blank(it.b.text) ~= blank_of(rows_of(it.lfull)) then diffs = diffs + 1 end
    end
    batch = {}
  end
  local function add(text, label)
    bytes_total = bytes_total + #text
    batch[#batch + 1] = { text = text, label = label, head = rnd() % 5, tail = rnd() % 5 }
    if #batch >= 400 then flush() end
  end

  local N = 20000
  for i = 1, N do add(random_input(), "random " .. i) end
  flush()
  chk(("%d random strings (%d bytes) of escape machinery: no difference between the library and the Lua builder (%d records)"):format(N, bytes_total, total),
      diffs == 0, diffs)
  chk("and every record was a library doc", non_native == 0, non_native)

  -- every ESC followed by one or two bytes of a 41-byte alphabet, each also with "x" after it
  local ALPHA = { "[", "]", "P", "X", "^", "_", "\\", "(", "#", "7", ";", ":", "?", ">", "m", "A", "0", "1", "9", "\r", "\n",
    "\a", "\0", "\127", E, " ", "a", "z", "\xc3", "\xa9", "B", "K", "H", "M", "c", "8", "=", "~", "\1", "\x80", "\8" }
  chk("the alphabet has 41 bytes", #ALPHA == 41, #ALPHA)
  local before, cnt = diffs, 0
  for _, a in ipairs(ALPHA) do
    cnt = cnt + 2
    add(E .. a, "esc")
    add(E .. a .. "x", "esc+x")
    for _, b in ipairs(ALPHA) do
      cnt = cnt + 2
      add(E .. a .. b, "esc2")
      add(E .. a .. b .. "x", "esc2+x")
    end
  end
  flush()
  chk(("every ESC plus 1 or 2 bytes of the alphabet, alone and with x after it (%d inputs): no difference"):format(cnt), diffs == before, diffs - before)
  -- the same after a prefix, and cut by the end, and across a line feed
  local before2, n2 = diffs, 0
  for _, a in ipairs(ALPHA) do
    for _, b in ipairs(ALPHA) do
      n2 = n2 + 3
      add("ab" .. E .. a .. b, "prefix")
      add(E .. a .. b .. "\ncd", "line feed")
      add("\r" .. E .. a .. b .. "q", "cr first")
    end
  end
  flush()
  chk(("the same two byte forms after a prefix, before a line feed and after a carriage return (%d inputs): no difference"):format(n2),
      diffs == before2, diffs - before2)
  -- every string of up to four tokens of the row rule: what empties a row, what looks like it, what comes between
  local TOK = { "x", " ", "\r", "\n", E .. "[K", E .. "[2K", E .. "[1K", E .. "[J", E .. "[2J", E .. "[3J", E .. "[0m", E .. "[?25l" }
  local before3, n3 = diffs, 0
  local function words(prefix, left)
    if prefix ~= "" then
      n3 = n3 + 1
      add(prefix, "tokens")
    end
    if left > 0 then
      for _, t in ipairs(TOK) do words(prefix .. t, left - 1) end
    end
  end
  words("", 4)
  flush()
  chk(("every string of up to four row rule tokens (%d inputs): no difference, and is_blank agrees"):format(n3), diffs == before3, diffs - before3)
  -- the same with backspaces: what they take, where they stop, what comes between
  TOK = { "x", " ", "\8", "\r", "\n", "\a", "\u{e9}", "\xa9", E .. "[K", E .. "[2K", E .. "[31m", "\t" }
  local before4 = diffs
  n3 = 0
  words("", 4)
  flush()
  chk(("every string of up to four tokens with backspaces and removed controls (%d inputs): no difference, and is_blank agrees"):format(n3), diffs == before4, diffs - before4)
  -- longer ones, where a backspace reaches back through several runs and spans
  local BS = { "\8", "\8", "\8", "x", "y", "\u{6f22}", "\u{1f600}", "\r", " ", E .. "[31m", E .. "[0m", E .. "[K", E .. "[2K", "\a", "\n" }
  local before5 = diffs
  for i = 1, 5000 do
    local parts, n = {}, rnd() % 60
    for k = 1, n do parts[k] = BS[rnd() % #BS + 1] end
    add(table.concat(parts), "backspaces " .. i)
  end
  flush()
  chk("5,000 random strings of backspaces among text, colors and carriage returns: no difference, and is_blank agrees", diffs == before5, diffs - before5)
end
chk("no section B to D record made a synchronous library call (1536 and 1537 call counters unchanged)",
    (CALLS[1536] or 0) == calls0[1536] and (CALLS[1537] or 0) == calls0[1537],
    ("1536: %d -> %d, 1537: %d -> %d"):format(calls0[1536], CALLS[1536] or 0, calls0[1537], CALLS[1537] or 0))

-- ── E. cache and memory ──────────────────────────────────────────────────
section("E. cache and memory")
do
  local T = esc("<E>[31mred<E>[0m\nplain\n<E>[32mgreen<E>[0m\nx\ny\nz")
  local s0 = OT._stats.submits
  local o = {}
  local r1 = OT.get(o, "s", T, 3, 2)
  local r2 = OT.get(o, "s", T, 3, 2)
  chk("the same key gives the same record", rawequal(r1, r2))
  chk("and one submit", OT._stats.submits == s0 + 1, OT._stats.submits - s0)
  chk("the record is pending, has no spans before its doc arrives", r1.doc == nil and r1.job ~= nil and r1:spans(1) == nil and OT._pending() >= 1)
  chk("its rows come from the Lua builder meanwhile", r1:n() == 6 and r1:row(1) == "red" and r1:row(3) == "green")
  chk("the doc arrives (OT.await)", settle(5000) == true and r1.doc ~= nil and r1.doc ~= false)
  chk("and the same spans can be read", r1:spans(1) ~= nil and #r1:spans(1) == 1 and r1:spans(3) ~= nil)
  chk("nothing is pending after OT.await returned true", OT._pending() == 0)
  local f1 = OT.get(o, "s", T)
  chk("the full record of the same output and slot is another record", not rawequal(f1, r1) and f1.head == nil and r1.head == 3)
  chk("both stay cached", rawequal(OT.get(o, "s", T), f1) and rawequal(OT.get(o, "s", T, 3, 2), r1))
  chk("another slot is another record", not rawequal(OT.get(o, "r", T, 3, 2), r1))
  chk("another head or tail is another record, and replaces the window one", (function()
    local r3 = OT.get(o, "s", T, 3, 1)
    local r4 = OT.get(o, "s", T, 4, 1)
    return not rawequal(r3, r1) and not rawequal(r4, r3) and not rawequal(OT.get(o, "s", T, 3, 1), r3)
  end)())
  local T2 = T .. "\nmore"
  local g1 = OT.get(o, "s", T2)
  chk("a grown text is a new record", not rawequal(g1, f1) and g1:n() == 7)
  chk("the old record still reads its own text", f1:n() == 6)
  chk("at most two records stay cached per output and slot (the newest full and the newest window)", (function()
    for i = 1, 5 do OT.get(o, "s", T .. i); OT.get(o, "s", T .. i, i, 1) end
    local full, win = OT._cached(o, "s")
    return full ~= nil and win ~= nil and full.text == T .. 5 and win.text == T .. 5 and win.head == 5
      and not rawequal(OT.get(o, "s", T .. 1), full) and OT._cached(o, "none") == nil
  end)())
  settle()
  -- an output of no table is never cached and never submits
  local s1 = OT._stats.submits
  local n1 = OT.get(nil, "s", T)
  local n2 = OT.get(nil, "s", T)
  chk("o == nil gives an uncached record each time", not rawequal(n1, n2))
  chk("and never submits: no doc, no job, rows from the Lua builder", OT._stats.submits == s1 and n1.doc == nil and n1.job == nil and n1:n() == 6
      and n1:row(3) == "green" and n1:spans(1) == nil)
  chk("OT.prefetch makes the record and submits, without reading", (function()
    local p = {}
    local before = OT._stats.submits
    OT.prefetch(p, "s", T, 3, 2)
    local c = select(2, OT._cached(p, "s"))
    return c ~= nil and OT._stats.submits == before + 1 and c.doc == nil and rawequal(OT.get(p, "s", T, 3, 2), c) and OT._stats.submits == before + 1
  end)())
  settle()

  -- hidden rows read from the Lua builder
  local hw = new_nat(("row\n"):rep(30) .. "last", 2, 1)
  settle()
  local hr0, fb0 = OT._stats.hidden_reads, OT._stats.fallback_docs
  chk("a window record hides the rows between the head and the tail", hw:has(1) and hw:has(2) and not hw:has(3) and not hw:has(30) and hw:has(31))
  chk("reading a shown row counts no hidden read and makes no Lua doc", hw:row(2) == "row" and hw:row(31) == "last" and OT._stats.hidden_reads == hr0
      and OT._stats.fallback_docs == fb0)
  chk("a hidden row is answered by the Lua builder and counted", hw:row(10) == "row" and OT._stats.hidden_reads == hr0 + 1 and OT._stats.fallback_docs == fb0 + 1,
      ("%d reads, %d docs"):format(OT._stats.hidden_reads - hr0, OT._stats.fallback_docs - fb0))
  chk("the Lua doc is made once", hw:row(11) == "row" and OT._stats.fallback_docs == fb0 + 1 and OT._stats.hidden_reads == hr0 + 2)
  chk("and rows out of range are nil, has is true there", hw:row(0) == nil and hw:row(32) == nil and hw:has(0) == true and hw:has(99) == true)
  do
    -- the Lua builder's record of the same window hides the same rows and counts the same reads
    local lw = new_lua(("row\n"):rep(30) .. "last", 2, 1)
    local c0 = OT._stats.hidden_reads
    local a, b = lw:row(2), lw:row(31)
    chk("a Lua window record reads its shown rows without counting a hidden read", a == "row" and b == "last" and OT._stats.hidden_reads == c0)
    chk("and counts a hidden read for a row it hides", lw:row(10) == "row" and OT._stats.hidden_reads == c0 + 1 and not lw:has(10), OT._stats.hidden_reads - c0)
  end

  -- every production build is a pool job with the options of the plan, the text anchored
  do
    local seen = {}
    local real_submit, real_ptr = native.submit, native.submit_ptr
    native.submit = function(kind, data, opts, cb)
      seen[#seen + 1] = { how = "submit", kind = kind, data = data, opts = opts }
      return real_submit(kind, data, opts, cb)
    end
    native.submit_ptr = function(kind, req, len, anchor, opts, cb)
      local r = ffi.cast("jnv_outtext_req *", req)[0]
      seen[#seen + 1] = { how = "submit_ptr", kind = kind, len = len, anchor = anchor, opts = opts, text = tonumber(r.text), tlen = tonumber(r.len),
        head = tonumber(r.head), tail = tonumber(r.tail) }
      return real_ptr(kind, req, len, anchor, opts, cb)
    end
    local fo, fl = {}, nil
    local ok, err = pcall(function()
      local TT = ("job text\n"):rep(5) .. "last"
      OT.get({}, "s", TT)
      fl = OT.get(fo, "s", TT, 2.9, 1.5)
      OT.get({}, "s", TT, 2 ^ 40, -3)
      OT.get({}, "s", TT, 0, 0 / 0)
      settle()
    end)
    native.submit, native.submit_ptr = real_submit, real_ptr
    chk("the jobs were submitted", ok and #seen == 4, ok and #seen or err)
    local a, b, c, d = seen[1], seen[2], seen[3], seen[4]
    chk("a full record is native.submit(1536, text, ...) with the text itself", a and a.how == "submit" and a.kind == 1536 and rawequal(a.data, ("job text\n"):rep(5) .. "last"))
    chk("its options: priority visible, raw result, inline completion", a and a.opts.priority == "visible" and a.opts.raw == true and a.opts.inline == true, a and vim.inspect(a.opts))
    chk("a window record is native.submit_ptr(1537, request, 24, text, ...)", b and b.how == "submit_ptr" and b.kind == 1537 and b.len == 24 and b.anchor == ("job text\n"):rep(5) .. "last")
    chk("its options: priority visible, raw result, inline completion", b and b.opts.priority == "visible" and b.opts.raw == true and b.opts.inline == true, b and vim.inspect(b.opts))
    chk("the request points at the text's own bytes, with its length", b and b.tlen == #b.anchor and b.text == tonumber(ffi.cast("uintptr_t", ffi.cast("const char *", b.anchor))))
    chk("head and tail are floored: 2.9, 1.5 give 2, 1", b and b.head == 2 and b.tail == 1, b and ("%s %s"):format(tostring(b.head), tostring(b.tail)))
    chk("and so are the record's own head and tail: its key is (2, 1) and its window doc arrives and is used",
        fl and fl.head == 2 and fl.tail == 1 and rawequal(OT.get(fo, "s", ("job text\n"):rep(5) .. "last", 2, 1), fl)
        and type(fl.doc) == "table" and fl.doc.kind == "JNOW" and fl:row(6) == "last" and not fl:has(3),
        fl and ("head %s tail %s doc %s"):format(tostring(fl.head), tostring(fl.tail), type(fl.doc) == "table" and fl.doc.kind or tostring(fl.doc)))
    chk("and clamped to 0 .. 4294967295: 2^40, -3 give 4294967295, 0", c and c.head == 4294967295 and c.tail == 0, c and ("%s %s"):format(tostring(c.head), tostring(c.tail)))
    chk("a tail that is NaN is 0", d and d.head == 0 and d.tail == 0)
    chk("a head with no tail is a window with tail 0", (function() local r = OT.get({}, "s", "x", 3); return r.head == 3 and r.tail == 0 end)())
    settle()
  end

  -- The window request lives in memory the collector owns until the library
  -- copies it (inside native.submit_ptr), and a pointer to it does not keep it
  -- alive: the request must stay reachable through the whole call. Here every
  -- submit_ptr first runs two full collections and fills memory of the
  -- request's size with other values, then compares the request with what
  -- outtext.lua wrote (the anchor's address and length, head 2, tail 1). A
  -- request that changed is never handed to the library (a valid one goes
  -- instead), so a failure shows here and does not crash the process.
  -- What keeps it alive is the record (rec._req, a field of a reachable
  -- table, which no compiler drops), from before the call until it returned;
  -- a local of the calling frame does too on today's LuaJIT, but nothing in
  -- the language promises that, so the record's hold is checked as well.
  do
    local real_ptr = native.submit_ptr
    local changed, total, fresh_kept = 0, 0, {}
    local cur_o, held, released = nil, 0, 0
    native.submit_ptr = function(kind, req, len, anchor, opts, cb)
      total = total + 1
      local rec = cur_o and select(2, OT._cached(cur_o, "s"))
      if rec and rec._req ~= nil and ffi.cast("const char *", rec._req) == req then held = held + 1 end
      local want = tonumber(ffi.cast("uintptr_t", ffi.cast("const char *", anchor)))
      collectgarbage("collect")
      collectgarbage("collect")
      local junk = {}
      for i = 1, 4000 do
        local j = ffi.new("jnv_outtext_req[1]")
        j[0].text, j[0].len, j[0].head, j[0].tail = 0xdead0000 + i, 0x7fffffff, 77, 77
        junk[i] = j
      end
      local r = ffi.cast("const jnv_outtext_req *", req)[0]
      if tonumber(r.text) ~= want or tonumber(r.len) ~= #anchor or r.head ~= 2 or r.tail ~= 1 then
        changed = changed + 1
        local fresh = ffi.new("jnv_outtext_req[1]")
        fresh[0].text, fresh[0].len, fresh[0].head, fresh[0].tail = want, #anchor, 2, 1
        fresh_kept[#fresh_kept + 1] = fresh
        req = ffi.cast("const char *", fresh)
      end
      junk = nil
      return real_ptr(kind, req, len, anchor, opts, cb)
    end
    local good = 0
    local ok, err = pcall(function()
      for i = 1, 20 do
        local o = {}
        cur_o = o
        local r = OT.get(o, "s", ("row " .. i .. "\n"):rep(40) .. "end " .. i, 2, 1)
        cur_o = nil
        if r._req == nil then released = released + 1 end
        OT.await(5000)
        if type(r.doc) == "table" and r.doc.kind == "JNOW" and r:row(2) == "row " .. i and r:row(41) == "end " .. i and not r:has(3) then
          good = good + 1
        end
      end
    end)
    native.submit_ptr = real_ptr
    chk(("the window request outlives a collection inside submit_ptr: %d of %d requests changed"):format(changed, total),
        ok and total == 20 and changed == 0, ok and ("%d of %d changed"):format(changed, total) or err)
    chk("and every one of the 20 window records arrived with its rows", ok and good == 20, good)
    chk(("the record holds its request through the call (%d of 20) and lets go of it after (%d of 20)"):format(held, released),
        ok and held == 20 and released == 20)
    fresh_kept = nil
    settle()
  end

  -- with no window kind (an older library) a window record uses a full doc
  OT._force("nowindow")
  local nw = OT.get({}, "s", ("row\n"):rep(30) .. "last", 2, 1)
  OT._force(nil)
  chk("with the window kind off, a window record asks for a full doc and has every row", settle() and nw.doc and nw.doc.kind == "JNO1"
      and nw:has(10) and nw:row(10) == "row" and nw:n() == 31)

  -- B7: no record outlives its output
  collectgarbage()
  collectgarbage()
  local base = live()
  for i = 1, 1000 do
    local out = {}
    local r = OT.get(out, "r", T .. i, 2, 1)
    if i % 3 == 0 then r:row(1) end
    if i % 7 == 0 then OT.get(out, "r", T .. i) end
  end
  chk("1,000 outputs built: all arrive", settle(30000) == true and OT._pending() == 0, OT._pending())
  collectgarbage()
  collectgarbage()
  chk("jnv_live_buffers is back to its value after the outputs are dropped and two collections", live() == base, ("%d before, %d after"):format(base, live()))
  chk("and nothing is pending", OT._pending() == 0)
  -- rows of a record the output dropped
  local keep
  do
    local out = {}
    keep = OT.get(out, "r", T .. "keep", 3, 2)
    settle()
  end
  collectgarbage()
  collectgarbage()
  chk("a record read after its output was collected still works", keep:n() == 6 and keep:row(1) == "red" and keep:spans(1) ~= nil)
  chk("and its doc keeps its one buffer alive while the record lives", live() == base + 1, ("%d before, %d now"):format(base, live()))
  keep = nil
  collectgarbage()
  collectgarbage()
  chk("and the buffer is freed with the record", live() == base, ("%d before, %d after"):format(base, live()))

  -- Each accessor of a doc that reads its buffer (row, spans, last) holds the
  -- buffer itself: one kept after the doc and its record were dropped reads
  -- live memory. (The buffer is only read when it is still alive here, so a
  -- failure shows and does not crash.)
  for _, name in ipairs({ "row", "spans", "last" }) do
    collectgarbage()
    collectgarbage()
    local b0 = live()
    local f
    do
      local out = {}
      local r = OT.get(out, "r", T .. "held by " .. name) -- a full doc: last() reads the buffer
      settle()
      f = type(r.doc) == "table" and r.doc[name] or nil
      out, r = nil, nil
    end
    collectgarbage()
    collectgarbage()
    local held = f ~= nil and live() == b0 + 1
    chk(("a doc's %s, kept after the doc and its record were dropped, keeps the buffer alive"):format(name), held,
        ("%d before, %d now"):format(b0, live()))
    if held then
      local v, want
      if name == "row" then v, want = f(6), "zheld by row"
      elseif name == "spans" then
        local s = f(3)
        v, want = s and #s == 1 and s[1][1] == 0 and s[1][2] == 5, true
      else v, want = f(), 6 end
      chk(("and reads it (%s)"):format(name), v == want, vim.inspect(v))
    end
    f = nil
    collectgarbage()
    collectgarbage()
    chk(("and the buffer is freed once the %s accessor is dropped too"):format(name), live() == b0, ("%d before, %d after"):format(b0, live()))
  end
end

-- Rows read before a job ended come from the Lua builder; once the doc is there the
-- record holds one copy of them, not two.
do
  local rec = OT.get({}, "s", esc("<E>[31mred<E>[0m\nplain\n"))
  local before = rec:row(1)
  chk("E a row read while the job runs comes from the Lua builder", rec.job ~= nil and rec.lua ~= nil and before == "red", tostring(rec.job))
  OT.await(5000)
  chk("E ...and when the doc arrives the record lets the Lua builder's rows go", type(rec.doc) == "table" and rec.lua == nil, tostring(rec.lua))
  chk("E ...and the rows are the doc's", rec:row(1) == "red" and rec:row(2) == "plain" and rec.lua == nil)
  local w = OT.get({}, "s", ("row\n"):rep(50), 2, 2)
  local _ = w:row(1)
  OT.await(5000)
  local b0 = OT._stats.fallback_docs
  chk("E ...a hidden row of a window record makes it again when it is asked for", w.lua == nil and not w:has(10) and w:row(10) == "row"
      and OT._stats.fallback_docs == b0 + 1 and w.lua ~= nil, tostring(w.lua))
end

-- A doc that breaks an invariant is refused (rec.doc false, the Lua builder's
-- rows), or read without leaving its memory.
section("E2. a doc that breaks an invariant")
do
  local keep = {}
  -- bytes of a doc: header words, then the rows { off, len, span_first, span_count }, spans, styles and text
  local function mkdoc(d)
    local window = d.magic == "JNOW"
    local rows, spans, styles = d.rows or {}, d.spans or {}, d.styles or {}
    local text = d.text or ""
    local head = { d.nrows or #rows, #spans, #styles, #text, d.flags or 0 }
    if window then
      head[#head + 1], head[#head + 2], head[#head + 3], head[#head + 4] = d.npieces, d.head_rows, d.tail_first, d.last
    end
    local words = {}
    for _, v in ipairs(head) do words[#words + 1] = v end
    for _, r in ipairs(rows) do for k = 1, 4 do words[#words + 1] = r[k] end end
    for _, s in ipairs(spans) do for k = 1, 3 do words[#words + 1] = s[k] end end
    for _, s in ipairs(styles) do for k = 1, 4 do words[#words + 1] = s[k] end end
    local arr = ffi.new("uint32_t[?]", #words + 1)
    for i, v in ipairs(words) do arr[i - 1] = v end
    local body = ffi.string(arr, 4 * #words)
    -- the magic goes first, then the words (the first word of `words` is nrows)
    return d.magic .. body .. text .. (d.pad or "")
  end
  local function aligned(bytes)
    local arr = ffi.new("uint32_t[?]", math.ceil(#bytes / 4) + 1)
    ffi.copy(arr, bytes, #bytes)
    keep[#keep + 1] = arr
    return arr, #bytes
  end
  local function wrap_of(bytes, expect)
    local arr, len = aligned(bytes)
    return OT._wrap(arr, len, nil, expect)
  end

  -- the reference doc: 6 pieces "a","","","","e","f", head 1, tail 5..6, three entries
  local function good_window(over)
    local d = { magic = "JNOW", npieces = 6, head_rows = 1, tail_first = 5, last = 6,
      rows = { { 0, 1, 0, 0 }, { 1, 1, 0, 0 }, { 2, 1, 0, 0 } }, text = "aef" }
    for k, v in pairs(over or {}) do d[k] = v end
    return d
  end
  local gw = wrap_of(mkdoc(good_window()), "JNOW")
  chk("a consistent window doc is accepted and reads", gw ~= nil and gw.kind == "JNOW" and gw.n == 6 and gw.last() == 6 and gw.row(1) == "a"
      and gw.has(1) and not gw.has(2) and not gw.has(4) and gw.has(5) and gw.row(5) == "e" and gw.row(6) == "f" and gw.entries == 3, gw and gw.row(5))
  chk("a hidden piece reads nil from the doc and is not a row of it", gw and gw.row(2) == nil and gw.row(4) == nil and gw.row(7) == nil)
  local function refused(name, bytes, expect)
    local d, why = wrap_of(bytes, expect)
    chk("refused: " .. name, d == nil and type(why) == "string", tostring(why))
  end
  refused("tail_first = head_rows + 1", mkdoc(good_window({ tail_first = 2, rows = { { 0, 1, 0, 0 }, { 1, 1, 0, 0 }, { 2, 1, 0, 0 }, { 3, 1, 0, 0 }, { 4, 1, 0, 0 }, { 5, 1, 0, 0 } }, text = "abcdef" })))
  refused("tail_first past last", mkdoc(good_window({ tail_first = 7, last = 6 })))
  -- each of these breaks that invariant only (the entry counts, tail_first and the entry texts stay consistent)
  refused("last past npieces", mkdoc(good_window({ last = 7, rows = { { 0, 1, 0, 0 }, { 1, 1, 0, 0 }, { 2, 1, 0, 0 }, { 3, 1, 0, 0 } }, text = "aefg" })))
  refused("head_rows past npieces", mkdoc({ magic = "JNOW", npieces = 2, head_rows = 3, tail_first = 0, last = 2,
    rows = { { 0, 1, 0, 0 }, { 1, 1, 0, 0 }, { 2, 0, 0, 0 } }, text = "ab" }))
  refused("npieces 0", mkdoc({ magic = "JNOW", npieces = 0, head_rows = 0, tail_first = 0, last = 0, rows = {}, text = "" }))
  refused("one entry too many for head_rows and last", mkdoc(good_window({ rows = { { 0, 1, 0, 0 }, { 1, 1, 0, 0 }, { 2, 1, 0, 0 }, { 2, 1, 0, 0 } } })))
  refused("one entry too few", mkdoc(good_window({ rows = { { 0, 1, 0, 0 }, { 1, 1, 0, 0 } }, text = "ae" })))
  refused("the header's nrows disagrees with the table (length off)", mkdoc(good_window({ nrows = 4 })))
  refused("the entry of piece last holds no text", mkdoc(good_window({ rows = { { 0, 1, 0, 0 }, { 1, 1, 0, 0 }, { 2, 0, 0, 0 } }, text = "ae" })))
  refused("an entry after last in the head holds text", mkdoc({ magic = "JNOW", npieces = 6, head_rows = 3, tail_first = 0, last = 1,
    rows = { { 0, 1, 0, 0 }, { 1, 1, 0, 0 }, { 2, 0, 0, 0 } }, text = "ab" }))
  refused("the length is one byte long", mkdoc(good_window({ pad = "x" })))
  do
    local ok = mkdoc(good_window())
    refused("the length is one byte short", ok:sub(1, #ok - 1))
    refused("shorter than the window header", ok:sub(1, 30))
  end
  refused("a window doc where a full doc was asked for", mkdoc(good_window()), "JNO1")
  refused("a full doc where a window doc was asked for", mkdoc({ magic = "JNO1", rows = { { 0, 1, 0, 0 } }, text = "a" }), "JNOW")
  local dw = wrap_of(mkdoc({ magic = "JNOW", npieces = 6, head_rows = 2, tail_first = 0, last = 1, rows = { { 0, 1, 0, 0 }, { 1, 0, 0, 0 } }, text = "a" }), "JNOW")
  chk("a head longer than last reads its empty entries and hides nothing", dw ~= nil and dw.has(2) and dw.row(2) == "" and dw.has(3) and dw.row(3) == "" and dw.row(6) == "")
  local hd = wrap_of(mkdoc({ magic = "JNOW", npieces = 6, head_rows = 1, tail_first = 0, last = 6, rows = { { 0, 1, 0, 0 } }, text = "a" }), "JNOW")
  chk("with no tail the rows up to last are hidden and the ones after it are empty", hd ~= nil and hd.has(1) and not hd.has(2) and not hd.has(6) and hd.last() == 6)
  local z = wrap_of(mkdoc({ magic = "JNOW", npieces = 3, head_rows = 0, tail_first = 0, last = 0, rows = {}, text = "" }), "JNOW")
  chk("a window doc of no entries is fine (head 0, tail 0)", z ~= nil and z.has(1) and z.row(1) == "" and z.n == 3 and z.last() == 0)

  -- the full doc
  local gf = wrap_of(mkdoc({ magic = "JNO1", rows = { { 0, 1, 0, 0 }, { 1, 0, 0, 0 }, { 1, 2, 0, 0 } }, text = "abc" }), "JNO1")
  chk("a consistent full doc is accepted", gf ~= nil and gf.kind == "JNO1" and gf.n == 3 and gf.last() == 3 and gf.row(3) == "bc" and gf.has(2))
  refused("a full doc with a wrong magic", "JNOX" .. mkdoc({ magic = "JNO1", rows = { { 0, 1, 0, 0 } }, text = "a" }):sub(5))
  refused("a full doc with no rows", mkdoc({ magic = "JNO1", rows = {}, text = "" }))
  refused("a full doc one byte too long", mkdoc({ magic = "JNO1", rows = { { 0, 1, 0, 0 } }, text = "a", pad = "x" }))
  refused("a full doc shorter than the header", "JNO1abc")
  refused("a full doc whose header counts overflow its length", mkdoc({ magic = "JNO1", nrows = 7, rows = { { 0, 1, 0, 0 } }, text = "a" }))

  -- consistent header, wrong entries: memory safe, the bad entry reads as nothing
  local function bad_doc(d) return wrap_of(mkdoc(d), d.magic) end
  local d1 = bad_doc({ magic = "JNO1", rows = { { 0xfffffff0, 1, 0, 0 } }, text = "a" })
  chk("a row that points outside the text reads as an empty row", d1 ~= nil and d1.row(1) == "")
  d1 = bad_doc({ magic = "JNO1", rows = { { 0, 0xffffffff, 0, 0 } }, text = "a" })
  chk("a row longer than the text reads as an empty row", d1 ~= nil and d1.row(1) == "")
  d1 = bad_doc({ magic = "JNO1", rows = { { 0, 1, 0xfffffff0, 1 } }, text = "a", spans = { { 0, 1, 0 } }, styles = { { IDX + 1, 0, 0, 0 } } })
  chk("spans past the span table read as none", d1 ~= nil and d1.spans(1) == nil)
  local st = { { IDX + 1, 0, 0, 0 } }
  d1 = bad_doc({ magic = "JNO1", rows = { { 0, 18, 0, 2 } }, text = ("x"):rep(18), spans = { { 0, 3, 0 }, { 8, 18, 99 } }, styles = st })
  local s1 = d1 and d1.spans(1)
  chk("a span with a style that does not exist is dropped, the others stay", s1 ~= nil and #s1 == 1 and s1[1][1] == 0 and s1[1][2] == 3, vim.inspect(s1))
  d1 = bad_doc({ magic = "JNO1", rows = { { 0, 18, 0, 2 } }, text = ("x"):rep(18), spans = { { 0, 3, 0 }, { 8, 999, 0 } }, styles = st })
  s1 = d1 and d1.spans(1)
  chk("a span that ends past its row is dropped", s1 ~= nil and #s1 == 1 and s1[1][2] == 3, vim.inspect(s1))
  d1 = bad_doc({ magic = "JNO1", rows = { { 0, 18, 0, 2 } }, text = ("x"):rep(18), spans = { { 5, 5, 0 }, { 8, 18, 0 } }, styles = st })
  s1 = d1 and d1.spans(1)
  chk("an empty span is dropped", s1 ~= nil and #s1 == 1 and s1[1][1] == 8, vim.inspect(s1))
  d1 = bad_doc({ magic = "JNO1", rows = { { 0, 18, 0, 2 } }, text = ("x"):rep(18), spans = { { 8, 18, 0 }, { 2, 4, 0 } }, styles = st })
  s1 = d1 and d1.spans(1)
  chk("a span that starts before the previous one ended is dropped", s1 ~= nil and #s1 == 1 and s1[1][1] == 8, vim.inspect(s1))

  -- through a record: the arrival path refuses the doc and the record reads from the Lua builder
  local function arrive_with(bytes, head, tail, text)
    local arr, len = aligned(bytes)
    local fb = ffi.new("jnv_buf[1]")
    fb[0].ptr = ffi.cast("const uint8_t *", arr)
    fb[0].len = len
    keep[#keep + 1] = fb
    OT._force("fallback")
    local rec = OT.get({}, "s", text, head, tail)
    OT._force(nil)
    local f0, b0 = OT._stats.failures, OT._stats.arrivals
    OT._arrive(rec, true, ffi.cast("jnv_buf *", fb))
    return rec, OT._stats.failures - f0, OT._stats.arrivals - b0
  end
  local atext = "a\nb\nc\nd\ne\nf"
  local rec, df, da = arrive_with(mkdoc(good_window({ tail_first = 7 })), 1, 2, atext)
  chk("a record whose doc breaks an invariant gets doc == false and reads the Lua builder's rows", rec.doc == false and df == 1 and da == 0
      and rec:n() == 6 and rec:row(5) == "e" and rec:spans(5) == nil and rec:has(5), tostring(rec.doc))
  rec, df, da = arrive_with(mkdoc(good_window({ npieces = 0 })), 1, 2, atext)
  chk("npieces 0: doc == false", rec.doc == false and df == 1 and rec:row(6) == "f")
  rec, df, da = arrive_with(mkdoc(good_window()), 1, 2, atext)
  chk("a good doc through the same path is accepted, counted, and read", type(rec.doc) == "table" and df == 0 and da == 1 and rec:row(6) == "f" and rec:has(5) and not rec:has(3))
  rec, df, da = arrive_with(mkdoc(good_window()), 1, 1, atext)
  chk("a window doc the request would not have asked for (head 1, tail 1 hides the rows up to 5) is refused", rec.doc == false and df == 1 and rec:row(6) == "f"
      and not rec:has(5))
  rec, df, da = arrive_with(mkdoc({ magic = "JNO1", rows = { { 0, 1, 0, 0 } }, text = "a" }), 1, 2, atext)
  chk("a full doc offered to a window record is refused", rec.doc == false and df == 1)
  rec, df, da = arrive_with(mkdoc({ magic = "JNO1", rows = { { 0, 1, 0, 0 } }, text = "a" }), nil, nil, atext)
  chk("a full doc offered to a full record is accepted", type(rec.doc) == "table" and df == 0)
  -- a failed job: arrive with ok == false
  OT._force("fallback")
  local frec = OT.get({}, "s", atext)
  OT._force(nil)
  local f0 = OT._stats.failures
  OT._arrive(frec, false, "boom", 1)
  chk("a failed job gives doc == false and counts a failure", frec.doc == false and OT._stats.failures == f0 + 1 and frec:row(3) == "c")
  collectgarbage()
end

-- ── F. failures ──────────────────────────────────────────────────────────
section("F. failures")
do
  local text = esc("a<E>[31mb<E>[0m\rc\nd\ne\nf\ng") -- five rows
  local good = rows_of(new_lua(text))
  collectgarbage()
  collectgarbage()
  local base = live()
  local f0 = OT._stats.failures
  OT._kind_window = 9999
  local wrec = OT.get({}, "s", text, 1, 1)
  OT._kind_window = 1537
  local settled = settle(5000)
  chk("a window job the library refuses: the record gets doc == false", settled == true and wrec.doc == false and OT._pending() == 0, tostring(wrec.doc))
  chk("and counts a failure", OT._stats.failures == f0 + 1, OT._stats.failures - f0)
  chk("and reads the Lua builder's rows", wrec:n() == 5 and wrec:row(1) == good[1] and wrec:row(5) == "g" and wrec:spans(1) == nil and wrec:has(1) and not wrec:has(3))
  OT._kind = 9999
  local frec = OT.get({}, "s", text)
  OT._kind = 1536
  settle(5000)
  chk("a full job the library refuses: doc == false, the rows still come", frec.doc == false and same(rows_of(frec), good))
  chk("a refused record is not asked again", (function()
    local o = {}
    OT._kind = 9999
    local r = OT.get(o, "s", text)
    OT._kind = 1536
    settle(5000)
    local sub = OT._stats.submits
    local again = OT.get(o, "s", text)
    return rawequal(again, r) and again.doc == false and OT._stats.submits == sub
  end)())
  collectgarbage()
  collectgarbage()
  chk("failing jobs leave no buffer behind", live() == base, ("%d before, %d after"):format(base, live()))
  chk("with the kinds restored the library builds again", (function()
    local r = OT.get({}, "s", text, 1, 1)
    return settle(5000) and type(r.doc) == "table"
  end)())
  local ok = pcall(OT._force, "nonsense")
  chk("_force rejects a mode it does not know", not ok)
  local s0 = OT._stats.submits
  OT._force("fallback")
  chk("_force(\"fallback\") makes native_ready() false", OT.native_ready() == false)
  local fr = OT.get({}, "s", text, 1, 1)
  chk("and a get submits nothing", OT._stats.submits == s0 and fr.job == nil and fr.doc == nil and fr:row(1) == good[1])
  OT._force(nil)
  chk("_force(nil) undoes it", OT.native_ready() == true)
  chk("a record made while forced submits when asked for again after _force(nil)", (function()
    local o = {}
    OT._force("fallback")
    local r = OT.get(o, "s", text)
    OT._force(nil)
    local again = OT.get(o, "s", text)
    return rawequal(again, r) and again.job ~= nil and settle(5000) and type(again.doc) == "table"
  end)())
  -- a closed library context: the submit fails, the record falls back
  local f1 = OT._stats.failures
  local savedsubmit = native.submit
  native.submit = function() return nil, "closed" end
  local crec = OT.get({}, "s", text)
  native.submit = savedsubmit
  chk("a submit the library refuses at once gives doc == false and a failure", crec.doc == false and crec.job == nil and OT._stats.failures == f1 + 1
      and same(rows_of(crec), good), tostring(crec.doc))
  chk("and nothing is pending", OT._pending() == 0)
end

-- ── G. budgets ───────────────────────────────────────────────────────────
section("G. budgets B2, B2b, B2d (T2 part) and B2e")
local function mean_best(run, rounds, per)
  local best = math.huge
  for _ = 1, rounds do
    run(); run()
    local sum = 0
    for _ = 1, per do sum = sum + run() end
    best = math.min(best, sum / per)
  end
  return best
end

do
  local function stream(fmt)
    local lines = {}
    for i = 1, 20000 do lines[i] = fmt:format(i) end
    return table.concat(lines, "\n")
  end
  local STREAMS = {
    { "B2", stream("\27[38;5;33mline %d\27[0m") },
    { "B2b the no-reset stream", stream("\27[31mline %d\27[39m") },
  }
  for _, st in ipairs(STREAMS) do
    local label, TEXT = st[1], st[2]
    -- one run: the shown rows 1..500 and 19,996..20,000 with their spans from an arrived record (the library),
    -- and the same rows from the Lua builder (no spans)
    local function read_native()
      local rec = new_nat(TEXT, 507, 5)
      OT.await(10000)
      local t0 = hrtime()
      rec:n(); rec:last()
      for i = 1, 500 do rec:row(i); rec:spans(i) end
      for i = 19996, 20000 do rec:row(i); rec:spans(i) end
      return (hrtime() - t0) / 1e6, rec
    end
    local function read_lua()
      OT._force("fallback")
      local o = {}
      local t0 = hrtime()
      local rec = OT.get(o, "s", TEXT, 507, 5)
      rec:n(); rec:last()
      for i = 1, 500 do rec:row(i) end
      for i = 19996, 20000 do rec:row(i) end
      local dt = (hrtime() - t0) / 1e6
      OT._force(nil)
      return dt, rec
    end
    local _, nrec = read_native()
    local _, lrec = read_lua()
    chk(label .. ": the window record is a library doc with at most 512 entries", nrec.doc and nrec.doc.kind == "JNOW" and nrec.doc.entries <= 512 and nrec.doc.entries == 507 + 5,
        nrec.doc and nrec.doc.entries)
    chk(label .. ": it hides rows 508 to 19,995 and shows 507 and 19,996", not nrec:has(508) and not nrec:has(19995) and nrec:has(507) and nrec:has(19996))
    chk(label .. ": the stream has 20,000 rows, in both builders", nrec:n() == 20000 and lrec:n() == 20000 and nrec:row(20000) == "line 20000" and lrec:row(20000) == "line 20000"
        and nrec:row(1) == "line 1")
    chk(label .. ": row 1 has one span over `line 1`", (function() local sp = nrec:spans(1); return sp ~= nil and #sp == 1 and sp[1][1] == 0 and sp[1][2] == 6 end)())
    local best_n = mean_best(function() return (read_native()) end, 3, 10)
    local best_f = mean_best(function() return (read_lua()) end, 3, 10)
    io.write(("  %s: shown rows with spans from the arrived record %.3f ms, the Lua builder %.3f ms (mean of 10 runs, best of 3; n, last, rows 1 to 500 and the last 5)\n")
      :format(label, best_n, best_f))
    chk(("%s: the shown rows with spans from an arrived record take at most 0.5 ms (%.3f ms)"):format(label, best_n), best_n <= 0.5, best_n)
    chk(("%s: and at most half the Lua builder's time (%.3f ms against %.3f ms)"):format(label, best_n, best_f), best_n <= 0.5 * best_f)
    chk(("%s: the Lua builder stays under 5 ms (%.3f ms)"):format(label, best_f), best_f <= 5, best_f)
    -- the job itself: submit to arrival, printed for reference
    local t0 = hrtime()
    local r = new_nat(TEXT, 507, 5)
    OT.await(10000)
    local pool_ms = (hrtime() - t0) / 1e6
    local t1 = hrtime()
    local rf = new_nat(TEXT)
    OT.await(10000)
    io.write(("  %s: submit to arrival %.2f ms (window), %.2f ms (every row, for reference)\n"):format(label, pool_ms, (hrtime() - t1) / 1e6))
    local _ = r; local _ = rf
  end
end

-- A 50 MB colored stream of 2,000,000 rows, each what row(i) gives.
local function fifty_mb(row)
  local N = 2000000
  local parts, k = {}, 0
  local rows = {}
  for i = 1, N do
    rows[i] = row(i)
    if i % 4096 == 0 then k = k + 1; parts[k] = table.concat(rows, "\n", i - 4095, i) end
  end
  local rest_from = k * 4096 + 1
  if rest_from <= N then k = k + 1; parts[k] = table.concat(rows, "\n", rest_from, N) end
  rows = nil
  local TEXT = table.concat(parts, "\n")
  parts = nil
  collectgarbage()
  return TEXT, N
end

-- B2d: a 50 MB colored stream
do
  local TEXT, N = fifty_mb(function(i) return "\27[3" .. (i % 8) .. "mrow " .. i .. " text\27[0m" end)
  chk(("B2d: the stream is %d MB of %d colored rows"):format(math.floor(#TEXT / 1e6), N), #TEXT >= 50e6, #TEXT)

  local req = ffi.new("jnv_outtext_req[1]")
  req[0].text = ffi.cast("uintptr_t", ffi.cast("const char *", TEXT))
  req[0].len = #TEXT
  req[0].head = 507
  req[0].tail = 5
  local function best_of(n, f)
    local best = math.huge
    for _ = 1, n do
      local t0 = hrtime()
      local st, buf = f()
      local dt = (hrtime() - t0) / 1e6
      if buf ~= nil then native.free(buf) end
      if st ~= 0 then return nil, st end
      best = math.min(best, dt)
    end
    return best
  end
  local win_ms, wst = best_of(3, function() return native.call_raw_ptr(1537, ffi.cast("const char *", req), 24) end)
  local full_ms, fst = best_of(3, function() return native.call_raw(1536, TEXT) end)
  chk("B2d: the explicit calls of the window and the full build succeed", win_ms ~= nil and full_ms ~= nil, ("%s %s"):format(tostring(wst), tostring(fst)))
  if win_ms and full_ms then
    io.write(("  B2d: window build %.2f ms, full build %.2f ms (best of 3, explicit calls on the %d MB stream; hidden rows are not parsed)\n")
      :format(win_ms, full_ms, math.floor(#TEXT / 1e6)))
    chk(("B2d: the window build takes at most a tenth of the full build (%.2f ms against %.2f ms)"):format(win_ms, full_ms), win_ms <= full_ms / 10)
  end

  -- the record of the same text: the pool job, then the shown rows read from the record
  local fb0 = OT._stats.fallback_docs
  local t0 = hrtime()
  local rec = OT.get({}, "s", TEXT, 507, 5)
  local arrived = OT.await(20000)
  io.write(("  B2d: submit to arrival of the window record %.2f ms\n"):format((hrtime() - t0) / 1e6))
  chk("B2d: the window record arrives", arrived == true and type(rec.doc) == "table" and rec.doc.kind == "JNOW", tostring(rec.doc))
  chk("B2d: at most 512 window entries", rec.doc and rec.doc.entries <= 512, rec.doc and rec.doc.entries)
  local function shown()
    local r = OT.get({}, "s", TEXT, 507, 5)
    OT.await(20000)
    local ts = hrtime()
    for i = 1, 507 do r:row(i); r:spans(i) end
    for i = N - 4, N do r:row(i); r:spans(i) end
    return (hrtime() - ts) / 1e6, r
  end
  local best = mean_best(function() return (shown()) end, 3, 3)
  io.write(("  B2d: the 512 shown rows with their spans from the arrived record %.3f ms (mean of 3, best of 3)\n"):format(best))
  chk(("B2d: the shown rows with spans read from the arrived record in at most 2 ms (%.3f ms)"):format(best), best <= 2, best)
  local _, r1 = shown()
  chk("B2d: the rows are right", r1:n() == N and r1:row(1) == "row 1 text" and r1:row(507) == "row 507 text" and r1:row(N) == "row 2000000 text"
      and r1:has(507) and not r1:has(508) and not r1:has(N - 5) and r1:has(N - 4), r1:row(N))
  local sp = r1:spans(N)
  chk("B2d: the last row has its span", sp and #sp == 1 and sp[1][1] == 0 and sp[1][2] == #"row 2000000 text" and style_ok(sp[1][3], nil, { fg = IDX + (N % 8) }),
      vim.inspect(sp))
  chk("B2d: no Lua doc was made for the 50 MB text (the hidden rows were never parsed)", OT._stats.fallback_docs == fb0, OT._stats.fallback_docs - fb0)
  TEXT, rec, r1 = nil, nil, nil
  collectgarbage()
  collectgarbage()
end

-- B2e: a 50 MB log that never resets as a whole (Julia's printstyled clears the color
-- field by field). Exact colors need every hidden escape, so the carry reads them all:
-- a scan on a worker thread that builds no row. Its own bound: a third of the full build.
do
  local TEXT, N = fifty_mb(function(i) return "\27[3" .. (i % 8) .. "mrow " .. i .. " text\27[39m" end)
  chk(("B2e: the log is %d MB of %d colored rows with no full reset"):format(math.floor(#TEXT / 1e6), N), #TEXT >= 50e6, #TEXT)
  local req = ffi.new("jnv_outtext_req[1]")
  req[0].text = ffi.cast("uintptr_t", ffi.cast("const char *", TEXT))
  req[0].len = #TEXT
  req[0].head = 507
  req[0].tail = 5
  local function best_of(f)
    local best = math.huge
    for _ = 1, 3 do
      local t0 = hrtime()
      local st, buf = f()
      local dt = (hrtime() - t0) / 1e6
      if buf ~= nil then native.free(buf) end
      if st ~= 0 then return nil, st end
      best = math.min(best, dt)
    end
    return best
  end
  local win_ms = best_of(function() return native.call_raw_ptr(1537, ffi.cast("const char *", req), 24) end)
  local full_ms = best_of(function() return native.call_raw(1536, TEXT) end)
  chk("B2e: the explicit calls of the window and the full build succeed", win_ms ~= nil and full_ms ~= nil)
  if win_ms and full_ms then
    io.write(("  B2e: window build %.2f ms, full build %.2f ms, ratio %.3f (best of 3, explicit calls on the %d MB log; the carry reads every hidden escape, builds no row)\n")
      :format(win_ms, full_ms, win_ms / full_ms, math.floor(#TEXT / 1e6)))
    chk(("B2e: the window build takes at most a third of the full build (%.2f ms against %.2f ms)"):format(win_ms, full_ms), win_ms <= full_ms / 3)
  end
  local rec = OT.get({}, "s", TEXT, 507, 5)
  OT.await(20000)
  chk("B2e: at most 512 window entries, and the last row has the color the hidden rows leave", rec.doc and rec.doc.entries <= 512 and rec:row(N) == "row 2000000 text"
      and style_ok(rec:spans(N)[1][3], nil, { fg = IDX + (N % 8) }), rec.doc and rec.doc.entries)
  -- B2e on a store (G1-148, G1-153): the same log as a stream output that grows. The carry of
  -- the hidden rows is read once; every build after that, with the same cap, with another cap
  -- or after one more row, reads the rows added and the rows shown, so it takes at most a tenth
  -- of the full build as a bound by the shown lines (AN-07), as B2d's window does on a log that
  -- resets its colors.
  if type(OT.get_stream) == "function" and OT.native_ready() then
    local ncpu = vim.uv.available_parallelism()
    local o = { output_type = "stream", name = "stdout", text = TEXT }
    local first = OT.get_stream(o, 507, 5)
    OT.await(20000)
    chk("B2e store: the first window record of the loaded log arrives and has the last row", first.doc ~= nil and first.doc ~= false
        and first:row(N) == "row 2000000 text" and OT._store_of(o) ~= nil)
    local full = full_ms or 1
    local worst, same_cap, other_cap
    for try = 1, 3 do
      local l0 = (vim.uv.loadavg())
      local t0 = hrtime()
      local again = OT.get_stream(o, 507, 5)
      OT.await(20000)
      same_cap = (hrtime() - t0) / 1e6
      t0 = hrtime()
      local r2 = OT.get_stream(o, 100, 5)
      OT.await(20000)
      other_cap = (hrtime() - t0) / 1e6
      worst = 0
      for k = 1, 20 do
        OT.append(o, "\n\27[3" .. (k % 8) .. "mrow " .. (N + k) .. " text\27[39m")
        t0 = hrtime()
        local r = OT.get_stream(o, 507, 5)
        OT.await(20000)
        worst = math.max(worst, (hrtime() - t0) / 1e6)
      end
      local l1 = (vim.uv.loadavg())
      if worst <= full / 10 and same_cap <= full / 10 and other_cap <= full / 10 then break end
      if l0 > ncpu or l1 > ncpu then
        io.write(("  B2e store: try %d over its limit at a load above the CPU count (%.1f, %.1f on %d CPUs)\n"):format(try, l0, l1, ncpu))
      else
        break
      end
    end
    io.write(("  B2e store: same cap %.3f ms, another cap %.3f ms, worst of 20 builds after an appended row %.3f ms, a tenth of the full build %.2f ms\n")
      :format(same_cap, other_cap, worst, full / 10))
    chk(("B2e store: every later build takes at most a tenth of the full build (%.3f, %.3f and %.3f ms against %.2f ms)")
      :format(same_cap, other_cap, worst, full / 10), worst <= full / 10 and same_cap <= full / 10 and other_cap <= full / 10)
    local last = OT.get_stream(o, 507, 5)
    OT.await(20000)
    local sp = last:spans(last:n())
    chk("B2e store: the last row appended is there with its color", last:n() == N + 20 and last:row(last:n()) == ("row %d text"):format(N + 20)
        and sp ~= nil and style_ok(sp[1][3], nil, { fg = IDX + ((N + 20) % 8) }), tostring(last:row(last:n())))
  end
  TEXT, rec = nil, nil
  collectgarbage()
  collectgarbage()
end

-- B9: OT.await within its budget
do
  local big = ("\27[31mrow of a long text with some words in it\27[0m\n"):rep(400000)
  local ok = false
  local worst
  for attempt = 1, 5 do
    local r = OT.get({}, "s", big .. attempt)
    local t0 = hrtime()
    local done = OT.await(5)
    local dt = (hrtime() - t0) / 1e6
    worst = dt
    if done == false and dt <= 5 + 2 then ok = true end
    settle(20000)
    if ok or r.doc == nil then break end
  end
  chk(("B9: OT.await(5) on a pending large build returns false within the budget plus 2 ms (%.2f ms)"):format(worst or -1), ok, worst)
  chk("and the build still arrives afterwards", settle(20000) == true and OT._pending() == 0)
  big = nil
  collectgarbage()
end

-- ── H. many records, the large text wait, call counters ─────────────────
section("H. many records, the large text wait")
do
  -- 50 records at once: one on_doc call per tick
  vim.wait(100) -- earlier arrivals may have a call scheduled: let it run before the listeners are added
  local ticks = 0
  local function on_doc_fn() ticks = ticks + 1 end
  OT.on_doc(function() error("an on_doc function that fails") end)
  OT.on_doc(on_doc_fn)
  OT.on_doc(on_doc_fn)
  local recs = {}
  for i = 1, 50 do recs[i] = OT.get({}, "s", ("\27[3%dmrow %d\27[0m\nsecond\nthird"):format(i % 8, i), 1, 1) end
  chk("50 records are pending at once", OT._pending() == 50, OT._pending())
  chk("OT.await(2000) is true", OT.await(2000) == true and OT._pending() == 0)
  local all = true
  for i, r in ipairs(recs) do if not (type(r.doc) == "table" and r:row(1) == "row " .. i and r:spans(1) ~= nil) then all = false end end
  chk("and every record arrived with its spans", all)
  chk("on_doc has not run yet (it runs on the next loop tick, not inside the await)", ticks == 0, ticks)
  vim.wait(200, function() return ticks > 0 end, 5)
  vim.wait(50)
  chk("on_doc ran once for the 50 arrivals though the function was registered twice", ticks == 1, ticks)
  chk("a failing on_doc function does not stop the one after it", ticks == 1)
  local r = OT.get({}, "s", "\27[31mone more\27[0m")
  OT.await(2000)
  vim.wait(200, function() return ticks > 1 end, 5)
  chk("a later arrival calls on_doc again", ticks == 2, ticks)
  chk("a job the library refuses does not call on_doc", (function()
    local before = ticks
    OT._kind = 9999
    OT.get({}, "s", "\27[31mx\27[0m")
    OT._kind = 1536
    OT.await(2000)
    vim.wait(100)
    return ticks == before
  end)())
  chk("a job that fails when it arrives (OT._arrive with ok false) does not call on_doc", (function()
    local before = ticks
    local fr = OT.get(nil, "s", "\27[31mx\27[0m")
    local f0 = OT._stats.failures
    OT._arrive(fr, false, "x", 1)
    vim.wait(100)
    return ticks == before and fr.doc == false and OT._stats.failures == f0 + 1
  end)(), ticks)
  local _ = r

  -- a 70 KiB text with its job pending: the first row waits for the doc
  local big = ("\27[32m%s\27[0m\n"):format(("x"):rep(70)):rep(1000) -- about 80 KB
  local small = ("\27[32mabc\27[0m\n"):rep(100)
  chk("the big text is over OT.AWAIT_MIN and the small one under it", #big >= OT.AWAIT_MIN and #small < OT.AWAIT_MIN, #big)
  local fb0, calls_before = OT._stats.fallback_docs, { CALLS[1536] or 0, CALLS[1537] or 0 }
  local rb = OT.get({}, "s", big)
  chk("the job of the big text is pending", rb.doc == nil and rb.job ~= nil)
  local first = rb:row(1)
  chk("row(1) of a text of 64 KiB or more waits for its doc: it comes from the library", first == ("x"):rep(70) and type(rb.doc) == "table"
      and OT._stats.fallback_docs == fb0, ("fallback docs %d"):format(OT._stats.fallback_docs - fb0))
  chk("and its spans are there", rb:spans(1) ~= nil)
  local rw = OT.get({}, "s", big, 3, 2)
  local last = rw:last()
  chk("last() of a big window record waits too", type(rw.doc) == "table" and last == 1000 and rw:n() == 1001 and OT._stats.fallback_docs == fb0, last)
  local rs = OT.get({}, "s", small)
  chk("a small text with its job pending does not wait: the Lua builder answers", rs.doc == nil and rs:row(1) == "abc" and rs.doc == nil
      and OT._stats.fallback_docs == fb0 + 1, tostring(rs.doc))
  settle()
  chk("the small record gets its doc later and then reads from it", type(rs.doc) == "table" and rs:row(2) == "abc" and rs:spans(1) ~= nil)
  -- the bound itself: a text of exactly OT.AWAIT_MIN bytes waits, one a byte shorter does not
  do
    local line = "\27[32m" .. ("y"):rep(50) .. "\27[0m\n" -- 60 bytes
    local function sized(n)
      local s = line:rep(math.floor((n - 16) / #line))
      return s .. ("z"):rep(n - #s)
    end
    local exact, under = sized(OT.AWAIT_MIN), sized(OT.AWAIT_MIN - 1)
    chk("the two texts are OT.AWAIT_MIN and OT.AWAIT_MIN - 1 bytes", #exact == OT.AWAIT_MIN and #under == OT.AWAIT_MIN - 1, #exact .. " " .. #under)
    local fbE = OT._stats.fallback_docs
    local re = OT.get({}, "s", exact)
    local pe = re.doc == nil and re.job ~= nil
    local row_e = re:row(1)
    chk("a text of exactly OT.AWAIT_MIN bytes with its job pending waits: row(1) comes from the library",
        pe and row_e == ("y"):rep(50) and type(re.doc) == "table" and OT._stats.fallback_docs == fbE,
        ("pending %s doc %s fallback docs %d"):format(tostring(pe), tostring(re.doc), OT._stats.fallback_docs - fbE))
    local ru = OT.get({}, "s", under)
    local pu = ru.doc == nil and ru.job ~= nil
    local row_u = ru:row(1)
    chk("a text one byte shorter does not wait: the Lua builder answers",
        pu and row_u == ("y"):rep(50) and ru.doc == nil and OT._stats.fallback_docs == fbE + 1,
        ("pending %s doc %s fallback docs %d"):format(tostring(pu), tostring(ru.doc), OT._stats.fallback_docs - fbE))
    settle()
  end
  -- spans are read at paint time: they never wait, not even for a large text
  do
    local rp = OT.get({}, "s", big .. "spans")
    local pp = rp.doc == nil and rp.job ~= nil
    local t0 = hrtime()
    local s = rp:spans(1)
    local dt = (hrtime() - t0) / 1e6
    chk("spans(1) of a pending large record is nil at once and the record stays pending",
        pp and s == nil and rp.doc == nil and dt < 20, ("pending %s spans %s doc %s %.2f ms"):format(tostring(pp), tostring(s), tostring(rp.doc), dt))
    settle()
    chk("and once the doc arrived, spans(1) reads it", type(rp.doc) == "table" and rp:spans(1) ~= nil)
  end
  chk("a record whose job failed does not wait", (function()
    OT._kind = 9999
    local rr = OT.get({}, "s", big .. "f")
    OT._kind = 1536
    settle()
    local t0 = hrtime()
    rr:row(1)
    return rr.doc == false and (hrtime() - t0) / 1e6 < 50
  end)())
  -- the wait happens once per record: a job still running after the wait is not waited for again by every row read
  do
    local huge = ("\27[33mrow of a long text with some words in it\27[0m\n"):rep(200000) -- about 9 MB
    local real_await, waits = native.await, 0
    native.await = function(ids, ms) waits = waits + 1; return real_await(ids, ms) end
    local saved = OT.AWAIT_LARGE_MS
    OT.AWAIT_LARGE_MS = 0
    local rh = OT.get({}, "s", huge)
    local still = rh.doc == nil
    local fb1 = OT._stats.fallback_docs
    local a, b, c, d = rh:n(), rh:last(), rh:row(1), rh:has(2)
    local after = { waits = waits, doc = rh.doc, docs = OT._stats.fallback_docs }
    native.await = real_await
    OT.AWAIT_LARGE_MS = saved
    chk("a pending large record waits once, not once per accessor", still and after.waits == 1 and a == 200001 and b == 200000 and c:find("^row of a long") and d == true,
        ("waits %d, n %s, last %s"):format(after.waits, tostring(a), tostring(b)))
    chk("and the Lua builder answered while the job ran", after.doc == nil and after.docs == fb1 + 1, tostring(after.doc))
    chk("then the doc arrives and is used", settle(30000) == true and type(rh.doc) == "table" and rh:row(2) == c)
    huge = nil
    collectgarbage()
  end
  chk("the library's 1536 and 1537 call counters did not move (no synchronous call on this thread)",
      (CALLS[1536] or 0) == calls_before[1] and (CALLS[1537] or 0) == calls_before[2],
      ("1536 %d -> %d, 1537 %d -> %d"):format(calls_before[1], CALLS[1536] or 0, calls_before[2], CALLS[1537] or 0))
  settle()
end

finish()
