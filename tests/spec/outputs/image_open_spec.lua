-- The open of a notebook heavy with images (IP-14): what the image registry does for each image stays with the
-- images near a window, and nothing the open does grows with the square of the images.
--
--   nvim --headless -u NONE -c "luafile tests/spec/outputs/image_open_spec.lua" -c "cquit 3"
--
-- O1  the probes of many images ask for one sync_view, not one each (Image._sync_soon)
-- O2  an answer given in the request itself draws nothing again (the render that asked has the box); one that
--     comes later, from a worker, draws its cell once
-- O3  a sync_view asks the views of the images whose cell the group's finder names, and takes the rest of the
--     group as far; a finder that cannot tell, or an entry with no cell, is asked as before
-- O4  the distance of an image found far unasked is asked when an eviction orders the images out of view: the
--     farthest goes first, as when every view was asked
-- O5  a render's clear of a cell's gone outputs walks that cell's keys, not every key of every notebook
-- O6  a notebook of 160 plots opened in a window: one sync_view asks the views of the cells near the window only,
--     and every image's class is the one its own view gives

package.path = "./lua/?.lua;./lua/?/init.lua;./tests/lib/outputs/?.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end
-- a check whose verdict is a duration is judged beside other sections only when it passes: over its limit it
-- is deferred to the suite's run of this spec alone, where the same limit decides (tests/lib/outputs/timed_beside.lua)
local T = require("timed_beside")

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp .. "/undo", "p")
vim.env.TERM = "xterm-kitty"
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()
vim.env.XDG_STATE_HOME = tmp .. "/state"
vim.o.undodir = tmp .. "/undo//"

local J      = require("jupynvim")
local NB     = require("jupynvim.notebook")
local Image  = require("jupynvim.notebook.image")
local Render = require("jupynvim.notebook.render")
J.setup({ log_level = "warn", image_renderer = "placeholder", image_scale = 1 })
vim.notify = function() end
chk("the library loads", require("jupynvim.native").load() == true)
local png = require("png_fixture")
local R = Image._registry
local seed = 0
local function fresh(w, h) seed = seed + 1; return png(w or 40, h or 30, seed) end
local function turn() vim.wait(30, function() return false end, 5) end
local function far() return "far" end

-- every sync_view, whoever asks for it (render.lua and the module itself call it through the module table)
local syncs = 0
local real_sync = Image.sync_view
Image.sync_view = function(...) syncs = syncs + 1; return real_sync(...) end

-- ── O1, O2: the probes of a render ─────────────────────────────────────
do
  turn()
  syncs = 0
  local refreshes, boxes = 0, 0
  for i = 1, 60 do
    local box = Image.request("o1_" .. i, fresh(), { mime = "image/png", view = far,
                                                     refresh = function() refreshes = refreshes + 1 end })
    if box then boxes = boxes + 1 end
  end
  turn(); turn()
  chk("O1 sixty probes in one turn of the loop ask for one sync_view", syncs == 1, syncs .. " sync_view calls")
  chk("O2 each PNG's box comes back from its request", boxes == 60, boxes .. " boxes")
  chk("O2b and none of them draws its cell again", refreshes == 0, refreshes .. " refreshes")
  -- an SVG is read on a worker: its answer comes later, and draws its cell once
  local svg_refreshes = 0
  local svg = io.open("tests/fixtures/images/shapes.svg", "rb"):read("*a")
  local box = Image.request("o2_svg", svg, { mime = "image/svg+xml", view = far,
                                             refresh = function() svg_refreshes = svg_refreshes + 1 end })
  chk("O2c an SVG has no box in its request", box == nil)
  vim.wait(5000, function() return svg_refreshes > 0 end, 10)
  turn()
  chk("O2d its answer from the worker draws its cell once, with its box", svg_refreshes == 1 and Image.box("o2_svg") ~= nil,
      svg_refreshes .. " refreshes")
  for i = 1, 60 do Image.release("o1_" .. i) end
  Image.release("o2_svg")
end

