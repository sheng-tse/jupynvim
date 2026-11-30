-- Several images in one cell (#34), and the output messages that decide
-- which images a cell holds.
--
-- Every code cell had exactly one image slot, keyed by the cell id. The
-- render took the first image output and stopped, and the live path wrote
-- each new image into that same slot, so a cell with two plt.show() calls
-- showed one plot, and which one came down to timing.
--
-- Each image output now has its own key. That makes two Jupyter messages
-- matter that the single slot hid: clear_output(wait=True), which has to
-- replace a live-updating frame instead of stacking one per iteration, and
-- update_display_data, which has to change the output it names.

package.path = "./lua/?.lua;./lua/?/init.lua;./tests/lib/outputs/?.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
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
-- (one CSS pixel is one device pixel here: the rows below are worked out at
-- scale 1, and the machine may have a 2x display)
J.setup({ log_level = "warn", image_renderer = "placeholder", image_scale = 1 })
vim.notify = function() end

local png = require("png_fixture")
local A = vim.base64.encode(png(120, 90, 1))
local B = vim.base64.encode(png(120, 90, 2))
local C = vim.base64.encode(png(120, 90, 3))
-- the library draws the images (a real session's path)
chk("the library is loaded for this spec", require("jupynvim.native").load())
-- an image takes the size of its pixels (no cap by default): a 120 x 90 plot
-- is as many rows as the cell height says, not a fixed box
local ROWS = Image.fit({ w = 120, h = 90 }, nil, Image.cell_px(), 76, 1, {}).rows

local function display(b64, display_id)
  return { output_type = "display_data", metadata = vim.empty_dict(),
           data = { ["image/png"] = b64, ["text/plain"] = "<Figure>" },
           transient = display_id and { display_id = display_id } or nil }
end

local function open(outputs)
  local p = tmp .. "/" .. vim.fn.fnamemodify(vim.fn.tempname(), ":t") .. ".ipynb"
  local f = io.open(p, "w")
  f:write(vim.json.encode({
    cells = { { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = "plot()",
                execution_count = 1, outputs = outputs } },
    metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } },
    nbformat = 4, nbformat_minor = 5,
  }))
  f:close()
  local buf = J.open(p)
  vim.wait(3000, function() return NB.get(buf) ~= nil end, 20)
  vim.api.nvim_set_current_buf(buf)
  -- The notebook is at rest before a case starts: its kernel has started (that reply asks
  -- for a render) and the frame clock has no frame pending (one per 33 ms). A render that
  -- lands in the middle of a case frees the image keys the case registered for outputs
  -- the notebook does not hold.
  vim.wait(20000, function() local n = NB.get(buf); return n and (n.kernel_started or n.kernel_error) end, 20)
  local Frame = require("jupynvim.notebook.frame")
  vim.wait(3000, function() return not Frame.pending(buf) end, 5)
  vim.wait(80)
  return buf, p
end

-- the i-th output image of cell c1 in the notebook on screen
local function key(i)
  return Image.output_key(Image.output_owner(vim.api.nvim_get_current_buf(), "c1"), i)
end
-- the base64 of the image a key shows once it is in the terminal (the model
-- holds the image bytes; the check compares what each plot was)
local function shown_key(k)
  local p = Image._placements[k]
  local e = Image._registry.entries[k]
  return p and e and p.state == "up" and Image.b64_of(e.src) or nil
end
local function shown(i) return shown_key(key(i)) end

local function settle(want)
  vim.wait(3000, function()
    for i, b in ipairs(want) do if shown(i) ~= b then return false end end
    return true
  end, 20)
  vim.wait(300)
end

local function image_rows(buf)
  local cell = NB.get(buf).cells[1]
  return #Render._build_image_virt_lines(cell, 80, NB.get(buf), "")
end

local function event(buf, ev)
  J._handle_cell_event({ session_id = NB.get(buf).session_id, cell_id = "c1", event = ev })
end

local function close(buf, p)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  Image.clear_all()
  os.remove(p)
end

