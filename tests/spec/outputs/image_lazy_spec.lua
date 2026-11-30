-- The editor's open of a notebook of images (D32, D33): the backend sends each image of an output as a stand-in
-- (its box and a reference, core/src/notebook/lazy.rs), the first render lays every image's rows out from what is
-- known at once and does no other image work, and an image's bytes are fetched, probed and uploaded only when its
-- cell nears a window or a command needs them (lua/jupynvim/notebook/image_fetch.lua).
--
--   nvim --headless -u NONE -c "luafile tests/spec/outputs/image_lazy_spec.lua" -c "cquit 3"
--
-- L1  the snapshot's stand-ins stay in the model (normalize_output_data) and first_image finds them; one with no
--     width or height is no image; a small image's bytes come in its stand-in and are the model's value at once
-- L2  a cold open while the library is still opening, image_scale = "auto" on macOS before the display answers
--     (the cell and scale cells.json remembers), a PNG, JPEG, GIF, WebP, BMP and SVG and a small inline PNG: the
--     first render's rows are the rows once everything has answered, and the first render probes nothing
-- L3  the same with image_scale = 1, and with "auto" off macOS (the scale is 1); with no cells.json (the first
--     session on a terminal) the cell read at once from the editor's own terminal, and with a terminal only the
--     library can read the cell cells.json remembers (L2c to L2g)
-- L4  :edit, :e!, :tabe and :sp of a notebook of plots: the first render's rows are the last ones, it probes
--     nothing, and the images far from the window stay stand-ins
-- L5  the same for the renderers placeholder, kitty and text
-- L6  without the library (D15 from the start): a PNG has its box, any other type its one row, only what is near
--     the window is fetched, and bytes that land with nothing else going on are drawn
-- L7  a hidden output is not fetched
-- L8  scrolling a far image near: one fetch, then the prepare, its rows unchanged; one 48 KB PNG fetched from the
--     request to the model in 3 ms or less (median of 9, the real backend)
-- L9  160 images scrolled through quickly: one request in flight for a backend, at most 4 MiB of stand-ins in a
--     request (one at least), those in view before those near it, nothing for what was scrolled past, and the
--     answer for a key released meanwhile dropped
-- L10 an answer that comes after its output was replaced leaves the new output as it is; a nil answer fails the
--     entry as an image that cannot be read, once
-- L11 a remote notebook's stand-ins are fetched from its own backend
-- L12 :JupynvimSaveImage on an image not fetched yet writes its exact bytes, and the model holds them after
-- L13 _out_key, result_text, the jump to an image cell and the count of a hidden output take a stand-in as an
--     image; an Output widget's saved image comes with its bytes, as before
-- L14 the library ready with the cell and scale the first render used draws nothing again; a scale answer that
--     differs draws the notebook once, at that scale
-- L15 the answered scale is kept in cells.json under the terminal's names and is the scale of the next session
--     before its answer
-- L16 BufReadCmd's line count (notebook/linecount.lua): io.lines's count on an empty, a one-line, an unterminated,
--     a CRLF and a 2733-line file, with the FFI and without; the 10 MB notebook of 160 plots in 0.8 ms or less
--     (once untimed, then the median of 9) with no Lua string of it. The 0.8 ms is the M3 Max's and is held at the
--     run's machine factor (tests/lib/suite/machine_factor.lua: 1.00 there at rest), and a median over it follows the
--     runner rule (on a GitHub runner within 3 times it a REPORT line, and it passes)
-- L17 the first paint is the notebook as it stays, whatever its first cell (a markdown cell of a title, a paragraph
--     and a list, a one-line markdown cell, a raw cell, a code cell), for :edit, :e! while cell 1 is being edited,
--     :tabe, an open from the explorer (J.open) and a remote's notebook: the first render draws in the mode the
--     notebook opens in (command), its rows are the last ones, and cell 2 is on the screen row the first paint puts
--     it on

package.path = "./lua/?.lua;./lua/?/init.lua;./tests/lib/outputs/?.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end
-- a check whose verdict is a duration is judged beside other sections only when it passes: over its limit it
-- is deferred to the suite's run of this spec alone, where the same limit decides (tests/lib/outputs/timed_beside.lua)
local T = require("timed_beside")
local MF = dofile((vim.env.JNV_REPO or vim.fn.getcwd()) .. "/tests/lib/suite/machine_factor.lua")

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp .. "/undo", "p")
vim.env.TERM = "xterm-kitty"
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()
vim.env.XDG_STATE_HOME = tmp .. "/state"
vim.o.undodir = tmp .. "/undo//"
vim.o.lines, vim.o.columns = 50, 160

