-- The image jobs of libjupynvim (kinds 1280 to 1289) as Lua calls: the byte
-- formats of core/native/src/image/wire.rs packed and read here, nothing
-- else. PROBE and PREPARE read the image where the editor holds it: their
-- request carries the address and length of the Lua string, which a
-- submitted job keeps referenced until its completion is handed over (see
-- native.lua submit_ptr), so no copy of a 5 MB image is made and nothing is
-- decoded or encoded in Lua.
--
--   Job.probe(src, enc, mime)            -> info | nil, err        (on this thread)
--   Job.probe_async(src, enc, mime, cb)  cb(info | nil, err)       (on a worker)
--   Job.prepare(src, req, cb)            cb(result | nil, err)     (on a worker)
--   Job.query(qid, wrap, medium, quiet)  -> name, escape | nil, err (medium "file": a file, "direct": a pixel in
--                                           the escape itself, no object and an empty name, else shared memory;
--                                           quiet: the terminal answers nothing, q=2)
--   Job.unlink(names), Job.shm_stat(names), Job.tty_size(pid), Job.tmux_wrap(s),
--   Job.display_scale(pid, cb)
--   Job.font_dir(path)                   -> count | nil, err      (a folder of font faces joins the SVG fonts)
--
-- A PREPARE result is { kind = "static" | "swap" | "replace", frames = {
-- { delay, bytes }, ... }, loops, terminal_bytes, names } for graphics and
-- { text = true, cols, rows, rows_runs = { { { count, fg, bg, fg256, bg256 }
-- ... }, ... } } for text mode.

local ffi = require("ffi")
local Native = require("jupynvim.native")

local M = {}

-- the wire codes
M.ENC = { auto = 0, raw = 1, base64 = 2 }
M.MIME = { sniff = 0, ["image/png"] = 1, ["image/jpeg"] = 2, ["image/gif"] = 3, ["image/webp"] = 4,
           ["image/bmp"] = 5, ["image/svg+xml"] = 6 }
M.MODE = { static = 0, animate = 1, text = 2 }
M.MEDIUM = { shm = 0, direct = 1, file = 2 }
M.FLAG_WRAP, M.FLAG_VIRTUAL, M.FLAG_DARK, M.FLAG_BLOCKS = 1, 2, 4, 16
-- PREPARE flags bit 3 (medium shm): the terminal reads temporary files too, so a canvas that cannot go by shared
-- memory goes by file before it goes direct
M.FLAG_FILE_OK = 8
M.FORMAT_NAME = { "png", "jpeg", "gif", "webp", "bmp", "svg" }

-- Private declarations: the requests are plain structs with the library's
-- natural alignment (the offsets of wire.rs: PROBE 24 bytes, PREPARE 60
-- bytes and the ids).
ffi.cdef([[
typedef struct jnvimg_probe {
  char magic[4]; uint8_t enc, mime; uint16_t pad; uint64_t ptr, len;
} jnvimg_probe;
typedef struct jnvimg_prepare {
  char magic[4]; uint32_t version; uint64_t ptr, len;
  uint8_t enc, mode, medium, flags, mime, pad0;
  uint16_t cols, rows, cell_w, cell_h, pad1;
  uint32_t disp_w, disp_h, bg_rgb, swap_cap_mb, nids;
  uint32_t ids[?];
} jnvimg_prepare;
]])

local PROBE_LEN = ffi.sizeof("jnvimg_probe")
local PREPARE_HEAD = ffi.offsetof("jnvimg_prepare", "ids")
assert(PROBE_LEN == 24 and PREPARE_HEAD == 60, "image_job: the request structs do not match wire.rs")

local u8p = ffi.typeof("const uint8_t*")
local u16p = ffi.typeof("const uint16_t*")
local u32p = ffi.typeof("const uint32_t*")
local u64p = ffi.typeof("const uint64_t*")

local function address_of(s)
  return tonumber(ffi.cast("uintptr_t", ffi.cast("const char*", s)))
end

-- little endian readers on a string (x86-64 and arm64 both allow the unaligned reads)
local function rd16(p, off) return tonumber(ffi.cast(u16p, p + off)[0]) end
local function rd32(p, off) return tonumber(ffi.cast(u32p, p + off)[0]) end
local function rd64(p, off) return tonumber(ffi.cast(u64p, p + off)[0]) end
-- keeps a request referenced across the call that reads it (a request the
-- library reads in place is not kept alive by the pointer to it)
local last_req