-- Count the transmits that reach the backend, to catch doubled sends.
local transmits = 0
local function count_transmits()
  local cl = J.client
  if cl and not cl.__counted then
    -- an upload is one write to the backend (kitty_write) that starts with the
    -- transmit (a=t); the placements and deletes that follow are other writes
    local orig = cl.call
    cl.call = function(self, method, params, ...)
      if method == "kitty_write" and type(params) == "table" and type(params.data) == "string"
         and params.data:find("\27_Ga=t", 1, true) == 1 then
        transmits = transmits + 1
      end
      return orig(self, method, params, ...)
    end
    cl.__counted = true
  end
end

-- ── opened from disk ────────────────────────────────────────────────────
do
  local buf, p = open({ display(A), display(B) })
  count_transmits()
  settle({ A, B })
  chk("both plots are transmitted", shown(1) == A and shown(2) == B,
      ("slot1=%s slot2=%s"):format(shown(1) == A and "A" or tostring(shown(1) and "other"),
                                   shown(2) == B and "B" or tostring(shown(2) and "other")))
  chk("each plot has its own image id",
      Image._placements[key(1)] and Image._placements[key(2)]
      and Image._placements[key(1)].image_id ~= Image._placements[key(2)].image_id)
  chk("the cell reserves rows for both plots and a gap", image_rows(buf) == 2 * ROWS + 1,
      image_rows(buf) .. " rows")
  local ids = { Image._placements[key(1)].image_id, Image._placements[key(2)].image_id }
  Render.refresh_sync(NB.get(buf), vim.fn.bufwinid(buf))
  chk("a later render keeps both, in order",
      Image._placements[key(1)].image_id == ids[1] and Image._placements[key(2)].image_id == ids[2])
  close(buf, p)
end

-- ── produced live, the reported case ─────────────────────────────────────
do
  local buf, p = open({})
  count_transmits()
  transmits = 0
  event(buf, { kind = "execute_input", execution_count = 1 })
  event(buf, { kind = "display_data", data = { ["image/png"] = A }, metadata = {} })
  event(buf, { kind = "display_data", data = { ["image/png"] = B }, metadata = {} })
  settle({ A, B })
  chk("a live run with two plt.show() shows both", shown(1) == A and shown(2) == B)
  chk("each plot is sent to the terminal once", transmits == 2, transmits .. " transmits")

  -- re-run producing a single plot: the second slot must go. While the run is on, the picture of the output it
  -- cleared stays in the terminal unseen (a far picture, no row), and the run's end frees it
  event(buf, { kind = "execute_input", execution_count = 2 })
  event(buf, { kind = "display_data", data = { ["image/png"] = C }, metadata = {} })
  settle({ C })
  local e2 = Image._registry.entries[key(2)]
  chk("a re-run with fewer plots draws only its own while it runs, the other one held unseen",
    shown(1) == C and image_rows(buf) == ROWS and (e2 == nil or e2.hidden == true),
    ("%d rows, entry 2 %s"):format(image_rows(buf), e2 and ("hidden " .. tostring(e2.hidden)) or "gone"))
  event(buf, { kind = "status", state = "idle" })
  vim.wait(2000, function() return Image._placements[key(2)] == nil end, 10)
  chk("a re-run with fewer plots frees the extra one when it ends", shown(1) == C and Image._placements[key(2)] == nil)
  close(buf, p)
end

