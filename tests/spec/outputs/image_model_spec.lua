-- The editor's model of image values.
--
-- The backend sends a raster image (PNG, JPEG, GIF, WebP, BMP) in an output's
-- `data` as msgpack bin, so the model holds the image bytes themselves, byte
-- for byte: nothing in the editor may clean, trim or re-join them, and the one
-- place bytes become base64 is Image.b64_of. SVG stays the XML text. One list
-- of image types (Image.MIMES) and one picker (Image.first_image) serve every
-- place that used to spell the types out.
--
-- These checks fail on the tree before the change: its model held base64 text
-- with the whitespace stripped, and each place had its own list of types.

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end
-- a call that may throw (the tree before the change has no such function)
local function try(f, ...)
  local ok, a, b = pcall(f, ...)
  if not ok then return nil, nil, a end
  return a, b
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.env.TERM = "xterm-kitty"
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()

local J      = require("jupynvim")
local NB     = require("jupynvim.notebook")
local Image  = require("jupynvim.notebook.image")
local Render = require("jupynvim.notebook.render")
local CellMode = require("jupynvim.notebook.cellmode")
J.setup({ log_level = "warn", image_renderer = "placeholder" })

local notes = {}
vim.notify = function(m) notes[#notes + 1] = tostring(m) end

package.path = "./tests/lib/outputs/?.lua;" .. package.path
local PNG_FIXTURE = require("png_fixture")

-- ── values ───────────────────────────────────────────────────────────────
-- Raw bytes that look like the images they stand for, with every byte value
-- (white space and NUL included) in the body.
local function every_byte()
  local t = {}
  for i = 0, 255 do t[#t + 1] = string.char(i) end
  return table.concat(t)
end
local BODY = every_byte() .. every_byte()
local PNG = PNG_FIXTURE(160, 120, 1)
local RAW = {
  png  = PNG .. BODY,
  jpeg = "\xff\xd8\xff\xe0\0\x10JFIF\0" .. BODY,
  gif  = "GIF89a\4\0\4\0" .. BODY,
  gif87 = "GIF87a\4\0\4\0" .. BODY,
  webp = "RIFF\x24\0\0\0WEBPVP8 " .. BODY,
  bmp  = "BM\x46\0\0\0\0\0\0\0\x36\0\0\0\x28\0\0\0" .. BODY,
}
local MIME = { png = "image/png", jpeg = "image/jpeg", gif = "image/gif", gif87 = "image/gif", webp = "image/webp", bmp = "image/bmp" }
local SVG = '<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4">\n <rect width="4" height="4"/>\n</svg>\n'

local function w76(s)
  local t = {}
  for i = 1, #s, 76 do t[#t + 1] = s:sub(i, i + 75) end
  return table.concat(t, "\n") .. "\n"
end
local function l76(s)
  local t = {}
  for i = 1, #s, 76 do t[#t + 1] = s:sub(i, i + 75) .. "\n" end
  return t
end

-- ── Image.MIMES and Image.first_image ────────────────────────────────────
chk("Image.MIMES is gif, svg, png, jpeg, webp, bmp in that order",
    vim.deep_equal(Image.MIMES, { "image/gif", "image/svg+xml", "image/png", "image/jpeg", "image/webp", "image/bmp" }),
    vim.inspect(Image.MIMES))

local function pick(data)
  local m, v, err = try(function() return Image.first_image(data) end)
  return m, v, err
end
do
  local m, v = pick({ ["image/png"] = "p", ["image/gif"] = "g", ["image/svg+xml"] = "s" })
  chk("first_image: a gif comes before an svg and a png", m == "image/gif" and v == "g", tostring(m))
  m, v = pick({ ["image/png"] = "p", ["image/svg+xml"] = "s", ["text/plain"] = "t" })
  chk("first_image: an svg comes before a png (as VS Code ranks them)", m == "image/svg+xml" and v == "s", tostring(m))
  m, v = pick({ ["image/bmp"] = "b", ["image/webp"] = "w", ["image/jpeg"] = "j" })
  chk("first_image: jpeg, then webp, then bmp", m == "image/jpeg" and v == "j", tostring(m))
  m, v = pick({ ["image/bmp"] = "b", ["image/webp"] = "w" })
  chk("first_image: webp before bmp", m == "image/webp" and v == "w", tostring(m))
  m, v = pick({ ["image/bmp"] = "b" })
  chk("first_image: a bmp alone", m == "image/bmp" and v == "b", tostring(m))
  m, v = pick({ ["image/png"] = "", ["image/jpeg"] = "j" })
  chk("first_image skips an empty value", m == "image/jpeg" and v == "j", tostring(m))
  m, v = pick({ ["image/png"] = " \n\t\r\n", ["image/gif"] = { "\n", " " } })
  chk("first_image skips a value of white space only", m == nil and v == nil, tostring(m))
  m, v = pick({ ["image/png"] = {}, ["image/gif"] = 5, ["text/plain"] = "t" })
  chk("first_image: nothing for empty, non-string and non-image members", m == nil and v == nil, tostring(m))
  m, v = pick({ ["image/png"] = { "ab\n", "cd\n" } })
  chk("first_image joins a list of lines as they are", m == "image/png" and v == "ab\ncd\n", tostring(v))
  m = pick(nil)
  chk("first_image of nil and of a string is nil", m == nil and pick("image/png") == nil)
end

-- ── normalize_output_data keeps raw bytes ────────────────────────────────
for name, raw in pairs(RAW) do
  local data = { [MIME[name]] = raw, ["text/plain"] = "<img>" }
  try(NB.normalize_output_data, data)
  chk("normalize keeps " .. name .. " bytes byte for byte (white space and NUL inside)",
      data[MIME[name]] == raw, ("%d bytes in, %s out"):format(#raw, type(data[MIME[name]]) == "string" and (#data[MIME[name]] .. " bytes") or type(data[MIME[name]])))
end
do
  local data = { ["image/png"] = " \n\tAB CD\r\n", ["image/gif"] = { "R0lG\n", " x \r\n", "y" } }
  try(NB.normalize_output_data, data)
  chk("normalize does not clean white space off a value", data["image/png"] == " \n\tAB CD\r\n", vim.inspect(data["image/png"]))
  chk("normalize joins a list with no cleaning", data["image/gif"] == "R0lG\n x \r\ny", vim.inspect(data["image/gif"]))
  data = { ["image/svg+xml"] = { "<svg>\n", " <g/>\n", "</svg>" }, ["image/webp"] = { "UklG", "Rg==" },
           ["image/bmp"] = { "BM", "xx" }, ["image/jpeg"] = { "/9j/", "4A==" }, ["text/plain"] = { "a\n", "b" } }
  try(NB.normalize_output_data, data)
  chk("normalize joins svg, webp, bmp and jpeg lists", data["image/svg+xml"] == "<svg>\n <g/>\n</svg>"
      and data["image/webp"] == "UklGRg==" and data["image/bmp"] == "BMxx" and data["image/jpeg"] == "/9j/4A==",
      vim.inspect(data))
  chk("normalize leaves a text member as it is", type(data["text/plain"]) == "table")
  chk("normalize takes nil and a string", pcall(NB.normalize_output_data, nil) and pcall(NB.normalize_output_data, "x"))
  -- A list whose text starts like image bytes is the file's text (the backend
  -- sends text such as GIF89a... as a list so that it is never taken for
  -- bytes): joined it would read as bytes, and Image.b64_of would encode it.
  -- It stays the list it is.
  local gif_text, webp_text, jpeg_text = { "GIF89a\n", " x \r\n", "y" }, { "RIFF", "....WEBP" }, { "\xff\xd8", "\xff" }
  data = { ["image/gif"] = gif_text, ["image/webp"] = webp_text, ["image/jpeg"] = jpeg_text }
  try(NB.normalize_output_data, data)
  chk("normalize keeps a list whose text starts like image bytes", data["image/gif"] == gif_text
      and data["image/webp"] == webp_text and data["image/jpeg"] == jpeg_text, vim.inspect(data))
  chk("and first_image gives its text", select(2, pick({ ["image/gif"] = gif_text })) == "GIF89a\n x \r\ny")
  -- a value that is no text (a list with anything but strings in it, an
  -- object) is no image: it stays as it is, so the save keeps it, and nothing
  -- throws later
  local mixed, mixed2, obj = { "iVBO", { "x" } }, { "R0lG", 7 }, { a = 1 }
  data = { ["image/png"] = mixed, ["image/gif"] = mixed2, ["image/bmp"] = obj, ["image/jpeg"] = "keep" }
  chk("normalize runs on a list with a non-string in it", pcall(NB.normalize_output_data, data))
  chk("and keeps that list and an object as they are, and the rest", data["image/png"] == mixed and data["image/gif"] == mixed2
      and data["image/bmp"] == obj and vim.deep_equal(obj, { a = 1 }) and data["image/jpeg"] == "keep", vim.inspect(data))
  chk("first_image of such a list is nil, with no error",
      select("#", pick({ ["image/png"] = { "a", {} }, ["image/gif"] = { 1, 2 } })) >= 1 and pick({ ["image/png"] = { "a", {} } }) == nil)
  chk("first_image of an object is nil", pick({ ["image/png"] = { a = 1 } }) == nil)
  -- a stand-in whose inline is a list (text that starts like image bytes) gives the list
  local inl = { "GIF89a, not base64" }
  data = { ["image/gif"] = { jnv_ref = { cell_id = "c1", index = 1, mime = "image/gif" }, format = 3, w = 1, h = 1, bytes = 18, sum = "0", inline = inl } }
  try(NB.normalize_output_data, data)
  chk("normalize takes a stand-in's inline list as the member", data["image/gif"] == inl, vim.inspect(data))
end

-- ── Image.b64_of ─────────────────────────────────────────────────────────
local function b64_of(v) return try(function() return Image.b64_of(v) end) end
local function round_trip(label)
  for name, raw in pairs(RAW) do
    local b = b64_of(raw)
    chk(label .. ": " .. name .. " becomes its base64", b == vim.base64.encode(raw),
        type(b) == "string" and (#b .. " chars") or tostring(b))
    chk(label .. ": and decodes back to the bytes", type(b) == "string" and vim.base64.decode(b) == raw)
  end
  local big = RAW.png .. string.rep("\0\xff\n", 1000000)
  local b = b64_of(big)
  chk(label .. ": a 3 MB image", b == vim.base64.encode(big))
end
-- Which path made the base64: the library's B64_ENCODE or vim.base64
local Native = require("jupynvim.native")
local native_calls = 0
do
  local real_call = Native.call
  Native.call = function(kind, ...)
    if kind == Native.KIND.B64_ENCODE then native_calls = native_calls + 1 end
    return real_call(kind, ...)
  end
end
local library = Native.available()
chk("the image library loads here (the spec needs its B64_ENCODE)", library == true, vim.inspect(Native.status()))
round_trip("b64_of")
chk("b64_of encodes raw bytes with the library's B64_ENCODE", native_calls > 0 or not library, native_calls .. " calls")
do
  local was = Image._native_off
  Image._native_off = true
  native_calls = 0
  round_trip("b64_of without the library")
  chk("and with the library off it does not call it", native_calls == 0, native_calls .. " calls")
  Image._native_off = was
end
do
  native_calls = 0
  b64_of(vim.base64.encode(RAW.png))
  b64_of(SVG)
  chk("text is never sent to the library", native_calls == 0, native_calls .. " calls")
end
do
  local text = vim.base64.encode(RAW.png)
  chk("b64_of leaves base64 text as it is", b64_of(text) == text)
  chk("b64_of leaves svg text as it is", b64_of(SVG) == SVG)
  chk("b64_of leaves an empty string as it is", b64_of("") == "")
  -- text that starts like a magic number but is not an image
  for _, s in ipairs({ "BMxyzABCDEFGHIJKLMNOP", "GIF90a....", "RIFF\0\0\0\0WAVE", "\x89PNG\r\n", "\xff\xd8", "iVBORw0KGgo=" }) do
    chk("b64_of leaves " .. vim.inspect(s) .. " as it is", b64_of(s) == s)
  end
  chk("b64_of of nil is nil", b64_of(nil) == nil)
  -- a list is nbformat's form of the file's text (the backend sends image
  -- bytes as one string, never as a list): joined, never encoded
  chk("b64_of joins a list of base64 lines", b64_of({ "aGVs\n", "bG8=\n" }) == "aGVs\nbG8=\n")
  chk("b64_of gives a list that starts like image bytes as its text", b64_of({ RAW.gif:sub(1, 10), RAW.gif:sub(11) }) == RAW.gif)
  -- a value that is no text comes back as it is
  local standin = { jnv_ref = { cell_id = "c1", index = 1, mime = "image/png" }, w = 4, h = 4 }
  local mixed, obj, empty = { "iVBO", 7 }, { a = 1 }, {}
  chk("b64_of gives a stand-in, an object, a list with a non-string and an empty table back as they are",
      b64_of(standin) == standin and b64_of(obj) == obj and b64_of(mixed) == mixed and b64_of(empty) == empty)
  chk("b64_of gives a number and a boolean back as they are", b64_of(12) == 12 and b64_of(true) == true)
end

-- ── one rule of image signatures for the backend and the editor ──────────
-- tests/fixtures/images/signatures.json: the cases the backend's
-- lazy::is_raster is held to (cargo is_raster_gives_every_case_of_the_shared_signatures).
-- The backend sends a member as bytes exactly when they pass, and b64_of
-- encodes exactly such bytes, so neither may differ from the other.
do
  local f = io.open("tests/fixtures/images/signatures.json", "rb")
  local cases = f and vim.json.decode(f:read("*a")).cases or {}
  if f then f:close() end
  chk("the signature cases are there", #cases >= 30, #cases .. " cases")
  local bad = {}
  for _, c in ipairs(cases) do
    local bytes = (c.hex:gsub("%x%x", function(h) return string.char(tonumber(h, 16)) end))
    local magic = Image.raster_magic and Image.raster_magic(bytes)
    local b = b64_of(bytes)
    local encoded = bytes ~= "" and b ~= bytes
    if magic ~= c.raster or encoded ~= c.raster or (c.raster and b ~= vim.base64.encode(bytes)) then
      bad[#bad + 1] = c.name
    end
  end
  chk("raster_magic and b64_of give every signature case as the backend does", #cases > 0 and #bad == 0, table.concat(bad, ", "))
end

-- ── Image.bytes_of: what is written to a file ───────────────────────────
do
  local function bytes_of(v, enc) return try(function() return Image.bytes_of(v, enc) end) end
  local text = vim.base64.encode(RAW.png)
  chk("bytes_of: raw bytes as they are", bytes_of(RAW.png) == RAW.png)
  chk("bytes_of: an svg's text as it is", bytes_of(SVG) == SVG)
  chk("bytes_of: base64 of an image, from a backend that predates the bin transport, is decoded",
      bytes_of(text) == RAW.png and bytes_of(w76(text)) == RAW.png)
  chk("bytes_of: text that is not base64 of an image is returned as it is", bytes_of("hello, world") == "hello, world"
      and bytes_of("QUJD") == "QUJD")
  chk("bytes_of: enc base64 decodes, white space and all", bytes_of(w76(text), "base64") == RAW.png)
  chk("bytes_of: enc base64 of what is not base64 is nil", bytes_of("not base64!", "base64") == nil)
  chk("bytes_of: enc base64 of an svg's base64 gives the XML", bytes_of(vim.base64.encode(SVG), "base64") == SVG)
  chk("bytes_of: a list is joined", bytes_of({ RAW.gif:sub(1, 7), RAW.gif:sub(8) }) == RAW.gif)
  chk("bytes_of: nil is nil", bytes_of(nil) == nil)
end

-- ── the model that comes through the backend ─────────────────────────────
local function write_nb(cells)
  local p = tmp .. "/" .. vim.fn.fnamemodify(vim.fn.tempname(), ":t") .. ".ipynb"
  local f = io.open(p, "w")
  f:write(vim.json.encode({
    cells = cells, nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } },
  }))
  f:close()
  return p
end

local function out_cell(id, data, metadata)
  data["text/plain"] = data["text/plain"] or "<Figure>"
  return {
    cell_type = "code", id = id, metadata = vim.empty_dict(), source = "plot()", execution_count = 1,
    outputs = { { output_type = "display_data", metadata = metadata or vim.empty_dict(), data = data } },
  }
end

-- The open sends an image of more than 4 KiB as a stand-in, and its bytes come
-- when it nears a window (notebook/image_fetch.lua), a moment after the open
-- returns: the checks read the model once nothing is in flight and every image
-- in view or near has its bytes, as image_lazy_spec's settled() does.
local Fetch = require("jupynvim.notebook.image_fetch")
local function landed(buf)
  if next(Fetch._inflight) ~= nil then return false end
  local prefix = tostring(buf) .. "\31"
  for key, e in pairs(Image._registry.entries) do
    if key:sub(1, #prefix) == prefix and e.lazy ~= nil and not e.failed and e.cls ~= nil and e.cls ~= "far" then
      return false
    end
  end
  return true
end

local function open(path)
  local buf = J.open(path)
  vim.wait(5000, function() return NB.get(buf) ~= nil end, 20)
  vim.wait(5000, function() return landed(buf) end, 5)
  return buf
end

local function close(buf)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  for k in pairs(Image._placements) do Image._placements[k] = nil end
end

local function stored(buf, i, mime)
  local nb = NB.get(buf)
  local c = nb and nb.cells[i or 1]
  local o = c and c.outputs and c.outputs[1]
  return o and o.data and o.data[mime or "image/png"]
end

local B64 = vim.base64.encode(RAW.png)
for _, form in ipairs({
  { "one string", B64 },
  { "a string with a newline every 76 characters", w76(B64) },
  { "a list of lines", l76(B64) },
  { "a string with a trailing newline", B64 .. "\n" },
}) do
  local buf = open(write_nb({ out_cell("c1", { ["image/png"] = form[2] }) }))
  local v = stored(buf)
  chk("the model holds the png bytes when the file has " .. form[1], v == RAW.png,
      type(v) == "string" and (#v .. " bytes, starts " .. vim.inspect(v:sub(1, 12))) or type(v))
  close(buf)
end
for _, name in ipairs({ "jpeg", "gif", "webp", "bmp" }) do
  local buf = open(write_nb({ out_cell("c1", { [MIME[name]] = vim.base64.encode(RAW[name]) }) }))
  local v = stored(buf, 1, MIME[name])
  chk("the model holds the " .. name .. " bytes", v == RAW[name], type(v) == "string" and (#v .. " bytes") or type(v))
  close(buf)
end
do
  local buf = open(write_nb({ out_cell("c1", { ["image/svg+xml"] = SVG }), out_cell("c2", { ["image/svg+xml"] = { SVG:sub(1, 50), SVG:sub(51) } }) }))
  chk("an svg is the XML text", stored(buf, 1, "image/svg+xml") == SVG)
  chk("an svg given as lines is joined", stored(buf, 2, "image/svg+xml") == SVG, vim.inspect(stored(buf, 2, "image/svg+xml")))
  close(buf)
end

-- ── what the editor holds goes back to the file's text ───────────────────
-- Every member of an image type, as a real open gives it to the editor (and
-- after the fetch of each stand-in), passes Image.b64_of back to the file's
-- value: its text with the blanks aside, or, for a value that is no text, the
-- value itself. That is what a write of the editor's copy (the restore after a
-- backend crash, the writer when no backend is left) sends to the file. The
-- images themselves still come as bytes.
local function strip(s) return (s:gsub("[ \t\n\v\f\r]", "")) end
do
  local FIX = "tests/fixtures/images/"
  local function rd(name) local f = assert(io.open(FIX .. name, "rb")); local d = f:read("*a"); f:close(); return d end
  local function b64f(name) return vim.base64.encode(rd(name)) end
  local plot, pal = b64f("plot.png"), b64f("pal.png")
  -- base64 that is no canonical text of its bytes: its padding cut, and a stray bit in its last character
  local odd = RAW.png
  while #odd % 3 ~= 1 do odd = odd .. "x" end
  local odd_b64 = vim.base64.encode(odd)
  local unpadded = odd_b64:gsub("=+$", "")
  local B64C = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  local last = B64C:find(unpadded:sub(-1), 1, true)
  local stray = unpadded:sub(1, -2) .. B64C:sub(last + 1, last + 1) .. "=="
  local svg_lines = {}
  for l in rd("shapes.svg"):gmatch("[^\n]*\n?") do if l ~= "" then svg_lines[#svg_lines + 1] = l end end
  -- { name, mime, value in the file, the bytes the editor holds for an image (nil: text) }
  local forms = {
    { "png big, one string", "image/png", plot .. "\n", rd("plot.png") },
    { "png big, a list of lines", "image/png", l76(plot), rd("plot.png") },
    { "png small, one string", "image/png", pal .. "\n", rd("pal.png") },
    { "png small, a list of lines", "image/png", l76(pal), rd("pal.png") },
    { "jpeg", "image/jpeg", b64f("photo.jpg") .. "\n", rd("photo.jpg") },
    { "webp", "image/webp", b64f("still.webp") .. "\n", rd("still.webp") },
    { "bmp", "image/bmp", b64f("bmp24.bmp") .. "\n", rd("bmp24.bmp") },
    { "gif", "image/gif", b64f("anim.gif") .. "\n", rd("anim.gif") },
    { "svg small, one string", "image/svg+xml", rd("shapes.svg") },
    { "svg small, a list of lines", "image/svg+xml", svg_lines },
    { "svg big", "image/svg+xml", rd("mpl_scatter.svg") },
    { "png member that is base64 of no image (hello)", "image/png", "aGVsbG8=" },
    { "png member that is base64 of bytes that are no UTF-8 and no image", "image/png", "AAEC/w==" },
    { "png member that is no base64", "image/png", "this is not base64!!" },
    { "a list of base64 lines of no image", "image/jpeg", { "aGVs\n", "bG8=\n" } },
    { "png base64 with its padding cut", "image/png", unpadded },
    { "png base64 with a stray bit", "image/png", stray },
    { "gif member whose text starts like gif bytes", "image/gif", "GIF89a, not base64" },
    { "gif member whose text starts like gif bytes and is base64", "image/gif", "GIF87aAA" },
    { "webp member whose text starts like webp bytes", "image/webp", "RIFFAAAAWEBP" },
    { "bmp member whose text starts like bmp bytes", "image/bmp", "BM\26\0\0\0\0\0\0\0\26\0\0\0\12\0\0\0 and text" },
    { "png member that is an object", "image/png", { a = 1, b = "QUJD" } },
    { "png member that is a list with a number in it", "image/png", { "iVBO", 7 } },
    { "png member that is a number", "image/png", 12 },
  }
  local cells = {}
  for i, c in ipairs(forms) do cells[i] = out_cell("c" .. i, { [c[2]] = c[3] }) end
  local buf = open(write_nb(cells))
  local nb = NB.get(buf)
  -- every stand-in fetched, as one near a window would be
  local waiting = 0
  for i, c in ipairs(forms) do
    local v = nb and nb.cells[i].outputs[1].data[c[2]]
    if Image.is_lazy(v) then
      waiting = waiting + 1
      Fetch.get(buf, v, function() waiting = waiting - 1 end)
    end
  end
  vim.wait(10000, function() return waiting == 0 end, 5)
  chk("every stand-in of the forms notebook is fetched", nb ~= nil and waiting == 0, waiting .. " left")
  for i, c in ipairs(forms) do
    local v = nb and nb.cells[i].outputs[1].data[c[2]]
    local got = b64_of(v)
    local file = c[3]
    local ok
    if type(file) == "table" and vim.islist(file) and Image.text_of(file) then
      ok = type(got) == "string" and strip(got) == strip(Image.text_of(file))
    elseif type(file) == "string" then
      ok = type(got) == "string" and strip(got) == strip(file)
    else
      ok = vim.deep_equal(got, file)
    end
    chk("b64_of of the editor's value is the file's: " .. c[1], ok,
        ("editor holds %s, b64_of gives %s"):format(type(v) == "string" and (#v .. " bytes " .. vim.inspect(v:sub(1, 12))) or vim.inspect(v),
          type(got) == "string" and vim.inspect(got:sub(1, 16)) or vim.inspect(got)))
    if c[4] then
      chk("and the editor holds the bytes of the " .. c[1], v == c[4], type(v) == "string" and (#v .. " bytes") or type(v))
    end
  end
  close(buf)
end

-- ── every place the transport converts comes back ───────────────────────
-- The backend sends an image as bytes in every map named data, at any depth,
-- not only in a cell's outputs: in an Output widget's outputs (a saved widget
-- state at the open, a live model's events) and in a map named data inside
-- metadata. tests/fixtures/images/transport_places.json lists the places
-- (cargo the_places_sent_as_bin_are_the_shared_list holds the backend to it).
-- A real open carries that list in the notebook's metadata, in a cell's
-- metadata and, with a saved Output widget, in the widget state; the values
-- the editor gets there pass Image.file_form back to the file's value
-- exactly. That is what the editor's copy must be when it leaves the editor as
-- the notebook's own (a restore's model, a file the editor writes itself): a
-- raw image there reaches the backend as a string that is no UTF-8, which it
-- saves as "", and the editor's own write puts the bytes into the JSON.
do
  local FIXF = "tests/fixtures/images/"
  local spec = vim.json.decode(table.concat(vim.fn.readfile(FIXF .. "transport_places.json"), "\n"))
  local rf = assert(io.open(FIXF .. spec.image, "rb"))
  local raw = rf:read("*a")
  rf:close()
  local text = vim.base64.encode(raw)
  local function subst(v)
    if v == "@PNG" then return text end
    if type(v) ~= "table" then return v end
    local out = setmetatable({}, getmetatable(v))
    for k, x in pairs(v) do out[k] = subst(x) end
    return out
  end
  local function step(k) return type(k) == "number" and k + 1 or k end
  local function get_at(t, path)
    for _, k in ipairs(path) do t = t[step(k)] end
    return t
  end
  local function set_at(t, path, x)
    for i = 1, #path - 1 do t = t[step(path[i])] end
    t[step(path[#path])] = x
  end
  local value = subst(spec.value)
  -- what the editor gets: the image's bytes at each bin place, a list of the
  -- one string at each list place, every other value as the file has it
  local held = vim.deepcopy(value)
  for _, p in ipairs(spec.bin) do set_at(held, p, raw) end
  for _, p in ipairs(spec.list) do set_at(held, p, { get_at(value, p) }) end

  local STATE = "application/vnd.jupyter.widget-state+json"
  local VIEW = "application/vnd.jupyter.widget-view+json"
  local wouts = {
    { output_type = "display_data", metadata = vim.empty_dict(),
      data = { ["image/png"] = text, ["image/gif"] = "aGVsbG8=", ["image/webp"] = "GIF89a, not base64",
               ["text/plain"] = "<Figure>" } },
  }
  local file = {
    nbformat = 4, nbformat_minor = 5,
    metadata = {
      kernelspec = { name = "python3", display_name = "P", language = "python" },
      places = value,
      widgets = { [STATE] = { version_major = 2, version_minor = 0, state = { o1 = {
        model_name = "OutputModel", model_module = "@jupyter-widgets/output", model_module_version = "1.0.0",
        state = { _model_name = "OutputModel", outputs = wouts } } } } },
    },
    cells = { { cell_type = "code", id = "w1", metadata = { places = value }, source = "out", execution_count = 1,
                outputs = { { output_type = "display_data", metadata = vim.empty_dict(),
                              data = { [VIEW] = { version_major = 2, version_minor = 0, model_id = "o1" },
                                       ["text/plain"] = "Output()" } } } } },
  }
  local p = tmp .. "/places.ipynb"
  local f = io.open(p, "w")
  f:write(vim.json.encode(file))
  f:close()
  local function shown(v)
    return vim.inspect(v, { process = function(x)
      if type(x) == "string" and #x > 24 then return x:sub(1, 12):gsub("[^%w%p ]", "?") .. "..(" .. #x .. ")" end
      return x
    end })
  end

  local cl = J._ensure_client()
  local err, res = cl:call_sync("open", { path = p }, 10000)
  local snap = res and res.snapshot
  chk("the places notebook opens", err == nil and type(snap) == "table", tostring(err))
  local md = snap and snap.metadata or {}
  local cmd = snap and snap.cells and snap.cells[1] and snap.cells[1].metadata or {}
  -- what the transport gives the editor: bytes at exactly the shared places
  chk("the notebook's metadata reaches the editor with the image's bytes at exactly the shared places",
      vim.deep_equal(md.places, held), shown(md.places))
  chk("and so does a cell's metadata", vim.deep_equal(cmd.places, held), shown(cmd.places))
  -- (the open gives the widget state as the snapshot's own list, not in the
  -- metadata: Notebook:to_model puts the mirror's export back, checked below)
  local back = try(function() return Image.file_form(md) end)
  chk("Image.file_form of the notebook's metadata is the file's metadata",
      md.widgets == nil and vim.deep_equal(back, { kernelspec = file.metadata.kernelspec, places = value }), shown(back))
  local cback = try(function() return Image.file_form(cmd) end)
  chk("Image.file_form of the cell's metadata is the file's", vim.deep_equal(cback, file.cells[1].metadata), shown(cback))
  chk("and the editor's own tables still hold the bytes",
      vim.deep_equal(md.places, held) and vim.deep_equal(cmd.places, held))
  chk("a part with nothing to give back is the editor's own table, not a copy",
      type(back) == "table" and back.places ~= nil and rawequal(back.kernelspec, md.kernelspec)
        and rawequal(back.places["an image type outside data"], md.places["an image type outside data"])
        and rawequal(back.places["a map named data in a list"], md.places["a map named data in a list"])
        and not rawequal(back.places, md.places))

  -- the saved Output widget: the mirror holds its image as bytes, and its export
  -- (what Notebook:to_model puts in the widget state) passes back to the file's
  local W = require("jupynvim.notebook.widgets")
  local wbuf = vim.api.nvim_create_buf(false, true)
  local sid = res and res.session_id
  if sid then NB.create(wbuf, p, sid, snap) end
  local e = sid and W.get(sid, "o1")
  local live = e and type(e.state) == "table" and type(e.state.outputs) == "table" and e.state.outputs[1]
  chk("the saved Output widget's image is held as its bytes", live and live.data["image/png"] == raw,
      shown(live and live.data))
  local exported
  for _, m in ipairs(sid and W.export(sid) or {}) do
    if m.model_id == "o1" then exported = m end
  end
  local eback = exported and try(function() return Image.file_form(exported) end)
  chk("Image.file_form of the widget's export gives the file's outputs",
      type(eback) == "table" and vim.deep_equal(eback.state.outputs, wouts), shown(eback and eback.state))
  chk("and the mirror still holds the bytes", live and live.data["image/png"] == raw)

  -- a stand-in carries its small image in inline the same way
  local sref = { jnv_ref = { cell_id = "c1", index = 1, mime = "image/png" }, sum = "0123456789abcdef", width = 4, height = 4 }
  local with_inline = vim.tbl_extend("force", sref, { inline = raw })
  local sb = try(function() return Image.file_form({ data = { ["image/png"] = with_inline, ["image/gif"] = sref } }) end)
  chk("a stand-in's inline image comes back as text, its reference as it was",
      type(sb) == "table" and sb.data["image/png"].inline == text and vim.deep_equal(sb.data["image/png"].jnv_ref, sref.jnv_ref)
        and with_inline.inline == raw, shown(sb))
  chk("a stand-in with no inline is the same table", type(sb) == "table" and rawequal(sb.data["image/gif"], sref))

  if sid then
    NB.remove(wbuf)
    cl:call_sync("close", { session_id = sid }, 5000)
  end
  pcall(vim.api.nvim_buf_delete, wbuf, { force = true })
end
-- ── :JupynvimSaveImage writes the bytes ──────────────────────────────────
-- the cursor on the first line of the nth cell, whose buffer is current
local function at_cell(buf, nth)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  for l = 1, vim.api.nvim_buf_line_count(buf) do
    local id = nb:cell_at_line(l)
    if id and nb:get_cell(id) == nb.cells[nth or 1] then vim.api.nvim_win_set_cursor(0, { l, 0 }); return end
  end
end

local function save(buf, nth)
  at_cell(buf, nth)
  local out = tmp .. "/saved_" .. buf .. "_" .. (nth or 1) .. ".bin"
  os.remove(out)
  notes = {}
  J.save_image(buf, out)
  local f = io.open(out, "rb")
  local got = f and f:read("*a")
  if f then f:close() end
  return got
end

for name, raw in pairs(RAW) do
  local buf = open(write_nb({ out_cell("c1", { [MIME[name]] = w76(vim.base64.encode(raw)) }) }))
  local got = save(buf)
  chk(":JupynvimSaveImage writes the exact " .. name .. " bytes", got == raw,
      got and (#got .. " bytes of " .. #raw) or "no file; " .. table.concat(notes, " | "))
  close(buf)
end
-- An image whose base64 the backend sends as its text (its padding cut, or a
-- stray bit in its last character: bytes would come back as other text) is
-- read by the image library as it is, and saved decoded.
do
  local odd = RAW.png
  while #odd % 3 ~= 1 do odd = odd .. "x" end
  local canon = vim.base64.encode(odd)
  local unpadded = canon:gsub("=+$", "")
  local B64C = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  local last = B64C:find(unpadded:sub(-1), 1, true)
  local stray = unpadded:sub(1, -2) .. B64C:sub(last + 1, last + 1) .. "=="
  local Job = require("jupynvim.notebook.image_job")
  for _, t in ipairs({ { "its padding cut", unpadded }, { "a stray bit", stray } }) do
    local buf = open(write_nb({ out_cell("c1", { ["image/png"] = t[2] }) }))
    chk("a png whose base64 has " .. t[1] .. " is held as the file's text", stored(buf) == t[2], type(stored(buf)))
    local info = try(Job.probe, stored(buf), "auto", "image/png")
    chk("and the image library reads it", type(info) == "table" and info.w == 160 and info.h == 120, vim.inspect(info))
    local got = save(buf)
    chk("and :JupynvimSaveImage writes its bytes", got == odd, got and (#got .. " bytes of " .. #odd) or "no file; " .. table.concat(notes, " | "))
    close(buf)
  end
end
do
  local buf = open(write_nb({ out_cell("c1", { ["image/svg+xml"] = SVG }), out_cell("c2", { ["image/svg+xml"] = l76(SVG) }) }))
  chk("an output svg is written as the XML", save(buf, 1) == SVG)
  close(buf)
  -- a model that holds base64 text, as a backend from before the bin transport
  -- leaves it, still saves the image
  buf = open(write_nb({ out_cell("c1", { ["image/png"] = "x" }) }))
  NB.get(buf).cells[1].outputs[1].data["image/png"] = w76(B64)
  chk("an output that holds base64 text (an older backend) saves the decoded bytes", save(buf) == RAW.png)
  close(buf)
  -- a markdown data URI is base64 whatever its type, so it is decoded
  buf = open(write_nb({ {
    cell_type = "markdown", id = "m1", metadata = vim.empty_dict(),
    source = "![p](data:image/png;base64," .. w76(B64) .. ")\n",
  } }))
  chk("a markdown data URI is written decoded", save(buf) == RAW.png)
  close(buf)
  buf = open(write_nb({ {
    cell_type = "markdown", id = "m1", metadata = vim.empty_dict(),
    source = "![s](data:image/svg+xml;base64," .. vim.base64.encode(SVG) .. ")\n",
  } }))
  chk("and a markdown base64 svg is written as its XML", save(buf) == SVG)
  close(buf)
  -- the default name carries the type's extension
  local default
  local real_input = vim.fn.input
  vim.fn.input = function(o) default = type(o) == "table" and o.default or nil; return "" end
  for name, ext in pairs({ bmp = "bmp", webp = "webp", jpeg = "jpg", gif = "gif", png = "png" }) do
    buf = open(write_nb({ out_cell("c1", { [MIME[name]] = vim.base64.encode(RAW[name]) }) }))
    default = nil
    at_cell(buf, 1)
    J.save_image(buf)
    chk("the default file name of a " .. name .. " ends in ." .. ext, default ~= nil and default:match("%." .. ext .. "$") ~= nil, tostring(default))
    close(buf)
  end
  vim.fn.input = real_input
  -- png and svg in one output: the one first_image picks, whatever pairs() gives
  local both = out_cell("c1", { ["image/png"] = B64, ["image/svg+xml"] = SVG })
  buf = open(write_nb({ both }))
  local real_pairs = pairs
  pairs = function(t)
    if type(t) == "table" and t["image/png"] and t["image/svg+xml"] then
      local keys = {}
      for k in next, t do keys[#keys + 1] = k end
      table.sort(keys, function(x, y) return x < y end)
      local i = 0
      return function() i = i + 1; if keys[i] then return keys[i], t[keys[i]] end end
    end
    return real_pairs(t)
  end
  local saved = save(buf)
  pairs = real_pairs
  chk("an output with png and svg saves the svg, the one that shows", saved == SVG)
  close(buf)
end

-- ── image_outputs: the types, the value and the metadata ─────────────────
do
  local meta = { ["image/png"] = { width = 300, height = 200 } }
  local buf = open(write_nb({
    out_cell("c1", { ["image/png"] = B64 }, meta),
    out_cell("c2", { ["image/svg+xml"] = SVG }),
    out_cell("c3", { ["image/webp"] = vim.base64.encode(RAW.webp) }),
    out_cell("c4", { ["image/bmp"] = vim.base64.encode(RAW.bmp) }),
    out_cell("c5", { ["image/png"] = B64, ["image/gif"] = vim.base64.encode(RAW.gif), ["image/svg+xml"] = SVG }),
    out_cell("c6", { ["image/png"] = "" }),
  }))
  local nb = NB.get(buf)
  local function list(i) return (try(Render._image_outputs, nb, nb.cells[i])) or {} end
  local l = list(1)
  chk("image_outputs: a png output carries the bytes as src", l[1] and l[1].src == RAW.png and l[1].mime == "image/png",
      vim.inspect(l[1] and { mime = l[1].mime, src = type(l[1].src) }))
  chk("image_outputs: and the output's metadata for its type", l[1] and type(l[1].meta) == "table" and l[1].meta.width == 300 and l[1].meta.height == 200,
      vim.inspect(l[1] and l[1].meta))
  l = list(2)
  chk("image_outputs: an svg output is listed with its XML", l[1] and l[1].src == SVG and l[1].mime == "image/svg+xml")
  chk("image_outputs: a webp output is listed", (list(3)[1] or {}).mime == "image/webp")
  chk("image_outputs: a bmp output is listed", (list(4)[1] or {}).mime == "image/bmp")
  chk("image_outputs: a gif wins over an svg and a png", (list(5)[1] or {}).mime == "image/gif")
  chk("image_outputs: an empty value is no image", #list(6) == 0)
  chk("image_outputs: no meta when the output has none", (list(2)[1] or {}).meta == nil, vim.inspect((list(2)[1] or {}).meta))
  close(buf)
end

-- ── an Output widget's images: the same types, bytes and metadata ────────
do
  local VIEW = "application/vnd.jupyter.widget-view+json"
  local STATE = "application/vnd.jupyter.widget-state+json"
  local function output_widget(model_id, outs)
    return { model_name = "OutputModel", model_module = "@jupyter-widgets/output", model_module_version = "1.0.0",
             state = { _model_name = "OutputModel", _model_module = "@jupyter-widgets/output", outputs = outs } }
  end
  local nested = {
    { output_type = "display_data", metadata = { ["image/webp"] = { width = 200, height = 100 } },
      data = { ["image/webp"] = vim.base64.encode(RAW.webp), ["text/plain"] = "<Figure>" } },
    { output_type = "display_data", metadata = vim.empty_dict(), data = { ["image/svg+xml"] = SVG, ["text/plain"] = "<svg>" } },
  }
  local p = tmp .. "/widget.ipynb"
  local f = io.open(p, "w")
  f:write(vim.json.encode({
    cells = { { cell_type = "code", id = "w1", metadata = vim.empty_dict(), source = "out", execution_count = 1,
                outputs = { { output_type = "display_data", metadata = vim.empty_dict(),
                              data = { [VIEW] = { version_major = 2, version_minor = 0, model_id = "o1" }, ["text/plain"] = "Output()" } } } } },
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" },
                 widgets = { [STATE] = { version_major = 2, version_minor = 0, state = { o1 = output_widget("o1", nested) } } } },
  }))
  f:close()
  local buf = open(p)
  local nb = NB.get(buf)
  local l = (try(Render._image_outputs, nb, nb.cells[1])) or {}
  chk("an Output widget's webp is listed with its bytes and its metadata",
      l[1] and l[1].mime == "image/webp" and l[1].src == RAW.webp and type(l[1].meta) == "table" and l[1].meta.width == 200,
      vim.inspect(l[1] and { mime = l[1].mime, src = type(l[1].src), meta = l[1].meta }))
  chk("and its svg, after it", l[2] and l[2].mime == "image/svg+xml" and l[2].src == SVG and l[2].meta == nil,
      vim.inspect(l[2] and { mime = l[2].mime, meta = l[2].meta }))
  close(buf)
end

-- ── the other places that list image types ───────────────────────────────
do
  local buf = open(write_nb({
    { cell_type = "markdown", id = "m0", metadata = vim.empty_dict(), source = "intro\n" },
    out_cell("c1", { ["image/svg+xml"] = SVG, ["text/plain"] = "<graphviz.graphs.Digraph object at 0x10f2a3b50>" }),
    out_cell("c2", { ["image/webp"] = vim.base64.encode(RAW.webp), ["text/plain"] = "<Figure size 640x480 with 1 Axes>" }),
    { cell_type = "code", id = "c3", metadata = vim.empty_dict(), source = "1", execution_count = 1,
      outputs = { { output_type = "execute_result", execution_count = 1, metadata = vim.empty_dict(), data = { ["text/plain"] = "1" } } } },
    out_cell("c4", { ["image/bmp"] = vim.base64.encode(RAW.bmp) }),
  }))
  local nb = NB.get(buf)
  local o = nb.cells[2].outputs[1]
  chk("an svg output hides the repr text behind it", NB._result_text(o) == "", vim.inspect(NB._result_text(o)))
  chk("and so does a webp output", NB._result_text(nb.cells[3].outputs[1]) == "", vim.inspect(NB._result_text(nb.cells[3].outputs[1])))
  chk("a text output shows its text", NB._result_text(nb.cells[4].outputs[1]) == "1")
  -- jump to the next cell that holds an image
  vim.api.nvim_set_current_buf(buf)
  local function cell_at_cursor()
    local idx = CellMode.cell_idx_at(buf, vim.api.nvim_win_get_cursor(0)[1])
    return nb.cells[idx or 0] and nb.cells[idx].id
  end
  CellMode.goto_cell(buf, 1)
  J.jump_image(buf, 1)
  chk("]i reaches an svg cell", cell_at_cursor() == "c1", tostring(cell_at_cursor()))
  J.jump_image(buf, 1)
  chk("]i then reaches a webp cell", cell_at_cursor() == "c2", tostring(cell_at_cursor()))
  J.jump_image(buf, 1)
  chk("]i skips the text cell and reaches a bmp cell", cell_at_cursor() == "c4", tostring(cell_at_cursor()))
  J.jump_image(buf, -1)
  J.jump_image(buf, -1)
  chk("[i goes back to the svg cell", cell_at_cursor() == "c1", tostring(cell_at_cursor()))
  -- a hidden output says what it holds: an svg is an image
  CellMode.goto_cell(buf, 2)
  J.toggle_output_hidden(buf)
  local r = CellMode.ranges(buf)[2]
  local rows = r.out_sep and vim.api.nvim_buf_get_lines(buf, r.out_sep + 1, r.out_stop, false) or nil
  chk("a hidden svg output counts as an image", rows and rows[1] == ("  %s output hidden (1 image)"):format(NB.OUT_TRUNC_MARK),
      vim.inspect(rows))
  close(buf)
end

-- ── the cached output rows see an image appear ──────────────────────────
-- A cell's output rows are cached under a key made of the lengths and kinds of
-- its outputs; the key says whether an output holds an image, because an image
-- hides the figure repr next to it. An svg is such an image.
do
  local buf = open(write_nb({ out_cell("c1", { ["text/plain"] = "<Figure size 640x480 with 1 Axes>" }) }))
  local nb = NB.get(buf)
  local function rows()
    local r = CellMode.ranges(buf)[1]
    return r.out_sep and vim.api.nvim_buf_get_lines(buf, r.out_sep + 1, r.out_stop, false) or {}
  end
  chk("a figure repr with no image shows its text", table.concat(rows(), "\n"):find("Figure size", 1, true) ~= nil,
      vim.inspect(rows()))
  nb.cells[1].outputs[1].data["image/svg+xml"] = SVG   -- no revision bump: only the key can tell
  J._apply_output_sync(nb, { c1 = true })
  chk("an svg added to the output hides the repr (the cache key sees it)",
      table.concat(rows(), "\n"):find("Figure size", 1, true) == nil, vim.inspect(rows()))
  close(buf)
end

-- ── no hard-coded list is left ───────────────────────────────────────────
do
  -- a list spelled out: two image types quoted one after the other, or a set entry of one (a name that holds a
  -- list derived from Image.MIMES, as ipynb.lua's B64_IMAGE, is no list, nor is a map of each type to its number)
  local T = "image/(png|jpeg|gif|webp|bmp|svg\\+xml)"
  local out = vim.fn.systemlist({ "grep", "-rnE", '"' .. T .. '", *"' .. T .. '"|\\["' .. T .. '"\\] *= *true|IMAGE_MIMES', "lua" })
  local elsewhere = {}
  for _, l in ipairs(out) do
    if not l:find("^lua/jupynvim/notebook/image%.lua:") then elsewhere[#elsewhere + 1] = l end
  end
  chk("no image type list is spelled out outside Image.MIMES", #elsewhere == 0, table.concat(elsewhere, " | "))
end

vim.fn.delete(tmp, "rf")

if fails == 0 then
  io.write("\nALL IMAGE-MODEL CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nIMAGE-MODEL: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
