-- The notebook model the editor keeps for a restore, and the Lua writer for
-- .ipynb files. Checks that the model keeps what the backend needs (M1), that
-- the backend's save of a restored model and the Lua writer give the same
-- bytes (M2 to M5), that the run stamps match the backend's (M6), that fresh
-- ids are written as the backend writes them (M7), that an atomic write keeps
-- the file's mode and leaves nothing behind (M8), and the time budgets (M9).
-- M10 holds 15,000 numbers that serde_json's float writer must print exactly
-- as the Lua writer does; M11 holds the numbers vim.mpack.encode writes wrong,
-- which int_patches must put back on the way to the backend. M12 to M14 are
-- the file's own form: a restore and the Lua writer keep the key order,
-- 1.0 against 1 and the image line breaks of every value the editor did not
-- change (M12), the Lua reader of the file agrees with serde_json on what it
-- reads and on the bytes it writes (M13), and a 5 MB notebook costs little
-- (M14). M15 to M17 are notebooks without cell ids, the pairing of cells with
-- the file's, lists where the format has objects and a pipe at the notebook's
-- path; M18 keeps the file's form in the cells nobody touched after inserts,
-- deletes and moves (each cell carries the place it had in the file, M1b).
-- M19 joins image data that is a list of strings into the file's text and leaves any
-- other value as it is; M20 makes fresh ids without touching Lua's global
-- random generator; M21 writes over a pipe in a folder that cannot be written
-- to without waiting for a reader. M22: a stream's text the editor joined for
-- its store leaves it in the file's list, and one that grew by pieces as one
-- string.
-- Requires a built backend (JUPYNVIM_TEST_CORE overrides its path) and a
-- python with ipykernel for M6. Exits 0 when every check passes.
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/?.lua;./tests/lib/outputs/?.lua;" .. package.path

local H = require("lib.restart.restart_helpers")
local J = require("jupynvim")
local NB = require("jupynvim.notebook")

local function ipynb() return require("jupynvim.notebook.ipynb") end

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
H.setup_env(dir)

