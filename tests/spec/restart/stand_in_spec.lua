-- Image stand-ins after a crash of the backend (F36): an open with stand-ins
-- leaves each image member the editor never fetched as its box and its sum in
-- the editor's model; its bytes are only in the backend that opened it and in
-- the file. Everything that sends the model on (the restore of a session, the
-- editor's own writer when no backend answers) reads such a member back from
-- the file by the same rule: its inline text, else the member at the place
-- its jnv_ref names when its sum is the stand-in's, else the first member of
-- that type in the file with that sum, else it is left out and said once.
--
--   S1 lua/jupynvim/notebook/xxh3.lua's text_sum is the backend's sum
--      (core/src/notebook/lazy.rs text_sum): for every image of
--      tests/fixtures/images and for generated members whose texts are 4095,
--      4096, 4097, 8191, 8192, 8193 and 300000 bytes long (one string, and
--      the same text in lines of 76 and at odd places), and for SVG texts with
--      multibyte UTF-8 (one cut by the 4096 byte edges), each against the sum
--      of the stand-in a real backend's open gives; the eight texts the cargo
--      test text_sum_vectors_shared_with_the_editor pins (lengths 0, 1, 5, 60,
--      116, 117, 5000 and 300000: a text under the smallest image cannot be an
--      image member, so these are its only check); then the module loaded
--      again with `bit` absent (a Neovim built without LuaJIT): the same sums
--   S2 Ipynb.encode on the cargo test's rounds (restore_session_resolves_
--      stand_ins_from_the_file in core/src/rpc/mod.rs) with each file's tree:
--      the text equals the backend's save of the same model (restore_session,
--      then save), and the places left out are the backend's `unresolved`:
--      (a) the file as opened, the small members as inline stand-ins and as
--      the editor holds them; (b) the file saved after a cell was inserted
--      above, nbformat 4.4 with no ids; (c) the 200 KiB PNG's output gone
--      from the file; (d) a cell pasted with a copy of cell 1's outputs
--   S3 the lines of the images left out (lua/jupynvim/backend/recover.lua
--      stand_ins_lost, stand_ins_left_out and the clause of a remote copy)
--      through their forms at 40, 80 and 200 cells
--
-- Requires a built backend (JUPYNVIM_TEST_CORE overrides its path). Runs as
-- a restart spec (H.part(): JNV_RESTART_LIST lists its cases). Exits 0 when
-- every check passes.
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/?.lua;./tests/lib/outputs/?.lua;" .. package.path

local H = require("lib.restart.restart_helpers")
local J = require("jupynvim")
local NB = require("jupynvim.notebook")

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
H.setup_env(dir)

