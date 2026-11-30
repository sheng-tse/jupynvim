-- Native Kitty graphics protocol, Unicode placeholder mode.
--
-- We do NOT depend on image.nvim. Implementation:
--   1. libjupynvim decodes the image, resizes it to the pixels it covers and
--      makes the Kitty escape (`a=t` data by shared memory, a temporary file
--      or direct chunks, then an explicit `a=p U=1 p=1` virtual placement);
--      this file writes it to the terminal with tty_write: nvim_ui_send when
--      a terminal UI takes it (Neovim 0.12+), in order with the screen; on
--      Neovim 0.11 the editor's stderr. The backend writes it itself only for
--      a headless editor that never had a terminal UI (the tests), or on
--      Neovim 0.11 for one whose stderr is not a terminal (see M.attach).
--      Without the library a PNG's escape (`a=t f=100 i=ID` data) is encoded
--      here and written the same way (M._upload_off).
--   2. Build placeholder text using U+10EEEE + row diacritic + col diacritic.
--   3. Render the text via virt_lines extmarks. The foreground color of each
--      placeholder encodes the image_id (24-bit RGB).
--   4. Kitty/Ghostty replaces placeholders with the actual image at draw time.
--      This survives Neovim's redraws because placeholders ARE buffer text.
--
-- Reference: https://sw.kovidgoyal.net/kitty/graphics-protocol/#unicode-placeholders

local log = require("jupynvim.log")
local M = {}
-- The animation helpers (one table: this chunk is near Lua's limits of locals and upvalues). Defined with
-- the registry's functions below, section "Animations".
local A = {}
M._A = A  -- (for the specs)

-- The 297 row/column diacritics defined by the Kitty protocol, in protocol order
-- (the same list as Ghostty 1.3.1 src/terminal/kitty/graphics_unicode.zig;
-- tests/spec/vkitty/vkitty_spec.py place/diacritics_match_lua and tests/e2e/lua_e2e.lua check it).
local DIACRITICS = {
  0x0305,0x030D,0x030E,0x0310,0x0312,0x033D,0x033E,0x033F,0x0346,0x034A,
  0x034B,0x034C,0x0350,0x0351,0x0352,0x0357,0x035B,0x0363,0x0364,0x0365,
  0x0366,0x0367,0x0368,0x0369,0x036A,0x036B,0x036C,0x036D,0x036E,0x036F,
  0x0483,0x0484,0x0485,0x0486,0x0487,0x0592,0x0593,0x0594,0x0595,0x0597,
  0x0598,0x0599,0x059C,0x059D,0x059E,0x059F,0x05A0,0x05A1,0x05A8,0x05A9,
  0x05AB,0x05AC,0x05AF,0x05C4,0x0610,0x0611,0x0612,0x0613,0x0614,0x0615,
  0x0616,0x0617,0x0657,0x0658,0x0659,0x065A,0x065B,0x065D,0x065E,0x06D6,
  0x06D7,0x06D8,0x06D9,0x06DA,0x06DB,0x06DC,0x06DF,0x06E0,0x06E1,0x06E2,
  0x06E4,0x06E7,0x06E8,0x06EB,0x06EC,0x0730,0x0732,0x0733,0x0735,0x0736,
  0x073A,0x073D,0x073F,0x0740,0x0741,0x0743,0x0745,0x0747,0x0749,0x074A,
  0x07EB,0x07EC,0x07ED,0x07EE,0x07EF,0x07F0,0x07F1,0x07F3,0x0816,0x0817,
  0x0818,0x0819,0x081B,0x081C,0x081D,0x081E,0x081F,0x0820,0x0821,0x0822,
  0x0823,0x0825,0x0826,0x0827,
  0x0829,0x082A,0x082B,0x082C,0x082D,0x0951,0x0953,0x0954,0x0F82,0x0F83,
  0x0F86,0x0F87,0x135D,0x135E,0x135F,0x17DD,0x193A,0x1A17,0x1A75,0x1A76,
  0x1A77,0x1A78,0x1A79,0x1A7A,0x1A7B,0x1A7C,0x1B6B,0x1B6D,0x1B6E,0x1B6F,
  0x1B70,0x1B71,0x1B72,0x1B73,0x1CD0,0x1CD1,0x1CD2,0x1CDA,0x1CDB,0x1CE0,
  0x1DC0,0x1DC1,0x1DC3,0x1DC4,0x1DC5,0x1DC6,0x1DC7,0x1DC8,0x1DC9,0x1DCB,
  0x1DCC,0x1DD1,0x1DD2,0x1DD3,0x1DD4,0x1DD5,0x1DD6,0x1DD7,0x1DD8,0x1DD9,
  0x1DDA,0x1DDB,0x1DDC,0x1DDD,0x1DDE,0x1DDF,0x1DE0,0x1DE1,0x1DE2,0x1DE3,
  0x1DE4,0x1DE5,0x1DE6,0x1DFE,0x20D0,0x20D1,0x20D4,0x20D5,0x20D6,0x20D7,
  0x20DB,0x20DC,0x20E1,0x20E7,0x20E9,0x20F0,0x2CEF,0x2CF0,0x2CF1,0x2DE0,
  0x2DE1,0x2DE2,0x2DE3,0x2DE4,0x2DE5,0x2DE6,0x2DE7,0x2DE8,0x2DE9,0x2DEA,
  0x2DEB,0x2DEC,0x2DED,0x2DEE,0x2DEF,0x2DF0,0x2DF1,0x2DF2,0x2DF3,0x2DF4,
  0x2DF5,0x2DF6,0x2DF7,0x2DF8,0x2DF9,0x2DFA,0x2DFB,0x2DFC,0x2DFD,0x2DFE,
  0x2DFF,0xA66F,0xA67C,0xA67D,0xA6F0,0xA6F1,0xA8E0,0xA8E1,0xA8E2,0xA8E3,
  0xA8E4,0xA8E5,0xA8E6,0xA8E7,0xA8E8,0xA8E9,0xA8EA,0xA8EB,0xA8EC,0xA8ED,
  0xA8EE,0xA8EF,0xA8F0,0xA8F1,0xAAB0,0xAAB2,0xAAB3,0xAAB7,0xAAB8,0xAABE,
  0xAABF,0xAAC1,0xFE20,0xFE21,0xFE22,0xFE23,0xFE24,0xFE25,0xFE26,0x10A0F,
  0x10A38,0x1D185,0x1D186,0x1D187,0x1D188,0x1D189,0x1D1AA,0x1D1AB,0x1D1AC,
  0x1D1AD,0x1D242,0x1D243,0x1D244,
}

local PLACEHOLDER = 0x10EEEE  -- the special Kitty placeholder code point

local function utf8(cp)
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + (cp % 0x40))
  elseif cp < 0x10000 then
    return string.char(
      0xE0 + math.floor(cp / 0x1000),
      0x80 + math.floor(cp / 0x40) % 0x40,
      0x80 + (cp % 0x40)
    )
  else
    return string.char(
      0xF0 + math.floor(cp / 0x40000),
      0x80 + math.floor(cp / 0x1000) % 0x40,
      0x80 + math.floor(cp / 0x40) % 0x40,
      0x80 + (cp % 0x40)
    )
  end
end

-- Build the placeholder text for one row of a `cols`-wide image at row index `row`.
-- Returns one chunk per column for a single virt_line (a chunk is { text, hl }).
local function build_row_chunks(image_id, row, cols, hl_group)
  local row_d = utf8(DIACRITICS[row + 1] or DIACRITICS[1])
  local cell = utf8(PLACEHOLDER) .. row_d
  local chunks = {}
  for c = 0, cols - 1 do
    local col_d = utf8(DIACRITICS[c + 1] or DIACRITICS[1])
    table.insert(chunks, { cell .. col_d, hl_group })
  end
  return chunks
end

-- Define a per-image highlight group with fg color encoding image_id.
-- Kitty uses the foreground color's 24-bit RGB to identify the image.
-- 0xRRGGBB where RR=high byte of (image_id >> 16) etc. The ids whose group
-- is defined are kept (hl_ids): :colorscheme runs :hi clear, which empties
-- these groups too, and M._groups_again defines them again. The name is
-- asked of new_name of image_job.lua, which knows Neovim's table of groups
-- and refuses a group of an image only when the table gives no id any more
-- (it is full; a name that exists costs nothing to ask for again). The id is
-- then carried by a free group of text mode's pool instead, held until the id
-- is freed (hl_ids[id] is then { name, hold }); nil when there is none either
-- (the caller fails the image). Never raises.
local hl_ids = {}
local function ensure_hl(image_id)
  local have = hl_ids[image_id]
  if type(have) == "table" then return have.name end      -- (the pool defines it again after :hi clear)
  local hl = "JupynvimImg_" .. image_id
  local r = bit.band(bit.rshift(image_id, 16), 0xff)
  local g = bit.band(bit.rshift(image_id, 8), 0xff)
  local b = bit.band(image_id, 0xff)
  -- Avoid pitch-black fg for low IDs: Kitty needs a non-zero color
  if r == 0 and g == 0 and b == 0 then b = 1 end
  -- (ctermfg may be needed for non-truecolor terminals; we target Kitty/Ghostty)
  local attrs = { fg = string.format("#%02x%02x%02x", r, g, b) }
  local J = require("jupynvim.notebook.image_job")
  if not J.new_name(hl, "img") then
    local name, hold = J.spare_group(attrs)
    if not name then return nil end
    hl_ids[image_id] = { name = name, hold = hold }
    return name
  end
  if not pcall(vim.api.nvim_set_hl, 0, hl, attrs) then return nil end
  hl_ids[image_id] = true
  return hl
end

-- Build virt_lines for a placement of `rows` x `cols` cells.
-- Returns list-of-list-of-{text, hl} suitable for nvim_buf_set_extmark `virt_lines`.
function M.build_virt_lines(image_id, rows, cols)
  local hl = ensure_hl(image_id)
  local out = {}
  if not hl then return out end
  for r = 0, rows - 1 do
    table.insert(out, build_row_chunks(image_id, r, cols, hl))
  end
  return out
end

-- ---------- per-cell placement state ----------

-- key -> the image (see the registry below) the key shows: image_id, rows, cols,
-- state, frames; keys that show equal bytes at one size share one table
local placements = {}
M._placements = placements

-- Base64 as it arrives from a notebook can be a list of strings and can carry
-- whitespace: a trailing newline from older Jupyter stacks and Colab, or one
-- every 76 characters from base64.encodebytes. Every decoder downstream
-- rejects whitespace. The plain finds keep the common, clean case to a memchr
-- instead of a pattern scan over megabytes.
function M.clean_b64(v)
  if type(v) == "table" then v = table.concat(v, "") end
  if type(v) ~= "string" then return nil end
  if v:find("\n", 1, true) or v:find("\r", 1, true)
     or v:find(" ", 1, true) or v:find("\t", 1, true) then
    v = (v:gsub("%s+", ""))
  end
  return v
end

-- Image data from a notebook goes into a Kitty APC as it is. A byte outside
-- the base64 alphabet (an ESC above all; C1 controls, CAN and SUB too) can
-- end the APC early and hand what follows to the terminal, so
-- ensure_transmitted refuses such a value before anything is written.
-- libc's strspn reads the value in one call through LuaJIT's FFI (about
-- 0.4 ns a byte); a NUL stops it early, which refuses the value too.
-- Without the FFI a pattern makes the same check, slower.
local B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/="
local b64_C
do
  local ok, ffi = pcall(require, "ffi")
  if ok then
    pcall(ffi.cdef, "size_t strspn(const char *s, const char *accept);")
    if pcall(function() return ffi.C.strspn("A", "A") end) then b64_C = ffi.C end
  end
end
M._b64_ffi = b64_C ~= nil   -- the spec turns the fast path off with false

-- True when every byte of s is in the base64 alphabet (A-Z a-z 0-9 + / =).
function M._b64_ok(s)
  if M._b64_ffi and b64_C then
    return tonumber(b64_C.strspn(s, B64_ALPHABET)) == #s
  end
  return not s:find("[^A-Za-z0-9+/=]")
end

-- ---------- image values ----------
--
-- The backend sends a raster image (PNG, JPEG, GIF, WebP, BMP) of an output as
-- msgpack bin, so the editor's model holds the image bytes themselves, and an
-- SVG as its XML text. Nothing cleans or re-joins them. Raw bytes become
-- base64 in one place only: b64_of, for what still takes base64 (a Kitty
-- payload). A markdown cell's embedded data URIs are base64 text already
-- (enc = "base64", see embedded.lua).

-- The image types an output's data can carry, in the order they are shown: a
-- GIF first so a bundle that holds one animates, an SVG before a PNG as VS
-- Code and JupyterLab rank them. Every place that lists image types uses it.
M.MIMES = { "image/gif", "image/svg+xml", "image/png", "image/jpeg", "image/webp", "image/bmp" }
local MIMES = M.MIMES

-- The text of a value that is a string, or a list of strings (nbformat's
-- multiline form) joined as it is: no white space is touched. nil for
-- anything else, a list with a non-string in it included.
function M.text_of(v)
  local t = type(v)
  if t == "string" then return v end
  if t ~= "table" then return nil end
  for i = 1, #v do
    if type(v[i]) ~= "string" then return nil end
  end
  return table.concat(v, "")
end
local text_of = M.text_of

-- A stand-in (core/src/notebook/lazy.rs): an image of the open's answer as
-- its box and a reference, { jnv_ref = { cell_id, index, mime }, format, w,
-- h, bytes, sum [, inline] }, whose bytes come when it nears a window
-- (notebook/image_fetch.lua) or a command needs them.
function M.is_lazy(v) return type(v) == "table" and type(v.jnv_ref) == "table" end

-- The stand-in a small image of an output came as (its bytes were in it, and
-- are the model's value now), for the box the image has until its header is
-- read: by the output's data table, which it lives as long as.
M._hints = setmetatable({}, { __mode = "k" })
function M.note_hint(data, mime, standin)
  local h = M._hints[data]
  if not h then h = {}; M._hints[data] = h end
  h[mime] = standin
end
function M.hint_of(data, mime)
  local h = M._hints[data]
  return h and h[mime] or nil
end

-- The first image type `data` (an output's data) holds, in MIMES order, and
-- its value as a string (a list is joined), or the stand-in that holds its
-- place. nil when there is none: a value of nothing but white space (a stray
-- newline) is no image, nor a stand-in with no width or height; the first
-- character that is not white space is found at once in a real image.
function M.first_image(data)
  if type(data) ~= "table" then return nil end
  for i = 1, #MIMES do
    local m = MIMES[i]
    local v = data[m]
    if v ~= nil then
      if type(v) == "table" and type(v.jnv_ref) == "table" then
        local w, h = tonumber(v.w), tonumber(v.h)
        if w and h and w > 0 and h > 0 then return m, v end
      else
        v = text_of(v)
        if v ~= nil and v:find("%S") then return m, v end
      end
    end
  end
  return nil
end

-- Whether `s` starts with the signature of a raster image: PNG, JPEG, GIF87a
-- or GIF89a, RIFF....WEBP, or a BMP file header (BM alone also starts base64
-- text, so the reserved fields must be zero, which base64 never holds, and the
-- information header one of the known sizes). The image library's rule, and
-- the backend's (core/src/notebook/lazy.rs is_raster): it sends a member as
-- bin only when its bytes pass it, so b64_of gives the file's text back.
-- tests/fixtures/images/signatures.json holds the cases both sides are held to.
local function raster_magic(s)
  local b1 = s:byte(1)
  if b1 == 0x89 then return s:sub(1, 8) == "\137PNG\r\n\26\n" end
  if b1 == 0xFF then return s:byte(2) == 0xD8 and s:byte(3) == 0xFF end
  if b1 == 0x47 then
    local h = s:sub(1, 6)
    return h == "GIF87a" or h == "GIF89a"
  end
  if b1 == 0x52 then return #s >= 12 and s:sub(1, 4) == "RIFF" and s:sub(9, 12) == "WEBP" end
  if b1 == 0x42 and #s >= 18 and s:byte(2) == 0x4D and s:sub(7, 10) == "\0\0\0\0" then
    local a, b, c, d = s:byte(15, 18)
    local dib = a + b * 256 + c * 65536 + d * 16777216
    return dib == 12 or dib == 40 or dib == 52 or dib == 56 or dib == 64 or dib == 108 or dib == 124
  end
  return false
end
M.raster_magic = raster_magic

-- (in a block: the module's main chunk is at Lua's limit of locals)
do
  local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  local B64_INDEX = {}
  for i = 1, #B64_CHARS do B64_INDEX[B64_CHARS:byte(i)] = i - 1 end

  -- Base64 text with no white space (of the alphabet, see _b64_ok), decoded as
  -- notebooks have it: its padding may be cut short and its last character may
  -- carry stray bits, as the image library and the backend read it (an image
  -- the backend sends as text for that reason still saves). nil when it is not
  -- base64. Text in the usual form is decoded as it is, with no copy.
  function M.b64_decode(clean)
    local ok, raw = pcall(vim.base64.decode, clean)
    if ok and raw then return raw end
    local n = #clean
    local pad = 0
    while pad < n and clean:byte(n - pad) == 61 do pad = pad + 1 end
    local body = clean:sub(1, n - pad)
    if body:find("=", 1, true) then return nil end
    local r = #body % 4
    local want = r == 0 and 0 or 4 - r
    if r == 1 or pad > want then return nil end
    if r ~= 0 then
      -- the last character's stray bits cleared: 2 of its bits are data after
      -- 2 characters of a group, 4 after 3
      local i = B64_INDEX[body:byte(-1)]
      if not i then return nil end
      i = i - i % (r == 2 and 16 or 4)
      body = body:sub(1, -2) .. B64_CHARS:sub(i + 1, i + 1) .. ("="):rep(want)
    end
    ok, raw = pcall(vim.base64.decode, body)
    if ok and raw then return raw end
    return nil
  end
end

-- The bytes of an image value, to be written to a file: raw bytes and an SVG's
-- text as they are, base64 decoded. enc = "base64" says the value is base64
-- text (a markdown cell's data URI): decoded, or nil when it is not. With no
-- enc, text that decodes to a raster image is decoded too (what a backend that
-- predates the bin transport sends, and a member the backend sends as its
-- text: base64 with its padding cut, say); anything else is returned as it is.
function M.bytes_of(v, enc)
  v = text_of(v)
  if v == nil then return nil end
  if enc ~= "base64" and (v == "" or raster_magic(v)) then return v end
  local clean = M.clean_b64(v)
  if clean ~= "" and M._b64_ok(clean) then
    local raw = M.b64_decode(clean)
    if raw and (enc == "base64" or raster_magic(raw)) then return raw end
  end
  if enc == "base64" then return nil end
  return v
end

-- Set by a spec to take the path of a machine without the image library.
M._native_off = false

-- The library's base64 once it is loaded. Never starts a load: a first open
-- is not for a call from the render path to wait on.
local function native_b64()
  if M._native_off then return nil end
  local ok, Native = pcall(require, "jupynvim.native")
  if not ok or type(Native) ~= "table" or not Native.KIND or not Native.KIND.B64_ENCODE then return nil end
  local okst, st = pcall(Native.status)
  if not okst or type(st) ~= "table" or st.state ~= "ok" then return nil end
  return Native
end

-- An image value as base64 text, for what takes base64 (a Kitty payload) and
-- for what writes a notebook: the inverse of the backend's transport. Raw
-- image bytes, one string that starts with an image signature (what the
-- backend sends as bin), are encoded; every other string, base64 already, an
-- SVG's XML or a damaged member's text, is returned as it is. nbformat's list
-- of lines is the file's text (the backend never sends bytes as a list): it
-- is joined, never encoded. Any other value (a stand-in, an object, a list
-- with a non-string in it, nil) is returned as it is.
-- The one place raw image bytes become base64.
function M.b64_of(v)
  if type(v) == "table" then
    if next(v) ~= nil and vim.islist(v) then
      local t = text_of(v)
      if t ~= nil then return t end
    end
    return v
  end
  if type(v) ~= "string" or v == "" or not raster_magic(v) then return v end
  local Native = native_b64()
  if Native then
    local ok, out = Native.call(Native.KIND.B64_ENCODE, v)
    if ok and type(out) == "string" then return out end
  end
  return vim.base64.encode(v)
end

-- A value of the editor's copy of a notebook as the file has it, for what
-- sends that copy out as the notebook's own (the model a restore gives a new
-- backend, the file the editor writes itself when no backend is left). The
-- backend's transport sends a raster member (MIMES without SVG) of every map
-- named `data`, at any depth, as bin (core/src/rpc/mod.rs to_mp): an output's
-- data, an update's data, the outputs of an Output widget in a widget's
-- state, a map named data in metadata. This gives back exactly those places:
-- each such member through b64_of, a stand-in's `inline` too, every other
-- value as it is. tests/fixtures/images/transport_places.json is the list of
-- places both sides are held to. A table with nothing to give back is
-- returned as it is, one with something is a new table with the same
-- metatable, so the editor's own tables never change. Once only, on what the
-- editor holds: b64_of encodes a string that starts like image bytes, so a
-- second pass would encode text such as "GIF89a..." that the first gave back.
do
  local RASTER = {}
  for i = 1, #MIMES do
    if MIMES[i] ~= "image/svg+xml" then RASTER[MIMES[i]] = true end
  end
  local function copy_of(t)
    local c = {}
    for k, v in pairs(t) do c[k] = v end
    return setmetatable(c, getmetatable(t))
  end
  local function member(x)
    if not M.is_lazy(x) then return M.b64_of(x) end
    local inline = x.inline
    local back = M.b64_of(inline)
    if back == inline then return x end
    local c = copy_of(x)
    c.inline = back
    return c
  end
  local function walk(v, in_data)
    local out
    for k, x in pairs(v) do
      local back = x
      if in_data and RASTER[k] then
        back = member(x)
      elseif type(x) == "table" then
        back = walk(x, k == "data")
      end
      if back ~= x then
        out = out or copy_of(v)
        out[k] = back
      end
    end
    return out or v
  end
  function M.file_form(v)
    if type(v) ~= "table" then return v end
    return walk(v, false)
  end
end

local rpc_client = nil
function M.set_client(c) rpc_client = c end

-- A backend on another host never becomes the writer: it cannot reach this
-- terminal, and every notebook's images would stop with it. It is only told
-- not to write, without waiting for the answer. While no local backend is
-- attached and running, the escapes are encoded here (see no_writer).
function M.attach_remote(client)
  if client and client.call then
    client:call("kitty_attach", { remote = true }, function(err)
      if err then log.debug("kitty_attach(remote): " .. tostring(err)) end
    end)
  end
end

-- Hash a base64 string roughly so we can detect when image content changes.
local function quick_hash(s)
  if not s or s == "" then return 0 end
  local h = 5381
  local n = #s
  local step = math.max(1, math.floor(n / 64))
  for i = 1, n, step do
    h = (h * 33 + string.byte(s, i)) % 0x7FFFFFFF
  end
  return h * n
end

-- tty_write (below) writes raw bytes to the user's terminal, trying in order:
--   0) nvim_ui_send, when a terminal UI takes it (Neovim 0.12+), in order
--      with the UI's own output (see ui_send_target)
--   1) chansend(v:stderr): the editor's stderr is the terminal itself, so
--      these bytes reach it beside the UI's own output, not in order with it
--   2) io.stdout
--   3) the path `tty` reports (resolve_tty), when there is a controlling tty
--   4) /dev/tty via libuv
--   5) /dev/tty via Lua io
-- Since Neovim 0.10 the editor process has no controlling tty (ENXIO), so
-- without nvim_ui_send it is 1). Nothing is written at all while no
-- terminal shows the editor (see writes_held). A gif frame's status request
-- (method "pace", see frame_room) goes only through 0).
local _resolved_tty = nil
local function resolve_tty()
  if _resolved_tty ~= nil then return _resolved_tty end
  -- ttyname(3) of the first of stdin, stdout, stderr that is a terminal: no
  -- process is started to ask (a signal landing in a blocked wait for one
  -- left Neovim running for good), and the answer is the same path tty(1) gives
  _resolved_tty = false
  local ok_ffi, ffi = pcall(require, "ffi")
  if ok_ffi then
    pcall(ffi.cdef, "const char *ttyname(int fd);")
    for fd = 0, 2 do
      local ok, name = pcall(function()
        local p = ffi.C.ttyname(fd)
        return p ~= nil and ffi.string(p) or nil
      end)
      if ok and type(name) == "string" and name ~= "" then
        _resolved_tty = name
        break
      end
    end
  end
  return _resolved_tty
end

M._resolve_tty = resolve_tty