-- ── O3: the group's finder ─────────────────────────────────────────────
do
  local near = { c5 = true }
  local answer = near
  Image.set_view_group("o3", function() return answer end)
  local asked = {}
  local function view_of(i)
    return function()
      asked[i] = (asked[i] or 0) + 1
      if i == 5 then return "visible", 0 end
      return "near", i
    end
  end
  for i = 1, 100 do
    Image.request("o3_" .. i, fresh(), { mime = "image/png", view = view_of(i), group = "o3", cell = "c" .. i })
  end
  turn()
  asked = {}
  real_sync()
  local n, only5 = 0, true
  for i, c in pairs(asked) do n = n + c; if i ~= 5 then only5 = false end end
  chk("O3 one sync_view asks the view of the one image whose cell the finder names", n == 1 and only5, vim.inspect(asked))
  local cls_ok, bad = true, nil
  for i = 1, 100 do
    local img = R.entries["o3_" .. i].img
    local want = i == 5 and "visible" or "far"
    if img.cls ~= want then cls_ok, bad = false, i .. ":" .. tostring(img.cls) end
  end
  chk("O3b that image is in view, the other 99 of its group far", cls_ok, bad)
  -- a finder that cannot tell: every entry of the group is asked
  answer = nil
  asked = {}
  real_sync()
  local m = 0
  for _, c in pairs(asked) do m = m + c end
  chk("O3c a finder that returns nothing has every view asked", m == 100, m .. " views asked")
  chk("O3d and the classes are the views' own", R.entries["o3_7"].img.cls == "near" and R.entries["o3_5"].img.cls == "visible")
  -- an entry of the group with no cell is asked
  answer = near
  Image.request("o3_nocell", fresh(), { mime = "image/png", view = function() asked.nocell = true; return "near", 3 end,
                                         group = "o3" })
  turn()
  asked = {}
  real_sync()
  chk("O3e an entry of the group with no cell is asked", asked.nocell == true and R.entries["o3_nocell"].img.cls == "near")
  for i = 1, 100 do Image.release("o3_" .. i) end
  Image.release("o3_nocell")
  Image.set_view_group("o3", nil)
end

-- ── O4: the distance of an image found far unasked ─────────────────────
do
  Image.set_view_group("o4", function() return {} end)
  local dists = { a = 5, b = 50, c = 500 }
  local asked = 0
  for _, k in ipairs({ "a", "b", "c" }) do
    Image.request("o4_" .. k, fresh(), { mime = "image/png", group = "o4", cell = k,
                                          view = function() asked = asked + 1; return "far", dists[k] end })
  end
  turn()
  local used0 = R.used
  -- three images in the terminal, of 1000 bytes each, unseen since the same moment: room for two
  for _, k in ipairs({ "a", "b", "c" }) do
    local img = R.entries["o4_" .. k].img
    img.state, img.bytes, img.last_near = "up", 1000, 1
  end
  R.used = used0 + 3000
  Image._storage_override = math.ceil((used0 + 2000) / 0.8) + 1
  asked = 0
  real_sync()
  local state = {}
  for _, k in ipairs({ "a", "b", "c" }) do state[k] = R.entries["o4_" .. k].img.state end
  chk("O4 the farthest image goes first, its distance asked for the eviction", state.c == "sized" and state.a == "up"
      and state.b == "up", vim.inspect(state))
  chk("O4b the views were asked for that order only", asked == 3, asked .. " views asked")
  asked = 0
  real_sync()
  chk("O4c a sync_view that evicts nothing asks none of them", asked == 0, asked .. " views asked")
  Image._storage_override = nil
  for _, k in ipairs({ "a", "b", "c" }) do
    local img = R.entries["o4_" .. k].img
    if img.state == "up" then img.state = "sized" end
    Image.release("o4_" .. k)
  end
  R.used = used0
  Image.set_view_group("o4", nil)
end