-- ── a re-run whose output comes after a frame was drawn ─────────────────
-- A run clears its cell's outputs at its start (execute_input) and the kernel
-- gives the new ones later. A frame drawn in between found the old pictures
-- gone: it deleted them from the terminal and gave their ids back, so a run
-- that showed the same picture again sent it again (a slow kernel, any plot
-- that takes more than a frame to make: remote matrix RM-07), and a new
-- picture took the id of the one it replaced. Until the run ends the old
-- pictures stay; the run's end frees what no output took.
do
  local buf, p = open({})
  local nb = NB.get(buf)
  count_transmits()
  event(buf, { kind = "execute_input", execution_count = 1 })
  event(buf, { kind = "display_data", data = { ["image/png"] = A }, metadata = {} })
  settle({ A })
  event(buf, { kind = "status", state = "idle" })
  vim.wait(300)
  local id_a = Image._placements[key(1)] and Image._placements[key(1)].image_id
  transmits = 0
  -- run again: the run starts, a frame is drawn before the kernel's output, then the same picture comes
  event(buf, { kind = "status", state = "busy" })
  event(buf, { kind = "execute_input", execution_count = 2 })
  Render.refresh_sync(nb, vim.fn.bufwinid(buf))
  local held = Image._placements[key(1)]
  chk("RR1 the frame drawn after the run's start keeps the cleared picture in the terminal, unseen (no row)",
    held ~= nil and held.image_id == id_a and held.dead ~= true and image_rows(buf) == 0
      and Image._registry.entries[key(1)] and Image._registry.entries[key(1)].hidden == true,
    held and ("id %s (was %s), dead %s, %d rows"):format(tostring(held.image_id), tostring(id_a), tostring(held.dead), image_rows(buf)) or "freed")
  event(buf, { kind = "display_data", data = { ["image/png"] = A }, metadata = {} })
  settle({ A })
  Render.refresh_sync(nb, vim.fn.bufwinid(buf))
  vim.wait(300)
  chk("RR2 the same picture shown again by the run is drawn under its id with nothing sent",
    shown(1) == A and Image._placements[key(1)].image_id == id_a and transmits == 0 and image_rows(buf) == ROWS,
    ("id %s (was %s), %d transmits, %d rows"):format(tostring(Image._placements[key(1)] and Image._placements[key(1)].image_id),
      tostring(id_a), transmits, image_rows(buf)))
  event(buf, { kind = "status", state = "idle" })
  vim.wait(300)
  -- run again with another picture: it takes a new id, and the one it replaced is freed
  event(buf, { kind = "status", state = "busy" })
  event(buf, { kind = "execute_input", execution_count = 3 })
  Render.refresh_sync(nb, vim.fn.bufwinid(buf))
  local old = Image._placements[key(1)]
  event(buf, { kind = "display_data", data = { ["image/png"] = B }, metadata = {} })
  settle({ B })
  local id_b = Image._placements[key(1)] and Image._placements[key(1)].image_id
  chk("RR3 another picture shown by the run takes a new id, and the one it replaced is freed",
    shown(1) == B and id_b ~= nil and id_b ~= id_a and transmits == 1 and old ~= nil and old.dead == true
      and Image._registry.by_id[id_a] == nil,
    ("id %s (A had %s), %d transmits, old dead %s"):format(tostring(id_b), tostring(id_a), transmits, tostring(old and old.dead)))
  event(buf, { kind = "status", state = "idle" })
  vim.wait(300)
  -- a run that shows no picture: the cleared one stays while it runs and goes at its end
  event(buf, { kind = "status", state = "busy" })
  event(buf, { kind = "execute_input", execution_count = 4 })
  Render.refresh_sync(nb, vim.fn.bufwinid(buf))
  event(buf, { kind = "stream", name = "stdout", text = "no plot\n" })
  Render.refresh_sync(nb, vim.fn.bufwinid(buf))
  local kept = Image._placements[key(1)]
  local kept_ok = kept ~= nil and kept.image_id == id_b and kept.dead ~= true
  event(buf, { kind = "status", state = "idle" })
  vim.wait(2000, function() return Image._placements[key(1)] == nil end, 10)
  chk("RR4 a run that shows no picture keeps the cleared one while it runs and frees it when it ends",
    kept_ok and Image._placements[key(1)] == nil and Image._registry.by_id[id_b] == nil and kept.dead == true,
    ("kept while running %s, after the end %s"):format(tostring(kept_ok), tostring(Image._placements[key(1)] ~= nil)))
  close(buf, p)
end