-- tmux's `allow-passthrough on` only forwards escapes that arrive wrapped as
-- `ESC P tmux ; <body with internal ESCs doubled> ESC \`. Raw Kitty graphics
-- escapes get dropped silently otherwise. The Rust backend wraps its own TTY
-- writes (core/src/kitty.rs); per-frame GIF animation goes through THIS Lua
-- function, so it needs the same treatment or static images render but gifs
-- don't animate inside tmux.
local IN_TMUX = (vim.env.TMUX ~= nil and vim.env.TMUX ~= "")
  and not (vim.env.JUPYNVIM_DISABLE_TMUX_PASSTHROUGH ~= nil
           and vim.env.JUPYNVIM_DISABLE_TMUX_PASSTHROUGH ~= "")

local function tmux_wrap(s)
  -- the library wraps in one pass over the bytes (no pattern scan of a
  -- megabyte); without it the same text is built here
  if M._lib_mode and M._lib_mode() == "lib" then
    local ok, out = pcall(function() return require("jupynvim.notebook.image_job").tmux_wrap(s) end)
    if ok and type(out) == "string" then return out end
  end
  local doubled = s:gsub("\27", "\27\27")
  return "\27Ptmux;" .. doubled .. "\27\\"
end
M._tmux_wrap = tmux_wrap

-- Since Neovim 0.10 the TUI is its own process. Bytes that the editor
-- process (chansend to v:stderr) or the backend (/dev/tty) write to the
-- terminal reach it on another path than the TUI's own output, and the tty
-- does not keep the two apart: a write can land INSIDE one of the TUI's
-- escape sequences, e.g. between "ESC[38:2:59:" and "66:97m" of a LineNr
-- color. The terminal then drops the TUI's sequence, prints its tail as text
-- and leaves the cursor where the TUI does not expect it, so the rows drawn
-- after it (the box borders) land in the wrong cells until the screen is
-- cleared and redrawn. nvim_ui_send (0.12+) hands the bytes to the TUI,
-- which writes them between its own sequences.
--
-- terminal_ui(): a UI with a terminal that the writes reach is attached:
-- one with stdout_tty, or, without nvim_ui_send (Neovim 0.11), a terminal
-- attached with nvim --remote-ui that runs where the writes go (see
-- tui_here). Cached until a UI attaches or leaves (UIEnter, UILeave
-- below); vim.api is looked up on every call, never kept in a local.
-- ui_send_target(): that, and nvim_ui_send exists.
--
-- Neovim 0.11 lists a --remote-ui terminal with its term_name but without
-- stdout_tty (0.12 lists it), and with no nvim_ui_send the writes go to the
-- terminal the editor was started in: its stderr, or, when that is not a
-- terminal, its controlling terminal (through the backend). They reach that
-- UI when it runs there (the way back after a :detach in that terminal);
-- from another terminal they would land where another program draws (the
-- shell left in the first one), so that UI shows no images. Which one it is
-- is asked of the system once per UI (M._pid_in_my_terminal, with the
-- client's pid from its channel's client info); until the answer comes the
-- UI counts as elsewhere, and a yes is handled as the UI attaching. The
-- client describes itself (nvim_set_client_info, which carries the pid)
-- only after it attached, so a UI with no pid yet is asked about again on
-- its ChanInfo (below).
local ui_tty_cache = nil
M._had_ui = false  -- a terminal UI has been attached at some point
local tui_here = {}  -- UI channel -> true, false, or "asking"
local function ask_tui_here(chan)
  local ok, info = pcall(vim.api.nvim_get_chan_info, chan)
  local attrs = ok and type(info) == "table" and type(info.client) == "table" and info.client.attributes
  local pid = type(attrs) == "table" and tonumber(attrs.pid)
  if not pid then return end
  tui_here[chan] = "asking"
  M._pid_in_my_terminal(pid, function(here)
    tui_here[chan] = here == true
    if here == true then M._ui_changed("enter") end
  end)
end
local function terminal_ui()
  if ui_tty_cache ~= nil then return ui_tty_cache end
  local ok, uis = pcall(vim.api.nvim_list_uis)  -- errors in a fast (luv) callback
  if not ok then return false end
  local via_stderr = not vim.api.nvim_ui_send
  ui_tty_cache = false
  for _, ui in ipairs(uis) do
    if ui.stdout_tty then
      ui_tty_cache = true
    elseif via_stderr and type(ui.term_name) == "string" and ui.term_name ~= "" and ui.chan then
      M._had_ui = true
      if tui_here[ui.chan] == nil then ask_tui_here(ui.chan) end
      if tui_here[ui.chan] == true then ui_tty_cache = true end
    end
  end
  if ui_tty_cache then M._had_ui = true end
  return ui_tty_cache
end

-- What the system says about one process: proc_tty(pid) returns tty, args:
-- its controlling terminal's device number (false when it has none) and its
-- argument words joined by spaces. A process that is gone gives false, "".
-- nil means this system has no direct way (see the two kinds below) or a call
-- failed in another way, and the caller asks ps. A live process whose
-- arguments cannot be read has args "" (a client that cannot be told from
-- a --remote-ui one counts as none): so has one whose exec is not done yet,
-- but a client has long started when its channel names its pid.
--
-- Linux reads /proc/<pid>/stat (tty_nr, the fifth field after the last ")" of
-- the command name) and /proc/<pid>/cmdline. macOS asks proc_pidinfo for
-- PROC_PIDTBSDINFO (e_tdev) and sysctl for KERN_PROCARGS2 through LuaJIT's
-- FFI. Both use the device number st_rdev has, so a terminal's fs_stat
-- compares with them directly. No process is started: nothing waits on a
-- program that a busy host answers slowly (ps reads the whole process table
-- and was stopped by its timeout under load, which made the answer no).
local proc_tty
-- (one block: this module is at Lua's limit of 200 locals in a function, so what
-- the system's answer needs stays out of the module's own scope)
do
  local PROC_PIDTBSDINFO, PROC_BSDINFO_SIZE, NO_TTY_MAC = 3, 136, 0xffffffff
  local MAC_CDEF = [[
  struct jupynvim_proc_bsdinfo {
    uint32_t pbi_flags, pbi_status, pbi_xstatus, pbi_pid, pbi_ppid;
    uint32_t pbi_uid, pbi_gid, pbi_ruid, pbi_rgid, pbi_svuid, pbi_svgid, rfu_1;
    char pbi_comm[16], pbi_name[32];
    uint32_t pbi_nfiles, pbi_pgid, pbi_pjobc, e_tdev, e_tpgid;
    int32_t pbi_nice;
    uint64_t pbi_start_tvsec, pbi_start_tvusec;
  };
  int jupynvim_proc_pidinfo(int pid, int flavor, uint64_t arg, void *buffer, int buffersize) __asm__("proc_pidinfo");
  int jupynvim_sysctl(int *name, unsigned int namelen, void *oldp, size_t *oldlenp, void *newp, size_t newlen) __asm__("sysctl");
  ]]
  local has_ffi, ffi = pcall(require, "ffi")
  local pidtty_kind = nil  -- "linux", "macos", or nil: no direct way here
  if vim.uv.os_uname().sysname == "Linux" then
    pidtty_kind = "linux"
  elseif has_ffi and type(jit) == "table" and jit.os == "OSX" then
    -- declared once per process: a module loaded again must not fail on it
    -- (the names are this module's own, the asm labels name the C symbols)
    if not pcall(ffi.typeof, "struct jupynvim_proc_bsdinfo") then pcall(ffi.cdef, MAC_CDEF) end
    local ok, sz = pcall(ffi.sizeof, "struct jupynvim_proc_bsdinfo")
    if ok and sz == PROC_BSDINFO_SIZE
      and pcall(function() return ffi.C.jupynvim_proc_pidinfo, ffi.C.jupynvim_sysctl end) then
      pidtty_kind = "macos"
    end
  end
  -- true where proc_tty can answer; the spec sets it false to reach ps
  M._pidtty_direct = pidtty_kind ~= nil

  -- A file the system makes up (/proc/...), read whole with libuv. nil and the
  -- error's name when it cannot be opened or read ("ENOENT": no such process).
  local function read_whole(path)
    local fd, _, name = vim.uv.fs_open(path, "r", 438)
    if not fd then return nil, name end
    local parts, failed = {}, nil
    while true do
      local chunk, _, rname = vim.uv.fs_read(fd, 65536, -1)
      if chunk == nil then failed = rname or "EIO"; break end
      if chunk == "" then break end
      parts[#parts + 1] = chunk
    end
    vim.uv.fs_close(fd)
    if failed then return nil, failed end
    return table.concat(parts)
  end

  local function proc_tty_linux(pid)
    local stat, why = read_whole("/proc/" .. pid .. "/stat")
    if not stat then
      -- no such process; unless /proc is not there at all, then no way to tell
      if (why == "ENOENT" or why == "ESRCH") and vim.uv.fs_stat("/proc/self/stat") then return false, "" end
      return nil
    end
    -- pid (comm) state ppid pgrp session tty_nr ...: comm can hold ")" and
    -- spaces, so the fields start after the last ")"
    local rest = stat:match("^.*%)(.*)$")
    local nr = rest and tonumber(rest:match("^%s+%S+%s+%S+%s+%S+%s+%S+%s+(%-?%d+)"))
    if not nr then return nil end
    local cmd = read_whole("/proc/" .. pid .. "/cmdline") or ""
    return nr ~= 0 and nr or false, (cmd:gsub("%z", " "):gsub("%s+$", ""))
  end

  local argmax_mac = nil
  -- KERN_PROCARGS2: int32 argc, the executable's path, NUL padding, then argc
  -- NUL-ended words (the environment follows them)
  local function args_mac(pid)
    if not argmax_mac then
      local n, len = ffi.new("int[1]"), ffi.new("size_t[1]", 4)
      if ffi.C.jupynvim_sysctl(ffi.new("int[2]", 1, 8), 2, n, len, nil, 0) ~= 0 or n[0] <= 4 then return "" end
      argmax_mac = n[0]
    end
    local buf, len = ffi.new("char[?]", argmax_mac), ffi.new("size_t[1]", argmax_mac)
    if ffi.C.jupynvim_sysctl(ffi.new("int[3]", 1, 49, pid), 3, buf, len, nil, 0) ~= 0 then return "" end
    local total = tonumber(len[0])
    if total <= 4 then return "" end
    local s, argc = ffi.string(buf, total), ffi.cast("int *", buf)[0]
    local pos = s:find("\0", 5, true)  -- the end of the executable's path
    pos = pos and s:find("[^%z]", pos)
    local words = {}
    while pos and #words < argc do
      local e = s:find("\0", pos, true)
      if not e then break end
      words[#words + 1] = s:sub(pos, e - 1)
      pos = e + 1
    end
    return table.concat(words, " ")
  end

  local function proc_tty_mac(pid)
    local info = ffi.new("struct jupynvim_proc_bsdinfo[1]")
    local n = ffi.C.jupynvim_proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, info, PROC_BSDINFO_SIZE)
    if n ~= PROC_BSDINFO_SIZE then
      if n <= 0 and ffi.errno() == 3 then return false, "" end  -- ESRCH
      return nil
    end
    local dev = tonumber(info[0].e_tdev)
    return dev ~= NO_TTY_MAC and dev or false, args_mac(pid)
  end

  proc_tty = function(pid)
    if not pidtty_kind or type(pid) ~= "number" then return nil end
    local ok, tty, args = pcall(pidtty_kind == "linux" and proc_tty_linux or proc_tty_mac, pid)
    if not ok then return nil end
    return tty, args
  end
end
M._proc_tty = proc_tty

-- Does process `pid` run in the terminal the writes reach (the same device
-- is its controlling terminal), and is it a --remote-ui client? Without
-- nvim_ui_send the writes reach the editor's stderr when that is a terminal
-- (tty_write); when it is not (nvim --headless started with stderr on a
-- file), the backend writes them to the editor's controlling terminal
-- (local mode, see M.attach), so that one is compared. cb(true or false) on
-- the main loop. The system answers it here, in this process (proc_tty
-- above); where it cannot (M._pidtty_direct false: a system with neither
-- /proc nor proc_pidinfo, or a call that failed) ps answers, in a few ms
-- and stopped after 3 s. No answer, a process that is gone or one elsewhere
-- (another terminal, another machine), no terminal to compare with: false.
function M._pid_in_my_terminal(pid, cb)
  local function answer(v) vim.schedule(function() cb(v) end) end
  local err = vim.uv.guess_handle(2) == "tty" and vim.uv.fs_fstat(2)
  local me = vim.uv.os_getpid()
  if M._pidtty_direct then
    local client_tty, client_args = proc_tty(pid)
    local target, known = err and err.rdev, client_tty ~= nil
    if known and not target then
      local mine = proc_tty(me)
      known, target = mine ~= nil, mine or nil
    end
    if known then
      answer(target ~= nil and client_tty == target and (client_args or ""):find("--remote-ui", 1, true) ~= nil)
      return
    end
  end
  local ok = pcall(vim.system, { "ps", "-o", "pid=", "-o", "tty=", "-o", "args=", "-p", pid .. "," .. me },
    { text = true, timeout = 3000 }, function(r)
      local tty_of, args_of = {}, {}
      for line in (r.stdout or ""):gmatch("[^\n]+") do
        local p, tty, args = line:match("^%s*(%d+)%s+(%S+)%s*(.-)%s*$")
        if p then tty_of[tonumber(p)], args_of[tonumber(p)] = tty, args end
      end
      local function dev(tty)
        local st = tty and vim.uv.fs_stat("/dev/" .. tty)
        return st and st.rdev or nil
      end
      local target = err and err.rdev or dev(tty_of[me])
      if not target then answer(false); return end
      local client = (args_of[pid] or ""):find("--remote-ui", 1, true) and dev(tty_of[pid])
      answer(client == target)
    end)
  if not ok then answer(false) end
end
local function ui_send_target()
  if not vim.api.nvim_ui_send then return false end
  return terminal_ui()
end
M._ui_send_target = ui_send_target
-- Do tty_write's writes reach a terminal? With nvim_ui_send they go to the
-- terminal UIs. Without it they go to the editor's stderr, a terminal for
-- every TUI editor but not for nvim --headless started with stderr on a
-- file; there only the backend's local mode, which writes to the editor's
-- controlling terminal, reaches one (M.attach).
local function lua_writes_reach_terminal()
  return vim.api.nvim_ui_send ~= nil or vim.uv.guess_handle(2) == "tty"
end

-- Nothing is written while no terminal shows the editor: it is suspended
-- (CTRL-Z), or a terminal UI was attached and none that the writes reach is
-- now (:detach, a --remote-ui client that left, on Neovim 0.11 one in
-- another terminal; see terminal_ui), or tmux shows the pane on no terminal
-- (M._tmux_hidden). On the fallback path such a write would go
-- into a terminal that another program draws on by then (the shell the user
-- went back to), out of order with it. Each held write is counted, and what
-- it carried is noted (note_held) and sent again once a terminal shows the
-- editor (replay_held). The same holds for what the backend is asked to
-- write in its local mode (backend_held). A headless editor that never had
-- a terminal UI (the tests) is not held. Once the editor is quitting
-- (VimLeavePre) nothing more is written either.
M._suspended = false
M._leaving = false
-- tmux does not show the pane (image_tmux.lua, M._tmux_state): its window is not current, a sibling is zoomed over it,
-- it is in copy mode. tmux drops what the pane writes for the terminal then, so nothing is written either.
M._tmux_hidden = false
-- tmux redraws its clients after the editor sets a hook, and drops the pane's passthrough while a redraw waits
-- (M._tmux_settle, "tmux's redraw after the editor sets a hook"): nothing but the fence is written then either.
-- `but_settle`: held for another reason than that (what the fence itself asks).
M._tmux_settling = false
local function writes_held(but_settle)
  -- terminal_ui() first: it is what records that a terminal UI is attached
  -- (M._had_ui) when this module loaded after the UI did (a lazy-loaded
  -- plugin sees no UIEnter), and on Neovim 0.11 nothing else asks it
  local tty = terminal_ui()
  return M._suspended or M._leaving or M._tmux_hidden or (M._had_ui and not tty)
    or (M._tmux_settling and not but_settle)
end
M._writes_held = writes_held
-- Asked now, when the module loads, for two reasons. A terminal UI can be
-- attached before this module is first loaded (a plugin loaded lazily sees
-- no UIEnter): terminal_ui() records it, or nothing may ask for the UI
-- before a :detach (on Neovim 0.11 nothing does; on 0.12 only the backend
-- attaching or a write does), and the writes after it would not be held.
-- And the writes can be held from the start (on Neovim 0.11 a --remote-ui
-- terminal whose answer has not come yet): M._ui_changed sends what was
-- held only on a change from held to not held, so it must know.
local was_held = writes_held()

local function no_held()
  return { all = false, visible = false, deletes = {}, images = {}, places = {} }
end
local held = no_held()
local function note_held(method, a)
  a = a or {}
  if method == "kitty_clear_all" then
    held = no_held()
    held.all = true
  elseif method == "kitty_clear_visible" then
    held.visible = true
  elseif method == "kitty_clear_image" and a.image_id and not a.placement_id then
    -- an image the terminal never got needs no delete
    if held.images[a.image_id] then held.images[a.image_id] = nil
    else held.deletes[a.image_id] = true end
  elseif (method == "kitty_transmit_virtual" or method == "kitty_transmit_only") and a.image_id then
    held.images[a.image_id] = true
  elseif method == "kitty_place" and a.image_id then
    -- a direct placement (the kitty renderer) is made once, at a screen
    -- position: keep the newest one asked for, to send as it was
    held.places[a.image_id] = a
  end
  -- held virtual placements need nothing here: a terminal UI attaching
  -- invalidates every placement (M._ui_changed)
end

-- The registry of the images (its fields are set where it is described, below). R.up is the state of the direct
-- uploads, which go in paced segments (see "Segmented uploads" above send_upload); tty_write and the books of the
-- stream window read it, so it is made here:
--   win     the bytes of an upload the terminal may hold unread: 64 KB to 2 MB, doubled when a segment's status
--           answer comes within up.fast_ms, halved when it takes over up.slow_ms (see R.up.answer)
--   book    the segments sent and not answered: { bytes, sent at, number }, oldest first (bytes: their sum);
--           sent, got, paid, uis, last, answered, epoch are its counters, as the frames' book keeps them
--   cur     the open transmission: its first chunk is written and its last is not yet { job, img, id, wrap }
--   after   what other writers asked while it was open, in order: { escape, method, args }
--   dangling, gone   the transmissions a terminal may hold half of (see UP.cut)
local R = { up = {
  win = 64 * 1024, book = {}, bytes = 0, sent = 0, got = 0, paid = 0, last = 0, epoch = 0,
  after = {}, dangling = {}, gone = {}, fast_ms = 100, slow_ms = 200,
} }

-- A write made from a fast event (a luv callback) waits for the main loop,
-- which nvim_ui_send and nvim_list_uis need, and so does every write after
-- it until that queue has been written: the order is kept.
local queued = nil
local ack_note_sent  -- a gif frame's status request went out (see frame_room)
local function tty_write(s, method, args)
  if queued or vim.in_fast_event() then
    if not queued then
      queued = {}
      vim.schedule(function()
        local q = queued
        queued = nil
        for _, w in ipairs(q) do tty_write(w[1], w[2], w[3]) end
      end)
    end
    queued[#queued + 1] = { s, method, args }
    return true
  end
  -- (the fence of a hook's redraw is what ends that hold: it goes through it, M._tmux_fence)
  if writes_held() and not (method == "tmux_fence" and not writes_held(true)) then
    -- (an upload that is open cannot go on: the terminal is shown no more of it, see UP.cut)
    if R.up.cur and not (args and args.seg) then R.up.cut("held") end
    M._held_n = (M._held_n or 0) + 1
    M._held_bytes = (M._held_bytes or 0) + #s
    note_held(method, args)
    return false
  end
  if method == "pace" then
    -- a gif frame's status request: through the UI only, as it is (tmux
    -- answers it itself once it has read what came before, so it is not
    -- wrapped for the terminal outside), and on no other path: its answer
    -- would go to whatever reads the terminal then. A segment of an upload
    -- (args.up) is asked of the terminal itself: inside tmux 3.2 or later it
    -- is wrapped, since tmux's own answer would only say that tmux has read
    -- it, and tmux holds what it has read for a slow link without a limit.
    -- It goes in the upload's book, noted before the write so that an answer
    -- that comes during it counts.
    local up = args and args.up
    if not ui_send_target() then return false end
    if up and args.wrap then s = tmux_wrap(s) end
    if up then R.up.note_sent(args.bytes or 0, args.wrap) end
    if not pcall(vim.api.nvim_ui_send, s) then
      if up then R.up.unnote() end
      return false
    end
    M._tty_n = (M._tty_n or 0) + 1
    M._tty_bytes = (M._tty_bytes or 0) + #s
    M._ui_send_n = (M._ui_send_n or 0) + 1
    M._ui_send_bytes = (M._ui_send_bytes or 0) + #s
    if not up then ack_note_sent(args and args.bytes or 0) end
    return true
  end
  -- Nothing reaches the terminal between the first chunk of an upload and its last (the terminal takes every command
  -- in between as a chunk): what is asked meanwhile waits, in order, behind the upload (R.up.after), and a transmission
  -- the terminal may hold half of is closed before anything else goes (R.up.flush_dangling).
  if R.up.cur or R.up.dangling[1] then
    if not (args and (args.seg or args.mark)) then
      if R.up.cur then
        R.up.after[#R.up.after + 1] = { s, method, args }
        return true
      end
      R.up.flush_dangling()
    end
  end
  -- counted as written, after the wrap for tmux (as the nvim_ui_send line)
  if IN_TMUX and not (args and args.prewrapped) then s = tmux_wrap(s) end
  M._tty_n = (M._tty_n or 0) + 1
  M._tty_bytes = (M._tty_bytes or 0) + #s
  local uv = vim.uv

  -- 0) through the TUI, in order with its own output (see ui_send_target)
  if ui_send_target() then
    local ok, err = pcall(vim.api.nvim_ui_send, s)
    if ok then
      M._ui_send_n = (M._ui_send_n or 0) + 1
      M._ui_send_bytes = (M._ui_send_bytes or 0) + #s
      return true
    end
    log.warn("nvim_ui_send failed: " .. tostring(err))
  end

  -- 1) chansend(vim.v.stderr, ...): vim.v.stderr is a channel ID that always
  -- points at nvim's stderr stream, which is the user's terminal for an
  -- editor started in one. APC graphics escapes pass through unmodified.
  -- Works regardless of /dev/tty access, but beside the UI's own output,
  -- not in order with it (see terminal_ui).
  if vim.v.stderr and vim.v.stderr ~= 0 then
    local ok, ret = pcall(vim.api.nvim_chan_send, vim.v.stderr, s)
    if ok then
      log.debug(string.format("tty_write chansend(stderr=%d) %d bytes ok", vim.v.stderr, #s))
      return true
    else
      log.warn("chansend stderr failed: " .. tostring(ret))
    end
  end

  -- 2) io.stdout (works for some nvim launches)
  local ok = pcall(function() io.stdout:write(s); io.stdout:flush() end)
  if ok then
    log.debug(string.format("tty_write stdout %d bytes ok", #s))
    return true
  end

  -- 3) tty(1)-resolved path (interactive nvim with controlling tty)
  local tty = resolve_tty()
  if tty then
    local fd = uv.fs_open(tty, "w", 420)
    if fd then
      local _, werr = uv.fs_write(fd, s, -1)
      uv.fs_close(fd)
      if not werr then
        log.debug(string.format("tty_write resolved=%s %d bytes ok", tty, #s))
        return true
      end
    end
  end

  -- 4) /dev/tty via libuv
  local fd = uv.fs_open("/dev/tty", "w", 420)
  if fd then
    local _, werr2 = uv.fs_write(fd, s, -1)
    uv.fs_close(fd)
    if not werr2 then
      log.debug(string.format("tty_write libuv-tty %d bytes ok", #s))
      return true
    end
  end

  -- 5) Lua io /dev/tty
  local f = io.open("/dev/tty", "wb")
  if f then
    local ok2 = pcall(function() f:write(s); f:close() end)
    if ok2 then
      log.debug(string.format("tty_write io-tty %d bytes ok", #s))
      return true
    end
  end

  log.error(string.format("ALL tty_write methods failed for %d bytes", #s))
  return false
end

-- ── Kitty escapes encoded here (M._remote_mode) ──
--
-- Once a terminal UI has been attached (when tty_write's writes reach a
-- terminal), whenever the backend cannot open a tty (since Neovim 0.10 it
-- cannot open /dev/tty: the editor process it runs under has no controlling
-- terminal), and while no local backend runs (no_writer), the escapes are
-- encoded here and written by tty_write. The PNG already lives here (it
-- arrived in the cell-output notification), so no image bytes go back to the
-- backend, which over SSH would cross the link twice more. These encoders
-- mirror core/src/kitty.rs byte for byte. Only a headless nvim with a tty
-- leaves encoding and writing to the backend (kitty_attach with a tty, LOCAL
-- mode): one that never had a terminal UI (the tests), or on Neovim 0.11 one
-- whose stderr is not a terminal.
M._remote_mode = false

local KITTY_CHUNK = 4096

local function enc_transmit(first_header, b64)
  local out, pos, total, first = {}, 1, #b64, true
  while pos <= total do
    local stop = math.min(pos + KITTY_CHUNK - 1, total)
    local chunk = b64:sub(pos, stop)
    local more = (stop < total) and 1 or 0
    if first then
      table.insert(out, string.format(first_header, more, chunk))
      first = false
    else
      table.insert(out, string.format("\x1b_Gm=%d,q=2;%s\x1b\\", more, chunk))
    end
    pos = stop + 1
  end
  return table.concat(out)
end

-- Build the local kitty escape for a method+args (matches backend semantics).
local function encode_local(method, a)
  if method == "kitty_transmit_only" then
    return enc_transmit("\x1b_Ga=t,f=100,i=" .. a.image_id .. ",q=2,m=%d;%s\x1b\\", a.png_b64)
  elseif method == "kitty_transmit_virtual" then
    -- a=t data + explicit virtual placement (p=1). NOT a=T: displays
    -- without a placement id get internal ids that ACCUMULATE one per
    -- transmit (ghost/double rendering); an external p=1 is replaced in
    -- place, so per-frame retransmits keep exactly one placement.
    return enc_transmit("\x1b_Ga=t,f=100,i=" .. a.image_id .. ",q=2,m=%d;%s\x1b\\", a.png_b64)
      .. string.format("\x1b_Ga=p,U=1,i=%d,p=1,c=%d,r=%d,q=2\x1b\\",
        a.image_id, a.cols, a.rows)
  elseif method == "kitty_place_virtual" then
    -- placement-only re-assert: drop ALL of the image's placements
    -- (lowercase d=i keeps the data), then create the single external one
    return string.format(
      "\x1b_Ga=d,d=i,i=%d,q=2\x1b\\\x1b_Ga=p,U=1,i=%d,p=1,c=%d,r=%d,q=2\x1b\\",
      a.image_id, a.image_id, a.cols, a.rows)
  elseif method == "kitty_place" then
    if a.screen_row and a.screen_col then
      return string.format("\x1b[s\x1b[%d;%dH\x1b_Ga=p,i=%d,p=%d,c=%d,r=%d,q=2\x1b\\\x1b[u",
        a.screen_row, a.screen_col, a.image_id, a.placement_id, a.cols, a.rows)
    end
    return string.format("\x1b_Ga=p,i=%d,p=%d,c=%d,r=%d,q=2\x1b\\",
      a.image_id, a.placement_id, a.cols, a.rows)
  elseif method == "kitty_clear_image" then
    if a.placement_id then
      return string.format("\x1b_Ga=d,d=I,i=%d,p=%d,q=2\x1b\\", a.image_id, a.placement_id)
    end
    return string.format("\x1b_Ga=d,d=I,i=%d,q=2\x1b\\", a.image_id)
  elseif method == "kitty_clear_visible" then
    return "\x1b_Ga=d,d=a,q=2\x1b\\"
  elseif method == "kitty_clear_all" then
    return "\x1b_Ga=d,d=A,q=2\x1b\\"
  end
  return nil
end

-- No backend that writes to this terminal is attached and running: none has
-- attached yet (the first open of a session clears the placements a file
-- explorer's preview left before its backend starts), or the attached one
-- exited (a remote notebook's plots must keep showing). The escapes are then
-- encoded here, as in remote mode, instead of being dropped.
local function no_writer()
  return not (rpc_client and rpc_client.job)
end

-- Whether the escapes are encoded here and written by tty_write. Whatever
-- depends on who writes asks this, not M._remote_mode: a session with only
-- remote notebooks never runs M.attach, so M._remote_mode alone would call
-- its frames the backend's and send them without waiting for the terminal.
local function lua_encodes()
  return M._remote_mode or no_writer()
end

-- In LOCAL mode the backend writes to the terminal itself, so the hold
-- (writes_held) applies to what it is asked to write, as in tty_write: the
-- call is not made, it is counted, and what it carried is noted and sent
-- again (replay_held).
local function backend_held(method, args)
  if not writes_held() then return false end
  M._held_n = (M._held_n or 0) + 1
  M._held_bytes = (M._held_bytes or 0) + (args and type(args.png_b64) == "string" and #args.png_b64 or 0)
  note_held(method, args)
  return true
end

-- RPC dispatch to the backend's kitty handlers (LOCAL mode), or encode here
-- and tty_write (lua_encodes). Synchronous shape: returns res, or nil and the
-- error.
local function kitty_call_sync(method, args, timeout)
  if lua_encodes() then
    local esc = encode_local(method, args or {})
    if esc then tty_write(esc, method, args) end
    return { image_id = args and args.image_id }  -- mimic backend response shape
  end
  if backend_held(method, args) then return { image_id = args and args.image_id } end
  local err, res = rpc_client:call_sync(method, args or {}, timeout or 5000)
  if err then return nil, err end
  if res and res.escape_b64 then
    local ok, decoded = pcall(vim.base64.decode, res.escape_b64)
    if ok and decoded then tty_write(decoded) end
  end
  return res
end

-- Fire-and-forget variant for deletes / gif frames (no need to block).
local function kitty_call_async(method, args)
  if lua_encodes() then
    local esc = encode_local(method, args or {})
    if esc then tty_write(esc, method, args) end
    return
  end
  if backend_held(method, args) then return end
  rpc_client:call(method, args or {}, function(err, res)
    if err then log.warn(method .. " error: " .. tostring(err)); return end
    if res and res.escape_b64 then
      local ok, decoded = pcall(vim.base64.decode, res.escape_b64)
      if ok and decoded then
        vim.schedule(function() tty_write(decoded) end)
      end
    end
  end)
end

-- Image ids double as the placeholder cell's FOREGROUND color (Kitty's Unicode
-- placeholder protocol encodes the id in the cell's fg). Any cell the image
-- fails to cover (Kitty's mapping breaks when the window narrows/wraps on a
-- layout toggle) falls back to the font rendering U+10EEEE in that fg. With the
-- old base (id 1000 -> #0003E8) those gaps flashed BRIGHT BLUE. Derive ids from
-- the editor BACKGROUND instead, nudging each channel a little for uniqueness
-- but staying dark, so an uncovered cell blends into the background. Override
-- the base with setup({ image_placeholder_bg = "#rrggbb" }) when the theme is
-- transparent and the fallback doesn't match the terminal background.
local NEXT_N = 0
-- the ids near the background: IDS.base() (the background), IDS.near(bg, n)
-- (the n-th of 24 x 24 x 24 = 13,824), and the tries alloc_id makes of them
local IDS = { count = 24 * 24 * 24, tries = 256, spill = 0 }
function IDS.base()
  local ok, cfg = pcall(function() return require("jupynvim").config end)
  local bg
  if ok and cfg and type(cfg.image_placeholder_bg) == "string" then
    bg = tonumber((cfg.image_placeholder_bg:gsub("#", "")), 16)
  end
  if not bg then
    local nrm = vim.api.nvim_get_hl(0, { name = "Normal" })
    bg = (type(nrm.bg) == "number") and (nrm.bg % 0x1000000) or 0x16161e
  end
  return bg
end
-- The n-th id near the background `bg`: n spread across the three channels,
-- each +0..23, so ids stay near the bg.
function IDS.near(bg, n)
  n = n % IDS.count
  local off = (n % 24) + (math.floor(n / 24) % 24) * 0x100 + (math.floor(n / 576) % 24) * 0x10000
  local id = (bg + off) % 0x1000000
  if id == 0 then id = 0x010101 end  -- never #000000 (Kitty reads it as "default")
  return id
end

-- key -> function returning false while that output's rows are off screen
-- (render.lua registers one per image output). An animation keeps its clock
-- but sends no frames while nobody can see it: a gif scrolled away used to
-- push every frame to the terminal (hundreds of KB/s), each write one more
-- chance to land inside the TUI's output.
local visible_probe = {}
function M.set_visible_probe(key, fn) visible_probe[key] = fn end
function M.has_visible_probe(key)
  if visible_probe[key] ~= nil then return true end
  local e = M._entry_view and M._registry.entries[key]
  return e ~= nil and e.view ~= nil
end

local function on_screen(key)
  local probe = visible_probe[key]
  if not probe then
    -- the registry's own probe (what request() was given as `view`)
    local v = M._entry_view and M._entry_view(key)
    return v == nil or v == "visible"
  end
  local ok, v = pcall(probe)
  return not ok or v ~= false
end
-- an animation shared by several keys plays while any of them shows
local function any_on_screen(p, first)
  if p.keys and next(p.keys) ~= nil then
    for key in pairs(p.keys) do
      if on_screen(key) then return true end
    end
    return false
  end
  return on_screen(first)
end
M._on_screen = on_screen

-- ── gif frames wait for the terminal (nvim_ui_send only) ──
--
-- nvim_ui_send never blocks: what the terminal has not read yet waits in
-- the editor's queue to the UI, and the UI's screen updates wait behind it.
-- A gif whose frames outrun the terminal (a slow link, a busy terminal, a
-- large animation) grew that queue without bound: the editor's memory
-- climbed by megabytes a second and the screen stopped following the
-- keyboard. (chansend to stderr blocks, which held the frame timer back.)
-- So every frame sent with nvim_ui_send is followed by a status request,
-- DSR (ESC [ 5 n), which the terminal answers (ESC [ 0 n) once it has read
-- everything before it; the answer comes back as a TermResponse. Inside
-- tmux, tmux answers it, so the frames follow what the pane has read.
--
-- DSR, not DA1 (ESC [ c): when Neovim 0.12's UI stops (quit, CTRL-Z,
-- :detach) it sends a DA1 request of its own and reads the terminal until
-- the first DA1 answer comes, and that one would be a frame's answer still
-- on its way: the UI would stop reading too early and its own answer would
-- reach the shell. (Its startup queries and the runtime's OSC 52 check use
-- DA1 the same way.) A DSR answer the UI reads and passes on as a
-- TermResponse. But a status answer tells nothing of whose request it
-- answers, and Neovim asks DSR itself too: its UI and its runtime end their
-- background color queries (OSC 11 then DSR, in one write) with it when the
-- editor starts, when a UI attaches or resumes, and when the terminal's
-- theme changes; other programs may ask too. Taken for a frame's, such an
-- answer frees a frame early and ends a drain one answer too soon. Over a
-- slow link the UI reads its input only between its writes, so the
-- answers to its start queries can come seconds late, after frames went
-- out, and in one piece with a frame's own answer.
--
-- So the books are settled with a marker: an XTVERSION request (ESC [ > q),
-- which every terminal jupynvim supports answers (ESC P > | name ESC \),
-- tmux too, in order with everything else, and which Neovim does not ask.
-- After every reset of the books (the module loading, a UI attaching or
-- leaving, a suspend, a resume) the next frame first sends a marker, and no
-- frame goes until every terminal UI has answered it: every answer to a
-- request written before it, the editor's own start answers included, has
-- come by then. While a marker is on its way a status answer pays nothing,
-- and the marker's last answer pays every request still counted (all were
-- sent before it). An OSC 11 answer while frame requests wait sends a
-- marker too (a status answer of a background query may follow, or a
-- frame's after another program's lone OSC 11), and a drain before the UI
-- stops asks with a marker. A marker not answered within the lost limit
-- (below) is given up; if no marker was ever answered (a terminal that
-- does not answer XTVERSION), markers stay off, and status answers are taken
-- as they come, until an XTVERSION answer comes after all: it shows that the
-- terminal answers and was only slow (the first answer after a start can
-- take longer than the lost limit over a slow link, which reads its input
-- late), so markers are on again and the next frame settles the books.
-- tmux before 3.2 (3.0a and 3.1c were checked in containers) answers status
-- requests but not XTVERSION: inside such a tmux (M._tmux_version, from the
-- running tmux's version) the first marker is not waited for, markers start
-- off, and the late-answer rule above puts a wrong guess right. A status
-- answer behind the marker cannot tell the other terminals that do not answer
-- it: Neovim's own start answers, late over a slow link, come before the
-- marker's and look the same, so they wait for the lost limit.
--
-- Another module that writes a question to the terminal and ends it with a
-- status request of its own (the palette's background question) asks
-- M.status_fence() first, so that it can tell the frames' status answers,
-- which come before its own, from its own.
--
-- A frame goes out only while the frames not read yet stay within
-- M._frame_window bytes (one frame is always let through); a frame the
-- terminal has no room for is skipped (M._frames_held) and the gif's clock
-- runs on. So once the terminal answers, the queue stays within the window
-- plus one frame, and a gif plays at most M._frame_window bytes (or one
-- frame) per round trip.
--
-- Every terminal UI gets each request and answers it, and the answers tell
-- nothing of who sent them. With U terminal UIs, R requests sent and A
-- answers, the slowest UI has answered at least A - (U - 1) * R requests,
-- so that many frames count as read: the slowest terminal paces the gif and
-- no queue grows behind it.
--
-- Where markers are off, until the terminal has answered once (since the
-- last UI change), the requests in flight are given up, all of them once,
-- when the oldest has gone unanswered for M._ack_timeout_ms, and one more
-- frame goes, so a terminal that does not answer plays the gif instead of
-- stopping it. (Where markers are on, a marker's answer is the terminal's
-- first answer, and no frame goes before it.) They stay in the list: a late
-- answer is theirs and frees nothing newer. This is done once, not at every
-- timeout: a terminal that has not answered yet may just be slow (the first
-- frames behind a slow link need seconds, and Neovim's UI reads its input
-- only between its writes), and a frame sent every timeout into it would pile
-- up before its first answer and keep that answer from being read. So before
-- the first answer at most two windows of frames are on their way (the
-- frames not read yet stay within M._frame_window until the requests are
-- given up, and within it again after), or two frames when a frame is larger
-- than the window; a terminal that never answers gets the next ones when
-- M._ack_lost_ms has passed. Once the terminal has answered, a slow answer is
-- waited for, since giving up then would only pile frames into a terminal
-- that is still reading. Only when no answer at all has come for
-- M._ack_lost_ms (or four times the longest wait for one so far, at most four
-- times M._ack_lost_ms) while requests wait are they all dropped: an answer
-- lost on its way would otherwise keep the window shut. A UI attaching or
-- leaving, a suspend and a resume start over, as the answers in flight may
-- never come; a marker still in flight at an attach or a leave keeps owing the
-- answers of the UIs that stay (mark_carry).
--
-- One window serves every gif. A gif that finds no room is skipped and
-- waits (p.stale_at); the room an answer frees goes to the gif that has
-- waited longest, not to whichever ticks first, so a slow gif (a frame a
-- second) is not starved by a fast one.
M._frame_window = 64 * 1024
M._ack_timeout_ms = 3000
M._ack_lost_ms = 30000
local DSR = "\27[5n"
local MARK = "\27[>q"
-- the requests not yet read by every terminal UI, oldest first:
-- { frame bytes, sent at }; the first ack_given of them no longer count
local acks, ack_bytes, ack_given
-- since the last reset: requests sent, answers got, requests read by every
-- terminal UI, terminal UIs; whether one was read, when the last one was,
-- the longest wait for one
local ack_sent, ack_got, ack_paid, ack_uis
local ack_answered, ack_last, ack_quiet
-- a drain is waiting for the answers (drain_acks): no frame goes meanwhile,
-- also when another terminal UI still takes writes
local draining = false
-- the marker (see above): mark_due answers still to come for the one sent
-- at mark_at, or (mark_wanted) one to send before the next frame;
-- M._mark_seen once any marker was answered, M._mark_off once one was
-- given up with none ever answered (any later marker answer turns them on
-- again: it is the terminal's, only slow); in_send while send_frame sends
-- one. mark_seq counts the markers sent and mark_closed those over
-- (answered by every UI, given up or forgotten at a reset): a fence for
-- another writer (M.status_fence) is passed once mark_closed reaches the
-- marker it was given. flight_note: a reset forgot requests or a marker in
-- flight, whose answers may still come, until a marker answered since.
local mark_due, mark_at, mark_wanted, in_send = 0, 0, true, false
local mark_seq, mark_closed, flight_note = 0, 0, false
-- answers a marker still in flight at a reset owes from the UIs that stay: the
-- next marker needs them too (see marker_carry)
local mark_carry = 0
-- (R.mark_asked: a bare request for the terminal's name was written since the last UI change, see M.status_fence)
M._mark_seen, M._mark_off = false, false
-- `same_terminal`: only tmux's hold changed (the pane hidden or shown, the hold of image_tmux's install): the requests
-- in flight are given up with the books (tmux may have dropped them), but the terminal and the editor's UI are the
-- ones they were, so what the terminal showed of itself stays (up.raw, up.unpaced: it is forgotten when a UI attaches,
-- leaves, is suspended or resumed, and when a terminal that is new to the pane comes, M._ui_enter)
local function acks_reset(same_terminal)
  local up = R.up
  if acks and (#acks > 0 or mark_due > 0 or #up.book > 0) then flight_note = true end
  acks, ack_bytes, ack_given = {}, 0, 0
  ack_sent, ack_got, ack_paid, ack_uis = 0, 0, 0, nil
  ack_answered, ack_last, ack_quiet = false, vim.uv.now(), 0
  mark_due, mark_wanted, mark_closed = 0, true, mark_seq
  mark_carry = 0
  R.mark_asked = false
  -- (the segments of an upload start over with them; the window is the link's and stays)
  up.book, up.bytes, up.sent, up.got, up.paid, up.uis, up.last, up.epoch, up.answered = {}, 0, 0, 0, 0, nil, vim.uv.now(), 0, false
  if not same_terminal then up.raw, up.unpaced = false, false end
end
acks_reset()
local function terminal_uis()
  local ok, uis = pcall(vim.api.nvim_list_uis)
  local n = 0
  for _, u in ipairs(ok and uis or {}) do
    if u.stdout_tty then n = n + 1 end
  end
  return math.max(n, 1)
end
-- The answers a marker still in flight owes when the books are reset by a UI
-- attaching ("enter") or leaving ("leave"): the UIs that stay will still
-- answer it, behind the next marker's answers too, so the next marker waits
-- for them as well (else its count runs out on the old marker's late answers,
-- and a frame goes before the new marker is answered). At an attach every UI
-- but the new one stays; the new one is subtracted only when it is a terminal
-- UI (`chan`, the channel UIEnter names; a GUI attaching is no terminal UI,
-- is not counted, and takes nothing off). At a leave the leaving UI may or
-- may not have answered: the count is the lower bound (a frame may go one
-- answer early, never a wait for an answer that cannot come). A suspend and a
-- resume carry nothing: what is in flight then goes to the shell, not back
-- here.
local function marker_carry(ev, chan)
  local owed = mark_due + mark_carry
  if owed <= 0 or (ev ~= "enter" and ev ~= "leave") then return 0 end
  local ok, uis = pcall(vim.api.nvim_list_uis)
  local n, entering = 0, chan == nil  -- no channel named: taken for a terminal UI
  for _, u in ipairs(ok and uis or {}) do
    if u.stdout_tty then
      n = n + 1
      if chan ~= nil and u.chan == chan then entering = true end
    end
  end
  if ev == "enter" then return math.max(0, math.min(owed, n - (entering and 1 or 0))) end
  return math.max(0, math.min(owed - 1, n))
end
-- tty_write sent a frame's request (on the main loop)
ack_note_sent = function(nbytes)
  ack_uis = ack_uis or terminal_uis()
  acks[#acks + 1] = { nbytes, vim.uv.now() }
  ack_bytes = ack_bytes + nbytes
  ack_sent = ack_sent + 1
  M._acks_sent = (M._acks_sent or 0) + 1
end
local function lost_limit() return math.max(M._ack_lost_ms, 4 * ack_quiet) end
-- A request was answered `waited` ms after it was sent (or after the answer
-- before it). ack_quiet starts over with the books at every UI change;
-- M._link_quiet is the same measure for the whole session, at most the lost
-- limit: a suspend and a resume leave the link as it was, and a terminal
-- attaching again is mostly the same link, so a drain rests on what the
-- session has seen (see drain_limit), not on the one round trip a reset
-- leaves, which is a marker's, small as little is written before it.
M._link_quiet = 0
local function note_quiet(waited)
  ack_quiet = math.min(M._ack_lost_ms, math.max(ack_quiet, waited))
  M._link_quiet = math.min(M._ack_lost_ms, math.max(M._link_quiet, waited))
end
local function marking() return not M._mark_off and (mark_wanted or mark_due > 0) end
-- send the marker wanted, unless one is on its way. Written with
-- nvim_ui_send itself, so never wrapped for tmux (tmux answers it) and on no
-- other path; not from a fast event or while fast-event writes wait for the
-- main loop (the order of writes is kept: the frame waits and asks again),
-- and not while the writes are held unless `direct` (a drain before the UI
-- stops). Noted before the write, so an answer that comes during it counts.
-- Without nvim_ui_send (Neovim 0.11) nothing is paced and no frame asks for
-- one; only the palette's fence does (`via_tty`, see M.status_fence), and the
-- marker then goes through tty_write, raw as always (method "mark": it passes
-- an upload that is open, as a pace request does), where a terminal UI takes
-- the writes. Its answer is a DCS, which Neovim 0.11 hands to TermResponse.
-- `bare`: only the request for the terminal's name, kept out of the books (no
-- marker is due, nothing waits for its answer). True when it was written.
local function send_marker(direct, via_tty, bare)
  if M._mark_off or queued or vim.in_fast_event() or (mark_due > 0 and not bare) then return false end
  local ui = ui_send_target()
  if not ui and not (via_tty and terminal_ui()) then return false end
  if not direct and writes_held() then return false end
  local carried = mark_carry
  if not bare then
    mark_wanted, mark_due, mark_at = false, terminal_uis() + carried, vim.uv.now()
    mark_carry = 0
    mark_seq = mark_seq + 1
  end
  local ok
  if ui then
    ok = pcall(vim.api.nvim_ui_send, MARK)
    if ok then
      M._tty_n = (M._tty_n or 0) + 1
      M._tty_bytes = (M._tty_bytes or 0) + #MARK
      M._ui_send_n = (M._ui_send_n or 0) + 1
      M._ui_send_bytes = (M._ui_send_bytes or 0) + #MARK
    end
  else
    ok = tty_write(MARK, "mark", { prewrapped = true, mark = true }) == true
  end
  if not ok then
    if not bare then mark_wanted, mark_due, mark_seq, mark_carry = true, 0, mark_seq - 1, carried end
    return false
  end
  if not bare then M._marks_sent = (M._marks_sent or 0) + 1 end
  return true
end
M._send_marker = send_marker
-- a marker not answered within the lost limit: given up, and markers stay
-- off when none was ever answered
local function mark_lost()
  mark_due, mark_wanted, mark_closed, flight_note = 0, false, mark_seq, false
  mark_carry = 0
  M._marks_lost = (M._marks_lost or 0) + 1
  if not M._mark_seen then M._mark_off = true end
end

-- tmux before 3.2 answers status requests but not XTVERSION (3.0a and 3.1c
-- checked in containers; 3.2a answers), so inside one the marker would be
-- waited for until the lost limit and the first GIF of every session would
-- stand still that long. The running tmux tells its version (asked once
-- inside tmux, when the local backend is attached or at the first frame that
-- waits for the terminal, a session with only remote notebooks attaching
-- none; the server, not the binary on PATH, which can be another one): such a
-- version starts the session with markers off, as if the first marker had
-- been given up, and a marker answer that comes after all turns them on again
-- (got_mark). Inside tmux the nearest terminal is the tmux itself, and it
-- answers status requests at once and in order, so Neovim's own start answers
-- are not late there. Anything else that does not answer XTVERSION waits for
-- the lost limit (known issue C (5)).
-- `str` is the version as tmux prints it: "3.1c" (display-message) or
-- "tmux 3.1c" (-V), "next-3.4", "master".
-- Inside tmux is what the passthrough rule above says: TMUX set, and not
-- switched off for a TMUX that was inherited from outside a multiplexer.
M._in_tmux = IN_TMUX
M._tmux_server_version_cmd = { "tmux", "display-message", "-p", "#{version}" }
M._tmux_version_cmd = { "tmux", "-V" }
function M._tmux_version(str)
  local major, minor = tostring(str or ""):match("(%d+)%.(%d+)")
  major, minor = tonumber(major), tonumber(minor)
  if not major or (major > 3 or (major == 3 and minor >= 2)) then return end
  if M._mark_seen then return end
  if mark_due > 0 then
    mark_lost()  -- one is on its way: not waited for either (it never gets an answer)
  else
    M._mark_off, mark_wanted = true, false
  end
  -- what waited behind the marker goes now (a picture in upload_q, a gif's frame), not at up.arm's next look
  if M._catch_up then pcall(M._catch_up) end
end
local tmux_asked = false
local function ask_tmux_version()
  if tmux_asked or not M._in_tmux then return end
  tmux_asked = true
  -- run `cmd`; its output goes to M._tmux_version when it holds a version,
  -- else `fallback` is tried (an old tmux prints nothing for #{version})
  local function run(cmd, fallback)
    pcall(vim.system, cmd, { text = true, timeout = 2000 }, function(r)
      local out = r and r.code == 0 and r.stdout or ""
      vim.schedule(function()
        if out:find("%d+%.%d+") then M._tmux_version(out)
        elseif fallback then run(fallback) end
      end)
    end)
  end
  run(M._tmux_server_version_cmd, M._tmux_version_cmd)
end

-- Whether the stream may be written to now: not while a drain waits for the answers, and not while a marker is wanted
-- or on its way (what is sent is sent behind the marker's answer, which settles the books); a marker not answered
-- within the lost limit is given up.
function R.up.gate()
  if draining then return false end
  if marking() then
    if mark_due == 0 or vim.uv.now() - mark_at < lost_limit() then return false end
    mark_lost()
  end
  return true
end

-- The book of the segments of a direct upload (R.up.book), kept as the frames' book is (acks, ack_given and the rest
-- above): one status request after each segment, and the answers come in order. The frames' requests sent before an
-- upload's are answered before its own, so an answer pays the frames' book while it holds requests (see the
-- TermResponse handler), and no frame goes while the upload's book holds any (frame_room). `wrapped`: the request was
-- wrapped for the terminal inside tmux (its answer goes to the pane tmux hands it to, R.up.lose_wrapped).
function R.up.note_sent(nbytes, wrapped)
  local up = R.up
  up.uis = up.uis or terminal_uis()
  up.sent = up.sent + 1
  up.book[#up.book + 1] = { nbytes, vim.uv.now(), up.sent, wrapped == true }
  up.bytes = up.bytes + nbytes
  M._up_sent = (M._up_sent or 0) + 1
end
-- The answers to the wrapped requests in flight go to another pane now (the focus moved to a sibling, a popup or copy
-- mode: tmux hands the terminal's answer to the active pane of the window, families.md F10), so they will not come: the
-- wrapped entries of the book are paid as lost at once, as a marker's answer pays what it follows (R.up.settle), and
-- the upload goes on with the raw request, which tmux answers itself, until the answers come here again (up.wrap_pace).
-- Nothing of it lasts beyond that (up.raw is for a terminal that does not answer the wrapped request at all). The raw
-- entries stay, in order: their answers still come here. Returns how many were paid.
function R.up.lose_wrapped()
  local up = R.up
  local kept, n = {}, 0
  for _, a in ipairs(up.book) do
    if a[4] then up.bytes, n = up.bytes - a[1], n + 1 else kept[#kept + 1] = a end
  end
  if n == 0 then return 0 end
  up.book = kept
  -- (paid and answered alike, so the entries left are paid by the answers that come as they would have been)
  up.paid = up.paid + n
  up.got = math.min(up.got + n, up.sent * (up.uis or 1))
  M._up_lost = (M._up_lost or 0) + n
  return n
end
-- the request noted for a write that failed
function R.up.unnote()
  local up = R.up
  local a = table.remove(up.book)
  if a then up.bytes, up.sent = up.bytes - a[1], up.sent - 1 end
end
-- One status answer: the oldest segment is read (by every terminal UI). The window doubles when the answer came
-- within up.fast_ms of the request and halves when it took more than up.slow_ms. A segment's wait is the time its
-- request spent behind everything written before it, so the first segments of a round are answered fast whatever the
-- window and only the last ones tell what it holds. So only a segment sent after the last change counts: the answers
-- of the round that change was made in say nothing of the new window, and a burst of fast ones would otherwise take
-- the window to its limit before the late ones came and the queue with it. The window settles where the queue in
-- front of a key's echo is a hundred and some milliseconds long, whatever the link (the first, up.seg_max, is the
-- largest piece a segment is: no more than a window's part goes in one turn of the main loop).
function R.up.answer()
  local up = R.up
  if #up.book == 0 then return false end
  local uis = up.uis or 1
  up.got = math.min(up.got + 1, up.sent * uis)
  local now = vim.uv.now()
  while #up.book > 0 and up.paid < up.got - (uis - 1) * up.sent do
    local a = table.remove(up.book, 1)
    up.bytes = up.bytes - a[1]
    up.paid = up.paid + 1
    local waited = now - a[2]
    note_quiet(now - math.max(up.last, a[2]))
    if a[3] > up.epoch then
      if waited < up.fast_ms and up.win < 2 * 1024 * 1024 then
        up.win, up.epoch = up.win * 2, up.sent
      elseif waited > up.slow_ms and up.win > 64 * 1024 then
        up.win, up.epoch = math.floor(up.win / 2), up.sent
      end
    end
    up.last = now
    up.answered = true
    M._up_got = (M._up_got or 0) + 1
  end
  return true
end
-- a marker's answer (it comes after every answer owed before it): every segment sent before it is read
function R.up.settle()
  local up = R.up
  if #up.book == 0 then return end
  M._up_got = (M._up_got or 0) + #up.book
  up.book, up.bytes = {}, 0
  up.paid, up.got = up.sent, up.sent * (up.uis or 1)
  up.last, up.answered = vim.uv.now(), true
end
-- The room the terminal has for more of an upload, in bytes. No answer for the lost limit: the answers are lost, and
-- the book is emptied (as for the frames). Before the terminal has answered a request at all (since the last UI
-- change), the requests in flight are given up when the oldest has gone unanswered for M._ack_timeout_ms, as for the
-- frames, and the rest goes on without waiting for what may never come. A wrapped request whose answer tmux now hands
-- to another pane (the editor's pane no longer has the focus: R.answers_here) is paid as lost at once (R.up.lose_wrapped,
-- also called when image_tmux tells of the change, M._tmux_answers). Inside tmux a wrapped request is given up after
-- M._ack_timeout_ms even after answers have come and while they come here: a terminal that does not answer it would keep
-- the editor waiting for the lost limit at each round. The request is then the raw one for this terminal (tmux answers
-- that itself; acks_reset says until when), and when a raw one is not answered either, the rest of the upload is written
-- without requests (what it was before it was paced).
function R.up.room()
  local up = R.up
  if #up.book > 0 and up.book[1][4] and not R.answers_here() then R.up.lose_wrapped() end
  if #up.book > 0 then
    local now = vim.uv.now()
    local wrapped = up.book[1][4]
    if now - math.max(up.last, up.book[1][2]) >= lost_limit() then
      M._ack_timeouts = (M._ack_timeouts or 0) + 1
      up.book, up.bytes = {}, 0
      up.paid, up.got = up.sent, up.sent * (up.uis or 1)
    elseif now - up.book[1][2] >= M._ack_timeout_ms and (not up.answered or wrapped) then
      M._ack_timeouts = (M._ack_timeouts or 0) + 1
      up.book, up.bytes = {}, 0
      up.paid, up.got = up.sent, up.sent * (up.uis or 1)
      if wrapped then up.raw = true else up.unpaced = true end
    end
  end
  return up.unpaced and math.huge or (up.win - up.bytes)
end

local function frame_room(nbytes)
  if not R.up.gate() then return false end
  -- (frames are skipped while an upload is open or its last segments are not read: their answers come first, so a
  -- frame's request after them is the answer after theirs; answers lost for the lost limit end that wait)
  if #R.up.book > 0 then R.up.room() end
  if R.up.cur or #R.up.book > 0 then return false end
  if #acks == 0 then return true end
  local now = vim.uv.now()
  if now - math.max(ack_last, acks[1][2]) >= lost_limit() then
    -- nothing answered for that long: the answers are lost
    M._ack_timeouts = (M._ack_timeouts or 0) + 1
    acks, ack_bytes, ack_given = {}, 0, 0
    ack_paid, ack_got = ack_sent, ack_sent * (ack_uis or 1)
    return true
  end
  if ack_given == #acks then return true end
  -- before the first answer the requests in flight are given up once (all of
  -- them), and no more until one is answered (or the lost limit above drops
  -- them)
  if not ack_answered and ack_given == 0 and now - acks[1][2] >= M._ack_timeout_ms then
    M._ack_timeouts = (M._ack_timeouts or 0) + 1
    ack_given, ack_bytes = #acks, 0
    return true
  end
  return ack_bytes + nbytes <= M._frame_window
end
local function got_ack()
  if #acks == 0 then return end  -- the answer to someone else's request
  ack_got = math.min(ack_got + 1, ack_sent * ack_uis)
  local now = vim.uv.now()
  while #acks > 0 and ack_paid < ack_got - (ack_uis - 1) * ack_sent do
    local a = table.remove(acks, 1)
    M._acks_got = (M._acks_got or 0) + 1
    if ack_given > 0 then ack_given = ack_given - 1 else ack_bytes = ack_bytes - a[1] end
    ack_paid = ack_paid + 1
    note_quiet(now - math.max(ack_last, a[2]))
    ack_last = now
    ack_answered = true
  end
end
-- an answer to the marker; with the last one every request sent before it
-- has been answered by every terminal UI, and no frame went after it: all
-- of them are paid, and the terminal answers
local function got_mark()
  if mark_due == 0 then
    -- None is due: another program's XTVERSION, or a late answer to a marker
    -- given up or forgotten (one a reset left owing, if mark_carry says so).
    -- While markers are on and one was answered it pays nothing (the frames'
    -- books stay as they are). But where markers are off, or none was ever
    -- answered, it is the proof that the terminal answers them and was only
    -- slow (a long link, a backlog of what was written before): markers are
    -- on again, and the next frame settles the books, which were kept by the
    -- markers-off rules meanwhile, with a new marker (asked at once when
    -- requests wait). While a drain waits, or the editor leaves or is
    -- suspended, no marker can go: the books stay as they are and the status
    -- answers keep paying them as they come.
    if mark_carry > 0 then mark_carry = mark_carry - 1 end
    if M._mark_off or not M._mark_seen then
      M._mark_seen, M._mark_off = true, false
      if draining or M._leaving or M._suspended then
        mark_wanted = false
      else
        mark_wanted = true
        if #acks > 0 then send_marker() end
      end
    end
    return
  end
  M._mark_seen = true
  mark_due = mark_due - 1
  if mark_due > 0 then return end
  M._marks_got = (M._marks_got or 0) + 1
  mark_closed, flight_note = mark_seq, false
  local now = vim.uv.now()
  note_quiet(now - math.max(ack_last, mark_at))
  M._acks_got = (M._acks_got or 0) + #acks
  acks, ack_bytes, ack_given = {}, 0, 0
  ack_paid, ack_got = ack_sent, ack_sent * (ack_uis or 1)
  ack_answered, ack_last = true, now
  R.up.settle()
  if not in_send and next(placements) then pcall(M._catch_up) end
end
-- answers the terminal still owes: frame requests it has answered before,
-- or a marker (while markers are on), or requests a reset forgot, which a
-- marker's answer, coming after them, settles (flight_note)
local function expect_answers()
  return ack_answered or (mark_due > 0 and not M._mark_off)
    or (flight_note and M._mark_seen and not M._mark_off)
    or (#R.up.book > 0 and (R.up.answered or (M._mark_seen and not M._mark_off)))
end
local function in_flight() return #acks > 0 or mark_due > 0 or #R.up.book > 0 end
-- Before Neovim's UI stops reading the terminal (quit, CTRL-Z, :detach) the
-- requests in flight are answered: an answer that comes after it goes to
-- the shell. The UI's own wait for its DA1 answer would read them too, but
-- only for a second, and frames still on their way (a slow link, a terminal
-- busy decoding) can take longer. No frame is sent meanwhile (the writes
-- are held, and `draining` keeps the frames back where another terminal UI
-- still takes writes); with `ask`, while the UI still takes writes, a
-- marker goes out first (also when no request is counted in flight) and is
-- waited for too: its answer comes after every answer still on its way, so
-- nothing is left for the shell even when another program's status answer
-- was taken for a frame's. (Where markers are off, a status request is
-- asked instead, and then only that request, a few bytes, can be left in
-- flight, which the UI's own wait reads.) How long it waits is drain_limit
-- (below), and not at all for a terminal that has answered nothing since the
-- last UI change.
-- How long a drain waits: at least M._ack_timeout_ms, and on a slow link long
-- enough for everything in flight to be read, each request taking as long as
-- the longest wait for an answer seen in the session (M._link_quiet, kept
-- across the resets of the books) and the marker one more, and one more
-- again for what was written after the last request (the UI's own screen:
-- the command line of a :detach, the redraw) and for a request in flight
-- that needs longer than any measured (a larger frame), at most the lost
-- limit. A frame that needs seconds to reach the terminal (115 KB over a
-- 25 KB/s link) is still read before the UI stops, also the first one after a
-- resume or an attach, so its answer does not reach the shell. (With the
-- requests alone the wait had no room: once the picture of a gif was in the
-- books, the longest wait was one frame's, 4.4 s at 25 KB/s, and a frame in
-- flight at a :detach that took 4.5 s left its answer and the UI's own DA1
-- answer to the shell.) A drain ends with the last answer, so a faster link
-- than the one measured costs nothing.
local function drain_limit()
  local n = #acks + #R.up.book + (mark_due > 0 and 1 or 0)
  return math.max(M._ack_timeout_ms, math.min(lost_limit(), (n + 1) * M._link_quiet))
end
local function drain_acks(ask)
  if not expect_answers() then return end
  if ask and ui_send_target() then
    if not M._mark_off then
      send_marker(true)
    elseif pcall(vim.api.nvim_ui_send, DSR) then
      M._tty_n = (M._tty_n or 0) + 1
      M._tty_bytes = (M._tty_bytes or 0) + #DSR
      M._ui_send_n = (M._ui_send_n or 0) + 1
      M._ui_send_bytes = (M._ui_send_bytes or 0) + #DSR
      ack_note_sent(0)
    end
  end
  if not in_flight() then return end
  draining = true
  pcall(vim.wait, drain_limit(), function() return not in_flight() end, 5)
  draining = false
end
-- Is the client of UI channel `chan` gone? Neovim tells exactly: at the
-- UILeave of a :detach the channel is still open and a notification to it goes
-- through, while for a client that was killed or whose terminal closed it
-- fails ("Invalid channel"), and a channel that has closed has no info at all.
-- The notification is an empty `redraw`, a batch with no event, which every UI
-- client takes and does nothing for (an unknown method makes the client answer
-- with an error that Neovim writes to its log). So nothing is guessed from the
-- client's pid, which says nothing of a client in another pid namespace or on
-- another host behind a forwarded socket; such a client is waited for, as any
-- live one, and the wait is bounded.
local function client_gone(chan)
  chan = chan or -1
  local ok, info = pcall(vim.api.nvim_get_chan_info, chan)
  if not ok or type(info) ~= "table" or next(info) == nil then return true end
  return not pcall(vim.rpcnotify, chan, "redraw")
end
-- :detach has no event before the UI stops, but its UILeave comes while the
-- UI still reads the terminal and passes the answers on. So the requests in
-- flight are answered there, also while another terminal UI keeps showing
-- the editor (the one that left still reads and answers until it stops, and
-- every request waits for the slowest UI): unless the client that left is
-- gone, since one that is gone (its terminal closed, it was killed) answers
-- nothing more.
local function drain_on_leave(chan)
  if not in_flight() or not expect_answers() or M._leaving or M._suspended then return end
  ui_tty_cache = nil  -- the UI that left is no longer listed: writes held from here
  if client_gone(chan) then return end
  drain_acks()
end
M._drain_on_leave = drain_on_leave
-- :JupynvimRenderStats prints the counters since the last reset, then
-- resets them here. A request or a marker still on its way belongs to the
-- new period, where its answer is counted: so the next report never shows
-- more answers than requests.
M._stat_keys = {
  "_tty_n", "_tty_bytes", "_ui_send_n", "_ui_send_bytes", "_frames_sent", "_frames_skipped",
  "_frames_held", "_frames_quiet", "_acks_sent", "_acks_got", "_ack_timeouts", "_place_writes",
  "_marks_sent", "_marks_got", "_marks_lost", "_held_n", "_held_bytes", "_resent_n",
}
function M.reset_stats()
  for _, k in ipairs(M._stat_keys) do M[k] = 0 end
  M._acks_sent = #acks
  M._marks_sent = mark_due > 0 and 1 or 0
end
-- for the tests: the requests not read yet and how many of them count
function M._acks_info()
  return { n = #acks, given = ack_given, bytes = ack_bytes, answered = ack_answered, uis = ack_uis,
           mark = mark_due, wanted = mark_wanted, note = flight_note, seq = mark_seq, closed = mark_closed,
           carry = mark_carry, quiet = ack_quiet, link = M._link_quiet,
           up = { win = R.up.win, n = #R.up.book, bytes = R.up.bytes, open = R.up.cur ~= nil, after = #R.up.after } }
end

-- For another module that writes a question of its own to the terminal and
-- counts the status answers (ESC [ 0 n) that end it: the status answers of
-- gif frames and upload segments still in flight come before its own, and
-- nothing about them says whose they are. Called right before its write, it
-- returns
--   passed, owed
-- `passed` is a function: true once every status answer to a request
-- written before the call has been read. The module ignores the status
-- answers it reads until then. While markers are on and requests or a
-- marker are in flight, a marker is written now (or the one on its way is
-- used), and `passed` is true once that marker has been answered by every
-- terminal UI, in order after every earlier answer; a reset of the books, or
-- the marker given up, passes it too. Otherwise `passed` is true at once, and
-- `owed` is the number of status answers still owed to the frames' and the
-- uploads' requests (markers off, or no marker could be written now), to be
-- ignored first. With nothing in flight: true, 0.
--
-- opts.always: the module also wants to know when the terminal has read what
-- was written before its question, whatever that was (a screen redraw, the
-- editor's other output, an upload on Neovim 0.11, where nothing is paced and
-- no request is in flight): its time limit then counts from when the terminal
-- reached the question, not from the write, which a link that needs seconds
-- for what came before it would otherwise spend. A marker is written with
-- nothing in flight too, on Neovim 0.11 as well (through tty_write, see
-- send_marker); its answer is a DCS, which both versions hand to TermResponse.
-- But only once a terminal answer has proved that the terminal answers
-- XTVERSION (M._mark_seen: any such answer, Neovim's own included). A terminal
-- that does not (mosh, Apple Terminal) would hold the module's own give-up,
-- which a status answer to its question ends at once, until the marker was
-- given up, and the books would wait for it at quit. So until then the
-- question is asked as without `always`, and the request for the terminal's
-- name goes out in front of it once (per UI change), outside the books: its
-- answer, if it comes, is what the next question rests on. Never a request or
-- a marker is written when no frame can be paced (no terminal UI; no
-- nvim_ui_send, except for opts.always).
local function always_passed() return true end
function M.status_fence(opts)
  local always = type(opts) == "table" and opts.always == true
  local ui = ui_send_target()
  if not lua_encodes() or not (ui or (always and terminal_ui())) then return always_passed, 0 end
  local requests = #acks > 0 or flight_note or #R.up.book > 0
  if always and not M._mark_off and not (M._mark_seen or requests) then
    if mark_due == 0 and not R.mark_asked and send_marker(false, true, true) then R.mark_asked = true end
    return always_passed, 0
  end
  local busy = requests or mark_due > 0
  if not (busy or (always and not M._mark_off)) then return always_passed, 0 end
  if not M._mark_off then
    if mark_due == 0 then
      if busy then mark_wanted = true end
      send_marker(false, always)
    end
    if mark_due > 0 then
      local want = mark_seq
      return function() return mark_closed >= want end, 0
    end
  end
  return always_passed, math.max(0, ack_sent * (ack_uis or 1) - ack_got) + math.max(0, R.up.sent * (R.up.uis or 1) - R.up.got)
end

-- A gif that skipped a frame for want of room waits (p.stale, and p.stale_at
-- from when it first found the window full); one that skipped it because it
-- is out of view or nothing is shown has no stale_at and waits for the view.
local function mark_waiting(p)
  p.stale = true
  p.stale_at = p.stale_at or vim.uv.hrtime()
end
-- The gif playing in view that has been waiting for room the longest, among
-- those that waited since before `before` (a gif that ticks now goes after
-- them); nil when none. Without `before`, any waiting gif, a gif with no
-- stale_at after those that have one.
local function longest_waiting(except, before)
  local best, best_at
  for key, p in pairs(placements) do
    if p ~= except and p.stale and p.timer and p.frames then
      local at = p.stale_at or math.huge
      -- the cheap tests first: the visible probe costs up to 100 us, and a
      -- gif out of view (no stale_at) never qualifies against a bound
      if (not best or at < best_at) and (not before or at < before) and on_screen(key) then
        best, best_at = p, at
      end
    end
  end
  return best
end

-- The clock of gif frames and of the heal below (the loop's time, which the
-- timers use). The spec puts a fake clock here.
M._now_ms = function() return vim.uv.now() end

-- A gif shows frame k from the sum of the delays before it to that plus its
-- own delay, counted from p.t0 and repeating; with a loop count (p.loops > 0:
-- once, three times) it stops on its last frame after that many rounds and
-- the wait is nil. Returns that frame at `now` and the ms until the next one
-- starts. Reads p.delays on every call (a few microseconds for hundreds of
-- frames), so a replaced table counts at once.
local function delay_of(delays, k)
  local d = delays and delays[k]
  if not d or d <= 0 then d = 100 end
  return d
end
local function clock(n, delays, t0, loops, now)
  local cycle = 0
  for k = 1, n do cycle = cycle + delay_of(delays, k) end
  local el = now - (t0 or now)
  if loops and loops > 0 and el >= cycle * loops then return n, nil end
  local pos, acc = el % cycle, 0
  for k = 1, n do
    local d = delay_of(delays, k)
    if pos < acc + d then return k, acc + d - pos end
    acc = acc + d
  end
  return n, 1
end
function M._clock_frame(p, now)
  return clock(#p.frames, p.delays, p.t0, p.loops, now)
end

-- Without nvim_ui_send (Neovim 0.10 and 0.11) the editor writes beside the
-- UI, and the UI writes after each redraw, so a write then can land inside
-- one of its escape sequences. A decoration provider notes when each redraw
-- starts; gif frames, catch-ups and the heal of on-screen images wait until
-- no redraw started for M._quiet_ms, and a frame waits at most
-- M._quiet_max_ms, so a gif beside output that redraws all the time still
-- shows a frame a second. With nvim_ui_send nothing waits.
M._quiet_ms = 150
M._quiet_max_ms = 1000
local last_redraw = -1e18
function M._note_redraw() last_redraw = M._now_ms() end
local function quiet_left(now)
  if vim.api.nvim_ui_send then return 0 end
  return M._quiet_ms - (now - last_redraw)
end
M._redraw_watch = false
if not vim.api.nvim_ui_send then
  vim.api.nvim_set_decoration_provider(vim.api.nvim_create_namespace("jupynvim_redraw"), {
    on_start = function() M._note_redraw(); return false end,
  })
  M._redraw_watch = true
end

-- Send the frame a gif's clock is at, unless the terminal has no room for
-- it yet, or a gif that has waited longer goes first. transmit_virtual =
-- a=t frame data + a=p,U=1,p=1 in ONE atomic write: the explicit p=1
-- placement is replaced in place every frame, so the grid geometry stays
-- authoritative (no re-derivation crops) and placements never accumulate
-- (no ghost/double rendering).
local function send_frame(p)
  local frame = p.frames[p.frame_idx]
  -- A replace-mode GIF whose picture is not up (a UI that entered or a clear-all forgot it, M._forget_uploads): the
  -- picture goes up again first, and the frames wait for it (its upload starts the clock again, placed in
  -- M._on_prepared). A frame before it carries the whole picture only for the picture, the first frame, to follow: on
  -- the paced stream the picture then waited for that frame's answer and the next frame for the picture's, a round trip
  -- more before the GIF played again (after fg behind a 25 KB/s link, a frame of 115 KB: 6 s on a busy host), and the
  -- GIF went back a step.
  if p.kind == "replace" and p.state ~= "up" then
    M._frames_held = (M._frames_held or 0) + 1
    mark_waiting(p)
    return
  end
  -- an upload is open: nothing goes between its chunks, and the frame is not queued behind it (it waits, as for want of room)
  if R.up.cur then
    M._frames_held = (M._frames_held or 0) + 1
    mark_waiting(p)
    return
  end
  local paced = lua_encodes() and ui_send_target()
  if paced then
    ask_tmux_version()
    if mark_wanted and not M._mark_off then
      in_send = true; send_marker(); in_send = false
    end
    local first = longest_waiting(p, p.stale and p.stale_at or math.huge)
    if first then
      -- every gif shares the window: p waits its turn behind the gif that
      -- has been waiting the longest, which takes the room instead
      M._frames_held = (M._frames_held or 0) + 1
      mark_waiting(p)
      return send_frame(first)
    end
    if not frame_room(#frame) then
      M._frames_held = (M._frames_held or 0) + 1
      mark_waiting(p)
      return
    end
  end
  M._frames_sent = (M._frames_sent or 0) + 1
  -- the terminal has this frame now (p.sent_idx: a tick in the same frame
  -- sends nothing), and nothing waits for a quiet screen any more
  p.stale, p.stale_at, p.quiet_since = false, nil, nil
  p.sent_idx = p.frame_idx
  if p.renderer == "placeholder" and p.cols and p.rows then
    kitty_call_async("kitty_transmit_virtual", {
      image_id = p.image_id, png_b64 = frame, cols = p.cols, rows = p.rows,
    })
    p.placed_gen = M._place_gen
  else
    kitty_call_async("kitty_transmit_only", { image_id = p.image_id, png_b64 = frame })
  end
  if paced then tty_write(DSR, "pace", { bytes = #frame }) end
end

-- A gif that skipped a frame (off screen, or no room) shows an old frame
-- until its next tick, which for a slow gif is seconds away. When the view
-- changes (scroll, window, tab page) or an answer frees room, the gifs that
-- skipped a frame send the frame their clock is at right away, once they are
-- on screen, the one that has waited longest first, while the window has
-- room. Without nvim_ui_send they wait for a quiet screen first, each at
-- most M._quiet_max_ms, counted as a held tick counts it (p.quiet_since,
-- one count for both): so while a cell streams output and the screen never
-- goes quiet, a slow gif scrolled into view still shows its clock's frame
-- within a second, not only after its next tick.
local quiet_timer
local function catch_up_later(wait)
  -- one timer, armed again at each call for the soonest of the quiet end
  -- and the caps as they are now (a redraw since the last call moved the
  -- quiet end later; a gif sent since has no cap any more)
  quiet_timer = quiet_timer or vim.uv.new_timer()
  quiet_timer:start(math.max(1, math.ceil(wait)), 0, vim.schedule_wrap(function()
    if quiet_timer then pcall(quiet_timer.close, quiet_timer); quiet_timer = nil end
    M._catch_up()
  end))
end
-- for the tests: the ms until the catch-up looks again, or nil
function M._catch_up_due()
  if not quiet_timer then return nil end
  local ok, due = pcall(quiet_timer.get_due_in, quiet_timer)
  return ok and due or nil
end
function M._catch_up()
  if writes_held() or draining then return end
  if M._drain_upload_q then M._drain_upload_q() end
  A.catch_up()
  local now = M._now_ms()
  local left = quiet_left(now)
  if left > 0 then
    local due, wait = {}, left
    for key, p in pairs(placements) do
      -- the gifs the catch-up below would send (as longest_waiting picks them)
      if p.stale and p.timer and p.frames and on_screen(key) then
        p.quiet_since = p.quiet_since or now
        local w = p.quiet_since + M._quiet_max_ms - now
        if w <= 0 then due[#due + 1] = p else wait = math.min(wait, w) end
      end
    end
    table.sort(due, function(a, b) return (a.stale_at or math.huge) < (b.stale_at or math.huge) end)
    for _, p in ipairs(due) do
      send_frame(p)
      if p.stale then break end  -- no room: the rest wait
    end
    catch_up_later(wait)
    return
  end
  for _ = 1, 256 do
    local p = longest_waiting()
    if not p then return end
    send_frame(p)
    if p.stale then return end  -- no room: the rest wait
  end
end

-- Drive a placement's animation by re-transmitting the next frame to the
-- same image_id on a timer. Ghostty 1.3 doesn't implement the kitty
-- animation protocol, but it does replace image data on retransmit
-- (graphics_storage.zig: addImage frees any existing image with the same
-- id), so the placeholders showing that id refresh on each tick. Each tick
-- shows the frame of the gif's clock (M._clock_frame), so a late tick never
-- slows the animation down.
local function start_animation(p, cell_id, resume)
  if not p or not p.frames or #p.frames < 2 then return end
  if M._anim_paused then return end
  if p.timer then pcall(p.timer.stop, p.timer); pcall(p.timer.close, p.timer) end
  -- (`resume`: a gif whose output was hidden goes on from its clock, R.resume_parked)
  if not resume then
    p.frame_idx = 1
    p.t0 = M._now_ms()
  end
  p.parked = nil
  p.cell_id = cell_id
  local function tick()
    -- Stop if the placement was cleared from under us.
    if p.dead or (placements[cell_id] ~= p and not (p.keys and next(p.keys) ~= nil)) then
      if p.timer then pcall(p.timer.stop, p.timer); pcall(p.timer.close, p.timer) end
      p.timer = nil
      return
    end
    -- Every key of it is a hidden output's (M.hide): the timer stops and the clock is kept (p.t0); sync_view starts it
    -- again when the output shows (R.resume_parked). One that is only out of view ticks on and sends nothing (below).
    if R.all_hidden(p, cell_id) then
      if p.timer then pcall(p.timer.stop, p.timer); pcall(p.timer.close, p.timer) end
      p.timer, p.stale, p.stale_at, p.parked = nil, true, nil, cell_id
      return
    end
    local now = M._now_ms()
    local idx, wait = M._clock_frame(p, now)
    p.frame_idx = idx
    -- Off screen, or with no terminal to draw on, the clock runs on and
    -- nothing is sent; the next tick in view (or M._catch_up) catches up.
    -- A frame the terminal has already (a catch-up sent it when the screen
    -- went quiet, just before this held tick came) is not sent again.
    if writes_held() or not any_on_screen(p, cell_id) then
      M._frames_skipped = (M._frames_skipped or 0) + 1
      p.stale, p.stale_at, p.quiet_since = true, nil, nil
    elseif p.stale or idx ~= p.sent_idx then
      local left = quiet_left(now)
      if left > 0 and now - (p.quiet_since or now) < M._quiet_max_ms then
        p.quiet_since = p.quiet_since or now
        M._frames_quiet = (M._frames_quiet or 0) + 1
        p.stale, p.stale_at = true, nil
        wait = math.min(wait or math.huge, left, p.quiet_since + M._quiet_max_ms - now)
      else
        send_frame(p)
      end
    end
    -- (a gif that played its loops has nothing more to show once its last frame went out)
    if wait == nil and not p.stale then
      if p.timer then pcall(p.timer.stop, p.timer); pcall(p.timer.close, p.timer); p.timer = nil end
      return
    end
    if p.timer then
      pcall(p.timer.start, p.timer, math.max(1, math.ceil(wait or 100)), 0, vim.schedule_wrap(tick))
    end
  end
  p.timer = vim.uv.new_timer()
  local _, w0 = M._clock_frame(p, p.t0)
  if resume then w0 = 1 end
  pcall(p.timer.start, p.timer, math.max(1, math.ceil(w0 or 100)), 0, vim.schedule_wrap(tick))
end
-- Are all the keys of an animation in replace mode those of hidden outputs (M.hide)?
function R.all_hidden(p, first)
  local any = false
  for key in pairs((p.keys and next(p.keys) ~= nil) and p.keys or { [first] = true }) do
    local e = R.entries[key]
    if not (e and e.hidden) then return false end
    any = true
  end
  return any
end
-- the animations in replace mode that stopped while their output was hidden and show again go on (sync_view)
function R.resume_parked()
  if M._anim_paused or writes_held() then return end
  for _, p in pairs(placements) do
    local cid = p.parked
    if cid and not p.timer and not p.dead and not R.all_hidden(p, cid) and any_on_screen(p, cid) then
      start_animation(p, cid, true)
    end
  end
end

-- Pause / resume all gif animations. Diagnostic + workaround: each animated
-- gif re-transmits a frame on a timer, which in remote mode runs on nvim's main
-- loop. Toggling this off is an A/B test for whether animation drives the
-- "slow motion" navigation users see over a remote backend.
M._anim_paused = false
function M.pause_animations()
  M._anim_paused = true
  for _, p in pairs(placements) do
    if p.timer then pcall(p.timer.stop, p.timer); pcall(p.timer.close, p.timer); p.timer = nil end
    if p.anim then p.anim.stale = true end
  end
end
function M.resume_animations()
  M._anim_paused = false
  for cid, p in pairs(placements) do
    if p.frames and #p.frames > 1 and not p.timer then start_animation(p, cid) end
  end
  -- (a swap animation runs while its cells show: the class the last look at the view gave decides, and no
  -- visible probe is asked again for it)
  A.sync()
end
function M.animations_paused() return M._anim_paused end

local function stop_timer(p)
  if p and p.timer then
    pcall(p.timer.stop, p.timer)
    pcall(p.timer.close, p.timer)
    p.timer = nil
  end
end

-- ═════════════════════════════════════════════════════════════════════════
-- The registry (D10): what each output asks for, what the library made of
-- it, and what the terminal holds.
--
--   entries[key] = { src, enc, mime, meta, info, ih, max_cols, view, refresh, ... }
--       what a cell output (or a markdown image) asks for
--   imgs[ih]     = { state = sized | queued | up | failed, box, id or ids, bytes, refs,
--                    last_near, job, kind, frames, names, text, missing, font_mask, ... }
--       what the terminal holds for it; equal bytes at the same size share one
--       (`missing`: the one-row stand-in of a library that is not there;
--       `font_mask`: the font packs an SVG's drawing lacked, a picture like
--       any other that shows boxes for those characters until one lands)
--   ih = hash|colsxrows|dispwxdisph@cellwxcellh|mode|scale  (text adds |bg, an
--        SVG |dark or |light)
--
-- request() is O(1) while nothing it depends on changed; the library does
-- the work (PROBE on this thread, PREPARE on a worker) and Lua moves bytes:
-- the source goes in as the model holds it, the escapes come out ready to
-- write. Only images in view or near it are prepared (sync_view), and what
-- the terminal holds is kept under its storage limit.
-- ═════════════════════════════════════════════════════════════════════════

local key_owner = {}   -- registry key -> the owner (a cell in one buffer) that asked for it

for k, v in pairs({
  entries = {},          -- key -> entry
  imgs = {},             -- ih -> img
  by_id = {},            -- id -> img (the live ids)
  free = {}, free_at = 1, free_n = 0,  -- ids freed, reused oldest first
  used = 0,              -- bytes the terminal holds for `up` images
  names = {},            -- shm name or file path -> ms made, handed over and not yet read
  names_n = 0,
  stat = { uploads = 0, terminal_bytes = 0, evictions = 0, prepares = 0, probes = 0, refreshes = 0 },
  by_owner = {},         -- owner -> { key -> true }: the output keys of each owner (key_owner by owner)
}) do R[k] = v end
M._registry = R

local function conf()
  local ok, J = pcall(require, "jupynvim")
  return (ok and type(J) == "table" and J.config) or {}
end

-- the clock of everything below that waits (a test replaces M._now_ms)
local function now_ms() return M._now_ms() end

local function Job() return require("jupynvim.notebook.image_job") end

-- ── what the library can do for us ──

-- "lib": the library is loaded and runs the image kinds; "wait": it is
-- being opened (an entry waits, M.when_ready re-renders); "off": there is
-- none (turned off, missing, a spec's M._native_off, an older build): D15,
-- PNG only.
local lib_cached
local function lib_mode()
  if M._native_off then return "off" end
  local ok, N = pcall(require, "jupynvim.native")
  if not ok or type(N) ~= "table" or not N.KIND or not N.KIND.IMAGE_PREPARE then return "off" end
  local okj = pcall(Job)
  if not okj then return "off" end
  local st = N.status().state
  if st == "ok" then
    if lib_cached == nil then
      local lib = N.lib()
      lib_cached = lib ~= nil and lib.jnv_kind_supported(N.KIND.IMAGE_PREPARE) == 1
    end
    return lib_cached and "lib" or "off"
  end
  if st == "unloaded" then return "wait" end
  return "off"
end
M._lib_mode = lib_mode

local waiting_ready = false
local function when_library_ready()
  if waiting_ready then return end
  waiting_ready = true
  local ok, N = pcall(require, "jupynvim.native")
  if not ok then waiting_ready = false; return end
  N.when_ready(function()
    waiting_ready = false
    lib_cached = nil
    -- what only the library can tell: the terminal's cell and display (an
    -- automatic scale it asks for is waited for as well: what waits for it
    -- is drawn when it comes, see SC.settled)
    M._cell_read_once = true
    pcall(M.read_cell)
    pcall(M.ask_scale)
    -- the faces of the font packs an earlier session fetched are the library's from the start
    pcall(function() require("jupynvim.notebook.image_fonts").init() end)
    -- what waited for it is drawn now, and what was laid out with another
    -- cell or scale than the ones now known (a stand-in's box from what
    -- cells.json remembered) again; a notebook drawn as it stays is not
    M._redraw_changed()
  end)
end

-- ── ids (D10) ──
-- Derived from the background so a cell the terminal fails to cover blends in
-- (see IDS.near), and never an id in use, never 0: a live set (R.by_id, set
-- by the caller as soon as it has the id, cleared by free_id) and a free
-- list that gives the oldest freed id back first. Each call costs a bounded number of steps:
-- once the ids near the background around the next one are all live (more
-- than 13,824 images held), any free id of the 24-bit space is taken.
-- (M._id_steps: the ids looked at so far beyond the free list, whose entries
-- are each taken once; a spec reads it: a bounded number per id)
M._id_steps = 0
local function alloc_id()
  local steps = 0
  while R.free_n > 0 do
    local id = R.free[R.free_at]
    R.free[R.free_at] = nil
    R.free_at = R.free_at + 1
    R.free_n = R.free_n - 1
    if R.free_n == 0 then R.free, R.free_at = {}, 1 end
    if not R.by_id[id] then return id end
  end
  local bg = IDS.base()
  for _ = 1, IDS.tries do
    steps = steps + 1
    local id = IDS.near(bg, NEXT_N)
    NEXT_N = (NEXT_N + 1) % IDS.count
    if not R.by_id[id] then M._id_steps = M._id_steps + steps; return id end
  end
  -- (the live set is far smaller than the space: this ends in a few steps)
  for _ = 1, 0xFFFFFF do
    steps = steps + 1
    IDS.spill = IDS.spill % 0xFFFFFF + 1
    if not R.by_id[IDS.spill] then M._id_steps = M._id_steps + steps; return IDS.spill end
  end
  error("jupynvim: no free image id")
end

local function free_id(id)
  R.by_id[id] = nil
  local have = hl_ids[id]
  if type(have) == "table" then pcall(function() Job().text_release(have.hold) end) end
  hl_ids[id] = nil
  R.free[R.free_at + R.free_n] = id
  R.free_n = R.free_n + 1
end

-- :colorscheme runs :hi clear, which empties the groups that carry the image
-- ids (placeholder) and the colours of text mode: they are defined again,
-- before the screen is drawn with the new scheme.
function M._groups_again()
  for id in pairs(hl_ids) do ensure_hl(id) end
  A.groups_again()
  local job = package.loaded["jupynvim.notebook.image_job"]
  if type(job) == "table" and job.define_groups_again then pcall(job.define_groups_again) end
end

M._alloc_id, M._free_id = alloc_id, free_id

-- ── the colour scheme (D27) ──

local function luminance(hex)
  local r, g, b = tostring(hex):match("^#(%x%x)(%x%x)(%x%x)$")
  if not r then return nil end
  local function lin(c)
    c = tonumber(c, 16) / 255
    if c <= 0.04045 then return c / 12.92 end
    return ((c + 0.055) / 1.055) ^ 2.4
  end
  return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
end

-- The palette's tokens when it has derived them, else nil. Never starts a
-- derivation: asking the palette is not for an image to do (it writes a
-- question to the terminal); a palette that derives later says so with
-- User JupynvimPalette, and the scheme is worked out again then. Never loads
-- the palette either: one that is not loaded has derived nothing, and an
-- image (or a :colorscheme with no image) must not load it.
local function palette_tokens()
  local P = package.loaded["jupynvim.palette"]
  if type(P) ~= "table" or type(P.get) ~= "function" then return nil end
  if type(P.info) == "function" then
    local oki, info = pcall(P.info)
    if oki and type(info) == "table" and info.state ~= "ok" then return nil end
  end
  local okg, t = pcall(P.get)
  if okg and type(t) == "table" then return t end
  return nil
end

local dark_cache
-- The canvas an image lands on decides which side of a theme-aware SVG shows:
-- dark when the palette's canvas has a relative luminance under 0.179 (white
-- and black contrast equally there), else 'background' when there is no
-- palette (yet).
function M.dark()
  if dark_cache ~= nil then return dark_cache end
  local t = palette_tokens()
  local canvas = t and t.canvas
  local lum = canvas and luminance(canvas)
  if lum then dark_cache = lum < 0.179 else dark_cache = vim.o.background == "dark" end
  return dark_cache
end

-- the canvas colour as a number (text mode composites over it)
local function canvas_rgb()
  local t = palette_tokens()
  if t and type(t.canvas) == "string" then
    local n = tonumber(t.canvas:sub(2), 16)
    if n then return n end
  end
  local nrm = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  if type(nrm.bg) == "number" then return nrm.bg % 0x1000000 end
  return vim.o.background == "light" and 0xffffff or 0x000000
end

-- ── cell size in pixels (D5) ──
-- Neovim delivers no CSI t or cursor-position answer, so the terminal's
-- window size comes from the tty (TTY_SIZE of the UI's terminal). A terminal
-- that reports the grid plus leftover pixels (Ghostty) leaves, per axis with
-- n cells over p pixels, the candidates floor(p/(n+1))+1 .. floor(p/n): one
-- is exact; else the last exact value of this terminal (this session, then
-- cells.json) when it is among them; else floor(p/n), not exact.
local cell = { w = 10, h = 20, exact = false, gen = 0, source = "default" }
M._cell = cell
M._cell_override = nil  -- { w, h }: a spec sets the cell
M._tty_size = nil       -- a spec's stand-in: function(pid) -> rows, cols, xpixel, ypixel
local cells_mem, cells_file = {}, nil

local function cells_path() return vim.fn.stdpath("state") .. "/jupynvim/cells.json" end
local function cells_load()
  if cells_file then return cells_file end
  cells_file = {}
  local ok, lines = pcall(vim.fn.readfile, cells_path())
  if ok and lines then
    local okd, t = pcall(vim.json.decode, table.concat(lines, "\n"))
    if okd and type(t) == "table" then cells_file = t end
  end
  return cells_file
end
local function cells_save()
  local path = cells_path()
  pcall(vim.fn.mkdir, vim.fn.fnamemodify(path, ":h"), "p")
  pcall(vim.fn.writefile, { vim.json.encode(cells_file or {}) }, path)
end

-- for a spec: forget what this session learned of the terminal's cell (and
-- the scale and cell it took from cells.json before the library was open)
function M._forget_cells_session()
  cells_mem, cells_file = {}, nil
  R.cell_recalled, R.env_name = nil, nil
  M._scale_rem = nil
end

M._xtversion = nil
local function term_key()
  if M._term_key then return M._term_key end
  local name = M._xtversion or ((vim.env.TERM_PROGRAM or "") .. "|" .. (vim.env.TERM or ""))
  return name
end

-- The names what is learned of this terminal is remembered under in
-- cells.json: term_key(), and the name its environment gives (TERM_PROGRAM
-- and TERM), which is all an open knows before the terminal answers
-- XTVERSION. (R.env_name: that name, read once.)
function R.term_names()
  if M._term_key then return M._term_key, nil end
  local env = R.env_name
  if not env then
    env = (vim.env.TERM_PROGRAM or "") .. "|" .. (vim.env.TERM or "")
    R.env_name = env
  end
  local name = M._xtversion or env
  return name, name ~= env and env or nil
end

-- What cells.json remembers of this terminal under `field` ("cell": { w, h };
-- "scale": a number), under term_key() first, then its environment's name.
function R.remembered(field)
  local name, env = R.term_names()
  local f = cells_load()
  for _, key in ipairs({ name, env }) do
    if field == "scale" then
      local t = f[key]
      local s = type(t) == "table" and tonumber(t.scale)
      if s and s > 0 then return s end
    else
      local t = cells_mem[key] or f[key]
      if type(t) == "table" and tonumber(t.w) and tonumber(t.h) then
        return { w = tonumber(t.w), h = tonumber(t.h) }
      end
    end
  end
  return nil
end

-- floor(p/(n+1))+1 and floor(p/n)
local function axis(n, p)
  if n < 1 or p < 1 then return nil end
  local hi = math.floor(p / n)
  local lo = math.floor(p / (n + 1)) + 1
  if hi < 1 then return nil end
  if lo > hi then lo = hi end
  return lo, hi
end
M._axis = axis

local function set_cell(w, h, exact, source)
  if cell.w ~= w or cell.h ~= h or cell.exact ~= exact then cell.gen = cell.gen + 1 end
  cell.w, cell.h, cell.exact, cell.source = w, h, exact, source
end

-- The pid whose terminal is the UI's: the first terminal UI's client, else
-- the parent of this editor.
local function ui_pid()
  local ok, uis = pcall(vim.api.nvim_list_uis)
  for _, ui in ipairs(ok and uis or {}) do
    if ui.stdout_tty and ui.chan then
      local oki, info = pcall(vim.api.nvim_get_chan_info, ui.chan)
      local attrs = oki and type(info) == "table" and type(info.client) == "table" and info.client.attributes
      local pid = type(attrs) == "table" and tonumber(attrs.pid)
      if pid then return pid end
    end
  end
  return vim.uv.os_getppid()
end
M._ui_pid = ui_pid

-- Read the terminal's cell size now. Returns true when it changed.
function M.read_cell()
  local before = cell.gen
  if M._cell_override then
    set_cell(M._cell_override.w, M._cell_override.h, true, "override")
    return cell.gen ~= before
  end
  local rows, cols, xpx, ypx
  if M._tty_size then
    rows, cols, xpx, ypx = M._tty_size(ui_pid())
  else
    local ok = pcall(function()
      local lm = lib_mode()
      if lm == "lib" then rows, cols, xpx, ypx = Job().tty_size(ui_pid())
      -- the library still opening: the editor's own terminal, read at once
      elseif lm == "wait" then rows, cols, xpx, ypx = R.tty_size_now() end
    end)
    if not ok then rows = nil end
  end
  local name = term_key()
  -- a failed read answers nil and a message: nothing to measure then
  if type(rows) ~= "number" or type(cols) ~= "number" or type(xpx) ~= "number" or type(ypx) ~= "number" then
    rows, cols, xpx, ypx = 0, 0, 0, 0
  end
  local wlo, whi = axis(cols, xpx)
  local hlo, hhi = axis(rows, ypx)
  -- What was learned of this terminal is kept per font: under its name and
  -- the exact width ("|w13"), and under its name and the exact height ("|h33")
  -- for a window too narrow to tell the width; the name alone holds the
  -- last cell learned (for a tty that cannot be read).
  local function recall(key)
    local rem = cells_mem[key]
    if not rem then
      local f = cells_load()[key]
      if type(f) == "table" and tonumber(f.w) and tonumber(f.h) then rem = { w = tonumber(f.w), h = tonumber(f.h) } end
    end
    return rem
  end
  local function forget(key)
    cells_mem[key] = nil
    local f = cells_load()
    if f[key] ~= nil then f[key] = nil; cells_save() end
  end
  if not (wlo and hlo) then
    -- unreadable: the last cell learned, else 10 x 20
    local rem = recall(name)
    if rem then set_cell(rem.w, rem.h, true, "remembered") else set_cell(10, 20, false, "default") end
    return cell.gen ~= before
  end
  local w, h, wex, hex = wlo, hlo, wlo == whi, hlo == hhi
  if wex and not hex then
    local key = name .. "|w" .. w
    local rem = recall(key)
    if rem and rem.w == w and rem.h >= hlo and rem.h <= hhi then h, hex = rem.h, true
    else
      h = hhi
      if rem then forget(key) end   -- a remembered height the window rules out
    end
  elseif hex and not wex then
    local key = name .. "|h" .. h
    local rem = recall(key)
    if rem and rem.h == h and rem.w >= wlo and rem.w <= whi then w, wex = rem.w, true
    else
      w = whi
      if rem then forget(key) end
    end
  elseif not wex and not hex then
    -- neither axis tells the font: the last cell learned when the window allows it, never exact
    local rem = recall(name)
    if rem and rem.w >= wlo and rem.w <= whi and rem.h >= hlo and rem.h <= hhi then w, h = rem.w, rem.h
    else w, h = whi, hhi end
  end
  local exact = wex and hex
  if exact then
    -- learned (or confirmed): this session, and the file when it changed
    local cur = { w = w, h = h }
    local f = cells_load()
    local dirty = false
    -- (and under the environment's name, which is all the next open knows
    -- before the terminal answers XTVERSION; a scale kept there stays)
    local _, env = R.term_names()
    for _, key in ipairs({ name, name .. "|w" .. w, name .. "|h" .. h, env }) do
      cells_mem[key] = cur
      local had = f[key]
      if not (type(had) == "table" and had.w == w and had.h == h) then
        f[key] = { w = w, h = h, scale = type(had) == "table" and had.scale or nil }
        dirty = true
      end
    end
    if dirty then cells_save() end
  end
  set_cell(w, h, exact, exact and "tty" or "floor")
  return cell.gen ~= before
end

function M.cell_px()
  -- read once the library can (the library being ready reads it again, see
  -- when_library_ready). While it opens, the editor's own terminal read at
  -- once (read_cell, R.tty_size_now), else the cell this terminal had last
  -- time (cells.json), so that the open lays its images out as they stay
  -- (D32); else 10 x 20.
  if cell.source == "default" and not M._cell_read_once and not R.cell_recalled then
    if lib_mode() ~= "wait" then
      M._cell_read_once = true
      pcall(M.read_cell)
    else
      R.cell_recalled = true
      pcall(M.read_cell)
      if cell.source == "default" then
        local ok, rem = pcall(R.remembered, "cell")
        if ok and rem then set_cell(rem.w, rem.h, true, "remembered") end
      end
      when_library_ready()
    end
  end
  return cell
end

-- ── the terminal's size at once (D32) ──
-- The library reads the size of the terminal of the UI's own process, and
-- its first open runs away from the UI thread. Until it is open the size is
-- read here with LuaJIT's FFI, TIOCGWINSZ on the editor's standard streams,
-- for the terminal UI that started this editor only: its process is the
-- editor's parent, whose terminal those streams are. A UI attached from
-- elsewhere is left to the library. (Fields of R: the main chunk has no room
-- for another local.)

-- rows, cols, xpixel, ypixel of the terminal `fd` is, or nil
function R.winsize_of_fd(fd)
  local W = R.ws
  if W == nil then
    W = false
    local ok, ffi = pcall(require, "ffi")
    local os_, arch = type(jit) == "table" and jit.os, type(jit) == "table" and jit.arch or ""
    local req
    if os_ == "OSX" or os_ == "BSD" then req = 0x40087468
    elseif os_ == "Linux" then req = (arch:find("^ppc") or arch:find("^mips")) and 0x40087468 or 0x5413 end
    if ok and req and pcall(ffi.cdef, "int ioctl(int fd, unsigned long request, ...);") then
      W = { ffi = ffi, req = req, buf = ffi.new("unsigned short[4]") }
    end
    R.ws = W
  end
  if not W then return nil end
  local b = W.buf
  b[0], b[1], b[2], b[3] = 0, 0, 0, 0
  local ok, r = pcall(function() return W.ffi.C.ioctl(fd, W.req, b) end)
  if not ok or r ~= 0 or b[0] == 0 or b[1] == 0 then return nil end
  return b[0], b[1], b[2], b[3]
end

-- rows, cols, xpixel, ypixel of the terminal of the UI that started this
-- editor, or nil (no terminal UI, one attached from elsewhere, no FFI)
function R.tty_size_now()
  local here = false
  local ppid = vim.uv.os_getppid()
  local ok, uis = pcall(vim.api.nvim_list_uis)
  for _, ui in ipairs(ok and uis or {}) do
    if ui.stdout_tty and ui.chan then
      local oki, info = pcall(vim.api.nvim_get_chan_info, ui.chan)
      local attrs = oki and type(info) == "table" and type(info.client) == "table" and info.client.attributes
      if type(attrs) == "table" and tonumber(attrs.pid) == ppid then here = true; break end
    end
  end
  if not here then return nil end
  for _, fd in ipairs({ 2, 1, 0 }) do
    local rows, cols, xpx, ypx = R.winsize_of_fd(fd)
    if rows then return rows, cols, xpx, ypx end
  end
  return nil
end

-- ── the device scale (D25) ──
-- "auto" on macOS asks the system (DISPLAY_SCALE). Until the first answer for
-- the terminal (at the library's open, and again at UIEnter: another
-- terminal, maybe another display) the scale is not known, and an image waits
-- for it as it waits for the library, so it is sized and prepared once, at the
-- scale it is shown at. No answer within M._scale_wait_ms (or a failed one)
-- leaves the scale as it was (1 at first); a later answer that differs draws
-- the images again. FocusGained asks too, with nothing waiting for it.
-- auto: the answer; known: the answer for this terminal came (or its wait
-- ended); gen: the question last asked; answered: the newest one answered
local SC = { auto = 1, known = false, gen = 0, answered = 0, asking = false, timer = nil }
M._scale_asks = 0
M._scale_wait_ms = nil   -- (default 1000; a spec sets it)
M._is_macos = type(jit) == "table" and jit.os == "OSX"
function M.device_scale()
  local c = conf().image_scale
  if type(c) == "number" and c > 0 then return c end
  -- "auto" before this terminal's answer: the scale it answered last time
  -- (cells.json), so that the open lays its images out as they stay (D32)
  if not SC.known and M._is_macos then
    local rem = SC.recall()
    if rem then return rem end
  end
  return SC.auto
end

-- The scale remembered for this terminal, while the answer can still come
-- (the library is not off); nil when there is none. Read once a question
-- (M._scale_rem: false when nothing is remembered).
function SC.recall()
  local rem = M._scale_rem
  if rem == nil then
    local ok, s = pcall(R.remembered, "scale")
    rem = ok and s or false
    M._scale_rem = rem
  end
  if not rem or lib_mode() == "off" then return nil end
  return rem
end

-- An answer is kept for the next session under this terminal's names.
function SC.remember(scale)
  M._scale_rem = scale
  local f = cells_load()
  local name, env = R.term_names()
  local dirty = false
  for _, key in ipairs({ name, env }) do
    local had = f[key]
    if type(had) ~= "table" then had = {}; f[key] = had end
    if had.scale ~= scale then had.scale = scale; dirty = true end
  end
  if dirty then cells_save() end
end

-- Is the scale an image would be drawn at still to come?
local function scale_pending()
  if SC.known then return false end
  local c = conf().image_scale
  if type(c) == "number" and c > 0 then return false end
  if not M._is_macos then return false end
  return lib_mode() == "lib"
end

function SC.stop()
  local t = SC.timer
  if t then pcall(t.stop, t); pcall(t.close, t); SC.timer = nil end
end

-- An answer to question `gen` (nil: none or failed; timed_out: its wait ended).
function SC.settled(scale, gen, timed_out)
  if timed_out then
    if gen ~= SC.gen or SC.known then return end   -- (an older question's wait, or answered)
    SC.stop()
  else
    if gen < SC.answered then return end   -- an older question's answer after a newer one's
    SC.answered = gen
    if gen == SC.gen then SC.asking = false; SC.stop() end
  end
  local was_known = SC.known
  local answered = type(scale) == "number" and scale > 0
  local changed = answered and scale ~= SC.auto
  if changed then SC.auto = scale end
  if gen == SC.gen then SC.known = true end
  -- (kept for the next session's open, which lays its images out at it before it asks)
  if answered then pcall(SC.remember, scale) end
  -- what waited is drawn now, and what was drawn at another scale (a scale
  -- remembered that the answer does not confirm) again; nothing else
  if changed or (SC.known and not was_known) then M._redraw_changed() end
  if SC.known then M._sync_soon() end
end

-- "auto" asks the system once per UIEnter or FocusGained (macOS, the library
-- open); a number needs no question. `new_terminal`: the terminal is another
-- one, so what it shows waits for the answer.
function M.ask_scale(new_terminal)
  local c = conf().image_scale
  if type(c) == "number" and c > 0 then return end
  if not M._is_macos or lib_mode() ~= "lib" then return end
  if new_terminal then SC.known = false end
  M._scale_asks = M._scale_asks + 1
  SC.gen = SC.gen + 1
  local gen = SC.gen
  SC.asking = true
  if not SC.known then
    SC.stop()
    SC.timer = vim.uv.new_timer()
    SC.timer:start(M._scale_wait_ms or 1000, 0, vim.schedule_wrap(function() SC.settled(nil, gen, true) end))
  end
  -- (a question that cannot be asked answers nil through the callback)
  SC.pid(function(pid)
    local ok = pcall(Job().display_scale, pid, function(scale) SC.settled(scale, gen) end,
      SC.known and "background" or "visible")
    if not ok then SC.settled(nil, gen) end
  end)
end

-- The pid whose display is asked: the UI's terminal. Under tmux the UI
-- descends from the tmux server, which owns no window (so the main display
-- would answer): tmux names the client showing this pane, which runs in the
-- terminal's window. cb(pid), on the main loop.
M._tmux_client_cmd = nil   -- (a spec sets it)
function SC.pid(cb)
  if not M._in_tmux then return cb(ui_pid()) end
  local cmd = M._tmux_client_cmd
  if not cmd then
    cmd = { "tmux", "display-message", "-p" }
    if vim.env.TMUX_PANE then cmd[#cmd + 1] = "-t"; cmd[#cmd + 1] = vim.env.TMUX_PANE end
    cmd[#cmd + 1] = "#{client_pid}"
  end
  local ok = pcall(vim.system, cmd, { text = true, timeout = 1000 }, function(r)
    local pid = r and r.code == 0 and tonumber(((r.stdout or ""):match("%d+"))) or nil
    vim.schedule(function() cb(pid or ui_pid()) end)
  end)
  if not ok then cb(ui_pid()) end
end

-- an image needs the scale: the question is asked unless it is on its way
function SC.ask_once()
  if not SC.asking then M.ask_scale() end
end

-- for a spec: a session that has not asked yet
function M._reset_scale()
  SC.stop()
  SC.auto, SC.known, SC.asking = 1, false, false
  SC.gen = SC.gen + 1
  SC.answered = SC.gen
end

-- ── the size an image is shown at (D4) ──
local function rnd(x) return math.max(1, math.floor(x + 0.5)) end
local MAX_CELLS = 297

-- info: { w, h } pixels; meta: the output's metadata for the type ({ width,
-- height } in CSS pixels, or nil); cell: { w, h }; max_cols; scale; caps:
-- { rows = image_rows or nil, cols = image_cols or nil }.
function M.fit(info, meta, cl, max_cols, scale, caps)
  caps = caps or {}
  local pw, ph = math.max(info.w or 1, 1), math.max(info.h or 1, 1)
  local mw = meta and tonumber(meta.width)
  local mh = meta and tonumber(meta.height)
  if mw and mw <= 0 then mw = nil end
  if mh and mh <= 0 then mh = nil end
  local iw, ih
  if mw and mh then iw, ih = mw, mh
  elseif mw then iw, ih = mw, rnd(mw * ph / pw)
  elseif mh then iw, ih = rnd(mh * pw / ph), mh
  else iw, ih = pw, ph end
  scale = scale or 1
  iw, ih = iw * scale, ih * scale
  local cols_cap = math.min(math.max(max_cols or MAX_CELLS, 1), MAX_CELLS)
  if caps.cols and caps.cols > 0 then cols_cap = math.min(cols_cap, caps.cols) end
  local rows_cap = MAX_CELLS
  if caps.rows and caps.rows > 0 then rows_cap = math.min(rows_cap, caps.rows) end
  local max_w, max_h = cols_cap * cl.w, rows_cap * cl.h
  local s = math.min(max_w / iw, max_h / ih, 1)
  local dw, dh
  if s >= 1 then dw, dh = rnd(iw), rnd(ih) else dw, dh = rnd(iw * s), rnd(ih * s) end
  return { disp_w = dw, disp_h = dh, cols = math.ceil(dw / cl.w), rows = math.ceil(dh / cl.h) }
end

-- ── the terminal's storage (D11) ──
-- Ghostty keeps 320,000,000 bytes of images (graphics_storage.zig), kitty
-- 320 MiB; image_memory_mb overrides both. The editor stays under 0.8 of it.
M._storage_override = nil
function M.storage()
  if M._storage_override then return M._storage_override end
  local mb = tonumber(conf().image_memory_mb)
  local s
  if mb and mb > 0 then
    s = math.floor(mb * 1024 * 1024)
  else
    local who = ((M._xtversion or "") .. " " .. (vim.env.TERM_PROGRAM or "") .. " " .. (vim.env.TERM or "")):lower()
    if who:find("kitty", 1, true) and not who:find("ghostty", 1, true) then s = 320 * 1024 * 1024 else s = 320000000 end
  end
  -- what the terminal showed of its storage (an animation whose frame one it evicted before the upload ended,
  -- A.fence): never more than that, until another terminal attaches
  if M._storage_learned then s = math.min(s, M._storage_learned) end
  return s
end
function M.budget() return math.floor(M.storage() * 0.8) end

-- ── the medium (D6) and the terminal's identity ──
-- Pictures are drawn only for a terminal that names itself Ghostty or kitty (image_term.lua: its environment, its
-- XTVERSION answer, inside tmux its clients' names) and confirms a medium.
-- Three steps, in this order: shared memory (t=s), a temporary file (t=t), direct (o=z); the terminal is asked about
-- all three at once, in one write: a 3-byte object for each of the first two and a pixel in the escape itself for
-- the third. Each upload takes the
-- first the terminal confirmed and the library can make for that canvas. A step is confirmed by its OK answer, or
-- by its object being gone (a terminal unlinks what it reads, and Neovim 0.11 hands over no answer); refused by an
-- error answer, by a later step being confirmed first (the terminal reads in order) or by what is still unanswered
-- after M._probe_ms. The decision (R.graphics, true or false; nil while asked) is made by PR.verdict:
--   graphics   the identity is kitty and the first step in order is confirmed, every step before it settled
--   text       the identity is another terminal (at once, or when its XTVERSION answer names it), every step is
--              refused, M._probe_ms pass with none confirmed, or one is confirmed and the identity is still unknown
--              then (the proposal: "No answer within the timeout means no graphics: text mode")
-- Neovim 0.11 delivers no APC answer: its s and t steps are confirmed by their objects, and the direct step is taken
-- at the limit when neither was read and the identity is kitty. An answer after the limit still counts and decides
-- again (R.late keeps the steps until the next question). The file step's answer is kept in M._file_ok also when
-- shared memory won. Every object of a question goes when its question ends or is cancelled.
M._probe_ms, M._stat_ms = 1500, 50
M._apc_answers = vim.api.nvim_ui_send ~= nil  -- Neovim 0.12 hands the terminal's APC answers over
local medium, probe = nil, nil               -- "shm" | "file" | "direct" | nil; the questions in flight
local qid_n = 0
M._file_ok = false                           -- the terminal reads temporary files (the file step's answer)
R.term = require("jupynvim.notebook.image_term")
-- tmux (image_tmux.lua): what the pane's visibility, the option allow-passthrough and the clients' terminals say. Its
-- tracking starts with the first image request (R.tmux_start): an editor that draws no image sets nothing in tmux.
R.tmux = require("jupynvim.notebook.image_tmux")
R.TMUX_OFF_WHY = "tmux passes no images to the terminal (allow-passthrough is off): text mode"
R.TMUX_OFF_MSG = 'jupynvim: tmux passes no images to the terminal (allow-passthrough is off), so they show as text. '
  .. 'Add "set -g allow-passthrough on" to your tmux.conf, or run: tmux set -g allow-passthrough on'
-- the forms the message line shows (widest first, each names the setting and says how the images show until then):
-- the first fits 160 columns, the second 80 with Neovim's defaults (68 cells), the third a little narrower
R.TMUX_OFF_FORMS = {
  "jupynvim: images show as text until tmux allow-passthrough is on: run tmux set -g allow-passthrough on",
  "jupynvim: images show as text until tmux allow-passthrough is on",
  "jupynvim: images as text until tmux allow-passthrough on",
}
-- the message, once per session (the caller): through the notice of the plugin's main module (backend/connect.lua
-- installs it there), which shows the line or the first form that fits the message line (never a hit-enter prompt) and
-- keeps the whole line in :messages and the log; with no such notice, or one that fails: one vim.notify of the
-- shortest form, cut to the message line
function R.say_tmux_off()
  local J = package.loaded["jupynvim"]
  if type(J) == "table" and type(J._notice) == "function"
      and pcall(J._notice, vim.log.levels.WARN, R.TMUX_OFF_MSG, R.TMUX_OFF_FORMS, R.TMUX_OFF_MSG) then
    return
  end
  local last = R.TMUX_OFF_FORMS[#R.TMUX_OFF_FORMS]
  local okn, line = pcall(function() return require("jupynvim.native")._one_line(R.TMUX_OFF_MSG, last) end)
  vim.notify(okn and type(line) == "string" and line or last, vim.log.levels.WARN)
end
-- allow-passthrough is off: nothing reaches the terminal, whatever it is
function R.pass_off() return M._in_tmux and R.tmux_pass == "off" end
-- Does the terminal's answer to a request wrapped for it come to this pane (families.md F10)? Outside tmux it does. Inside,
-- tmux hands it to the active pane of the window a client shows (image_tmux.answers_of), so what asks for an answer is
-- written only while this is that pane: the medium question on Neovim 0.12 (the answers are what it is for), the animation
-- fence, the wrapped pace request of an upload. When tmux cannot be asked (no pane to name, a tmux that does not answer)
-- the state stays unknown and nothing says otherwise: as before this rule, the answers come. While its first answer is
-- awaited nothing is known, and what could wait does. With no client attached there is no terminal to answer, so nothing
-- can be handed to another pane: what asks is written as it always was (the question is answered by nobody and ends in
-- text mode at its limit, and the client that attaches is asked again, M._ui_enter; an editor that a harness runs under
-- a relay inside a tmux pane, with no client at all, is asked and answered on its own terminal).
-- (R.provisional: the decision is a stand-in taken while no question could be asked, R.ask_owed: the question is still to
-- be asked, PR.provisional and M.probe_medium; both are fields of R, which is where this chunk keeps what is new)
function R.answers_here()
  if not M._in_tmux then return true end
  local st = R.tmux.state
  if st.known then return st.answers == true or #(st.clients or {}) == 0 end
  return R.tmux.ready()
end
function R.tmux_start()
  if not M._in_tmux then return end
  if R.tmux_started then R.tmux.poke(); return end
  if R.configured() == "text" then return end
  R.tmux_started = true
  R.tmux.start()
end

function M.medium() return medium end

-- (one table for the steps of a question: this chunk is near Lua's limit of local variables)
local PR = {}

-- Which terminal is this: "kitty", "other" or "unknown", and why. Outside tmux its XTVERSION answer once it came,
-- else its environment; inside tmux (which answers XTVERSION itself) the names of the clients that show the pane
-- (R.client_names, from image_tmux), else the environment's kitty variables, else unknown.
function R.identity()
  local T = R.term
  if M._in_tmux then
    local any_kitty, any_other
    for _, n in ipairs(R.client_names or {}) do
      local k, nm = T.of_name(n)
      if k == "kitty" then any_kitty = any_kitty or nm elseif k == "other" then any_other = any_other or nm end
    end
    if any_other then return "other", "tmux client " .. any_other end
    if any_kitty then return "kitty", "tmux client " .. any_kitty end
    local k, why = T.of_env(os.getenv, true)
    if k == "kitty" then return k, why end
    return "unknown", "no tmux client names its terminal"
  end
  local xt = M._xtversion
  if xt then
    if R.xt_for ~= xt then
      local k, nm = T.of_name(xt)
      R.xt_for, R.xt_id, R.xt_why = xt, k, k and ("XTVERSION " .. nm) or nil
    end
    if R.xt_id then return R.xt_id, R.xt_why end
    -- (the last answer is another layer's own, tmux's: the terminal's name that came before it stands)
    if R.xt_named then return R.xt_named[1], R.xt_named[2] end
  end
  return T.of_env(os.getenv)
end
function M.identity() return R.identity() end

-- The terminals of the clients that show the pane (inside tmux; a list of the names tmux gives them, or nil).
function M._set_client_names(names)
  R.client_names = names
  R.identity_changed()
end

-- The renderer the user asked for, "placeholder" by default (the old name of text is mapped here too).
function R.configured()
  local r = conf().image_renderer
  if r == "chafa" then r = "text" end
  return r or "placeholder"
end

-- Can a question still come? A terminal UI that takes writes, the library writing through Lua, no medium taken by
-- hand, nothing decided yet, and the renderer not text.
function R.askable()
  if medium ~= nil or R.graphics ~= nil then return false end
  if R.configured() == "text" then return false end
  return terminal_ui() and lua_encodes() and lib_mode() ~= "off"
end

-- Do the pictures show as pixels (true), as text (false), or is the terminal being asked (nil)? Text mode by the
-- user's choice is false; decided by the question once it has; else the identity: another terminal false, and a
-- terminal that is Ghostty or kitty true unless a question is still to come.
function M.graphics()
  if R.configured() == "text" then return false end
  if R.pass_off() then return false end
  if R.graphics ~= nil then return R.graphics end
  local id = R.identity()
  if id == "other" then return false end
  if R.askable() then return nil end
  return id == "kitty"
end

-- One line for :checkhealth and :JupynvimRenderStats: why the pictures are what they are.
function M.why()
  if R.configured() == "text" then return "image_renderer is text" end
  if R.pass_off() then return R.TMUX_OFF_WHY end
  if R.graphics ~= nil and R.why then return R.why end
  local id, w = R.identity()
  if id == "other" then return "the terminal is not Ghostty or kitty (" .. w .. "): text mode" end
  local g = M.graphics()
  if g == nil then return "asking the terminal (" .. w .. ")" end
  if g then return "the terminal is Ghostty or kitty (" .. w .. "); no question was asked" end
  return "no question can be asked and the environment names no Ghostty or kitty (" .. w .. "): text mode"
end

-- a question's objects go however it ended (a terminal that read one unlinked it already, and nothing is
-- there to remove)
function PR.drop(p)
  if p.timer then pcall(p.timer.stop, p.timer); pcall(p.timer.close, p.timer) end
  local names = {}
  for _, st in ipairs(p.steps) do
    if st.name then names[#names + 1] = st.name end
  end
  if #names > 0 then pcall(function() Job().unlink(names) end) end
end

-- a question that is cancelled (a medium that is set, a terminal that attaches, the editor that quits)
function PR.cancel()
  local p = probe
  probe = nil
  if p then PR.drop(p) end
end

function M.set_medium(m)
  if m ~= "shm" and m ~= "file" and m ~= "direct" and m ~= nil then error("jupynvim: medium is shm, file, direct or nil", 2) end
  medium = m
  M._file_ok = (m == "file")
  PR.cancel()
  -- (a medium taken by hand is no answer of a terminal: the identity says what is drawn, nothing is decided)
  R.late, R.graphics, R.why = nil, nil, nil
  R.provisional, R.ask_owed = nil, nil
  PR.provisional_reset()
  if m ~= nil then M._sync_soon() end
end

local function use_wrap() return M._in_tmux end

-- What the steps of a question and the identity decide now: graphics (true, with the step that is the medium), text
-- (false), or nil to wait. The question's steps are in order; the medium is the first that is confirmed once every
-- step before it is settled.
PR.STEP_NAME = { shm = "shared memory", file = "a temporary file", direct = "direct transmission" }
function PR.verdict(p)
  if R.pass_off() then return false, nil, R.TMUX_OFF_WHY end
  local id, idwhy = R.identity()
  if id == "other" then return false, nil, "the terminal is not Ghostty or kitty (" .. idwhy .. "): text mode" end
  local pick, waiting
  for _, st in ipairs(p.steps) do
    if st.st == "asked" then waiting = true; break end
    if st.st == "ok" then pick = st; break end
  end
  if pick then
    if id == "kitty" then return true, pick.kind, "the terminal confirmed " .. PR.STEP_NAME[pick.kind] .. " (" .. idwhy .. ")" end
    if p.over then
      return false, nil, "the terminal confirmed " .. PR.STEP_NAME[pick.kind] .. " but did not name itself within " .. M._probe_ms
        .. " ms (" .. idwhy .. "): text mode"
    end
    return nil
  end
  if waiting then return nil end
  if p.over then
    -- (a question lost on its way decides nothing: the stand-in it left stands until an answer comes, PR.lost)
    if p.lost then return nil end
    return false, nil, "no answer within " .. M._probe_ms .. " ms: no graphics, text mode"
  end
  return false, nil, "the terminal refused shared memory, a file and direct transmission: text mode"
end

-- Set the decided value. A change sets R.graphics, draws every notebook again when what is shown changed (text to
-- pixels or back), asks for the pictures that wait, and tells User JupynvimGraphics (data: { graphics, medium }).
function PR.set(g, pick, why)
  local before = M.supported()
  R.why = why
  -- (a verdict replaces a stand-in, PR.provisional: the medium it took goes, or is the one the terminal confirmed; with
  -- graphics unchanged only the medium of later uploads changes, nothing is drawn or sent again)
  if g and pick and (medium == nil or R.provisional) then medium = pick; M._probe_result = pick
  elseif R.provisional and not g then medium = nil end
  R.provisional, R.ask_owed = nil, nil
  -- (a question that was lost is answered or decided: nothing is asked again for it, PR.lost)
  PR.reask_stop()
  R.reask_n, R.ask_later = 0, nil
  local changed = R.graphics ~= g
  R.graphics = g
  M._sync_soon()
  if not changed then return end
  if M.supported() ~= before then M._refresh_all() end
  if not M._leaving then
    pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "JupynvimGraphics", modeline = false,
      data = { graphics = g, medium = medium } })
  end
end

-- A stand-in decision: the question cannot be asked now (inside tmux with another pane of the window focused: the terminal's
-- answer would go to that pane, which would read it as typed text), and the pictures should not wait for it. Nothing is
-- written. Direct transmission needs no shared memory and no file, every terminal that draws Kitty graphics takes it, and
-- tmux names the terminals of the clients: when it names at least one and every name is Ghostty or kitty the pictures are
-- pixels by direct transmission, and else (no name, or one that is not) text. The question is asked when the answers come
-- here (M._tmux_answers), and its verdict replaces this decision (PR.set): a medium for later uploads when graphics stays.
-- A client that has just attached has not told tmux its terminal's name yet (the answer to tmux's XTVERSION request is on its
-- way, and image_tmux asks again every 250 ms): with no name and such a client the decision waits, at most M._probe_ms (the
-- limit a question has too), and the boxes stay reserved, instead of showing half blocks for a moment and the pictures after
-- them; nil is that wait.
function PR.provisional_choice()
  local names = R.client_names or {}
  local all_kitty = #names > 0
  for _, n in ipairs(names) do
    if (R.term.of_name(n)) ~= "kitty" then all_kitty = false end
  end
  if all_kitty then
    return true, "direct", "tmux: another pane has the focus, direct transmission until the terminal can be asked"
  end
  if #names == 0 and not R.names_waited and ((R.tmux.state or {}).unnamed or 0) > 0 then return nil end
  return false, nil, "tmux: another pane has the focus, text mode until the terminal can be asked"
end
function PR.provisional_wait()
  if R.names_timer then return end
  local t = vim.uv.new_timer()
  R.names_timer = t
  t:start(M._probe_ms, 0, vim.schedule_wrap(function()
    pcall(t.stop, t); pcall(t.close, t)
    if R.names_timer ~= t then return end
    R.names_timer, R.names_waited = nil, true
    if R.ask_owed and R.graphics == nil and not probe then pcall(M.probe_medium) end
  end))
end
-- (what a new terminal or a medium taken by hand ends: the wait for a name, and its limit, and the asking again of a
-- question that was lost, PR.lost)
function PR.provisional_reset()
  local t = R.names_timer
  R.names_timer, R.names_waited = nil, nil
  if t then pcall(t.stop, t); pcall(t.close, t) end
  PR.reask_stop()
  R.reask_n, R.ask_later = 0, nil
end

-- A question that was lost on its way. Inside tmux silence is no answer of the terminal: tmux drops what the pane wrote
-- for a client that reads its output too slowly (it redraws that client from the screen afterwards, and a question
-- wrapped for the terminal is in no screen), and hands an answer to whichever pane has the focus when it comes. So when
-- nothing at all came back within the limit and tmux names every client Ghostty or kitty, the decision is D8's stand-in,
-- direct transmission (every Kitty-graphics terminal takes it, and it needs no shared memory or file), and the question
-- stays owed: asked again after M._reask_ms (doubled each time, M._reask_max times), and at once when the answers come to
-- this pane again (M._tmux_answers) or the writes are released (up.flush_after); a late answer to the lost one still
-- decides (R.late). A client tmux does not name as one of those keeps text mode. True when it took the stand-in.
M._reask_ms, M._reask_max = 2000, 4
function PR.lost(p)
  if p.heard or not M._in_tmux or not M._apc_answers or R.pass_off() then return false end
  local names = R.client_names or {}
  if #names == 0 then return false end
  for _, n in ipairs(names) do
    if (R.term.of_name(n)) ~= "kitty" then return false end
  end
  local how = R.answers_here() and "it is asked again" or "another pane has the focus, it is asked when this one has it"
  PR.provisional(true, "direct", ("tmux: no answer within %d ms (the question was lost on its way: %s); direct transmission until it is answered")
    :format(M._probe_ms, how))
  R.ask_owed, R.ask_later = true, true
  PR.reask_arm()
  return true
end
function PR.reask_stop()
  local t = R.reask_timer
  R.reask_timer = nil
  if t then pcall(t.stop, t); pcall(t.close, t) end
end
function PR.reask_arm()
  if R.reask_timer or (R.reask_n or 0) >= M._reask_max then return end
  local t = vim.uv.new_timer()
  R.reask_timer = t
  t:start(M._reask_ms * 2 ^ (R.reask_n or 0), 0, vim.schedule_wrap(function()
    pcall(t.stop, t); pcall(t.close, t)
    if R.reask_timer ~= t then return end
    R.reask_timer = nil
    R.reask_n = (R.reask_n or 0) + 1
    if R.ask_owed and R.provisional and not probe then
      R.ask_later = nil
      pcall(M.probe_medium)
    end
  end))
end
function PR.provisional(g, m, why)
  local before = M.supported()
  R.why = why
  medium = m
  R.provisional = true
  local changed = R.graphics ~= g
  R.graphics = g
  M._sync_soon()
  if not changed then return end
  if M.supported() ~= before then M._refresh_all() end
  if not M._leaving then
    pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "JupynvimGraphics", modeline = false,
      data = { graphics = g, medium = medium } })
  end
end

-- Decide from a question (in flight or kept in R.late), and end it once every step is settled and the value is
-- decided.
function PR.apply(p)
  local g, pick, why = PR.verdict(p)
  if g ~= nil then PR.set(g, pick, why) end
  if probe ~= p or g == nil then return end
  -- (the direct step only matters when no step before it was confirmed: nothing waits for its answer then)
  if pick and pick ~= "direct" and p.steps[3].st == "asked" then p.steps[3].st = "no" end
  for _, st in ipairs(p.steps) do
    if st.st == "asked" then return end
  end
  probe = nil
  PR.drop(p)
  M._file_ok = p.steps[2].st == "ok"
  R.late = p
end

-- A step is confirmed (the terminal reads shared memory, or files, or takes direct) or refused. A confirmed step
-- refuses every step before it that is still unanswered: the terminal reads in order, so it would have answered it
-- first. An OK after the limit still confirms a step that timed out.
function PR.settle(step, ok)
  local p = probe or R.late
  if not p then return end
  -- (the terminal answered something: its silence was no lost question, PR.lost)
  p.heard = true
  if step.st ~= "asked" and not (step.expired and ok) then return end
  if ok then
    step.st, step.expired = "ok", nil
    for _, st in ipairs(p.steps) do
      if st == step then break end
      if st.st == "asked" then st.st = "no" end
    end
  else
    step.st = "no"
  end
  PR.apply(p)
end

-- The limit: whatever is unanswered is refused. Neovim 0.11 hands over no answer, so there the direct step is taken
-- when neither shared memory nor the file was read and the terminal is Ghostty or kitty.
function PR.expire(p)
  p.over = true
  local steps = p.steps
  if not M._apc_answers and steps[3].st == "asked" and steps[1].st ~= "ok" and steps[2].st ~= "ok"
      and R.identity() == "kitty" then
    steps[3].st = "ok"
  end
  for _, st in ipairs(steps) do
    if st.st == "asked" then st.st, st.expired = "no", true end
  end
  -- (inside tmux nothing at all back is a question lost on its way: a stand-in, and it stays owed)
  if PR.lost(p) then
    p.lost = true
    if probe == p then
      probe = nil
      PR.drop(p)
    end
    M._file_ok = false
    R.late = p
    return
  end
  PR.apply(p)
end

-- The terminal's name changed (an XTVERSION answer, a tmux client): the decision is made again.
function R.identity_changed()
  local id, why = R.identity()
  local p = probe or R.late
  if p then
    -- (a question that ended in silence before tmux named the terminal: named Ghostty or kitty now, its silence was a
    -- question lost on its way, PR.lost, and not a terminal without graphics)
    if p ~= probe and p.over and not p.heard and not p.lost and PR.lost(p) then
      p.lost = true
      return
    end
    PR.apply(p)
    return
  end
  if id == "other" then
    -- (a stand-in decision is a decision of text mode now: nothing is left to ask a terminal that is another one)
    if R.graphics ~= false or R.provisional then PR.set(false, nil, "the terminal is not Ghostty or kitty (" .. why .. "): text mode") end
  elseif R.graphics == false then
    -- text only because of a name that said another terminal (or, inside tmux with another pane focused, because no name
    -- said Ghostty or kitty yet) and nothing was asked: it is asked now, or a stand-in is taken again with the new name
    local before = M.supported()
    R.graphics, R.why, R.provisional = nil, nil, nil
    if M.supported() ~= before then M._refresh_all() end
    M._sync_soon()
  elseif R.graphics == nil and R.ask_owed then
    -- the decision was waiting for a name (PR.provisional_choice): taken now, by the next sync
    M._sync_soon()
  end
end

local function probe_tick()
  local p = probe
  if not p then return end
  for _, st in ipairs(p.steps) do
    if probe ~= p then return end
    -- an object that is gone was read: a terminal unlinks what it reads
    if st.st == "asked" and st.name and Job().shm_stat({ st.name }) == 0 then PR.settle(st, true) end
  end
  if probe ~= p then return end
  if now_ms() - p.t0 >= M._probe_ms then PR.expire(p) end
end

-- The questions: XTVERSION first (the terminal's name, and so the answer to ours can tell whether the terminal
-- answers markers at all), then the three queries in one write. Only with a terminal UI that takes writes; asked
-- at most once at a time, and once for a terminal (the decision stands until another attaches, M._ui_enter, or an
-- answer after the limit changes it). Nothing is asked, and text mode is set at once, when the identity is another
-- terminal; nothing is asked when image_renderer is text. A step whose object the library cannot make (no shared
-- memory, a temp folder it cannot use) is refused and not asked; the direct step needs none.
function M.probe_medium()
  if probe or lib_mode() ~= "lib" then return end
  if not lua_encodes() then medium = "direct"; return end
  if writes_held() or not terminal_ui() then return end
  if R.configured() == "text" or (R.graphics ~= nil and not R.provisional) then return end
  -- inside tmux its first answer comes first (the clients' terminals name it, the option allow-passthrough may say
  -- nothing gets through): asked once, one waiter for however many images want the medium meanwhile
  if M._in_tmux then
    R.tmux_start()
    if not R.tmux.ready() then
      if not R.tmux_waiting then
        R.tmux_waiting = true
        R.tmux.when_ready(function() R.tmux_waiting = nil; pcall(M.probe_medium) end)
      end
      return
    end
  end
  if R.pass_off() then
    PR.set(false, nil, R.TMUX_OFF_WHY)
    return
  end
  local id, idwhy = R.identity()
  if id == "other" then
    PR.set(false, nil, "the terminal is not Ghostty or kitty (" .. idwhy .. "): text mode")
    return
  end
  -- Inside tmux the terminal's answers to what is wrapped for it go to the active pane of the window (Neovim 0.12 hands
  -- them to the editor: it asks for them; 0.11 asks with q=2 and none comes, nothing changes there). Another pane focused:
  -- the question is owed, written when the answers come here (M._tmux_answers), and a stand-in decision is taken without
  -- one (PR.provisional); the answers here but an upload open: the question is not queued behind it (the focus can move
  -- before it is written), it is owed until the upload closes (up.flush_after).
  if M._in_tmux and M._apc_answers then
    if not R.answers_here() then
      R.ask_owed = true
      if not R.provisional then
        local g, m, why = PR.provisional_choice()
        if g == nil then PR.provisional_wait() else PR.provisional(g, m, why) end
      end
      return
    end
    if R.up.cur then
      R.ask_owed = true
      return
    end
  end
  R.ask_owed = nil
  qid_n = qid_n + 1
  local base = 0x4a4e00 + (qid_n % 0xff)
  local steps, escapes = {}, {}
  for k, kind in ipairs({ "shm", "file", "direct" }) do
    local qid = base + (k - 1) * 0x100
    -- (an editor that is handed no APC answers, Neovim 0.11, would have the terminal's answer typed into the
    -- buffer as keys: it asks for none, and learns from the object being read or the file being removed)
    local name, esc = Job().query(qid, use_wrap(), kind ~= "shm" and kind or nil, not M._apc_answers)
    steps[k] = { kind = kind, qid = qid, name = (name and name ~= "") and name or nil, st = name and "asked" or "no" }
    if name then escapes[#escapes + 1] = esc end
  end
  if #escapes == 0 then
    PR.set(false, nil, "the library could not make a question: text mode")
    return
  end
  local mine = { t0 = now_ms(), steps = steps }
  probe, R.late = mine, nil
  M._probe_asks = (M._probe_asks or 0) + 1
  local lead = ""
  if ui_send_target() then
    if not M._mark_off and mark_due == 0 then
      in_send = true; send_marker(); in_send = false
    end
  elseif M._xtversion == nil and not M._mark_off then
    -- (Neovim 0.11 writes through the editor's stderr, not nvim_ui_send: the request for the terminal's name goes in
    -- front of the questions in the same write, raw, and its answer, a DCS, is handed to TermResponse as on 0.12)
    lead = MARK
  end
  -- (an upload that is open holds the question back: its time limit counts from when it is written, on_write, and it is
  -- not given up for silence meanwhile)
  if R.up.cur then mine.t0 = math.huge end
  tty_write(lead .. table.concat(escapes), "upload", { prewrapped = true, query = true, on_write = function() mine.t0 = now_ms() end })
  -- (an answer can come while the write is made: nothing is left to watch once the question has ended)
  if probe ~= mine then return end
  mine.timer = vim.uv.new_timer()
  mine.timer:start(M._stat_ms, M._stat_ms, vim.schedule_wrap(function()
    local ok, err = pcall(probe_tick)
    if not ok then
      log.warn("image medium probe: " .. tostring(err))
      if probe == mine then pcall(PR.expire, mine) end
    end
  end))
end

-- the terminal's answer to one of our a=q (ESC _ G i=<qid> ; OK ESC \)
local function got_query_answer(seq)
  local qid, status = seq:match("^\27_Gi=(%d+)[^;]*;([^\27]*)")
  qid = tonumber(qid)
  -- (the answers of the fence of a tmux redraw, also after it has ended: M._tmux_fence)
  if qid and R.tf_ids[qid] then R.tf_answer(qid); return true end
  -- (the answers of an animation's fence: A.fence)
  if qid and A.fq.cur and A.fence_answer(qid, status) then return true end
  local p = probe or R.late
  if not p or not qid then return false end
  local step
  for _, st in ipairs(p.steps) do
    if st.qid == qid then step = st end
  end
  if not step then return false end
  -- our answer came and no marker answer came before it: this terminal does
  -- not answer XTVERSION (answers come in order), so none is waited for
  if probe and not M._mark_seen and mark_due > 0 and not M._mark_off then
    mark_lost()
    M._mark_off = true
  end
  PR.settle(step, status == "OK")
  return true
end

-- ── names of shared-memory objects and files handed over by the library (D7) ──
M._sweep_age_ms, M._sweep_every_ms = 10000, 5000
local sweeper
local function drop_names(names)
  if #names == 0 then return end
  for _, n in ipairs(names) do
    if R.names[n] then R.names[n] = nil; R.names_n = R.names_n - 1 end
  end
  pcall(function() Job().unlink(names) end)
end

local function sweep_now(all)
  local old, t = {}, now_ms()
  for n, made in pairs(R.names) do
    if all or t - made >= M._sweep_age_ms then old[#old + 1] = n end
  end
  drop_names(old)
  if R.names_n <= 0 and sweeper then
    pcall(sweeper.stop, sweeper); pcall(sweeper.close, sweeper); sweeper = nil
  end
  return #old
end
M._sweep = sweep_now

local function keep_names(names)
  if #names == 0 then return end
  local t = now_ms()
  for _, n in ipairs(names) do
    if not R.names[n] then R.names_n = R.names_n + 1 end
    R.names[n] = t
  end
  if not sweeper then
    sweeper = vim.uv.new_timer()
    sweeper:start(M._sweep_every_ms, M._sweep_every_ms, vim.schedule_wrap(function() pcall(sweep_now, false) end))
  end
end

-- ── writing to the terminal ──

local upload_q = {}   -- direct uploads waiting for room in the terminal's window: { img, bytes }

-- Backend local mode: the backend writes the terminal. One call at a time,
-- so a delete and the upload that reuses its image id reach the terminal in
-- the order they were made (requests to the backend run side by side).
local kw_busy, kw_q = false, {}
local function backend_write(bytes)
  kw_q[#kw_q + 1] = bytes
  if kw_busy then return true end
  local function pump()
    local data = table.remove(kw_q, 1)
    if not data then kw_busy = false; return end
    kw_busy = true
    -- the backend that would write them is gone (stopped, or dead before its
    -- restart): nothing reaches the terminal through it, so nothing is asked
    -- of it; what is drawn from now on is the editor's to write (lua_encodes)
    if not (rpc_client and rpc_client.call) or no_writer() then kw_busy = false; kw_q = {}; return end
    rpc_client:call("kitty_write", { data = data }, function(err)
      if err then log.warn("kitty_write: " .. tostring(err)) end
      pump()
    end)
  end
  pump()
  return true
end
M._backend_write = backend_write

-- ── Segmented uploads ──
--
-- A direct upload is megabytes of chunks (ESC _ G <keys> ; <base64> ESC \). Written whole it is one write that the
-- terminal, or the link to it, needs seconds to read, and Neovim's UI output waits behind it: a key's echo is written
-- after the last byte. With nvim_ui_send it goes in segments instead, each a whole number of chunks (cut after the
-- ESC \ that ends a chunk: raw, before the next ESC _; wrapped for tmux, before the next ESC P) of at most the room
-- left in R.up.win, and each followed by a status request. The terminal answers it once it has read the segment,
-- which is what makes room for the next (R.up.book, and R.up.answer for the window's own rule), so what is written and
-- not yet read stays within R.up.win however slow the link is, and a key's echo waits behind that much at most. A
-- segment is at most R.up.seg_max (64 KB), so a window of more is several, and the editor's thread never writes more
-- than that in one turn of its main loop. Inside tmux 3.2 or later the request is wrapped, so that the terminal answers
-- it and not tmux, and one follows the last segment of each round instead of every segment (up.send): tmux hands the
-- answer to whichever pane has the focus when it comes, so a focus that moves hands another pane at most one.
--
-- Between the first chunk and the last nothing else may reach the terminal: it takes every command in between for a
-- chunk of the transmission. While an upload is open (R.up.cur) every other write waits, in order, in R.up.after
-- (tty_write), and frames are skipped (frame_room); a status request, an XTVERSION marker and the palette's colour
-- question are no graphics command and go. A transmission that is not finished and will not be (the editor leaves,
-- is suspended or detached, the pane is hidden, the image is freed, a terminal attaches) is closed in the terminal
-- before anything else reaches it, with an empty last chunk and a delete of its id (R.up.cut), and the image goes up
-- whole again later.
--
-- Neovim 0.11 has no nvim_ui_send and its answers are not delivered: the segments are 16 KB, one a turn of the main
-- loop, so the UI's own output goes between them.
do
  local up = R.up
  up.slow_seg = 16 * 1024
  up.seg_max = 64 * 1024
  local WRAP_HEAD = "\27Ptmux;"
  local CLOSE = "\27_Gm=0,q=2;\27\\"

  -- The last byte of the last whole chunk of `s` that ends within `limit` bytes of `pos` (a chunk starts there), or
  -- nil when not even the first does; `force` takes the first chunk whatever its size. `mark` starts a chunk; none:
  -- the stream is one piece.
  function up.chunk_end(s, pos, limit, mark, force)
    local n = #s
    if not mark then
      return (n - pos + 1 <= limit or force) and n or nil
    end
    local stop, at = nil, pos
    while true do
      local nxt = string.find(s, mark, at + 1, true) or (n + 1)
      if nxt - pos > limit then break end
      stop = nxt - 1
      if nxt > n then break end
      at = nxt
    end
    if not stop and force then stop = (string.find(s, mark, pos + 1, true) or (n + 1)) - 1 end
    return stop
  end

  -- tmux 3.2 and later give a terminal's answer to a wrapped request on to a pane (the version is what image_tmux read;
  -- none known: raw; measured on 3.2a, 3.3a and 3.5a in containers by tests/container/remote/tmux_versions.sh, while
  -- earlier versions keep the raw request), but the pane that has the focus, not always the one that asked: with another
  -- pane of the window focused the answer would be typed into that pane's program, so the request is wrapped only while
  -- the answers come to this pane (R.answers_here, image_tmux's answers_of: the active pane, not in a mode, the window
  -- shown; tmux's own answer, to the raw request, always reaches the pane that asked)
  function up.wrap_pace()
    if not M._in_tmux then return false end
    local st = R.tmux and R.tmux.state
    local major, minor = tostring(st and st.version or ""):match("(%d+)%.(%d+)")
    major, minor = tonumber(major), tonumber(minor)
    return not up.raw and R.answers_here() and major ~= nil and (major > 3 or (major == 3 and minor >= 2))
  end

  -- what waited behind an open upload goes, in order
  function up.flush_after()
    local q = up.after
    if #q > 0 then
      up.after = {}
      for _, w in ipairs(q) do
        local ok, err = pcall(tty_write, w[1], w[2], w[3])
        if not ok then log.warn("image: a write that waited for an upload: " .. tostring(err)) end
        -- (what the writer counts from the write, such as the medium question's time limit)
        if w[3] and w[3].on_write then pcall(w[3].on_write) end
      end
    end
    -- the upload is closed: the medium question that was owed behind it (M.probe_medium) is asked now, when the answers
    -- still come here (it stays owed otherwise). Every UI change reaches this through R.up.cut, so a question that was owed
    -- while the writes were held (the editor suspended, the pane hidden) is asked when they are released
    -- (a question lost on its way is asked again on its own clock instead, PR.lost: R.ask_later)
    if R.ask_owed and not R.ask_later and not up.cur and not probe then pcall(M.probe_medium) end
  end

  -- The transmissions a terminal may hold half of are closed before anything else is written (tty_write): an empty
  -- last chunk, and a delete of the id (the half image is dropped as an error, quietly). Nothing is written while the
  -- writes are held (the list stays); the escapes are the transmission's own kind, wrapped for tmux when it was.
  function up.flush_dangling()
    if #up.dangling == 0 or writes_held() then return end
    local list = up.dangling
    up.dangling = {}
    local parts, seen = {}, {}
    for _, d in ipairs(list) do
      if not seen[d.id or 0] then
        seen[d.id or 0] = true
        local close = CLOSE
        local del = d.id and ("\27_Ga=d,d=I,i=%d,q=2\27\\"):format(d.id) or nil
        if d.wrap then close, del = tmux_wrap(close), del and tmux_wrap(del) or nil end
        parts[#parts + 1] = close .. (del or "")
      end
    end
    tty_write(table.concat(parts), "upload", { prewrapped = true, seg = true, close = true })
    M._up_closed = (M._up_closed or 0) + #parts
  end

  local function open_for(job, img, bytes, mark)
    return { job = job, img = img, wrap = mark == WRAP_HEAD, id = tonumber(bytes:sub(1, 256):match(",i=(%d+)")) }
  end
  local function mark_of(job, bytes)
    if job.mark == nil then
      job.mark = bytes:sub(1, #WRAP_HEAD) == WRAP_HEAD and WRAP_HEAD or (bytes:sub(1, 3) == "\27_G" and "\27_G" or false)
    end
    return job.mark or nil
  end

  -- An upload that waits looks again when the lost limit has passed even if no answer comes: a marker or the
  -- status requests that were never answered are given up then (up.gate, up.room), and it goes on.
  function up.arm()
    if up.timer then return end
    up.timer = vim.uv.new_timer()
    up.timer:start((up.answered and lost_limit() or math.min(lost_limit(), M._ack_timeout_ms)) + 50, 0, vim.schedule_wrap(function()
      if up.timer then pcall(up.timer.close, up.timer); up.timer = nil end
      pcall(M._catch_up)
    end))
  end

  -- One upload as paced segments (Neovim 0.12). true: its last chunk is written; nil: it waits for room (what is
  -- written stays open); false: the writes are held.
  function up.send(img, bytes, job)
    ask_tmux_version()
    -- the books are settled with a marker first, as before a gif's frame
    if mark_wanted and not M._mark_off then
      in_send = true; send_marker(); in_send = false
    end
    local n, pos, mark = #bytes, job.pos or 1, mark_of(job, bytes)
    local result
    -- A raw request follows each segment. A wrapped one (inside tmux 3.2 or later, while the answers come to this pane)
    -- follows only the last segment of the round, the last one the room takes in this call, and pays for all of it: so
    -- one wrapped request is in flight per round, and a focus that moves to another pane hands that pane at most one
    -- status answer, not one for each segment of the window (tmux hands the terminal's answer to the active pane, F10).
    -- `pend`: the bytes of the round written with no request yet; `wrap` is decided at its first segment, once up.room()
    -- has given up what it gives up (a wrapped request not answered in time makes the rest raw).
    local wrap, pend = nil, 0
    local function round_end()
      if pend > 0 then
        local b = pend
        pend = 0
        tty_write(DSR, "pace", { bytes = b, up = true, wrap = true })
      end
    end
    up.in_send = true
    -- (a write that raises does not leave the flag set: an answer would never wake the upload again)
    local ok, err = pcall(function()
      while pos <= n do
        if not up.gate() then break end
        local stop = up.chunk_end(bytes, pos, up.unpaced and n or math.min(up.room() - pend, up.seg_max), mark,
          #up.book == 0 and pend == 0)
        if not stop then break end
        if wrap == nil then wrap = (not up.unpaced) and up.wrap_pace() end
        local last = stop >= n
        if pos == 1 and not last then up.cur = open_for(job, img, bytes, mark) end
        local seg = (pos == 1 and last) and bytes or bytes:sub(pos, stop)
        if not tty_write(seg, "upload", { prewrapped = true, img = img, seg = true }) then
          if up.cur and up.cur.job == job then up.cut("held", true) end
          job.pos, job.mark = nil, nil
          pend = 0
          result = false
          break
        end
        pos, job.pos = stop + 1, stop + 1
        M._up_segments = (M._up_segments or 0) + 1
        if wrap then pend = pend + #seg
        elseif not up.unpaced then tty_write(DSR, "pace", { bytes = #seg, up = true, wrap = false }) end
        if last then
          round_end()
          if up.cur and up.cur.job == job then up.cur = nil end
          job.pos, job.mark = nil, nil
          up.flush_after()
          result = true
          break
        end
      end
      round_end()
    end)
    up.in_send = false
    if not ok then error(err, 0) end
    if result == nil then up.arm() end
    return result
  end

  -- Neovim 0.11: a segment of 16 KB, one for each turn of the main loop
  function up.send_slow(img, bytes, job)
    if up.turn then return nil end
    local n, pos, mark = #bytes, job.pos or 1, mark_of(job, bytes)
    local stop = up.chunk_end(bytes, pos, up.slow_seg, mark, true)
    local last = stop >= n
    if pos == 1 and not last then up.cur = open_for(job, img, bytes, mark) end
    local seg = (pos == 1 and last) and bytes or bytes:sub(pos, stop)
    if not tty_write(seg, "upload", { prewrapped = true, img = img, seg = true }) then
      if up.cur and up.cur.job == job then up.cut("held", true) end
      job.pos, job.mark = nil, nil
      return false
    end
    M._up_segments = (M._up_segments or 0) + 1
    if last then
      if up.cur and up.cur.job == job then up.cur = nil end
      job.pos, job.mark = nil, nil
      up.flush_after()
      return true
    end
    job.pos = stop + 1
    up.turn = true
    vim.schedule(function()
      up.turn = false
      pcall(M._catch_up)
    end)
    return nil
  end
end

-- Send an upload's escape stream; `job` is its entry (img, bytes, after, and the state of its segments). Direct ones
-- (megabytes) go in paced segments; false when the write was held (no terminal shows the editor), in which case
-- nothing was sent; nil when it waits: for room in the terminal's window, or for the upload that is open.
local function send_upload(img, bytes, direct, job)
  if writes_held() then return false end
  if not lua_encodes() then return backend_write(bytes) end
  local up = R.up
  if up.cur and up.cur.job ~= job then
    -- (what the terminal reads from an object it was told of waits for its turn too: the object is kept meanwhile)
    if not direct and img.names then
      local t = now_ms()
      for _, nm in ipairs(img.names) do if R.names[nm] then R.names[nm] = t end end
    end
    return nil
  end
  if direct and job then
    if ui_send_target() then return up.send(img, bytes, job) end
    return up.send_slow(img, bytes, job)
  end
  return tty_write(bytes, "upload", { prewrapped = true, img = img })
end

-- The first frame of a replace-mode animation, its picture, on the paced stream (Neovim 0.12, the editor encodes): as
-- large as a frame (106 KB for a 640 x 480 gif), so it goes as a frame goes (send_frame). The books are settled with a
-- marker first, it is written only while the stream window has room for it (frame_room: no marker wanted or on its
-- way, no upload open or unread, room for its bytes), and its status request goes in the frames' books right after it.
-- So its request is answered in order: a status answer read while a marker is due pays nothing, a marker's answer
-- pays only what was written before it, and no upload's request comes between. The frames after it wait for its
-- answer, and a drain before the UI stops waits for it. Written with no request (as it was), the drain of a :detach
-- ended at the answer of a frame written before it while the picture was still on its way over a slow link, and the
-- UI's own DA1 came behind it, after the UI's wait: its answer reached the shell (a :detach soon after fg or an attach,
-- which send the picture again). true: written; nil: it waits in upload_q for an answer (or the lost limit, up.arm)
-- to make room; false: the writes are held.
function R.send_picture(job)
  local img = job.img
  if writes_held() then return false end
  -- (inside tmux the running tmux is asked its version first, as a frame and an upload ask it: before 3.2 it answers
  -- no marker, and with no local backend attached and a medium set by hand nothing else would ask, so the picture
  -- would wait for the marker's lost limit, 30 s)
  ask_tmux_version()
  if mark_wanted and not M._mark_off then
    in_send = true; send_marker(); in_send = false
  end
  if not frame_room(#job.bytes) then
    R.up.arm()
    return nil
  end
  if img.renderer == "kitty" then
    kitty_call_async("kitty_transmit_only", { image_id = img.image_id, png_b64 = job.bytes })
  else
    kitty_call_async("kitty_transmit_virtual", { image_id = img.image_id, png_b64 = job.bytes, cols = img.box.cols, rows = img.box.rows })
  end
  tty_write(DSR, "pace", { bytes = #job.bytes })
  M._pictures_sent = (M._pictures_sent or 0) + 1   -- (for :JupynvimRenderStats and the screens, as M._frames_sent)
  return true
end

-- ── placeholder text ──

-- The placeholder rows of an image of `box` (cols x rows cells) with image
-- id `image_id`: one chunk per row. The first cell of a row carries the
-- row's diacritic and the first column's (the cell the terminal starts from);
-- the cells after it are the bare placeholder, which the terminal reads as the
-- next column of the same row, so a row of 297 cells is 297 + 2 characters.
local function build_ph_rows(image_id, box, lead, group)
  local hl = group or ensure_hl(image_id)
  -- (no group for the id: a placeholder cell without its colour names no
  -- image, so the rows are blank; such an image has failed before it gets here)
  if not hl then
    local blank = {}
    for r = 1, box.rows do blank[r] = { { lead } } end
    return blank
  end
  local ph = utf8(PLACEHOLDER)
  local col0 = utf8(DIACRITICS[1])
  local tail = box.cols > 1 and string.rep(ph, box.cols - 1) or ""
  local rows = {}
  for r = 0, box.rows - 1 do
    local row_d = utf8(DIACRITICS[r + 1] or DIACRITICS[1])
    rows[r + 1] = { { lead }, { ph .. row_d .. col0 .. tail, hl } }
  end
  return rows
end
M._placeholder_rows = build_ph_rows

local function ph_rows(img, lead)
  local cache = img.rowcache
  if not cache then cache = {}; img.rowcache = cache end
  local rows = cache[lead]
  if rows then return rows end
  -- (an animation's cells carry its group, whose colour is the id of the frame shown: A.take)
  rows = build_ph_rows(img.image_id, img.box, lead, img.anim and img.anim.group or nil)
  cache[lead] = rows
  return rows
end

-- (a lead names no group unless one is given: the Normal group would paint
-- Normal's background in a window drawn with NormalNC, a band beside the
-- cell's rows; with none the row takes the window's own)
local function blank_rows(box, lead, hl)
  local rows = {}
  for r = 1, box.rows do rows[r] = { { lead, hl } } end
  return rows
end

-- ── entries and images ──

local function unlink_img_names(img)
  if img.names and #img.names > 0 then drop_names(img.names) end
  img.names = nil
end

-- The terminal's copy goes (a=d,d=I frees the data and its placements).
local function delete_one(id)
  if lua_encodes() then
    kitty_call_async("kitty_clear_image", { image_id = id })
  elseif not backend_held("kitty_clear_image", { image_id = id }) then
    backend_write(encode_local("kitty_clear_image", { image_id = id }))
  end
end
local function delete_from_terminal(img)
  -- (a picture of text mode is rows of text: the terminal holds nothing of
  -- it, and a delete written for it would only land in the middle of what
  -- the editor is drawing)
  if img.mode == "t" then return end
  -- (an animation in swap mode holds one image for each distinct frame, the first among them)
  if img.image_ids then
    for _, id in ipairs(img.image_ids) do delete_one(id) end
  elseif img.image_id then
    delete_one(img.image_id)
  end
end

local function note_used(img, delta)
  R.used = R.used + delta
  if R.used < 0 then R.used = 0 end
end

-- A picture of text mode gives the highlight groups it holds back to their
-- pool (image_job.lua).
local function drop_text(img)
  local hold = img.tx_hold
  img.tx_hold = nil
  if hold then pcall(function() Job().text_release(hold) end) end
end

-- An image no entry points at any more: gone from the terminal, ids back.
local function destroy_img(img, from_terminal)
  if img.dead then return end
  R.up.cut_for(img)
  img.dead = true
  drop_text(img)
  if img.job then pcall(Job().cancel, img.job); img.job = nil end
  stop_timer(img)
  if img.state == "up" then note_used(img, -(img.bytes or 0)) end
  if from_terminal ~= false and (img.state == "up" or img.uploaded) then delete_from_terminal(img) end
  if img.anim then A.give(img) end
  unlink_img_names(img)
  if img.image_id then free_id(img.image_id) end
  for _, id in ipairs(img.image_ids or {}) do if id ~= img.image_id then free_id(id) end end
  R.imgs[img.ih] = nil
  if img.keys then
    for key in pairs(img.keys) do
      if placements[key] == img then placements[key] = nil end
    end
  end
end

local function unref(img, key)
  if not img or img.dead then return end
  img.refs[key] = nil
  img.keys[key] = nil
  if placements[key] == img then placements[key] = nil end
  if next(img.refs) == nil then destroy_img(img) end
end

-- the entries' refresh callbacks, once per loop turn
local refresh_pending = {}
local refresh_scheduled = false
-- `up`: the entry's picture has just gone up to the terminal (img_ready): the hook
-- draws its rows in the next frame at once (render.lua, Frame.request's `now`). The
-- mark is the entry's own (e.up_refresh), taken by the refresh that serves it.
local function schedule_refresh(e, up)
  if not e.refresh then return end
  refresh_pending[e.key] = e
  if up then e.up_refresh = true end
  if refresh_scheduled then return end
  refresh_scheduled = true
  vim.schedule(function()
    refresh_scheduled = false
    local list = refresh_pending
    refresh_pending = {}
    for key, ent in pairs(list) do
      local was_up = ent.up_refresh == true
      ent.up_refresh = nil
      if R.entries[key] == ent and ent.refresh then
        R.stat.refreshes = R.stat.refreshes + 1
        local ok, err = pcall(ent.refresh, key, was_up)
        if not ok then log.warn("image refresh: " .. tostring(err)) end
      end
    end
  end)
end

local function refresh_entries_of(img)
  for key in pairs(img.refs) do
    local e = R.entries[key]
    if e then schedule_refresh(e) end
  end
end

-- An entry made through an old entry point (no refresh) that waited for the
-- library or the scale is asked for again, and its callback is kept by the
-- image it gets.
function M._retry_waiting(e)
  vim.schedule(function()
    if R.entries[e.key] ~= e or not e.waiting then return end
    M.request(e.key, e.src, e.opts)
    M._flush_after(e)
  end)
end

-- the entries whose image should be redrawn after a change of cell, scale or scheme
function M._refresh_all()
  for _, e in pairs(R.entries) do
    if e.refresh then schedule_refresh(e) elseif e.waiting then M._retry_waiting(e) end
  end
end

-- what waited for the library or the scale can be drawn now
function M._wake_waiting()
  for _, e in pairs(R.entries) do
    if e.waiting then
      if e.refresh then schedule_refresh(e) else M._retry_waiting(e) end
    end
  end
end

-- The library opened or the scale answered: what waited is drawn now, and an
-- entry whose box was made with another cell or scale than the ones known now
-- is drawn again (its refresh: one render of its notebook, however many of
-- its images). An entry laid out with what is known now is left as it is.
function M._redraw_changed()
  local scale = M.device_scale()
  for _, e in pairs(R.entries) do
    if e.waiting then
      if e.refresh then schedule_refresh(e) else M._retry_waiting(e) end
    elseif e.refresh and e.box and ((e.cell_w ~= nil and (e.cell_w ~= cell.w or e.cell_h ~= cell.h))
        or (e.scale_used ~= nil and e.scale_used ~= scale)) then
      schedule_refresh(e)
    end
  end
end

local function ih_of(hash, box, cl, mode, scale, extra)
  return ("%s|%dx%d|%dx%d@%dx%d|%s|%s%s"):format(hash, box.cols, box.rows, box.disp_w, box.disp_h, cl.w, cl.h,
    mode, tostring(scale), extra or "")
end

-- a still image's ids: one; an animation in replace mode: one as well
local function new_img(ih, box, info, mode, e)
  local img = {
    ih = ih, state = "sized", box = box, info = info, mode = mode, refs = {}, keys = {},
    renderer = (mode == "t") and "text" or (e.renderer == "kitty" and "kitty" or "placeholder"), placement_id = 1,
    cols = box.cols, rows = box.rows, last_near = now_ms(), src = e.src, enc = e.enc, mime = e.mime_code,
    svg = info.format == 6, dark = e.dark,
  }
  R.imgs[ih] = img
  return img
end

-- point an entry at an image; the image it showed before stays shown until
-- the new one is up (e.shown), then goes
local function attach(e, img)
  local old = R.imgs[e.ih]
  if old == img then return end
  if e.shown and e.shown ~= old and e.shown ~= img then unref(e.shown, e.key); e.shown = nil end
  if old and old.state == "up" and not old.dead and old ~= img then
    e.shown = old                      -- keeps its ref until the new one is up
  elseif old then
    unref(old, e.key)
  end
  e.ih = img.ih
  img.refs[e.key] = true
  img.keys[e.key] = true
  e.img = img
  placements[e.key] = img
end

local function sizing_of(e, info)
  local cl = M.cell_px()
  local scale = M.device_scale()
  local conf_ = conf()
  local caps = { rows = tonumber(conf_.image_rows), cols = tonumber(conf_.image_cols) }
  return M.fit(info, e.meta, cl, e.max_cols, scale, caps), cl, scale
end

local function mode_of(e, info)
  if e.renderer == "text" then return "t" end
  if info.animated and (info.frames or 1) > 1 and e.mime_code ~= 6 then return "a" end
  return "g"
end

-- the box and the image of an entry whose header is known
local function settle(e, info)
  e.info = info
  local box, cl, scale = sizing_of(e, info)
  e.box = box
  e.cell_gen, e.scale_used, e.cell_w, e.cell_h = cl.gen, scale, cl.w, cl.h
  e.scheme = M.dark()
  local mode = mode_of(e, info)
  local extra = ""
  if mode == "t" then extra = ("|%06x"):format(canvas_rgb()) end
  if info.format == 6 then extra = extra .. (e.scheme and "|dark" or "|light") end
  -- an SVG that is drawn again once a font pack it lacked has landed (M._fonts_landed) is another image
  if info.format == 6 and (e.fgen or 0) > 0 then extra = extra .. "|f" .. e.fgen end
  if e.renderer == "kitty" then extra = extra .. "|kitty" end
  -- a spec of the shared writer wants one image per key (M._no_share)
  if M._no_share then extra = extra .. "|key:" .. tostring(e.key) end
  e.dark = e.scheme
  local ih = ih_of(info.hash_text, box, cl, mode, scale, extra)
  local img = R.imgs[ih]
  if not img then img = new_img(ih, box, info, mode, e) end
  attach(e, img)
  return img
end

-- the PNG's size from its header (no library): IHDR holds it at byte 16
local function png_size(b64)
  local head = b64:sub(1, 44)
  local raw
  if head:sub(1, 4) == "\137PNG" then raw = b64:sub(1, 24)
  else
    local ok, d = pcall(vim.base64.decode, head)
    raw = ok and d or ""
  end
  if #raw < 24 or raw:sub(1, 8) ~= "\137PNG\r\n\26\n" then return nil end
  local function be32(s, i) local a, b, c, d = s:byte(i, i + 3); return ((a * 256 + b) * 256 + c) * 256 + d end
  local w, h = be32(raw, 17), be32(raw, 21)
  if w < 1 or h < 1 then return nil end
  return w, h
end

local function fail_entry(e, why)
  e.failed = why
  local img = R.imgs[e.ih]
  if img and not img.dead then img.state = img.state == "up" and img.state or "failed" end
end

-- ── without the library (D15): PNG only, boxed from its header ──
local MISSING = "[%s image: needs libjupynvim, see :checkhealth jupynvim]"

-- the entry shows nothing: what it showed before goes
local function show_nothing(e)
  if e.img then unref(e.img, e.key); e.img = nil end
  if e.shown then unref(e.shown, e.key); e.shown = nil end
  e.ih, e.box = nil, nil
  placements[e.key] = nil
end

-- the one row that says what is needed, in place of the image
local function show_missing(e, mime)
  local box = { disp_w = 1, disp_h = 1, cols = 1, rows = 1 }
  local ih = ("off|%s|%d|%s"):format(tostring(quick_hash(tostring(e.src))), #tostring(e.src), tostring(mime))
  local img = R.imgs[ih] or new_img(ih, box, { format = 0, hash_text = "off" }, "g", e)
  img.state, img.missing = "failed", true
  img.missing_text = MISSING:format((tostring(mime or "image")):gsub("^image/", ""))
  e.box = box
  attach(e, img)
end

local function entry_off(e)
  local mime = e.mime
  -- text mode draws through the library only: every type, a PNG too, is the
  -- row (and nothing goes to a terminal that may have no graphics at all)
  if e.renderer == "text" then return show_missing(e, mime) end
  local b64
  local text = M.text_of(e.src)
  if text and mime ~= "image/svg+xml" then b64 = M.clean_b64(M.b64_of(text)) end
  -- Image data goes into a Kitty APC as it is: a byte outside the base64
  -- alphabet (an ESC above all) could end the APC early and hand what follows
  -- to the terminal, so such a value is refused before anything else is done
  -- with it, whatever type it claims to be.
  if b64 and b64 ~= "" and not M._b64_ok(b64) then
    log.warn(("image %s: its data is not base64 and is not shown"):format(tostring(e.key)))
    e.refused = true
    show_nothing(e)
    return
  end
  e.refused = nil
  local w, h
  if b64 and b64 ~= "" and (mime == nil or mime == "image/png") then w, h = png_size(b64) end
  if not w then
    -- not a PNG (or not an image this fallback can read): one row says why
    return show_missing(e, mime)
  end
  local info = { w = w, h = h, format = 1, hash_text = ("%08x%s"):format(#b64, tostring(quick_hash(b64))), frames = 1 }
  local img = settle(e, info)
  img.b64 = img.b64 or b64
end

-- ── PROBE and the box ──

local function probe_entry(e)
  local mode = lib_mode()
  if mode == "off" then return entry_off(e) end
  if mode == "wait" then
    e.waiting = true
    when_library_ready()
    return
  end
  if scale_pending() then
    e.waiting = true
    SC.ask_once()
    return
  end
  local J = Job()
  local enc = e.enc
  local mime = e.mime_code == 0 and nil or ({ [1] = "image/png", [2] = "image/jpeg", [3] = "image/gif", [4] = "image/webp",
    [5] = "image/bmp", [6] = "image/svg+xml" })[e.mime_code]
  local src = e.src
  -- An answer given in the request itself goes back to its caller with the box (M.request returns it, and the
  -- render that asked draws the rows at once): only one that comes later, from a worker, draws the cell again. A
  -- refresh for each image of an open was one more render of the whole notebook before its first paint.
  local later = false
  local function got(info, err)
    if R.entries[e.key] ~= e or e.src ~= src then return end
    e.probing = nil
    if info then
      -- (a header that cannot be given a box fails the entry like one that
      -- cannot be read: nothing raises out of here, and nothing is left half made)
      local ok, why = xpcall(settle, debug.traceback, e, info)
      if not ok then info, err = nil, why end
    end
    if not info then
      e.failed = err or "the image cannot be read"
      e.info = nil
      log.warn(("image %s: %s"):format(tostring(e.key), tostring(e.failed)))
      -- the key stands for this data now: what it showed before goes
      if e.img then unref(e.img, e.key); e.img = nil end
      if e.shown then unref(e.shown, e.key); e.shown = nil end
      e.ih, e.box = nil, nil
      placements[e.key] = nil
      if later then schedule_refresh(e) end
      M._flush_after(e)
      return
    end
    e.failed = nil
    if later then schedule_refresh(e) end
    M._flush_after(e)
    M._sync_soon()
  end
  R.stat.probes = R.stat.probes + 1
  local info, err = J.probe(src, enc, mime)
  if info and info.need_async then
    e.probing = true
    later = true
    local id = J.probe_async(src, enc, mime, got)
    if not id then got(nil, "no worker to read the image") end
    return
  end
  got(info, err)
end

-- ── request ──

local ENC_OF = { raw = "raw", base64 = "base64" }
local MIME_CODE = { ["image/png"] = 1, ["image/jpeg"] = 2, ["image/gif"] = 3, ["image/webp"] = 4, ["image/bmp"] = 5,
                    ["image/svg+xml"] = 6 }

local function renderer_now()
  local r = conf().image_renderer
  if r == "chafa" then r = "text" end
  r = r or "placeholder"
  -- A terminal that does not speak the Kitty graphics protocol (mosh, a plain xterm, a terminal we do not know)
  -- gets the half blocks of the text mode, chosen for it: an image there would be a row of garbage or nothing.
  if r ~= "text" and not M.supported() then return "text" end
  return r
end
M.renderer = renderer_now

local function same_meta(e, meta)
  local w = type(meta) == "table" and tonumber(meta.width) or nil
  local h = type(meta) == "table" and tonumber(meta.height) or nil
  return e.meta_w == w and e.meta_h == h, w, h
end

function M.request(key, src, opts)
  opts = opts or {}
  R.tmux_start()
  -- (an entry asked for is shown: a hidden output's mark goes when the output shows again, M.hide)
  if R.entries[key] then R.entries[key].hidden = nil end
  -- the box the image will have, from a stand-in, until its own header is read
  local hint = opts.hint
  if type(src) == "table" then
    if type(src.jnv_ref) == "table" then
      -- a stand-in: its bytes are in it (a small image), or come when it nears a window
      if type(src.inline) ~= "string" then return M._request_lazy(key, src, opts) end
      hint, src = src, src.inline
    else
      src = M.text_of(src)
    end
  end
  if type(src) ~= "string" or src == "" then
    M.release(key)
    return nil
  end
  local cl = M.cell_px()
  local scale = M.device_scale()
  local scheme = M.dark()
  local c = conf()
  local cap_r, cap_c = tonumber(c.image_rows), tonumber(c.image_cols)
  local rd = opts.renderer or renderer_now()
  local e = R.entries[key]
  local meta_same, mw, mh = same_meta(e or {}, opts.meta)
  if e and e.src == src and e.max_cols == opts.max_cols and e.cell_gen == cl.gen and e.scale_used == scale
     and e.scheme == scheme and e.cap_r == cap_r and e.cap_c == cap_c and e.renderer == rd
     and meta_same and not e.waiting and e.mime == opts.mime and e.enc_name == opts.enc then
    if opts.view then e.view, e.group, e.cell = opts.view, opts.group, opts.cell end
    if opts.refresh then e.refresh = opts.refresh end
    return e.box
  end
  if not e then
    e = { key = key }
    R.entries[key] = e
  end
  if e.lazy ~= nil then
    -- a stand-in's entry is given the bytes themselves (a run replaced the
    -- output): nothing is fetched for it any more
    e.lazy, e.failed = nil, nil
    R.fetch_drop(key)
  end
  local same_src = e.src == src and e.mime == opts.mime and e.enc_name == opts.enc
  e.src, e.mime, e.enc_name = src, opts.mime, opts.enc
  e.enc = ENC_OF[opts.enc] or "auto"
  if e.mime == "image/svg+xml" and not opts.enc then e.enc = "raw" end
  e.mime_code = MIME_CODE[opts.mime] or 0
  e.meta, e.meta_w, e.meta_h = opts.meta, mw, mh
  e.max_cols, e.cap_r, e.cap_c, e.renderer = opts.max_cols, cap_r, cap_c, rd
  e.view, e.refresh = opts.view or e.view, opts.refresh or e.refresh
  if opts.view then e.group, e.cell = opts.group, opts.cell end
  e.opts = opts
  e.waiting = nil
  e.cell_gen, e.scale_used, e.scheme, e.cell_w, e.cell_h = cl.gen, scale, scheme, cl.w, cl.h
  if same_src and e.info and e.info.hash_text and not e.probing then
    -- only the size changed: the header is known (an automatic scale still
    -- to come is waited for: what shows stays until it is known)
    if scale_pending() then
      e.waiting = true
      SC.ask_once()
      return e.box
    end
    settle(e, e.info)
    return e.box
  end
  e.info = nil
  probe_entry(e)
  -- (until its header is read, a stand-in's box: the rows the image will have)
  if e.box == nil and hint and not e.failed and not e.refused then R.hint_box(e, hint) end
  return e.box
end

-- ── stand-ins (D32) ──
-- A stand-in is an entry with a box and no bytes (e.lazy, the stand-in): its
-- box from the stand-in's width and height through M.fit, with the cell and
-- scale known now or remembered (cell_px, device_scale), so the first render
-- lays the notebook out as it stays. It never waits for the library or the
-- scale, holds no image of the registry, shows the blank rows of its box, and
-- costs nothing more until it nears a window: sync_view asks image_fetch.lua
-- for its bytes then, and _lazy_landed probes and prepares it with its rows kept.
-- (Functions of R and M: the module's main chunk has no room for another local.)

R.none = {}

-- the module that fetches, only once something is fetched
function R.fetch_drop(key)
  local F = package.loaded["jupynvim.notebook.image_fetch"]
  if F then F.drop(key) end
end
function R.fetcher() return require("jupynvim.notebook.image_fetch") end

-- an entry's box from a stand-in's width and height (nil when it gives none),
-- with the cell and scale given or known now
function R.box_of(e, sw, sh, cl, scale)
  local w, h = tonumber(sw), tonumber(sh)
  if not (w and h and w > 0 and h > 0) then return nil end
  if not cl then return (sizing_of(e, { w = w, h = h })) end
  return M.fit({ w = w, h = h }, e.meta, cl, e.max_cols, scale, { rows = e.cap_r, cols = e.cap_c })
end

-- what the bytes of an image will show as, until its header is read
function R.hint_box(e, hint)
  local box = R.box_of(e, hint.w, hint.h)
  if box then e.box, e.early = box, true end
end

-- The blank rows of a box, made once for each height, lead and highlight:
-- the rows of every stand-in of a notebook are a few shared tables.
R.blank = {}
R.blank_n = 0
function R.blank_rows(box, lead, hl)
  local k = box.rows .. "\31" .. lead .. "\31" .. (hl or "")
  local rows = R.blank[k]
  if rows then return rows end
  if R.blank_n >= 256 then R.blank, R.blank_n = {}, 0 end
  rows = blank_rows(box, lead, hl)
  R.blank[k] = rows
  R.blank_n = R.blank_n + 1
  return rows
end

function M._request_lazy(key, src, opts)
  local cl = M.cell_px()
  local scale = M.device_scale()
  local c = conf()
  local cap_r, cap_c = tonumber(c.image_rows), tonumber(c.image_cols)
  local rd = opts.renderer or renderer_now()
  local e = R.entries[key]
  local meta_same, mw, mh = same_meta(e or R.none, opts.meta)
  if e and e.lazy == src and e.max_cols == opts.max_cols and e.cell_w == cl.w and e.cell_h == cl.h
     and e.scale_used == scale and e.cap_r == cap_r and e.cap_c == cap_c and e.renderer == rd and meta_same
     and e.mime == opts.mime and e.enc_name == opts.enc then
    if opts.view then e.view, e.group, e.cell = opts.view, opts.group, opts.cell end
    if opts.refresh then e.refresh = opts.refresh end
    if opts.fetch then e.fetch = opts.fetch end
    return e.box
  end
  if not e then
    e = { key = key }
    R.entries[key] = e
  elseif e.lazy ~= src then
    -- another stand-in, or a stand-in in place of an image: what it showed goes
    if e.img then unref(e.img, key); e.img = nil end
    if e.shown then unref(e.shown, key); e.shown = nil end
    placements[key] = nil
    e.ih, e.failed, e.refused, e.probing, e.early = nil, nil, nil, nil, nil
    R.fetch_drop(key)
  end
  e.src, e.lazy, e.mime, e.enc_name = src, src, opts.mime, opts.enc
  e.enc = ENC_OF[opts.enc] or "auto"
  if e.mime == "image/svg+xml" and not opts.enc then e.enc = "raw" end
  e.mime_code = MIME_CODE[opts.mime] or 0
  e.meta, e.meta_w, e.meta_h = opts.meta, mw, mh
  e.max_cols, e.cap_r, e.cap_c, e.renderer = opts.max_cols, cap_r, cap_c, rd
  e.view, e.refresh = opts.view or e.view, opts.refresh or e.refresh
  if opts.view then e.group, e.cell = opts.group, opts.cell end
  e.fetch = opts.fetch or e.fetch
  e.opts = opts
  e.waiting = nil
  e.cell_gen, e.scale_used, e.cell_w, e.cell_h = cl.gen, scale, cl.w, cl.h
  e.info = { format = tonumber(src.format) or 0, w = tonumber(src.w), h = tonumber(src.h), frames = 1, animated = false,
             lazy = true }
  if e.failed then return nil end   -- (its fetch found nothing: as an image that cannot be read)
  local lm = lib_mode()
  if lm == "off" and (rd == "text" or e.mime ~= "image/png") then
    -- without the library (D15) only a PNG is shown, boxed from its header:
    -- any other type is the one row that says what is needed, from the start
    show_missing(e, e.mime)
    return e.box
  end
  -- (the library and the scale are asked for now, so what is near the window is drawn at once when its bytes come)
  if lm == "wait" then when_library_ready() end
  e.box = R.box_of(e, src.w, src.h, cl, scale)
  return e.box
end

-- The bytes of the stand-in `standin` came (image_fetch.lua): they are the
-- entry's source now, and it is probed and prepared as any image is, its rows
-- kept until then. A box that differs from the stand-in's asks one refresh of
-- its cell. False when the key no longer stands for that stand-in.
function M._lazy_landed(key, bytes, standin)
  local e = R.entries[key]
  if not e or e.lazy == nil or e.failed or (standin ~= nil and e.lazy ~= standin) then return false end
  if type(bytes) ~= "string" or bytes == "" then return M._lazy_failed(key, nil, standin) end
  local old = e.box
  e.lazy = nil
  e.src, e.info = bytes, nil
  -- (the img show_missing made for a stand-in without the library is not kept: the bytes decide now)
  if e.img then unref(e.img, key); e.img = nil end
  e.early = old ~= nil
  probe_entry(e)
  if e.failed then
    schedule_refresh(e)
  elseif e.box == nil then
    e.box = old
  elseif old and (e.box.rows ~= old.rows or e.box.cols ~= old.cols) then
    schedule_refresh(e)
  end
  -- (the bytes came outside a render, whose sync_view would prepare what it
  -- asked for: one is asked here, the probe of the library asks its own)
  M._sync_soon()
  return true
end

-- The fetch of the stand-in `standin` found nothing (the member is gone from
-- the backend's model, or the request failed): the entry fails as an image
-- that cannot be read does, and its rows go.
function M._lazy_failed(key, why, standin)
  local e = R.entries[key]
  if not e or e.lazy == nil or e.failed or (standin ~= nil and e.lazy ~= standin) then return false end
  e.failed = why or "the image cannot be read"
  e.early = nil
  log.warn(("image %s: %s"):format(tostring(e.key), tostring(e.failed)))
  if e.img then unref(e.img, key); e.img = nil end
  e.ih, e.box = nil, nil
  placements[key] = nil
  schedule_refresh(e)
  return true
end

function M.release(key)
  local e = R.entries[key]
  if not e then return end
  if e.lazy ~= nil then R.fetch_drop(key) end
  R.entries[key] = nil
  if e.img then unref(e.img, key) end
  if e.shown then unref(e.shown, key) end
  if placements[key] and placements[key].dead then placements[key] = nil end
end

-- every output of an owner (a cell in one buffer) except those in `keep`
function M.release_owner(owner, keep)
  return M.clear_outputs_for_cell(owner, keep)
end

-- the images of one notebook buffer (its wipe), the rest stay
function M.release_buffer(buf, extra_keys)
  local prefix = tostring(buf) .. "\31"
  local keys = {}
  -- (the keys of a notebook's markdown images hold only the cell id: the caller names them)
  for _, k in ipairs(extra_keys or {}) do keys[#keys + 1] = k end
  for key in pairs(R.entries) do
    if key:sub(1, #prefix) == prefix then keys[#keys + 1] = key end
  end
  for key in pairs(key_owner) do
    if type(key) == "string" and key:sub(1, #prefix) == prefix then keys[#keys + 1] = key end
  end
  local done = {}
  for _, key in ipairs(keys) do
    if not done[key] then
      done[key] = true
      M.clear_for_cell(key)
      M._forget_output_key(key)
    end
  end
  local n = 0
  for _ in pairs(done) do n = n + 1 end
  return n
end

-- ── the rows an entry shows ──

-- The virt_lines rows of an entry: one list of chunks per row, `lead` first.
-- Blank while the image is not in the terminal (or is not shown), the
-- placeholder cells once it is; the one-row message when the library is
-- missing for this kind of image. nil when the entry has no box (yet).
function M.rows(key, lead, blank_hl)
  local e = R.entries[key]
  if not e then return nil end
  lead = lead or ""
  local img = e.img
  if not img or img.dead or not e.box then
    -- a stand-in, or an image laid out from one that is being read or waits:
    -- the blank rows of the box it will have
    if e.box and (e.lazy ~= nil or e.early) and not (img and not img.dead) then return R.blank_rows(e.box, lead, blank_hl) end
    return nil
  end
  if img.missing then
    return { { { lead, blank_hl }, { img.missing_text, "Comment" } } }
  end
  if img.state ~= "up" and e.shown and not e.shown.dead and e.shown.state == "up"
     and e.shown.box.cols == img.box.cols and e.shown.box.rows == img.box.rows then
    img = e.shown
  end
  if img.text and img.text_rows and (img.state == "up" or img.tx_redo) then
    local cache = img.rowcache
    if not cache then cache = {}; img.rowcache = cache end
    local rows = cache[lead]
    if not rows then
      rows = {}
      for r, chunks in ipairs(img.text_rows) do
        local row = { { lead } }
        for _, ch in ipairs(chunks) do row[#row + 1] = ch end
        rows[r] = row
      end
      cache[lead] = rows
    end
    return rows
  end
  if img.state == "up" and img.renderer == "placeholder" and img.image_id then
    return ph_rows(img, lead)
  end
  return blank_rows(e.box, lead, blank_hl)
end

-- the image id of a key once its image is in the terminal
function M.image_id_of(key)
  local e = R.entries[key]
  local img = e and e.img
  if img and img.state == "up" then return img.image_id end
  return nil
end

function M.box(key)
  local e = R.entries[key]
  return e and e.box or nil
end

function M.image_state(key)
  local e = R.entries[key]
  local img = e and e.img
  return img and img.state or nil
end

-- ── uploading ──

local function class_rank(c) return c == "visible" and 3 or (c == "near" and 2 or 1) end

-- Groups of entries whose owner can tell which of them may be near a window without asking each (render.lua: the
-- cells of the notebooks in view). An entry asked for with a view, opts.group and opts.cell is asked its view in a
-- sync_view only when the finder of its group names its cell; every other entry of the group is far, unasked, so a
-- sync_view costs what is near the windows, not the whole notebook. finder() returns { [cell] = true } with every
-- cell whose rows could show or be near (more is fine: those are asked), or nil when it cannot tell, and then every
-- entry of the group is asked.
-- (R.view_groups: name -> finder)
R.view_groups = {}
function M.set_view_group(name, finder) R.view_groups[name] = finder end

-- The images of an output the user hid (<leader>nO; render.lua place_images names their keys): each entry is marked
-- hidden and its view is far, asked of nobody, until the entry is asked for again (M.request, when the output shows).
-- The image stays in the terminal under its id, as any far image does: no row shows it, an animation of it stops
-- (A.sync runs only what is in view), the memory budget evicts it among the far ones, and the output shown again draws
-- it by its placeholders with nothing sent, or prepares it again when it was evicted meanwhile.
function M.hide(keys)
  local changed = false
  for _, key in ipairs(keys or {}) do
    local e = R.entries[key]
    if e and not e.hidden then e.hidden, changed = true, true end
  end
  if changed then M._sync_soon() end
end

local function view_of(e)
  if e.hidden then return "far" end
  if not e.view then
    local vp = visible_probe[e.key]
    if vp then
      local ok, v = pcall(vp)
      if not ok or v ~= false then return "visible" end
      return "far"
    end
    return "visible"
  end
  -- (a view may say how far from the window the image is, in lines)
  local ok, v, dist = pcall(e.view)
  if not ok then return "visible" end
  if v == true then return "visible" end
  if v == false then return "far" end
  return v or "visible", tonumber(dist)
end

local function img_class(img)
  local best = "far"
  for key in pairs(img.refs) do
    local e = R.entries[key]
    if e then
      local v = view_of(e)
      if class_rank(v) > class_rank(best) then best = v end
      if best == "visible" then break end
    end
  end
  return best
end

-- The first of an image's keys (as text): what settles an order between
-- images that are equal in everything else, so that no outcome depends on the
-- order a table is walked in or the order workers finish in.
local function img_key(img)
  local best
  for key in pairs(img.refs) do
    local k = tostring(key)
    if not best or k < best then best = k end
  end
  return best or tostring(img.ih)
end

-- The distance of an image the last sync_view found far without asking its views (a group's finder left its
-- cells out): asked now, when an order of images out of view needs it (eviction, which is rare), not at each scroll.
function M._settle_dist(img)
  if not img.dist_due then return end
  img.dist_due = nil
  if img.cls ~= "far" then return end
  local best
  for key in pairs(img.refs) do
    local e = R.entries[key]
    if e and e.img == img then
      local c, d = view_of(e)
      if c == "far" and d and (not best or d < best) then best = d end
    end
  end
  img.dist = best
end

-- Which of two images out of view goes first when room is made: one far from
-- the window before one near it, then the one unseen for longest, then the
-- one farther from the window (an unknown distance counts as farthest), then
-- by key. a and b are { img, class }.
local function goes_first(a, b)
  if a[2] ~= b[2] then return class_rank(a[2]) < class_rank(b[2]) end
  local ta, tb = a[1].last_near or 0, b[1].last_near or 0
  if ta ~= tb then return ta < tb end
  local da, db = a[1].dist or math.huge, b[1].dist or math.huge
  if da ~= db then return da > db end
  return img_key(a[1]) < img_key(b[1])
end

-- Which of two images near the window is prepared first: the nearer one (an
-- unknown distance counts as farthest), then by key.
local function comes_first(a, b)
  local da, db = a.dist or math.huge, b.dist or math.huge
  if da ~= db then return da < db end
  return img_key(a) < img_key(b)
end

-- Evict until the terminal holds at most `limit` bytes: images far from the
-- window first, then those near it, the one not seen for longest first,
-- never one in view.
local function evict_to(limit, classes)
  if R.used <= limit then return 0 end
  local victims = {}
  for _, img in pairs(R.imgs) do
    -- (a picture of text mode is rows of text: the terminal holds nothing of
    -- it, so taking it away makes no room there)
    if img.state == "up" and not img.dead and not img.text_rows then
      local c = classes and classes[img] or img.cls or img_class(img)
      if c ~= "visible" then victims[#victims + 1] = { img, c } end
    end
  end
  for _, v in ipairs(victims) do M._settle_dist(v[1]) end
  table.sort(victims, goes_first)
  local n = 0
  for _, v in ipairs(victims) do
    if R.used <= limit then break end
    local img = v[1]
    R.up.cut_for(img)
    delete_from_terminal(img)
    stop_timer(img)
    A.down(img)
    note_used(img, -(img.bytes or 0))
    img.state, img.uploaded = "sized", nil
    R.stat.evictions = R.stat.evictions + 1
    n = n + 1
    -- its rows go blank until it is prepared again
    for key in pairs(img.refs) do
      local e = R.entries[key]
      if e then schedule_refresh(e) end
    end
  end
  return n
end

-- The highlight groups of text mode are a pool (image_job.lua). A picture
-- that lands with too little of it free takes slots from pictures further
-- from the window than itself: one in view from those far and those near, one
-- near the window from those far only, in the order goes_first gives; never
-- from one in view. A picture that gave its slots up shows blank rows until
-- it is near the window again and prepared. Returns how many gave theirs up.
local function evict_text(res, lander)
  local J = Job()
  local rank = class_rank(lander.cls or img_class(lander))
  local victims = {}
  for _, img in pairs(R.imgs) do
    -- (the lander is never among them: no picture is further from the window
    -- than itself; a destroyed picture holds nothing)
    if img.tx_hold then
      local c = img.cls or img_class(img)
      if class_rank(c) < rank then victims[#victims + 1] = { img, c } end
    end
  end
  for _, v in ipairs(victims) do M._settle_dist(v[1]) end
  table.sort(victims, goes_first)
  local n = 0
  for _, v in ipairs(victims) do
    -- (asked again each time: a pair the picture shared with one that went is no longer held)
    if J.text_need(res) <= J.text_room() then break end
    local img = v[1]
    drop_text(img)
    img.text_rows, img.rowcache = nil, nil
    img.state, img.uploaded = "sized", nil
    R.stat.evictions = R.stat.evictions + 1
    n = n + 1
    refresh_entries_of(img)
  end
  return n
end

local function entry_of(img)
  for key in pairs(img.refs) do
    local e = R.entries[key]
    if e and e.img == img then return e end
  end
  for key in pairs(img.refs) do
    local e = R.entries[key]
    if e then return e end
  end
end

local function img_ready(img, res_bytes)
  img.state = "up"
  img.uploaded = true
  -- (when it finished: a pane that tmux turns out to have hidden for the last second lost it, M._tmux_state)
  img.up_at = M._now_ms()
  img.bytes = res_bytes or img.bytes or 0
  note_used(img, img.bytes)
  -- What lands may take the terminal over its budget (an animation holds as many images as it has distinct
  -- frames, more than its estimate when the file held more than the header said): the ones out of view go,
  -- now, not at the next scroll. An animation may take the storage less the margin (A.cap), so that is the
  -- limit for one.
  local limit = M.budget()
  if img.anim then limit = math.max(limit, M.storage() - A.margin) end
  if R.used > limit then evict_to(limit) end
  img.placed_gen = M._place_gen
  -- (last_near stays the last look that found it in view or near it: set at
  -- landing it made the image freed first depend on which worker finished first)
  for key in pairs(img.refs) do
    local e = R.entries[key]
    if e then
      if e.shown and e.shown ~= img then unref(e.shown, key); e.shown = nil end
      schedule_refresh(e, true)
    end
  end
  -- a direct placement asked for while the image was not in the terminal yet
  local pp = img.pending_place
  if pp and img.renderer == "kitty" then
    img.pending_place = nil
    kitty_call_sync("kitty_place", { image_id = img.image_id, placement_id = img.image_id, cols = pp.cols, rows = pp.rows,
      screen_row = pp.screen_row, screen_col = pp.screen_col })
  end
  -- an animation whose clock stopped while the image was out of the terminal plays on
  if img.frames and #img.frames > 1 and not img.timer and not M._anim_paused then
    local key = next(img.keys)
    if key then start_animation(img, key) end
  end
  -- the callbacks of the old entry points
  local cbs = img.callbacks
  if cbs then
    img.callbacks = nil
    for _, cb in ipairs(cbs) do pcall(cb, img.image_id) end
  end
end

-- why an image fails when its placeholder cells can get no group of their own
local NO_GROUP = "no highlight group is left for its placeholder cells (Neovim's table of groups is full)"

local function img_failed(img, why)
  img.state = "failed"
  img.job = nil
  -- (an animation that failed holds no group and no frame ids but its first)
  if img.anim then A.give(img); img.anim = nil end
  if img.image_ids then A.free_extra(img) end
  log.warn(("image %s: %s"):format(tostring(img.ih), tostring(why)))
  local cbs = img.callbacks
  img.callbacks = nil
  for _, cb in ipairs(cbs or {}) do pcall(cb, nil) end
  refresh_entries_of(img)
end

-- A step of an image's way to the screen that raises fails that image: it
-- never stays queued with nothing running for it. What the library made for
-- it goes, and what the terminal may hold of it by then (a delete of an id
-- the terminal does not know does nothing); its rows stay blank and the log
-- says why.
local function guarded(img, f, ...)
  local ok, err = xpcall(f, debug.traceback, ...)
  if ok then return true end
  if not img.dead and img.state == "queued" then
    unlink_img_names(img)
    pcall(delete_from_terminal, img)
    img_failed(img, err)
  else
    log.warn(("image %s: %s"):format(tostring(img.ih), tostring(err)))
  end
  return false
end

-- ═════════════════════════════════════════════════════════════════════════
-- Animations (D12, D13): a GIF, an APNG or an animated WebP.
--
-- Swap mode: every distinct frame is uploaded once as an image of its own
-- (equal pictures share one, the library says which), each with its virtual
-- placement. The animation's cells carry ONE highlight group, JupynvimAnim_<n>,
-- whose foreground is the id of the frame shown; showing another frame is one
-- nvim_set_hl and nothing else: no bytes to the terminal, no extmark, no render.
-- The frame shown is the clock's (clock above: the delays since the time the
-- animation landed, 10 ms or less played at 100 ms, loops honoured). A timer
-- runs only while the animation is in view and writes are not held (sync_view
-- starts and stops it); out of view the clock runs on and nothing else does.
-- Neovim 0.12 paces the ticks: a tick that changed the colour sends a status
-- request (DSR) and the next tick waits for its answer, so a terminal that
-- reads slowly is not given more redraws than it has read. The names are a
-- pool, one for each animation up at once, taken from the pool when an
-- animation lands and given back when it goes; made through
-- Job.new_name(name, "anim"), defined again after :hi clear only while in
-- use (M._groups_again).
--
-- The cap of what an animation may hold is the terminal's storage S, less what
-- the other images in view hold, less 16 MiB; the images out of view go to
-- make room (sync_view, img_ready). Past the cap, or with the kitty renderer
-- (cells that are no placeholder to recolour), or with M._anim_mode =
-- "replace", the replace mode of the stream window plays it: one image the
-- frames are sent to one at a time (send_frame). On 0.12 the end of an upload
-- asks the terminal whether it still holds frame one (A.fence): if it
-- evicted before the end, the storage is smaller than S said.
-- ═════════════════════════════════════════════════════════════════════════
A.margin = 16 * 1024 * 1024
A.names = { n = 0, free = {}, live = {} }   -- the pool of group names: made, free, in use
M._swap_ticks, M._swaps_offscreen, M._swaps_held = 0, 0, 0
M._anim_mode = nil                           -- "replace" plays every animation in replace mode

-- for the tests: the pool of group names (made, free, in use)
function M._anim_pool()
  local live = 0
  for _ in pairs(A.names.live) do live = live + 1 end
  return { made = A.names.n, free = #A.names.free, live = live }
end

-- the colour of an image id (never black: the terminal reads that as the default colour)
local function fg_of(id)
  local r = bit.band(bit.rshift(id, 16), 0xff)
  local g = bit.band(bit.rshift(id, 8), 0xff)
  local b = bit.band(id, 0xff)
  if r == 0 and g == 0 and b == 0 then b = 1 end
  return string.format("#%02x%02x%02x", r, g, b)
end
function A.attrs(a, idx)
  local at = a.attrs[idx]
  if not at then
    at = { fg = fg_of(a.ids[idx]) }
    a.attrs[idx] = at
  end
  return at
end

-- A group for the cells of the animation, colour of the frame shown. false when Neovim gives no name and the
-- text pool has no slot free (the caller fails the image).
function A.take(img)
  local a, P = img.anim, A.names
  local name, hold = table.remove(P.free), nil
  local J = Job()
  if not name then
    local cand = "JupynvimAnim_" .. (P.n + 1)
    if J.new_name(cand, "anim") then
      P.n = P.n + 1
      name = cand
    else
      name, hold = J.spare_group(A.attrs(a, a.shown))
      if not name then return false end
    end
  end
  if not pcall(vim.api.nvim_set_hl, 0, name, A.attrs(a, a.shown)) then
    if hold then pcall(J.text_release, hold) else P.free[#P.free + 1] = name end
    return false
  end
  P.live[name] = img
  a.group, a.hold = name, hold
  return true
end

-- The group goes back to the pool with its animation (a slot of the text pool goes back to it).
function A.give(img)
  local a = img.anim
  if not a or not a.group then return end
  A.names.live[a.group] = nil
  if a.hold then pcall(function() Job().text_release(a.hold) end)
  else A.names.free[#A.names.free + 1] = a.group end
  a.group, a.hold = nil, nil
  img.rowcache = nil
end

-- every group in use is defined again after :hi clear, with the colour of the frame shown
function A.groups_again()
  for name, img in pairs(A.names.live) do
    local a = img.anim
    if a and a.group == name then pcall(vim.api.nvim_set_hl, 0, name, A.attrs(a, a.shown)) end
  end
end

-- The ids of the frames but the first go back to the free list.
function A.free_extra(img)
  local ids = img.image_ids
  img.image_ids = nil
  for _, id in ipairs(ids or {}) do
    if id ~= img.image_id then free_id(id) end
  end
end

-- The image leaves the terminal (the caller deleted its frames): no timer, no group, the extra ids back.
function A.down(img)
  -- (the clock of a replace-mode animation runs on while its image is out of the terminal: the upload that
  -- follows puts frame one back; a swap animation has no frame to put and its timer goes with its group)
  if img.anim then
    stop_timer(img)
    A.give(img)
    img.anim = nil
    img.rowcache = nil
  end
  A.free_extra(img)
end

function A.stop_all()
  for _, img in pairs(R.imgs) do
    if img.anim and img.timer then
      stop_timer(img)
      img.anim.stale = true
    end
  end
end

-- Whether any cell of the animation shows now.
function A.visible(img) return img_class(img) == "visible" end

-- 0.12: the next tick waits while the last one's status request is unanswered (and while any frame or
-- upload of the stream window is: one window serves every writer). Where nothing is paced (0.11 writes
-- beside the UI and a tick writes nothing at all) there is always room.
function A.room()
  if not (lua_encodes() and ui_send_target()) then return true end
  ask_tmux_version()
  if mark_wanted and not M._mark_off then
    in_send = true; send_marker(); in_send = false
  end
  return frame_room(M._frame_window)
end

-- show frame `idx`: one highlight change, then the status request that paces the next tick
function A.show(img, idx)
  local a = img.anim
  if a.ids[idx] ~= a.ids[a.shown] then
    pcall(vim.api.nvim_set_hl, 0, a.group, A.attrs(a, idx))
    if lua_encodes() and ui_send_target() then tty_write(DSR, "pace", { bytes = 1 }) end
  end
  a.shown, a.stale = idx, false
end

-- the timer's turn: show the frame the clock is at, and ask again when the next one starts
function M._anim_tick(img)
  local a = img.anim
  if not a or img.dead or img.state ~= "up" then return stop_timer(img) end
  M._swap_ticks = M._swap_ticks + 1
  if writes_held() or M._anim_paused then
    a.stale = true
    return stop_timer(img)
  end
  if not A.visible(img) then
    -- (sync_view stops the timer when the cells leave the view: a tick that finds them gone is counted)
    M._swaps_offscreen = M._swaps_offscreen + 1
    a.stale = true
    return stop_timer(img)
  end
  local idx, wait = clock(a.n, a.delays, a.t0, a.loops, M._now_ms())
  if idx ~= a.shown then
    if A.room() then
      A.show(img, idx)
    else
      -- the terminal has not read the last tick's redraw: the answer (M._catch_up) shows the clock's frame
      a.stale = true
      M._swaps_held = M._swaps_held + 1
    end
  else
    a.stale = false
  end
  if wait == nil then
    -- the loops are played: it stays on its last frame
    a.done = true
    return stop_timer(img)
  end
  if not img.timer then
    img.timer = vim.uv.new_timer()
    a.fire = a.fire or vim.schedule_wrap(function()
      if img.timer and img.anim == a then M._anim_tick(img) end
    end)
  end
  img.timer:start(math.max(1, math.ceil(wait)), 0, a.fire)
end

function A.start(img)
  local a = img.anim
  if not a or img.timer or a.done or img.dead or img.state ~= "up" or M._anim_paused or writes_held() then return end
  M._anim_tick(img)
end

-- sync_view: the animations in view run, the rest do not
function A.sync()
  for _, img in pairs(R.imgs) do
    if img.anim and not img.dead then
      if img.state == "up" and img.cls == "visible" and not M._anim_paused then
        A.start(img)
      elseif img.timer then
        stop_timer(img)
        img.anim.stale = true
      end
    end
  end
end

-- an answer freed room, a view came back: the animations that skipped a tick show their clock's frame now
function A.catch_up()
  for _, img in pairs(R.imgs) do
    local a = img.anim
    if a and a.stale and not a.done and img.state == "up" and not img.dead and A.visible(img) then
      if img.timer then M._anim_tick(img) else A.start(img) end
    end
  end
end

-- What the terminal may hold of the animation at most, bytes: the storage, less what the other images in view
-- hold (or are about to), less the margin. The others' bytes are what they hold, an upload on its way counts at
-- its estimate.
function A.others(img)
  local b = 0
  for _, o in pairs(R.imgs) do
    if o ~= img and not o.dead and o.mode ~= "t" and (o.state == "up" or o.state == "queued") then
      if (o.cls or img_class(o)) == "visible" then b = b + (o.state == "up" and (o.bytes or 0) or (o.est_bytes or 0)) end
    end
  end
  return b
end
function A.cap(img) return math.max(0, M.storage() - A.others(img) - A.margin) end

-- Does this image play in swap mode (when the cap holds it)?
function A.wanted(img)
  return img.mode == "a" and img.renderer == "placeholder" and M._anim_mode ~= "replace"
    and (img.info and (img.info.frames or 1) or 1) > 1
end

-- A landing animation: the library's answer is a swap one (every distinct frame its own image). Nothing is
-- written here that waits: all the frames are queued as one upload and the animation starts when the last of
-- them was written.
function A.land(img, res, m)
  local ids_ok = {}
  for _, id in ipairs(img.image_ids or { img.image_id }) do ids_ok[id] = true end
  local a = { n = #res.frames, ids = {}, delays = {}, loops = res.loops or 0, attrs = {}, shown = 1 }
  local sends, used, seen = {}, {}, {}
  for k, f in ipairs(res.frames) do
    local head = f.bytes:sub(1, 200)
    local id = tonumber(head:match(",i=(%d+)"))
    if not id or not ids_ok[id] then
      return img_failed(img, "the library's answer for the animation names an image that was not asked for")
    end
    a.ids[k] = id
    a.delays[k] = (f.delay <= 10) and 100 or f.delay
    if not seen[id] then seen[id] = true; used[#used + 1] = id end
    if head:find("a=t,", 1, true) then
      -- a frame that holds a transmit: by an object (shared memory, a file) it goes at once, direct it waits
      -- for room in the terminal's window
      sends[#sends + 1] = { bytes = f.bytes, direct = not head:find(",t=[st],") }
    end
  end
  -- the first frame's image is the animation's (the library takes the ids in order)
  if used[1] ~= img.image_id then
    return img_failed(img, "the library's answer for the animation does not start with its first image")
  end
  -- ids it did not use go back
  local keep = {}
  for _, id in ipairs(used) do keep[id] = true end
  for _, id in ipairs(img.image_ids or {}) do
    if not keep[id] then free_id(id) end
  end
  img.image_ids = used
  img.anim = a
  a.t0 = M._now_ms()
  if not A.take(img) then
    img.anim = nil
    img.image_ids = { img.image_id }
    unlink_img_names(img)
    for _, id in ipairs(used) do if id ~= img.image_id then free_id(id) end end
    return img_failed(img, NO_GROUP)
  end
  local function placed(ok)
    if ok == nil then return end
    if not ok then
      -- held (no terminal shows the editor): back to sized, uploaded when one does
      A.down(img)
      img.image_ids = nil
      unlink_img_names(img)
      img.state = "sized"
      return
    end
    R.stat.uploads = R.stat.uploads + 1
    for _, u in ipairs(sends) do R.stat.terminal_bytes = R.stat.terminal_bytes + #u.bytes end
    img.kind = "swap"
    a.t0 = M._now_ms()          -- (the clock starts when the last frame is up)
    img_ready(img, res.terminal_bytes)
    if img.state == "up" and img.anim == a then
      A.fence(img)
      A.start_visible(img)
    end
  end
  img.uploading = { img = img, list = sends, i = 1, after = placed }
  upload_q[#upload_q + 1] = img.uploading
  M._drain_upload_q()
end

-- the animation plays when its cells show (it is prepared for the view it is in, and the view may have gone by)
function A.start_visible(img)
  if not img.anim then return end
  img.cls = img.cls or img_class(img)
  if A.visible(img) then A.start(img) end
end

-- ── the fence ──
--
-- Neovim 0.12 hands the terminal's answers over. When the last frame of an upload is written, frame one's
-- placement is made again with q=1 (an error is told, an OK is not) and a query follows (a fence, always
-- answered OK). Answers come in order: an ENOENT for frame one before the fence's answer says the terminal
-- evicted it while the frames came in, so it holds less than the storage thought. The storage is then 0.9 of
-- what we believed it held, everything we have in the terminal is counted as gone (the oldest images go first,
-- so frame one's going says every older one did), and what is in view is planned again under the lower cap.
A.fq = { n = 0 }
function A.fence(img)
  if not M._apc_answers or not ui_send_target() or writes_held() then return end
  -- (inside tmux its escapes are wrapped, so the terminal's answers go to the active pane of the window: another pane
  -- focused would read them as typed text. The fence only corrects the storage estimate: skipped then, F10)
  if M._in_tmux and not R.answers_here() then return end
  local a = img.anim
  A.fq.n = A.fq.n % 0xffff + 1
  local qid = 0x4b4e00 + A.fq.n
  A.fq.cur = { img = img, qid = qid, id = img.image_id, t0 = now_ms() }
  -- (each escape alone, wrapped for tmux as every escape of an upload is)
  for _, esc in ipairs({
    ("\27_Ga=p,U=1,i=%d,p=1,c=%d,r=%d,q=1\27\\"):format(img.image_id, img.cols, img.rows),
    ("\27_Ga=q,i=%d,s=1,v=1,f=24,t=d;AAAA\27\\"):format(qid),
  }) do
    if use_wrap() then tty_write(tmux_wrap(esc), "fence", { prewrapped = true }) else tty_write(esc, "fence") end
  end
  M._fences = (M._fences or 0) + 1
end

-- the terminal's answer to one of the fence's escapes; true when it was
function A.fence_answer(qid, status)
  local f = A.fq.cur
  if not f then return false end
  if qid == f.qid then
    A.fq.cur = nil
    return true
  end
  if qid ~= f.id then return false end
  if not status:find("^ENOENT") then return true end
  A.fq.cur = nil
  local img = f.img
  if img.dead or img.state ~= "up" or img.anim == nil then return true end
  M._evicted_early = (M._evicted_early or 0) + 1
  M._storage_learned = math.max(0, math.floor(R.used * 0.9))
  delete_from_terminal(img)
  M._forget_uploads()
  M._sync_soon()
  return true
end

-- Which medium an upload takes now: nil while the terminal's answer is awaited.
-- The backend writing the terminal in local mode, and an editor with no
-- terminal UI at all (headless: nothing could read a shared-memory object or a file), go
-- the direct way; a terminal UI is asked once (probe_medium).
local function medium_name()
  if not lua_encodes() then return "direct" end
  -- Two terminals show the pane (tmux with two clients): what one of them reads from shared memory or a file is gone
  -- for the other, so the picture goes through the stream, which both get (the terminals confirmed that step too).
  if medium and R.tmux_multi and M._in_tmux and medium ~= "direct" then return "direct" end
  if medium then return medium end
  if not terminal_ui() then return "direct" end
  return nil
end

M._medium_name = medium_name

local function bg_for(img)
  if img.mode == "t" then return canvas_rgb() end
  return 0
end

-- Start PREPARE for an image (sized -> queued); false when it cannot start yet.
-- The sync that starts the near pictures sync_view held back (R.near_wait) while one in view was being prepared:
-- asked when the last of those has landed.
function R.near_wake()
  if not R.near_wait then return end
  for img in pairs(R.imgs) do
    if img.state == "queued" and img.job and img.cls == "visible" then return end
  end
  R.near_wait = nil
  M._sync_soon()
end

local function start_prepare(img)
  if img.state ~= "sized" or img.dead then return false end
  local lm = lib_mode()
  if lm == "off" then return M._upload_off(img) end
  if lm ~= "lib" then return false end
  -- (a terminal that attached is asked its display first: drawn once, at its scale)
  if scale_pending() then
    SC.ask_once()
    return false
  end
  local text = img.mode == "t"
  -- (text mode makes no canvas and no upload: it asks the terminal nothing, whatever the medium would be)
  local m = text and "direct" or medium_name()
  if m == nil then
    M.probe_medium()
    return false
  end
  local e = entry_of(img)
  if not e then return false end
  local J = Job()
  local canvas = text and 0 or (img.box.cols * (img.cell_w or M.cell_px().w)) * (img.box.rows * (img.cell_h or M.cell_px().h)) * 4
  img.est_bytes = canvas
  -- ids an earlier try of this image left (its frames, a job cancelled by a reset) go before new ones are taken
  if img.image_ids then A.free_extra(img) end
  -- (a picture of text mode takes an id as bookkeeping, the number its answer and its rows are known by: nothing of
  -- it goes to the terminal)
  img.image_id = img.image_id or alloc_id()
  R.by_id[img.image_id] = img
  if img.renderer == "kitty" then img.placement_id = img.image_id end
  -- An animation asks the library for an image a distinct frame, as many as the cap holds (A.cap); past the cap
  -- the library answers the replace mode, which needs the one image only. Its cells carry the animation's own
  -- group (A.take), so it asks for no group of the image's id.
  local swap_cap_mb, ids = 0, { img.image_id }
  if not text and A.wanted(img) and canvas > 0 then
    local cap = A.cap(img)
    local mb = math.floor(cap / (1024 * 1024))
    local room = math.min(img.info.frames or 1, math.floor(mb * 1024 * 1024 / canvas))
    if room >= 1 then
      swap_cap_mb = mb
      for i = 2, room do
        ids[i] = alloc_id()
        R.by_id[ids[i]] = img
      end
      img.image_ids = ids
      img.est_bytes = room * canvas
    end
  end
  if not text and img.renderer ~= "kitty" and swap_cap_mb == 0 and not ensure_hl(img.image_id) then
    img_failed(img, NO_GROUP)
    return false
  end
  local flags = J.FLAG_VIRTUAL
  if use_wrap() then flags = flags + J.FLAG_WRAP end
  if img.svg and img.dark then flags = flags + J.FLAG_DARK end
  -- an SVG with text: the faces an earlier session fetched are the library's before it draws (idempotent)
  if img.svg then pcall(function() require("jupynvim.notebook.image_fonts").init() end) end
  -- the terminal reads files as well as shared memory: a canvas that cannot go by shared memory goes by file
  -- before it goes direct (text mode makes no canvas)
  if m == "shm" and M._file_ok and not text then flags = flags + J.FLAG_FILE_OK end
  -- text mode: the block characters of the cells, when a cell may get no group (the fixed set is
  -- full) or an earlier answer for this picture found one that did. No session reaches the second
  -- without the first today (the set stays full once a name is refused, and only the tests reset
  -- it); it keeps the second ask of a picture flagged should the set ever be emptied in between
  if text and (img.blocks or J.blocks_wanted()) then flags = flags + J.FLAG_BLOCKS end
  local cl = M.cell_px()
  local req = {
    enc = img.enc or "auto", mime = img.mime or 0,
    mode = text and "text" or (img.mode == "a" and "animate" or "static"),
    medium = m, flags = flags,
    cols = img.box.cols, rows = img.box.rows, cell_w = img.cell_w or cl.w, cell_h = img.cell_h or cl.h,
    disp_w = img.box.disp_w, disp_h = img.box.disp_h, bg_rgb = bg_for(img), swap_cap_mb = swap_cap_mb,
    ids = ids,
  }
  img.cell_w, img.cell_h = req.cell_w, req.cell_h
  img.queued_at = now_ms()
  img.state = "queued"
  R.stat.prepares = R.stat.prepares + 1
  local function landed(res, err)
    img.job = nil
    if img.dead or img.state ~= "queued" then
      -- Released while it ran: what it made goes at once. A cancel that
      -- reaches the job while it waits or runs has the library remove what it
      -- made; one that comes after the job is done (its answer waiting to be
      -- handed over) finds no job, and the answer arrives here with the names
      -- of objects nothing else would remove.
      if res and res.names then drop_names(res.names) end
      return
    end
    if not res then
      -- a source the library cannot draw
      return img_failed(img, err or "the image could not be prepared")
    end
    -- (when taking it in fails, the objects its answer names go with it)
    if not guarded(img, M._on_prepared, img, res, m) and res.names then drop_names(res.names) end
  end
  local id, why = J.prepare(img.src, req, function(res, err)
    landed(res, err)
    R.near_wake()
  end, { priority = img.cls == "visible" and "visible" or "normal" })
  if not id then
    img.state = "sized"
    log.warn("image PREPARE did not start: " .. tostring(why))
    return false
  end
  img.job = id
  return true
end

-- ── what an SVG's drawing learned (D17, D24) ──

-- An engine for the SVGs the library's own layout does not draw as a browser does (the HTML of a foreignObject
-- with a table, a picture or a float in it): fn(svg, w, h, cb) draws `svg` at w x h pixels and calls cb(png), the
-- bytes of a PNG, or cb(nil) when it cannot. The library's drawing stands where there is none, or where it has
-- nothing to give. (A web engine of its own registers here.)
M._svg_renderer = nil
function M.set_svg_renderer(fn)
  assert(fn == nil or type(fn) == "function", "set_svg_renderer wants a function or nil")
  M._svg_renderer = fn
end

-- how long the engine has to answer before the library's drawing stands
M._ENGINE_WAIT_MS = 20000

-- The answer of an SVG: the font packs its characters need are fetched (image_fonts.lua), and when its HTML held
-- what the layout does not model, the registered engine draws the picture instead. True: the answer waits for the
-- engine, and is landed or replaced by what it gives.
function M._note_svg(img, res, m)
  if res.missing then
    pcall(function() require("jupynvim.notebook.image_fonts").want(res.missing) end)
  end
  local fn = M._svg_renderer
  if not (res.beyond and fn and img.svg and not img.engine_done) then return false end
  img.engine_done = true
  local src = text_of(img.src)
  if not src then return false end
  if img.enc == "base64" then
    local ok, raw = pcall(vim.base64.decode, src)
    if not ok then return false end
    src = raw
  end
  local done = false
  local timer = vim.uv.new_timer()
  local function finish(png)
    if done then return end
    done = true
    if timer then pcall(timer.stop, timer); pcall(timer.close, timer); timer = nil end
    vim.schedule(function()
      if img.dead or img.state ~= "queued" then
        if res.names then drop_names(res.names) end
        return
      end
      if type(png) == "string" and png ~= "" then
        -- the engine's picture is prepared like any PNG: the answer of the library goes
        if res.names then drop_names(res.names) end
        img.src, img.enc, img.mime, img.from_engine = png, "raw", 1, true
        img.state = "sized"
        R.stat.engine_renders = (R.stat.engine_renders or 0) + 1
        start_prepare(img)
      elseif not guarded(img, M._on_prepared, img, res, m) and res.names then
        drop_names(res.names)
      end
    end)
  end
  timer:start(M._ENGINE_WAIT_MS, 0, function() finish(nil) end)
  local ok, err = pcall(fn, src, img.box.disp_w, img.box.disp_h, function(png) finish(png) end)
  if not ok then
    log.warn("image svg renderer: " .. tostring(err))
    finish(nil)
  end
  return true
end

-- A font pack has landed (image_fonts.lua): the SVGs whose drawing lacked a character it has are drawn again.
function M._fonts_landed(bit)
  local again = {}
  for _, img in pairs(R.imgs) do
    if img.svg and not img.dead and img.font_mask and math.floor(img.font_mask / 2 ^ bit) % 2 == 1 then
      for key in pairs(img.refs) do
        local e = R.entries[key]
        if e and e.info then again[#again + 1] = e end
      end
    end
  end
  for _, e in ipairs(again) do
    e.fgen = (e.fgen or 0) + 1
    R.stat.font_refreshes = (R.stat.font_refreshes or 0) + 1
    -- (a new image, its key holds the generation; the one that showed stays until it is up)
    local ok, err = pcall(settle, e, e.info)
    if not ok then log.warn("image fonts: " .. tostring(err)) end
    schedule_refresh(e)
  end
  if #again > 0 then M._sync_soon() end
end

-- the answer of a PREPARE: write it
function M._on_prepared(img, res, m)
  -- the packs this drawing lacked, kept until the next answer (M._fonts_landed reads it; the image itself is
  -- taken in below like any other)
  img.font_mask = res.missing
  if (res.missing or res.beyond) and M._note_svg(img, res, m) then return end
  if res.text then
    local J = Job()
    -- room in the pool of groups for this picture's colour pairs: pictures
    -- further from the window give theirs up first
    evict_text(res, img)
    -- A cell no group is left for is the character of the answer's byte for it; an answer made without the
    -- characters (the table's state was not known when it was asked) is asked for once more with them, over
    -- the same canvas. A flagged answer always holds them, so a second ask that still has none ends here.
    local rows, hold = J.text_rows(res)
    if rows == nil then
      if img.blocks then return img_failed(img, "the text answer holds no block characters") end
      img.blocks = true
      img.state = "sized"
      start_prepare(img)
      return
    end
    img.text, img.text_rows, img.tx_hold = true, rows, hold
    -- Drawn from the fixed set for want of room (both pixels of every cell,
    -- 4 bits a channel): sync_view asks for it again once its pairs fit.
    img.tx_split = hold == nil
    img.tx_pairs = select(2, J.text_need(res))
    img.tx_redo = nil
    img.rowcache = nil
    img.renderer = "text"
    return img_ready(img, 0)
  end
  img.names = res.names
  keep_names(res.names or {})
  local first = res.frames[1]
  if not first then return img_failed(img, "the library made no image") end
  if res.kind == "swap" then return A.land(img, res, m) end
  -- (an image that is not an animation in swap mode names its id in the colour of its own group; an
  -- animation planned for swap that the library answered in replace mode or as a picture has none yet)
  if img.renderer ~= "kitty" and not ensure_hl(img.image_id) then
    unlink_img_names(img)
    return img_failed(img, NO_GROUP)
  end
  if img.image_ids then A.free_extra(img) end
  img.kind = res.kind
  local function placed(ok)
    if ok == nil then return end   -- no room yet: queued
    if not ok then
      -- held (no terminal shows the editor): back to sized, uploaded when one does
      unlink_img_names(img)
      img.state = "sized"
      return
    end
    R.stat.uploads = R.stat.uploads + 1
    R.stat.terminal_bytes = R.stat.terminal_bytes + #first.bytes
    if res.kind == "replace" then
      img.frames, img.delays, img.loops = {}, {}, res.loops
      for k, f in ipairs(res.frames) do
        img.frames[k] = f.bytes
        local d = f.delay
        img.delays[k] = (d <= 10) and 100 or d
      end
    end
    img_ready(img, res.terminal_bytes)
    if res.kind == "replace" and #img.frames > 1 then
      local key = next(img.keys)
      if key then start_animation(img, key) end
    end
  end
  if res.kind == "replace" then
    -- replace mode: the first frame goes up as a PNG of the canvas (the kitty renderer places it at the
    -- screen position it is given, so only the image goes: no virtual placement). On the paced stream it goes as a
    -- frame does, and waits for room as one (send_picture)
    if lua_encodes() and ui_send_target() and not writes_held() then
      local job = { img = img, bytes = first.bytes, picture = true, after = placed }
      local r = R.send_picture(job)
      if r == nil then
        upload_q[#upload_q + 1] = job
        return
      end
      return placed(r)
    end
    if img.renderer == "kitty" then
      kitty_call_async("kitty_transmit_only", { image_id = img.image_id, png_b64 = first.bytes })
    else
      kitty_call_async("kitty_transmit_virtual", { image_id = img.image_id, png_b64 = first.bytes, cols = img.box.cols, rows = img.box.rows })
    end
    return placed(true)
  end
  -- (an answer that names no object is a direct upload whatever was asked: a canvas that did not fit in shared
  -- memory or in a file, and it is paced as one)
  local job = { img = img, bytes = first.bytes, direct = #(res.names or {}) == 0, after = placed }
  local r = send_upload(img, first.bytes, job.direct, job)
  if r == nil then
    upload_q[#upload_q + 1] = job
    return
  end
  placed(r)
end

-- Uploads that waited for room go as the terminal makes it, in the order they were asked: a single direct
-- upload ({ img, bytes, after }), an animation's frames ({ img, list, i, after }: each { bytes, direct },
-- the object ones at once, the direct ones when the window has room) or a replace-mode picture ({ img, bytes,
-- picture, after }, send_picture); after(true) when the last was written, after(false) when the writes were held).
local function drain_upload_q()
  while upload_q[1] do
    local u = upload_q[1]
    if u.img.dead or u.img.state ~= "queued" then
      -- (one that is open is closed in the terminal: its image is gone, or goes up again whole)
      if R.up.cur and R.up.cur.job == u then R.up.cut("gone", true) end
      table.remove(upload_q, 1)
      if u.img.uploading == u then u.img.uploading = nil end
    elseif u.picture then
      local r = R.send_picture(u)
      if r == nil then return end   -- no room yet: it waits, and what is behind it
      table.remove(upload_q, 1)
      guarded(u.img, u.after, r)
    elseif u.list then
      local r = true
      while u.i <= #u.list do
        local f = u.list[u.i]
        r = send_upload(u.img, f.bytes, f.direct, u)
        if r ~= true then break end
        u.img.uploaded = true      -- (the terminal holds a frame: a delete must reach it)
        u.i = u.i + 1
      end
      if r == nil then return end   -- no room yet: the rest waits
      table.remove(upload_q, 1)
      u.img.uploading = nil
      guarded(u.img, u.after, r)
    else
      local r = send_upload(u.img, u.bytes, u.direct ~= false, u)
      if r == nil then return end
      table.remove(upload_q, 1)
      guarded(u.img, u.after, r)
    end
  end
end
M._drain_upload_q = drain_upload_q

-- An upload that is open is closed in the terminal (the empty last chunk and a delete of its id are written before
-- anything else reaches it; none is written while the writes are held: the list R.up.dangling keeps it for the first
-- write that is made, tty_write), the writers that waited behind it go, and the image is sized again, to go up whole
-- later (what it does when the writes are held: `after` of its entry is called with false). `why`: leave (a UI
-- detached: the terminal that left never got the close, so it is written again at the next attach, "enter"), enter (a
-- terminal attached: what the others hold half of is closed, and what a terminal that left holds), held, freed, gone,
-- forget and the rest are only the reason. nocb: the caller sets the image's state itself.
function R.up.cut(why, nocb)
  local up = R.up
  local c = up.cur
  if c then
    up.cur = nil
    local d = { id = c.id, wrap = c.wrap }
    up.dangling[#up.dangling + 1] = d
    if why == "leave" then up.gone[#up.gone + 1] = d end
    local job = c.job
    job.pos, job.mark = nil, nil
    for i, u in ipairs(upload_q) do
      if u == job then table.remove(upload_q, i); break end
    end
    M._up_cuts = (M._up_cuts or 0) + 1
    if not nocb and not c.img.dead then
      if c.img.uploading == job then c.img.uploading = nil end
      guarded(c.img, job.after, false)
    end
  end
  if why == "enter" and #up.gone > 0 then
    for _, d in ipairs(up.gone) do up.dangling[#up.dangling + 1] = d end
    up.gone = {}
  end
  up.flush_dangling()
  up.flush_after()
  if c and not nocb and not M._leaving then M._sync_soon() end
end
-- the image is going away (freed) or is being taken out of the terminal: its open upload is closed first
function R.up.cut_for(img)
  if R.up.cur and R.up.cur.img == img then R.up.cut("freed", true) end
end

-- ── lazy loading (D11) ──
M._sync_token = 0

-- One sync_view on the next turn of the loop for everything that asks for one before it runs: the probes of one
-- render (one an image), the answers of the terminal, a change of medium or scale. Each sync_view asks the view of
-- every image near the windows, so one each would cost the open of a notebook the square of its images.
-- (R.sync_due: one is on its way; the module has no room for another local)
function M._sync_soon()
  if R.sync_due then return end
  R.sync_due = true
  vim.schedule(function()
    R.sync_due = false
    pcall(M.sync_view)
  end)
end

-- Which entries are in view, near it, far: prepare the first two kinds,
-- visible ones first, and keep the terminal under its storage limit. Nothing
-- while writes are held.
function M.sync_view()
  if next(R.entries) == nil then return end
  if writes_held() then
    -- no terminal shows the editor: no animation runs, none sends anything (M._ui_changed starts them again)
    A.stop_all()
    return
  end
  M._sync_token = M._sync_token + 1
  local classes, vis, near = {}, {}, {}
  local t = now_ms()
  for _, img in pairs(R.imgs) do img.cls, img.dist, img.dist_due = nil, nil, nil end
  -- (while the views are asked, render.lua finds each cell's place in its
  -- notebook from one map per notebook instead of a search per image)
  M._view_pass = M._sync_token
  -- the cells each group's finder names near a window; false: ask every entry of that group
  local near_cells = {}
  for name, finder in pairs(R.view_groups) do
    local ok, cells = pcall(finder)
    near_cells[name] = ok and type(cells) == "table" and cells or false
  end
  -- (the stand-ins in view or near it are fetched, those in view first: image_fetch.lua; one far is not)
  local F
  for _, e in pairs(R.entries) do
    local img = e.img
    if img and not img.dead then
      local c, d
      local cells = e.group ~= nil and near_cells[e.group]
      if cells and e.cell ~= nil and not cells[e.cell] then
        -- (its distance is asked only when an eviction orders the images out of view: M._settle_dist)
        c = "far"
        img.dist_due = true
      else
        c, d = view_of(e)
      end
      local cur = img.cls
      if not cur or class_rank(c) > class_rank(cur) then
        img.cls, img.dist = c, d
      elseif c == cur and d and (not img.dist or d < img.dist) then
        img.dist = d
      end
    elseif e.lazy ~= nil and not e.failed then
      local c, d
      local cells = e.group ~= nil and near_cells[e.group]
      if cells and e.cell ~= nil and not cells[e.cell] then c = "far" else c, d = view_of(e) end
      e.cls = c
      if c == "visible" or c == "near" then
        if not F then F = R.fetcher(); F.begin() end
        F.want(e, c, d)
      end
    end
  end
  if F then F.done() elseif package.loaded["jupynvim.notebook.image_fetch"] then R.fetcher().begin(); R.fetcher().done() end
  M._view_pass = nil
  -- the animations in view run and the others do not
  A.sync()
  R.resume_parked()
  -- text mode: the slots of its pool the pictures in view hold, those the
  -- pictures far from the window hold, and the pictures in view drawn from
  -- the fixed set
  local held_vis, held_far, split = 0, 0, nil
  for _, img in pairs(R.imgs) do
    local c = img.cls
    if c then
      classes[img] = c
      if c == "visible" or c == "near" then img.last_near = t end
      if img.state == "sized" and not img.missing and not img.refused then
        if c == "visible" then vis[#vis + 1] = img elseif c == "near" then near[#near + 1] = img end
      end
      if img.state == "up" and img.tx_hold then
        if c == "visible" then held_vis = held_vis + #img.tx_hold
        elseif c == "far" then held_far = held_far + #img.tx_hold end
      elseif c == "visible" and img.state == "up" and img.tx_split then
        split = split or {}
        split[#split + 1] = img
      end
    end
  end
  -- What the terminal holds, and what is on its way there, stays under the
  -- budget. Images in view always come: room is made for them first (far
  -- images go before near ones, the one unseen for longest first); an image
  -- near the window only comes while there is room, the nearest first.
  local function canvas_of(img)
    if img.mode == "t" then return 0 end
    local cl = M.cell_px()
    local c = img.box.cols * cl.w * img.box.rows * cl.h * 4
    -- an animation in swap mode takes the cap, or its frames when they are fewer
    if A.wanted(img) then c = math.max(c, math.min((img.info.frames or 1) * c, A.cap(img))) end
    return c
  end
  -- the slots of text mode's pool a picture takes at most: its colour pairs
  -- when it was drawn before, else one a cell
  local function slots_of(img)
    if img.mode ~= "t" then return 0 end
    return img.tx_pairs or img.box.cols * img.box.rows
  end
  local budget = M.budget()
  -- with an animation in view the others make room for it up to the storage less its margin
  for _, img in pairs(R.imgs) do
    if (img.anim or (img.state == "sized" and A.wanted(img))) and img.cls == "visible" then
      budget = math.max(budget, M.storage() - A.margin)
      break
    end
  end
  local need = 0
  for _, img in ipairs(vis) do need = need + canvas_of(img) end
  local on_way = 0
  for _, img in pairs(R.imgs) do if img.state == "queued" then on_way = on_way + (img.est_bytes or 0) end end
  evict_to(math.max(budget - need - on_way, 0), classes)
  for _, img in ipairs(vis) do start_prepare(img) end
  -- What is in view goes up before anything near it (a new terminal, a new cell size, a scroll). The library prepares
  -- in parallel, so a near picture started beside the pictures in view can land, and be written, before them: it starts
  -- once no picture in view is being prepared, and the last of those to land asks for the sync that starts it
  -- (R.near_wake).
  R.near_wait = nil
  if near[1] then
    for img, c in pairs(classes) do
      if c == "visible" and img.state == "queued" and img.job then R.near_wait = true; break end
    end
    if R.near_wait then near = {} end
  end
  -- what is on its way now, the visible images just started included
  local committed, slots_on_way = R.used, 0
  for _, img in pairs(R.imgs) do
    if img.state == "queued" then
      committed = committed + (img.est_bytes or 0)
      slots_on_way = slots_on_way + slots_of(img)
    end
  end
  table.sort(near, comes_first)
  local slots_free
  for _, img in ipairs(near) do
    local c, sl = canvas_of(img), slots_of(img)
    if sl > 0 and slots_free == nil then
      -- (a picture that lands near the window takes the slots of those far
      -- from it, so theirs count as room)
      local ok, room = pcall(function() return Job().text_room() end)
      slots_free = (ok and room or 0) + held_far - slots_on_way
    end
    if committed + c <= budget and (sl == 0 or sl <= slots_free) then
      if start_prepare(img) then
        committed = committed + c
        if sl > 0 then slots_free = slots_free - sl end
      end
    end
  end
  -- A picture of text mode in view that was drawn from the fixed set because
  -- the pool was full is drawn again, in its exact colours, once the pictures
  -- in view leave room for its pairs (what it shows stays until then); at
  -- most once a second for one picture.
  for _, img in ipairs(split or {}) do
    local ok, g = pcall(function() return Job().text_groups() end)
    if ok and img.tx_pairs and img.tx_pairs <= g.cap - (g.lent or 0) - held_vis and t - (img.tx_redo_at or -1e18) >= 1000 then
      img.tx_redo_at, img.tx_redo = t, true
      img.state = "sized"
      start_prepare(img)
    end
  end
end

-- the probe an entry registered, as on_screen asks it
function M._entry_view(key)
  local e = R.entries[key]
  if e and e.hidden then return "far" end
  if not e or not e.view then return nil end
  return view_of(e)
end

-- ── what changes the pictures ──

M._got_query_answer = got_query_answer

-- the terminal holds none of our images any more (a clear-all was held, or a
-- different terminal attached): every uploaded image counts as not sent, and
-- the ones in view or near it are prepared again. With `since` (ms on the
-- clock of M._now_ms) only the images that were written then or later count:
-- a pane that tmux turned out to have hidden for a moment lost those.
function M._forget_uploads(since)
  R.up.cut("forget", true)
  for _, img in pairs(R.imgs) do
    -- (a picture of text mode that is up is rows of text: the terminal holds
    -- nothing of it, so there is nothing to send again; with `since`, only
    -- what was written then or later, and what has not been written yet)
    if ((img.state == "up" and not img.text_rows) or img.state == "queued")
        and (since == nil or img.state == "queued" or (img.up_at or 0) >= since) then
      if img.job then pcall(Job().cancel, img.job); img.job = nil end
      -- (an animation's clock runs on, and its frames wait until the upload
      -- that follows has put its picture back: send_frame)
      if img.state == "up" then note_used(img, -(img.bytes or 0)) end
      A.down(img)
      img.uploading = nil
      unlink_img_names(img)
      -- a direct placement belongs to the terminal that had it
      if img.renderer == "kitty" then img.placed_row, img.placed_col, img.pending_place = nil, nil, nil end
      img.state, img.uploaded = "sized", nil
      img.cls = nil
    end
  end
  upload_q = {}
end

-- a terminal UI attached (at start-up, or another terminal after a :detach):
-- its cell size and display, the medium it reads, and nothing of ours in it
function M._ui_enter()
  M._storage_learned = nil
  A.fq.cur = nil
  R.up.cut("enter", true)
  -- (another terminal: another link, and the requests the last one left unanswered say nothing of this one)
  R.up.win, R.up.raw, R.up.unpaced = 64 * 1024, false, false
  M._forget_uploads()
  -- (what the last terminal said of itself, and what was decided from it, are not this terminal's: it is asked
  -- again, and until it answers the environment names it)
  local was = M.supported()
  M._xtversion, R.xt_named = nil, nil
  if M.read_cell() then M._refresh_all() end
  M.ask_scale(true)
  if medium ~= nil or probe then M.set_medium(nil) end
  medium = nil
  R.graphics, R.why, R.late = nil, nil, nil
  R.provisional, R.ask_owed = nil, nil
  PR.provisional_reset()
  if M.supported() ~= was then M._refresh_all() end
  if lua_encodes() then pcall(M.probe_medium) end
  M._sync_soon()
end

-- A change of colour scheme, palette or 'background': every SVG is drawn again
-- for the side the canvas now shows; the new picture replaces the old one when
-- it is up, which is then freed.
function M._scheme_changed()
  local before = dark_cache
  dark_cache = nil
  -- (no image: nothing to draw again, and nothing is asked)
  if next(R.entries) == nil then return end
  local now = M.dark()
  if before == nil or before == now then
    -- text mode composites over the canvas colour, which a colour scheme moves too
    local any_text = false
    for _, e in pairs(R.entries) do if e.renderer == "text" then any_text = true; break end end
    if not any_text then return end
  end
  for _, e in pairs(R.entries) do
    -- (a stand-in has no picture yet: the scheme is taken when its bytes come)
    if e.src and e.lazy == nil and (e.renderer == "text" or (e.info and e.info.format == 6)) then
      e.scheme = nil  -- forces the next request to settle again
      if e.info then
        settle(e, e.info)
        schedule_refresh(e)
      end
    end
  end
  M._sync_soon()
end

-- the counters :JupynvimRenderStats and :checkhealth show
function M.stats()
  local n_up, n_sized, n_failed = 0, 0, 0
  for _, img in pairs(R.imgs) do
    if img.state == "up" then n_up = n_up + 1 elseif img.state == "failed" then n_failed = n_failed + 1
    else n_sized = n_sized + 1 end
  end
  local cl = M.cell_px()
  return {
    uploads = R.stat.uploads, terminal_bytes = R.stat.terminal_bytes, storage = R.used, budget = M.budget(),
    storage_limit = M.storage(), evictions = R.stat.evictions, medium = medium or "unknown",
    cell_w = cl.w, cell_h = cl.h, cell_exact = cl.exact, scale = M.device_scale(),
    scheme = M.dark() and "dark" or "light", images = n_up, waiting = n_sized, failed = n_failed,
    graphics = M.graphics(), identity = (R.identity()), why = M.why(),
    tmux = M._in_tmux and R.tmux.summary() or nil,
    -- (how the fence of the hooks' redraw ended, and the pictures sent again after one seen late)
    tmux_fence = M._tf_last, tmux_fence_resent = M._tf_resent,
    entries = (function() local n = 0 for _ in pairs(R.entries) do n = n + 1 end return n end)(),
    prepares = R.stat.prepares, probes = R.stat.probes, refreshes = R.stat.refreshes,
  }
end
function M.reset_image_stats()
  R.stat = { uploads = 0, terminal_bytes = 0, evictions = 0, prepares = 0, probes = 0, refreshes = 0 }
end

-- ── the old entry points ──

-- Is the image the caller would ask for already uploaded for this key?
function M.is_cached(key, src, renderer)
  local e = R.entries[key]
  if not e or e.src ~= src then return false end
  local img = e.img
  return img ~= nil and img.state == "up" and (renderer == nil or e.renderer == (renderer == "chafa" and "text" or renderer))
end

-- `src` is an image value as the model holds it (raw bytes, an SVG's text) or
-- base64 text. request, then upload at once whatever is in view; callback(id)
-- when the terminal has it (nil when it cannot).
function M.ensure_transmitted(cell_id, src, callback, opts)
  opts = opts or {}
  local rd = opts.renderer
  if rd == "chafa" then rd = "text" end
  local box = M.request(cell_id, src, { mime = opts.mime, enc = opts.enc, meta = opts.meta, max_cols = opts.max_cols,
    renderer = rd, view = opts.view, refresh = opts.refresh })
  local e = R.entries[cell_id]
  if not e then callback(nil); return end
  -- (waiting for the library or the scale, or read on a worker: the
  -- callback goes with the image the entry gets, see M._flush_after)
  e.after = callback
  M._flush_after(e)
end

-- An old entry point's callback, once its entry knows its image: called with
-- the id when the terminal has it (nil when it cannot), kept by the image
-- until then.
function M._flush_after(e)
  local cb = e.after
  if not cb or e.waiting or e.probing then return end
  e.after = nil
  local img = e.img
  if not img or img.dead or img.missing or e.failed or e.refused then return cb(nil) end
  if img.state == "up" then return cb(img.image_id) end
  if img.state == "failed" then return cb(nil) end
  img.callbacks = img.callbacks or {}
  img.callbacks[#img.callbacks + 1] = cb
  if img.state == "sized" then start_prepare(img) end
end


-- ── without the library: the image goes up as the PNG it is ──
function M._upload_off(img)
  if img.missing or img.refused or not img.b64 then return false end
  -- no terminal shows the editor: nothing is written; the image stays `sized`
  -- and goes up when one does (sync_view), if it is in view or near it
  if writes_held() then return false end
  local id = img.image_id or alloc_id()
  img.image_id = id
  R.by_id[id] = img
  if img.renderer == "kitty" then img.placement_id = id end
  if img.renderer ~= "kitty" and not ensure_hl(id) then
    img_failed(img, NO_GROUP)
    return false
  end
  local _, terr = kitty_call_sync(img.renderer == "kitty" and "kitty_transmit_only" or "kitty_transmit_virtual", {
    image_id = id, png_b64 = img.b64, cols = img.box.cols, rows = img.box.rows,
  })
  if terr then
    log.warn(string.format("placeholder: id=%d transmit FAILED: %s", id, tostring(terr)))
    img_failed(img, tostring(terr))
    return false
  end
  img.state = "up"
  -- one-time cleanup: drop any anonymous placements this image id may have
  -- accumulated in the terminal, leaving exactly the explicit p=1 placement
  if not img.sent_once and img.renderer ~= "kitty" then
    kitty_call_async("kitty_place_virtual", { image_id = id, cols = img.box.cols, rows = img.box.rows })
  end
  img.sent_once = true
  R.stat.uploads = R.stat.uploads + 1
  img_ready(img, #img.b64)
  return true
end

function M.placement_cols(cell_id)
  local p = placements[cell_id]
  if p and p.cols then return p.cols end
  return nil
end

-- Place the cell's image at (screen_row, screen_col) ONCE. Subsequent calls
-- are no-ops to avoid the image jumping around as renders re-fire.
-- Use M.force_replace(cell_id) to allow re-placement (called when cell re-runs).
function M.place_at_screen_row(cell_id, screen_row, screen_col, rows, cols)
  local p = placements[cell_id]
  if not p then return end
  if p.placed_row then return end  -- already placed; don't move
  if p.state ~= "up" or not p.image_id then
    -- not in the terminal yet (waiting to be prepared, or held): the newest
    -- place asked for goes out right after the image does
    p.pending_place = { screen_row = screen_row, screen_col = screen_col, rows = rows, cols = cols }
    p.placed_row, p.placed_col = screen_row, screen_col
    return
  end
  local _, perr = kitty_call_sync("kitty_place", {
    image_id = p.image_id, placement_id = p.image_id,
    cols = cols, rows = rows,
    screen_row = screen_row, screen_col = screen_col,
  })
  if perr then return end
  p.placed_row = screen_row
  p.placed_col = screen_col
  log.debug(string.format("place: cell=%s id=%d row=%d col=%d (locked)", cell_id, p.image_id, screen_row, screen_col))
end

function M.force_replace(cell_id)
  local p = placements[cell_id]
  if p then p.placed_row = nil; p.placed_col = nil end
end

-- Re-assert the explicit virtual placement of placeholder images whose
-- placement the terminal may have lost (~60 bytes each, no image data). A
-- placeholder cell whose image has no virtual placement falls back to
-- native-size tile mapping, which renders as a randomly cropped image.
--
-- This runs on every render, which in insert mode is every keystroke, so it
-- writes only what changed: an image is placed again when the placement
-- generation moved on since it was last placed (invalidate_placements: a
-- terminal UI attached, visible placements were cleared). With nvim_ui_send
-- nothing else loses a placement: kitty and Ghostty keep virtual placements
-- through screen clears and d=a deletes. Without it (Neovim 0.11, or no
-- terminal UI) a write can still be cut by the UI's own output, so the
-- images on screen are healed too, at most once per M._heal_ms, once the
-- screen is quiet (Neovim 0.11: no redraw for M._quiet_ms), with one more
-- pass when a burst of renders is over. Animated images are skipped:
-- every frame they send places them again. While writes are held (no
-- terminal shows the editor) nothing is placed; the terminal UI that
-- attaches next gets every placement anew.
M._place_gen = 0
function M.invalidate_placements() M._place_gen = M._place_gen + 1 end
M._heal_ms = 1000
local last_heal = -1e18
local heal_timer = nil
function M.reassert_virtual_placements()
  if writes_held() then return end
  local heal = false
  if not ui_send_target() then
    local now, gap = M._now_ms(), M._heal_ms
    local due = math.max(gap - (now - last_heal), quiet_left(now))
    if due <= 0 then
      heal, last_heal = true, now
    elseif not heal_timer then
      heal_timer = vim.uv.new_timer()
      heal_timer:start(math.max(1, math.ceil(due)), 0, vim.schedule_wrap(function()
        if heal_timer then pcall(heal_timer.close, heal_timer); heal_timer = nil end
        pcall(M.reassert_virtual_placements)
      end))
    end
  end
  local seen = {}
  for key, p in pairs(placements) do
    if not seen[p] and p.state == "up" and p.renderer == "placeholder" and p.cols and p.rows and (not p.timer or p.anim)
       and (p.placed_gen ~= M._place_gen or (heal and on_screen(key))) then
      seen[p] = true
      -- (an animation in swap mode holds an image for each distinct frame, each with its own placement)
      for _, id in ipairs(p.image_ids or { p.image_id }) do
        kitty_call_async("kitty_place_virtual", {
          image_id = id, cols = p.cols, rows = p.rows,
        })
      end
      p.placed_gen = M._place_gen
      M._place_writes = (M._place_writes or 0) + 1
    end
  end
end

function M.clear_for_cell(cell_id)
  visible_probe[cell_id] = nil
  M.release(cell_id)
end

-- The owner of a code cell's image outputs is that cell in one notebook
-- buffer. A copied .ipynb holds the same cell ids, and owned by the id alone,
-- hiding or clearing an output in one copy freed the other copy's image.
function M.output_owner(buf, cell_id) return tostring(buf) .. "\31" .. tostring(cell_id) end

-- Registry key of a code cell's image output, one per output. The owner is
-- recorded rather than parsed back out of the key, because nothing stops a
-- cell id from looking like another cell's id plus a suffix.
function M.output_key(owner, idx)
  local key = tostring(owner) .. "\31out" .. tostring(idx)
  key_owner[key] = owner
  -- (and by owner: a render clears each cell's gone outputs, and a walk of every key for each cell was the square
  -- of the outputs of a notebook at each render)
  local keys = R.by_owner[owner]
  if not keys then keys = {}; R.by_owner[owner] = keys end
  keys[key] = true
  return key
end

-- a key is no output any more
function M._forget_output_key(key)
  local owner = key_owner[key]
  key_owner[key] = nil
  local keys = owner ~= nil and R.by_owner[owner]
  if keys then
    keys[key] = nil
    if next(keys) == nil then R.by_owner[owner] = nil end
  end
end

-- Is `key` still one of a cell's current image outputs? A local transmit
-- waits in call_sync, and a render nested in that wait can find the output
-- gone and drop the key before the image lands.
function M.is_output_key_live(key) return key_owner[key] ~= nil end

-- Free the output images of `owner` whose keys are not in `keep` (all of
-- them when keep is nil). Markdown images are keyed separately and stay.
-- Returns the keys it cleared.
function M.clear_outputs_for_cell(owner, keep)
  local cleared = {}
  local keys = R.by_owner[owner]
  if not keys then return cleared end
  local list = {}
  for key in pairs(keys) do list[#list + 1] = key end
  for _, key in ipairs(list) do
    if key_owner[key] ~= owner then
      keys[key] = nil
    elseif not (keep and keep[key]) then
      M.clear_for_cell(key)
      M._forget_output_key(key)
      cleared[#cleared + 1] = key
    end
  end
  if next(keys) == nil and R.by_owner[owner] == keys then R.by_owner[owner] = nil end
  return cleared
end

function M.clear_all()
  R.up.cut("clear", true)
  for _, img in pairs(R.imgs) do destroy_img(img, false) end
  for key in pairs(R.entries) do R.entries[key] = nil end
  for k, p in pairs(placements) do
    stop_timer(p)
    placements[k] = nil
  end
  for k in pairs(key_owner) do key_owner[k] = nil end
  R.by_owner = {}
  for k in pairs(visible_probe) do visible_probe[k] = nil end
  upload_q = {}
  R.used = 0
  kitty_call_async("kitty_clear_all", {})
end

-- Backwards-compat alias. init.lua and other call sites use Image.delete_all().
M.delete_all = M.clear_all

-- The renderer was changed (:JupynvimImageMode): every image the plugin holds goes, one delete to the terminal for
-- each that is in it (a picture of text mode is in none) and every id comes back, and the registry is empty:
-- the notebooks ask again, and each image is made for the renderer now chosen. Unlike clear_all it deletes only
-- what this plugin put in the terminal, not every image there is on the screen.
function M.reset_renderer()
  R.up.cut("clear", true)
  for _, img in pairs(R.imgs) do destroy_img(img) end
  for key in pairs(R.entries) do R.entries[key] = nil end
  for k, p in pairs(placements) do
    stop_timer(p)
    placements[k] = nil
  end
  for k in pairs(key_owner) do key_owner[k] = nil end
  R.by_owner = {}
  for k in pairs(visible_probe) do visible_probe[k] = nil end
  upload_q = {}
  R.used = 0
end

-- Clear all VISIBLE placements but keep image data in kitty's cache. Used on
-- notebook open to wipe stray direct placements left behind by file
-- explorers (snacks.image previews .ipynb files; the placement persists
-- past the explorer closing). Our cells use virtual placements (U=1 +
-- Unicode placeholder chars in buffer text), so kitty automatically
-- re-creates them when it next reads the placeholder chars on screen.
-- Gif animation isn't disturbed because its image bytes survive.
function M.clear_visible_placements()
  -- (text mode has no placement of ours to clear, and on a terminal without graphics a command is only noise; and
  -- a terminal that has not named itself yet is written nothing but its question)
  if renderer_now() == "text" then return end
  if R.graphics == nil and R.identity() ~= "kitty" then return end
  kitty_call_async("kitty_clear_visible", {})
  M.invalidate_placements()
end

-- Does this terminal draw pictures? What the question decided once it has (R.graphics). Until then the identity
-- (R.identity): another terminal no, Ghostty or kitty yes, and a terminal that names nothing yes only while a
-- question can still come (the boxes are reserved, and nothing is drawn until it is decided); where none can
-- (no terminal UI, the backend writing the terminal, a medium taken by hand) the environment decides, as it did
-- before there was a question: a terminal that names nothing has no graphics.
function M.supported()
  -- (a fast event, a timer's or a pipe's callback, may not read the environment: the answer of the last look
  -- stands, and a terminal never looked at is taken to have graphics)
  if vim.in_fast_event() then return M._supported_last ~= false end
  local ok = R.graphics
  if R.pass_off() then
    ok = false
  elseif ok == nil then
    local id = R.identity()
    if id == "other" then ok = false
    elseif id == "kitty" then ok = true
    else ok = R.askable() end
  end
  M._supported_last = ok
  return ok
end

function M.attach(client, tty_path)
  rpc_client = client
  ask_tmux_version()
  -- With a TUI that takes nvim_ui_send, every escape is encoded here and goes
  -- out through the TUI (tty_write). The backend writing its own /dev/tty is
  -- exactly the out-of-order writer that cut the TUI's sequences. The same
  -- once any terminal UI has been attached (M._had_ui, also on Neovim 0.11
  -- and when it has left since), as long as tty_write's writes reach a
  -- terminal: then they go where the Neovim 0.11 question compares
  -- (M._pid_in_my_terminal), and no image goes to the backend and back.
  if ui_send_target() or (M._had_ui and lua_writes_reach_terminal()) then
    M._remote_mode = true
    log.info("kitty_attach: escapes encoded in Lua, written by tty_write")
    if client.call then
      client:call("kitty_attach", { remote = true }, function(err)
        if err then log.warn("kitty_attach(remote): " .. tostring(err)) end
      end)
    end
    return
  end
  -- No terminal UI so far (nvim --headless), or one but the editor's stderr
  -- is not a terminal: try local mode first, the backend writing kitty
  -- escapes to that tty directly. Works when the editor has a controlling
  -- tty that the backend (its child) shares. The writes it is asked for are
  -- held like tty_write's (backend_held); the first terminal UI to attach
  -- ends it when tty_write's writes reach a terminal (M._ui_changed).
  local err = client:call_sync("kitty_attach", { tty = tty_path or "/dev/tty" }, 2000)
  if not err then
    M._remote_mode = false
    log.info("kitty_attach: local mode (backend owns " .. (tty_path or "/dev/tty") .. ")")
    return
  end
  -- The backend cannot open the tty (no controlling terminal, /dev/tty not
  -- accessible): encode the escapes here (the PNG is already here, from the
  -- cell-output notification) and write them with tty_write. The backend is
  -- told to enter remote mode too, for any path that still goes through it.
  M._remote_mode = true
  log.info("kitty_attach: remote mode, escapes encoded in Lua and written by tty_write")
  client:call_sync("kitty_attach", { remote = true }, 2000)  -- best-effort; we don't depend on it
end

-- What the terminal missed while writes were held, sent once a terminal
-- shows the editor again: the deletes, and the direct placements held. No
-- image is sent again from here: an upload whose write was held went back to
-- `sized` (M._on_prepared), and what is in view or near it is prepared and
-- sent by sync_view, direct uploads through the stream window (frame_room).
-- A held clear-all took the terminal's images, so those count as not sent.
-- A playing gif is left to its next frame in view (M._catch_up).
local function replay_held()
  local h = held
  held = no_held()
  if h.all then kitty_call_async("kitty_clear_all", {})
  elseif h.visible then kitty_call_async("kitty_clear_visible", {}) end
  for id in pairs(h.deletes) do kitty_call_async("kitty_clear_image", { image_id = id }) end
  for _, p in pairs(placements) do
    local place = h.places[p.image_id]
    if place and p.renderer == "kitty" then kitty_call_async("kitty_place", place) end
  end
  if h.all then M._forget_uploads() end
  M._sync_soon()
end

-- A UI attached or left (ev "enter" or "leave"), or the editor was
-- suspended or resumed. A terminal UI attaching (nvim --remote-ui to a
-- headless nvim, which attached the backend to its own tty) tells the
-- backend to stop writing when tty_write's writes reach a terminal: from
-- then on every write is encoded here and goes through tty_write and its
-- hold (nvim_ui_send on 0.12). Its terminal may not hold our placements,
-- so they are placed again. When a terminal shows the editor again after
-- writes were held (was_held, above), what they carried is sent. The frame
-- requests in flight start over, and the next frame waits for a marker
-- (see frame_room).
function M._ui_changed(ev, chan)
  ui_tty_cache = nil
  R.up.cut(ev)
  local carry = marker_carry(ev, chan or (vim.v.event or {}).chan)
  acks_reset(ev == "tmux")
  mark_carry = carry
  local tty = terminal_ui()
  if ev == "enter" and tty then M._suspended = false end  -- in case no VimResume comes
  local now_held = writes_held()
  local resumed = was_held and not now_held
  was_held = now_held
  -- no terminal shows the editor (:detach, CTRL-Z): no animation runs until one does
  if now_held then A.stop_all() end
  local attached = ev == "enter" and ui_send_target()
  if M._had_ui and not M._remote_mode and lua_writes_reach_terminal() then
    M._remote_mode = true
    if rpc_client and rpc_client.call then
      rpc_client:call("kitty_attach", { remote = true }, function() end)
    end
    log.info("kitty: a terminal UI attached; escapes now encoded in Lua and written by tty_write")
  end
  if ev == "enter" and tty then M._ui_enter() end
  if not (attached or resumed) then return end
  M.invalidate_placements()
  if resumed then replay_held() end
  vim.schedule(function()
    pcall(M.reassert_virtual_placements)
    pcall(M._catch_up)
    pcall(M.sync_view)
  end)
end
-- tmux's pane shown or hidden, and a client that is new to the pane (image_tmux.lua):
--   hidden   graphics writes are held while it is true; at the change to hidden what finished within recent_ms counts
--            as not sent (the editor learns of it a moment after tmux began dropping what the pane writes)
--   enter    a terminal that has nothing of ours (an attach, a second terminal, switch-client back in): what is on
--            screen is sent again, as for a terminal UI that attaches
function M._tmux_state(s)
  local was = M._tmux_hidden == true
  local hidden = s.hidden == true
  M._tmux_hidden = hidden
  if hidden and not was and s.recent_ms then M._forget_uploads(M._now_ms() - s.recent_ms) end
  if hidden ~= was then M._ui_changed("tmux") end
  if s.enter then M._ui_enter() end
end

-- Whether the terminal's answers come to this pane changed (image_tmux.lua, answers_of; told at the first state and at each
-- change). When they stop, the wrapped pace requests in flight will be answered into another pane: they are paid as lost
-- at once and an upload that waited for them goes on with raw requests (R.up.lose_wrapped). When they come again and the
-- medium question is owed, it is asked now (M.probe_medium keeps it owed when it cannot be written yet: an upload is open,
-- the writes are held), and an upload that waits looks again (its next round's request is wrapped again).
function M._tmux_answers(on)
  if not on then
    -- (the answer a fence of a redraw waits for goes to that pane now: its silence proves nothing, R.tf_void)
    R.tf_void()
    if R.up.lose_wrapped() > 0 then pcall(M._catch_up) end
    return
  end
  -- (a question lost on its way is asked now too: the answers' way is a new one, PR.lost)
  R.ask_later = nil
  if R.ask_owed and not probe then pcall(M.probe_medium) end
  pcall(M._catch_up)
end

-- ── tmux's redraw after the editor sets a hook ──
--
-- After every set-hook (and set-option) tmux redraws each client: image_tmux.lua installs its hooks with set-hook, and
-- removes the entries a gone editor left with set-hook -u. A client's redraw waits while tmux still holds output for it
-- that the terminal has not read, and while it waits tmux passes none of a pane's passthrough to that client
-- (allow-passthrough on; all passes it) and keeps none of it: a transmission, the question or a placement written then
-- never reaches the terminal, and nothing tells. A terminal that reads slowly (a busy machine) keeps the redraw waiting
-- until it has read its backlog. So image_tmux holds every graphics write from the start of its install (M._tmux_settle)
-- and lets the first picture go only once a fence written after its last set-hook has been seen at the terminal
-- (M._tmux_fence): tmux read that fence after the redraw, and whatever is written after the fence comes after it too.
--
-- The fence is a round of requests, written again every M._tfence_round_ms while none has been seen (a round written
-- while the redraw waited was dropped):
--   answered  a wrapped a=q (id R.TF_ANSWERED + n), while the terminal's answers come to this pane (Neovim 0.12 hands
--             them over, the pane is the active one: R.answers_here); its answer proves the round
--   quiet     a wrapped a=q with q=2 and a shared memory object (id R.TF_QUIET + n): no answer at all, so no other pane
--             reads one, and Neovim 0.11 takes it too; the object gone proves the round (a terminal unlinks what it
--             reads; one on another machine cannot read it)
-- The first round seen is the earliest that passed. With none seen within M._tfence_ms (the last round asked for an
-- answer and tmux names every client Ghostty or kitty, which answers once it has read the round: a terminal that reads
-- slowly is waited for) or M._tfence_quiet_ms (else: the terminal may be on another machine behind ssh, which takes
-- tmux's output at once, another pane may have the focus, or the terminal may draw no picture at all, as under mosh)
-- the first picture goes anyway, and rounds go on (every M._tfence_late_ms, up to M._tfence_cap_ms from the start,
-- while pictures are drawn): a round written after the picture went and seen while an earlier one of its kind was not
-- says that the redraw may still have waited when the picture went, so what was sent since counts as not sent and goes
-- again. A round written before the picture went says the redraw was over by then, however late it is seen (a
-- terminal that reads slowly answers late): what went after it passed too, and nothing goes again.
-- No fence where nothing could be dropped or nothing is drawn (R.tf_skip). The ids of both kinds lie in
-- 0x4d4e00..0x4d4fff, which the screen tests' checkers tell from the medium question (tests/lib/vkitty/checks.py).
M._tfence_round_ms, M._tfence_ms, M._tfence_quiet_ms, M._tfence_late_ms, M._tfence_cap_ms = 100, 8000, 300, 500, 15000
R.TF_ANSWERED, R.TF_QUIET = 0x4d4e00, 0x4d4f00
-- R.tf: the fence in flight { t0, rounds = { { at, f, qid, name, read, void } }, done, opened, opened_at, last, timer,
-- answerable }; R.tf_ids: the ids of its requests, and of those of an ended one (an answer that comes late is taken
-- and does nothing); M._tf_last: how the last one ended (stats)
R.tf, R.tf_ids, R.tf_n = nil, {}, 0

-- The hold, from image_tmux's install: on at its start, off once its fence has ended. recent_ms: what finished that long
-- before counts as not sent, as for a pane that is found hidden (nothing has been sent before the first install; the
-- backend writing in its local mode may have).
function M._tmux_settle(on, recent_ms)
  on = on == true
  -- (the hold ends before its fence did, image_tmux.stop: the fence goes too)
  if not on and R.tf and not R.tf.opened then R.tf_stop() end
  if (M._tmux_settling == true) == on then return end
  local before = writes_held()
  M._tmux_settling = on
  if on and recent_ms then M._forget_uploads(M._now_ms() - recent_ms) end
  if writes_held() ~= before then M._ui_changed("tmux") end
end

-- Why no fence is needed now (nil: one is): nothing written could be dropped by a redraw, or nothing is drawn.
function R.tf_skip()
  if not M._in_tmux then return "not in tmux" end
  if R.tmux_pass == "off" then return "allow-passthrough off: nothing passes" end
  if R.tmux_pass == "all" then return "allow-passthrough all: tmux passes the pane's writes while it redraws" end
  if R.configured() == "text" then return "image_renderer is text" end
  if writes_held(true) or not terminal_ui() then return "no terminal shows the pane (its writes are held)" end
  local st = R.tmux.state or {}
  if st.known and #(st.clients or {}) == 0 then return "no client is attached (one that attaches is sent everything)" end
  if (R.identity()) == "other" then return "the terminal is not Ghostty or kitty: text mode" end
  if R.graphics == false and not R.provisional then return "text mode: no picture is sent" end
  return nil
end

-- Will the terminal answer the last round? It asked for an answer, and tmux names every client Ghostty or kitty.
function R.tf_expect_answer(f)
  if not f.answerable then return false end
  local names = R.client_names or {}
  if #names == 0 then return false end
  for _, n in ipairs(names) do
    if (R.term.of_name(n)) ~= "kitty" then return false end
  end
  return true
end

-- Write a fence; done(proven, how) is called once: true when a round was seen, false when the first picture goes
-- without (the rounds go on, R.tf_seen), nil when none is needed. M._tmux_fence(nil) ends the one in flight.
function M._tmux_fence(done)
  R.tf_stop()
  if done == nil then return end
  local why = R.tf_skip()
  if why then
    M._tf_last = { how = why, skipped = true }
    done(nil, why)
    return
  end
  local f = { t0 = now_ms(), rounds = {}, done = done, last = -1e9 }
  R.tf = f
  R.tf_round(f)
  f.timer = vim.uv.new_timer()
  f.timer:start(M._stat_ms, M._stat_ms, vim.schedule_wrap(function()
    local ok, err = pcall(R.tf_tick, f)
    if not ok and R.tf == f then
      log.warn("tmux redraw fence: " .. tostring(err))
      pcall(R.tf_open, f, "the fence failed")
      R.tf_stop()
    end
  end))
end

-- One round: the answered request while an answer can come here, the quiet one where the library makes objects.
function R.tf_round(f)
  local r = { at = now_ms(), f = f }
  f.last = r.at
  local parts = {}
  R.tf_n = R.tf_n % 0xff + 1
  -- (the limit is the answered kind's while the last round asked for an answer: R.tf_tick)
  f.answerable = false
  if M._apc_answers and R.answers_here() then
    r.qid = R.TF_ANSWERED + R.tf_n
    R.tf_ids[r.qid] = { r = r, kind = "answered" }
    f.answerable = true
    parts[#parts + 1] = tmux_wrap(("\27_Ga=q,i=%d,s=1,v=1,f=24,t=d;AAAA\27\\"):format(r.qid))
  end
  if lib_mode() == "lib" then
    local qid = R.TF_QUIET + R.tf_n
    local name, esc = Job().query(qid, true, nil, true)
    if type(name) == "string" and name ~= "" and type(esc) == "string" then
      r.name = name
      -- (a terminal that answers a q=2 query after all read the object too)
      R.tf_ids[qid] = { r = r, kind = "quiet" }
      parts[#parts + 1] = esc
    end
  end
  if #parts == 0 then return end
  f.rounds[#f.rounds + 1] = r
  M._tfence_rounds = (M._tfence_rounds or 0) + 1
  tty_write(table.concat(parts), "tmux_fence", { prewrapped = true })
end

function R.tf_tick(f)
  if R.tf ~= f then return end
  -- the objects the terminal read: the first in order is the earliest round that passed
  local names = {}
  for _, r in ipairs(f.rounds) do
    if r.name and not r.read then names[#names + 1] = r.name end
  end
  local left = #names > 0 and Job().shm_stat(names) or nil
  if left and left < #names then
    for _, r in ipairs(f.rounds) do
      if r.name and not r.read and Job().shm_stat({ r.name }) == 0 then
        r.read = true
        R.tf_seen(f, r, "quiet", "the terminal read the fence")
        return
      end
    end
  end
  local why = R.tf_skip()
  if why then
    if not f.opened then R.tf_open(f, why) end
    R.tf_stop()
    return
  end
  local now = now_ms()
  if not f.opened and now - f.t0 >= (R.tf_expect_answer(f) and M._tfence_ms or M._tfence_quiet_ms) then
    R.tf_open(f, ("the fence was not seen within %d ms"):format(now - f.t0))
  end
  if R.tf ~= f then return end
  if now - f.t0 >= M._tfence_cap_ms then R.tf_stop(); return end
  if now - f.last >= (f.opened and M._tfence_late_ms or M._tfence_round_ms) then R.tf_round(f) end
end

-- the terminal's answer to a request of a fence (one that has ended takes it and does nothing)
function R.tf_answer(qid)
  local e = R.tf_ids[qid]
  R.tf_ids[qid] = nil
  local f = R.tf
  if not e or not f or e.r.f ~= f then return end
  if e.kind == "quiet" then e.r.read = true end
  R.tf_seen(f, e.r, e.kind, e.kind == "answered" and "the terminal answered the fence" or "the terminal read the fence")
end

-- A round is seen. Before the first picture went: it goes now. After: when the round was written after the picture
-- went (or in the same turn of the loop, after it) and an earlier round of the same kind was not seen (and could have
-- been: an answered one whose answer did not go to another pane), the redraw may still have waited when the picture
-- went, and what was sent since then may have been dropped: it counts as not sent and goes again. A round written
-- before the picture went proves the redraw over by then: nothing is sent again. (Before, such a round seen late sent
-- every picture again: the slow link of the remote matrix on a GitHub runner, whose terminal answered round 75 of 77,
-- written before the limit, after it.)
function R.tf_seen(f, r, kind, how)
  if R.tf ~= f then return end
  local late, dropped, nth = f.opened, false, 0
  local after = late and r.at >= f.opened_at
  for k, x in ipairs(f.rounds) do
    if x == r then nth = k; break end
    if after and ((kind == "answered" and x.qid and not x.void) or (kind == "quiet" and x.name and not x.read)) then dropped = true end
  end
  -- (round: which of the rounds written so far was seen first; the ones before it were dropped or not seen)
  M._tf_last = { how = how, kind = kind, ms = math.floor(now_ms() - f.t0), round = nth, rounds = #f.rounds,
                 late = late or nil, dropped = dropped or nil }
  local opened_at = f.opened_at
  R.tf_stop()
  if not late then
    f.done(true, how)
  elseif dropped then
    M._tf_resent = (M._tf_resent or 0) + 1
    M._forget_uploads(opened_at)
    M._sync_soon()
  end
end

-- the first picture goes without a round seen; the rounds go on
function R.tf_open(f, why)
  if f.opened then return end
  f.opened, f.opened_at = true, now_ms()
  M._tf_last = { how = why, opened = true, ms = math.floor(f.opened_at - f.t0), rounds = #f.rounds }
  f.done(false, why)
end

-- the fence ends: its timer, and the objects no terminal read
function R.tf_stop()
  local f = R.tf
  R.tf = nil
  if not f then return end
  if f.timer then pcall(f.timer.stop, f.timer); pcall(f.timer.close, f.timer) end
  local names = {}
  for _, r in ipairs(f.rounds) do
    if r.name and not r.read then names[#names + 1] = r.name end
  end
  if #names > 0 then pcall(function() Job().unlink(names) end) end
end

-- the terminal's answers go to another pane: what the answered requests in flight would have said goes there
function R.tf_void()
  local f = R.tf
  if not f then return end
  for _, r in ipairs(f.rounds) do
    if r.qid then r.void = true end
  end
end

-- the number of clients tmux shows the pane on changed (image_tmux.lua): with two or more, uploads go direct
function M._tmux_clients(n)
  R.tmux_multi = (n or 0) > 1
end

-- allow-passthrough changed (or was read for the first time: prev nil): off means text mode at once and one message
-- for the session; off to on asks the terminal again, as for a terminal that attaches
function M._tmux_pass(p, prev)
  local before = M.supported()
  R.tmux_pass = p
  if p == "off" and M._in_tmux then
    PR.cancel()
    PR.set(false, nil, R.TMUX_OFF_WHY)
    if M.supported() ~= before then M._refresh_all() end
    if not R.tmux_told and R.identity() ~= "other" then
      R.tmux_told = true
      R.say_tmux_off()
    end
  elseif prev == "off" then
    M._ui_enter()
  end
end

-- is an image asked for (the poll for allow-passthrough on runs while there is one)
function M._has_entries() return next(R.entries) ~= nil end

local aug = vim.api.nvim_create_augroup("jupynvim_image_ui", { clear = true })
vim.api.nvim_create_autocmd("UIEnter", {
  group = aug,
  callback = function() M._ui_changed("enter") end,
})
-- nested: autocmds that scheduled work raises while drain_on_leave and
-- drain_acks wait still fire. (The terminal's answers need no flag: Neovim
-- raises TermResponse as forced, so it runs inside any autocmd.)
vim.api.nvim_create_autocmd("UILeave", {
  group = aug,
  nested = true,
  callback = function()
    -- (the UI that left is shown no more of an upload that is open: it is closed for the ones that stay, and again at
    -- the next attach, R.up.cut)
    R.up.cut("leave")
    drain_on_leave((vim.v.event or {}).chan)
    M._ui_changed("leave")
  end,
})
vim.api.nvim_create_autocmd("VimSuspend", {
  group = aug,
  nested = true,
  callback = function()
    R.up.cut("suspend")  -- (before the writes are held: the close reaches the terminal the shell gets)
    M._suspended = true; drain_acks(true); M._ui_changed("suspend")
  end,
})
vim.api.nvim_create_autocmd("VimLeavePre", {
  group = aug,
  nested = true,
  callback = function()
    R.up.cut("quit")
    M._leaving = true
    -- every shared-memory object and file still named here goes with the editor, and the objects of a
    -- question still in flight, and of the fence of a tmux redraw (R.tf_stop)
    pcall(M._sweep, true)
    pcall(PR.cancel)
    pcall(R.tf_stop)
    drain_acks(true)
  end,
})
vim.api.nvim_create_autocmd("VimResume", {
  group = aug,
  callback = function() M._suspended = false; M._ui_changed("resume") end,
})
-- a --remote-ui client described itself (its pid) just after it attached:
-- on Neovim 0.11 the UIs are looked at again, which asks where it runs
-- (see terminal_ui); nothing else changes here
vim.api.nvim_create_autocmd("ChanInfo", {
  group = aug,
  callback = function()
    if not vim.api.nvim_ui_send then ui_tty_cache = nil; terminal_ui() end
  end,
})
-- the terminal's answers (see frame_room): a marker's (ESC P > | ..., not any
-- other DCS answer: Neovim's own start queries get some); an
-- OSC 11 answer, after which a status answer may not be a frame's, so while
-- frame requests wait a marker settles them; a status answer to a frame's
-- request, ESC [ 0 n or ESC [ 3 n from a terminal that reports a
-- malfunction, which pays nothing while a marker is wanted or on its way.
-- An answer that frees room sends the frame of the gif that has waited
-- longest at once (M._catch_up).
vim.api.nvim_create_autocmd("TermResponse", {
  group = aug,
  callback = function(ev)
    local d = ev.data
    local seq = type(d) == "table" and d.sequence or d
    if type(seq) ~= "string" then return end
    if seq:find("^\27_G") then pcall(M._got_query_answer, seq); return end
    if seq:find("^\27P>|") then
      local was = M._xtversion
      M._xtversion = seq:match("^\27P>|([^\27]*)") or M._xtversion
      do
        local k, nm = R.term.of_name(M._xtversion)
        if k then R.xt_named = { k, "XTVERSION " .. nm } end
      end
      -- what is learned of the cell is kept under the terminal's name, and the name is only known now: the cell
      -- the window gives is learned under it too, so that a resize that leaves two candidates (a short window
      -- with leftover pixels) finds it (G4-004)
      if M._xtversion ~= was and M.read_cell() then M._refresh_all() end
      -- (the terminal's name decides whether pictures are drawn: the question is decided again)
      if M._xtversion ~= was then pcall(R.identity_changed) end
      got_mark()
      return
    end
    if seq:find("^\27%]11;") then
      if (#acks > 0 or #R.up.book > 0) and mark_due == 0 and not M._mark_off then mark_wanted = true; send_marker() end
      return
    end
    if seq ~= "\27[0n" and seq ~= "\27[3n" then return end
    if marking() then return end
    if #acks > 0 then
      -- (the frames' requests before the upload's are answered first)
      got_ack()
      if next(placements) then pcall(M._catch_up) end
    elseif #R.up.book > 0 then
      R.up.answer()
      -- (an answer that comes during a write of the upload's own is taken by the loop that writes.) The next segment
      -- goes; the frames and gifs that waited for the upload go on once its last request is read
      if not R.up.in_send then
        if upload_q[1] then pcall(M._drain_upload_q) end
        if #R.up.book == 0 and not R.up.cur then pcall(M._catch_up) end
      end
    end
  end,
})
vim.api.nvim_create_autocmd({ "WinScrolled", "BufWinEnter", "TabEnter" }, {
  group = aug,
  callback = function()
    if next(placements) then pcall(M._catch_up) end
    pcall(M.sync_view)
  end,
})
-- the window changed size: images in view or near it change with it
vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
  group = aug,
  callback = function(ev)
    if ev.event == "VimResized" and M.read_cell() then M._refresh_all() end
    pcall(M.sync_view)
  end,
})
-- back from another window of the desktop: the display (and so the scale)
-- may be another, and the terminal's cell size may have changed
vim.api.nvim_create_autocmd("FocusGained", {
  group = aug,
  callback = function()
    if M.read_cell() then M._refresh_all() end
    M.ask_scale()
    pcall(M.sync_view)
  end,
})
-- the colour scheme decides which side of a theme-aware SVG shows (D27)
vim.api.nvim_create_autocmd({ "ColorScheme" }, { group = aug, callback = function() M._groups_again(); M._scheme_changed() end })
vim.api.nvim_create_autocmd("OptionSet", { group = aug, pattern = "background", callback = function() M._scheme_changed() end })
vim.api.nvim_create_autocmd("User", { group = aug, pattern = "JupynvimPalette", callback = function() M._scheme_changed() end })

return M