local J      = require("jupynvim")
local NB     = require("jupynvim.notebook")
local Image  = require("jupynvim.notebook.image")
local Render = require("jupynvim.notebook.render")
local N      = require("jupynvim.native")
local Job    = require("jupynvim.notebook.image_job")
J.setup({ log_level = "warn", image_renderer = "placeholder", image_scale = 1 })
local notes = {}
vim.notify = function(m) notes[#notes + 1] = tostring(m) end
chk("the library loads", N.load() == true)
local okf, Fetch = pcall(require, "jupynvim.notebook.image_fetch")
if not okf then Fetch = nil end
local R = Image._registry
local png = require("png_fixture")
local seed = 0
local function fresh(w, h) seed = seed + 1; return png(w or 120, h or 90, seed) end
local function turn(ms) vim.wait(ms or 30, function() return false end, 5) end
local function wait(cond, ms) return vim.wait(ms or 5000, cond, 5) end
local function readf(p) local f = io.open(p, "rb"); if not f then return nil end; local s = f:read("*a"); f:close(); return s end
local FIX = "tests/fixtures/images/"
-- (a tree without stand-ins has no Image.is_lazy: every check that needs one fails, and the spec runs on)
local function is_lazy(v) return Image.is_lazy ~= nil and Image.is_lazy(v) == true end

-- the terminal's cell, as the library would read it: 13 x 33 in a 160 x 50 window
Image._tty_size = function() return 50, 160, 160 * 13, 50 * 33 end

-- ── notebooks ───────────────────────────────────────────────────────────
local nb_n = 0
local function write_nb(cells)
  nb_n = nb_n + 1
  local p = ("%s/nb%d.ipynb"):format(tmp, nb_n)
  local f = assert(io.open(p, "w"))
  f:write(vim.json.encode({ cells = cells, nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f:close()
  return p
end
-- a code cell whose output shows `value` as `mime` (base64 for a raster, text for an SVG)
local function img_cell(i, mime, value, meta)
  return { cell_type = "code", id = "c" .. i, metadata = vim.empty_dict(), source = "# cell " .. i .. "\nshow(" .. i .. ")",
           execution_count = i, outputs = { { output_type = "display_data",
             metadata = meta and { [mime] = meta } or vim.empty_dict(),
             data = { [mime] = value, ["text/plain"] = "<Figure " .. i .. ">" } } } }
end
local plot_bytes = {}
local function plots(n, w, h)
  local cells = {}
  for i = 1, n do
    local raw = fresh(w, h)
    plot_bytes[#plot_bytes + 1] = raw
    cells[i] = img_cell(i, "image/png", vim.base64.encode(raw))
  end
  return write_nb(cells), cells
end

-- the virtual rows the notebook in `buf` shows (cell frames and image rows)
local function vrows(buf)
  local n = 0
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
    if m[4].virt_lines then n = n + #m[4].virt_lines end
  end
  return n
end
local function keys_of(buf)
  local prefix, list = tostring(buf) .. "\31", {}
  for key in pairs(R.entries) do if key:sub(1, #prefix) == prefix then list[#list + 1] = key end end
  table.sort(list)
  return list
end
local function boxes_of(buf)
  local t = {}
  for _, key in ipairs(keys_of(buf)) do local b = Image.box(key); t[key] = b and (b.cols .. "x" .. b.rows) or "none" end
  return t
end
local function same_boxes(a, b)
  for k, v in pairs(a) do if b[k] ~= v then return false, k .. ": " .. v .. " then " .. tostring(b[k]) end end
  for k, v in pairs(b) do if a[k] == nil then return false, k .. ": none then " .. v end end
  return true
end
local function lazy_count(buf)
  local n = 0
  for _, key in ipairs(keys_of(buf)) do if R.entries[key].lazy ~= nil then n = n + 1 end end
  return n
end
local function key_of(buf, cell_id) return Image.output_key(Image.output_owner(buf, cell_id), 1) end

-- Every render of a watched notebook, seen at its end (render.lua's do_render calls Image.sync_view last): the rows
-- and boxes of the first and of the last, and what the registry did before the first. A notebook read again in place
-- (:e!) is watched from its new model on (W.old: the one it replaces).
local W = {}
local real_sync = Image.sync_view
Image.sync_view = function(...)
  local n = Render._render_n or 0
  if W.path and n ~= W.seen then
    local b = vim.fn.bufnr(W.path)
    if b > 0 and NB.get(b) and NB.get(b) ~= W.old and vim.api.nvim_buf_is_loaded(b) then
      W.seen = n
      W.renders = (W.renders or 0) + 1
      local snap = { rows = vrows(b), boxes = boxes_of(b), probes = R.stat.probes - W.p0, lazy = lazy_count(b), n = #keys_of(b),
                     mode = require("jupynvim.notebook.cellmode").mode(b) }
      if not W.first then W.first = snap end
      W.last = snap
    end
  end
  return real_sync(...)
end
local function watch(path, old) W = { path = path, old = old, seen = Render._render_n or 0, p0 = R.stat.probes } end

local function open(path)
  local buf = J.open(path)
  wait(function() return NB.get(buf) ~= nil end, 8000)
  vim.api.nvim_set_current_buf(buf)
  return buf, NB.get(buf)
end
local function close(buf)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  Image.clear_all()
  if Fetch then Fetch._reset() end
end
-- the images in view are up and nothing more is fetched or probed
local function settled(buf, ms)
  return wait(function()
    if Fetch and next(Fetch._inflight) ~= nil then return false end
    for _, key in ipairs(keys_of(buf)) do
      local e = R.entries[key]
      if e.lazy == nil and not e.failed and (e.waiting or e.probing) then return false end
      if e.lazy ~= nil and not e.failed and e.cls ~= "far" and e.cls ~= nil then return false end
    end
    return true
  end, ms or 8000)
end

-- the library still opening (its first open runs away from the UI thread): its status and when_ready held
local real_status, real_when = N.status, N.when_ready
local ready_cbs = {}
local function library_opening()
  ready_cbs = {}
  N.status = function() local s = vim.deepcopy(real_status()); s.state = "unloaded"; return s end
  N.when_ready = function(cb) ready_cbs[#ready_cbs + 1] = cb end
end
local function library_opens()
  N.status, N.when_ready = real_status, real_when
  for _, cb in ipairs(ready_cbs) do cb(true, real_status()) end
  ready_cbs = {}
end
-- a session that knows nothing yet of the terminal but what cells.json says
local function new_session(cells_json)
  local path = vim.fn.stdpath("state") .. "/jupynvim/cells.json"
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  if cells_json then vim.fn.writefile({ vim.json.encode(cells_json) }, path) else os.remove(path) end
  Image._forget_cells_session()
  Image._cell.w, Image._cell.h, Image._cell.exact, Image._cell.source = 10, 20, false, "default"
  Image._cell.gen = Image._cell.gen + 1
  Image._cell_read_once = nil
  Image._reset_scale()
end
local function names() return Image._registry.term_names and Image._registry.term_names() or ((vim.env.TERM_PROGRAM or "") .. "|" .. (vim.env.TERM or "")) end
local function remembered(cell_w, cell_h, scale)
  local name, env = names()
  local t = { [name] = { w = cell_w, h = cell_h, scale = scale } }
  if env then t[env] = { w = cell_w, h = cell_h, scale = scale } end
  return t
end
local real_ds = Job.display_scale
local function display_answers(scale, ms)
  Job.display_scale = function(_, cb)
    vim.defer_fn(function() cb(scale) end, ms or 60)
    return 1
  end
end

-- a backend stand-in for the fetch: each call kept, answered when the case says
local function stub_client()
  local c = { calls = {}, open_n = 0, max_open = 0, job = true }
  function c:call(method, params, cb)
    local call = { method = method, params = params, cb = cb, open = true }
    self.calls[#self.calls + 1] = call
    self.open_n = self.open_n + 1
    if self.open_n > self.max_open then self.max_open = self.open_n end
  end
  function c:answer(i, items, err)
    local call = self.calls[i]
    call.open = false
    self.open_n = self.open_n - 1
    call.cb(err, err == nil and { items = items } or nil)
  end
  return c
end

-- ── L1: the model keeps stand-ins, first_image finds them ──────────────
do
  local s = { jnv_ref = { cell_id = "c1", index = 1, mime = "image/png" }, format = 1, w = 640, h = 480, bytes = 48000, sum = "x" }
  local data = { ["image/png"] = s, ["text/plain"] = "<Figure>" }
  NB.normalize_output_data(data)
  chk("L1 normalize_output_data keeps a stand-in as it is", data["image/png"] == s, vim.inspect(data["image/png"]))
  local m, v = Image.first_image(data)
  chk("L1b first_image finds it, the stand-in as the value", m == "image/png" and v == s, tostring(m))
  chk("L1c Image.is_lazy names it", Image.is_lazy ~= nil and Image.is_lazy(s) == true and Image.is_lazy("x") == false)
  local flat = { jnv_ref = { cell_id = "c1", index = 1, mime = "image/png" }, format = 1, w = 640, h = 0, bytes = 4, sum = "y" }
  local svg = { jnv_ref = { cell_id = "c1", index = 1, mime = "image/svg+xml" }, format = 6, w = 40, h = 30, bytes = 9000, sum = "z" }
  local m2, v2 = Image.first_image({ ["image/png"] = flat, ["image/svg+xml"] = svg })
  chk("L1d a stand-in with no height is no image (the next type is)", m2 == "image/svg+xml" and v2 == svg, tostring(m2))
  chk("L1e and alone it is none", Image.first_image({ ["image/png"] = flat }) == nil)
  -- through the backend: the far plots of an open are stand-ins in the model, a small image is its bytes
  local small = png(8, 6, 99)
  local path, cells = plots(30)
  cells[31] = img_cell(31, "image/png", vim.base64.encode(small))
  local f = assert(io.open(path, "w"))
  f:write(vim.json.encode({ cells = cells, nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f:close()
  local buf, nb = open(path)
  local far = nb.cells[29].outputs[1].data["image/png"]
  chk("L1f a plot far from the window is a stand-in in the model after the open", type(far) == "table" and far.jnv_ref ~= nil
      and far.jnv_ref.cell_id == "c29" and far.w == 120 and far.h == 90, type(far) == "table" and vim.inspect(far.jnv_ref) or type(far))
  local sv = nb.cells[31].outputs[1].data["image/png"]
  chk("L1g a small image's bytes came in its stand-in and are the model's value", sv == small,
      type(sv) == "string" and (#sv .. " bytes") or type(sv))
  close(buf)
end

-- ── L2, L3: a cold open lays out what it will show ─────────────────────
local function six()
  local function b64(name) return vim.base64.encode(readf(FIX .. name)) end
  local cells = {
    img_cell(1, "image/png", b64("plot.png")),
    img_cell(2, "image/jpeg", b64("photo.jpg")),
    img_cell(3, "image/gif", b64("once.gif")),
    img_cell(4, "image/webp", b64("photo.webp")),
    img_cell(5, "image/bmp", b64("bmp24.bmp")),
    img_cell(6, "image/svg+xml", readf(FIX .. "mpl_scatter.svg")),
    img_cell(7, "image/png", b64("pal.png")),
  }
  return write_nb(cells)
end
-- opts.cells: what cells.json holds ("none": no file); opts.unread: the terminal cannot be read until the library
-- is open (a UI attached from elsewhere, a terminal that gives no pixel size)
local function cold_open(label, scale_conf, macos, answer, opts)
  opts = opts or {}
  local path = six()
  if opts.cells == "none" then new_session(nil) else new_session(opts.cells or remembered(13, 33, 2)) end
  J.config.image_scale = scale_conf
  Image._is_macos = macos
  display_answers(answer or 2)
  library_opening()
  local tty = Image._tty_size
  if opts.unread then Image._tty_size = function() return nil, "not yet" end end
  watch(path)
  local buf = open(path)
  local first = W.first
  turn(50)
  Image._tty_size = tty
  library_opens()
  settled(buf, 15000)
  wait(function()
    for _, key in ipairs(keys_of(buf)) do local st = Image.image_state(key); if st ~= "up" then return false end end
    return true
  end, 15000)
  Render.refresh_sync(NB.get(buf), vim.fn.bufwinid(buf))
  local last = W.last
  local okb, why = same_boxes(first and first.boxes or {}, last and last.boxes or {})
  chk(label .. ": the first render lays out every image (7 boxes)", first ~= nil and first.n == 7
      and not vim.tbl_contains(vim.tbl_values(first.boxes), "none"), first and vim.inspect(first.boxes) or "no render")
  chk(label .. ": its rows are the rows once everything has answered", first ~= nil and last ~= nil and first.rows == last.rows and okb,
      ("%s rows then %s; %s"):format(first and first.rows, last and last.rows, tostring(why)))
  chk(label .. ": the first render probed nothing and fetched nothing (the bytes come when near)", first ~= nil and first.probes == 0
      and first.lazy >= 6, first and ("probes " .. first.probes .. ", stand-ins " .. first.lazy) or "")
  chk(label .. ": every image is up in the end", last ~= nil and wait(function()
    for _, key in ipairs(keys_of(buf)) do if Image.image_state(key) ~= "up" then return false end end
    return true end, 100), vim.inspect(vim.tbl_map(function(k) return Image.image_state(k) end, keys_of(buf))))
  close(buf)
  Job.display_scale = real_ds
  N.status, N.when_ready = real_status, real_when
  Image._is_macos = type(jit) == "table" and jit.os == "OSX"
  J.config.image_scale = 1
end
cold_open("L2 auto on macOS before the answer, the library opening", "auto", true, 2)
cold_open("L3 image_scale = 1, the library opening", 1, true)
cold_open("L3b auto off macOS (scale 1), the library opening", "auto", false)
-- the first session on a terminal: nothing in cells.json, the cell read at once from the editor's own terminal
cold_open("L2c no cells.json (the first session), the library opening", 1, true, nil, { cells = "none" })
cold_open("L2d no cells.json, auto off macOS, the library opening", "auto", false, nil, { cells = "none" })
-- a terminal that cannot be read until the library is open: the cell cells.json remembers
cold_open("L2e the terminal read only by the library, the cell cells.json remembers", "auto", true, 2, { unread = true })

-- The editor's own terminal, read at once while the library opens (TIOCGWINSZ with LuaJIT's FFI): a child Neovim on
-- a pty of 31 x 97 reads 31 rows and 97 columns, through its terminal UI when that UI started it, and nothing with
-- no terminal UI or with one attached from elsewhere
do
  local script = tmp .. "/ws_child.lua"
  local f = assert(io.open(script, "w"))
  f:write([[
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path
local R = require("jupynvim.notebook.image")._registry
if not R.winsize_of_fd then io.write("NONE\n") return end
local r, c = R.winsize_of_fd(1)
io.write(("WS %s %s\n"):format(tostring(r), tostring(c)))
io.write(("NOUI %s\n"):format(tostring(R.tty_size_now())))
local pid = vim.uv.os_getppid()
vim.api.nvim_list_uis = function() return { { stdout_tty = true, chan = 77 } } end
vim.api.nvim_get_chan_info = function(ch) return { id = ch, client = { attributes = { pid = pid } } } end
local r2, c2 = R.tty_size_now()
io.write(("OURS %s %s\n"):format(tostring(r2), tostring(c2)))
pid = pid + 100000
io.write(("OTHER %s\n"):format(tostring(R.tty_size_now())))
]])
  f:close()
  local out = {}
  local job = vim.fn.jobstart({ vim.v.progpath, "--headless", "-u", "NONE", "-l", script }, {
    pty = true, width = 97, height = 31, cwd = vim.fn.getcwd(),
    on_stdout = function(_, d) for _, l in ipairs(d) do out[#out + 1] = (l:gsub("\r$", "")) end end })
  local rc = job > 0 and vim.fn.jobwait({ job }, 15000)[1] or -9
  local got = table.concat(out, "|")
  chk("L2f the editor's terminal read at once with the FFI: a pty of 31 x 97 gives 31 rows and 97 columns",
      rc == 0 and got:find("WS 31 97", 1, true) ~= nil, "rc " .. tostring(rc) .. ": " .. got)
  chk("L2g read for the terminal UI that started the editor, not with no terminal UI nor one attached from elsewhere",
      got:find("OURS 31 97", 1, true) ~= nil and got:find("NOUI nil", 1, true) ~= nil and got:find("OTHER nil", 1, true) ~= nil, got)
end

-- ── L4, L5: :edit, :e!, :tabe, :sp, and each renderer ──────────────────
new_session(remembered(13, 33, 1))
Image.read_cell()
local function first_is_last(label, path, act)
  watch(path)
  act()
  wait(function() local b = vim.fn.bufnr(path); return b > 0 and NB.get(b) ~= nil and W.first ~= nil end, 15000)
  local buf = vim.fn.bufnr(path)
  settled(buf, 15000)
  turn(200)
  Render.refresh_sync(NB.get(buf), vim.fn.bufwinid(buf))
  local first, last = W.first, W.last
  local okb, why = same_boxes(first and first.boxes or {}, last and last.boxes or {})
  chk(label .. ": the first render's rows are the last ones", first ~= nil and first.rows == last.rows and okb,
      ("%s then %s; %s"):format(first and first.rows, last and last.rows, tostring(why)))
  chk(label .. ": it probed nothing", first ~= nil and first.probes == 0, first and ("probes " .. first.probes) or "no render")
  local nb = NB.get(buf)
  local far = nb and nb.cells[#nb.cells].outputs[1].data["image/png"]
  chk(label .. ": an image far from the window is still a stand-in, and those in view are fetched",
      is_lazy(far) and type(nb.cells[1].outputs[1].data["image/png"]) == "string", type(far))
  return buf
end
do
  local p1 = plots(40)
  local p2 = plots(40)
  local p3 = plots(40)
  local b1 = first_is_last("L4 :edit", p1, function() vim.cmd("edit " .. vim.fn.fnameescape(p1)) end)
  first_is_last("L4 :e!", p1, function() vim.cmd("edit!") end)
  first_is_last("L4 :tabe", p2, function() vim.cmd("tabedit " .. vim.fn.fnameescape(p2)) end)
  vim.cmd("tabclose")
  -- a split shows the same buffer: the window's own view, nothing laid out again
  vim.api.nvim_set_current_buf(vim.fn.bufnr(p1))
  local before = vrows(vim.fn.bufnr(p1))
  vim.cmd("split")
  turn(300)
  chk("L4 :sp: the rows stay as they are", vrows(vim.fn.bufnr(p1)) == before, before .. " then " .. vrows(vim.fn.bufnr(p1)))
  vim.cmd("silent! only")
  close(b1)
  pcall(vim.api.nvim_buf_delete, vim.fn.bufnr(p2), { force = true })
  Image.clear_all()
  for _, rd in ipairs({ "placeholder", "kitty", "text" }) do
    J.config.image_renderer = rd
    local p = plots(40)
    local b = first_is_last("L5 renderer " .. rd, p, function() open(p) end)
    local k1 = key_of(b, "c1")
    chk("L5 renderer " .. rd .. ": the image in view is drawn", wait(function() return Image.image_state(k1) == "up" end, 15000),
        tostring(Image.image_state(k1)))
    close(b)
  end
  J.config.image_renderer = "placeholder"
  pcall(vim.api.nvim_buf_delete, vim.fn.bufnr(p3), { force = true })
end

-- ── L6: without the library ────────────────────────────────────────────
do
  Image._native_off = true
  local cells = {}
  for i = 1, 40 do cells[i] = img_cell(i, "image/png", vim.base64.encode(fresh())) end
  cells[2] = img_cell(2, "image/jpeg", vim.base64.encode(readf(FIX .. "photo.jpg")))
  local path = write_nb(cells)
  watch(path)
  local buf, nb = open(path)
  local first = W.first
  settled(buf, 10000)
  local k1, k2 = key_of(buf, "c1"), key_of(buf, "c2")
  local b1, b2 = first and first.boxes[k1], first and first.boxes[k2]
  chk("L6 without the library a PNG has its box at the first render, a JPEG its one row", b1 == "10x3" and b2 == "1x1",
      tostring(b1) .. " " .. tostring(b2))
  wait(function() return Image.image_state(k1) == "up" end, 8000)
  chk("L6b the PNG near the window is fetched and drawn (D15) in the same box", Image.image_state(k1) == "up"
      and Image.box(k1).rows == 3 and type(nb.cells[1].outputs[1].data["image/png"]) == "string", tostring(Image.image_state(k1)))
  chk("L6c the JPEG is not fetched (nothing could show it), nor the PNG far from the window",
      is_lazy(nb.cells[2].outputs[1].data["image/jpeg"]) and is_lazy(nb.cells[40].outputs[1].data["image/png"]),
      type(nb.cells[2].outputs[1].data["image/jpeg"]) .. " " .. type(nb.cells[40].outputs[1].data["image/png"]))
  close(buf)
  -- bytes that come when nothing else happens (no render, no scroll after them) are drawn too
  local stub = stub_client()
  local real_client = Fetch and Fetch._client_of
  if Fetch then Fetch._client_of = function() return stub end end
  local raw = fresh()
  local b2 = open(write_nb({ img_cell(1, "image/png", vim.base64.encode(raw)) }))
  wait(function() return #stub.calls >= 1 end, 3000)
  turn(400)   -- (the open's own renders are done)
  if stub.calls[1] then stub:answer(1, { raw }) end
  local k = key_of(b2, "c1")
  chk("L6d bytes that land with nothing else going on are drawn (D15)", wait(function() return Image.image_state(k) == "up" end, 3000),
      tostring(Image.image_state(k)))
  if Fetch then Fetch._client_of = real_client end
  close(b2)
  Image._native_off = false
end

-- ── L7: a hidden output ────────────────────────────────────────────────
do
  local path = plots(6)
  local stub = stub_client()
  local real_client = Fetch and Fetch._client_of
  if Fetch then Fetch._client_of = function() return stub end end
  local buf, nb = open(path)
  turn(50)
  -- the first cell's output hidden, as :JupynvimToggleOutputHidden does; then its backend answers nothing it is not asked
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  J.toggle_output_hidden(buf)
  turn(50)
  if Fetch then Fetch._client_of = real_client; Fetch._reset() end
  pcall(Image.sync_view)
  settled(buf, 8000)
  -- (its entry may stay, kept for when the output shows again: a far one, with no bytes)
  local e7 = R.entries[key_of(buf, "c1")]
  chk("L7 a hidden output's stand-in is not fetched", is_lazy(nb.cells[1].outputs[1].data["image/png"])
      and (e7 == nil or (e7.lazy ~= nil and e7.hidden == true and Image._entry_view(key_of(buf, "c1")) == "far")),
      type(nb.cells[1].outputs[1].data["image/png"]) .. ", entry " .. (e7 and ("lazy " .. tostring(e7.lazy ~= nil) .. " hidden " .. tostring(e7.hidden)) or "none"))
  chk("L7b the output shown below it is", type(nb.cells[2].outputs[1].data["image/png"]) == "string")
  close(buf)
end

-- ── L8: a far image scrolled near; the fetch's time ────────────────────
do
  local path = plots(40, 160, 120)
  local buf, nb = open(path)
  settled(buf, 10000)
  local k30 = key_of(buf, "c30")
  local box0 = Image.box(k30)
  if Fetch then Fetch._record = true; Fetch._sent = {} end
  chk("L8 a plot far from the window is a stand-in with its box", R.entries[k30] and R.entries[k30].lazy ~= nil and box0 ~= nil)
  vim.fn.cursor(1, 1)
  vim.fn.search("# cell 30", "w")
  vim.cmd("normal! zt")
  pcall(Image.sync_view)
  wait(function() return Image.image_state(k30) == "up" end, 8000)
  local n30 = 0
  for _, s in ipairs(Fetch and Fetch._sent or {}) do for _, k in ipairs(s.keys) do if k == k30 then n30 = n30 + 1 end end end
  chk("L8b scrolled near, it is fetched once, then prepared and drawn", n30 == 1 and Image.image_state(k30) == "up"
      and type(nb.cells[30].outputs[1].data["image/png"]) == "string", n30 .. " fetches, " .. tostring(Image.image_state(k30)))
  local box1 = Image.box(k30)
  chk("L8c its rows do not change", box0 and box1 and box0.rows == box1.rows and box0.cols == box1.cols,
      vim.inspect({ box0, box1 }))
  if Fetch then Fetch._record = false end
  close(buf)
  -- the time of one fetch, from the request to the bytes in the model (a 640 x 480 plot of about 48 KB)
  local plot = readf(FIX .. "plot.png")
  local cells = {}
  for i = 1, 80 do cells[i] = img_cell(i, "image/png", vim.base64.encode(plot)) end
  local tbuf, tnb = open(write_nb(cells))
  settled(tbuf, 10000)
  local landed_at
  local real_landed = Image._lazy_landed
  Image._lazy_landed = function(...) landed_at = landed_at or vim.uv.hrtime(); return real_landed(...) end
  local function one(i)
    local e = R.entries[key_of(tbuf, "c" .. i)]
    if not (Fetch and e and e.lazy ~= nil) then return nil end
    landed_at = nil
    Fetch.begin(); Fetch.want(e, "visible")
    local t0 = vim.uv.hrtime()
    Fetch.flush()
    wait(function() return landed_at ~= nil end, 3000)
    if not landed_at or type(tnb.cells[i].outputs[1].data["image/png"]) ~= "string" then return nil end
    return (landed_at - t0) / 1e6
  end
  local med, runs = nil, {}
  for attempt = 1, 3 do
    local first_cell = 30 + (attempt - 1) * 16
    one(first_cell - 1)   -- once untimed
    local ms = {}
    for i = first_cell, first_cell + 8 do ms[#ms + 1] = one(i) end
    table.sort(ms)
    med = ms[math.ceil(#ms / 2)]
    runs[#runs + 1] = ("%s (of %d)"):format(med and ("%.2f"):format(med) or "none", #ms)
    if med and med <= 3 then break end
  end
  Image._lazy_landed = real_landed
  T.check(chk, ("L8d one 48 KB PNG fetched from the request to the model in 3 ms or less (median %s ms)"):format(table.concat(runs, ", ")),
      med ~= nil and med <= 3, "median " .. tostring(med and ("%.2f ms"):format(med) or "none"))
  close(tbuf)
end

-- ── L9: 160 images scrolled through quickly ────────────────────────────
do
  local path = plots(160, 40, 30)
  local stub = stub_client()
  local real_client = Fetch and Fetch._client_of
  if Fetch then Fetch._client_of = function() return stub end; Fetch._record = true; Fetch._sent = {} end
  local buf, nb = open(path)
  -- stand-ins of 1.5 MiB each, and one of 5 MiB: two of them in a request, the big one alone
  for i, c in ipairs(nb.cells) do
    local s = c.outputs[1].data["image/png"]
    if is_lazy(s) then s.bytes = (i == 120) and 5 * 1048576 or 1572864 end
  end
  turn(30)
  local function scroll_to(i)
    vim.fn.cursor(1, 1)
    vim.fn.search("# cell " .. i .. "$", "w")
    vim.cmd("normal! zt")
    pcall(Image.sync_view)
    turn(5)
  end
  for i = 10, 160, 10 do scroll_to(i) end
  chk("L9 one request in flight for the backend while it does not answer", stub.max_open == 1 and #stub.calls == 1,
      ("%d calls, at most %d open"):format(#stub.calls, stub.max_open))
  -- the backend answers each request: what goes next is what is near the window now (cell 160)
  local plot = fresh(40, 30)
  local guard = 0
  local released
  while guard < 40 do
    guard = guard + 1
    local open_i
    for i, c in ipairs(stub.calls) do if c.open then open_i = i end end
    if not open_i then break end
    local call = stub.calls[open_i]
    local release_now = not released and #call.params.refs >= 2 and open_i >= 2
    if release_now then
      -- a key of this request released before its answer comes: the answer for it is dropped
      released = { key = Fetch._sent[open_i].keys[1], ref = call.params.refs[1] }
      Image.release(released.key)
    end
    local items = {}
    for k = 1, #call.params.refs do items[k] = plot end
    stub:answer(open_i, items)
    if release_now then
      local n = tonumber(released.key:match("\31c(%d+)\31"))
      local v = n and nb.cells[n].outputs[1].data["image/png"]
      released.model_lazy = is_lazy(v)
      released.no_entry = R.entries[released.key] == nil
      local other = Fetch._sent[open_i].keys[2]
      local n2 = other and tonumber(other:match("\31c(%d+)\31"))
      released.other_landed = n2 and nb.cells[n2].outputs[1].data["image/png"] == plot
    end
    turn(10)
  end
  chk("L9b still one request in flight at a time", stub.max_open == 1, tostring(stub.max_open))
  local over, order_bad, far_sent = 0, 0, {}
  for _, s in ipairs(Fetch and Fetch._sent or {}) do
    if #s.keys > 1 and s.bytes > 4 * 1048576 then over = over + 1 end
    for k = 2, #s.ranks do if s.ranks[k] < s.ranks[k - 1] then order_bad = order_bad + 1 end end
  end
  chk("L9c at most 4 MiB of stand-ins in a request (one at least)", over == 0 and #(Fetch and Fetch._sent or {}) >= 2, over .. " over")
  chk("L9d those in view go before those near it", order_bad == 0, order_bad .. " out of order")
  -- what was scrolled past (cells 20 to 140) is not fetched: only the first request (cell 10's view) and those of the end
  local past = 0
  for idx, s in ipairs(Fetch and Fetch._sent or {}) do
    if idx > 1 then
      for _, k in ipairs(s.keys) do
        local n = tonumber(k:match("\31c(%d+)\31")) or 0
        if n > 20 and n < 140 then past = past + 1 end
      end
    end
  end
  chk("L9e nothing is fetched for the cells scrolled past", past == 0, past .. " fetched")
  local big_alone = false
  for _, s in ipairs(Fetch and Fetch._sent or {}) do
    for _, k in ipairs(s.keys) do if k:find("\31c120\31", 1, true) and #s.keys == 1 then big_alone = true end end
  end
  scroll_to(120)
  for _ = 1, 5 do
    for i, c in ipairs(stub.calls) do if c.open then
      local items = {}
      for k = 1, #c.params.refs do items[k] = plot end
      stub:answer(i, items)
    end end
    turn(10)
  end
  for _, s in ipairs(Fetch and Fetch._sent or {}) do
    for _, k in ipairs(s.keys) do if k:find("\31c120\31", 1, true) and #s.keys == 1 then big_alone = true end end
  end
  chk("L9f a stand-in of more than 4 MiB goes alone", big_alone)
  if released then
    chk("L9g the answer for a key released while it was in flight is dropped (the others of it land)",
        released.model_lazy and released.no_entry and released.other_landed, vim.inspect(released))
  else
    chk("L9g the answer for a key released while it was in flight is dropped", false, "no request of two or more to release from")
  end
  if Fetch then Fetch._client_of = real_client; Fetch._record = false end
  close(buf)
end

-- ── L10: a late answer, a nil answer ───────────────────────────────────
do
  local path = plots(3)
  local stub = stub_client()
  local real_client = Fetch and Fetch._client_of
  if Fetch then Fetch._client_of = function() return stub end end
  local buf, nb = open(path)
  wait(function() return #stub.calls >= 1 end, 3000)
  local call = stub.calls[1]
  local k1, k2 = key_of(buf, "c1"), key_of(buf, "c2")
  -- cell 1 runs again before the answer: its output is another image now
  local new = fresh(50, 40)
  nb.cells[1].outputs = { { output_type = "display_data", metadata = vim.empty_dict(), data = { ["image/png"] = new } } }
  Render.refresh_sync(nb, vim.fn.bufwinid(buf))
  local items = {}
  for i = 1, #(call and call.params.refs or {}) do items[i] = (i == 2) and vim.NIL or fresh(120, 90) end
  if call then stub:answer(1, items) end
  turn(50)
  chk("L10 an answer after its output was replaced leaves the new output as it is", nb.cells[1].outputs[1].data["image/png"] == new
      and R.entries[k1] and R.entries[k1].src == new, type(nb.cells[1].outputs[1].data["image/png"]))
  local e2 = R.entries[k2]
  chk("L10b a nil answer fails the entry as an unreadable image: no box, the stand-in kept in the model",
      e2 ~= nil and e2.failed ~= nil and Image.box(k2) == nil and is_lazy(nb.cells[2].outputs[1].data["image/png"]),
      e2 and tostring(e2.failed) or "no entry")
  local calls = #stub.calls
  Render.refresh_sync(nb, vim.fn.bufwinid(buf))
  pcall(Image.sync_view)
  turn(30)
  local again = 0
  for i = calls + 1, #stub.calls do
    for _, r in ipairs(stub.calls[i].params.refs) do if r.cell_id == "c2" then again = again + 1 end end
  end
  chk("L10c and it is not asked for again", again == 0, again .. " more")
  if Fetch then Fetch._client_of = real_client end
  close(buf)
end

-- ── L11: a remote notebook's own backend ───────────────────────────────
do
  local path = plots(3)
  -- the open's own fetch held (a backend that does not answer), then the notebook is taken to be one of a remote:
  -- its stand-ins go to that alias's backend, never to this machine's
  local hold = stub_client()
  local real_client = Fetch and Fetch._client_of
  if Fetch then Fetch._client_of = function() return hold end end
  local buf, nb = open(path)
  turn(30)
  if Fetch then Fetch._client_of = real_client; Fetch._reset() end
  local stub = stub_client()
  local real_for = J.client_for
  local asked_for
  J.client_for = function(alias) asked_for = alias; return stub end
  nb.alias = "jnvtest-remote"
  pcall(Image.sync_view)
  turn(60)
  chk("L11 a remote notebook's stand-ins are fetched from its own backend", asked_for == "jnvtest-remote" and #stub.calls >= 1
      and stub.calls[1].method == "output_bytes" and stub.calls[1].params.session_id == nb.session_id,
      tostring(asked_for) .. ", " .. #stub.calls .. " calls")
  J.client_for = real_for
  nb.alias = nil
  close(buf)
end

-- ── L12: :JupynvimSaveImage before the fetch ───────────────────────────
do
  local path = plots(40, 160, 120)
  local buf, nb = open(path)
  settled(buf, 10000)
  local want = plot_bytes[#plot_bytes]   -- the last cell's plot
  local s = nb.cells[40].outputs[1].data["image/png"]
  chk("L12 the plot of the last cell is not fetched yet (a stand-in)", is_lazy(s), type(s))
  -- the cursor on it, and the command before any scroll could fetch it
  local line
  for l = 1, vim.api.nvim_buf_line_count(buf) do if nb:cell_at_line(l) == "c40" then line = l; break end end
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  local out = tmp .. "/saved40.png"
  os.remove(out)
  J.save_image(buf, out)
  wait(function() return readf(out) ~= nil end, 5000)
  local got = readf(out)
  chk("L12b :JupynvimSaveImage writes the exact bytes of an image not fetched yet", got == want,
      got and (#got .. " bytes of " .. #want) or ("no file; " .. table.concat(notes, " | ")))
  chk("L12c and the model holds them after", nb.cells[40].outputs[1].data["image/png"] == want)
  close(buf)
end

-- ── L13: the readers of an output's image ──────────────────────────────
do
  local s = { jnv_ref = { cell_id = "c1", index = 1, mime = "image/png" }, format = 1, w = 640, h = 480, bytes = 48000, sum = "x" }
  local out_s = { output_type = "display_data", data = { ["image/png"] = s, ["text/plain"] = "<Figure size 640x480 with 1 Axes>" } }
  local out_b = { output_type = "display_data", data = { ["image/png"] = "\137PNG\r\n\26\nxx", ["text/plain"] = "<Figure size 640x480 with 1 Axes>" } }
  chk("L13 result_text hides a figure's repr behind a stand-in as behind its image", NB._result_text(out_s) == "" and NB._result_text(out_b) == "")
  chk("L13b _out_key counts the stand-in as an image", NB._out_key and NB._out_key({ outputs = { out_s } }) == NB._out_key({ outputs = { out_b } }),
      NB._out_key and (NB._out_key({ outputs = { out_s } }) .. " / " .. NB._out_key({ outputs = { out_b } })) or "no _out_key")
  -- through an open: the jump to the next image cell, and a hidden output's line
  local cells = { { cell_type = "code", id = "t1", metadata = vim.empty_dict(), source = "x = 1", execution_count = 1, outputs = {} } }
  -- (the image cell far below the window, so that nothing fetches it before the jump)
  for i = 2, 120 do cells[i] = { cell_type = "code", id = "t" .. i, metadata = vim.empty_dict(), source = "y = " .. i, execution_count = i, outputs = {} } end
  cells[121] = img_cell(121, "image/png", vim.base64.encode(fresh()))
  local buf, nb = open(write_nb(cells))
  settled(buf, 5000)
  local s121 = nb.cells[121].outputs[1].data["image/png"]
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  J.jump_image(buf, 1)
  local at = nb:cell_at_line(vim.api.nvim_win_get_cursor(0)[1])
  chk("L13c the jump to the next image cell finds a cell whose image is a stand-in", is_lazy(s121) and at == "c121",
      tostring(at) .. ", " .. type(s121))
  nb.cells[121]._output_hidden = true
  local lines = nb:to_lines()
  local hidden = false
  for _, l in ipairs(lines) do if l:find("output hidden (1 image", 1, true) then hidden = true end end
  chk("L13d a hidden output's line counts its stand-in as an image", hidden)
  close(buf)
  -- an Output widget's saved image: its bytes are in the widget's state, and it is drawn from them as before
  local wbuf = open("tests/fixtures/widgets/widgets_gallery_saved.ipynb")
  turn(300)
  local widget_img
  for key, e in pairs(R.entries) do
    if key:find("w", #tostring(wbuf) + 1, true) and type(e.src) == "string" and e.lazy == nil and e.box then widget_img = key end
  end
  chk("L13e an Output widget's saved image comes with its bytes and is drawn from them", widget_img ~= nil,
      vim.inspect(vim.tbl_keys(R.entries)))
  close(wbuf)
end

-- ── L14, L15: the library ready, the scale answered, the scale kept ────
-- (the open's own renders done first: its follow-up and the kernel's start; none for 700 ms). The start the open
-- carried ends with a render of its own (init.lua's start_kernel: the kernel's name in the footers), which a loaded
-- host gives seconds after the open: the wait is for that end (the notebook's _start_waiter cleared), then the 700 ms
local function quiet(buf)
  local nb = NB.get(buf)
  wait(function() return nb == nil or nb._start_waiter == nil end, 60000)
  local last, n = vim.uv.hrtime(), Render._render_n
  wait(function()
    if Render._render_n ~= n then n, last = Render._render_n, vim.uv.hrtime() end
    return (vim.uv.hrtime() - last) / 1e6 > 700
  end, 10000)
end
do
  local path = plots(12, 160, 120)
  -- the cell and scale the session will learn are the ones cells.json remembers
  new_session(remembered(13, 33, nil))
  J.config.image_scale = 1
  local stub = stub_client()
  local real_client = Fetch and Fetch._client_of
  if Fetch then Fetch._client_of = function() return stub end end
  library_opening()
  watch(path)
  local buf = open(path)
  quiet(buf)
  local n0 = Render._render_n
  local first_rows = W.first and W.first.rows
  -- (who asks for a render, shown when the check fails)
  local asked = {}
  local real_refresh = Render.refresh
  Render.refresh = function(...)
    asked[#asked + 1] = debug.traceback("", 2):gsub("\n%s*", " | "):sub(1, 400)
    return real_refresh(...)
  end
  library_opens()
  turn(300)
  chk("L14 the library ready with the cell and scale the first render used draws nothing again", Render._render_n == n0,
      (Render._render_n - n0) .. " renders: " .. table.concat(asked, " || "))
  close(buf)
  -- auto on macOS: the first render at the scale remembered (1), the display answers 2: one render, at 2x
  new_session(remembered(13, 33, 1))
  J.config.image_scale = "auto"
  Image._is_macos = true
  display_answers(2, 150)
  library_opening()
  watch(path)
  buf = open(path)
  quiet(buf)
  local k1 = key_of(buf, "c1")
  local b_first = Image.box(k1)
  asked = {}
  library_opens()
  local n1 = Render._render_n
  wait(function() local b = Image.box(k1); return b and b.disp_w == 320 end, 5000)
  turn(200)
  local b_last = Image.box(k1)
  Render.refresh = real_refresh
  chk("L14b a scale answer that differs from the one the first render used draws the notebook once, at that scale",
      b_first and b_first.disp_w == 160 and b_last and b_last.disp_w == 320 and Render._render_n - n1 == 1,
      vim.inspect({ b_first and b_first.disp_w, b_last and b_last.disp_w, Render._render_n - n1 }) .. " " .. table.concat(asked, " || "))
  close(buf)
  -- L15: the answer is in cells.json, under the terminal's names, and the next session starts from it
  local f = vim.json.decode(table.concat(vim.fn.readfile(vim.fn.stdpath("state") .. "/jupynvim/cells.json"), "\n"))
  local name, env = names()
  chk("L15 the answered scale is kept in cells.json under the terminal's names", type(f[name]) == "table" and f[name].scale == 2
      and (env == nil or (type(f[env]) == "table" and f[env].scale == 2)), vim.inspect(f))
  Image._forget_cells_session()
  Image._reset_scale()
  chk("L15b the next session's scale before its answer is the one kept", Image.device_scale() == 2, tostring(Image.device_scale()))
  J.config.image_scale = 1
  chk("L15c a number is the scale whatever is kept", Image.device_scale() == 1)
  Image._is_macos = false
  J.config.image_scale = "auto"
  chk("L15d off macOS auto is 1 whatever is kept", Image.device_scale() == 1)
  J.config.image_scale = 1
  Image._is_macos = type(jit) == "table" and jit.os == "OSX"
  Job.display_scale = real_ds
  N.status, N.when_ready = real_status, real_when
  if Fetch then Fetch._client_of = real_client end
  turn(20)
  local _ = first_rows
end

-- ── L16: the line count of BufReadCmd ──────────────────────────────────
do
  local okc, LC = pcall(require, "jupynvim.notebook.linecount")
  local function io_count(p) local n = 0; for _ in io.lines(p) do n = n + 1 end; return n end
  local many = {}
  for i = 1, 2733 do many[#many + 1] = ('  "line %d of a notebook",'):format(i) end
  local files = {
    { "empty", "" }, { "one line", "{}\n" }, { "no final newline", "{\n \"a\": 1\n}" },
    { "CRLF", "{\r\n \"a\": 1\r\n}\r\n" }, { "2733 lines", table.concat(many, "\n") .. "\n" },
  }
  for _, ffi_on in ipairs({ true, false }) do
    if okc then LC._ffi = ffi_on end
    for _, f in ipairs(files) do
      local p = tmp .. "/lc_" .. f[1]:gsub(" ", "_")
      local h = assert(io.open(p, "wb")); h:write(f[2]); h:close()
      local got = okc and LC.count(p)
      chk(("L16 the line count %s of a file with %s is io.lines's (%d)"):format(ffi_on and "in C" or "without the FFI", f[1], io_count(p)),
          got == io_count(p), tostring(got))
    end
  end
  if okc then LC._ffi = true end
  chk("L16b a file that cannot be read gives nil", okc and LC.count(tmp .. "/no_such_file") == nil)
  -- the 10 MB notebook of 160 plots as image_measure.py writes it (640 x 480 plots of about 48 KB)
  local plot = vim.base64.encode(readf(FIX .. "plot.png"))
  local cells = {}
  for i = 1, 160 do cells[i] = img_cell(i, "image/png", plot) end
  local big = tmp .. "/nb160.ipynb"
  local h = assert(io.open(big, "w"))
  h:write(vim.json.encode({ cells = cells, nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict() }), "\n")
  h:close()
  local size = vim.uv.fs_stat(big).size
  local first_ms
  local med, runs = nil, {}
  local lc_limit = MF.limit(0.8)
  local kb_before, kb_after
  if okc then
    local t0 = vim.uv.hrtime(); LC.count(big); first_ms = (vim.uv.hrtime() - t0) / 1e6
    -- the median of 9; a busy host only makes a count slower, so a median within the limit decides, and one over
    -- it is measured again, at most three times in all (the limit stays)
    for attempt = 1, 3 do
      local ms = {}
      if attempt > 1 then LC.count(big) end   -- once untimed
      collectgarbage("collect"); collectgarbage("stop")
      local kb0 = collectgarbage("count")
      for _ = 1, 9 do
        local t = vim.uv.hrtime(); LC.count(big); ms[#ms + 1] = (vim.uv.hrtime() - t) / 1e6
      end
      local kb1 = collectgarbage("count")
      collectgarbage("restart")
      if attempt == 1 then kb_before, kb_after = kb0, kb1 end
      table.sort(ms)
      med = ms[5]
      runs[#runs + 1] = ("%.3f"):format(med)
      if med <= lc_limit then break end
    end
  end
  T.check(chk, ("L16c the line count of the %.1f MB notebook of 160 plots: median %s ms (first %s ms), at most %s%s"):format(size / 1e6,
      #runs > 0 and table.concat(runs, ", then ") or "none", first_ms and ("%.3f"):format(first_ms) or "none", MF.num(lc_limit), MF.note()),
      med ~= nil and (med <= lc_limit
        or MF.report("L16c the line count of the 160-plot notebook, median of 9", med, lc_limit, { unit = " ms" })),
      "median " .. tostring(med and ("%.3f ms"):format(med) or "none"))
  chk("L16d and it makes no Lua string of the file (under 1 MiB of Lua memory for nine counts)",
      kb_after ~= nil and (kb_after - kb_before) < 1024, kb_after and ("%.0f KiB"):format(kb_after - kb_before) or "")
  -- BufReadCmd counts with it
  local counted
  if okc then
    local real = LC.count
    LC.count = function(p) counted = p; return real(p) end
    vim.cmd("edit " .. vim.fn.fnameescape(big))
    local b = vim.fn.bufnr(big)
    wait(function() return NB.get(b) ~= nil end, 10000)
    LC.count = real
    close(b)
  end
  chk("L16e BufReadCmd counts the notebook's lines with it", counted == big or counted == vim.fn.fnamemodify(big, ":p"), tostring(counted))
end

-- ── L17: the first paint, whatever the first cell ────────────────────
-- A notebook opens in command mode. Its first render comes before cellmode.attach (D32), and drawn in the mode
-- cellmode gives a buffer it does not know yet (edit), or the mode a reopened one was left in, it drew a markdown or
-- raw cell 1 as its edit box: the redraw attach ends with painted that, and the render after it drew the cell
-- rendered, with fewer rows, so the whole notebook moved up under the user.
do
  new_session(remembered(13, 33, 1))
  Image.read_cell()
  local CM = require("jupynvim.notebook.cellmode")
  local firsts = {
    { "a markdown cell first", { cell_type = "markdown", id = "c1", metadata = vim.empty_dict(),
        source = "# An analysis\n\nSome words of introduction to the plots below.\n\n- one\n- two" } },
    { "a one-line markdown cell first", { cell_type = "markdown", id = "c1", metadata = vim.empty_dict(), source = "# An analysis" } },
    { "a raw cell first", { cell_type = "raw", id = "c1", metadata = vim.empty_dict(), source = "raw text\nline two" } },
    { "a code cell first", "code" },
  }
  local function nb_with(first)
    local cells = {}
    for i = 1, 8 do cells[i] = img_cell(i, "image/png", vim.base64.encode(fresh())) end
    if first ~= "code" then cells[1] = first end
    return write_nb(cells)
  end
  -- the screen rows above a cell's first source line (cell 2's, "# cell 2", unless named), from the top of the buffer
  local function row_of(buf, line)
    local win = vim.fn.bufwinid(buf)
    if win == -1 then return "no window" end
    for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      if l == line then
        local ok, h = pcall(vim.api.nvim_win_text_height, win, { start_row = 0, end_row = i - 1, end_vcol = 0 })
        return ok and h.all or ("error " .. tostring(h))
      end
    end
    return "no " .. line
  end
  -- What the first paint of the open shows (the open runs on a turn of the loop after BufReadCmd): the state at the
  -- first redraw asked for while the notebook, its new model made, is the current buffer (the one cellmode.attach
  -- ends with), else the state when J.open returns (the screen update after it).
  local real_cmd, real_redraw, real_open = vim.cmd, vim.api.nvim__redraw, J.open
  local function paint_watch(path, old, line)
    local seen = {}
    local function look(at)
      if seen.row ~= nil then return end
      local b = vim.fn.bufnr(path)
      if b > 0 and NB.get(b) and NB.get(b) ~= old and (at == "open" or vim.api.nvim_get_current_buf() == b) then
        seen.row, seen.at = row_of(b, line), at
      end
    end
    vim.cmd = setmetatable({}, {
      __index = function(_, k) if k == "redraw" then look("redraw") end; return real_cmd[k] end,
      __call = function(_, c, ...)
        if type(c) == "string" and c:match("^%s*redraw") then look("redraw") end
        return real_cmd(c, ...)
      end,
    })
    vim.api.nvim__redraw = function(o) if type(o) == "table" and o.flush then look("redraw") end; return real_redraw(o) end
    J.open = function(...)
      local r = { real_open(...) }
      look("open")
      return unpack(r, 1, table.maxn(r))
    end
    return seen, function() vim.cmd, vim.api.nvim__redraw, J.open = real_cmd, real_redraw, real_open end
  end
  local function first_paint(label, path, act, line)
    line = line or "# cell 2"
    local b0 = vim.fn.bufnr(path)
    local old = b0 > 0 and NB.get(b0) or nil
    watch(path, old)
    local seen, unhook = paint_watch(path, old, line)
    local ok, err = pcall(act)
    local b = vim.fn.bufnr(path)
    wait(function() return b > 0 and NB.get(b) ~= nil and NB.get(b) ~= old and W.first ~= nil and seen.row ~= nil end, 15000)
    unhook()
    if not ok then chk(label .. ": opens", false, tostring(err)); return b end
    settled(b, 15000)
    turn(400)
    local later = row_of(b, line)
    Render.refresh_sync(NB.get(b), vim.fn.bufwinid(b))
    local first, last = W.first, W.last
    chk(label .. ": the first render draws in the mode the notebook opens in (command)",
        first ~= nil and first.mode == "command" and CM.mode(b) == "command",
        ("first render %s, now %s"):format(first and first.mode, CM.mode(b)))
    chk(label .. ": the first render's rows are the last ones", first ~= nil and last ~= nil and first.rows == last.rows,
        ("%s then %s"):format(first and first.rows, last and last.rows))
    chk(label .. ": " .. line .. " is on the row the first paint puts it on", type(seen.row) == "number" and seen.row == later,
        ("row %s at the first paint (%s), %s settled"):format(tostring(seen.row), tostring(seen.at), tostring(later)))
    return b
  end
  for _, fc in ipairs(firsts) do
    local name, first = fc[1], fc[2]
    local p1 = nb_with(first)
    local b1 = first_paint("L17 " .. name .. ", :edit", p1, function() vim.cmd("edit " .. vim.fn.fnameescape(p1)) end)
    -- cell 1 being edited (in its own source), then the file read again
    local w1 = vim.fn.bufwinid(b1)
    if w1 ~= -1 then pcall(vim.api.nvim_win_set_cursor, w1, { 1, 0 }) end
    pcall(CM.enter_edit, b1)
    chk("L17 " .. name .. ": cell 1 is being edited before the :e!", CM.mode(b1) == "edit" and CM.selected_idx(b1) == 1,
        CM.mode(b1) .. " " .. tostring(CM.selected_idx(b1)))
    first_paint("L17 " .. name .. ", :e! while cell 1 is being edited", p1, function() vim.cmd("edit!") end)
    close(b1)
    local p2 = nb_with(first)
    local b2 = first_paint("L17 " .. name .. ", :tabe", p2, function() vim.cmd("tabedit " .. vim.fn.fnameescape(p2)) end)
    pcall(vim.cmd, "tabclose")
    close(b2)
    local p3 = nb_with(first)
    local b3 = first_paint("L17 " .. name .. ", the explorer's open (J.open)", p3, function() J.open(p3) end)
    close(b3)
    -- a remote's notebook, opened from its explorer through the alias's own client (this machine's backend stands in
    -- for the remote's)
    local p4 = nb_with(first)
    local real_for = J.client_for
    J.client_for = function() return J._ensure_client() end
    local b4 = first_paint("L17 " .. name .. ", a remote's notebook (its alias)", p4, function() J.open(p4, { alias = "jnvtest" }) end)
    chk("L17 " .. name .. ": the remote's notebook is its alias's", NB.get(b4) ~= nil and NB.get(b4).alias == "jnvtest",
        tostring(NB.get(b4) and NB.get(b4).alias))
    close(b4)
    J.client_for = real_for
  end
  -- a markdown cell further down being edited, then the file read again: the first paint draws it rendered too
  local cells = {}
  for i = 1, 8 do cells[i] = img_cell(i, "image/png", vim.base64.encode(fresh())) end
  cells[3] = { cell_type = "markdown", id = "c3", metadata = vim.empty_dict(),
               source = "## Results\n\nWhat the plots above show, in a few words.\n\n- one\n- two" }
  local p5 = write_nb(cells)
  local b5 = first_paint("L17 a markdown cell 3, :edit", p5, function() vim.cmd("edit " .. vim.fn.fnameescape(p5)) end, "# cell 4")
  local w5 = vim.fn.bufwinid(b5)
  local l3
  for i, l in ipairs(vim.api.nvim_buf_get_lines(b5, 0, -1, false)) do if l == "## Results" then l3 = i end end
  if w5 ~= -1 and l3 then pcall(vim.api.nvim_win_set_cursor, w5, { l3, 0 }) end
  pcall(CM.enter_edit, b5)
  chk("L17 a markdown cell 3 is being edited before the :e!", CM.mode(b5) == "edit" and CM.selected_idx(b5) == 3,
      CM.mode(b5) .. " " .. tostring(CM.selected_idx(b5)))
  first_paint("L17 a markdown cell 3, :e! while it is being edited", p5, function() vim.cmd("edit!") end, "# cell 4")
  close(b5)
end

vim.fn.delete(tmp, "rf")

T.finish(fails, "ALL IMAGE-LAZY CHECKS PASSED", "IMAGE-LAZY")