local failures = {}
local function chk(name, ok, detail)
  io.write((ok and "  ok " or "FAIL ") .. name .. (not ok and detail and (" -- " .. detail) or "") .. "\n")
  io.stdout:flush()
  if not ok then failures[#failures + 1] = name end
end

local part = H.part()

local function case(name, fn)
  if not part.takes(name) then return end
  local t0 = vim.uv.hrtime()
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then chk(name .. " completed", false, err) end
  part.timed(name, t0)
end

local client
local opened = {}
local function backend()
  if client then return client end
  J.setup({ core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, log_level = "warn" })
  client = J._ensure_client()
  return client
end

local FIX = "tests/fixtures/images/"
local function rd(path)
  local f = assert(io.open(path, "rb"))
  local d = f:read("*a")
  f:close()
  return d
end
local function write(path, s)
  local f = assert(io.open(path, "wb"))
  f:write(s)
  f:close()
end

-- The text of a member: one string, or a list of strings joined.
local function joined(v)
  if type(v) == "string" then return v end
  if type(v) == "table" then return table.concat(v) end
end

-- Splits s into lines of n characters, each ending with a newline.
local function lines_of(s, n)
  local t = {}
  for i = 1, #s, n do t[#t + 1] = s:sub(i, i + n - 1) .. "\n" end
  return t
end

-- Splits s at odd places (pieces of 1, 7, 13, 19, ... bytes, each moved on
-- to the next character's start, so that a part of UTF-8 text is UTF-8 as a
-- file's list of strings is), keeping every byte: the parts joined are s.
local function odd_parts(s)
  local t, at, w = {}, 1, 1
  while at <= #s do
    local stop = at + w
    while stop <= #s do
      local b = s:byte(stop)
      if b < 0x80 or b >= 0xC0 then break end
      stop = stop + 1
    end
    t[#t + 1] = s:sub(at, stop - 1)
    at = stop
    w = w + 6
  end
  return t
end

local function display(mime, value)
  return { output_type = "display_data", metadata = vim.empty_dict(), data = { [mime] = value, ["text/plain"] = "<img>" } }
end
local function code_cell(id, outputs, i)
  return { cell_type = "code", id = id, metadata = vim.empty_dict(), source = "show(" .. i .. ")",
           execution_count = i, outputs = outputs }
end
local function nb_json(cells, minor)
  return vim.json.encode({
    cells = cells, nbformat = 4, nbformat_minor = minor or 5,
    metadata = { kernelspec = { name = "python3", display_name = "Python 3", language = "python" } },
  })
end

-- A real backend's open with stand-ins of the notebook at path: the snapshot.
local function open_raw(path)
  local cl = backend()
  local err, res = cl:call_sync("open", { path = path, stand_ins = true }, 20000)
  assert(not err, "open: " .. tostring(err))
  opened[#opened + 1] = { sid = res.session_id }
  return res.snapshot, res.session_id
end

local function stand_in_of(v)
  return type(v) == "table" and type(v.jnv_ref) == "table" and v or nil
end

-- ── S1 ───────────────────────────────────────────────────────────────────────

-- The members S1 compares: { name, mime, value in the file }.
local MIME = { png = "image/png", jpg = "image/jpeg", gif = "image/gif", webp = "image/webp", bmp = "image/bmp",
               svg = "image/svg+xml" }
local function s1_members()
  local list = {}
  local names = vim.fn.readdir(FIX)
  table.sort(names)
  for _, name in ipairs(names) do
    local ext = name:match("%.(%w+)$")
    local mime = ext and MIME[ext:lower()]
    if mime then
      local raw = rd(FIX .. name)
      if mime == "image/svg+xml" then
        list[#list + 1] = { name, mime, raw }
      else
        local b = vim.base64.encode(raw)
        list[#list + 1] = { name .. ", one string", mime, b .. "\n" }
        list[#list + 1] = { name .. ", lines of 76", mime, lines_of(b, 76) }
      end
    end
  end
  -- generated members: a PNG with bytes after its end (an image's header is
  -- all a stand-in needs), its base64 text made exactly T bytes long by line
  -- ends at odd places, then the same base64 in lines of 76 and in odd parts
  local head = rd(FIX .. "pal.png")
  for _, T in ipairs({ 4095, 4096, 4097, 8191, 8192, 8193, 300000 }) do
    local L = 4 * math.floor(T / 4)
    local k = T - L
    local n = L / 4 * 3
    local bytes = head .. ("\7"):rep(n - #head)
    local b = vim.base64.encode(bytes)
    assert(#b == L, "base64 of " .. n .. " bytes")
    -- k line ends: one at the end, the others inside
    local text = b
    for i = 1, k - 1 do
      local at = math.floor(L * i / k)
      text = text:sub(1, at) .. "\n" .. text:sub(at + 1)
    end
    if k > 0 then text = text .. "\n" end
    assert(#text == T, "the generated text is " .. #text .. " bytes, not " .. T)
    list[#list + 1] = { ("png text of %d bytes, one string"):format(T), "image/png", text }
    list[#list + 1] = { ("png text of %d bytes in lines of 76"):format(T), "image/png", lines_of(b, 76) }
    list[#list + 1] = { ("png text of %d bytes at odd places"):format(T), "image/png", odd_parts(text) }
  end
  -- SVG texts with multibyte UTF-8: a short one, and one whose 4096 byte
  -- edges fall inside a character of three bytes
  local short = '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><text>héllo 図形 ✓ ñ</text></svg>\n'
  list[#list + 1] = { "svg with multibyte UTF-8", "image/svg+xml", short }
  local pre = '<svg xmlns="http://www.w3.org/2000/svg" width="64" height="32"><text>'
  local body = ("図"):rep(4000)
  local long = pre .. "a" .. body .. "</text></svg>\n"
  list[#list + 1] = { "svg of " .. #long .. " bytes cut inside a character at 4096", "image/svg+xml", long }
  list[#list + 1] = { "the same svg in lines at odd places", "image/svg+xml", odd_parts(long) }
  return list
end

-- The eight texts of the cargo test text_sum_vectors_shared_with_the_editor.
local VECTORS = {
  { "", "c77b3abb6f87acd9" },
  { "a", "65e947d6c54d8d18" },
  { "short", "6ce51fb9f3ecd16b" },
  { ("x"):rep(60), "c485b8c4b8b313a2" },
  { ("y"):rep(116), "7be2590ade21ffa9" },
  { ("z"):rep(117), "f77ea5beb7b5d2cb" },
  { ("q"):rep(5000), "d3e50c8195c83d47" },
  { ("w"):rep(300000), "1890664594820955" },
}

-- xxh3.lua loaded afresh; with `nobit` the module sees no `bit` library.
local function load_xxh3(nobit)
  package.loaded["jupynvim.notebook.xxh3"] = nil
  local saved_loaded, saved_pre = package.loaded.bit, package.preload.bit
  if nobit then
    package.loaded.bit = nil
    package.preload.bit = function() error("no bit library here") end
  end
  local ok, mod = pcall(require, "jupynvim.notebook.xxh3")
  package.loaded["jupynvim.notebook.xxh3"] = nil
  package.loaded.bit, package.preload.bit = saved_loaded, saved_pre
  assert(ok, "xxh3.lua does not load: " .. tostring(mod))
  return mod
end

case("S1 text_sum is the backend's sum of every member", function()
  local members = s1_members()
  local cells = {}
  for i, m in ipairs(members) do cells[i] = code_cell("s" .. i, { display(m[2], m[3]) }, i) end
  local path = dir .. "/s1.ipynb"
  write(path, nb_json(cells))
  local snap = open_raw(path)
  local sums, n_sums = {}, 0
  local missing, plain = {}, {}
  for i, m in ipairs(members) do
    local c = snap.cells and snap.cells[i]
    local v = c and c.outputs and c.outputs[1] and c.outputs[1].data[m[2]]
    local st = stand_in_of(v)
    if st and type(st.sum) == "string" then
      sums[i], n_sums = st.sum, n_sums + 1
    elseif m[2] == "image/svg+xml" and joined(v) == joined(m[3]) then
      -- an SVG whose header gives no size in pixels (width="100%") gets no
      -- stand-in: the open sends it as the file has it, and nothing needs its sum
      plain[#plain + 1] = m[1]
    else
      missing[#missing + 1] = m[1]
    end
  end
  chk("S1 the backend's open gives a stand-in with a sum for every member, or the member itself when its "
    .. "header gives no size", #missing == 0 and n_sums >= #members - 1,
    ("no stand-in: %s; sent as they are: %s"):format(table.concat(missing, ", "), table.concat(plain, ", ")))
  for _, nobit in ipairs({ false, true }) do
    local X = load_xxh3(nobit)
    local how = nobit and " (no bit library)" or ""
    chk("S1 the module runs " .. (nobit and "on arithmetic alone" or "with the bit library"),
      X._has_bit == not nobit, tostring(X._has_bit))
    local bad = {}
    for i, m in ipairs(members) do
      if sums[i] then
        local got = X.text_sum(type(m[3]) == "table" and m[3] or { m[3] })
        if got ~= sums[i] then bad[#bad + 1] = ("%s: %s against the backend's %s"):format(m[1], got, sums[i]) end
      end
    end
    chk(("S1 text_sum equals the backend's sum for the %d members%s"):format(#members, how), #bad == 0,
      table.concat(bad, "; "))
    local vbad = {}
    for _, v in ipairs(VECTORS) do
      local got = X.text_sum({ v[1] })
      if got ~= v[2] then vbad[#vbad + 1] = ("%d bytes: %s, want %s"):format(#v[1], got, v[2]) end
      -- one string and a list of its odd parts give the same sum
      if X.text_sum(odd_parts(v[1])) ~= v[2] then vbad[#vbad + 1] = ("%d bytes in parts"):format(#v[1]) end
    end
    chk("S1 text_sum gives the eight sums the cargo test pins" .. how, #vbad == 0, table.concat(vbad, "; "))
  end
end)

-- ── S2 ───────────────────────────────────────────────────────────────────────

-- A 200 KiB PNG: the bytes of plot.png with bytes after its end.
local function png_200k()
  local head = rd(FIX .. "plot.png")
  local fill = {}
  local x = 12345
  for i = 1, 200 * 1024 - #head do
    x = (x * 1103515245 + 12345) % 2147483648
    fill[i] = string.char(math.floor(x / 65536) % 256)
  end
  return head .. table.concat(fill)
end
local SVG4 = '<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"><rect width="4" height="4" fill="red"/></svg>\n'

-- The file of the cargo test: four code cells holding a 200 KiB PNG, a PNG
-- under 4096 bytes, an SVG and a PNG in list form.
local function f36_cells()
  local members = {
    display("image/png", vim.base64.encode(png_200k()) .. "\n"),
    display("image/png", vim.base64.encode(rd(FIX .. "pal.png"))),
    display("image/svg+xml", SVG4),
    display("image/png", lines_of(vim.base64.encode(rd(FIX .. "plot.png")), 76)),
  }
  local cells = {}
  for i, o in ipairs(members) do cells[i] = code_cell("c" .. i, { o }, i) end
  return cells
end

-- restore_session of a model at `path`, then save: the backend's writer. The
-- answer (with its `unresolved`) and the saved text.
local function backend_save(model, path)
  local params = {
    path = path, nbformat = model.nbformat, nbformat_minor = model.nbformat_minor,
    metadata = model.metadata, cells = model.cells,
    int_patches = require("jupynvim.notebook.ipynb").int_patches(model),
  }
  local err, res = backend():call_sync("restore_session", params, 20000)
  assert(not err, "restore_session: " .. tostring(err))
  opened[#opened + 1] = { sid = res.session_id }
  local serr = backend():call_sync("save", { session_id = res.session_id }, 20000)
  assert(not serr, "save: " .. tostring(serr))
  return res, H.read(path)
end

local function places(list)
  local t = {}
  for _, p in ipairs(list or {}) do t[#t + 1] = ("%s/%s/%s"):format(tostring(p.cell_id), tostring(p.index), tostring(p.mime)) end
  table.sort(t)
  return table.concat(t, " ")
end

case("S2 the editor's writer resolves stand-ins as the backend's restore does", function()
  local Ipynb = require("jupynvim.notebook.ipynb")
  local Image = require("jupynvim.notebook.image")
  local cells = f36_cells()
  local path = dir .. "/s2.ipynb"
  local text = nb_json(cells)
  write(path, text)
  local snap, sid = open_raw(path)
  local buf = vim.api.nvim_create_buf(false, true)
  local nb = NB.create(buf, path, sid, snap)
  local plain = nb:to_model()
  local function lazy_n(m)
    local n = 0
    for _, c in ipairs(m.cells) do
      for _, o in ipairs(c.outputs or {}) do
        for _, v in pairs(o.data or {}) do if stand_in_of(v) then n = n + 1 end end
      end
    end
    return n
  end
  chk("S2 the editor's model holds the two big members as stand-ins, the small ones as values",
    lazy_n(plain) == 2, tostring(lazy_n(plain)))
  -- the small members as the stand-ins the open sent (with inline), in the file's form
  local inline = vim.deepcopy(plain)
  local n_inline = 0
  for i, c in ipairs(nb.cells) do
    for j, o in ipairs(c.outputs or {}) do
      for mime in pairs(o.data or {}) do
        local hint = Image.hint_of(o.data, mime)
        if hint and hint.inline ~= nil then
          inline.cells[i].outputs[j].data[mime] = Image.file_form({ data = { [mime] = hint } }).data[mime]
          n_inline = n_inline + 1
        end
      end
    end
  end
  chk("S2 the open sent the two small members with inline", n_inline == 2, tostring(n_inline))

  -- every image member of a notebook's text, in file order, its parts joined
  local function members(text)
    local ok, doc = pcall(vim.json.decode, text or "")
    if not ok then return { "not JSON" } end
    local t = {}
    for _, c in ipairs(doc.cells or {}) do
      for _, o in ipairs(c.outputs or {}) do
        local mimes = {}
        for m in pairs(type(o.data) == "table" and o.data or {}) do if m:match("^image/") then mimes[#mimes + 1] = m end end
        table.sort(mimes)
        for _, m in ipairs(mimes) do
          local v = o.data[m]
          t[#t + 1] = type(v) == "string" and v or (type(v) == "table" and vim.islist(v) and table.concat(v)) or vim.inspect(v)
        end
      end
    end
    return t
  end
  local function same_list(a, b)
    if #a ~= #b then return false, ("%d members against %d"):format(#b, #a) end
    for i = 1, #a do
      if a[i] ~= b[i] then return false, ("member %d: %s against %s"):format(i, b[i]:sub(1, 40), a[i]:sub(1, 40)) end
    end
    return true
  end

  -- one round: the file at `file_text`, the model `m`; the backend's save of
  -- it to a copy of that file, the editor's writer over the file's tree; the
  -- image members the writer gives must be `want` (the file's when not given)
  local function round(label, file_text, m, want)
    local p = dir .. "/s2-" .. label:gsub("%W", "") .. ".ipynb"
    write(p, file_text)
    local res, saved = backend_save(vim.tbl_extend("force", m, { path = p }), p)
    local lua_text, left = Ipynb.encode(m, Ipynb.read_tree(file_text))
    chk("S2 " .. label .. ": the editor's writer gives the backend's bytes", lua_text == saved,
      lua_text and saved and ("%d against %d bytes"):format(#lua_text, #saved) or "no text")
    chk("S2 " .. label .. ": the places left out are the backend's", places(left) == places(res.unresolved),
      places(left) .. " against " .. places(res.unresolved))
    local ok, why = same_list(want or members(file_text), members(lua_text))
    chk("S2 " .. label .. ": every image member the writer gives is the file's", ok, why)
    return left, res
  end

  -- (a) the file as opened
  local left = round("(a) as opened, small members inline", text, inline)
  chk("S2 (a) nothing is left out", #left == 0)
  left = round("(a) as opened, small members as the editor holds them", text, plain)
  chk("S2 (a) nothing is left out with the small members as values", #left == 0)
  -- (b) a cell inserted above, nbformat 4.4 with no ids
  local moved = vim.deepcopy(cells)
  for _, c in ipairs(moved) do c.id = nil end
  table.insert(moved, 1, { cell_type = "code", metadata = vim.empty_dict(), source = "new", execution_count = vim.NIL, outputs = {} })
  left = round("(b) a cell inserted above, no ids", nb_json(moved, 4), plain)
  chk("S2 (b) every member is found by its sum", #left == 0)
  -- (c) the 200 KiB PNG's output gone from the file
  local gone = vim.deepcopy(cells)
  gone[1].outputs = {}
  left = round("(c) the big PNG gone", nb_json(gone), inline)
  chk("S2 (c) the big PNG's place is left out", places(left) == "c1/1/image/png", places(left))
  -- (d) a pasted copy of cell 1's outputs in a cell of its own
  local pasted = vim.deepcopy(plain)
  local copy = vim.deepcopy(pasted.cells[1])
  copy.id, copy.file_index = "p1", nil
  pasted.cells[#pasted.cells + 1] = copy
  local want_d = members(text)
  table.insert(want_d, want_d[1])
  left = round("(d) a pasted copy of cell 1", text, pasted, want_d)
  chk("S2 (d) the pasted copy is resolved from cell 1's place", #left == 0)
  NB.remove(buf)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- ── S3 ───────────────────────────────────────────────────────────────────────

case("S3 the lines of the images left out fit 40, 80 and 200 cells", function()
  backend()
  local W = vim.api.nvim_strwidth
  local home = vim.env.HOME
  local nb = { path = home .. "/work/plots/nb40.ipynb" }
  local rnb = { path = "/home/u/work/plots/nb40.ipynb", alias = "gpu" }
  local rows = {
    { "stand_ins_lost, 19 images", J._stand_ins_lost_text(nb, 19), {
      [200] = "jupynvim: 19 images of ~/work/plots/nb40.ipynb could not be read back after the crash; " ..
        "the next :w saves the notebook without them",
      [80] = "jupynvim: 19 images lost in the crash; :w saves without them",
      [40] = "jupynvim: 19 images lost in the crash",
    } },
    { "stand_ins_lost, one image", J._stand_ins_lost_text(nb, 1), {
      [200] = "jupynvim: 1 image of ~/work/plots/nb40.ipynb could not be read back after the crash; " ..
        "the next :w saves the notebook without it",
      [80] = "jupynvim: 1 image could not be read back after the crash; :w saves without it",
      [40] = "jupynvim: 1 image lost in the crash",
    } },
    { "stand_ins_left_out, 19 images", J._stand_ins_left_out_text(nb, 19), {
      [200] = "jupynvim: 19 images of ~/work/plots/nb40.ipynb were not in the file any more and are left out of the save",
      [80] = "jupynvim: 19 images were not in the file any more and are left out of the save",
      [40] = "jupynvim: 19 images left out of the save",
    } },
    { "stand_ins_left_out, one remote image", J._stand_ins_left_out_text(rnb, 1), {
      [200] = "jupynvim: 1 image of gpu:/home/u/work/plots/nb40.ipynb was not in the file any more and is left out of the save",
      [80] = "jupynvim: 1 image was not in the file any more and is left out of the save",
      [40] = "jupynvim: 1 image left out of the save",
    } },
  }
  for _, r in ipairs(rows) do
    local name, whole, want = r[1], r[2], r[3]
    local forms = J._forms_of(whole)
    chk("S3 " .. name .. ": the line has its forms", type(forms) == "table" and forms[1] == whole, vim.inspect(forms))
    for _, room in ipairs({ 200, 80, 40 }) do
      local got = forms and J._fit_forms(forms, room)
      chk(("S3 %s at %d cells: %s"):format(name, room, tostring(want[room])), got == want[room] and W(got) <= room,
        tostring(got))
    end
  end
  -- the copy of a remote notebook that left images out: the clause after the
  -- copy's line, the count after each shorter form's way back
  vim.env.XDG_STATE_HOME = dir .. "/state"
  local copy_line = J._notice_text.remote_copy:format("gpu", "COPY", "gpu", "gpu")
  local whole = copy_line .. "; 3 images never shown are left out of the copy and stay in gpu:/home/u/nb.ipynb"
  local forms = J._own_forms.remote_copy("gpu", nil, "~/c", whole, 3)
  chk("S3 a remote copy that left images out: the whole line names them and where they stay", forms[1] == whole)
  local at80 = J._fit_forms(forms, 80)
  chk("S3 a remote copy at 80 cells keeps the way back and the count",
    at80 == "jupynvim: gpu down, copy saved, 3 images left out; :JupynvimRecover, :w", at80)
  local at120 = J._fit_forms(forms, 120)
  chk("S3 a remote copy at 120 cells names the copy's path, the way back and the count",
    at120 == "jupynvim: gpu down, a copy was saved to ~/c; :JupynvimRecover, then :w; 3 images left out", at120)
  local at68 = J._fit_forms(forms, 68)
  chk("S3 a remote copy at 68 cells (an 80 column screen's message area) keeps the count",
    at68 == "jupynvim: gpu down, copy without 3 images; :JupynvimRecover, :w", at68)
  local at40 = J._fit_forms(forms, 40)
  chk("S3 a remote copy at 40 cells fits", W(at40) <= 40, at40)
  chk("S3 the copy forms keep the alias for the line of several copies", forms.copy and forms.copy.alias == "gpu")
end)

-- The end: close what the cases opened, stop the backend this spec started,
-- remove its directory.
for _, o in ipairs(opened) do
  if o.sid and client then pcall(function() client:call_sync("close", { session_id = o.sid }, 5000) end) end
end
if client then pcall(function() client:stop() end) end
vim.fn.delete(dir, "rf")
part.report(chk)

if #failures > 0 then
  io.write(#failures .. " STAND-IN CHECKS FAILED\n")
  vim.cmd("cquit 1")
else
  io.write("ALL STAND-IN CHECKS PASSED\n")
  vim.cmd("qa!")
end