local EMPTY_MT = getmetatable(vim.empty_dict())
local failures = {}
local function chk(name, ok, detail)
  io.write((ok and "  ok " or "FAIL ") .. name .. (not ok and detail and (" -- " .. detail) or "") .. "\n")
  if not ok then failures[#failures + 1] = name end
end

-- The first line where two texts differ, for a failing byte comparison.
local function first_diff(a, b)
  if a == nil or b == nil then return "a file is missing" end
  local la, lb = vim.split(a, "\n", { plain = true }), vim.split(b, "\n", { plain = true })
  for i = 1, math.max(#la, #lb) do
    if la[i] ~= lb[i] then
      return ("line %d: [%s] vs [%s]"):format(i, tostring(la[i]):sub(1, 120), tostring(lb[i]):sub(1, 120))
    end
  end
  return "same lines, different ending"
end

-- the spec's time and the load it ran at, said at its end (H.part)
local part = H.part()

local function case(name, fn)
  if not part.takes(name) then return end
  local t0 = vim.uv.hrtime()
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then chk(name .. " completed", false, err) end
  part.timed(name, t0)
end

local function ms_since(t0) return (vim.uv.hrtime() - t0) / 1e6 end

local ok_setup, setup_err = pcall(function()
  J.setup({ core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, log_level = "warn" })
end)
chk("setup", ok_setup, tostring(setup_err))
local client = ok_setup and J._ensure_client() or nil
chk("backend client", client ~= nil)

-- Everything a case opens, closed and removed at the end.
local opened = {}

-- Opens a file as the editor does (open, NB.create, populate the buffer).
local function open_path(path)
  local err, res = client:call_sync("open", { path = path }, 5000)
  assert(not err, "open: " .. tostring(err))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.create(buf, path, res.session_id, res.snapshot)
  J._populate_buffer(nb)
  opened[#opened + 1] = { buf = buf, sid = res.session_id }
  return nb, res.session_id, res.snapshot
end

-- restore_session of a model at `path`, then save: the backend's own writer.
-- The params are the editor's: int_patches goes with them (the numbers the
-- editor's msgpack encoder writes wrong), unless opts.no_patches is set.
local function restore_and_save(model, path, opts)
  local patches = nil
  if not (opts and opts.no_patches) and ipynb().int_patches then
    patches = ipynb().int_patches(model)
  end
  local params = {
    path = path, nbformat = model.nbformat, nbformat_minor = model.nbformat_minor,
    metadata = model.metadata, cells = model.cells, int_patches = patches,
  }
  local err, res = client:call_sync("restore_session", params, 10000)
  assert(not err, "restore_session: " .. tostring(err))
  opened[#opened + 1] = { sid = res.session_id }
  local serr = client:call_sync("save", { session_id = res.session_id }, 10000)
  assert(not serr, "save: " .. tostring(serr))
  return res
end

local function json_file(path)
  return vim.json.decode(H.read(path))
end

local function cell_by_id(list, id)
  for _, c in ipairs(list) do
    if c.id == id then return c end
  end
end

-- M1: the model keeps the snapshot's metadata, cell metadata and extra
-- fields, and to_model hands the markdown source back with its data URI.
case("M1", function()
  local path = dir .. "/m1.ipynb"
  local model = H.fixture(path)
  local nb, _, snap = open_path(path)
  chk("M1 nbformat_minor kept (4)", nb.nbformat_minor == 4, tostring(nb.nbformat_minor))
  chk("M1 nbformat kept (4)", nb.nbformat == 4, tostring(nb.nbformat))
  -- The backend moves the file's widget state into its store at open (the
  -- fixture's block is empty) and the `widgets` object goes with it.
  local file_md = vim.deepcopy(model.metadata)
  file_md.widgets = nil
  chk("M1 notebook metadata deep-equals the snapshot's", vim.deep_equal(nb.metadata, snap.metadata))
  chk("M1 notebook metadata deep-equals the file's without its widget state (custom)",
    vim.deep_equal(nb.metadata, file_md))
  chk("M1 the snapshot carries no widget model", #(snap.widgets or {}) == 0, vim.inspect(snap.widgets))
  local md = nb.cells[1]
  chk("M1 markdown extra.attachments kept",
    md.extra ~= nil and md.extra.attachments ~= nil and md.extra.attachments["a.png"]["image/png"] == H.PNG4)
  chk("M1 markdown metadata.tags kept", md.metadata ~= nil and md.metadata.tags ~= nil and md.metadata.tags[1] == "intro")
  local m = nb:to_model()
  local md_model = cell_by_id(m.cells, "md")
  chk("M1 to_model gives the markdown source with its data URI back exactly",
    md_model ~= nil and md_model.source == model.cells[1].source,
    md_model and md_model.source:sub(1, 120) or "no md cell")
end)

-- M1b: to_model tells each cell's place in the file it was read from
-- (file_index, 0-based). The cell tables travel through inserts, deletes and
-- moves with it; a cell the editor makes has none.
case("M1b", function()
  local path = dir .. "/m1b.ipynb"
  H.fixture(path)
  local nb = open_path(path)
  local ids = {}
  for i, c in ipairs(nb.cells) do ids[i] = c.id end
  local all = #ids > 3
  for i, c in ipairs(nb:to_model().cells) do all = all and c.file_index == i - 1 end
  chk("M1b to_model gives every cell read from the file its place in it", all)
  -- the editor's ops: delete the first cell, insert one at the top, move the
  -- third cell to the end (the tables move, as init.lua moves them)
  table.remove(nb.cells, 1)
  table.insert(nb.cells, 1, { id = "mine", cell_type = "code", source = "", outputs = {} })
  table.insert(nb.cells, table.remove(nb.cells, 3))
  local at = {}
  for _, c in ipairs(nb:to_model().cells) do at[c.id] = c.file_index end
  chk("M1b a cell the editor made has no file_index", nb.cells[1].id == "mine" and at.mine == nil)
  chk("M1b a deleted cell takes its file_index with it", at[ids[1]] == nil)
  chk("M1b a cell the editor moved keeps its file_index", at[ids[3]] == 2 and nb.cells[#nb.cells].id == ids[3])
  chk("M1b a cell that stayed keeps its file_index", at[ids[2]] == 1 and at[ids[4]] == 3)
end)

-- M2: the file the editor saves, the file a restore and save writes, and the
-- Lua writer's bytes for the same model are all equal.
case("M2", function()
  local R, A, B = dir .. "/m2_R.ipynb", dir .. "/m2_A.ipynb", dir .. "/m2_B.ipynb"
  H.fixture(R)
  local nb = open_path(R)
  J._save(nb)
  local r_bytes = H.read(R)
  restore_and_save(nb:to_model(), A)
  local a_bytes = H.read(A)
  local wok, werr = ipynb().write_file(B, (ipynb().encode(nb:to_model())))
  chk("M2 Lua writer wrote B", wok == true, tostring(werr))
  local b_bytes = H.read(B)
  chk("M2 editor save (R) equals restore + save (A)", r_bytes == a_bytes and r_bytes ~= nil,
    r_bytes ~= a_bytes and first_diff(r_bytes, a_bytes) or nil)
  chk("M2 Lua writer (B) equals the backend's (A)", b_bytes == a_bytes and b_bytes ~= nil,
    b_bytes ~= a_bytes and first_diff(a_bytes, b_bytes) or nil)
end)

-- M3: strings with every escape class, and numbers in every layout (plain,
-- exponent, integral, 64-bit edge, exact powers of two, exact decimal ties,
-- negative zero, and the values vim.mpack.encode writes wrong), in notebook,
-- cell and output metadata.
case("M3", function()
  local S = 'q" bs\\ tab\t cr\r ctl\1 del\127 sl/ e\u{e9} emo\u{1F642}'
  local NUMS = { 0.5, 2.25, -7, 1e-7, 1e-5, 0.0001, 123.456, 1e15 + 0.5, 1e16, 1e20, 1.5e300, -0.5, 2 ^ 53, 2 ^ 63,
    2 ^ -25, 11192044228609.0625, 92365573009982.625, 2 ^ -1007, 2 ^ -1017, -1 / math.huge,
    2 ^ 64, -(2 ^ 63) - 2048, 5e-324 }
  local model = {
    nbformat = 4, nbformat_minor = 4,
    metadata = { s = S, n = NUMS, nested = { k = { S, 1 } } },
    cells = {
      {
        id = "m3", cell_type = "code", source = S .. "\nx = 1", execution_count = 7,
        metadata = { s = S, n = NUMS },
        outputs = {
          { output_type = "execute_result", execution_count = 7, data = { ["text/plain"] = S }, metadata = { n = NUMS } },
        },
      },
      { id = "m3m", cell_type = "markdown", source = S, metadata = { s = S } },
    },
  }
  local A, B = dir .. "/m3_A.ipynb", dir .. "/m3_B.ipynb"
  restore_and_save(model, A)
  local wok, werr = ipynb().write_file(B, (ipynb().encode(model)))
  chk("M3 Lua writer wrote B", wok == true, tostring(werr))
  local a_bytes, b_bytes = H.read(A), H.read(B)
  chk("M3 backend (A) equals Lua writer (B) for escapes and numbers", a_bytes == b_bytes and a_bytes ~= nil,
    a_bytes ~= b_bytes and first_diff(a_bytes, b_bytes) or nil)
end)

-- M4: empty objects save as {} (a plain empty table is an empty array in
-- Lua, so the known object fields must turn it into an object).
case("M4", function()
  local model = {
    nbformat = 4, nbformat_minor = 4, metadata = {},
    cells = {
      {
        id = "m4", cell_type = "code", source = "1 + 1", execution_count = 1, metadata = {},
        outputs = { { output_type = "display_data", data = {}, metadata = {} } },
      },
    },
  }
  local A, B = dir .. "/m4_A.ipynb", dir .. "/m4_B.ipynb"
  restore_and_save(model, A)
  local wok, werr = ipynb().write_file(B, (ipynb().encode(model)))
  chk("M4 Lua writer wrote B", wok == true, tostring(werr))
  local a_bytes, b_bytes = H.read(A), H.read(B)
  chk("M4 backend (A) equals Lua writer (B)", a_bytes == b_bytes and a_bytes ~= nil,
    a_bytes ~= b_bytes and first_diff(a_bytes, b_bytes) or nil)
  for _, label in ipairs({ "A", "B" }) do
    local text = label == "A" and a_bytes or b_bytes
    local decoded = text and vim.json.decode(text)
    local cell = decoded and decoded.cells[1]
    local out = cell and cell.outputs[1]
    chk("M4 " .. label .. " empty cell metadata is an object",
      cell ~= nil and getmetatable(cell.metadata) == EMPTY_MT)
    chk("M4 " .. label .. " empty output metadata and data are objects",
      out ~= nil and getmetatable(out.metadata) == EMPTY_MT and getmetatable(out.data) == EMPTY_MT)
    chk("M4 " .. label .. " empty notebook metadata is an object",
      decoded ~= nil and getmetatable(decoded.metadata) == EMPTY_MT)
  end
end)

-- M5b: an update_display_data event with no metadata field (a backend that
-- leaves it out) keeps the output's metadata an object, as the file form has it.
case("M5b", function()
  local path = dir .. "/m5b.ipynb"
  H.fixture(path)
  local nb = open_path(path)
  nb:apply_cell_event("c2", {
    kind = "display_data", data = { ["text/plain"] = "one" }, metadata = { a = 1 },
    transient = { display_id = "d5b" },
  })
  nb:apply_cell_event("c2", { kind = "update_display_data", display_id = "d5b", data = { ["text/plain"] = "two" } })
  local out = nb:get_cell("c2").outputs[1]
  chk("M5b the output is replaced", out ~= nil and out.data["text/plain"] == "two")
  chk("M5b its metadata is an empty object", out ~= nil and out.metadata ~= nil and vim.json.encode(out.metadata) == "{}",
    vim.inspect(out and out.metadata))
end)

-- M5: an output updated through update_display_data carries _rev in memory,
-- and neither the model, the backend's file nor the Lua writer keeps it, nor
-- the transient display id.
case("M5", function()
  local path = dir .. "/m5.ipynb"
  H.fixture(path)
  local nb = open_path(path)
  nb:apply_cell_event("c2", {
    kind = "display_data", data = { ["text/plain"] = "one" }, metadata = {},
    transient = { display_id = "d1" },
  })
  nb:apply_cell_event("c2", {
    kind = "update_display_data", display_id = "d1", data = { ["text/plain"] = "two" }, metadata = {},
  })
  local c2 = nb:get_cell("c2")
  local out = c2.outputs[1]
  chk("M5 update_display_data replaced the output", out ~= nil and out.data["text/plain"] == "two")
  chk("M5 the in-memory output carries _rev", out ~= nil and out._rev == 1, tostring(out and out._rev))
  local m = nb:to_model()
  local mc2 = cell_by_id(m.cells, "c2")
  chk("M5 to_model has no _rev", mc2 ~= nil and mc2.outputs[1] ~= nil and mc2.outputs[1]._rev == nil)
  local A, B = dir .. "/m5_A.ipynb", dir .. "/m5_B.ipynb"
  restore_and_save(m, A)
  local wok, werr = ipynb().write_file(B, (ipynb().encode(m)))
  chk("M5 Lua writer wrote B", wok == true, tostring(werr))
  local a_bytes, b_bytes = H.read(A), H.read(B)
  chk("M5 backend (A) equals Lua writer (B)", a_bytes == b_bytes and a_bytes ~= nil,
    a_bytes ~= b_bytes and first_diff(a_bytes, b_bytes) or nil)
  chk("M5 the backend's file has no _rev and no transient",
    a_bytes ~= nil and not a_bytes:find("_rev", 1, true) and not a_bytes:find("transient", 1, true))
  chk("M5 the Lua writer's file has no _rev and no transient",
    b_bytes ~= nil and not b_bytes:find("_rev", 1, true) and not b_bytes:find("transient", 1, true))
  chk("M5 the file shows the updated output", a_bytes ~= nil and a_bytes:find('"two"', 1, true) ~= nil)
end)

-- M6: a run's execution stamps in the Lua model are the backend's, the same
-- two keys with the same strings.
case("M6", function()
  local path = dir .. "/m6.ipynb"
  H.fixture(path)
  local nb, sid = open_path(path)
  local serr = client:call_sync("start_kernel", { session_id = sid, python_path = H.kernel_python() }, 20000)
  chk("M6 kernel started", serr == nil, tostring(serr))
  local ran = H.run(J, nb.buf, 2, 20000)
  chk("M6 the cell ran to idle", ran)
  local err, snap = client:call_sync("snapshot", { session_id = sid }, 5000)
  assert(not err, "snapshot: " .. tostring(err))
  local backend_cell = cell_by_id(snap.cells, "c1")
  local backend_ex = backend_cell and backend_cell.metadata.execution
  local lua_ex = nb:get_cell("c1").metadata.execution
  chk("M6 both stamps present in the backend's cell",
    backend_ex ~= nil and backend_ex["iopub.execute_input"] ~= nil and backend_ex["shell.execute_reply"] ~= nil)
  chk("M6 Lua cell execution stamps equal the backend's",
    vim.deep_equal(lua_ex, backend_ex),
    ("lua=%s backend=%s"):format(vim.inspect(lua_ex), vim.inspect(backend_ex)))
end)

-- M7: empty, new_ and repeated ids get fresh 8-hex ids, all distinct, and
-- the writer writes them.
case("M7", function()
  local path = dir .. "/m7.ipynb"
  H.fixture(path)
  local nb = open_path(path)
  nb.cells[1].id = ""
  nb.cells[2].id = "new_9"
  nb.cells[4].id = nb.cells[3].id
  ipynb().assign_fresh_ids(nb)
  local ids = {}
  for _, c in ipairs(nb.cells) do ids[#ids + 1] = c.id end
  local seen, distinct = {}, true
  for _, id in ipairs(ids) do
    if seen[id] then distinct = false end
    seen[id] = true
  end
  chk("M7 the empty id got an 8-hex id", ids[1]:match("^%x%x%x%x%x%x%x%x$") ~= nil, tostring(ids[1]))
  chk("M7 the new_ id got an 8-hex id", ids[2]:match("^%x%x%x%x%x%x%x%x$") ~= nil, tostring(ids[2]))
  chk("M7 the first of the repeated ids kept its id", ids[3] == "c2", tostring(ids[3]))
  chk("M7 the repeated id got an 8-hex id", ids[4]:match("^%x%x%x%x%x%x%x%x$") ~= nil, tostring(ids[4]))
  chk("M7 every id is distinct", distinct, table.concat(ids, ","))
  local B = dir .. "/m7_B.ipynb"
  local wok, werr = ipynb().write_file(B, (ipynb().encode(nb:to_model())))
  chk("M7 Lua writer wrote B", wok == true, tostring(werr))
  local decoded = json_file(B)
  local written = {}
  for i, c in ipairs(decoded.cells) do written[i] = c.id end
  chk("M7 the writer writes the fresh ids", vim.deep_equal(written, ids), table.concat(written, ","))
end)

-- M8: the atomic write keeps an existing file's mode, leaves no temp file
-- behind, and a missing directory is nil plus an error, not a throw.
case("M8", function()
  local sub = dir .. "/m8"
  vim.fn.mkdir(sub, "p")
  local target = sub .. "/nb.ipynb"
  local f = assert(io.open(target, "w"))
  f:write("old")
  f:close()
  assert(vim.uv.fs_chmod(target, 384))
  local ok, err = ipynb().write_file(target, "new text\n")
  chk("M8 write_file returns true", ok == true, tostring(err))
  local st = vim.uv.fs_stat(target)
  chk("M8 keeps the file mode 0600", st ~= nil and st.mode % 512 == 384, st and tostring(st.mode % 512) or "no stat")
  chk("M8 the content is replaced", H.read(target) == "new text\n")
  local names = vim.fn.readdir(sub)
  chk("M8 no temp file is left in the directory", #names == 1 and names[1] == "nb.ipynb", table.concat(names, ","))
  local pok, pres, perr = pcall(ipynb().write_file, sub .. "/missing/x.ipynb", "x")
  chk("M8 a missing directory gives nil and an error, without a throw",
    pok and pres == nil and type(perr) == "string", tostring(perr))
end)

-- M9: budgets. A 4 MB PNG output in a cell, the model as the editor sends it.
-- Printed against P4 and P5 of the plan; asserted at the generous limits.
case("M9", function()
  local path = dir .. "/m9.ipynb"
  H.fixture(path)
  local nb = open_path(path)
  local big = H.png_b64(1155, 1155, 2)
  local c2 = nb:get_cell("c2")
  c2.outputs = { { output_type = "display_data", data = { ["image/png"] = big, ["text/plain"] = "big" }, metadata = vim.empty_dict() } }
  local t0 = vim.uv.hrtime()
  local model = nb:to_model()
  local patches = ipynb().int_patches and ipynb().int_patches(model) or nil
  local payload = vim.mpack.encode(model)
  local t_p4 = ms_since(t0)
  io.write(("P4 to_model + int_patches + mpack.encode of a %.1f MB model: %.1f ms (plan budget 30 ms, asserted 200 ms)\n"):format(#payload / 1e6, t_p4))
  chk("M9 to_model + int_patches + mpack.encode under 200 ms", t_p4 < 200, ("%.1f ms"):format(t_p4))

  local A = dir .. "/m9_A.ipynb"
  local params = {
    path = A, nbformat = model.nbformat, nbformat_minor = model.nbformat_minor,
    metadata = model.metadata, cells = model.cells, int_patches = patches,
  }
  t0 = vim.uv.hrtime()
  local rerr, rres = client:call_sync("restore_session", params, 20000)
  local t_rt = ms_since(t0)
  if rres then opened[#opened + 1] = { sid = rres.session_id } end
  io.write(("P4 restore_session round trip: %.1f ms (asserted 3000 ms)\n"):format(t_rt))
  chk("M9 restore_session accepted the model", rerr == nil, tostring(rerr))
  chk("M9 restore_session round trip under 3000 ms", t_rt < 3000, ("%.1f ms"):format(t_rt))

  local B = dir .. "/m9_B.ipynb"
  t0 = vim.uv.hrtime()
  local wok, werr = ipynb().write_file(B, (ipynb().encode(model)))
  local t_p5 = ms_since(t0)
  io.write(("P5 encode + write_file of the same model: %.1f ms (plan budget 300 ms, asserted 2000 ms)\n"):format(t_p5))
  chk("M9 Lua writer wrote B", wok == true, tostring(werr))
  chk("M9 encode + write_file under 2000 ms", t_p5 < 2000, ("%.1f ms"):format(t_p5))

  -- P4b: int_patches over a model of 100,000 full precision floats (none to
  -- patch, so nil), and over one of 10,000 integers the encoder writes wrong
  -- (every one is patched). The count is printed, not checked: it measures
  -- Neovim's encoder, not this code.
  local sines = {}
  for i = 1, 100000 do sines[i] = math.sin(i) end
  local function one_output_model(values)
    return {
      nbformat = 4, nbformat_minor = 4, metadata = vim.empty_dict(),
      cells = {
        {
          id = "p4b", cell_type = "code", source = "", execution_count = vim.NIL, metadata = vim.empty_dict(),
          outputs = { { output_type = "execute_result", execution_count = 1,
            data = { ["application/json"] = values }, metadata = vim.empty_dict() } },
        },
      },
    }
  end
  local floats_model = one_output_model({ y = sines })
  t0 = vim.uv.hrtime()
  local none = ipynb().int_patches and ipynb().int_patches(floats_model) or nil
  local t_p4b_floats = ms_since(t0)
  io.write(("P4b int_patches over 100,000 floats: %.1f ms (plan budget 5 ms, asserted 200 ms)\n"):format(t_p4b_floats))
  chk("M9 int_patches over 100,000 floats under 200 ms, and none", t_p4b_floats < 200 and none == nil,
    ("%.1f ms, patches %s"):format(t_p4b_floats, tostring(none and #none)))

  local wrong = {}
  for i = 0, 9999 do wrong[i + 1] = -4294967296 - 2 * i - 1 end
  local wrong_model = one_output_model({ z = wrong })
  t0 = vim.uv.hrtime()
  local patched = ipynb().int_patches and ipynb().int_patches(wrong_model) or nil
  local t_p4b_ints = ms_since(t0)
  io.write(("P4b int_patches over 10,000 integers below -2^32: %.1f ms, %d patches (plan budget 50 ms, asserted 500 ms)\n")
    :format(t_p4b_ints, patched and #patched or 0))
  chk("M9 int_patches over 10,000 wrong integers under 500 ms", t_p4b_ints < 500, ("%.1f ms"):format(t_p4b_ints))

  -- P5b: the Lua writer on the 100,000 floats.
  t0 = vim.uv.hrtime()
  local floats_text = ipynb().encode(floats_model)
  local t_p5b = ms_since(t0)
  io.write(("P5b Lua encode of 100,000 floats (%.1f MB): %.1f ms (plan budget 600 ms, asserted 3000 ms)\n")
    :format(#floats_text / 1e6, t_p5b))
  chk("M9 Lua encode of 100,000 floats under 3000 ms", t_p5b < 3000, ("%.1f ms"):format(t_p5b))
end)

-- The shortest digits serde_json's float writer (zmij) prints, checked
-- number by number. Every power of two and its next double up, exact decimal
-- ties, pseudo-random doubles over the whole exponent range, and named edges,
-- each with both signs. MINSTD keeps every step exact in doubles.
local function m10_numbers()
  local t = {}
  local function add(x) t[#t + 1] = x; t[#t + 1] = -x end
  for k = -1074, 1023 do
    add(math.ldexp(1, k))
    if k >= -1022 then add(math.ldexp(1 + 2 ^ -52, k)) end
  end
  local state = 20261025
  local function draw()
    state = (state * 16807) % 2147483647
    return state
  end
  for k = 2, 25 do
    local lim = math.min(2 ^ 53, math.floor(1e18 / 5 ^ k))
    for _ = 1, 60 do
      local n = ((draw() % 2 ^ 22) * 2 ^ 31 + draw()) % lim
      n = n - n % 2 + 1
      if n >= lim then n = n - 2 end
      if n >= 1 then add(n / 2 ^ k) end
    end
  end
  for _ = 1, 2000 do
    local m = 2 ^ 52 + (draw() % 2 ^ 21) * 2 ^ 31 + draw()
    local e = draw() % 2046 - 1126
    add(math.ldexp(m, e))
  end
  for _, x in ipairs({ 2 ^ -25, 11192044228609.0625, 92365573009982.625, 0.1, 1 / 3, 5e-324,
    1.7976931348623157e308, 2.2250738585072014e-308, 1e21, 1e22, 1e23, 9.999999999999999e15,
    -129, -32769, 2 ^ 64 }) do
    add(x)
  end
  return t
end

-- M10: the backend's file and the Lua writer's file agree on every line of
-- a model holding every number of m10_numbers (serde_json's float text).
case("M10", function()
  local NUMS10 = m10_numbers()
  local model = {
    nbformat = 4, nbformat_minor = 4, metadata = vim.empty_dict(),
    cells = {
      { id = "m10", cell_type = "code", source = "x", execution_count = vim.NIL,
        metadata = { nums = NUMS10 }, outputs = {} },
    },
  }
  local A, B = dir .. "/m10_A.ipynb", dir .. "/m10_B.ipynb"
  restore_and_save(model, A)
  local t0 = vim.uv.hrtime()
  local text = ipynb().encode(model)
  io.write(("M10 Lua encode of %d numbers: %.1f ms (information only)\n"):format(#NUMS10, ms_since(t0)))
  local wok, werr = ipynb().write_file(B, text)
  chk("M10 Lua writer wrote B", wok == true, tostring(werr))
  local al = vim.split(H.read(A) or "", "\n", { plain = true })
  local bl = vim.split(H.read(B) or "", "\n", { plain = true })
  local differ, shown = 0, {}
  for i = 1, math.max(#al, #bl) do
    if al[i] ~= bl[i] then
      differ = differ + 1
      if #shown < 5 then
        shown[#shown + 1] = ("[%s] vs [%s]"):format(tostring(al[i]), tostring(bl[i]))
      end
    end
  end
  chk(("M10 the backend (A) and the Lua writer (B) write all %d numbers alike"):format(#NUMS10),
    differ == 0 and #al > 1, ("%d lines differ: %s"):format(differ, table.concat(shown, "; ")))
end)

-- M11: the numbers vim.mpack.encode writes as other numbers survive a restore.
-- The rule of section 3.5 is written out here as well, so the spec can check
-- that int_patches names exactly the wrong encodings.
local TWO63, TWO64 = 2 ^ 63, 2 ^ 64

-- A number's encoding is wrong when it does not decode to the number, or when
-- it is outside the 64-bit integer range and is not sent as a float.
local function mpack_wrong(x)
  local e = vim.mpack.encode(x)
  if vim.mpack.decode(e) ~= x then return true end
  if x < -TWO63 or x >= TWO64 then
    local b = e:byte(1)
    return b ~= 0xcb and b ~= 0xca
  end
  return false
end

-- Every number of the model the rule names, with its path (0-based list
-- steps, as int_patches gives them), walked the way int_patches walks.
local function expected_wrong(model)
  local found, path = {}, {}
  local function walk(v)
    if type(v) == "number" then
      if v == math.floor(v) and (v < -32 or v >= TWO64) and mpack_wrong(v) then
        local copy = {}
        for i, s in ipairs(path) do copy[i] = s end
        found[#found + 1] = { path = copy, value = v }
      end
      return
    end
    if type(v) ~= "table" then return end
    local list = vim.islist(v)
    for k, x in pairs(v) do
      path[#path + 1] = list and (k - 1) or k
      walk(x)
      path[#path] = nil
    end
  end
  path = { "metadata" }
  walk(model.metadata)
  path = { "cells" }
  walk(model.cells)
  return found
end

-- The value at a patch path of the Lua model (integer steps are 0-based).
local function value_at(model, p)
  local v = model
  for _, s in ipairs(p) do
    if type(v) ~= "table" then return nil end
    if type(s) == "number" then v = v[s + 1] else v = v[s] end
  end
  return v
end

local function path_key(p)
  local parts = {}
  for i, s in ipairs(p) do parts[i] = tostring(s) end
  return table.concat(parts, "/")
end

case("M11", function()
  local V = { -129, -32769, -4294967297, -4503599627370497, -(2 ^ 63), -(2 ^ 63) - 2048, 2 ^ 64,
    2 ^ 32 + 1, 2 ^ 53 + 2, 2 ^ 63, 2 ^ 64 - 2048, -33, -(2 ^ 31) - 1 }
  local model = {
    nbformat = 4, nbformat_minor = 4,
    metadata = { ints = V, nested = { deep = { v = -4294967297 } } },
    cells = {
      {
        id = "m11", cell_type = "code", source = "x", execution_count = 1,
        metadata = { v = -129 },
        outputs = { { output_type = "execute_result", execution_count = 1,
          data = { ["application/json"] = { list = V } }, metadata = { w = -32769 } } },
      },
      { id = "m11m", cell_type = "markdown", source = "m", metadata = vim.empty_dict(),
        extra = { jnv_extra = { v = -4294967297 } } },
    },
  }

  -- (1) int_patches names exactly the wrong encodings, each with its value.
  local patches = (ipynb().int_patches and ipynb().int_patches(model)) or {}
  local expected = expected_wrong(model)
  local want, got = {}, {}
  for _, e in ipairs(expected) do want[path_key(e.path)] = true end
  local values_ok = true
  for _, p in ipairs(patches) do
    got[path_key(p[1])] = true
    local v = value_at(model, p[1])
    if type(v) ~= "number" or tonumber(p[2]) ~= v then values_ok = false end
  end
  local same_paths = vim.deep_equal(want, got)
  -- The counts are printed, not required to be positive: a Neovim whose
  -- encoder is fixed finds nothing to patch, and then both lists are empty.
  io.write(("M11 wrong encodings on this Neovim: %d (int_patches sent %d)\n"):format(#expected, #patches))
  chk(("M11 int_patches names exactly the numbers the encoder gets wrong (%d)"):format(#expected),
    #patches == #expected and same_paths,
    ("int_patches %d, expected %d, same paths %s"):format(#patches, #expected, tostring(same_paths)))
  chk("M11 every patch's text is the model's value at its path", values_ok)

  -- (2) the backend's file and the Lua writer's file are the same bytes.
  local A, B = dir .. "/m11_A.ipynb", dir .. "/m11_B.ipynb"
  restore_and_save(model, A)
  local wok, werr = ipynb().write_file(B, (ipynb().encode(model)))
  chk("M11 Lua writer wrote B", wok == true, tostring(werr))
  local a_bytes, b_bytes = H.read(A), H.read(B)
  chk("M11 the backend (A) equals the Lua writer (B)", a_bytes == b_bytes and a_bytes ~= nil,
    a_bytes ~= b_bytes and first_diff(a_bytes, b_bytes) or nil)

  -- (3) the saved file holds every value exactly, and none of the wrong ones.
  local lines = {}
  for line in (a_bytes or ""):gmatch("[^\n]+") do
    lines[(vim.trim(line):gsub(",$", ""))] = true
  end
  local must = { "-4294967297", "-4503599627370497", "-9223372036854775808", "-129", "-32769",
    "1.8446744073709552e+19", "-9.223372036854778e+18", "4294967297", "9007199254740994",
    "9223372036854775808", "18446744073709549568", "-33", "-2147483649" }
  local missing = {}
  for _, t in ipairs(must) do
    if not lines[t] then missing[#missing + 1] = t end
  end
  chk("M11 the saved file holds every value exactly", #missing == 0, "missing: " .. table.concat(missing, ", "))
  local must_not = { "18446744073709551615", "-1", "-2048", "127", "32767" }
  local present = {}
  for _, t in ipairs(must_not) do
    if lines[t] then present[#present + 1] = t end
  end
  chk("M11 no value came out as its wrong encoding", #present == 0, "present: " .. table.concat(present, ", "))

  -- Information only: the same restore without int_patches, on this Neovim.
  local A2 = dir .. "/m11_A2.ipynb"
  restore_and_save(model, A2, { no_patches = true })
  local al = vim.split(H.read(A2) or "", "\n", { plain = true })
  local bl = vim.split(b_bytes or "", "\n", { plain = true })
  local k = 0
  for i = 1, math.max(#al, #bl) do
    if al[i] ~= bl[i] then k = k + 1 end
  end
  io.write(("M11 without int_patches the backend got %d lines wrong on this Neovim (information only)\n"):format(k))
end)

-- ---------- the file's own form ----------

-- The backend's form of the forms fixture, written by the editor's save: a
-- copy of the fixture at `name` opened in the editor and saved. Returns the
-- notebook, its path and the bytes.
local function forms_saved(name)
  local P = dir .. "/" .. name .. ".ipynb"
  H.copy_file(H.forms_path(), P)
  local nb = open_path(P)
  J._save(nb)
  return nb, P, H.read(P)
end

-- A backend of its own, spoken to on its pipes without decoding its replies:
-- the editor's msgpack decoder cannot read a reply that holds more than a few
-- dozen nested levels (the snapshot of a notebook with deeply nested
-- metadata), and these cases need the backend to open such a file. A call
-- returns true when the reply carries no error, and the session id when the
-- reply has one. env adds to the environment (JUPYNVIM_LOG and
-- JUPYNVIM_LOG_DIR give it a log of its own).
local function raw_backend(env)
  local core = vim.env.JUPYNVIM_TEST_CORE
    or (vim.fn.fnamemodify(H.forms_path(), ":h:h:h:h") .. "/core/target/release/jupynvim-core")
  local buf, replies, sessions, nextid = "", {}, {}, 0
  local obj = vim.system({ core }, {
    stdin = true,
    env = env,
    stdout = function(_, data)
      if not data then return end
      buf = buf .. data
      while #buf >= 4 do
        local n = ((buf:byte(1) * 256 + buf:byte(2)) * 256 + buf:byte(3)) * 256 + buf:byte(4)
        if #buf < 4 + n then break end
        local payload = buf:sub(5, 4 + n)
        buf = buf:sub(5 + n)
        -- [1, msgid, error, result]: a response with a small id and a nil error
        if payload:byte(1) == 0x94 and payload:byte(2) == 1 then
          local id = payload:byte(3)
          -- the result starts {"session_id": <str8 of 36 characters>, ...}
          local a, b = payload:find("session_id\217\36", 1, true)
          sessions[id] = a and payload:sub(b + 1, b + 36) or nil
          replies[id] = payload:byte(4) == 0xc0 and "ok" or "error"
        end
      end
    end,
  })
  local raw = {}
  function raw.call(method, params, timeout_ms)
    nextid = nextid % 100 + 1
    local id = nextid
    replies[id], sessions[id] = nil, nil
    local payload = vim.mpack.encode({ 0, id, method, { params } })
    local n = #payload
    obj:write(string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
      .. payload)
    vim.wait(timeout_ms or 15000, function() return replies[id] ~= nil end, 5)
    return replies[id] == "ok", sessions[id]
  end
  function raw.stop()
    obj:kill(15)
    obj:wait(3000)
  end
  return raw
end

-- The bytes the backend (raw) writes with save_as for a file holding `text`,
-- or nil when it cannot open it.
local function backend_bytes(raw, name, text)
  local path = dir .. "/" .. name .. ".ipynb"
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
  local ok, sid = raw.call("open", { path = path })
  if not ok then return nil, "open failed" end
  local out = dir .. "/" .. name .. "_out.ipynb"
  if not raw.call("save_as", { session_id = sid, path = out }) then return nil, "save_as failed" end
  return H.read(out)
end

-- R with `"<key>": <value_text>` as the first member of the notebook metadata.
local function with_member(R, key, value_text)
  local a, b = R:find('\n  "metadata": {\n', 1, true)
  assert(a, "no notebook metadata in R")
  return R:sub(1, b) .. '    "' .. key .. '": ' .. value_text .. ",\n" .. R:sub(b + 1)
end

-- M12: a restore at the file's own path and the Lua writer with the file's
-- tree give the file's own form for what did not change. The editor's save is
-- R, the backend's form of the fixture (keys out of sorted order, 2.0, a png
-- ending in a newline, a jpeg in two pieces, empty arrays and objects).
case("M12", function()
  local nb, P, R = forms_saved("m12_P")
  chk("M12 the editor's save keeps the fixture's forms (2.0, png newline, jpeg list)",
    R ~= nil and R:find('"w": 2.0', 1, true) ~= nil and R:find('"image/jpeg": [', 1, true) ~= nil
      and R:find('"tiny": 1e-7', 1, true) ~= nil,
    tostring(R and R:sub(1, 200)))
  -- (ii) a restore at the file's own path writes the file's bytes.
  restore_and_save(nb:to_model(), P)
  local after = H.read(P)
  chk("M12 (ii) a restore at the notebook's own path saves R", after == R, first_diff(R, after))

  -- (v) the editor's own write from its copy (:w with no backend) reads the
  -- file it replaces; a file that is missing or not JSON gives the canonical
  -- layout, with no error.
  local function put(text)
    local f = assert(io.open(P, "wb"))
    f:write(text)
    f:close()
  end
  local notes, restore_notify = H.capture_notify()
  put(R)
  local wrote = J._save_from_model(nb)
  chk("M12 (v) _save_from_model keeps the file's form for the unchanged notebook", wrote == true and H.read(P) == R,
    first_diff(R, H.read(P)))
  local canonical = ipynb().encode(nb:to_model())
  put('{"cells": [')
  wrote = J._save_from_model(nb)
  chk("M12 (v) over a file that is not JSON it writes the canonical layout", wrote == true and H.read(P) == canonical,
    first_diff(canonical, H.read(P)))
  vim.fn.delete(P)
  wrote = J._save_from_model(nb)
  chk("M12 (v) with no file it writes the canonical layout", wrote == true and H.read(P) == canonical,
    first_diff(canonical, H.read(P)))
  restore_notify()
  chk("M12 (v) none of these said anything", #notes == 0, vim.inspect(notes))

  -- (iv) the writer's image types are the raster types of the editor's one list, Image.MIMES: the five of
  -- core/src/notebook/fileform.rs (lazy::RASTER_MIMES), SVG (text) not among them
  local listed = require("jupynvim.notebook.image").MIMES
  local seen, n = {}, 0
  for _, mime in ipairs(listed or {}) do
    if mime ~= "image/svg+xml" then seen[mime] = true; n = n + 1 end
  end
  local count = 0
  for mime in pairs(ipynb().B64_IMAGE or {}) do
    count = count + 1
    if not seen[mime] then seen = nil; break end
  end
  chk("M12 (iv) ipynb.B64_IMAGE has exactly the raster types of Image.MIMES (png, jpeg, gif, webp, bmp)",
    seen ~= nil and count == n and n == 5 and seen["image/webp"] and seen["image/bmp"]
      and ipynb().B64_IMAGE["image/svg+xml"] == nil)

  chk("M12 read_tree and _emit_tree exist", type(ipynb().read_tree) == "function" and type(ipynb()._emit_tree) == "function")
  if type(ipynb().read_tree) ~= "function" then return end

  -- (i) the Lua writer with the file's tree writes the file.
  local tree, terr = ipynb().read_tree(R)
  chk("M12 read_tree reads R", tree ~= nil, tostring(terr))
  local same = ipynb().encode(nb:to_model(), tree)
  chk("M12 (i) the Lua writer with the tree of R equals R", same == R, first_diff(R, same))
  chk("M12 (i) _emit_tree of the tree of R equals R", ipynb()._emit_tree(tree) == R, first_diff(R, ipynb()._emit_tree(tree)))
  chk("M12 (i) without the tree the Lua writer sorts the keys and writes 1 for 1.0",
    ipynb().encode(nb:to_model()) ~= R and not ipynb().encode(nb:to_model()):find('"w": 2.0', 1, true))

  -- (iii) three changes: only those values change, the backend and the Lua
  -- writer agree.
  local model = vim.deepcopy(nb:to_model())
  for _, c in ipairs(model.cells) do
    if c.id == "f1" then
      c.outputs = { { output_type = "stream", name = "stdout", text = "new\n" } }
      c.metadata.execution = { ["iopub.execute_input"] = "2026-02-02T00:00:00.000Z" }
    elseif c.id == "f5" then
      c.source = "y = 3"
    end
  end
  local P2 = dir .. "/m12_P2.ipynb"
  local f2 = assert(io.open(P2, "wb"))
  f2:write(R)
  f2:close()
  restore_and_save(model, P2)
  local a_bytes = H.read(P2)
  local b_bytes = ipynb().encode(model, ipynb().read_tree(R))
  chk("M12 (iii) the restore changed the file", a_bytes ~= R and a_bytes ~= nil)
  chk("M12 (iii) the Lua writer with the tree equals the backend after the changes", a_bytes == b_bytes,
    first_diff(a_bytes, b_bytes))
  local doc = json_file(P2)
  local f1 = cell_by_id(doc.cells, "f1")
  chk("M12 (iii) the new values are there", f1.outputs[1].text == "new\n" and f1.metadata.execution ~= nil
    and cell_by_id(doc.cells, "f5").source[1] == "y = 3")
  -- everything else is R's bytes: the cells that did not change and the
  -- notebook metadata (the cells are the blocks at four spaces of indent).
  local function cell_blocks(text)
    local by_id = {}
    for blk in text:gmatch("\n    {\n.-\n    }") do
      by_id[blk:match('\n      "id": "([^"]*)"')] = blk
    end
    return by_id
  end
  local ra, rb = cell_blocks(R), cell_blocks(a_bytes)
  for _, id in ipairs({ "f2", "f3", "m1", "f4" }) do
    chk("M12 (iii) cell " .. id .. " is R's bytes", ra[id] ~= nil and ra[id] == rb[id], first_diff(ra[id], rb[id]))
  end
  chk("M12 (iii) cell f1 and cell f5 are the changed ones", ra.f1 ~= rb.f1 and ra.f5 ~= rb.f5)
  local meta_pat = '\n  "metadata": {.-\n  },\n  "nbformat"'
  chk("M12 (iii) the notebook metadata is R's bytes", R:match(meta_pat) ~= nil and R:match(meta_pat) == a_bytes:match(meta_pat))

end)

-- M13: the Lua reader of a file agrees with serde_json: the bytes it writes
-- for a tricky file are the backend's, and on every malformed text the reader
-- fails exactly when the backend's open fails.
case("M13", function()
  local _, _, R = forms_saved("m13_P")
  if type(ipynb().read_tree) ~= "function" then
    chk("M13 read_tree exists", false)
    return
  end
  local raw = raw_backend()
  local value = [[{"s": "\u00e9\ud83d\ude00\/\b\f\n\r\t\"\\\u001f\u0000\u007f", "dup": 1, "dup": 2, "n": [0, -0, -0.0, 1.0, 1e2, 1E-7, 0.1, 123456789012345678901, -9223372036854775808, -9223372036854775809, 18446744073709551615, 18446744073709551616, 2.5e-324, 1.7976931348623157e308, 1e-400, 0.30000000000000004, 123456789.123456789, 1e22, 1e23, 5e-324, -1.5E+3, 0e0, -0e5], "deep": ]]
    .. ("["):rep(120) .. ("]"):rep(120) .. "}"
  local text = with_member(R, "tricky", value)
  local qb, qerr = backend_bytes(raw, "m13_tricky", text)
  chk("M13 the backend opens the tricky file", qb ~= nil, tostring(qerr))
  local tree, terr = ipynb().read_tree(text)
  chk("M13 read_tree reads the tricky file", tree ~= nil, tostring(terr))
  if qb and tree then
    local mine = ipynb()._emit_tree(tree)
    chk("M13 _emit_tree of the tricky tree equals the backend's save_as", mine == qb, first_diff(qb, mine))
    chk("M13 the repeated key keeps its first place and the last value",
      mine:find('"dup": 2', 1, true) ~= nil and mine:find('"dup": 1', 1, true) == nil)
  end

  -- 600 number tokens of every length and shape (a fixed pseudo-random
  -- list): serde_json does not round a decimal exactly, and the reader has to
  -- print the number the backend holds for each token.
  do
    local seed = 20261101
    local function rnd(n)
      seed = (seed * 1103515245 + 12345) % 2147483648
      return seed % n
    end
    local function digits(n, first_nonzero)
      local t = {}
      for i = 1, n do t[i] = tostring(rnd(10)) end
      if first_nonzero and t[1] == "0" then t[1] = tostring(1 + rnd(9)) end
      return table.concat(t)
    end
    local tokens = {}
    for i = 1, 600 do
      local kind = i % 6
      local sign = rnd(4) == 0 and "-" or ""
      local tok
      if kind == 0 then
        tok = sign .. digits(1 + rnd(25), true)
      elseif kind == 1 then
        tok = sign .. digits(1 + rnd(6), true) .. "." .. digits(1 + rnd(25))
      elseif kind == 2 then
        tok = sign .. "0." .. ("0"):rep(rnd(8)) .. digits(1 + rnd(22))
      elseif kind == 3 then
        tok = sign .. digits(1 + rnd(20), true) .. "e" .. (rnd(2) == 0 and "-" or "+") .. rnd(300)
          .. ""
      elseif kind == 4 then
        tok = sign .. digits(1, true) .. "." .. digits(1 + rnd(19)) .. "E-" .. rnd(340)
      else
        tok = sign .. digits(1 + rnd(3), true) .. "." .. digits(1 + rnd(20)) .. "e" .. rnd(280)
      end
      tokens[#tokens + 1] = tok
    end
    local ftext = with_member(R, "fuzz", "[" .. table.concat(tokens, ", ") .. "]")
    local fb, ferr = backend_bytes(raw, "m13_fuzz", ftext)
    chk("M13 the backend opens the 600 number tokens", fb ~= nil, tostring(ferr))
    local ftree, fterr = ipynb().read_tree(ftext)
    chk("M13 read_tree reads the 600 number tokens", ftree ~= nil, tostring(fterr))
    if fb and ftree then
      local mine = ipynb()._emit_tree(ftree)
      chk("M13 the 600 number tokens print as the backend prints them", mine == fb, first_diff(fb, mine))
    end
  end

  -- Agreement on texts: nil exactly when the backend's open fails; equal
  -- bytes when both read it.
  local function agree(label, full)
    local tr = ipynb().read_tree(full)
    local bb, berr = backend_bytes(raw, "m13_a", full)
    local ok = (tr == nil) == (bb == nil)
    local detail = ("reader %s, backend %s (%s)"):format(tr and "reads" or "fails", bb and "reads" or "fails",
      tostring(berr):sub(1, 80))
    if ok and tr and bb then
      local mine = ipynb()._emit_tree(tr)
      ok = mine == bb
      detail = first_diff(bb, mine)
    end
    chk("M13 agreement: " .. label, ok, detail)
    return tr ~= nil
  end
  local members = {
    { "an unterminated string", '"abc' },
    { "a lone high surrogate escape", '"\\ud800"' },
    { "a lone low surrogate escape", '"\\udc00"' },
    { "a high surrogate and another escape", '"\\ud800\\u0041"' },
    { "a high surrogate and a high surrogate", '"\\ud800\\ud800"' },
    { "a raw 0x01 inside a string", '"a\1b"' },
    { "a raw newline inside a string", '"a\nb"' },
    { "1e400", "1e400" },
    { "-1e400", "-1e400" },
    { "a trailing comma in an array", "[1, 2,]" },
    { "a trailing comma in an object", '{"a": 1,}' },
    { "a byte 0xff inside a string", '"a\255b"' },
    { "an overlong utf-8 sequence", '"a\192\128b"' },
    { "a utf-8 encoded surrogate", '"a\237\160\128b"' },
    { "a code point above U+10FFFF", '"a\244\144\128\128b"' },
    { "a truncated utf-8 sequence", '"a\226\130"' },
    { "01", "01" },
    { "-01", "-01" },
    { "1.", "1." },
    { ".5", ".5" },
    { "-", "-" },
    { "+1", "+1" },
    { "1e", "1e" },
    { "1e+", "1e+" },
    { "0x10", "0x10" },
    { "NaN", "NaN" },
    { "a bad escape", '"\\x41"' },
    { "a short \\u escape", '"\\u12"' },
    { "single quotes", "'a'" },
    { "an unquoted key", "{a: 1}" },
    { "a comment", "[1, /* c */ 2]" },
    { "tru", "tru" },
    { "nul", "nul" },
    { "a valid surrogate pair", '"\\ud83d\\ude00"' },
    { "a valid escape of every kind", '"\\"\\\\\\/\\b\\f\\n\\r\\t\\u0041"' },
    { "4-byte utf-8", '"\240\159\153\130"' },
    { "a DEL byte", '"a\127b"' },
    { "an escaped NUL", '"\\u0000"' },
    { "1e-400", "1e-400" },
    { "-0", "-0" },
    { "a big exponent", "1e308" },
    { "an exponent past i32", "1e99999999999" },
    { "a negative exponent past i32", "1e-99999999999" },
    { "zero with a big exponent", "0e99999999999" },
    { "17 digit floats", "[0.12345678901234567, 0.30000000000000004, 1.2345678901234567e-10]" },
    { "long integers", "[1234567890123456789, 12345678901234567890, 123456789012345678901234567890]" },
    { "whitespace everywhere", ' [ 1 ,\t2 ,\r\n 3 ] ' },
    { "a vertical tab as whitespace", "[1,\v2]" },
    { "an empty key", '{"": 1}' },
    { "a key repeated three times", '{"a": 1, "b": 2, "a": 3, "a": 4}' },
  }
  for _, m in ipairs(members) do
    agree(m[1], with_member(R, "x", m[2]))
  end
  agree("a byte order mark before the object", "\239\187\191" .. R)
  agree("trailing text after the object", R .. "x")
  agree("nothing after the object but whitespace", R .. " \n\t\r\n")
  agree("an object of an unclosed notebook", R:sub(1, #R - 3))

  -- Nesting: find the backend's limit, then the reader at it and one deeper.
  local function nested(n) return with_member(R, "deep", ("["):rep(n) .. ("]"):rep(n)) end
  local lo, hi = 1, 400
  local bb = backend_bytes(raw, "m13_n", nested(lo))
  chk("M13 the backend reads a nesting of 1", bb ~= nil)
  while lo + 1 < hi do
    local mid = math.floor((lo + hi) / 2)
    if backend_bytes(raw, "m13_n", nested(mid)) then lo = mid else hi = mid end
  end
  io.write(("M13 the backend's nesting limit: %d nested arrays inside the notebook metadata\n"):format(lo))
  chk("M13 the backend has a nesting limit of a sane size", lo > 50 and lo < 300, tostring(lo))
  for _, n in ipairs({ lo - 1, lo, lo + 1, lo + 2 }) do
    agree(("a nesting of %d arrays (the backend's limit is %d)"):format(n, lo), nested(n))
  end
  -- objects nest the same way
  local function nested_objects(n)
    return with_member(R, "deep", ('{"a": '):rep(n) .. "1" .. ("}"):rep(n))
  end
  agree(("a nesting of %d objects"):format(lo), nested_objects(lo))
  agree(("a nesting of %d objects"):format(lo + 1), nested_objects(lo + 1))
  raw.stop()
end)

-- M14: the 5 MB notebook of P4c and P5c. The file holds a 4 MB png that ends
-- in a newline and 2,000 stream outputs whose keys are not sorted.
case("M14", function()
  if type(ipynb().read_tree) ~= "function" then
    chk("M14 read_tree exists", false)
    return
  end
  local png = ("iVBORw0K"):rep(4 * 1024 * 1024 / 8)
  local parts = {
    '{\n "cells": [\n  {\n   "cell_type": "code",\n   "execution_count": 1,\n   "id": "big",\n',
    '   "metadata": {"tags": [], "scrolled": true},\n   "outputs": [\n',
    '    {"output_type": "display_data", "data": {"text/plain": ["<Figure>"], "image/png": "' .. png
      .. '\\n"}, "metadata": {"needs_background": "light"}}',
  }
  for i = 1, 2000 do
    parts[#parts + 1] = (',\n    {"output_type": "stream", "name": "stdout", "text": ["line %d %s\\n"]}')
      :format(i, ("x"):rep(300))
  end
  parts[#parts + 1] = '\n   ],\n   "source": ["plot()"]\n  }\n ],\n'
    .. ' "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}},\n'
    .. ' "nbformat": 4,\n "nbformat_minor": 5\n}\n'
  local P5 = dir .. "/m14_P5.ipynb"
  local f = assert(io.open(P5, "wb"))
  f:write(table.concat(parts))
  f:close()
  local size = vim.uv.fs_stat(P5).size
  chk("M14 the file is about 5 MB", size > 4.8e6 and size < 5.8e6, tostring(size))

  -- The editor's copy, as the editor builds it from the backend's snapshot.
  local err, res = client:call_sync("open", { path = P5 }, 20000)
  assert(not err, "open: " .. tostring(err))
  opened[#opened + 1] = { sid = res.session_id }
  local buf = vim.api.nvim_create_buf(false, true)
  opened[#opened + 1] = { buf = buf }
  local nb = NB.create(buf, P5, res.session_id, res.snapshot)
  local model = nb:to_model()

  local t0 = vim.uv.hrtime()
  local tree = ipynb().read_tree(H.read(P5))
  local text = ipynb().encode(model, tree)
  local t_p5c = ms_since(t0)
  io.write(("P5c read the file, read_tree and encode(model, tree) of a %.1f MB notebook: %.1f ms (plan target 600 ms, asserted 3000 ms)\n")
    :format(size / 1e6, t_p5c))
  chk("M14 read_tree reads the 5 MB file", tree ~= nil)
  chk("M14 read_tree + encode of the 5 MB notebook under 3000 ms", t_p5c < 3000, ("%.1f ms"):format(t_p5c))
  chk("M14 the encoded text holds the png newline and the stream key order",
    text:find(png .. "\\n\"", 1, true) ~= nil and text:find('"output_type": "stream",\n          "name": "stdout"', 1, true) ~= nil)

  -- The backend's side: the restore of the same model at the file's path, on
  -- a backend that logs at info into a folder of its own.
  local log_dir = dir .. "/m14log"
  vim.fn.mkdir(log_dir, "p")
  local raw = raw_backend({ JUPYNVIM_LOG = "info", JUPYNVIM_LOG_DIR = log_dir })
  local patches = ipynb().int_patches(model)
  local rok = raw.call("restore_session", {
    path = P5, nbformat = model.nbformat, nbformat_minor = model.nbformat_minor,
    metadata = model.metadata, cells = model.cells, int_patches = patches,
  }, 30000)
  chk("M14 the backend restored the 5 MB model", rok)
  local log = H.read(log_dir .. "/core.log") or ""
  local last
  for line in log:gmatch("[^\n]*m14_P5%.ipynb: %d+ cells in [^\n]*") do last = line end
  local ms = last and tonumber(last:match("file form: kept for %d+ cells in ([%d%.]+) ms"))
  io.write(("P4c the backend's file form step of the 5 MB restore: %s ms (plan target 60 ms, asserted 1000 ms)\n")
    :format(tostring(ms)))
  chk("M14 the restore's log line gives the file form time and 1 cell kept", ms ~= nil, tostring(last))
  chk("M14 the file form step of the restore under 1000 ms", ms ~= nil and ms < 1000, tostring(ms))
  raw.stop()
end)

-- ---------- cells without ids, the pairing, lists where objects belong, pipes ----------

-- The cell blocks of a notebook the backend or the Lua writer wrote (a cell
-- is the block at four spaces of indent), by the id each one carries.
local function written_cells(text)
  local by_id = {}
  for blk in text:gmatch("\n    {\n.-\n    }") do
    local id = blk:match('\n      "id": "([^"]*)"')
    if id then by_id[id] = blk end
  end
  return by_id
end

-- M15: a file whose cells have no ids (nbformat 4.0 to 4.4: an older Jupyter or
-- Colab notebook) pairs its cells by the place each had in the file. The Lua
-- writer must not fail over it, and writes what the backend's save and restore
-- write.
case("M15", function()
  local NI = dir .. "/m15_noids.ipynb"
  H.copy_forms_noids(NI)
  local ni_text = H.read(NI)
  chk("M15 the file has no cell ids", ni_text ~= nil and not ni_text:find('"id"', 1, true))
  -- R: the backend's open and save of it (it gives the cells ids at the open)
  local P = dir .. "/m15_P.ipynb"
  H.copy_file(NI, P)
  local nb = open_path(P)
  J._save(nb)
  local R = H.read(P)
  chk("M15 the backend's save keeps the file's forms", R ~= nil and R:find('"w": 2.0', 1, true) ~= nil
    and R:find('"image/jpeg": [', 1, true) ~= nil)
  local model = nb:to_model()
  if type(ipynb().read_tree) ~= "function" then
    chk("M15 read_tree exists", false)
    return
  end
  local tree, terr = ipynb().read_tree(ni_text)
  chk("M15 read_tree reads the file", tree ~= nil, tostring(terr))

  -- the Lua writer over the file without ids
  local ok, lua_bytes = pcall(ipynb().encode, model, tree)
  chk("M15 the Lua writer does not fail over a file without ids", ok, tostring(lua_bytes))
  chk("M15 the Lua writer over the file without ids equals R", ok and lua_bytes == R, ok and first_diff(R, lua_bytes) or nil)

  -- the backend's restore at a copy of the file without ids
  local P2 = dir .. "/m15_P2.ipynb"
  H.copy_file(NI, P2)
  restore_and_save(model, P2)
  local restored = H.read(P2)
  chk("M15 a restore at the file without ids equals R", restored == R, first_diff(R, restored))
  chk("M15 the Lua writer equals the backend's restore over the file without ids", ok and lua_bytes == restored,
    ok and first_diff(restored, lua_bytes) or nil)

  -- :w from the editor's copy over the file without ids
  local notes, restore_notify = H.capture_notify()
  H.copy_file(NI, P)
  local wrote = J._save_from_model(nb)
  restore_notify()
  chk("M15 _save_from_model writes over a file without ids", wrote == true, vim.inspect(notes))
  chk("M15 _save_from_model keeps the file's forms over a file without ids", H.read(P) == R, first_diff(R, H.read(P)))
  chk("M15 _save_from_model said nothing", #notes == 0, vim.inspect(notes))
end)

-- M15b: the pairing of the Lua writer is the backend's: by id (an id the file
-- holds once), else by the place the editor says the cell had in the file
-- (file_index) and, for a model that carries none, by position when the file's
-- cell has no id; never a cell another cell has the id of, each file cell
-- once. An id or a file_index names the cell whatever its type is now (a type
-- change keeps the cell's metadata and extra fields); only the position rule
-- needs equal cell types. Every case is written by both writers and compared,
-- and the cell whose metadata keeps the file's key order says which pair was
-- made.
case("M15b", function()
  if type(ipynb().read_tree) ~= "function" then
    chk("M15b read_tree exists", false)
    return
  end
  local VAL = { x = 1, y = 2, p = 1, q = 2 }
  local function meta(order)
    -- the editor's metadata (sorted keys) and the file's text of it in `order`
    local m, parts = {}, {}
    for k in order:gmatch(".") do
      m[k] = VAL[k]
      parts[#parts + 1] = ('"%s": %d'):format(k, VAL[k])
    end
    return m, "{" .. table.concat(parts, ", ") .. "}"
  end
  local function code(id, keys)
    return { id = id, cell_type = "code", source = id, metadata = (meta(keys)), outputs = {} }
  end
  local function fcode(id, order)
    local _, text = meta(order)
    local idpart = id and ('"id": "' .. id .. '", ') or ""
    return '{"cell_type": "code", ' .. idpart .. '"metadata": ' .. text .. ', "outputs": [], "source": []}'
  end
  -- the order of the metadata keys written for cell `id`, as a string of letters
  local function order_of(text, id)
    local blk = written_cells(text)[id]
    if not blk then return nil end
    local md = blk:match('"metadata": {(.-)\n      }')
    if not md then return nil end
    local keys = {}
    for k in md:gmatch('"(%a)": %d') do keys[#keys + 1] = k end
    return table.concat(keys)
  end
  local n = 0
  local function pair_case(label, cells, file_cells, want, masked)
    n = n + 1
    local model = {
      nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = cells,
    }
    local text = '{"cells": [' .. table.concat(file_cells, ", ") .. '], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}'
    local P = dir .. "/m15b_" .. n .. ".ipynb"
    local f = assert(io.open(P, "wb"))
    f:write(text)
    f:close()
    restore_and_save(model, P)
    local backend = H.read(P)
    local tree = ipynb().read_tree(text)
    local ok, lua_bytes = pcall(ipynb().encode, model, tree)
    chk("M15b " .. label .. ": the Lua writer does not fail", ok, tostring(lua_bytes))
    -- masked: the ids the two writers made up for a cell the model lacks differ
    local function m(t) return masked and (t:gsub('"id": "[^"]*"', '"id": "X"')) or t end
    chk("M15b " .. label .. ": the Lua writer equals the backend's restore", ok and m(lua_bytes) == m(backend),
      ok and first_diff(m(backend), m(lua_bytes)) or nil)
    for id, order in pairs(want) do
      chk(("M15b %s: cell %s has its metadata keys in the order %s"):format(label, id, order),
        order_of(backend, id) == order, tostring(order_of(backend, id)))
    end
  end

  -- ids, with the file listing its cells in another order
  pair_case("by id", { code("a", "pq"), code("b", "xy") }, { fcode("b", "yx"), fcode("a", "qp") },
    { a = "qp", b = "yx" })
  -- file cells without ids pair by position; a file cell with another id and
  -- a value that is not a cell do not
  pair_case("by position", { code("n1", "xy"), code("n2", "xy"), code("n3", "xy") },
    { fcode(nil, "yx"), fcode("other", "yx"), '"not a cell"' }, { n1 = "yx", n2 = "xy", n3 = "xy" })
  -- a file cell whose id another restored cell has is never taken by position
  pair_case("an id that is taken", { code("zz", "xy"), code("a", "xy") }, { fcode("a", "yx"), fcode("q", "yx") },
    { zz = "xy", a = "yx" })
  -- an id pairs across cell types (the user changed the type); a file cell
  -- without cell_type is code
  local function md_cell(id, file_index)
    return { id = id, cell_type = "markdown", source = "t", metadata = (meta("xy")), file_index = file_index }
  end
  local function fcode_untyped(id, order)
    local idpart = id and ('"id": "' .. id .. '", ') or ""
    return '{' .. idpart .. '"metadata": ' .. select(2, meta(order)) .. ', "outputs": [], "source": []}'
  end
  pair_case("an id pairs across cell types", { md_cell("a"), code("b", "xy") },
    { fcode("a", "yx"), fcode_untyped("b", "yx") }, { a = "yx", b = "yx" })
  -- the position rule needs equal cell types; a file cell without cell_type is code there too
  pair_case("the position rule keeps equal cell types", { md_cell("a") }, { fcode(nil, "yx") }, { a = "xy" })
  pair_case("the position rule: a file cell without cell_type is code", { md_cell("a"), code("b", "xy") },
    { fcode_untyped(nil, "yx"), fcode_untyped(nil, "yx") }, { a = "xy", b = "yx" })
  -- a file cell is paired once
  pair_case("each file cell once", { code("a", "xy"), code("b", "xy") }, { fcode("a", "yx") },
    { a = "yx", b = "xy" })
  -- the file cell at the same position has an id of another cell: not taken
  pair_case("an id-less cell after an id", { code("a", "xy"), code("b", "xy") }, { fcode(nil, "yx"), fcode(nil, "yx") },
    { a = "yx", b = "yx" })

  -- the editor's file_index: the place the cell had in the file
  local function hcode(id, keys, idx)
    local c = code(id, keys)
    c.file_index = idx
    return c
  end
  pair_case("by file_index", { hcode("n1", "pq", 1), hcode("n2", "xy", 0) },
    { fcode(nil, "yx"), fcode(nil, "qp") }, { n1 = "qp", n2 = "yx" })
  -- a model that carries file_index: a cell without it is one the editor made
  pair_case("a cell with no file_index is the editor's own", { hcode("a", "xy", 0), code("b", "xy") },
    { fcode(nil, "yx"), fcode(nil, "yx") }, { a = "yx", b = "xy" })
  pair_case("a file_index past the file's cells", { hcode("a", "xy", 7), hcode("b", "xy", 1) },
    { fcode(nil, "yx"), fcode(nil, "yx") }, { a = "xy", b = "yx" })
  -- ids come first; a file_index that disagrees with them is not followed
  pair_case("ids before file_index", { hcode("a", "xy", 1), hcode("b", "xy", 0) },
    { fcode("a", "yx"), fcode("b", "yx") }, { a = "yx", b = "yx" })
  pair_case("a file_index at a cell another cell has the id of", { hcode("z", "xy", 1), hcode("b", "xy", 1) },
    { fcode("a", "yx"), fcode("b", "yx") }, { z = "xy", b = "yx" })
  pair_case("a file_index at a file cell with another id", { hcode("z", "xy", 0) },
    { fcode("a", "yx") }, { z = "yx" })
  -- an id that two file cells hold names neither; the file_index tells them apart
  pair_case("an id the file repeats", { hcode("d", "pq", 1), hcode("e", "xy", 0) },
    { fcode("d", "yx"), fcode("d", "qp") }, { d = "qp", e = "yx" })
  pair_case("an id the file repeats, the first deleted", { hcode("d", "pq", 1) },
    { fcode("d", "yx"), fcode("d", "qp") }, { d = "qp" })
  pair_case("a file_index pairs across cell types", { md_cell("a", 0) }, { fcode(nil, "yx") }, { a = "yx" })
  -- and a markdown file cell for a cell that is code now
  pair_case("a file_index pairs a markdown file cell with a code cell", { hcode("a", "xy", 0) },
    { '{"cell_type": "markdown", "metadata": ' .. select(2, meta("yx")) .. ', "source": []}' }, { a = "yx" })
  -- no cell: the backend gives the empty notebook one new code cell and pairs
  -- it as it pairs any cell without a file_index (by position), so the file's
  -- list-valued metadata comes back as it was
  pair_case("an empty model", {},
    { '{"cell_type": "code", "execution_count": null, "metadata": [], "outputs": [], "source": []}' }, {}, true)
  pair_case("an empty model over a cell with an id", {},
    { '{"cell_type": "code", "id": "q", "execution_count": null, "metadata": [], "outputs": [], "source": []}' }, {}, true)
end)

-- M16: a file that holds an empty list where the format has an object
-- (metadata: [], which the nbformat schema forbids) is written back with its
-- list by the backend; the Lua writer must write the same.
case("M16", function()
  if type(ipynb().read_tree) ~= "function" then
    chk("M16 read_tree exists", false)
    return
  end
  local text = '{"cells": [{"cell_type": "code", "execution_count": null, "id": "a", "metadata": [], '
    .. '"outputs": [{"output_type": "display_data", "data": [], "metadata": []}], "source": ["x"]}, '
    .. '{"cell_type": "markdown", "id": "b", "metadata": [], "source": ["t"]}], '
    .. '"metadata": [], "nbformat": 4, "nbformat_minor": 5}'
  local model = {
    nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(),
    cells = {
      { id = "a", cell_type = "code", source = "x", metadata = vim.empty_dict(),
        outputs = { { output_type = "display_data", data = vim.empty_dict(), metadata = vim.empty_dict() } } },
      { id = "b", cell_type = "markdown", source = "t", metadata = vim.empty_dict() },
    },
  }
  local P = dir .. "/m16.ipynb"
  local f = assert(io.open(P, "wb"))
  f:write(text)
  f:close()
  restore_and_save(model, P)
  local backend = H.read(P)
  local _, meta_lists = backend:gsub('"metadata": %[%]', "")
  local _, data_lists = backend:gsub('"data": %[%]', "")
  chk("M16 the backend keeps the empty lists (4 metadata: notebook, 2 cells, 1 output; 1 data)",
    meta_lists == 4 and data_lists == 1, backend:sub(1, 400))
  local lua_bytes = ipynb().encode(model, ipynb().read_tree(text))
  chk("M16 the Lua writer writes the file's empty lists as the backend does", lua_bytes == backend,
    first_diff(backend, lua_bytes))
  -- the editor's own empty metadata (a plain empty table) is still an object
  -- when the file's metadata is an object or missing
  for _, ftext in ipairs({ '{"cells": [], "metadata": {"k": 1}}', '{"cells": []}' }) do
    local plain = ipynb().encode({ nbformat = 4, nbformat_minor = 5, metadata = {}, cells = {} }, ipynb().read_tree(ftext))
    chk("M16 the editor's own empty metadata is an object (file " .. ftext .. ")",
      plain:find('"metadata": {},', 1, true) ~= nil and not plain:find('"metadata": [', 1, true), plain:sub(1, 300))
  end
end)

-- M17: the editor must never wait on the notebook's path. :w from the editor's
-- copy reads the file it replaces; when that path has become a pipe, the
-- read must not block (a blocked Neovim loses every unsaved edit). The check
-- runs in a Neovim of its own under a hard cap, so a regression fails here
-- instead of freezing this spec.
case("M17", function()
  local cdir = dir .. "/m17"
  vim.fn.mkdir(cdir, "p")
  local t0 = vim.uv.hrtime()
  local res = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-c", "luafile tests/lib/restart/fifo_save_child.lua",
    "-c", "qa!" }, { env = { FIFO_CHILD_DIR = cdir }, text = true }):wait(60000)
  local out = (res.stdout or "") .. (res.stderr or "")
  io.write(("M17 the child ran %.0f ms, code %s\n"):format(ms_since(t0), tostring(res.code)))
  chk("M17 the child finished within the cap (a pipe at the notebook's path does not block :w)", res.code == 0,
    ("code %s signal %s: %s"):format(tostring(res.code), tostring(res.signal), out:sub(-400)))
  chk("M17 _save_from_model returned true", out:find("FIFO_CHILD wrote=true", 1, true) ~= nil, out:sub(-400))
  chk("M17 it wrote the canonical layout over the pipe", out:find("canonical=true", 1, true) ~= nil, out:sub(-400))
  chk("M17 the pipe was replaced by a regular file", out:find("regular=true", 1, true) ~= nil, out:sub(-400))
  local ms = tonumber(out:match("FIFO_CHILD [^\n]- ms=([%d%.]+)"))
  chk("M17 it returned within 2 seconds", ms ~= nil and ms < 2000, tostring(ms))
end)

-- M18: a notebook whose cells have no ids (or whose cells share an id: the
-- open gives the later ones fresh ids) is paired with its file by the
-- place each cell had in it (file_index), so the cells the user did not touch
-- keep the file's form wherever inserts, deletes and moves put them, and a
-- cell whose type the user changed keeps it too. For each edit the control is
-- the backend session that applied it, saved normally; the Lua writer (what
-- :w writes from the editor's copy), the backend's restore at a copy of the
-- file, and _save_from_model must write the same bytes. The editor's ops are
-- done the way init.lua does them: the backend first, then the editor's cell
-- tables.
case("M18", function()
  if type(ipynb().read_tree) ~= "function" then
    chk("M18 read_tree exists", false)
    return
  end
  local function ops(nb, sid)
    local o = {}
    local function call(method, params)
      params.session_id = sid
      local err, res = client:call_sync(method, params, 5000)
      assert(not err, method .. ": " .. tostring(err))
      return res
    end
    function o.delete(i)
      call("delete_cell", { cell_id = nb.cells[i].id })
      table.remove(nb.cells, i)
    end
    function o.insert(i)
      local res = call("insert_cell", { after_index = i > 1 and i - 2 or nil, cell_type = "code" })
      table.insert(nb.cells, i, { id = res.cell_id, cell_type = "code", source = "", outputs = {} })
    end
    function o.move(i, delta)
      call("move_cell", { cell_id = nb.cells[i].id, delta = delta })
      table.insert(nb.cells, i + delta, table.remove(nb.cells, i))
    end
    function o.source(i, text)
      call("update_cell_source", { cell_id = nb.cells[i].id, source = text })
      nb.cells[i].source = text
    end
    function o.set_type(i, t)
      call("set_cell_type", { cell_id = nb.cells[i].id, cell_type = t })
      local c = nb.cells[i]
      c.cell_type = t
      if t ~= "code" then
        c.outputs = {}
        c.execution_count = nil
      end
    end
    return o
  end
  local n = 0
  local function scenario(label, source, edit)
    n = n + 1
    local P = dir .. "/m18_" .. n .. ".ipynb"
    H.copy_file(source, P)
    local text0 = H.read(P)
    local nb, sid = open_path(P)
    local seen, distinct = {}, true
    for _, c in ipairs(nb.cells) do
      if seen[c.id] then distinct = false end
      seen[c.id] = true
    end
    chk("M18 " .. label .. ": the open gave every cell its own id", distinct)
    edit(ops(nb, sid))
    J._populate_buffer(nb)
    local N = dir .. "/m18_" .. n .. "_control.ipynb"
    local err = client:call_sync("save_as", { session_id = sid, path = N }, 5000)
    assert(not err, "save_as: " .. tostring(err))
    local control = H.read(N)
    chk("M18 " .. label .. ": the edit changed the file's cells", control ~= nil and control ~= text0)
    -- the writers rename the editor's own "new_" placeholder ids first, as
    -- restore_session does; the open gave every cell of the file an id of its
    -- own, so no id repeats here and this renames nothing
    ipynb().assign_fresh_ids(nb)
    local model = nb:to_model()
    local ok, lua_bytes = pcall(ipynb().encode, model, ipynb().read_tree(text0))
    chk("M18 " .. label .. ": the Lua writer does not fail", ok, tostring(lua_bytes))
    chk("M18 " .. label .. ": the Lua writer equals the backend that applied the edit",
      ok and lua_bytes == control, ok and first_diff(control, lua_bytes) or nil)
    local P2 = dir .. "/m18_" .. n .. "_restore.ipynb"
    H.copy_file(source, P2)
    restore_and_save(model, P2)
    chk("M18 " .. label .. ": the backend's restore at a copy of the file equals it",
      H.read(P2) == control, first_diff(control, H.read(P2)))
    local notes, restore_notify = H.capture_notify()
    local wrote = J._save_from_model(nb)
    restore_notify()
    chk("M18 " .. label .. ": _save_from_model writes the same file",
      wrote == true and H.read(P) == control, first_diff(control, H.read(P) or ""))
    chk("M18 " .. label .. ": _save_from_model said nothing", #notes == 0, vim.inspect(notes))
  end

  local NI = dir .. "/m18_noids.ipynb"
  H.copy_forms_noids(NI)
  local DUP = dir .. "/m18_dup.ipynb"
  local dup_text = H.read(H.forms_path())
  local replaced
  dup_text, replaced = dup_text:gsub('"id": "f2"', '"id": "f1"')
  assert(replaced == 1)
  local f = assert(io.open(DUP, "wb"))
  f:write(dup_text)
  f:close()

  scenario("no edit (no ids)", NI, function() end)
  scenario("the first cell deleted (no ids)", NI, function(o) o.delete(1) end)
  scenario("a cell inserted at the top (no ids)", NI, function(o) o.insert(1) end)
  scenario("a cell moved (no ids)", NI, function(o) o.move(4, -2) end)
  scenario("deletes, an insert, a move and an edit (no ids)", NI, function(o)
    o.delete(1); o.delete(1); o.insert(1); o.move(4, -1); o.source(5, "y = 3")
  end)
  scenario("an edited cell with a new cell just above it (no ids)", NI, function(o)
    o.source(2, "plot(2)"); o.insert(2)
  end)
  -- the open gave the second of the two cells a fresh id, so the control and
  -- the writers write the same ids
  scenario("a repeated id, no edit", DUP, function() end)
  scenario("a repeated id, the first of the two deleted", DUP, function(o) o.delete(1) end)
  -- a cell whose type the user changed is still the file's cell
  local FORMS = H.forms_path()
  scenario("the first cell to markdown (ids)", FORMS, function(o) o.set_type(1, "markdown") end)
  scenario("the fourth cell to code (ids)", FORMS, function(o) o.set_type(4, "code") end)
  scenario("the first cell to markdown (no ids)", NI, function(o) o.set_type(1, "markdown") end)
  scenario("the fourth cell to code (no ids)", NI, function(o) o.set_type(4, "code") end)
end)

-- M19: the editor holds an image's bytes as the backend sent them (msgpack
-- bin, never cleaned); a member it sent as text is the file's text, which a
-- list of strings is joined into and nothing else is done to (white space
-- kept: the writer gives the file's form back). A list that holds anything
-- else is no text: it stays as it is, and so does any other value (neither is
-- joined into a string or dropped).
case("M19", function()
  local data = {
    ["image/png"] = { "iVBORw0KGgo", 5 },
    ["image/jpeg"] = { "iVBO\n", "Rw0K" },
    ["image/gif"] = 5,
    ["text/plain"] = "keep\n",
  }
  NB.normalize_output_data(data)
  chk("M19 a list holding a number stays as it is", vim.deep_equal(data["image/png"], { "iVBORw0KGgo", 5 }),
    vim.inspect(data["image/png"]))
  chk("M19 a list of strings is joined, as the file's text", data["image/jpeg"] == "iVBO\nRw0K", vim.inspect(data["image/jpeg"]))
  chk("M19 a number stays (its key is not dropped)", data["image/gif"] == 5, vim.inspect(data["image/gif"]))
  chk("M19 a type that is not an image is left alone", data["text/plain"] == "keep\n")
  local more = {
    ["image/png"] = "iVBO\nRw0K\r\n",
    ["image/jpeg"] = { "a", { "nested" } },
    ["image/gif"] = { "R0lG", "ODlh\n" },
  }
  NB.normalize_output_data(more)
  chk("M19 a string with line breaks stays the file's text", more["image/png"] == "iVBO\nRw0K\r\n", vim.inspect(more["image/png"]))
  chk("M19 a list holding a table stays as it is", vim.deep_equal(more["image/jpeg"], { "a", { "nested" } }),
    vim.inspect(more["image/jpeg"]))
  chk("M19 a list of strings with a trailing newline is joined, the newline kept", more["image/gif"] == "R0lGODlh\n",
    vim.inspect(more["image/gif"]))
  local ok = pcall(NB.normalize_output_data, nil)
  chk("M19 no data is not an error", ok)
end)

-- M20: new ids come from the system's random source. Lua's global generator
-- belongs to the user's config and other plugins: making ids must neither
-- reseed it nor draw from it.
case("M20", function()
  math.randomseed(42)
  local x1 = math.random()
  math.randomseed(42)
  local nb = { cells = { { id = "" }, { id = "" }, { id = "" } } }
  ipynb().assign_fresh_ids(nb)
  local single = ipynb().fresh_id()
  local x2 = math.random()
  chk("M20 the global random generator is untouched", x1 == x2, ("%s vs %s"):format(x1, x2))
  local ids, seen, distinct, hex = {}, {}, true, true
  for i, c in ipairs(nb.cells) do
    ids[i] = c.id
    if seen[c.id] then distinct = false end
    seen[c.id] = true
    if not c.id:match("^%x%x%x%x%x%x%x%x$") or c.id ~= c.id:lower() then hex = false end
  end
  chk("M20 the three ids are 8 lowercase hex characters", hex, table.concat(ids, ","))
  chk("M20 the three ids are distinct", distinct, table.concat(ids, ","))
  chk("M20 a single id has the same form", single:match("^%x%x%x%x%x%x%x%x$") ~= nil, single)
  -- a system with no random source still gets ids (from the clock), and the
  -- global generator is still left alone
  local real = vim.uv.random
  vim.uv.random = function() return nil, "no random source" end
  math.randomseed(42)
  local y1 = math.random()
  math.randomseed(42)
  local a, b = ipynb().fresh_id(), ipynb().fresh_id()
  local y2 = math.random()
  vim.uv.random = real
  chk("M20 without a random source the ids are still 8-hex", a:match("^%x%x%x%x%x%x%x%x$") ~= nil
    and b:match("^%x%x%x%x%x%x%x%x$") ~= nil, tostring(a) .. "," .. tostring(b))
  chk("M20 and the global random generator is still untouched", y1 == y2, ("%s vs %s"):format(y1, y2))
end)

-- M21: a file the rename would not keep as it is (a hard link, a folder that
-- cannot be written to) is written in place, but a pipe never is: opening it
-- for writing waits for a reader for ever. The check runs in a Neovim of its
-- own under a hard cap, so a regression fails here instead of freezing this
-- spec.
case("M21", function()
  if vim.uv.os_get_passwd().uid == 0 then
    io.write("M21 skipped: a superuser can write to a directory without permission\n")
    return
  end
  local cdir = dir .. "/m21"
  vim.fn.mkdir(cdir, "p")
  local res = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-c", "luafile tests/lib/restart/fifo_ro_child.lua",
    "-c", "qa!" }, { env = { FIFO_RO_CHILD_DIR = cdir }, text = true }):wait(30000)
  vim.uv.fs_chmod(cdir .. "/ro", tonumber("755", 8))
  local out = (res.stdout or "") .. (res.stderr or "")
  chk("M21 the child finished within the cap (a pipe in a read-only folder is not opened for writing)",
    res.code == 0, ("code %s signal %s: %s"):format(tostring(res.code), tostring(res.signal), out:sub(-400)))
  chk("M21 the write failed at once, with an error", out:find("FIFO_RO_CHILD ok=false err=true", 1, true) ~= nil,
    out:sub(-400))
  local ms = tonumber(out:match("FIFO_RO_CHILD [^\n]- ms=([%d%.]+)"))
  chk("M21 it returned within 2 seconds", ms ~= nil and ms < 2000, tostring(ms))
end)

-- M22: the editor keeps a stream's text in a list of its own once it is joined
-- into one string for its store or grows by pieces through it
-- (notebook/outtext.lua). The model gives a joined text that did not grow back
-- in the file's list, so even a restore with no file to read writes the
-- file's form, and a text that grew as one string, the form the backend holds
-- a text that grew in its session in. The Lua writer agrees with the backend.
case("M22", function()
  local OT = require("jupynvim.notebook.outtext")
  local nb, P, R = forms_saved("m22_P")
  local cell = nb:get_cell("f1")
  local o = cell and cell.outputs and cell.outputs[1]
  local in_r = cell_by_id(json_file(P).cells, "f1")
  chk("M22 the forms notebook's f1 holds a stream of two lines, a list in the file", o ~= nil and o.output_type == "stream"
    and in_r ~= nil and vim.deep_equal(in_r.outputs[1].text, { "a\n", "b\n" }), vim.inspect(in_r and in_r.outputs))
  if not (o and o.output_type == "stream") then return end
  -- the store, as the render makes it (a library that is not there keeps the list as it is)
  OT.get_stream(o, nil, nil)
  local stored = OT._store_of(o) ~= nil
  io.write(("M22 the text has a store of the library: %s\n"):format(tostring(stored)))
  local function f1_text(model)
    for _, c in ipairs(model.cells) do
      if c.id == "f1" then return c.outputs[1].text end
    end
  end
  local function fresh_restore(name, model)
    local A = dir .. "/" .. name .. ".ipynb"
    restore_and_save(model, A)
    return H.read(A), cell_by_id(json_file(A).cells, "f1").outputs[1].text
  end
  -- (i) the file's list, joined for the store: the list as the file had it
  local model = nb:to_model()
  local want = { "a\n", "b\n" }
  chk("M22 (i) a text joined for its store goes in the file's list",
    vim.deep_equal(f1_text(model), want) and (not stored or vim.deep_equal(o.text, { "a\nb\n" })),
    vim.inspect(f1_text(model)) .. " / " .. vim.inspect(o.text))
  local a_bytes, a_text = fresh_restore("m22_A1", model)
  chk("M22 (i) a restore with no file writes the file's list", vim.deep_equal(a_text, want), vim.inspect(a_text))
  chk("M22 (i) the Lua writer with no file equals the backend", ipynb().encode(model) == a_bytes,
    first_diff(a_bytes, ipynb().encode(model)))
  -- (ii) pieces that arrive: one string, whatever the editor keeps
  OT.append(o, "c\n")
  OT.append(o, "d")
  OT.append(o, "\n")
  model = nb:to_model()
  chk("M22 (ii) a text that grew goes as one string", f1_text(model) == "a\nb\nc\nd\n",
    vim.inspect(f1_text(model)) .. " / " .. vim.inspect(o.text))
  a_bytes, a_text = fresh_restore("m22_A2", model)
  chk("M22 (ii) a restore with no file writes one string", a_text == "a\nb\nc\nd\n", vim.inspect(a_text))
  chk("M22 (ii) the Lua writer with no file equals the backend", ipynb().encode(model) == a_bytes,
    first_diff(a_bytes, ipynb().encode(model)))
  local P2 = dir .. "/m22_P2.ipynb"
  local f2 = assert(io.open(P2, "wb"))
  f2:write(R)
  f2:close()
  restore_and_save(model, P2)
  local b_bytes = H.read(P2)
  chk("M22 (ii) at a copy of the file, the grown text is the editor's string",
    cell_by_id(json_file(P2).cells, "f1").outputs[1].text == "a\nb\nc\nd\n", first_diff(R, b_bytes))
  chk("M22 (ii) and the Lua writer with the file's tree equals the backend",
    ipynb().encode(model, ipynb().read_tree(R)) == b_bytes, first_diff(b_bytes, ipynb().encode(model, ipynb().read_tree(R))))
  -- (iii) every list a store joins comes back as it was: one cut after each line feed (the last
  -- piece with none), one cut elsewhere, one with an empty piece; once it grows, one string
  for _, list in ipairs({ { "x\n", "y" }, { "a", "b\n" }, { "p\r", "q\n" }, { "m\n", "", "n\n" }, { "1\n2\n", "3\n" } }) do
    local out = { output_type = "stream", name = "stdout", text = vim.deepcopy(list) }
    OT.get_stream(out, nil, nil)
    chk("M22 (iii) a list joined for its store comes back as it was: " .. vim.inspect(list),
      vim.deep_equal(OT.model_text(out), list) and (not stored or #out.text == 1),
      vim.inspect(OT.model_text(out)) .. " / " .. vim.inspect(out.text))
    OT.append(out, "z")
    chk("M22 (iii) and once it grew, one string: " .. vim.inspect(list),
      OT.model_text(out) == table.concat(list) .. "z", vim.inspect(OT.model_text(out)))
  end
  -- (iv) an Output widget's stream, shown (its store joins it): the widget state the model
  -- carries (Widgets.export) has the file's list
  local Wd = require("jupynvim.notebook.widgets")
  local wsid = "m22-widgets"
  Wd.load(wsid, { {
    model_id = "o1", model_name = "OutputModel", model_module = "@jupyter-widgets/output",
    model_module_version = "1.0.0",
    state = { outputs = { { output_type = "stream", name = "stdout", text = { "a\n", "b\n" } } } },
  } })
  local entry = Wd.get(wsid, "o1")
  local wo = entry and entry.state.outputs and entry.state.outputs[1]
  if wo then OT.get_stream(wo, nil, nil) end
  local exported = Wd.export(wsid)
  local et = exported[1] and exported[1].state.outputs and exported[1].state.outputs[1].text
  chk("M22 (iv) an Output widget's stream text a store joined goes in the file's list",
    wo ~= nil and vim.deep_equal(et, { "a\n", "b\n" }) and (not stored or #wo.text == 1),
    vim.inspect(et) .. " / " .. vim.inspect(wo and wo.text))
  Wd.drop(wsid)
end)

-- Cleanup: close what the cases opened, remove the buffers, stop the client
-- this spec spawned, and remove the spec's own directory.
for _, o in ipairs(opened) do
  if o.sid and client then pcall(function() client:call_sync("close", { session_id = o.sid }, 5000) end) end
  if o.buf then
    NB.remove(o.buf)
    pcall(vim.api.nvim_buf_delete, o.buf, { force = true })
  end
end
if client then client:stop() end
vim.fn.delete(dir, "rf")
part.report(chk)

if #failures > 0 then
  io.write(#failures .. " RESTORE-MODEL CHECKS FAILED\n")
  vim.cmd("cquit 1")
else
  io.write("ALL RESTORE-MODEL CHECKS PASSED\n")
  vim.cmd("qa!")
end
