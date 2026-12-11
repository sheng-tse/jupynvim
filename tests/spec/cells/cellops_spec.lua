-- Regression tests for four user-reported cell-editing bugs.
--
--   1/2. <leader>nc and <leader>nC cleared the MODEL but only called
--        Render.refresh. Outputs are real buffer lines (Notebook:to_lines
--        emits them under each cell's source), so the old output text stayed
--        on screen until you reopened the notebook.
--   3.   dd deleted a cell without yanking it, so p had nothing to put back,
--        and u could not restore it: command mode is nomodifiable and the
--        delete also mutates nb.cells and the backend, so vim's text-level
--        undo was both blocked and wrong.
--   4.   j/k in edit mode fed a bare "j"/"k", throwing away v:count, so 5j
--        moved one line.

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end

local J  = require("jupynvim")
local NB = require("jupynvim.notebook")
local CM = require("jupynvim.notebook.cellmode")
J.setup({ log_level = "warn" })

local function fresh(path, outputs)
  local cells = {
    ('{"cell_type":"code","id":"c1","metadata":{},"source":"print(1)",' ..
     '"execution_count":1,"outputs":%s}'):format(outputs or "[]"),
    '{"cell_type":"code","id":"c2","metadata":{},"source":"print(2)","execution_count":null,"outputs":[]}',
    '{"cell_type":"code","id":"c3","metadata":{},"source":"print(3)","execution_count":null,"outputs":[]}',
  }
  local f = io.open(path, "w")
  f:write('{"cells":[' .. table.concat(cells, ",") ..
    '],"metadata":{"kernelspec":{"name":"python3","display_name":"P","language":"python"}},' ..
    '"nbformat":4,"nbformat_minor":5}')
  f:close()
end

local function buf_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

-- ── 1/2. clearing an output must leave the buffer ─────────────────────────
-- A stream output and an error output: the report singled errors out, so
-- cover both shapes.
local STREAM = '[{"output_type":"stream","name":"stdout","text":"HELLOSTREAM\\n"}]'
local ERROR  = '[{"output_type":"error","ename":"ValueError","evalue":"BOOMERROR",' ..
               '"traceback":["Traceback:","ValueError: BOOMERROR"]}]'

for _, case in ipairs({ { "stream", STREAM, "HELLOSTREAM" }, { "error", ERROR, "BOOMERROR" } }) do
  local kind, payload, needle = case[1], case[2], case[3]
  local p = vim.fn.tempname() .. ".ipynb"
  fresh(p, payload)
  local buf = J.open(p)
  vim.wait(1200, function() return NB.get(buf) ~= nil end, 50)
  local nb = NB.get(buf)
  chk(kind .. " output is present in the buffer to begin with",
      buf_text(buf):find(needle, 1, true) ~= nil)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  J.clear_cell_output(buf)
  vim.wait(400)
  chk(kind .. " output is gone from the BUFFER after clear (no reopen needed)",
      buf_text(buf):find(needle, 1, true) == nil,
      "still on screen; only the model was cleared")
  chk(kind .. " clear leaves the buffer modified so :w persists it",
      vim.bo[buf].modified == true)
  os.remove(p)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- clear_outputs (the <leader>nC variant) over the whole notebook
do
  local p = vim.fn.tempname() .. ".ipynb"
  fresh(p, STREAM)
  local buf = J.open(p)
  vim.wait(1200, function() return NB.get(buf) ~= nil end, 50)
  vim.api.nvim_set_current_buf(buf)
  J.clear_outputs(buf)
  vim.wait(400)
  chk("clear_outputs removes output text from the buffer",
      buf_text(buf):find("HELLOSTREAM", 1, true) == nil)
  chk("clear_outputs leaves the buffer modified", vim.bo[buf].modified == true)
  os.remove(p)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ── 3. dd / u / p / P must move real cell CONTENT ───────────────────────
-- The first cut used add_cell (async) + a scheduled nvim_buf_set_lines. That
-- raced the RPC and, when it did land, _populate_buffer regenerated the buffer
-- from a model whose source was still "", so u and p produced EMPTY cells and
-- sometimes wrote the text outside the cell box. Assert on the MODEL.
local function open_fixture()
  local path = vim.fn.tempname() .. ".ipynb"
  fresh(path)
  local b = J.open(path)
  vim.wait(1500, function() return NB.get(b) ~= nil end, 50)
  vim.api.nvim_set_current_buf(b)
  return b, path
end
local function sources(b)
  local out = {}
  for _, c in ipairs(NB.get(b).cells) do table.insert(out, c.source) end
  return out
end
local function select_nth(b, n)
  local r = CM.ranges(b)[n]
  vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
  CM.enter_command(b)
end

-- dd then u: the cell comes back, with its text, at its old index
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 2)
  vim.cmd("normal dd")
  vim.wait(1200)
  chk("dd removed cell 2", #sources(b) == #before - 1,
      ("%d -> %d"):format(#before, #sources(b)))
  vim.cmd("normal u")
  vim.wait(1500)
  local after = sources(b)
  chk("u restores the cell count", #after == #before,
      ("%d, expected %d"):format(#after, #before))
  chk("u restores the cell CONTENT, not an empty cell",
      after[2] == before[2], ("got %q, expected %q"):format(tostring(after[2]), tostring(before[2])))
  chk("u leaves the other cells untouched",
      after[1] == before[1] and after[3] == before[3])
  os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
end

-- dd then p: pastes BELOW the current cell with content
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 2)
  vim.cmd("normal dd")
  vim.wait(1200)
  select_nth(b, 1)
  vim.cmd("normal p")
  vim.wait(1500)
  local after = sources(b)
  chk("p restores the cell count", #after == #before, ("%d"):format(#after))
  chk("p puts the yanked CONTENT below the current cell",
      after[2] == before[2], ("got %q"):format(tostring(after[2])))
  os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
end

-- P pastes ABOVE
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 3)
  vim.cmd("normal yy")
  select_nth(b, 1)
  vim.cmd("normal P")
  vim.wait(1500)
  local after = sources(b)
  chk("P inserts above the current cell", after[1] == before[3],
      ("first cell is now %q, expected %q"):format(tostring(after[1]), tostring(before[3])))
  os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
end

-- markdown cells keep their type through yank/paste
do
  local path = vim.fn.tempname() .. ".ipynb"
  local f = io.open(path, "w")
  f:write('{"cells":[' ..
    '{"cell_type":"markdown","id":"m1","metadata":{},"source":"# MDHEADING"},' ..
    '{"cell_type":"code","id":"c1","metadata":{},"source":"print(1)","execution_count":null,"outputs":[]}' ..
    '],"metadata":{"kernelspec":{"name":"python3","display_name":"P","language":"python"}},' ..
    '"nbformat":4,"nbformat_minor":5}')
  f:close()
  local b = J.open(path)
  vim.wait(1500, function() return NB.get(b) ~= nil end, 50)
  vim.api.nvim_set_current_buf(b)
  select_nth(b, 1)
  vim.cmd("normal dd")
  vim.wait(1200)
  vim.cmd("normal u")
  vim.wait(1500)
  local cells = NB.get(b).cells
  local md = nil
  for _, c in ipairs(cells) do if (c.source or ""):find("MDHEADING", 1, true) then md = c end end
  chk("a markdown cell survives dd + u with its text", md ~= nil)
  chk("and keeps cell_type markdown", md and md.cell_type == "markdown",
      md and md.cell_type or "cell missing")
  os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
end

-- undo must follow the ORDER of operations, not just re-insert deletes.
-- dd then p then u used to leave a duplicate: the paste was never recorded,
-- so u re-applied the delete's inverse a second time.
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 2)
  vim.cmd("normal dd")
  vim.wait(1200)
  select_nth(b, 1)
  vim.cmd("normal p")
  vim.wait(1500)
  chk("after dd + p the notebook is whole again", #sources(b) == #before,
      ("%d, expected %d"):format(#sources(b), #before))
  vim.cmd("normal u")
  vim.wait(1500)
  local after = sources(b)
  chk("u after p undoes the PASTE, leaving no duplicate",
      #after == #before - 1, ("%d cells, expected %d"):format(#after, #before - 1))
  local dupes = 0
  for _, src in ipairs(after) do if src == before[2] then dupes = dupes + 1 end end
  chk("the pasted cell is gone, not duplicated", dupes == 0, dupes .. " copies left")
  -- a second u walks further back and undoes the delete
  vim.cmd("normal u")
  vim.wait(1500)
  local final = sources(b)
  chk("a second u undoes the delete", #final == #before,
      ("%d, expected %d"):format(#final, #before))
  os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
end

-- adding a cell is an insert too, so u removes it
do
  local b, path = open_fixture()
  local before = #sources(b)
  select_nth(b, 1)
  vim.cmd("normal b")
  vim.wait(1500)
  chk("b adds a cell", #sources(b) == before + 1)
  vim.cmd("normal u")
  vim.wait(1500)
  chk("u removes the added cell", #sources(b) == before,
      ("%d, expected %d"):format(#sources(b), before))
  os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
end

-- An insert is undone by cell id. It used to be remembered by index, so b,
-- then moving the new cell down, then u deleted the real cell that had taken
-- that index, unrecorded, so nothing could bring it back.
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 1)
  vim.cmd("normal b")
  vim.wait(1500)
  select_nth(b, 2)                 -- the new, empty cell
  J.move_cell(b, 1)
  vim.wait(1500)
  vim.cmd("normal u")
  vim.wait(1500)
  chk("u after a move moves the cell back", sources(b)[2] == "" and #sources(b) == #before + 1,
      vim.inspect(sources(b)))
  vim.cmd("normal u")
  vim.wait(1500)
  chk("and the next u removes the added cell, not a real one",
      vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
end

-- Undoing a delete brings the cell back under a new id, and older entries
-- that named the old id must follow it, or the next u skipped them and
-- undid something older, leaving an extra cell or a scrambled order.
do
  local function case(label, steps, n_undo)
    local b, path = open_fixture()
    local before = sources(b)
    steps(b)
    for _ = 1, n_undo do vim.cmd("normal u"); vim.wait(1500) end
    chk(label, vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
    os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
  end
  case("b, dd, u, u gives back the original cells", function(b)
    select_nth(b, 1); vim.cmd("normal b"); vim.wait(1500)
    select_nth(b, 2); vim.cmd("normal dd"); vim.wait(1500)
  end, 2)
  case("a move, dd, u, u gives back the original order", function(b)
    select_nth(b, 1); J.move_cell(b, 1); vim.wait(1500)
    select_nth(b, 2); vim.cmd("normal dd"); vim.wait(1500)
  end, 2)
  case("dd on the last cell, b on the first, dd, then three u", function(b)
    select_nth(b, 3); vim.cmd("normal dd"); vim.wait(1500)
    select_nth(b, 1); vim.cmd("normal b"); vim.wait(1500)
    select_nth(b, 2); vim.cmd("normal dd"); vim.wait(1500)
  end, 3)
end

-- A cell op lands when the backend answers. Keys typed with it, in a macro,
-- :normal, fast or over a remote round trip, ran against the layout from
-- before: b then dd deleted the cell b was adding to, and dd then u undid
-- the add instead of the delete.
do
  local function burst(label, keys, want)
    local b, path = open_fixture()
    local before = sources(b)
    select_nth(b, 1)
    vim.cmd("normal " .. keys)
    vim.wait(1500)
    chk(label, vim.deep_equal(sources(b), want(before)), vim.inspect(sources(b)))
    os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
  end
  burst("b then dd in one go deletes the cell b added", "bdd", function(x) return x end)
  burst("b, dd, u in one go brings back the cell dd deleted", "bddu",
    function(x) return { x[1], "", x[2], x[3] } end)
  burst("b, dd, u, u in one go gives back the original cells", "bdduu", function(x) return x end)
end

-- Undo must work no matter which entry point made the change. Recording in
-- the cell-mode keymaps only covered `a`/`b`/`dd`; <leader>nb and the
-- :Jupynvim* commands recorded nothing, so u said "nothing to undo".
do
  local b, path = open_fixture()
  local base = #sources(b)
  select_nth(b, 1)

  -- the public API, which <leader>na/<leader>nb and :JupynvimAddCell all call
  J.add_cell(b, "below")
  vim.wait(1500)
  chk("add_cell via the public API adds a cell", #sources(b) == base + 1)
  vim.cmd("normal u")
  vim.wait(1500)
  chk("u undoes a cell added through the public API", #sources(b) == base,
      ("%d, expected %d"):format(#sources(b), base))

  -- and deletes made the same way
  local before = sources(b)
  select_nth(b, 2)
  J.delete_cell(b)
  vim.wait(1500)
  chk("delete_cell via the public API removes a cell", #sources(b) == base - 1)
  vim.cmd("normal u")
  vim.wait(1500)
  local after = sources(b)
  chk("u restores a cell deleted through the public API", #after == base,
      ("%d, expected %d"):format(#after, base))
  chk("and it comes back with its content", after[2] == before[2],
      ("got %q, expected %q"):format(tostring(after[2]), tostring(before[2])))
  os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
end

-- ── 3b. cell redo: <C-r> in command mode takes a cell undo back (#49) ───
-- u took back a cell add, paste, delete or move and nothing brought it back:
-- command mode locks the buffer, so <C-r> was vim's own redo and failed with
-- E21. Redo mirrors the cell undo stack. tests/screen/cells/undo_screen.sh
-- types the real keys; this pins the order, the ids and the backend's part.
local CR = vim.keycode("<C-r>")
local CELL_CALLS = { insert_cell = true, delete_cell = true, move_cell = true,
                     update_cell_source = true, set_cell_type = true, replace_cells = true }
-- every cell operation asked for has landed or was refused
local function settle(b)
  vim.wait(3000, function() return (J._cellops[b] or 0) == 0 end, 10)
  vim.wait(60)
end
-- keys in command mode. pcall: before the feature <C-r> there is an error (E21)
local function key(b, keys)
  pcall(vim.cmd, "normal " .. keys)
  settle(b)
end
local function redo(b) key(b, CR) end
local function ids(b)
  local out = {}
  for _, c in ipairs(NB.get(b).cells) do table.insert(out, c.id) end
  return out
end
local function close(b, path) os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true }) end
-- what fn notified
local function notes_of(fn)
  local notes, real = {}, vim.notify
  vim.notify = function(m) notes[#notes + 1] = tostring(m) end
  local ok, err = pcall(fn)
  vim.notify = real
  if not ok then error(err) end
  return notes
end
local function said(notes, text)
  for _, m in ipairs(notes) do if m:find(text, 1, true) then return true end end
  return false
end
-- the cell sources :w wrote
local function save_and_read(b, path)
  vim.cmd("silent write")
  vim.wait(400)
  local f = io.open(path, "r"); local nb = vim.json.decode(f:read("*a")); f:close()
  local out = {}
  for _, c in ipairs(nb.cells) do
    out[#out + 1] = type(c.source) == "table" and table.concat(c.source) or c.source
  end
  return out
end
-- put fn in front of the notebook's backend client: fn(method, params, cb)
-- returns true when it answered the call itself. Returns the undo.
local function wrap(b, fn)
  local cl = J._nb_client(NB.get(b))
  local real = cl.call
  cl.call = function(self, m, params, cb)
    if fn(m, params, cb) then return end
    return real(self, m, params, cb)
  end
  return function() cl.call = real end
end
-- the backend refuses `method`, the way a failed call answers
local function refuse(b, method)
  return wrap(b, function(m, _, cb)
    if m == method then vim.schedule(function() cb("refused for the test", nil) end); return true end
  end)
end

-- R1 delete, undo, redo
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 2); key(b, "dd"); key(b, "u")
  chk("R1 dd then u gives the cells back", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  redo(b)
  chk("R1 <C-r> after dd, u deletes the cell again",
      vim.deep_equal(sources(b), { before[1], before[3] }), vim.inspect(sources(b)))
  key(b, "u")
  chk("R1 and u brings it back once more", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  close(b, path)
end

-- G1 the only cell: dd, u, <C-r>, u
do
  local path = vim.fn.tempname() .. ".ipynb"
  local f = io.open(path, "w")
  f:write('{"cells":[{"cell_type":"code","id":"c1","metadata":{},"source":"print(1)",' ..
    '"execution_count":null,"outputs":[]}],"metadata":{"kernelspec":{"name":"python3","display_name":"P",' ..
    '"language":"python"}},"nbformat":4,"nbformat_minor":5}')
  f:close()
  local b = J.open(path)
  vim.wait(1500, function() return NB.get(b) ~= nil end, 50)
  vim.api.nvim_set_current_buf(b)
  select_nth(b, 1); key(b, "dd")
  chk("G1 dd on the only cell leaves one empty cell", vim.deep_equal(sources(b), { "" }), vim.inspect(sources(b)))
  key(b, "u")
  local back = sources(b)
  chk("G1 u brings the cell back", back[1] == "print(1)", vim.inspect(back))
  select_nth(b, 1); redo(b)
  chk("G1 <C-r> deletes it again", sources(b)[1] ~= "print(1)", vim.inspect(sources(b)))
  key(b, "u")
  chk("G1 and u brings it back, the same cell list as after the first u", vim.deep_equal(sources(b), back),
      vim.inspect(sources(b)))
  close(b, path)
end

-- R2 add, fill, undo, redo with the content back
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 1); key(b, "b")
  local r = CM.ranges(b)[2]
  vim.bo[b].modifiable = true
  vim.api.nvim_buf_set_lines(b, r.start, r.stop, false, { "added = 1", "more = 2" })
  CM.enter_command(b)
  local with = { before[1], "added = 1\nmore = 2", before[2], before[3] }
  key(b, "u")
  chk("R2 u removes the added cell", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  redo(b)
  chk("R2 <C-r> brings the added cell back with what was typed into it",
      vim.deep_equal(sources(b), with), vim.inspect(sources(b)))
  chk("R2 and :w writes it", vim.deep_equal(save_and_read(b, path), with))
  close(b, path)
end

-- R3 paste, undo, redo (a markdown cell keeps its type)
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 3); J.set_cell_type(b, "markdown"); settle(b)
  select_nth(b, 3); key(b, "yy")
  select_nth(b, 1); key(b, "p")
  local with = { before[1], before[3], before[2], before[3] }
  chk("R3 p pastes below", vim.deep_equal(sources(b), with), vim.inspect(sources(b)))
  key(b, "u")
  chk("R3 u removes the pasted cell", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  redo(b)
  chk("R3 <C-r> pastes it again", vim.deep_equal(sources(b), with), vim.inspect(sources(b)))
  chk("R3 as markdown", NB.get(b).cells[2].cell_type == "markdown", tostring(NB.get(b).cells[2].cell_type))
  close(b, path)
end

-- R4 move, undo, redo
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 1); J.move_cell(b, 1); settle(b)
  local moved = { before[2], before[1], before[3] }
  chk("R4 the move", vim.deep_equal(sources(b), moved), vim.inspect(sources(b)))
  CM.enter_command(b)
  key(b, "u")
  chk("R4 u moves it back", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  redo(b)
  chk("R4 <C-r> moves it again", vim.deep_equal(sources(b), moved), vim.inspect(sources(b)))
  key(b, "u")
  chk("R4 and u moves it back again", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  close(b, path)
end

-- R6 several undos, as many redos, the same cell list, and :w writes it
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 1); key(b, "b")                       -- [1, "", 2, 3]
  select_nth(b, 3); key(b, "dd")                      -- [1, "", 3]
  select_nth(b, 1); J.move_cell(b, 1); settle(b)      -- ["", 1, 3]
  CM.enter_command(b)
  select_nth(b, 3); key(b, "yy"); key(b, "p")         -- ["", 1, 3, 3]
  local done = sources(b)
  chk("R6 the four operations", vim.deep_equal(done, { "", before[1], before[3], before[3] }), vim.inspect(done))
  for _ = 1, 4 do key(b, "u") end
  chk("R6 four u give the first cell list", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  for _ = 1, 4 do redo(b) end
  chk("R6 four <C-r> give the last cell list", vim.deep_equal(sources(b), done), vim.inspect(sources(b)))
  chk("R6 and :w writes it", vim.deep_equal(save_and_read(b, path), done))
  local notes = notes_of(function() redo(b) end)
  chk("R6 a fifth <C-r> says nothing to redo", said(notes, "nothing to redo"), vim.inspect(notes))
  for _ = 1, 4 do key(b, "u") end
  chk("R6 and four u walk all the way back again", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  close(b, path)
end

-- R7 a redo follows a cell that was created again under a new id
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 1); key(b, "b")                       -- [1, X, 2, 3]
  local r = CM.ranges(b)[2]
  vim.bo[b].modifiable = true
  vim.api.nvim_buf_set_lines(b, r.start, r.stop, false, { "X" })
  select_nth(b, 2); J.move_cell(b, 1); settle(b)      -- [1, 2, X, 3]
  CM.enter_command(b)
  local done = sources(b)
  local x_id = ids(b)[3]
  key(b, "u"); key(b, "u")
  chk("R7 two u undo the move and the add", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  redo(b)
  chk("R7 the first <C-r> brings the cell back", vim.deep_equal(sources(b), { before[1], "X", before[2], before[3] }),
      vim.inspect(sources(b)))
  chk("R7 under a new id", ids(b)[2] ~= x_id, tostring(ids(b)[2]))
  redo(b)
  chk("R7 the second <C-r> moves the cell that came back", vim.deep_equal(sources(b), done), vim.inspect(sources(b)))
  -- and the other way: dd, u, <C-r>, u, <C-r>
  select_nth(b, 1); key(b, "dd"); key(b, "u"); redo(b); key(b, "u"); redo(b)
  chk("R7 dd, u, <C-r>, u, <C-r> ends with the cell deleted",
      vim.deep_equal(sources(b), { done[2], done[3], done[4] }), vim.inspect(sources(b)))
  close(b, path)
end

-- R11 a redo acts on the cell it names, wherever the selection is by then
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 2); key(b, "dd"); key(b, "u")
  select_nth(b, 1); redo(b)
  chk("R11 <C-r> after dd, u deletes the cell dd took, not the selected one",
      vim.deep_equal(sources(b), { before[1], before[3] }), vim.inspect(sources(b)))
  close(b, path)
  b, path = open_fixture()
  before = sources(b)
  select_nth(b, 1); J.move_cell(b, 1); settle(b); CM.enter_command(b); key(b, "u")
  select_nth(b, 3); redo(b)
  chk("R11 <C-r> after a move, u moves the cell the move took, not the selected one",
      vim.deep_equal(sources(b), { before[2], before[1], before[3] }), vim.inspect(sources(b)))
  close(b, path)
end

-- R12 a markdown cell dd took stays markdown through u, <C-r>, u
do
  local b, path = open_fixture()
  select_nth(b, 3); J.set_cell_type(b, "markdown"); settle(b)
  local before = sources(b)
  select_nth(b, 3); key(b, "dd"); key(b, "u"); redo(b); key(b, "u")
  chk("R12 dd, u, <C-r>, u brings the markdown cell back with its text",
      vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  chk("R12 as markdown", NB.get(b).cells[3] and NB.get(b).cells[3].cell_type == "markdown",
      tostring(NB.get(b).cells[3] and NB.get(b).cells[3].cell_type))
  close(b, path)
end

-- R13 a redo entry whose cell is gone is skipped and the entry before it is
-- tried (the cell went without an entry of its own, as a reload does it)
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 3); key(b, "dd")                                   -- [1, 2]
  select_nth(b, 1); J.move_cell(b, 1); settle(b); CM.enter_command(b)  -- [2, 1]
  key(b, "u"); key(b, "u")                                         -- [1, 2, 3], redo: delete 3, move 1
  select_nth(b, 3); J.delete_cell(b, true); settle(b); CM.enter_command(b)  -- 3 gone, no entry
  local notes = notes_of(function() redo(b) end)
  chk("R13 <C-r> skips the entry whose cell is gone and redoes the one before it",
      vim.deep_equal(sources(b), { before[2], before[1] }) and not said(notes, "nothing to redo"),
      vim.inspect(sources(b)) .. " " .. vim.inspect(notes))
  notes = notes_of(function() redo(b) end)
  chk("R13 and then says nothing to redo", said(notes, "nothing to redo") and #sources(b) == 2,
      vim.inspect(notes))
  close(b, path)
end

-- R14 an entry without a cell id remaps nothing when its neighbour is replayed
-- (add, delete and move always record an id; this pins what remap_id does
-- with none: the entry below it must not be taken for the cell that came back)
do
  local b, path = open_fixture()
  local before = sources(b)
  CM.push_undo(b, { op = "insert" })
  CM.push_undo(b, { op = "delete", index = 2, lines = { "back = 1" }, cell_type = "code" })
  key(b, "u")
  local with = { before[1], "back = 1", before[2], before[3] }
  chk("R14 u brings back the cell of an entry that names none", vim.deep_equal(sources(b), with), vim.inspect(sources(b)))
  local notes = notes_of(function() key(b, "u") end)
  chk("R14 and the entry below it, which names no cell, takes none away",
      vim.deep_equal(sources(b), with) and said(notes, "nothing to undo"), vim.inspect(sources(b)) .. " " .. vim.inspect(notes))
  close(b, path)
end

-- R10 <C-r> while editing is vim's redo of text
do
  local b, path = open_fixture()
  select_nth(b, 2)
  key(b, "dd"); key(b, "u")                 -- a cell redo is waiting
  select_nth(b, 1)
  CM.enter_edit(b)
  vim.cmd("normal A  # typed\27")
  vim.wait(100)
  chk("R10 typed", sources(b)[1] == "print(1)" and vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] == "print(1)  # typed",
      vim.api.nvim_buf_get_lines(b, 0, 1, false)[1])
  vim.cmd("normal u"); vim.wait(100)
  chk("R10 u while editing undoes the text", vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] == "print(1)",
      vim.api.nvim_buf_get_lines(b, 0, 1, false)[1])
  vim.cmd("normal " .. CR); vim.wait(100)
  chk("R10 <C-r> while editing redoes the text", vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] == "print(1)  # typed",
      vim.api.nvim_buf_get_lines(b, 0, 1, false)[1])
  chk("R10 and no cell was deleted", #NB.get(b).cells == 3, tostring(#NB.get(b).cells))
  close(b, path)
end

-- R18 while editing, a key cell mode takes runs the user's own global map of
-- it, as in any other buffer. The cell mode map of <C-r> hid a config's map
-- of <C-r> (a redo that highlights, vim-repeat's) that ran there before.
do
  local function line1(b) return vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] end
  local function unmap(...) for _, l in ipairs({ ... }) do pcall(vim.keymap.del, "n", l) end end
  -- keys while editing; an error (E223 from a map that loops) comes back as text
  local function press(keys)
    local ok, err = pcall(vim.cmd, "normal " .. keys)
    vim.wait(100)
    return ok and "" or tostring(err)
  end
  local hits = 0
  vim.keymap.set("n", "<C-r>", function() hits = hits + 1 end, { desc = "a config's redo" })
  local b, path = open_fixture()
  select_nth(b, 2); key(b, "dd"); key(b, "u")      -- a cell redo is waiting
  select_nth(b, 1)
  CM.enter_edit(b)
  vim.cmd("normal A  # typed\27"); vim.cmd("normal! u"); vim.wait(100)
  local e = press(CR)
  chk("R18 <C-r> while editing runs the user's map of it, and not vim's redo",
      e == "" and hits == 1 and line1(b) == "print(1)", hits .. " " .. line1(b) .. " " .. e)
  CM.enter_command(b)
  local h = hits
  key(b, CR)
  chk("R18 and <C-r> in command mode still redoes the cell operation", hits == h and #NB.get(b).cells == 2,
      hits .. " " .. #NB.get(b).cells)
  unmap("<C-r>")
  select_nth(b, 1)
  CM.enter_edit(b)

  vim.cmd("nnoremap u <Cmd>let g:jnv_u = v:count<CR>")
  vim.cmd("nnoremap p <Cmd>let g:jnv_p = v:register<CR>")
  e = press('3u"ap')
  chk("R18 a map that is keys gets the count and the register typed before the key",
      e == "" and vim.g.jnv_u == 3 and vim.g.jnv_p == "a", vim.inspect({ vim.g.jnv_u, vim.g.jnv_p, e }))
  unmap("u", "p")

  -- the way vim-repeat maps u and <C-r>
  vim.cmd([[nnoremap <silent> <Plug>(JnvTestUndo) :<C-U>let g:jnv_plug = 1 <Bar> undo<CR>]])
  vim.cmd("nmap u <Plug>(JnvTestUndo)")
  local was = line1(b)
  vim.cmd("normal A  # u1\27"); vim.wait(100)
  e = press("u")
  chk("R18 a recursive map onto a <Plug> map runs it", e == "" and vim.g.jnv_plug == 1 and line1(b) == was,
      line1(b) .. " " .. e)
  unmap("u", "<Plug>(JnvTestUndo)")

  -- vim does not map the first key again when a recursive map's keys start with its own
  vim.cmd("nmap <C-r> <C-r>:let g:jnv_skip = 1<CR>")
  was = line1(b)
  vim.cmd("normal A  # r1\27"); vim.cmd("normal! u"); vim.wait(100)
  e = press(CR)
  chk("R18 a recursive map that starts with its own key redoes, then runs the rest",
      e == "" and vim.g.jnv_skip == 1 and line1(b) == was .. "  # r1", line1(b) .. " " .. e)
  unmap("<C-r>")
  local n = 0
  vim.keymap.set("n", "<C-r>", function() n = n + 1; return "<C-r>" end, { expr = true })
  was = line1(b)
  vim.cmd("normal A  # r2\27"); vim.cmd("normal! u"); vim.wait(100)
  e = press(CR)
  chk("R18 an expr map in Lua that returns <C-r> in <> notation redoes once",
      e == "" and n == 1 and line1(b) == was .. "  # r2", n .. " " .. line1(b) .. " " .. e)
  unmap("<C-r>")
  -- recursive: the first key is vim's own, the keys after it are mapped
  local f24 = 0
  vim.keymap.set("n", "<F24>", function() f24 = f24 + 1 end)
  vim.keymap.set("n", "<C-r>", function() n = n + 1; return "<C-r><F24>" end, { expr = true, remap = true })
  was = line1(b)
  vim.cmd("normal A  # r3\27"); vim.cmd("normal! u"); vim.wait(100)
  e = press(CR)
  chk("R18 a recursive expr map in Lua that starts with <C-r> redoes, then maps the keys after it",
      e == "" and n == 2 and f24 == 1 and line1(b) == was .. "  # r3", n .. " " .. f24 .. " " .. line1(b) .. " " .. e)
  unmap("<C-r>", "<F24>")
  local vf = vim.fn.tempname() .. ".vim"
  vim.fn.writefile({ "function! s:Undo() abort", "  let g:jnv_sid = get(g:, 'jnv_sid', 0) + 1", "  return 'u'",
    "endfunction", "nmap <expr> u <SID>Undo()" }, vf)
  vim.cmd("source " .. vim.fn.fnameescape(vf))
  was = line1(b)
  vim.cmd("normal A  # u2\27"); vim.wait(100)
  e = press("u")
  chk("R18 and for an expr map in vimscript calling a function of its script",
      e == "" and vim.g.jnv_sid == 1 and line1(b) == was, tostring(vim.g.jnv_sid) .. " " .. line1(b) .. " " .. e)
  unmap("u"); os.remove(vf)

  -- a map of y serves yy, unless yy has a map of its own
  vim.cmd([[nnoremap y "by]])
  vim.fn.setreg("b", "")
  e = press("yy")
  chk("R18 yy runs the user's map of y", e == "" and vim.fn.getreg("b") == line1(b) .. "\n", vim.fn.getreg("b") .. " " .. e)
  -- y made again after yy, so it comes first in vim's list of maps: the
  -- longer map must win all the same
  unmap("y")
  vim.cmd([[nnoremap <expr> yy '"cyy']])
  vim.cmd([[nnoremap y "by]])
  vim.fn.setreg("b", ""); vim.fn.setreg("c", "")
  e = press("yy")
  chk("R18 and the map of yy when there is one", e == "" and vim.fn.getreg("c") == line1(b) .. "\n"
      and vim.fn.getreg("b") == "", vim.inspect({ vim.fn.getreg("b"), vim.fn.getreg("c"), e }))
  unmap("y", "yy")

  local cr, uu = 0, 0
  vim.keymap.set("n", "<CR>", function() cr = cr + 1 end)
  vim.keymap.set("n", "U", function() uu = uu + 1 end, { remap = true })
  -- an edit of the user's own, through the guard as TextChanged would (a
  -- headless run does not fire it): U is not held back for lines a cell
  -- operation moved
  vim.cmd("normal A  # c\27"); J._sync_model(NB.get(b)); vim.wait(100)
  e = press(vim.keycode("<CR>") .. "U")
  chk("R18 <CR> and U while editing run the user's maps of them", e == "" and cr == 1 and uu == 1,
      cr .. " " .. uu .. " " .. e)
  CM.enter_command(b)
  vim.cmd("normal U"); vim.wait(100)
  chk("R18 U in command mode is still left alone", uu == 1, tostring(uu))
  vim.cmd("normal " .. vim.keycode("<CR>")); vim.wait(100)
  chk("R18 and <CR> in command mode still edits the cell", cr == 1 and not CM.is_command(b), tostring(cr))
  unmap("<CR>", "U")

  -- maps that call each other stop with E223, as in any other buffer
  vim.cmd("nmap u <C-r>"); vim.cmd("nmap <C-r> u")
  local ok, err = pcall(vim.cmd, "normal u")
  chk("R18 maps that call each other stop with E223", not ok and tostring(err):find("E223", 1, true) ~= nil, tostring(err))
  unmap("u", "<C-r>")
  close(b, path)
end

-- F2 keys typed in one go
do
  local function burst(label, keys, want)
    local b, path = open_fixture()
    local before = sources(b)
    select_nth(b, 2)
    key(b, keys)
    chk(label, vim.deep_equal(sources(b), want(before)), vim.inspect(sources(b)))
    close(b, path)
  end
  burst("F2 dd, u, <C-r> in one go deletes the cell", "ddu" .. CR, function(x) return { x[1], x[3] } end)
  burst("F2 dd, u, <C-r>, u in one go gives the cells back", "ddu" .. CR .. "u", function(x) return x end)
  burst("F2 b, u, <C-r>, dd, u, u, <C-r> in one go ends with the added cell", "bu" .. CR .. "dduu" .. CR,
    function(x) return { x[1], x[2], "", x[3] } end)
end

-- F3 every entry point of a fresh operation clears the redo
do
  local points = {
    { "b", function(b) key(b, "b") end },
    { "a", function(b) key(b, "a") end },
    { "dd", function(b) key(b, "dd") end },
    { "p", function(b) key(b, "yy"); key(b, "p") end },
    { "P", function(b) key(b, "yy"); key(b, "P") end },
    { "<leader>na", function(b) key(b, "\\na") end },
    { "<leader>nb", function(b) key(b, "\\nb") end },
    { "<leader>nk", function(b) select_nth(b, 2); key(b, "\\nk") end },
    { "<leader>nd", function(b) key(b, "\\nd") end },
    { "<leader>nj", function(b) key(b, "\\nj") end },
    { "add_cell", function(b) J.add_cell(b, "below"); settle(b) end },
    { "delete_cell", function(b) J.delete_cell(b); settle(b) end },
    { "move_cell", function(b) J.move_cell(b, 1); settle(b) end },
    -- run and advance on the last cell adds the cell below it (same add_cell)
    { "run and advance on the last cell", function(b)
        select_nth(b, 3)
        J.run_cell(b, { advance = true })
        vim.wait(5000, function() return #NB.get(b).cells == 4 end, 20)
        settle(b)
      end },
  }
  for _, p in ipairs(points) do
    local b, path = open_fixture()
    select_nth(b, 2); key(b, "dd"); key(b, "u")
    select_nth(b, 1)
    p[2](b)
    CM.enter_command(b)
    local now = sources(b)
    local notes = notes_of(function() redo(b) end)
    chk("F3 " .. p[1] .. " clears the redo", said(notes, "nothing to redo") and vim.deep_equal(sources(b), now),
        vim.inspect(notes) .. " " .. vim.inspect(sources(b)))
    close(b, path)
  end
end

-- F1 a refused fresh operation records nothing and keeps the redo
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 2); key(b, "dd"); key(b, "u")          -- a redo waits
  local restore = refuse(b, "delete_cell")
  select_nth(b, 1)
  notes_of(function() key(b, "dd") end)                 -- refused
  restore()
  chk("F1 a refused dd leaves the cells", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  select_nth(b, 2)
  redo(b)
  chk("F1 and the redo from before it still works", vim.deep_equal(sources(b), { before[1], before[3] }),
      vim.inspect(sources(b)))
  close(b, path)
end

-- G8 a refused add or move keeps the redo too
do
  local b, path, before, restore
  for _, c in ipairs({ { "b", "insert_cell", function(bb) key(bb, "b") end },
                       { "move_cell", "move_cell", function(bb) J.move_cell(bb, 1); settle(bb) end } }) do
    b, path = open_fixture()
    before = sources(b)
    select_nth(b, 2); key(b, "dd"); key(b, "u")
    restore = refuse(b, c[2])
    select_nth(b, 1)
    notes_of(function() c[3](b) end)
    restore()
    CM.enter_command(b)
    chk("G8 a refused " .. c[1] .. " leaves the cells", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
    redo(b)
    chk("G8 a refused " .. c[1] .. " and the redo from before it still works", vim.deep_equal(sources(b), { before[1], before[3] }),
        vim.inspect(sources(b)))
    close(b, path)
  end
end

-- G5 a move that goes nowhere records nothing and keeps the redo
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 2); key(b, "dd"); key(b, "u")
  select_nth(b, 1); J.move_cell(b, -1); settle(b); CM.enter_command(b)
  chk("G5 the first cell moved up stays", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  redo(b)
  chk("G5 and the redo is still there", vim.deep_equal(sources(b), { before[1], before[3] }), vim.inspect(sources(b)))
  close(b, path)
end

-- F4 the history is per notebook
do
  local b1, p1 = open_fixture()
  select_nth(b1, 2); key(b1, "dd"); key(b1, "u")
  local b2, p2 = open_fixture()
  local before2 = sources(b2)
  select_nth(b2, 1)
  local notes = notes_of(function() redo(b2) end)
  chk("F4 <C-r> in another notebook has nothing to redo", said(notes, "nothing to redo")
      and vim.deep_equal(sources(b2), before2), vim.inspect(notes))
  notes = notes_of(function() key(b2, "u") end)
  chk("F4 and u there has nothing to undo", said(notes, "nothing to undo"), vim.inspect(notes))
  vim.api.nvim_set_current_buf(b1)
  select_nth(b1, 1)
  redo(b1)
  chk("F4 and the first notebook's redo is still there", #sources(b1) == 2, vim.inspect(sources(b1)))
  close(b2, p2); close(b1, p1)
end

-- F6 what a redo costs: the calls of the operation it repeats
do
  local function calls_of(b, fn)
    local seen = {}
    local restore = wrap(b, function(m) if CELL_CALLS[m] then seen[#seen + 1] = m end end)
    fn()
    vim.wait(200)
    restore()
    table.sort(seen)
    return seen
  end
  local b, path = open_fixture()
  select_nth(b, 2); key(b, "dd"); key(b, "u")
  local c = calls_of(b, function() redo(b) end)
  chk("F6 redo of a delete: one delete_cell", vim.deep_equal(c, { "delete_cell" }), vim.inspect(c))
  select_nth(b, 1); J.move_cell(b, 1); settle(b); CM.enter_command(b); key(b, "u")
  c = calls_of(b, function() redo(b) end)
  chk("F6 redo of a move: one move_cell", vim.deep_equal(c, { "move_cell" }), vim.inspect(c))
  select_nth(b, 1); key(b, "yy"); key(b, "p"); key(b, "u")
  c = calls_of(b, function() redo(b) end)
  chk("F6 redo of a paste: insert_cell and update_cell_source",
      vim.deep_equal(c, { "insert_cell", "update_cell_source" }), vim.inspect(c))
  close(b, path)
end

-- F7 the stacks stay within 50 entries
do
  local b, path = open_fixture()
  select_nth(b, 1)
  for _ = 1, 55 do key(b, "b") end
  chk("F7 55 cells added", #sources(b) == 58, tostring(#sources(b)))
  local n = 0
  for _ = 1, 55 do
    local notes = notes_of(function() key(b, "u") end)
    if said(notes, "nothing to undo") then break end
    n = n + 1
  end
  chk("F7 u undoes the last 50", n == 50 and #sources(b) == 8, n .. " " .. #sources(b))
  n = 0
  for _ = 1, 55 do
    local notes = notes_of(function() redo(b) end)
    if said(notes, "nothing to redo") then break end
    n = n + 1
  end
  chk("F7 <C-r> redoes those 50 and no more", n == 50 and #sources(b) == 58, n .. " " .. #sources(b))
  close(b, path)
end

-- F10 <C-r> is a buffer-local map next to u, and not in the keymaps table
do
  local b, path = open_fixture()
  local found = {}
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(b, "n")) do
    if m.lhs == "<C-R>" or m.lhs == "u" then found[m.lhs] = m.desc end
  end
  chk("F10 <C-r> is mapped in the notebook buffer", found["<C-R>"] ~= nil, vim.inspect(found))
  local function has(mode)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(b, mode)) do
      if m.lhs == "<C-R>" then return true end
    end
    return false
  end
  chk("F10 in normal mode only", has("n") and not has("i") and not has("x") and not has("o"))
  local K = require("jupynvim.notebook.keymaps")
  local in_table = false
  for name, d in pairs(K.defaults or {}) do
    if name:find("redo") or name:find("undo") or (type(d) == "table" and (d.lhs == "<C-r>" or d.lhs == "u")) then
      in_table = true
    end
  end
  chk("F10 neither u nor <C-r> is in the keymaps table", K.defaults ~= nil and not in_table, vim.inspect(K.defaults and vim.tbl_keys(K.defaults)))
  local function text(p) local f = io.open(p, "r"); local t = f and f:read("*a") or ""; if f then f:close() end; return t end
  chk("F10 the README's command mode table names <C-r> next to u", text("README.md"):find("\n| `u` `<C-r>` | Undo or redo ", 1, true) ~= nil)
  chk("F10 the notebook guide names <C-r> next to u", text("docs/notebooks.md"):find("and `<C-r>` redoes it", 1, true) ~= nil)
  close(b, path)
end

-- ── 3c. cell undo and redo follow what the backend did ──────────────────
-- An entry moves to the other stack when its operation has landed. Moved
-- when the key was pressed, a refused delete or move left an entry for
-- something that never happened: the next u put a second copy of the cell in.
-- R8 a refused operation changes neither stack
do
  -- a refused redo of a delete
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 2); key(b, "dd"); key(b, "u")
  local restore = refuse(b, "delete_cell")
  local notes = notes_of(function() redo(b) end)
  restore()
  chk("R8 a refused redo says so", said(notes, "refused for the test"), vim.inspect(notes))
  chk("R8 and leaves the cells", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  notes = notes_of(function() key(b, "u") end)
  chk("R8 u after a refused redo undoes nothing: the redo did not happen",
      vim.deep_equal(sources(b), before), vim.inspect(sources(b)) .. " " .. vim.inspect(notes))
  redo(b)
  chk("R8 and the redo still works once the backend takes it",
      vim.deep_equal(sources(b), { before[1], before[3] }), vim.inspect(sources(b)))
  close(b, path)

  -- a refused undo of a move
  b, path = open_fixture()
  before = sources(b)
  select_nth(b, 1); J.move_cell(b, 1); settle(b)
  CM.enter_command(b)
  local moved = sources(b)
  restore = refuse(b, "move_cell")
  notes = notes_of(function() key(b, "u") end)
  restore()
  chk("R8 a refused undo of a move leaves the cells", vim.deep_equal(sources(b), moved), vim.inspect(sources(b)))
  notes = notes_of(function() redo(b) end)
  chk("R8 <C-r> after it says nothing to redo", said(notes, "nothing to redo"), vim.inspect(notes))
  chk("R8 and moves nothing", vim.deep_equal(sources(b), moved), vim.inspect(sources(b)))
  key(b, "u")
  chk("R8 and u still undoes the move once the backend takes it",
      vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  close(b, path)

  -- a refused undo of an add (the delete is refused)
  b, path = open_fixture()
  before = sources(b)
  select_nth(b, 1); key(b, "b")
  local added = sources(b)
  restore = refuse(b, "delete_cell")
  notes_of(function() key(b, "u") end)
  restore()
  notes = notes_of(function() redo(b) end)
  chk("R8 a refused undo of an add: <C-r> says nothing to redo", said(notes, "nothing to redo"), vim.inspect(notes))
  chk("R8 and adds nothing", vim.deep_equal(sources(b), added), vim.inspect(sources(b)))
  key(b, "u")
  chk("R8 and u still removes the added cell", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  close(b, path)

  -- a refused undo of a delete (the insert is refused)
  b, path = open_fixture()
  before = sources(b)
  select_nth(b, 2); key(b, "dd")
  local gone = sources(b)
  restore = refuse(b, "insert_cell")
  notes_of(function() key(b, "u") end)
  restore()
  chk("R8 a refused undo of a delete leaves the cells", vim.deep_equal(sources(b), gone), vim.inspect(sources(b)))
  key(b, "u")
  chk("R8 and u still brings the cell back", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  close(b, path)
end

-- G4 the remaining refusals
do
  -- redo of a move refused
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 1); J.move_cell(b, 1); settle(b); CM.enter_command(b)
  local moved = sources(b)
  key(b, "u")
  local restore = refuse(b, "move_cell")
  notes_of(function() redo(b) end)
  restore()
  chk("G4 a refused redo of a move leaves the cells", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  local notes = notes_of(function() key(b, "u") end)
  chk("G4 u after the refused redo of a move says nothing to undo", said(notes, "nothing to undo") and vim.deep_equal(sources(b), before),
      vim.inspect(notes) .. vim.inspect(sources(b)))
  redo(b)
  chk("G4 and the redo of the move still works once the backend takes it", vim.deep_equal(sources(b), moved), vim.inspect(sources(b)))
  close(b, path)

  -- redo of an add refused
  b, path = open_fixture()
  before = sources(b)
  select_nth(b, 1); key(b, "b"); key(b, "u")
  restore = refuse(b, "insert_cell")
  notes_of(function() redo(b) end)
  restore()
  chk("G4 a refused redo of an add leaves the cells", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  notes = notes_of(function() key(b, "u") end)
  chk("G4 u after the refused redo of an add says nothing to undo", said(notes, "nothing to undo") and vim.deep_equal(sources(b), before),
      vim.inspect(notes) .. vim.inspect(sources(b)))
  redo(b)
  chk("G4 and the redo of the add still works once the backend takes it", #sources(b) == 4, vim.inspect(sources(b)))
  close(b, path)
end

-- F5 an entry with nothing left to do is skipped
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 3); J.move_cell(b, -1); settle(b)        -- [1, 3, 2], recorded
  J.move_cell(b, 1, true); settle(b)                     -- back to [1, 2, 3], not recorded
  CM.enter_command(b)
  chk("F5 set up", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  local notes = notes_of(function() key(b, "u") end)
  chk("F5 u on a move with nowhere to go says nothing to undo", said(notes, "nothing to undo")
      and vim.deep_equal(sources(b), before), vim.inspect(notes) .. vim.inspect(sources(b)))
  -- an entry whose cell is gone
  select_nth(b, 1); key(b, "b")                          -- insert X, recorded
  J.delete_cell(b, true); settle(b)                      -- X removed, not recorded
  CM.enter_command(b)
  notes = notes_of(function() key(b, "u") end)
  chk("F5 u on an add whose cell is gone says nothing to undo", said(notes, "nothing to undo")
      and vim.deep_equal(sources(b), before), vim.inspect(notes) .. vim.inspect(sources(b)))
  close(b, path)
end

-- G6 redo entries with nothing left to do
do
  local b, path = open_fixture()
  local before = sources(b)
  -- a redo of a move with nowhere to go
  select_nth(b, 2); J.move_cell(b, 1); settle(b); CM.enter_command(b)   -- [1, 3, 2]
  key(b, "u")                                                            -- [1, 2, 3], redo: move c2 by +1
  select_nth(b, 2); J.move_cell(b, 1, true); settle(b); CM.enter_command(b)  -- [1, 3, 2], not recorded
  local now = sources(b)
  local notes = notes_of(function() redo(b) end)
  chk("G6 <C-r> on a move with nowhere to go says nothing to redo", said(notes, "nothing to redo")
      and vim.deep_equal(sources(b), now), vim.inspect(notes) .. vim.inspect(sources(b)))
  close(b, path)
  -- a redo of a delete whose cell is gone
  b, path = open_fixture()
  select_nth(b, 2); key(b, "dd"); key(b, "u")                            -- redo: delete the cell that came back
  select_nth(b, 2); J.delete_cell(b, true); settle(b); CM.enter_command(b)   -- gone, not recorded
  now = sources(b)
  notes = notes_of(function() redo(b) end)
  chk("G6 <C-r> on a delete whose cell is gone says nothing to redo", said(notes, "nothing to redo")
      and vim.deep_equal(sources(b), now), vim.inspect(notes) .. vim.inspect(sources(b)))
  close(b, path)
end

-- F8 two undo calls in a row from Lua, with no wait between them
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 1); key(b, "b")
  select_nth(b, 3); key(b, "dd")            -- [1, "", 3]
  CM.undo_cell(b, J); CM.undo_cell(b, J)
  settle(b)
  chk("F8 two undo_cell calls in a row undo two operations", vim.deep_equal(sources(b), before),
      vim.inspect(sources(b)))
  CM.redo_cell(b, J); CM.redo_cell(b, J)
  settle(b)
  chk("F8 two redo_cell calls in a row redo them", vim.deep_equal(sources(b), { before[1], "", before[3] }),
      vim.inspect(sources(b)))
  close(b, path)
end

-- F9 an error in a replay's own function does not stop the redraw
do
  local b, path = open_fixture()
  select_nth(b, 2)
  local notes = notes_of(function()
    J.delete_cell(b, function() error("boom for the test") end)
    settle(b)
  end)
  local text = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
  chk("F9 the cell is gone from the cells", #sources(b) == 2, vim.inspect(sources(b)))
  chk("F9 and from the buffer", text:find("print(2)", 1, true) == nil, text)
  chk("F9 and the error is shown", said(notes, "boom for the test"), vim.inspect(notes))
  close(b, path)
end

-- G3 a source line that reads like a separator comes back as it was
do
  local b, path = open_fixture()
  select_nth(b, 1); key(b, "b")
  J.set_cell_content(b, 2, { "x = 1", NB.CELL_SEP }, "code"); vim.wait(200)
  CM.enter_command(b)
  local with = sources(b)
  chk("G3 set up", with[2] == "x = 1\n" .. NB.CELL_SEP, vim.inspect(with))
  select_nth(b, 2)
  key(b, "u")
  -- the add's undo entry is older than set_cell_content, which records nothing: u removes the cell
  chk("G3 u removes the added cell", #sources(b) == 3, vim.inspect(sources(b)))
  redo(b)
  chk("G3 <C-r> brings it back byte for byte", vim.deep_equal(sources(b), with), vim.inspect(sources(b)))
  close(b, path)
end

-- G2 :bdelete and :edit again: the history starts over
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 2); key(b, "dd")
  vim.cmd("silent write"); vim.wait(300)
  -- :bdelete keeps the old notebook in the registry, and it has two cells too
  local old = NB.get(b)
  vim.cmd("enew"); vim.cmd("bdelete " .. b); vim.wait(200)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local nb2 = vim.api.nvim_get_current_buf()
  vim.wait(1500, function() return NB.get(nb2) ~= nil and NB.get(nb2) ~= old and #NB.get(nb2).cells == 2 end, 50)
  vim.wait(300)
  CM.enter_command(nb2)
  local notes = notes_of(function() key(nb2, "u") end)
  chk("G2 u after :bdelete and :edit has nothing to undo", said(notes, "nothing to undo")
      and vim.deep_equal(sources(nb2), { before[1], before[3] }), vim.inspect(notes) .. vim.inspect(sources(nb2)))
  close(nb2, path)
end

-- R9 the stacks go with the buffer and start over when the notebook is read again
do
  local b, path = open_fixture()
  local before = sources(b)
  select_nth(b, 2); key(b, "dd"); key(b, "u")
  -- the two stacks of a buffer, nil once dropped
  local hist = CM._history_for_test or function() return false, false end
  local u, r = hist(b)
  chk("R9 one redo entry after dd, u", type(r) == "table" and #r == 1 and #(u or {}) == 0, vim.inspect({ u, r }))
  vim.cmd("silent write"); vim.wait(300)
  select_nth(b, 2); key(b, "dd")                   -- unsaved delete
  vim.cmd("edit!"); vim.wait(1500, function() return NB.get(b) ~= nil and #NB.get(b).cells == 3 end, 50); vim.wait(300)
  chk("R9 :e! reads the saved cells back", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  CM.enter_command(b)
  local notes = notes_of(function() key(b, "u") end)
  chk("R9 u after :e! has nothing to undo", said(notes, "nothing to undo") and vim.deep_equal(sources(b), before),
      vim.inspect(notes) .. " " .. vim.inspect(sources(b)))
  select_nth(b, 1); key(b, "b"); key(b, "u")       -- an add taken back: a redo waits
  -- the notebook before :e! has three cells too: wait for the one it reads
  local old = NB.get(b)
  vim.cmd("edit!")
  vim.wait(1500, function() return NB.get(b) ~= nil and NB.get(b) ~= old and #NB.get(b).cells == 3 end, 50)
  vim.wait(300)
  CM.enter_command(b)
  notes = notes_of(function() redo(b) end)
  chk("R9 <C-r> after :e! has nothing to redo", said(notes, "nothing to redo") and vim.deep_equal(sources(b), before),
      vim.inspect(notes) .. " " .. vim.inspect(sources(b)))
  select_nth(b, 2); key(b, "dd"); select_nth(b, 1); key(b, "dd"); key(b, "u")
  u, r = hist(b)
  chk("R9 both stacks hold an entry before the wipe", type(u) == "table" and #u == 1 and type(r) == "table" and #r == 1,
      vim.inspect({ u, r }))
  os.remove(path); vim.api.nvim_buf_delete(b, { force = true })
  u, r = hist(b)
  chk("R9 a wiped buffer keeps neither stack", u == nil and r == nil, vim.inspect({ u, r }))
end


-- R15 a replay takes its entry off its own stack, and one matching entry lands on the other
do
  local hist = CM._history_for_test or function() return false, false end
  local function ops(stack)
    local t = {}
    for _, e in ipairs(stack or {}) do t[#t + 1] = e.op end
    return table.concat(t, ",")
  end
  local function state(b) local u, r = hist(b); return ops(u) .. " | " .. ops(r) end
  local b, path = open_fixture()
  select_nth(b, 1); key(b, "b")
  chk("R15 an add: its entry waits to be undone", state(b) == "insert | ", state(b))
  key(b, "u")
  chk("R15 u of an add: the entry left the undo stack and an insert waits for <C-r>", state(b) == " | insert", state(b))
  redo(b)
  chk("R15 <C-r> of that add: the entry left the redo stack and an insert is back on the undo stack", state(b) == "insert | ", state(b))
  close(b, path)

  b, path = open_fixture()
  select_nth(b, 2); key(b, "dd")
  chk("R15 a delete: its entry waits to be undone", state(b) == "delete | ", state(b))
  key(b, "u")
  chk("R15 u of a delete: the entry left the undo stack and a delete waits for <C-r>", state(b) == " | delete", state(b))
  redo(b)
  chk("R15 <C-r> of that delete: the entry left the redo stack and a delete is back on the undo stack", state(b) == "delete | ", state(b))
  close(b, path)

  b, path = open_fixture()
  select_nth(b, 2); J.move_cell(b, 1); settle(b); CM.enter_command(b)
  chk("R15 a move: its entry waits to be undone", state(b) == "move | ", state(b))
  key(b, "u")
  chk("R15 u of a move: the entry left the undo stack and a move waits for <C-r>", state(b) == " | move", state(b))
  redo(b)
  chk("R15 <C-r> of that move: the entry left the redo stack and a move is back on the undo stack", state(b) == "move | ", state(b))
  close(b, path)
end

-- R16 a replay records what landed, not what was asked: the list clamps a move that has less room than the entry says
do
  local b, path = open_fixture()
  local before = sources(b)                                                  -- [1, 2, 3]
  select_nth(b, 1); J.move_cell(b, 2); settle(b); CM.enter_command(b)       -- [2, 3, 1], entry: cell 1 by +2
  select_nth(b, 3); J.move_cell(b, -1, true); settle(b); CM.enter_command(b)  -- [2, 1, 3], not recorded
  local mid = sources(b)
  key(b, "u")                                                                -- asked for two places back, has one
  chk("R16 u goes as far as the list allows", vim.deep_equal(sources(b), before), vim.inspect(sources(b)))
  redo(b)
  chk("R16 <C-r> repeats the one place that landed, not the two the entry first said", vim.deep_equal(sources(b), mid),
      vim.inspect(sources(b)))
  close(b, path)

  -- the same on the redo side: the entry that <C-r> leaves holds the place that landed
  b, path = open_fixture()
  select_nth(b, 1); J.move_cell(b, 2); settle(b); CM.enter_command(b)       -- [2, 3, 1], entry: cell 1 by +2
  key(b, "u")                                                                -- [1, 2, 3], redo: cell 1 by +2
  select_nth(b, 1); J.move_cell(b, 1, true); settle(b); CM.enter_command(b)  -- [2, 1, 3], not recorded
  mid = sources(b)
  redo(b)                                                                    -- asked for two places down, has one
  chk("R16 <C-r> goes as far as the list allows", vim.deep_equal(sources(b), { mid[1], mid[3], mid[2] }), vim.inspect(sources(b)))
  key(b, "u")
  chk("R16 u after it takes back the one place that landed", vim.deep_equal(sources(b), mid), vim.inspect(sources(b)))
  close(b, path)
end

-- R17 a replay whose answer comes twice (a second key after the 10 s wait of _settle, the first answer still on its way)
-- takes no other entry off the stack: an entry leaves its stack by identity
do
  local hist = CM._history_for_test or function() return false, false end
  local b, path = open_fixture()
  select_nth(b, 1); key(b, "b")                                              -- [1, new, 2, 3], undo: insert
  select_nth(b, 3); J.move_cell(b, -1); settle(b); CM.enter_command(b)      -- [1, 2, new, 3], undo: insert, move
  local cl = J._nb_client(NB.get(b))
  local real = cl.call
  local held = {}
  cl.call = function(self, m, params, cb)
    if m == "move_cell" then
      return real(self, m, params, function(err, res) held[#held + 1] = function() cb(err, res) end end)
    end
    return real(self, m, params, cb)
  end
  -- an api without _settle, and the count of operations in flight zeroed: the wait of _settle is over
  local api = setmetatable({ _settle = false }, { __index = J })
  local ok1, e1 = pcall(CM.undo_cell, b, api)
  J._cellops[b] = 0
  local ok2, e2 = pcall(CM.undo_cell, b, api)
  vim.wait(3000, function() return #held == 2 end, 10)
  cl.call = real
  chk("R17 two undo_cell calls with the first answer still on its way both send the move",
      ok1 and ok2 and #held == 2, vim.inspect({ ok1, e1, ok2, e2, #held }))
  for _, f in ipairs(held) do f() end
  settle(b)
  local u = hist(b)
  local names = {}
  for _, e in ipairs(u or {}) do names[#names + 1] = e.op end
  chk("R17 the second answer takes no other entry off the undo stack", table.concat(names, ",") == "insert",
      table.concat(names, ","))
  close(b, path)
end

-- ── 4. counts in edit mode ───────────────────────────────────────────────
do
  local p = vim.fn.tempname() .. ".ipynb"
  local f = io.open(p, "w")
  f:write('{"cells":[{"cell_type":"code","id":"c1","metadata":{},' ..
    '"source":"a1\\na2\\na3\\na4\\na5\\na6\\na7\\na8","execution_count":null,"outputs":[]}],' ..
    '"metadata":{"kernelspec":{"name":"python3","display_name":"P","language":"python"}},' ..
    '"nbformat":4,"nbformat_minor":5}')
  f:close()
  local buf = J.open(p)
  vim.wait(1200, function() return NB.get(buf) ~= nil end, 50)
  vim.api.nvim_set_current_buf(buf)
  local r = CM.ranges(buf)[1]
  CM.enter_edit(buf)
  vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
  local start = vim.api.nvim_win_get_cursor(0)[1]
  vim.cmd("normal 5j")
  local moved = vim.api.nvim_win_get_cursor(0)[1] - start
  chk("5j moves five lines inside a cell", moved == 5, "moved " .. moved)
  -- and the clamp still holds: a huge count stops at the cell's last line
  vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
  vim.cmd("normal 99j")
  local last = vim.api.nvim_win_get_cursor(0)[1]
  chk("a huge count still stops at the cell edge", last <= r.stop,
      ("landed on %d, cell ends at %d"):format(last, r.stop))
  os.remove(p)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ── cell boundaries survive edits that would break them ─────────────────
-- Separators are real lines, and sync_from_buffer pairs cells with the text
-- between them by position. Backspace at the start of a cell glued its first
-- line onto the separator, and :w then dropped a cell. tests/screen/cells/boundary_screen.sh
-- drives the real keys; this pins the guard itself.
do
  local b, path = open_fixture()
  local nb = NB.get(b)
  local function lines() return vim.api.nvim_buf_get_lines(b, 0, -1, false) end
  local r2 = CM.ranges(b)[2]
  vim.bo[b].modifiable = true
  -- what <BS> at the start of cell 2 does: join its first line onto the separator
  local sep = r2.start - 1
  vim.api.nvim_buf_set_lines(b, sep, sep + 2, false, { NB.CELL_SEP .. "print(2)" })
  J._guard_boundaries(nb)
  local l = lines()
  chk("a separator glued to a cell's first line is split back",
      l[sep + 1] == NB.CELL_SEP and l[sep + 2] == "print(2)", vim.inspect(l))
  nb:sync_from_buffer()
  chk("and every cell keeps its own source", sources(b)[2] == "print(2)" and #sources(b) == 3,
      vim.inspect(sources(b)))

  -- what dj from cell 1's last line does: delete it and the separator below
  local before = lines()
  local r1 = CM.ranges(b)[1]
  vim.api.nvim_buf_set_lines(b, r1.stop - 1, r1.stop + 1, false, {})
  local notes = {}
  local real = vim.notify
  vim.notify = function(m) notes[#notes + 1] = m end
  local reverted = J._guard_boundaries(nb)
  vim.notify = real
  chk("a deleted separator is reverted", reverted and vim.deep_equal(lines(), before),
      vim.inspect(lines()))
  chk("with a message saying why", #notes == 1 and notes[1]:find("merged or split", 1, true) ~= nil)

  -- the check runs on every keystroke, so it has to stay cheap on a big notebook
  local big = {}
  for i = 1, 400 do
    for j = 1, 10 do big[#big + 1] = ("x%d_%d = %d"):format(i, j, j) end
    if i < 400 then big[#big + 1] = NB.CELL_SEP end
  end
  vim.api.nvim_buf_set_lines(b, 0, -1, false, big)
  nb._good = nil   -- take the big buffer as the new baseline
  J._guard_boundaries(nb)
  -- each call timed too: a mean far above the median is the thread switched out, not a slower path
  local each = {}
  local t0 = vim.uv.hrtime()
  for i = 1, 50 do
    local c0 = vim.uv.hrtime()
    J._guard_boundaries(nb)
    each[i] = (vim.uv.hrtime() - c0) / 1e6
  end
  local ms = (vim.uv.hrtime() - t0) / 1e6 / 50
  table.sort(each)
  -- (the 2 ms of the M3 Max it was set on, held at this machine's speed: times the run's machine factor; on a GitHub
  -- runner a mean within 3 times that is reported, not failed: machine_factor.lua M.report)
  local MF = dofile((vim.env.JNV_REPO or vim.fn.getcwd()) .. "/tests/lib/suite/machine_factor.lua")
  io.write(("  the boundary check on a 4400-line notebook: %.3f ms (limit %.2f ms%s; a call: min %.3f, median %.3f,"
    .. " max %.3f ms)\n"):format(ms, MF.limit(2), MF.note(), each[1], (each[25] + each[26]) / 2, each[50]))
  chk("the boundary check on a 4400-line notebook costs under 2ms",
      ms < MF.limit(2) or MF.report("the boundary check on a 4400-line notebook", ms, MF.limit(2), { unit = " ms" }),
      ("%.2f ms, limit %.2f ms%s"):format(ms, MF.limit(2), MF.note()))
  os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
end

-- A source line that reads exactly like a separator was one: opening and
-- saving such a notebook split the cell in two and moved every later cell's
-- source onto the next id.
do
  local path = vim.fn.tempname() .. ".ipynb"
  local src1 = "a = 1\n" .. NB.CELL_SEP .. "\nb = 2\n" .. NB.OUT_SEP .. "  "
  local f = io.open(path, "w")
  f:write(vim.json.encode({ cells = {
    { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = src1, execution_count = vim.NIL, outputs = {} },
    { cell_type = "code", id = "c2", metadata = vim.empty_dict(), source = "x = 2", execution_count = vim.NIL, outputs = {} },
  }, metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } },
    nbformat = 4, nbformat_minor = 5 }))
  f:close()
  local b = J.open(path)
  vim.wait(1500, function() return NB.get(b) ~= nil end, 50)
  vim.api.nvim_set_current_buf(b)
  vim.cmd("w")
  local saved = vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
  local got = {}
  for _, c in ipairs(saved.cells) do
    got[#got + 1] = c.id .. "=" .. (type(c.source) == "table" and table.concat(c.source) or c.source)
  end
  chk("a source line that reads like a separator stays in its cell through open and :w",
      vim.deep_equal(got, { "c1=" .. src1, "c2=x = 2" }), vim.inspect(got))
  os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
end

-- ── 5. notebook keymaps must survive a later buffer-local binder ─────────
-- We attach during BufReadCmd; plugins that map the same keys buffer-locally
-- on FileType land afterwards and win. LazyVim's treesitter-textobjects takes
-- ]c and [c that way, so the documented next/prev-cell motions silently did
-- nothing in the most common setup.
do
  local b, path = open_fixture()
  -- stand in for treesitter-textobjects binding on FileType, right after us
  vim.keymap.set("n", "]c", function() end,
    { buffer = b, desc = "IMPOSTOR Next Class Start" })
  vim.keymap.set("n", "[c", function() end,
    { buffer = b, desc = "IMPOSTOR Prev Class Start" })
  vim.wait(700)   -- let the deferred re-bind run
  local function desc_of(lhs)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(b, "n")) do
      if m.lhs == lhs then return m.desc end
    end
  end
  chk("]c is jupynvim's after a later binder takes it",
      desc_of("]c") == "Next cell", tostring(desc_of("]c")))
  chk("[c is jupynvim's after a later binder takes it",
      desc_of("[c") == "Prev cell", tostring(desc_of("[c")))
  -- and it really moves between cells
  local r2 = CM.ranges(b)[2]
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.cmd("normal ]c")
  vim.wait(300)
  chk("]c jumps into the next cell",
      vim.api.nvim_win_get_cursor(0)[1] >= r2.start + 1,
      ("landed on %d, cell 2 starts at %d"):format(
        vim.api.nvim_win_get_cursor(0)[1], r2.start + 1))
  os.remove(path); pcall(vim.api.nvim_buf_delete, b, { force = true })
end

-- ── 6. output cap and render memo ────────────────────────────────────────
-- A notebook storing a 420KB `!tree` dump made Notebook:to_lines cost 27ms,
-- and the LSP diagnostic/didChange paths call it dozens of times per keystroke.
-- Measured on the user's notebook before this: 2535 calls in 74s of IDLE time,
-- 97% of wall clock, nvim pegged at 99.4% CPU with the cmdline input-dead.
do
  local big = {}
  for i = 1, 20000 do big[i] = "\27[38;5;33mline " .. i .. "\27[0m" end
  local cell = { id = "big", cell_type = "code",
                 outputs = { { output_type = "stream", text = table.concat(big, "\n") } } }

  CM = CM  -- keep luacheck quiet
  local NBm = require("jupynvim.notebook")
  NBm.max_output_lines = 500

  local l = NBm.output_lines(cell)
  chk("output is capped to its first max_output_lines lines, a marker and the last 5",
      #l == 506 and l[500]:find("line 500", 1, true) ~= nil, tostring(#l))
  local marks = 0
  for _, x in ipairs(l) do if x:find("hidden", 1, true) then marks = marks + 1 end end
  chk("exactly one truncation marker (no double-truncation)", marks == 1, marks .. " markers")
  chk("the head is kept", l[1]:find("line 1", 1, true) ~= nil, l[1])
  chk("the end is kept, so a log still shows how it finished",
      l[#l]:find("line 20000", 1, true) ~= nil, l[#l])
  chk("ANSI escapes are stripped from what is shown",
      l[1]:find("\27", 1, true) == nil, vim.inspect(l[1]))

  -- The cap must apply BEFORE the expensive passes. A FRESH cell table each
  -- iteration so the memo cannot serve it - this measures the build itself,
  -- which is what runs on every real edit.
  local t0 = vim.uv.hrtime()
  for _ = 1, 5 do
    NBm.output_lines({ id = "big", cell_type = "code",
      outputs = { { output_type = "stream", text = cell.outputs[1].text } } })
  end
  local build = (vim.uv.hrtime() - t0) / 1e6 / 5
  -- (15 ms on the M3 Max it was set on, held at this machine's speed; on a GitHub runner within 3 times that is
  -- reported, not failed)
  local MF = dofile((vim.env.JNV_REPO or vim.fn.getcwd()) .. "/tests/lib/suite/machine_factor.lua")
  io.write(("  uncached render of the 20,000-line stream: %.1f ms per build (limit %.1f ms%s)\n")
    :format(build, MF.limit(15), MF.note()))
  chk("uncached render is cheap: cap applied BEFORE the ANSI/CR passes",
      build < MF.limit(15) or MF.report("uncached render is cheap (a build of the capped 20,000-line stream)", build,
        MF.limit(15), { unit = " ms" }),
      ("%.1f ms per build, limit %.1f ms%s (was ~27ms when capped after)"):format(build, MF.limit(15), MF.note()))

  -- memo: repeat calls must not redo the work, and must invalidate on change
  local first = NBm.output_lines(cell)
  chk("repeat render is served from cache", NBm.output_lines(cell) == first)
  cell.outputs[1].text = cell.outputs[1].text .. "\nline 20001"
  local after = NBm.output_lines(cell)
  chk("cache invalidates when a stream output grows", after ~= first)
  chk("and the new tail is visible",
      after[#after]:find("line 20001", 1, true) ~= nil, after[#after])

  -- expanding shows everything
  cell._output_expanded = true
  chk("expand shows the full output", #NBm.output_lines(cell) > 20000,
      tostring(#NBm.output_lines(cell)))
  cell._output_expanded = nil
  chk("collapse returns to the cap", #NBm.output_lines(cell) == 506)

  -- 0 disables the cap entirely
  NBm.max_output_lines = 0
  chk("max_output_lines = 0 disables the cap", #NBm.output_lines(cell) > 20000)
  NBm.max_output_lines = 500
end

-- ── 6b. colored outputs cost what plain ones do ────────────────────────
-- An escape sequence in an output is removed by the output builder
-- (lua/jupynvim/notebook/outtext.lua): the library's, on a worker thread, or
-- the Lua one that answers while a job runs. The cap still applies before any
-- work on the rows that do not show.
do
  local NBm = require("jupynvim.notebook")
  local OT = require("jupynvim.notebook.outtext")
  NBm.max_output_lines = 500
  local E = "\27"
  local hr = vim.uv.hrtime
  local function best_of(n, f)
    local best = math.huge
    for _ = 1, n do best = math.min(best, f()) end
    return best
  end
  -- The best of n samples; when that is over `limit`, up to 11 more, 300 ms apart, until one is within it (the release
  -- gate of native_spec D8). A busy host only makes a sample slower, and a stall of the whole machine passes within
  -- seconds: in the run of this spec that jitguard_spec J4 makes beside other sections on a 3-vCPU CI VM every one of
  -- the 7 samples of B2c read 12.75 ms where this spec's own section had read 2.44 ms minutes before, and B2 right
  -- before it was under 5 ms. A builder that is slow is slow in every sample, and fails.
  local function best_until(n, f, limit)
    local best = best_of(n, f)
    for _ = 1, 11 do
      if best <= limit then break end
      vim.wait(300)
      best = math.min(best, f())
    end
    return best
  end
  local big = {}
  for i = 1, 20000 do big[i] = E .. "[38;5;33mline " .. i .. E .. "[0m" end
  local text = table.concat(big, "\n")
  big = nil
  -- (5 ms on the M3 Max they were set on, held at the run's machine factor, tests/lib/suite/machine_factor.lua; on a
  -- GitHub runner a time within 3 times that is reported, not failed: the ubuntu runner read B2 at 26.5 ms and B2c at
  -- 19.1 ms beside other sections at a factor of 1.65, where earlier runs read 1.4 to 3.5 ms, and the macOS runner B2c
  -- at 7.9 ms at about 4.2)
  local MF = dofile((vim.env.JNV_REPO or vim.fn.getcwd()) .. "/tests/lib/suite/machine_factor.lua")
  local LIM = MF.limit(5)

  -- B2: the 20,000-row colored stream by the Lua builder (the library not asked)
  OT._force("fallback")
  local lua_ms = best_until(7, function()
    local c = { id = "big", cell_type = "code", outputs = { { output_type = "stream", text = text } } }
    local t0 = hr()
    NBm.output_lines(c)
    return (hr() - t0) / 1e6
  end, LIM)
  OT._force(nil)
  io.write(("  B2 Lua builder, uncached colored stream: %.2f ms (limit %g ms%s)\n"):format(lua_ms, LIM, MF.note()))
  chk("B2 the Lua builder makes the rows of the colored 20,000-row stream in at most 5 ms",
      lua_ms <= LIM or MF.report("B2 the Lua builder's rows of the colored 20,000-row stream", lua_ms, LIM, { unit = " ms" }),
      ("%.2f ms, limit %g ms%s"):format(lua_ms, LIM, MF.note()))

  -- B2c: the same lines as one execute_result, which used to keep its escapes
  local want = {}
  for i = 1, 500 do want[i] = "  line " .. i end
  want[501] = "  \u{22EF} 19495 lines hidden (20000 total)"
  for i = 1, 5 do want[501 + i] = "  line " .. (19995 + i) end
  local got
  OT._force("fallback")
  local res_ms = best_until(7, function()
    local c = { id = "bigr", cell_type = "code",
                outputs = { { output_type = "execute_result", data = { ["text/plain"] = text }, metadata = {} } } }
    local t0 = hr()
    got = NBm.output_lines(c)
    return (hr() - t0) / 1e6
  end, LIM)
  OT._force(nil)
  io.write(("  B2c Lua builder, uncached colored result: %.2f ms (limit %g ms%s)\n"):format(res_ms, LIM, MF.note()))
  chk("B2c a colored 20,000-row result under the cap builds in at most 5 ms",
      res_ms <= LIM or MF.report("B2c a colored 20,000-row result under the cap", res_ms, LIM, { unit = " ms" }),
      ("%.2f ms, limit %g ms%s"):format(res_ms, LIM, MF.note()))
  chk("B2c its lines are the escape-stripped lines of the build before this change",
      vim.deep_equal(got, want), ("%d lines, first %s"):format(#got, vim.inspect(got[1])))
  local nul = 0
  for _, l in ipairs(got) do if l == "\0" then nul = nul + 1 end end
  chk("B2c and no placeholder line is left", nul == 0, tostring(nul))

  -- B2d (AN-07), the part about a cell: a 50 MB colored stream, its record arrived
  local N = 2000000
  local rows, parts, k = {}, {}, 0
  for i = 1, N do
    rows[i] = E .. "[3" .. (i % 8) .. "mrow " .. i .. " text" .. E .. "[0m"
    if i % 4096 == 0 then k = k + 1; parts[k] = table.concat(rows, "\n", i - 4095, i) end
  end
  local rest = k * 4096 + 1
  if rest <= N then k = k + 1; parts[k] = table.concat(rows, "\n", rest, N) end
  rows = nil
  local huge = table.concat(parts, "\n")
  parts = nil
  collectgarbage()
  chk("B2d the stream is 50 MB or more", #huge >= 50e6, tostring(#huge))
  local outs = { { output_type = "stream", text = huge } }
  local c0 = { id = "huge", cell_type = "code", outputs = outs }
  OT._wait_ready(10000)
  NBm.prefetch(c0)
  local arrived = OT.await(30000)
  chk("B2d the window record of the 50 MB stream arrives", arrived == true and OT.native_ready())
  -- a new cell table over the same outputs: no memo, the record is the output's
  local build_ms = best_of(5, function()
    local c = { id = "huge", cell_type = "code", outputs = outs }
    local t0 = hr()
    local l = NBm.output_lines(c)
    local dt = (hr() - t0) / 1e6
    assert(#l == 506 and l[1] == "  row 1 text" and l[506] == "  row " .. N .. " text", "rows " .. #l)
    return dt
  end)
  io.write(("  B2d uncached output_lines of the 50 MB stream with its record: %.3f ms\n"):format(build_ms))
  chk("B2d uncached output_lines of the 50 MB stream (record arrived) takes at most 2 ms", build_ms <= 2, ("%.3f ms"):format(build_ms))
  local s0, f0 = OT._stats.submits, OT._stats.fallback_docs
  local c1 = { id = "huge", cell_type = "code", outputs = outs }
  NBm.output_lines(c1)
  c1._widget_rev = (c1._widget_rev or 0) + 1   -- the memo goes, the output stays
  local again = NBm.output_lines(c1)
  chk("B2d a build after a memo invalidation that leaves the output alone: 0 submits, 0 Lua builder docs",
      OT._stats.submits == s0 and OT._stats.fallback_docs == f0 and #again == 506,
      ("%d submits, %d docs"):format(OT._stats.submits - s0, OT._stats.fallback_docs - f0))
  huge, outs, c0, c1 = nil, nil, nil, nil
  collectgarbage()
  collectgarbage()
end

-- ── 7. what the cap's marker says ────────────────────────────────────────
-- The newline that ends a print's last line was counted as a line of its
-- own. 1000 printed lines read "501 lines hidden (1001 total)" while 502 were
-- hidden, and exactly 500 were cut. The trim over several outputs counted
-- rows, so a stream's marker that hid 501 lines counted as one. A cut now
-- keeps the first N lines and the last 5, the way VS Code cuts an output.
do
  local NBm = require("jupynvim.notebook")
  NBm.max_output_lines = 500
  local function printed(n, fmt)
    local t = {}
    for i = 1, n do t[i] = (fmt or "line %d"):format(i) .. "\n" end
    return table.concat(t)
  end
  local function stream(text) return { output_type = "stream", name = "stdout", text = text } end
  local function rows(...) return NBm.output_lines({ id = "x", cell_type = "code", outputs = { ... } }) end
  local function markers(l)
    local m = {}
    for i, x in ipairs(l) do if x:find("lines hidden", 1, true) then m[#m + 1] = i .. ": " .. x end end
    return m
  end
  local M_ = "  \u{22EF} "

  local l = rows(stream(printed(1000)))
  chk("1000 printed lines show the first 500, a marker and the last 5", #l == 506, #l .. " rows")
  chk("the marker counts the lines it hides, of the lines printed",
      l[501] == M_ .. "495 lines hidden (1000 total)", l[501])
  chk("and hides just those", l[500] == "  line 500" and l[502] == "  line 996" and l[506] == "  line 1000",
      ("%s | %s | %s"):format(l[500], l[502], tostring(l[506])))
  chk("the marker names no key, which render adds", not l[501]:find("leader", 1, true))

  l = rows(stream(printed(500)))
  chk("500 printed lines show uncut", #l == 500 and #markers(l) == 0, #l .. " rows")
  l = rows(stream(printed(506)))
  chk("so do 506, where a cut would hide a single line", #l == 506 and #markers(l) == 0, #l .. " rows")
  l = rows(stream(printed(507)))
  chk("507 lines hide 2", #l == 506 and l[501] == M_ .. "2 lines hidden (507 total)", l[501])

  l = rows({ output_type = "execute_result", data = { ["text/plain"] = printed(1000) } })
  chk("a long result counts the same way", #l == 506 and l[501] == M_ .. "495 lines hidden (1000 total)", l[501])

  local tb = {}
  for i = 1, 20 do tb[i] = "tb " .. i end
  l = rows(stream(printed(1000)), { output_type = "error", ename = "E", evalue = "boom", traceback = tb })
  chk("a print then an error show one marker", #l == 506 and #markers(l) == 1, #markers(l) .. " markers")
  chk("counting the lines the print's own marker hid",
      l[501] == M_ .. "516 lines hidden (1021 total)", l[501])
  chk("the error's end is kept", l[506] == "  tb 20" and l[502] == "  tb 16", ("%s | %s"):format(l[502], l[506]))

  -- Blank lines at the very end never show, so they are not lines to count.
  l = rows(stream(printed(600) .. string.rep("\n", 400)))
  chk("trailing blank lines with nothing after them are not counted",
      #l == 506 and l[501] == M_ .. "95 lines hidden (600 total)" and l[506] == "  line 600",
      ("%s | %s"):format(l[501], tostring(l[506])))
  l = rows(stream(printed(1000) .. "\n"))
  chk("nor is the blank line a closing print() leaves", l[501] == M_ .. "495 lines hidden (1000 total)", l[501])
  l = rows(stream(printed(1000) .. "\n\n"), { output_type = "execute_result", data = { ["text/plain"] = "x" } })
  chk("blank lines with more output after them show, and count",
      #l == 506 and l[501] == M_ .. "498 lines hidden (1003 total)"
      and l[504] == "  " and l[505] == "  " and l[506] == "  x",
      ("%s | %q %q %q"):format(l[501], tostring(l[504]), tostring(l[505]), tostring(l[506])))

  l = rows(stream(printed(10, "pre %d")), stream(printed(1000)))
  chk("a short print before a long one", #l == 506 and #markers(l) == 1
      and l[501] == M_ .. "505 lines hidden (1010 total)", table.concat(markers(l), " / "))

  -- a cell's own number of lines, <leader>nl
  local c = { id = "y", cell_type = "code", _output_limit = 100, outputs = { stream(printed(1000)) } }
  l = NBm.output_lines(c)
  chk("a cell's own number shows its first lines, a marker and the last 5", #l == 106
      and l[100] == "  line 100" and l[101] == M_ .. "895 lines hidden (1000 total)" and l[106] == "  line 1000",
      ("%d rows, %s"):format(#l, tostring(l[101])))
  c._output_limit = 2000
  chk("a number past the output's length shows all of it", #NBm.output_lines(c) == 1000)
  NBm.max_output_lines = 0
  c._output_limit = 100
  chk("and it applies with the cap turned off", #NBm.output_lines(c) == 106)

  NBm.max_output_lines = 2
  l = rows(stream(printed(8)))
  chk("a small cap never hides a single line behind a marker", #l == 8 and #markers(l) == 0, #l .. " rows")
  l = rows(stream(printed(9)))
  chk("and says 2 hidden when it cuts", #l == 8 and l[3] == M_ .. "2 lines hidden (9 total)", tostring(l[3]))
  NBm.max_output_lines = 500
end

if fails == 0 then
  io.write("\nALL CELL-OPS CHECKS PASSED\n")
else
  io.write(("\nCELL-OPS: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