local function code_of(map, key, what)
  local c = map[key]
  if c == nil then error(("image_job: unknown %s %s"):format(what, tostring(key)), 3) end
  return c
end

-- the request of PROBE: the struct (the caller keeps it referenced while the library copies it)
local function probe_request(src, enc, mime)
  local r = ffi.new("jnvimg_probe")
  ffi.copy(r.magic, "JIP1", 4)
  r.enc = code_of(M.ENC, enc or "auto", "enc")
  r.mime = code_of(M.MIME, mime or "sniff", "mime")
  r.ptr = address_of(src)
  r.len = #src
  return r
end

local function parse_probe(out)
  if type(out) ~= "string" or #out ~= 32 or out:sub(1, 4) ~= "JIO1" then return nil, "image_job: a bad PROBE answer" end
  local p = ffi.cast(u8p, out)
  return {
    format = p[4], format_name = M.FORMAT_NAME[p[4]], animated = p[5] ~= 0, need_async = p[6] ~= 0,
    w = rd32(p, 8), h = rd32(p, 12), frames = rd32(p, 16), loops = rd32(p, 20),
    -- the 64-bit hash as text (a Lua number holds 53 bits)
    hash_text = ("%08x%08x"):format(rd32(p, 28), rd32(p, 24)),
  }
end

-- PROBE on this thread: the header and the hash, in a fraction of a
-- millisecond for any PNG. An SVG, and base64 text of a GIF or an animated
-- WebP longer than the library's header prefix, answer need_async (only the
-- format and the hash are known): the same job goes to a worker with
-- probe_async.
function M.probe(src, enc, mime)
  local req = probe_request(src, enc, mime)
  last_req = req
  local st, buf = Native.call_raw_ptr(Native.KIND.IMAGE_PROBE, ffi.cast("const char*", req), PROBE_LEN)
  last_req = nil
  if st == nil then return nil, tostring(buf) end
  if buf == nil then return nil, "image_job: no PROBE answer" end
  if st ~= 0 then return nil, Native.tostring(buf) or "image_job: PROBE failed" end
  return parse_probe(Native.tostring(buf))
end

-- cb(info) or cb(nil, message) on the main loop. Returns the job id, or nil, why.
function M.probe_async(src, enc, mime, cb, opts)
  local req = probe_request(src, enc, mime)
  local o = { priority = (opts and opts.priority) or "visible" }
  local id, why = Native.submit_ptr(Native.KIND.IMAGE_PROBE, ffi.cast("const char*", req), PROBE_LEN, { req, src }, o,
    function(ok, out)
      if not ok then return cb(nil, tostring(out)) end
      local info, err = parse_probe(out)
      cb(info, err)
    end)
  if not id then return nil, why end
  return id
end