-- ── clear_output(wait=True): a live-updating frame ──────────────────────
do
  local buf, p = open({})
  event(buf, { kind = "execute_input", execution_count = 1 })
  event(buf, { kind = "display_data", data = { ["image/png"] = A }, metadata = {} })
  settle({ A })
  -- the backend applies the deferred clear and says so on the next output
  event(buf, { kind = "clear_output", wait = true })
  chk("clear_output(wait=True) keeps the frame until the next one", #NB.get(buf).cells[1].outputs == 1)
  event(buf, { kind = "display_data", data = { ["image/png"] = B }, metadata = {}, clear_first = true })
  settle({ B })
  chk("the next frame replaces it instead of stacking", #NB.get(buf).cells[1].outputs == 1
      and shown(1) == B and Image._placements[key(2)] == nil)
  close(buf, p)
end

-- ── update_display_data ──────────────────────────────────────────────────
do
  local buf, p = open({})
  event(buf, { kind = "execute_input", execution_count = 1 })
  event(buf, { kind = "display_data", data = { ["image/png"] = A }, metadata = {},
               transient = { display_id = "h1" } })
  event(buf, { kind = "display_data", data = { ["image/png"] = B }, metadata = {},
               transient = { display_id = "h2" } })
  settle({ A, B })
  event(buf, { kind = "update_display_data", display_id = "h1",
               data = { ["image/png"] = C }, metadata = {}, cells = { "c1" } })
  settle({ C, B })
  chk("h.update() replaces the output it names", shown(1) == C and shown(2) == B)
  close(buf, p)
end

-- ── saving when a cell has several ───────────────────────────────────────
do
  local buf, p = open({ display(A), display(B) })
  settle({ A, B })
  local offered
  local real_select = vim.ui.select
  vim.ui.select = function(items, _, cb) offered = #items; cb(items[2]) end
  local real_input = vim.fn.input
  local out = tmp .. "/second.png"
  vim.fn.input = function() return out end
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  J.save_image(buf)
  vim.ui.select, vim.fn.input = real_select, real_input
  local f = io.open(out, "rb")
  local got = f and f:read("*a")
  if f then f:close() end
  chk(":JupynvimSaveImage offers each image in the cell", offered == 2, tostring(offered))
  chk("and saves the one picked", got == vim.base64.decode(B))
  close(buf, p)
end

-- ── an output that goes away while its image is being prepared ──────────
-- The library prepares an image on a worker, so a render can find the output
-- gone before the answer comes. The image must not land for a key nothing
-- would ever clear again (a gif kept animating for the rest of the session),
-- and what the worker made (a shared-memory object) must go at once.
do
  local buf, p = open({})
  local nb = NB.get(buf)
  event(buf, { kind = "execute_input", execution_count = 1 })
  event(buf, { kind = "display_data", data = { ["image/png"] = A }, metadata = {} })
  vim.wait(1000, function() return Image._registry.entries[key(1)] ~= nil end, 5)
  Render.refresh_sync(nb, vim.fn.bufwinid(buf))   -- the image is asked for and its PREPARE starts
  local img = Image._placements[key(1)]
  local started = img ~= nil and (img.state == "queued" or img.state == "up")
  nb.cells[1].outputs = {}                        -- the output goes
  Render.refresh_sync(nb, vim.fn.bufwinid(buf))
  vim.wait(1500)
  chk("an image whose output vanished while it was prepared is freed",
      started and Image._placements[key(1)] == nil and Image._registry.entries[key(1)] == nil
        and Image._registry.names_n == 0,
      started and "still placed" or "the image was never asked for")
  close(buf, p)
end

-- ── a newer frame overtakes an older one on the way ──────────────────────
do
  -- (the cell's own output is the newer frame B, so a render in between keeps it)
  local buf, p = open({ display(B) })
  settle({ B })
  local base = Image._placements[key(1)]
  Image.ensure_transmitted(key(1), A, function() end, { renderer = "placeholder", mime = "image/png" })
  local old = Image._placements[key(1)]
  local old_id = old and old.image_id
  -- the newer frame is asked for while the older one is still being prepared
  Image.ensure_transmitted(key(1), B, function() end, { renderer = "placeholder", mime = "image/png" })
  vim.wait(2000, function() return shown(1) == B end, 10)
  vim.wait(300)
  chk("a newer frame is not covered by the older one landing after it", shown(1) == B,
      shown(1) == A and "the older frame is showing" or "nothing is showing")
  chk("and the older frame's image is freed", old_id ~= nil and old ~= base and Image._registry.by_id[old_id] == nil
      and old.dead == true, tostring(old_id))
  close(buf, p)
end

-- ── deleting a markdown image, then undo ─────────────────────────────────
do
  local p = tmp .. "/md.ipynb"
  local f = io.open(p, "w")
  f:write(vim.json.encode({ cells = { { cell_type = "markdown", id = "m1", metadata = vim.empty_dict(),
    source = "# pic\n\n![p](data:image/png;base64," .. A .. ")\n" } }, nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f:close()
  local buf = J.open(p)
  vim.wait(3000, function() return NB.get(buf) ~= nil end, 20)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  vim.wait(3000, function() return Image._placements["m1_md_1"] ~= nil end, 20)
  local src = nb.cells[1].source
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  J.delete_image(buf)
  vim.wait(400)
  chk("deleting a markdown image takes it off the screen", Image._placements["m1_md_1"] == nil)
  -- what u does: the placeholder line comes back
  nb.cells[1].source = src
  J._populate_buffer(nb)
  Render.refresh_sync(nb, vim.fn.bufwinid(buf))
  vim.wait(2000, function() return Image._placements["m1_md_1"] ~= nil end, 20)
  chk("undoing the delete brings the image back", Image._placements["m1_md_1"] ~= nil)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  Image.clear_all()
end

-- ── two copies of one notebook ───────────────────────────────────────────
-- A copied .ipynb keeps its original's cell ids. Images were owned by the cell
-- id alone, so the copies shared one slot per output, and clearing the plot
-- in one copy freed the other copy's.
do
  local ba, pa = open({ display(A) })
  settle({ A })
  local bb, pb = open({ display(B) })
  settle({ B })
  local b_key = key(1)
  vim.api.nvim_set_current_buf(ba)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  require("jupynvim").clear_cell_output(ba)
  vim.wait(300)
  local p = Image._placements[b_key]
  chk("clearing the plot in one copy keeps the other copy's", p ~= nil and shown_key(b_key) == B)
  pcall(vim.api.nvim_buf_delete, bb, { force = true })
  os.remove(pb)
  close(ba, pa)
end

-- ── a markdown cell's embedded images: every type the pipeline reads shows as itself ─────────────
-- (the old pipeline converted a JPEG, a GIF, a WebP, a BMP or an SVG with an external program and fell back to
-- character art without it; now the library reads each as it is, so each is up in the terminal and a still one
-- is one PREPARE)
do
  local function slurp(name)
    local f = assert(io.open("tests/fixtures/images/" .. name, "rb"))
    local d = f:read("*a")
    f:close()
    return d
  end
  local types = {
    { "image/png", slurp("plot.png") },
    { "image/jpeg", slurp("photo.jpg") },
    { "image/gif", slurp("anim.gif") },
    { "image/webp", slurp("still.webp") },
    { "image/bmp", slurp("bmp24.bmp") },
    { "image/svg+xml", slurp("shapes.svg") },
  }
  local src = { "# every type" }
  for i, t in ipairs(types) do
    src[#src + 1] = ("\n![t%d](data:%s;base64,%s)"):format(i, t[1], vim.base64.encode(t[2]))
  end
  local p = tmp .. "/embedded_types.ipynb"
  local f = io.open(p, "w")
  f:write(vim.json.encode({
    cells = { { cell_type = "markdown", id = "m1", metadata = vim.empty_dict(), source = table.concat(src, "\n") } },
    metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } },
    nbformat = 4, nbformat_minor = 5,
  }))
  f:close()
  local buf = J.open(p)
  vim.wait(3000, function() return NB.get(buf) ~= nil end, 20)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  local win = vim.fn.bufwinid(buf)
  local function up(i)
    local pl = Image._placements["m1_md_" .. i]
    return pl ~= nil and pl.state == "up"
  end
  vim.wait(5000, function()
    Render.refresh_sync(nb, win)
    for i = 1, #types do if not up(i) then return false end end
    return true
  end, 20)
  local bad = {}
  for i, t in ipairs(types) do
    local e = Image._registry.entries["m1_md_" .. i]
    if not up(i) then bad[#bad + 1] = t[1] .. " is not up"
    elseif not e or e.mime ~= t[1] then bad[#bad + 1] = t[1] .. " is held as " .. tostring(e and e.mime) end
  end
  chk("M1 a markdown cell shows a PNG, JPEG, GIF, WebP, BMP and SVG embedded as data URIs, each as itself",
      #bad == 0, table.concat(bad, "; "))
  close(buf, p)
end

vim.fn.delete(tmp, "rf")

if fails == 0 then
  io.write("\nALL MULTI-IMAGE CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nMULTI-IMAGE: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
