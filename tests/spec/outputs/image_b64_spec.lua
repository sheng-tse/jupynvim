-- Image base64 as real notebooks store it, and what rendering it may cost.
--
-- Older Jupyter stacks and Colab write image/png with a trailing newline,
-- base64.encodebytes wraps it every 76 characters, and nbformat allows a list
-- of strings. Both decoders reject whitespace, so none of these rendered or
-- saved. The cleaning has to happen once, where outputs enter the model:
-- render runs per keystroke, and a pattern scan of every image on every call
-- is the kind of cost v0.4.5 just took out of the render path.
--
-- Two older bugs sit on the same path and are covered here too. A jpeg or gif
-- was stored as its converted png, so the cache never matched and the
-- conversion ran again on every render; and a fallback stored a renderer that
-- never matched the one asked for, so every render scheduled another one,
-- forever. The library decodes a jpeg once and no process is started.

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
-- A Kitty terminal whose "tty" is a plain file: the backend writes the
-- graphics escapes there, so transmits succeed or fail exactly as they would
-- on screen, headless.
vim.env.TERM = "xterm-kitty"
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()

local J      = require("jupynvim")
local NB     = require("jupynvim.notebook")
local Image  = require("jupynvim.notebook.image")
local Render = require("jupynvim.notebook.render")
J.setup({ log_level = "warn", image_renderer = "placeholder" })
-- the images are the library's (PNG, JPEG, the rest), as in a real session
chk("the library is loaded for this spec", require("jupynvim.native").load())