-- ── O5: a cell's gone outputs ──────────────────────────────────────────
do
  local mine = Image.output_owner(9001, "c7")
  local k1, k2, k3 = Image.output_key(mine, 1), Image.output_key(mine, 2), Image.output_key(mine, 3)
  local other = Image.output_key(Image.output_owner(9001, "c8"), 1)
  local gone = Image.clear_outputs_for_cell(mine, { [k2] = true })
  table.sort(gone)
  local want = { k1, k3 }
  table.sort(want)
  chk("O5 the cell's outputs not kept are cleared and named", vim.deep_equal(gone, want), vim.inspect(gone))
  chk("O5b the kept one and the other cell's stay", Image.is_output_key_live(k2) and Image.is_output_key_live(other)
      and not Image.is_output_key_live(k1) and not Image.is_output_key_live(k3))
  chk("O5c a cell with no outputs clears none", #Image.clear_outputs_for_cell(Image.output_owner(9001, "none"), nil) == 0)
  -- the time of a clear does not grow with the keys of other cells: 200 clears of one cell with 1 key against the
  -- same with 100,000 keys of other cells around (a walk of every key was 100,000 steps for each)
  local function batch()
    local owner = Image.output_owner(9002, "one")
    local key = Image.output_key(owner, 1)
    local keep = { [key] = true }
    local t0 = vim.uv.hrtime()
    for _ = 1, 200 do Image.clear_outputs_for_cell(owner, keep) end
    return (vim.uv.hrtime() - t0) / 1e6
  end
  local function median(f)
    local t = {}
    for i = 1, 5 do t[i] = f() end
    table.sort(t)
    return t[3]
  end
  local alone = median(batch)
  for c = 1, 50000 do
    local o = Image.output_owner(9003, "c" .. c)
    Image.output_key(o, 1); Image.output_key(o, 2)
  end
  local crowded = median(batch)
  T.check(chk, "O5d 200 clears cost the same among 100,000 other keys as alone (within 5 times)",
      crowded <= 5 * alone + 0.5, ("%.3f ms alone, %.3f ms among them"):format(alone, crowded))
  for c = 1, 50000 do Image.clear_outputs_for_cell(Image.output_owner(9003, "c" .. c), nil) end
  Image.clear_outputs_for_cell(mine, nil)
  Image.clear_outputs_for_cell(Image.output_owner(9001, "c8"), nil)
  Image.clear_outputs_for_cell(Image.output_owner(9002, "one"), nil)
end

-- ── O6: a notebook of 160 plots in a window ────────────────────────────
do
  local cells = {}
  for i = 1, 160 do
    cells[i] = { cell_type = "code", id = "p" .. i, metadata = vim.empty_dict(), source = "show(" .. i .. ")",
                 execution_count = i, outputs = { { output_type = "display_data", metadata = vim.empty_dict(),
                   data = { ["image/png"] = vim.base64.encode(fresh(120, 90)), ["text/plain"] = "<Figure>" } } } }
  end
  local path = tmp .. "/plots160.ipynb"
  local f = io.open(path, "w")
  f:write(vim.json.encode({ cells = cells, nbformat = 4, nbformat_minor = 5,
                            metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f:close()
  vim.o.lines, vim.o.columns = 50, 120
  local buf = J.open(path)
  vim.wait(5000, function() return NB.get(buf) ~= nil end, 20)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  Render.refresh_sync(nb, vim.fn.bufwinid(buf))
  turn()
  local keys = {}
  for key, e in pairs(R.entries) do if e.group == "notebook" then keys[#keys + 1] = key end end
  chk("O6 the 160 plots are in the registry, each in the group of the notebooks with its cell", #keys == 160, #keys .. " entries")
  local views = 0
  local real_view = Render.output_view
  Render.output_view = function(...) views = views + 1; return real_view(...) end
  real_sync()
  Render.output_view = real_view
  local near_cells = 0
  for _ in pairs(Render._cells_near()) do near_cells = near_cells + 1 end
  chk("O6b one sync_view asks the views of the cells near the window only", views > 0 and views == near_cells and views < 60,
      views .. " views asked, " .. near_cells .. " cells near")
  -- every image's class is what its own view says (the finder leaves out no image that shows or is near). The open
  -- sends each plot as a stand-in (core/src/notebook/lazy.rs): an image has no picture, and so no class, until the
  -- fetch its view started brings its bytes and the sync_view of their landing ran (image_fetch.lua,
  -- Image._lazy_landed). That is a round trip to the backend and a prepare on a worker, longer than a turn of the
  -- loop on a busy or slow machine, so the classes are read once every image in view has landed; one that never
  -- lands leaves none in view, which fails below.
  local function in_view_landed()
    local n = 0
    for key, e in pairs(R.entries) do
      if e.group == "notebook" and real_view(nb, e.cell, nil, key) == "visible" then
        if not (e.img and e.img.cls) then return false end
        n = n + 1
      end
    end
    return n > 0
  end
  vim.wait(10000, in_view_landed, 10)
  local wrong, visible = {}, 0
  for key, e in pairs(R.entries) do
    if e.group == "notebook" and e.img then
      local own = real_view(nb, e.cell, nil, key)
      if own == "visible" then visible = visible + 1 end
      if e.img.cls ~= own then wrong[#wrong + 1] = key .. ":" .. tostring(e.img.cls) .. "~=" .. tostring(own) end
    end
  end
  chk("O6c every image's class is the one its own view gives", #wrong == 0 and visible > 0, table.concat(wrong, " ") ..
      " (" .. visible .. " in view)")
  -- the same after a scroll to the middle and to the end
  for _, line in ipairs({ math.floor(vim.api.nvim_buf_line_count(buf) / 2), vim.api.nvim_buf_line_count(buf) }) do
    vim.api.nvim_win_set_cursor(0, { line, 0 })
    vim.cmd("normal! zt")
    real_sync()
    local bad = 0
    for key, e in pairs(R.entries) do
      if e.group == "notebook" and e.img and e.img.cls ~= real_view(nb, e.cell, nil, key) then bad = bad + 1 end
    end
    chk("O6d at line " .. line .. " every image's class is its own view's", bad == 0, bad .. " differ")
  end
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  Image.clear_all()
end

vim.fn.delete(tmp, "rf")

T.finish(fails, "ALL IMAGE-OPEN CHECKS PASSED", "IMAGE-OPEN")