-- PREPARE: r = { enc, mime, mode, medium, flags, cols, rows, cell_w, cell_h, disp_w, disp_h, bg_rgb,
-- swap_cap_mb, ids = { u32, ... } } (names of M.ENC, M.MIME, M.MODE, M.MEDIUM or the codes). The
-- request is packed here; the source string is the job's anchor.
local function prepare_request(src, r)
  local ids = r.ids or {}
  local req = ffi.new("jnvimg_prepare", #ids)
  ffi.copy(req.magic, "JIQ1", 4)
  req.version = 1
  req.ptr = address_of(src)
  req.len = #src
  req.enc = type(r.enc) == "number" and r.enc or code_of(M.ENC, r.enc or "auto", "enc")
  req.mode = type(r.mode) == "number" and r.mode or code_of(M.MODE, r.mode or "static", "mode")
  req.medium = type(r.medium) == "number" and r.medium or code_of(M.MEDIUM, r.medium or "shm", "medium")
  req.flags = r.flags or 0
  req.mime = type(r.mime) == "number" and r.mime or code_of(M.MIME, r.mime or "sniff", "mime")
  req.cols, req.rows, req.cell_w, req.cell_h = r.cols, r.rows, r.cell_w, r.cell_h
  req.disp_w, req.disp_h = r.disp_w, r.disp_h
  req.bg_rgb, req.swap_cap_mb = r.bg_rgb or 0, r.swap_cap_mb or 0
  req.nids = #ids
  for i = 1, #ids do req.ids[i - 1] = ids[i] end
  return req, PREPARE_HEAD + 4 * #ids
end
M._prepare_request = prepare_request

-- The answer of a graphics PREPARE ("JIR1") or a text one ("JIT1"; "JIT2" when
-- the block characters were asked for with FLAG_BLOCKS: the same bytes and one
-- more a cell, row by row, in `res.blocks`).
-- The mask of an SVG's drawing (wire.rs): `res.missing` holds the bits of the font packs whose faces the drawing's
-- characters need (0 to 19, the keys of image_fonts.FETCH), `res.beyond` is true when the HTML of a foreignObject
-- held what the layout does not model (bit 20).
M.FLAG_HTML_BEYOND = 2 ^ 20
function M._mask(res, mask)
  if mask == 0 then return end
  res.beyond = mask >= M.FLAG_HTML_BEYOND or nil
  res.missing = mask % M.FLAG_HTML_BEYOND
  if res.missing == 0 then res.missing = nil end
end

local function parse_prepare(out)
  if type(out) ~= "string" or #out < 8 then return nil, "image_job: a short PREPARE answer" end
  local p = ffi.cast(u8p, out)
  local magic = out:sub(1, 4)
  if magic == "JIR1" then
    local kind = p[4]
    local n = rd32(p, 8)
    local res = {
      kind = ({ [0] = "static", "swap", "replace" })[kind] or "static", loops = rd32(p, 12),
      terminal_bytes = rd64(p, 16), frames = {}, names = {},
    }
    -- an SVG's drawing: the font packs its characters need and the HTML flag (bytes 5 to 7)
    M._mask(res, p[5] + p[6] * 256 + p[7] * 65536)
    local at = 24
    for i = 1, n do
      if at + 8 > #out then return nil, "image_job: a truncated PREPARE answer" end
      local delay, len = rd32(p, at), rd32(p, at + 4)
      if at + 8 + len > #out then return nil, "image_job: a truncated PREPARE answer" end
      res.frames[i] = { delay = delay, bytes = out:sub(at + 9, at + 8 + len) }
      at = at + 8 + len
    end
    if at + 4 <= #out then
      local nn = rd32(p, at)
      at = at + 4
      for i = 1, nn do
        if at >= #out then break end
        local len = p[at]
        res.names[i] = out:sub(at + 2, at + 1 + len)
        at = at + 1 + len
      end
    end
    return res
  elseif magic == "JIT1" or magic == "JIT2" then
    local cols, rows = rd16(p, 4), rd16(p, 6)
    local res = { text = true, cols = cols, rows = rows, runs = {} }
    local at = 8
    for r = 1, rows do
      if at + 2 > #out then return nil, "image_job: a truncated text answer" end
      local nr = rd16(p, at)
      at = at + 2
      local row = {}
      for k = 1, nr do
        if at + 10 > #out then return nil, "image_job: a truncated text answer" end
        row[k] = { rd16(p, at), (p[at + 2] * 65536) + (p[at + 3] * 256) + p[at + 4],
                   (p[at + 5] * 65536) + (p[at + 6] * 256) + p[at + 7], p[at + 8], p[at + 9] }
        at = at + 10
      end
      res.runs[r] = row
    end
    if magic == "JIT2" then
      if at + cols * rows > #out then return nil, "image_job: a truncated text answer" end
      res.blocks = out:sub(at + 1, at + cols * rows)
      at = at + cols * rows
    end
    -- an SVG's mask, after everything else, when it is not 0
    if at + 4 <= #out then M._mask(res, rd32(p, at)) end
    return res
  end
  return nil, "image_job: an unknown PREPARE answer"
end
M._parse_prepare = parse_prepare

-- cb(result) or cb(nil, message) on the main loop. Returns the job id, or nil, why.
function M.prepare(src, r, cb, opts)
  local req, len = prepare_request(src, r)
  local o = { priority = (opts and opts.priority) or "visible" }
  local id, why = Native.submit_ptr(Native.KIND.IMAGE_PREPARE, ffi.cast("const char*", req), len, { req, src }, o,
    function(ok, out)
      if not ok then return cb(nil, tostring(out)) end
      local res, err = parse_prepare(out)
      cb(res, err)
    end)
  if not id then return nil, why end
  return id
end

function M.cancel(id) return Native.cancel(id) end

-- FONT_DIR: the faces of the font files in an absolute folder join the fonts SVG text is drawn with, from the
-- next drawing on. The count of font files in it, or nil and why.
function M.font_dir(path)
  local ok, out = Native.call(Native.KIND.FONT_DIR, path)
  if not ok then return nil, tostring(out) end
  if type(out) ~= "string" or #out ~= 4 then return nil, "image_job: a bad FONT_DIR answer" end
  return rd32(ffi.cast(u8p, out), 0)
end

-- IMAGE_QUERY: a three byte shared-memory object, or with medium "file" a three byte temporary
-- file, and the escape asking the terminal to read it (a=q); with medium "direct" no object is made
-- and the escape asks whether the terminal takes a pixel sent in the escape itself (t=d). Returns the
-- object's name (the file's path; "" for direct) and the escape.
function M.query(qid, wrap, medium, quiet)
  local req = Native.u32(qid) .. string.char((wrap and 1 or 0) + (quiet and 2 or 0))
  if medium ~= nil and medium ~= "shm" then
    req = req .. string.char(type(medium) == "number" and medium or code_of(M.MEDIUM, medium, "medium"))
  end
  local ok, out = Native.call(Native.KIND.IMAGE_QUERY, req)
  if not ok then return nil, tostring(out) end
  local n = out:byte(1)
  return out:sub(2, 1 + n), out:sub(2 + n)