local notes = {}
vim.notify = function(m) notes[#notes + 1] = tostring(m) end

package.path = "./tests/lib/outputs/?.lua;" .. package.path
local PNG = vim.base64.encode(require("png_fixture")(160, 120, 1))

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

local function image_cell(id, mime, v)
  return {
    cell_type = "code", id = id, metadata = vim.empty_dict(), source = "plot()",
    execution_count = 1,
    outputs = { { output_type = "display_data", metadata = vim.empty_dict(),
                  data = { [mime] = v, ["text/plain"] = "<Figure>" } } },
  }
end

local function open(path)
  local buf = J.open(path)
  vim.wait(3000, function() return NB.get(buf) ~= nil end, 20)
  return buf
end

-- the first output of cell c1 in `buf`
local function C1(buf) return Image.output_key(Image.output_owner(buf, "c1"), 1) end

-- the image of a key once it is in the terminal (state up), else what there is
local function placement(key, ms)
  vim.wait(ms or 3000, function() local p = Image._placements[key]; return p ~= nil and p.state == "up" end, 20)
  return Image._placements[key]
end

local function save_bytes(buf)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  for l = 1, vim.api.nvim_buf_line_count(buf) do
    if nb:cell_at_line(l) then vim.api.nvim_win_set_cursor(0, { l, 0 }); break end
  end
  local out = tmp .. "/saved_" .. buf .. ".bin"
  os.remove(out)
  J.save_image(buf, out)
  local f = io.open(out, "rb")
  local got = f and f:read("*a")
  if f then f:close() end
  return got
end

local function close(buf)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  for k in pairs(Image._placements) do Image._placements[k] = nil end
end

-- ── whitespace in code-cell image data ──────────────────────────────────
local RAW = vim.base64.decode(PNG)
for _, v in ipairs({
  { "trailing newline", PNG .. "\n" },
  { "crlf", PNG .. "\r\n" },
  { "wrapped at 76 as one string", w76(PNG) },
  { "wrapped at 76 as a list", l76(PNG) },
}) do
  local label, value = v[1], v[2]
  local buf = open(write_nb({ image_cell("c1", "image/png", value) }))
  local p = placement(C1(buf))
  chk(label .. ": the image is transmitted", p and p.renderer == "placeholder",
      p and ("renderer " .. tostring(p.renderer)) or "no placement")
  -- the backend sends the image's bytes (msgpack bin), whatever shape the file
  -- stored its base64 in
  local stored = NB.get(buf).cells[1].outputs[1].data["image/png"]
  chk(label .. ": the model holds the image bytes", stored == RAW,
      type(stored) .. " of length " .. (type(stored) == "string" and #stored or #stored))
  chk(label .. ": :JupynvimSaveImage writes the original bytes", save_bytes(buf) == RAW)
  close(buf)
end

do
  local buf = open(write_nb({ image_cell("c1", "image/png", "\n") }))
  vim.wait(500)
  chk("whitespace-only data renders nothing", Image._placements[C1(buf)] == nil)
  notes = {}
  chk("whitespace-only data saves nothing", save_bytes(buf) == nil)
  chk("whitespace-only data says there is no image",
      table.concat(notes, " "):find("no image", 1, true) ~= nil, table.concat(notes, " | "))
  close(buf)
end

do
  local buf = open(write_nb({ {
    cell_type = "markdown", id = "m1", metadata = vim.empty_dict(),
    source = "# pic\n\n![p](data:image/png;base64," .. w76(PNG) .. ")\n",
  } }))
  chk("a wrapped markdown data URI renders", placement("m1_md_1") ~= nil)
  close(buf)
end

-- ── saving: which bytes land in the file ─────────────────────────────────
do
  local SVG = '<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"><rect width="4" height="4"/></svg>'
  local function svg_cell(v)
    return { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = "svg()",
             execution_count = 1, outputs = { { output_type = "display_data",
             metadata = vim.empty_dict(), data = { ["image/svg+xml"] = v } } } }
  end
  -- nbformat stores an output's svg as the XML itself, as one string or as lines
  local buf = open(write_nb({ svg_cell(SVG) }))
  chk("a code cell's svg saves as the XML it is", save_bytes(buf) == SVG)
  close(buf)
  buf = open(write_nb({ svg_cell({ SVG:sub(1, 40), SVG:sub(41) }) }))
  chk("and so does one stored as a list of lines", save_bytes(buf) == SVG)
  close(buf)
  -- an output carrying both: the svg (Image.MIMES ranks it before the png, as
  -- VS Code does), every time, not whichever pairs() gave
  local both = image_cell("c1", "image/png", PNG)
  both.outputs[1].data["image/svg+xml"] = SVG
  buf = open(write_nb({ both }))
  -- pairs() order differs between runs, so make it hand over the svg first:
  -- a picker that walks pairs() then fails every time, not half the time
  local real_pairs = pairs
  pairs = function(t)
    if type(t) == "table" and t["image/png"] and t["image/svg+xml"] then
      local keys = {}
      for k in next, t do keys[#keys + 1] = k end
      table.sort(keys, function(x, y) return x > y end)
      local i = 0
      return function() i = i + 1; if keys[i] then return keys[i], t[keys[i]] end end
    end
    return real_pairs(t)
  end
  local saved = save_bytes(buf)
  pairs = real_pairs
  chk("an output with png and svg saves the svg, the one that shows", saved == SVG)
  close(buf)
  -- a markdown data URI is base64 whatever its mime, svg included
  buf = open(write_nb({ {
    cell_type = "markdown", id = "m1", metadata = vim.empty_dict(),
    source = "![s](data:image/svg+xml;base64," .. vim.base64.encode(SVG) .. ")\n",
  } }))
  chk("a markdown base64 svg saves decoded", save_bytes(buf) == SVG)
  close(buf)
end

-- ── a cache hit must not rescan the image ──────────────────────────────
do
  local buf = open(write_nb({ image_cell("c1", "image/png", l76(PNG)) }))
  placement(C1(buf))
  local stored = NB.get(buf).cells[1].outputs[1].data["image/png"]
  if type(stored) == "table" then stored = table.concat(stored, "") end
  local noop = function() end
  local t0 = vim.uv.hrtime()
  for _ = 1, 500 do
    Image.ensure_transmitted(C1(buf), stored, noop, { renderer = "placeholder", mime = "image/png" })
  end
  local ms = (vim.uv.hrtime() - t0) / 1e6
  chk("500 cache hits on a 77KB image stay cheap (render path, every keystroke)", ms < 30,
      ("%.1f ms"):format(ms))
  close(buf)
end

-- ── a jpeg is decoded once, and no process is started ────────────────
-- (the first version of this spec asked that a converter program ran once for
-- a jpeg; the library reads it in this process: one PROBE and one PREPARE over
-- five renders, and no process of any kind)
local spawned = 0
local real_system, real_vsystem, real_jobstart = vim.fn.system, vim.system, vim.fn.jobstart
vim.fn.system = function(...) spawned = spawned + 1; return real_system(...) end
vim.system = function(...) spawned = spawned + 1; return real_vsystem(...) end
vim.fn.jobstart = function(...) spawned = spawned + 1; return real_jobstart(...) end
do
  local fh = io.open("tests/fixtures/images/photo.jpg", "rb")
  local JPEG = fh and fh:read("*a") or ""
  if fh then fh:close() end
  chk("the JPEG fixture is there", #JPEG > 1000, #JPEG)
  local buf = open(write_nb({ image_cell("c1", "image/jpeg", vim.base64.encode(JPEG)) }))
  local p = placement(C1(buf), 8000)
  chk("a jpeg is shown: its image is in the terminal", p and p.state == "up" and p.renderer == "placeholder",
      p and ("state " .. tostring(p.state)) or "no image")
  vim.wait(300)
  local R = Image._registry.stat
  local prepares0, probes0 = R.prepares, R.probes
  spawned = 0
  local win = vim.fn.bufwinid(buf)
  for _ = 1, 5 do Render.refresh_sync(NB.get(buf), win) end
  chk("a jpeg is not decoded again on re-render: no PROBE, no PREPARE over 5 renders",
      R.prepares == prepares0 and R.probes == probes0, ("%d PREPAREs, %d PROBEs"):format(R.prepares - prepares0, R.probes - probes0))
  chk("no process is started for a jpeg over 5 renders", spawned == 0, spawned .. " processes")
  close(buf)
end
vim.fn.system, vim.system, vim.fn.jobstart = real_system, real_vsystem, real_jobstart

-- ── the text mode ("chafa" is its old name) outside Kitty ───────────────
-- The terminal running the spec is set aside too. From Ghostty or kitty its
-- own variables made image.supported() true, and the check passed without
-- the fix.
do
  local saved = { TERM = vim.env.TERM, TERM_PROGRAM = vim.env.TERM_PROGRAM,
                  GHOSTTY_RESOURCES_DIR = vim.env.GHOSTTY_RESOURCES_DIR,
                  KITTY_WINDOW_ID = vim.env.KITTY_WINDOW_ID }
  vim.env.TERM = "xterm-256color"
  vim.env.TERM_PROGRAM, vim.env.GHOSTTY_RESOURCES_DIR, vim.env.KITTY_WINDOW_ID = nil, nil, nil
  chk("the spec runs as a terminal without Kitty graphics", not Image.supported())
  J.setup({ log_level = "warn", image_renderer = "chafa" })
  chk("the configured name chafa is the text renderer", Image.renderer() == "text")
  local buf = open(write_nb({ image_cell("c1", "image/png", PNG) }))
  local p = placement(C1(buf), 8000)
  chk("configured chafa renders code-cell images outside Kitty as text", p and p.renderer == "text" and p.state == "up",
      p and ("renderer " .. tostring(p.renderer) .. " state " .. tostring(p.state)) or "no image")
  local rows = Image.rows(C1(buf), "")
  chk("non-Kitty text output contains rendered rows", rows and #rows > 0 and rows[1][2] and rows[1][2][1]:find("\u{2580}", 1, true) ~= nil)
  -- once it shows, the text mode settles: the image asks for no render and
  -- no PREPARE while idle (the character-art fallback this replaced once
  -- rendered again and again). Renders the notebook makes for its own reasons (the
  -- kernel coming up on a loaded machine) are not the image's.
  -- (first the redraws its arrival asks for: until 300 ms pass with none, at most 3 s)
  local st = Image._registry.stat
  local t_end = vim.uv.now() + 3000
  repeat
    local before = st.refreshes
    vim.wait(300)
  until st.refreshes == before or vim.uv.now() > t_end
  local rf0, pr0 = st.refreshes, st.prepares
  vim.wait(1500)
  local refreshes, prepares = st.refreshes - rf0, st.prepares - pr0
  chk("the text mode asks for no render and no PREPARE again while idle", refreshes == 0 and prepares == 0,
      refreshes .. " renders asked for, " .. prepares .. " PREPAREs in 1.5 s of idle")
  close(buf)
  J.setup({ log_level = "warn", image_renderer = "placeholder" })
  for k, v in pairs(saved) do vim.env[k] = v end
end

vim.fn.delete(tmp, "rf")

if fails == 0 then
  io.write("\nALL IMAGE-B64 CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nIMAGE-B64: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