end

local function names_request(names)
  local t = { string.char(#names % 256, math.floor(#names / 256)) }
  for _, n in ipairs(names) do t[#t + 1] = string.char(#n) .. n end
  return table.concat(t)
end

-- Remove the objects of these names (the library's own only); how many existed.
function M.unlink(names)
  if #names == 0 then return 0 end
  local ok, out = Native.call(Native.KIND.IMAGE_UNLINK, names_request(names))
  if not ok then return nil, tostring(out) end
  return rd32(ffi.cast(u8p, out), 0)
end

-- How many of these names still exist (nothing is removed): a terminal that
-- read an object unlinked it.
function M.shm_stat(names)
  if #names == 0 then return 0 end
  local ok, out = Native.call(Native.KIND.IMAGE_SHM_STAT, names_request(names))
  if not ok then return nil, tostring(out) end
  return rd32(ffi.cast(u8p, out), 0)
end

-- rows, cols, xpixel, ypixel of the terminal process `pid` is attached to.
function M.tty_size(pid)
  local ok, out = Native.call(Native.KIND.TTY_SIZE, Native.u32(pid))
  if not ok then return nil, tostring(out) end
  local p = ffi.cast(u8p, out)
  return rd16(p, 0), rd16(p, 2), rd16(p, 4), rd16(p, 6)
end

function M.tmux_wrap(s)
  local ok, out = Native.call(Native.KIND.TMUX_WRAP, s)
  if ok then return out end
  return nil, tostring(out)
end

-- cb(scale) with the device scale (1, 2, 1.5 ...) of the display the UI's
-- terminal is on. `priority` "visible" when images wait for it.
function M.display_scale(pid, cb, priority)
  local id, why = Native.submit(Native.KIND.DISPLAY_SCALE, Native.u32(pid), { priority = priority or "background" }, function(ok, out)
    if not ok or type(out) ~= "string" or #out ~= 2 then return cb(nil, tostring(out)) end
    cb(rd16(ffi.cast(u8p, out), 0) / 100)
  end)
  if not id then cb(nil, tostring(why)) end
  return id
end

-- ── text mode: the runs of a JIT1 or JIT2 answer as the rows of virtual lines ──
--
-- A cell of text mode is "▀" (the upper half): its foreground is the upper
-- pixel, its background the lower. Cells with the same two colours form one
-- run, one chunk of the row, drawn in a highlight group that carries the two
-- colours.
--
-- Neovim holds about 20,000 highlight groups for everything in a session and
-- never gives a name back, so the groups here are a pool of at most M.TX_CAP
-- names, `JupynvimTx_<n>`: each is defined for the colour pair that uses it
-- now. A picture holds the slots of its pairs (text_rows returns the hold)
-- until text_release; a slot nobody holds is defined again for another pair,
-- the one free for longest first, and a new name is made only when none is
-- free. A picture whose pairs do not fit what is free (the caller first takes
-- the pictures out of view off the pool, image.lua) keeps both pixels of
-- every cell all the same: its chunks name two groups each, one that sets the
-- foreground only and one that sets the background only, which Neovim draws
-- one over the other. Those come from a second, fixed set, `JupynvimTf_<rgb>`
-- and `JupynvimTb_<rgb>`: a colour at 4 bits a channel, at most 4096 names of
-- each kind, never defined for another colour, so no picture has to give one
-- back. A session makes at most M.TX_CAP + 2 * 4096 names here, however many
-- pictures it shows. (Snapping a picture's colours to fewer steps so that its
-- pairs fit the pool was measured and left out: a photograph keeps 2208 of
-- its 2358 pairs at 5 bits a channel and 1628 at 4, so what does not fit
-- exact does not fit snapped either. One group a colour instead of one a pair
-- is what bounds the second set.)
--
-- Neovim's table of groups is shared with the colour scheme and every other
-- plugin: it gives the ids 1 to M.HL_MAX in order, never takes one back, and
-- past the last one it refuses every new name of anybody (E849). So every new
-- name the image pipeline makes goes through M.new_name. Text mode's names
-- leave the last M.HEADROOM ids to the others, and the pool leaves the names
-- the fixed set may still need as well: with many groups defined before the
-- first picture the pool is smaller, never the fixed set, which is what draws
-- a picture when the pool cannot. A cell whose colour of the fixed set has no
-- id left is drawn in the terminal's default colours as the block character
-- the library chose for it (PREPARE flags bit 4, `res.blocks`): a two-part
-- block shape where the cell holds an edge ten steps wide in brightness or in
-- colour, or marks on flat paper, else its tone from the canvas at five
-- levels, so the picture keeps what its colours would have shown. The characters are
-- asked for only when a cell needs them (M.blocks_wanted, M.text_rows). The
-- groups graphics mode needs (one per image id or animation in use at once) are
-- outside that reserve: they get ids up to the table's last one, and are
-- refused only where Neovim itself gives none.

M.TX_CAP = 8192
M.SET_MAX = 2 * 4096     -- the names of the fixed set: 4096 of each kind
M.HL_MAX = 20000         -- the last group id Neovim gives (0.11 and 0.12)
M.HEADROOM = 2048        -- ids the pipeline never takes
M.HALF = "\u{2580}"

-- What is known of Neovim's table (of the editor, not of one pool: it stays
-- when the tests start a pool afresh, as the names do). top: the highest
-- group id a name of the pipeline got. Ids come in order, so that was the
-- size of the table then, and the table is at least as large now; 0 until
-- the first name is made. pool, fixed: how many names of the pool and of the
-- fixed set the table holds.
local HL = { top = 0, pool = 0, fixed = 0 }

local TX, SET
local function reset_pool()
  -- n: names made; cap: set once a name is refused (M.new_name); live: slots a
  -- picture holds; head, tail: the free slots, the one free for longest first;
  -- gen: counts :hi clear (a free slot's group is defined again when taken)
  -- lent: slots held for something other than a colour pair (M.spare_group).
  -- by_key maps a pair to the slot defined for it. A slot that is defined
  -- again for another pair leaves its old key behind (stale counts those) and
  -- a lookup takes a slot only while it still carries the key: taking each
  -- old key out as it goes keeps a nearly full table at one size, which
  -- LuaJIT then rebuilds for almost every new key (a picture of 8192 new
  -- pairs took 1.6 s in a pool of 8192 slots). The old keys are dropped
  -- together instead, once there are as many of them as slots (drop_key).
  TX = { n = 0, cap = nil, live = 0, slots = {}, by_key = {}, stale = 0, head = nil, tail = nil, gen = 0, lent = 0 }
  -- the fixed set: fg and bg map a 12-bit colour to its name, attrs a name to
  -- what it was defined with; full once a name is refused (M.new_name)
  SET = { fg = {}, bg = {}, attrs = {}, n = 0, full = false }
end
reset_pool()

-- false when Neovim does not take the group
local function define(name, attrs)
  return (pcall(vim.api.nvim_set_hl, 0, name, attrs))
end

-- How many ids a new name of `kind` must leave after its own: none for a
-- group graphics mode needs ("img", an image's placeholder cells; "anim", an
-- animation's), M.HEADROOM for a name of the fixed set ("fixed"), and for a
-- name of the pool ("pool", or anything else) the headroom and the names the
-- fixed set may still need (`fixed`: how many of them the table holds).
function M._reserve(kind, fixed)
  if kind == "img" or kind == "anim" then return 0 end
  if kind == "fixed" then return M.HEADROOM end
  return M.HEADROOM + M.SET_MAX - fixed
end

-- Whether the pipeline may use the group `name`, which it is about to make:
-- every new name goes through here. The name takes its id first, which says
-- how large Neovim's table is; it is kept only while the ids after it are at
-- least M._reserve(kind), so a group of graphics mode is refused only when
-- Neovim gives it no id. A name that is not kept is never defined or drawn
-- with. Never raises.
function M.new_name(name, kind)
  local reserve = M._reserve(kind, HL.fixed)
  -- A new name gets an id past the last one seen. When that is already too
  -- far the name is not asked for, so being refused costs no id (a name that
  -- exists costs none to ask for).
  if M.HL_MAX - (HL.top + 1) < reserve and vim.fn.hlID(name) == 0 then return false end
  local ok, id = pcall(vim.api.nvim_get_hl_id_by_name, name)
  if not ok or type(id) ~= "number" or id <= 0 then
    HL.top = M.HL_MAX          -- the table is full: nothing more is asked for
    return false
  end
  local keep = M.HL_MAX - id >= reserve
  if id > HL.top then
    HL.top = id
    if keep and kind == "fixed" then HL.fixed = HL.fixed + 1 end
  end
  return keep
end

-- How many slots the pool may have in all, for what is known of the table
-- (`top`: the highest id a name of the pipeline got; `fixed`, `pool`: how
-- many names of the fixed set and of the pool it holds): the names the pool
-- has plus the ids left for it above its reserve, never fewer than it has
-- (others may have taken ids since its last name) and at most M.TX_CAP.
function M._pool_cap(top, fixed, pool)
  local left = M.HL_MAX - top - M.HEADROOM - (M.SET_MAX - fixed)
  if left < 0 then left = 0 end
  return math.min(M.TX_CAP, pool + left)
end

-- the pool's cap now: what it made once a name was refused, else the sum
-- above (text_rows learns the table's size before text mode's first count)
local function pool_cap()
  if TX.cap then return TX.cap end
  return M._pool_cap(HL.top, HL.fixed, HL.pool)
end

local function free_push(s)
  s.prev, s.next = TX.tail, nil
  if TX.tail then TX.tail.next = s else TX.head = s end
  TX.tail = s
end
local function free_take(s)
  if s.prev then s.prev.next = s.next else TX.head = s.next end
  if s.next then s.next.prev = s.prev else TX.tail = s.prev end
  s.prev, s.next = nil, nil
end

-- The slot gives up the pair it was defined for (its key stays in by_key
-- until the next sweep); once the keys left behind are as many as the slots,
-- by_key is built afresh from the slots.
local function drop_key(s)
  if not s.key then return end
  s.key = false
  TX.stale = TX.stale + 1
  if TX.stale > TX.n then
    local keys = {}
    for i = 1, TX.n do
      local o = TX.slots[i]
      if o.key then keys[o.key] = o end
    end
    TX.by_key, TX.stale = keys, 0
  end
end

-- The slot of the pair `key` (fg * 2^24 + bg) for one more picture; nil when
-- none can be had.
local function acquire(key, fg, bg, f256, b256)
  local s = TX.by_key[key]
  if s and s.key ~= key then s = nil end      -- (defined again for another pair since)
  if s then
    if s.refs == 0 then
      -- free and still defined for this pair, unless :hi clear came since
      if s.gen ~= TX.gen and not define(s.name, s.attrs) then return nil end
      s.gen = TX.gen
      free_take(s)
      TX.live = TX.live + 1
    end
    s.refs = s.refs + 1
    return s
  end
  local attrs = { fg = fg, bg = bg, ctermfg = f256, ctermbg = b256 }
  s = TX.head
  if s then
    -- the slot free for longest is defined for this pair
    if not define(s.name, attrs) then return nil end
    free_take(s)
    drop_key(s)
  else
    -- (text_rows lets a picture in only when its new pairs fit the room, so
    -- the names made never pass the cap here)
    local name = "JupynvimTx_" .. (TX.n + 1)
    if not (M.new_name(name, "pool") and define(name, attrs)) then
      -- no id is left for the pool (another plugin made groups since the room
      -- was counted): it ends at what it has
      TX.cap = TX.n
      return nil
    end
    TX.n = TX.n + 1
    if TX.n > HL.pool then HL.pool = TX.n end
    s = { name = name, refs = 0, pool = TX }
    TX.slots[TX.n] = s
  end
  s.key, s.attrs, s.gen, s.refs = key, attrs, TX.gen, 1
  TX.by_key[key] = s
  TX.live = TX.live + 1
  return s
end

-- the distinct colour pairs of an answer (their keys), found once
local function pairs_of(res)
  local list = res.pair_keys
  if not list then
    list = {}
    local seen = {}
    for _, runs in ipairs(res.runs) do
      for _, run in ipairs(runs) do
        local key = run[2] * 0x1000000 + run[3]
        if not seen[key] then seen[key] = true; list[#list + 1] = key end
      end
    end
    res.pair_keys = list
  end
  return list
end

-- How many colour pairs the answer has, and how many of them no picture
-- holds yet (each of those takes a slot of the pool).
function M.text_need(res)
  local list = pairs_of(res)
  local n = 0
  for _, key in ipairs(list) do
    local s = TX.by_key[key]
    if not (s and s.key == key and s.refs > 0) then n = n + 1 end
  end
  return n, #list
end

-- the slots no picture holds (free ones and names that can still be made)
function M.text_room() return pool_cap() - TX.live end

-- A picture gives its slots back (once: a hold is spent by this).
function M.text_release(hold)
  if type(hold) ~= "table" or hold.spent then return end
  hold.spent = true
  for _, s in ipairs(hold) do
    if s.pool == TX and s.refs > 0 then
      s.refs = s.refs - 1
      if s.refs == 0 then
        TX.live = TX.live - 1
        if s.lent then s.lent = nil; TX.lent = TX.lent - 1 end
        free_push(s)
      end
    end
  end
end

-- A group for something that could get no name of its own (M.new_name
-- refused it: an image's placeholder cells): the slot of the pool free for
-- longest, defined for `attrs` and held until text_release(hold). Returns the
-- group's name and the hold, or nil when the pool has no free slot. The pool
-- makes no new name for it.
function M.spare_group(attrs)
  local s = TX.head
  if not s or not define(s.name, attrs) then return nil end
  free_take(s)
  drop_key(s)                                 -- (it answers for no pair while it is lent)
  s.attrs, s.gen, s.refs, s.lent = attrs, TX.gen, 1, true
  TX.live = TX.live + 1
  TX.lent = TX.lent + 1
  return s.name, { s }
end

-- the xterm 256-colour index nearest an 8-bit colour
local function cterm_of(r, g, b)
  if r == g and g == b then
    local i = math.floor((r - 8) / 10 + 0.5)
    if i < 0 then return 16 end
    if i > 23 then return 231 end
    return 232 + i
  end
  local function c6(v) return v < 48 and 0 or (v < 115 and 1 or math.floor((v - 35) / 40)) end
  return 16 + 36 * c6(r) + 6 * c6(g) + c6(b)
end

-- A colour at 4 bits a channel: each channel's nearest of the 16 steps.
local function snap12(c)
  local function step(sh) return math.floor((math.floor(c / sh) % 256) / 17 + 0.5) end
  return step(65536) * 256 + step(256) * 16 + step(1)
end

-- The group of the fixed set that gives one half of a cell its colour: `kind`
-- "fg" (the upper pixel) or "bg" (the lower one). nil when no id is left for
-- another name (M.new_name).
local function half_group(kind, colour)
  local c12 = snap12(colour)
  local name = SET[kind][c12]
  if name then return name end
  if SET.full then return nil end
  name = (kind == "fg" and "JupynvimTf_%03x" or "JupynvimTb_%03x"):format(c12)
  local r, g, b = math.floor(c12 / 256) * 17, math.floor(c12 / 16) % 16 * 17, c12 % 16 * 17
  local rgb, idx = r * 65536 + g * 256 + b, cterm_of(r, g, b)
  local attrs = kind == "fg" and { fg = rgb, ctermfg = idx } or { bg = rgb, ctermbg = idx }
  if not (M.new_name(name, "fixed") and define(name, attrs)) then
    SET.full = true
    return nil
  end
  SET[kind][c12], SET.attrs[name] = name, attrs
  SET.n = SET.n + 1
  return name
end

-- The character of each byte of an answer's `blocks`: 0 a space, k from 1 to
-- 32 the character U+257F + k (U+2580 to U+259F).
local BLOCK = { [0] = " " }
for k = 1, 32 do BLOCK[k] = "\226\150" .. string.char(127 + k) end

-- Whether the next PREPARE of text mode should ask for the block characters:
-- a name of the fixed set was refused in this session, so a picture may hold
-- cells no group is left for. (A picture that finds out otherwise is asked
-- for once more: M.text_rows.)
function M.blocks_wanted()
  return SET.full
end

-- The rows of a picture the pool has no room for: every cell keeps its two
-- pixels, each from its own group of the fixed set. Cells side by side that
-- come out the same are one chunk. A cell a name is refused for (Neovim has
-- no id left for one of its two colours) is the character of its byte of the
-- answer (`res.blocks`, one byte a cell, row by row) in Normal, and such
-- cells side by side are one chunk too. nil when such a cell is met and the
-- answer holds no characters.
local function split_rows(res)
  local rows = {}
  local blocks, cols = res.blocks, res.cols
  for r, runs in ipairs(res.runs) do
    local chunks, lf, lb, n, plain = {}, nil, nil, 0, nil
    local col = 0      -- the cells of this row before the run
    local function close()
      if plain then chunks[#chunks + 1] = { table.concat(plain), "Normal" }; plain = nil end
      if n > 0 then chunks[#chunks + 1] = { M.HALF:rep(n), { lf, lb } }; n = 0 end
    end
    for _, run in ipairs(runs) do
      local f, b = half_group("fg", run[2]), half_group("bg", run[3])
      if not (f and b) then
        -- (a cell with one name refused is drawn like one with both refused)
        if not blocks then return nil end
        if n > 0 then close() end
        plain = plain or {}
        local at = (r - 1) * cols + col
        for i = 1, run[1] do plain[#plain + 1] = BLOCK[blocks:byte(at + i) or 0] or " " end
      elseif f == lf and b == lb then
        n = n + run[1]
      else
        close()
        lf, lb, n = f, b, run[1]
      end
      col = col + run[1]
    end
    close()
    rows[r] = chunks
  end
  return rows
end

-- Rows of chunks ({ text, group }, ...), one list per row, `lead` not
-- included, and the hold of the pool's slots they use (text_release gives it
-- back). When the pool has no room for the picture's pairs: rows from the
-- fixed set ({ text, { foreground group, background group } }, ...) and no
-- hold; a cell that gets no group there is the character of the answer's
-- byte for it, in Normal. Returns nil, nil, "blocks" when such a cell is met
-- and the answer holds no characters (nothing is held then): the caller asks
-- for them with FLAG_BLOCKS. Never raises for want of a group.
function M.text_rows(res)
  -- The first name text mode makes in a session is one of the fixed set
  -- (black as the upper half): its id is the size of Neovim's table now,
  -- which the pool's room is counted against. (Before it nothing is known of
  -- the table, or only what it held when an image's group was last made.)
  if HL.fixed == 0 then half_group("fg", 0) end
  if M.text_need(res) <= M.text_room() then
    local hold, mine, rows, ok = {}, {}, {}, true
    for r, runs in ipairs(res.runs) do
      local chunks = {}
      for k, run in ipairs(runs) do
        local key = run[2] * 0x1000000 + run[3]
        local s = mine[key]
        if not s then
          s = acquire(key, run[2], run[3], run[4], run[5])
          if not s then ok = false; break end
          mine[key] = s
          hold[#hold + 1] = s
        end
        chunks[k] = { M.HALF:rep(run[1]), s.name }
      end
      if not ok then break end
      rows[r] = chunks
    end
    if ok then return rows, hold end
    M.text_release(hold)
  end
  local rows = split_rows(res)
  if not rows then return nil, nil, "blocks" end
  return rows, nil
end

-- :colorscheme runs :hi clear, which empties every group, these too: the
-- rows that name them would show no colour. The ones in use are defined
-- again (a free slot is when it is taken), and every name of the fixed set
-- made so far: at most M.TX_CAP + 2 * 4096 of them.
function M.define_groups_again()
  TX.gen = TX.gen + 1
  for i = 1, TX.n do
    local s = TX.slots[i]
    if s.refs > 0 and define(s.name, s.attrs) then s.gen = TX.gen end
  end
  for name, attrs in pairs(SET.attrs) do define(name, attrs) end
end

-- the pool as numbers: cap, names made, slots held (lent: those of them held
-- through spare_group), old keys not dropped yet, the names of the fixed set
-- made, and the highest group id a name of the pipeline got
function M.text_groups()
  return { cap = pool_cap(), made = TX.n, held = TX.live, lent = TX.lent, stale = TX.stale, fixed = SET.n, top = HL.top }
end

-- for the tests: forget the highlight groups defined here
function M._reset_groups() reset_pool() end

-- for the tests: how many keys the pool's table of pairs holds (the slots'
-- own and the old ones not dropped yet)
function M._keys()
  local n = 0
  for _ in pairs(TX.by_key) do n = n + 1 end
  return n
end

return M
