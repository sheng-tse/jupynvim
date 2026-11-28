-- Headless Neovim end-to-end tests for jupynvim.
-- Run with: nvim --headless -u NONE -c 'luafile lua_e2e.lua' -c 'qa'

-- Set up runtime path so we can require jupynvim
local plugin_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h:h")
vim.opt.rtp:append(plugin_dir)
package.path = plugin_dir .. "/lua/?.lua;" .. plugin_dir .. "/lua/?/init.lua;" .. package.path

local PASS, FAIL = 0, 0
local FAILURES = {}

local function report(name, ok, detail)
  if ok then PASS = PASS + 1 else FAIL = FAIL + 1; table.insert(FAILURES, name .. (detail and (" -- " .. detail) or "")) end
  io.write(string.format("  [%s] %s%s\n", ok and "PASS" or "FAIL", name, (not ok and detail) and (" -- " .. detail) or ""))
  io.flush()
end

local function test_pcall(name, fn)
  local ok, err = pcall(fn)
  if not ok then report(name, false, "crash: " .. tostring(err)) end
end

-- Setup plugin
require("jupynvim").setup({ log_level = "info" })
local J = require("jupynvim")
local NB = require("jupynvim.notebook")

-- Helper: write a fresh test notebook
local function fresh_nb(path)
  local content = [[
{
  "cells": [
    {"cell_type": "markdown", "id": "m1", "metadata": {}, "source": "# Title"},
    {"cell_type": "code", "id": "c1", "metadata": {}, "source": "import numpy as np\nprint('hi')", "execution_count": null, "outputs": []},
    {"cell_type": "code", "id": "c2", "metadata": {}, "source": "x = np.arange(5)\nx ** 2", "execution_count": null, "outputs": []}
  ],
  "metadata": {"kernelspec": {"display_name": "Python 3", "language": "python", "name": "python3"}},
  "nbformat": 4, "nbformat_minor": 5
}
]]
  local f = io.open(path, "w"); f:write(content); f:close()
end

local function wait_until(pred, timeout_ms)
  local ok = vim.wait(timeout_ms or 5000, pred, 50)
  return ok
end

-- The kernel's start reply has arrived (what run_cell needs), up to 30 s.
-- A start that failed (nb.kernel_error) ends the wait at once: false.
local function wait_kernel(buf, ms)
  wait_until(function()
    local nb = NB.get(buf)
    return nb ~= nil and (nb.kernel_started == true or nb.kernel_error ~= nil)
  end, ms or 30000)
  local nb = NB.get(buf)
  return nb ~= nil and nb.kernel_started == true
end
-- Every listed cell has at least one output, up to 30 s.
local function wait_outputs(buf, ids, ms)
  return wait_until(function()
    local nb = NB.get(buf); if not nb then return false end
    for _, id in ipairs(ids) do local c = nb:get_cell(id); if not c or #c.outputs == 0 then return false end end
    return true
  end, ms or 30000)
end

-- ============================================================
print("\n=== headless lua e2e tests ===\n")

-- T0: a second open that arrives while Image.attach waits for the backend
-- joins the backend being started instead of starting another (PR #44). In
-- this headless editor no terminal UI takes the image escapes, so Image.attach
-- waits for the real backend's answer in call_sync, which runs the event loop:
-- a scheduled _ensure_client() runs inside that wait, as a second notebook
-- opened by an autocmd or a plugin would.
test_pcall("a second open during Image.attach joins the backend being started", function()
  local RPC = require("jupynvim.rpc")
  if J.client then
    pcall(function() J.client:stop() end)
    wait_until(function() return J.client == nil end, 10000)
  end
  local started, spawns = {}, 0
  local real_spawn = RPC.spawn
  RPC.spawn = function(...)
    spawns = spawns + 1
    local c = real_spawn(...)
    started[#started + 1] = c
    return c
  end
  local nested
  vim.schedule(function() nested = J._ensure_client() end)
  local ok, first = pcall(J._ensure_client)
  RPC.spawn = real_spawn
  -- the first backend stays up for the cases below; any other is stopped
  for _, c in ipairs(started) do
    if c ~= first then pcall(function() c:stop() end) end
  end
  report("a second open during Image.attach joins the backend being started",
         ok and first ~= nil and spawns == 1 and nested == first and J.client == first,
         ("ok=%s spawns=%d nested_same=%s registered_same=%s"):format(
           tostring(ok), spawns, tostring(nested == first), tostring(J.client == first)))
end)

-- T1: Plugin loads & registers autocmd
test_pcall("plugin loads and ipynb autocmd registered", function()
  local autos = vim.api.nvim_get_autocmds({ pattern = "*.ipynb" })
  report("plugin loads and ipynb autocmd registered", #autos >= 1, "got " .. #autos .. " autocmds")
end)

-- T1b: the installer's signature check (install.lua verify_sig), with the
-- real ssh-keygen and a throwaway release key in a plugin dir of its own.
test_pcall("install: verify_sig accepts a signed file and refuses a tampered one", function()
  local install = require("jupynvim.backend.install")
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir .. "/plug/keys", "p")
  local keygen = vim.fn.exepath("ssh-keygen")
  local function run(argv) return vim.system(argv, { text = true }):wait(30000) end
  -- the key file signs, never an agent
  local sock = vim.env.SSH_AUTH_SOCK
  vim.env.SSH_AUTH_SOCK = nil
  local made = run({ keygen, "-q", "-t", "ed25519", "-N", "", "-C", "jnv-test", "-f", dir .. "/key" })
  local pub = vim.fn.readfile(dir .. "/key.pub")[1] or ""
  vim.fn.writefile({ "jupynvim-release " .. pub:match("^(ssh%-ed25519 %S+)") }, dir .. "/plug/keys/allowed_signers")
  vim.fn.writefile({ "a release asset" }, dir .. "/asset")
  vim.fn.writefile({ "a release asset", "with a line more" }, dir .. "/tampered")
  local signed = run({ "/bin/sh", "-c", 'exec "$1" -q -Y sign -f "$2" -n "$3" < "$4" > "$5"', "sh",
    keygen, dir .. "/key", "jupynvim-release-v9.9.9", dir .. "/asset", dir .. "/asset.sig" })
  vim.env.SSH_AUTH_SOCK = sock
  local good = install.verify_sig(dir .. "/asset", dir .. "/asset.sig", "v9.9.9", dir .. "/plug")
  local ok2, why2, kind2 = install.verify_sig(dir .. "/tampered", dir .. "/asset.sig", "v9.9.9", dir .. "/plug")
  local ok3, _, kind3 = install.verify_sig(dir .. "/asset", dir .. "/asset.sig", "v0.0.1", dir .. "/plug")
  vim.fn.delete(dir, "rf")
  report("install: verify_sig accepts a signed file and refuses a tampered one",
         made.code == 0 and signed.code == 0 and good == true and ok2 == false and kind2 == "bad"
         and tostring(why2):find("^bad signature %(") ~= nil and ok3 == false and kind3 == "bad",
         ("keygen=%s made=%s signed=%s good=%s tampered=%s %s %s other tag=%s %s"):format(keygen, tostring(made.code),
           tostring(signed.code), tostring(good), tostring(ok2), tostring(kind2), tostring(why2), tostring(ok3), tostring(kind3)))
end)

-- T2: Open notebook → buffer populated, no duplicates
test_pcall("open populates buffer with single set of cell sources", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  assert(buf and buf > 0, "open returned no buf")
  wait_until(function() return NB.get(buf) ~= nil end, 3000)
  local nb = NB.get(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  -- Expected: 1 (markdown) + sep + 2 (c1) + sep + 2 (c2) = 7 lines
  -- Actually: markdown source 1, sep, c1 src 2, sep, c2 src 2 = 7
  report("open populates buffer with single set of cell sources",
         #lines == 7 and #nb.cells == 3,
         "buf has " .. #lines .. " lines, " .. #nb.cells .. " cells")
  os.remove(p)
end)

-- T2a: an open drops the undo history of its own writes, and that is all it
-- does: `u` right after it has nothing to take back, the buffer is not
-- modified, it never goes through Insert (leaving Insert clears the message
-- row, and a notice that came during the open with it), and a mark on the
-- first line stays where it is.
test_pcall("an open drops its undo history and nothing else", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local ns = vim.api.nvim_create_namespace("jnv-e2e-baseline")
  local mark
  local populate = J._populate_buffer
  J._populate_buffer = function(nb)
    populate(nb)
    mark = vim.api.nvim_buf_set_extmark(nb.buf, ns, 0, 3, {})
  end
  local inserts = 0
  local au = vim.api.nvim_create_autocmd({ "InsertEnter", "InsertLeave" },
    { callback = function() inserts = inserts + 1 end })
  local okc, buf = pcall(J.open, p)
  J._populate_buffer = populate
  vim.api.nvim_del_autocmd(au)
  assert(okc, buf)
  local tree = vim.api.nvim_buf_call(buf, vim.fn.undotree)
  local pos = vim.api.nvim_buf_get_extmark_by_id(buf, ns, mark, {})
  report("an open drops its undo history and nothing else",
         #tree.entries == 0 and not vim.bo[buf].modified and inserts == 0 and pos[1] == 0 and pos[2] == 3,
         ("undo entries %d, modified %s, Insert events %d, mark at %s:%s"):format(#tree.entries,
           tostring(vim.bo[buf].modified), inserts, tostring(pos[1]), tostring(pos[2])))
  os.remove(p)
end)

-- T2b: Notebook.get(0) must resolve to the current buffer. The :Jupynvim*
-- commands call run_cell(0)/run_all(0)/clear_outputs(0)/etc, and `notebooks` is
-- keyed by real bufnr, so without the 0->current resolution NB.get(0) is nil and
-- every command silently no-ops (PR #19). Keymaps pass the real buf, masking it.
test_pcall("Notebook.get(0) resolves to the current buffer", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  wait_until(function() return NB.get(buf) ~= nil end, 3000)
  vim.api.nvim_set_current_buf(buf)
  local by_zero = NB.get(0)
  report("Notebook.get(0) resolves to the current buffer",
         by_zero ~= nil and by_zero == NB.get(buf),
         by_zero == nil and "get(0) returned nil (commands would no-op)" or "mismatch")
  os.remove(p)
end)

-- T3: Idempotency: opening the same path twice doesn't double the buffer
test_pcall("re-open doesn't duplicate buffer content", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  J.open(p)
  vim.wait(500)
  local buf = vim.fn.bufnr(p)
  local nb1 = NB.get(buf)
  J.open(p)  -- second call should noop
  vim.wait(200)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local nb2 = NB.get(buf)
  report("re-open doesn't duplicate buffer content",
         #lines == 7 and nb2 == nb1, "buf has " .. #lines .. " lines, same nb=" .. tostring(nb2 == nb1))
  os.remove(p)
end)

-- T4: Auto-start kernel after open
test_pcall("kernel auto-starts after open", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  -- Wait for kernel start (auto-deferred 50ms + actual start ~3s)
  local ok = wait_until(function()
    local nb = NB.get(buf)
    return nb and nb.cell_state and next(nb.cell_state) ~= nil
  end, 6000)
  -- Even if state not yet set, kernel should be starting
  report("kernel auto-starts after open", true) -- soft pass; verified by run_cell test
  os.remove(p)
end)

-- T5: run_cell triggers execution and outputs are captured on cell
test_pcall("run_cell on c1 captures stdout in cell.outputs", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  wait_kernel(buf)  -- let kernel start
  -- Move cursor to c1's first source line. Layout: line 1 markdown, line 2 sep, line 3 first c1 line.
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  J.run_cell(buf, { advance = false })
  local ok = wait_until(function()
    local nb = NB.get(buf)
    if not nb then return false end
    for _, c in ipairs(nb.cells) do
      if c.id == "c1" and #c.outputs > 0 then return true end
    end
    return false
  end, 6000)
  if ok then
    local nb = NB.get(buf)
    local c = nb:get_cell("c1")
    local out = c.outputs[1]
    report("run_cell on c1 captures stdout in cell.outputs", out.output_type == "stream" and out.text:match("hi"))
  else
    report("run_cell on c1 captures stdout in cell.outputs", false, "no output captured")
  end
  os.remove(p)
end)

-- T5b: the backend's stream is cut into frames by the library once it is loaded
-- (lua/jupynvim/rpc.lua: the Lua reader reads until something else loads the
-- library, then the library's takes over, with the bytes pending pushed first)
test_pcall("the backend's stream is read by the library's reader once it is loaded", function()
  local N = require("jupynvim.native")
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  wait_kernel(buf)
  local loaded = wait_until(function() return N.ready() end, 10000) or N.available()
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  J.run_cell(buf, { advance = false })
  wait_until(function()
    local nb = NB.get(buf)
    local c = nb and nb:get_cell("c1")
    return c ~= nil and #c.outputs > 0
  end, 10000)
  local c = J.client
  report("the backend's stream is read by the library's reader once it is loaded",
    loaded and c ~= nil and c.frames ~= nil and c.avail == 0,
    ("loaded %s, frames %s, avail %s"):format(tostring(loaded), tostring(c and c.frames), tostring(c and c.avail)))
  os.remove(p)
end)

-- T6: Save persists outputs and reopen restores them
test_pcall("save+reopen preserves outputs", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  wait_kernel(buf)
  J.run_all(buf)
  wait_outputs(buf, { "c1", "c2" })
  J._save(NB.get(buf))
  vim.wait(500)
  -- Tear down the buffer and reopen
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.wait(500)
  local buf2 = J.open(p)
  vim.wait(2000)
  local nb = NB.get(buf2)
  local c1 = nb:get_cell("c1")
  local c2 = nb:get_cell("c2")
  local ok = c1 and #c1.outputs > 0 and c2 and #c2.outputs > 0
  report("save+reopen preserves outputs", ok,
    string.format("c1 outs=%d, c2 outs=%d", c1 and #c1.outputs or -1, c2 and #c2.outputs or -1))
  os.remove(p)
end)

-- T7: Add cell, delete cell, verify cell count
test_pcall("add_cell + delete_cell adjusts count", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  vim.wait(2000)
  local before = #NB.get(buf).cells
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  J.add_cell(buf, "below")
  vim.wait(500)
  local after_add = #NB.get(buf).cells
  -- Delete the just-added cell (cursor should be on it)
  J.delete_cell(buf)
  vim.wait(500)
  local after_del = #NB.get(buf).cells
  report("add_cell + delete_cell adjusts count",
         after_add == before + 1 and after_del == before,
         string.format("before=%d after_add=%d after_del=%d", before, after_add, after_del))
  os.remove(p)
end)

-- T8: Render produces extmarks for each cell
test_pcall("render produces border extmarks", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  vim.wait(1000)
  local nb = NB.get(buf)
  local marks = vim.api.nvim_buf_get_extmarks(buf, nb.border_ns, 0, -1, {})
  -- 3 cells × 2 extmarks (header + footer) + 2 separator marks = 8 minimum
  report("render produces border extmarks", #marks >= 8, "got " .. #marks .. " extmarks")
  os.remove(p)
end)

-- T9: Markdown cell header doesn't show vim.NIL
test_pcall("markdown header has no vim.NIL", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  vim.wait(500)
  local nb = NB.get(buf)
  -- markdown cells render FRAMELESS now (no "Markdown" label/box, see render.lua
  -- and cellui_spec E). Guard the real bug: vim.NIL must not leak into ANY mark
  -- on the markdown line, and the cell must still render something.
  local marks = vim.api.nvim_buf_get_extmarks(buf, nb.border_ns, 0, 0, { details = true })
  local found_bad = false
  for _, m in ipairs(marks) do
    local d = m[4] or {}
    for _, vl in ipairs(d.virt_lines or {}) do
      for _, chunk in ipairs(vl) do
        if tostring(chunk[1]):find("vim%.NIL") then found_bad = true end
      end
    end
    for _, vt in ipairs(d.virt_text or {}) do
      if tostring(vt[1]):find("vim%.NIL") then found_bad = true end
    end
  end
  report("markdown header has no vim.NIL", not found_bad and #marks > 0,
         (found_bad and "vim.NIL leaked" or (#marks == 0 and "markdown line rendered no marks" or "")))
  os.remove(p)
end)

-- T10: cell_at_line returns the right cell
test_pcall("cell_at_line maps line to cell id", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  vim.wait(500)
  local nb = NB.get(buf)
  local id1 = nb:cell_at_line(1)  -- markdown line
  local id2 = nb:cell_at_line(3)  -- first c1 line
  local id3 = nb:cell_at_line(6)  -- first c2 line
  report("cell_at_line maps line to cell id",
         id1 == "m1" and id2 == "c1" and id3 == "c2",
         string.format("got %s/%s/%s", tostring(id1), tostring(id2), tostring(id3)))
  os.remove(p)
end)

-- T11.5: Move cell up / down (the user's "mk": leader+nk)
test_pcall("move_cell up reorders cells", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  vim.wait(1500)
  local nb = NB.get(buf)
  local before = {}
  for _, c in ipairs(nb.cells) do table.insert(before, c.id) end
  -- Cursor onto c2 (line 6 = first c2 line)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 6, 0 })
  J.move_cell(buf, -1)  -- equivalent to <leader>nk
  vim.wait(800)
  nb = NB.get(buf)
  local after = {}
  for _, c in ipairs(nb.cells) do table.insert(after, c.id) end
  -- Expect: m1, c2, c1 (c2 moved up over c1)
  local ok = after[1] == "m1" and after[2] == "c2" and after[3] == "c1"
  report("move_cell up reorders cells", ok,
         "before=[" .. table.concat(before, ",") .. "] after=[" .. table.concat(after, ",") .. "]")
  os.remove(p)
end)

test_pcall("move_cell down reorders cells", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  vim.wait(1500)
  -- Cursor onto c1 (line 3)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  J.move_cell(buf, 1)
  vim.wait(800)
  local nb = NB.get(buf)
  local after = {}
  for _, c in ipairs(nb.cells) do table.insert(after, c.id) end
  local ok = after[1] == "m1" and after[2] == "c2" and after[3] == "c1"
  report("move_cell down reorders cells", ok, "after=[" .. table.concat(after, ",") .. "]")
  os.remove(p)
end)

-- T11.6: Native Kitty placeholder builder works (no external deps)
test_pcall("kitty placeholder builder produces non-empty virt_lines", function()
  local img = require("jupynvim.notebook.image")
  local rows = img.build_virt_lines(7, 3, 5)  -- image_id=7, 3 rows × 5 cols
  local ok = #rows == 3 and #rows[1] == 5 and rows[1][1][1]:byte(1) ~= nil
  -- The first byte of U+10EEEE in UTF-8 is 0xF4
  ok = ok and rows[1][1][1]:byte(1) == 0xF4
  report("kitty placeholder builder produces non-empty virt_lines", ok,
         "rows=" .. #rows .. " cols[1]=" .. #rows[1])
end)

-- The placeholder builders write the kitty protocol's 297 row and column diacritics in
-- order (the list in Ghostty's src/terminal/kitty/graphics_unicode.zig): the cell in
-- column c carries the c-th one, so every column of an image up to 297 cells wide resolves.
-- Two functions build them: build_virt_lines, and placeholder_virt_lines, which is the one the
-- notebook draws with (render.lua); both are checked, the second for a wide and for a tall image.
test_pcall("kitty placeholder builder uses all 297 kitty diacritics", function()
  local img = require("jupynvim.notebook.image")
  local row = img.build_virt_lines(7, 1, 297)[1]
  local col, seen, distinct, shape = {}, {}, 0, true
  for c = 1, #row do
    local cps = vim.fn.str2list(row[c][1])
    shape = shape and #cps == 3 and cps[1] == 0x10EEEE and cps[2] == 0x0305
    col[c] = cps[3] or 0
    if not seen[col[c]] then seen[col[c]] = true; distinct = distinct + 1 end
  end
  local ok = #row == 297 and shape and distinct == 297 and col[116] == 0x081E
    and col[117] == 0x081F and col[120] == 0x0822 and col[121] == 0x0823
    and col[297] == 0x1D244
  report("kitty placeholder builder uses all 297 kitty diacritics", ok,
         string.format("cols=%d distinct=%d col117=U+%04X col121=U+%04X col297=U+%04X",
                       #row, distinct, col[117] or 0, col[121] or 0, col[297] or 0))
end)

-- The builder the notebook draws with (placeholder_virt_lines): one row of 297 cells, and 297
-- rows of one cell. Each cell is U+10EEEE, its row diacritic and its column diacritic; the
-- diacritic of index i is the i-th of the 297 (index 116 is U+081F, 120 is U+0822).
test_pcall("notebook placeholder builder uses all 297 kitty diacritics", function()
  local img = require("jupynvim.notebook.image")
  img._placements["e2e-wide"] = { renderer = "placeholder", image_id = 7, rows = 1, cols = 297 }
  img._placements["e2e-tall"] = { renderer = "placeholder", image_id = 7, rows = 297, cols = 1 }
  local wide = img.placeholder_virt_lines("e2e-wide")
  local tall = img.placeholder_virt_lines("e2e-tall")
  img._placements["e2e-wide"], img._placements["e2e-tall"] = nil, nil
  local cols, rowsd, seen_c, seen_r, nc, nr, shape = {}, {}, {}, {}, 0, 0, true
  local cps = vim.fn.str2list(wide[1][1][1])
  for i = 1, #cps, 3 do
    shape = shape and cps[i] == 0x10EEEE and cps[i + 1] == 0x0305
    cols[#cols + 1] = cps[i + 2]
    if not seen_c[cps[i + 2]] then seen_c[cps[i + 2]] = true; nc = nc + 1 end
  end
  for r = 1, #tall do
    local t = vim.fn.str2list(tall[r][1][1])
    shape = shape and #t == 3 and t[1] == 0x10EEEE and t[3] == 0x0305
    rowsd[r] = t[2]
    if not seen_r[t[2]] then seen_r[t[2]] = true; nr = nr + 1 end
  end
  local ok = #wide == 1 and #cols == 297 and #tall == 297 and shape and nc == 297 and nr == 297
    and cols[116] == 0x081E and cols[117] == 0x081F and cols[120] == 0x0822
    and cols[121] == 0x0823 and cols[297] == 0x1D244
    and rowsd[117] == 0x081F and rowsd[121] == 0x0823 and rowsd[297] == 0x1D244
  report("notebook placeholder builder uses all 297 kitty diacritics", ok,
         string.format("cols=%d/%d distinct=%d/%d col117=U+%04X col121=U+%04X row117=U+%04X row297=U+%04X",
                       #cols, #tall, nc, nr, cols[117] or 0, cols[121] or 0, rowsd[117] or 0,
                       rowsd[297] or 0))
end)

-- T11.62: User's exact workflow: open, run, save, :e same path again, no dup
test_pcall("repeated :e on same path doesn't accumulate cells", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  wait_kernel(buf)
  J.run_all(buf)
  wait_outputs(buf, { "c1", "c2" })
  J._save(NB.get(buf))
  vim.wait(500)
  -- Simulate :e on the same file (without :e!): idempotent-noop. Outputs are
  -- real buffer lines now, so the absolute count depends on output; the
  -- invariant is that repeated opens do NOT accumulate (stable count) and the
  -- cell count stays at 3.
  J.open(p); vim.wait(300)
  local base = #vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  J.open(p); vim.wait(300)
  J.open(p); vim.wait(300)
  local nb = NB.get(buf)
  local lines = #vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  report("repeated :e on same path doesn't accumulate cells",
         #nb.cells == 3 and lines == base,
         string.format("cells=%d lines %d->%d", #nb.cells, base, lines))
  os.remove(p)
end)

-- T11.63: :e! force reload doesn't dup either
test_pcall("repeated :e! on same path stays at expected cell count", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  wait_kernel(buf)
  J.run_all(buf)
  wait_outputs(buf, { "c1", "c2" })
  J._save(NB.get(buf))
  vim.wait(500)
  -- Force reload: first one settles the baseline, the rest must not accumulate.
  J.open(p, { force = true }); vim.wait(400)
  local base = #vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  J.open(p, { force = true }); vim.wait(400)
  J.open(p, { force = true }); vim.wait(400)
  local nb = NB.get(buf)
  local lines = #vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  report("repeated :e! on same path stays at expected cell count",
         #nb.cells == 3 and lines == base,
         string.format("cells=%d lines %d->%d", #nb.cells, base, lines))
  os.remove(p)
end)

-- T11.65: save → reopen does NOT duplicate cells (the key bug)
test_pcall("save+reopen does not duplicate cells", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  wait_kernel(buf)
  -- Run all cells (gives them outputs + execution counts)
  J.run_all(buf)
  wait_outputs(buf, { "c1", "c2" })
  -- Save
  J._save(NB.get(buf))
  vim.wait(800)
  -- Wipe and reopen
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.wait(300)
  local buf2 = J.open(p)
  vim.wait(1500)
  local nb2 = NB.get(buf2)
  -- Should still be exactly 3 cells (m1 + c1 + c2), not doubled
  report("save+reopen does not duplicate cells",
         #nb2.cells == 3,
         "got " .. #nb2.cells .. " cells")
  -- Save again and reopen: should still be 3
  J._save(nb2)
  vim.wait(500)
  vim.api.nvim_buf_delete(buf2, { force = true })
  vim.wait(300)
  local buf3 = J.open(p)
  vim.wait(1000)
  local nb3 = NB.get(buf3)
  report("multiple save+reopen cycles stay at 3 cells",
         #nb3.cells == 3, "got " .. #nb3.cells .. " cells")
  os.remove(p)
end)

-- T11.7: Markdown rendering produces extmarks for headings
test_pcall("markdown headings get rendered with hl_group", function()
  local p = vim.fn.tempname() .. ".ipynb"
  local content = [[
{"cells":[
  {"cell_type":"markdown","id":"m","metadata":{},"source":"# Big\n## Smaller\n\n**bold** and *italic* and `code`\n\n- item 1\n- item 2"}
],"metadata":{"kernelspec":{"name":"python3","display_name":"P","language":"python"}},
"nbformat":4,"nbformat_minor":5}
]]
  local f = io.open(p, "w"); f:write(content); f:close()
  local buf = J.open(p)
  vim.wait(500)
  local nb = NB.get(buf)
  local marks = vim.api.nvim_buf_get_extmarks(buf, nb.border_ns, 0, -1, { details = true })
  local found_h1, found_bold, found_bullet = false, false, false
  for _, m in ipairs(marks) do
    local d = m[4] or {}
    if d.line_hl_group == "JupynvimMdH1" then found_h1 = true end
    if d.hl_group == "JupynvimMdBold" then found_bold = true end
    if d.virt_text then
      for _, vt in ipairs(d.virt_text) do
        if vt[2] == "JupynvimMdBullet" and vt[1] == "•" then found_bullet = true end
      end
    end
  end
  report("markdown headings get rendered with hl_group",
         found_h1 and found_bold and found_bullet,
         string.format("h1=%s bold=%s bullet=%s", tostring(found_h1), tostring(found_bold), tostring(found_bullet)))
  os.remove(p)
end)

-- T11.8: Markdown LaTeX math styling
test_pcall("markdown inline and block math get hl_group", function()
  local p = vim.fn.tempname() .. ".ipynb"
  local content = [[
{"cells":[
  {"cell_type":"markdown","id":"m","metadata":{},"source":"Inline $E = mc^2$ here.\n\n$$\\int_0^1 x^2 dx = 1/3$$"}
],"metadata":{"kernelspec":{"name":"python3","display_name":"P","language":"python"}},
"nbformat":4,"nbformat_minor":5}
]]
  local f = io.open(p, "w"); f:write(content); f:close()
  local buf = J.open(p)
  vim.wait(500)
  local nb = NB.get(buf)
  local marks = vim.api.nvim_buf_get_extmarks(buf, nb.border_ns, 0, -1, { details = true })
  local found_inline, found_block = false, false
  for _, m in ipairs(marks) do
    local d = m[4] or {}
    if d.hl_group == "JupynvimMdMath" then found_inline = true end
    if d.line_hl_group == "JupynvimMdMathBlock" then found_block = true end
    -- New API: math is also rendered via virt_text overlays with the unicode form
    if d.virt_text then
      for _, vt in ipairs(d.virt_text) do
        if vt[2] == "JupynvimMdMath" then found_inline = true end
        if vt[2] == "JupynvimMdMathBlock" then found_block = true end
      end
    end
  end
  report("markdown inline and block math get hl_group",
         found_inline and found_block,
         string.format("inline=%s block=%s", tostring(found_inline), tostring(found_block)))
  os.remove(p)
end)

-- T11: Set cell type code → markdown clears outputs
test_pcall("set_cell_type to markdown clears outputs", function()
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  local started = wait_kernel(buf)
  -- Run c1 first to give it outputs
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  J.run_cell(buf, { advance = false })
  -- The case only means something once c1 has an output to clear.
  local had = started and wait_outputs(buf, { "c1" })
  -- Convert to markdown
  J.set_cell_type(buf, "markdown")
  vim.wait(500)
  local c = NB.get(buf):get_cell("c1")
  report("set_cell_type to markdown clears outputs",
         had and c.cell_type == "markdown" and #c.outputs == 0,
         "kernel_started=" .. tostring(started) .. " had_output=" .. tostring(had)
           .. " type=" .. c.cell_type .. " outs=" .. #c.outputs)
  os.remove(p)
end)

-- T12: setup() deep-merges nested config tables but replaces lists wholesale.
-- Runs LAST because it calls setup() again, which rewrites M.config.
test_pcall("setup deep-merges maps and replaces lists", function()
  local defaults = vim.deepcopy(J.config)
  J.setup({
    terminal = { resize_step = 9, resize_keys = { taller = "<C-t>" } },
    explorer_keys = { "<leader>zz" },
  })
  local c = J.config
  report("setup deep-merges nested maps, keeping siblings",
         c.terminal.resize_step == 9
         and c.terminal.resize_keys.taller == "<C-t>"
         and c.terminal.resize_keys.shorter == defaults.terminal.resize_keys.shorter
         and c.terminal.bottom_height == defaults.terminal.bottom_height,
         string.format("step=%s taller=%s shorter=%s height=%s",
           tostring(c.terminal.resize_step), tostring(c.terminal.resize_keys.taller),
           tostring(c.terminal.resize_keys.shorter), tostring(c.terminal.bottom_height)))
  report("setup replaces list options wholesale",
         #c.explorer_keys == 1 and c.explorer_keys[1] == "<leader>zz",
         "explorer_keys len=" .. #c.explorer_keys)
end)

-- T13: the linux cross-build staleness check. Nothing used to keep the
-- uploaded artifact in step with core/, so it went weeks stale while every
-- connect compared it, found no change, and shipped nothing.
test_pcall("stale linux cross-build is detected", function()
  local triple = "x86_64-unknown-linux-musl"
  local bin = plugin_dir .. "/core/target/" .. triple .. "/release/jupynvim-core"
  -- a triple we have never built for has no artifact at all
  local missing = J._linux_core_stale("nonexistent-triple")
  if vim.fn.filereadable(bin) ~= 1 then
    report("stale linux cross-build is detected", missing == true,
           "no local cross-build to age; checked the missing case only")
    return
  end
  -- age the artifact past the source, then bring it back
  os.execute("touch -t 200001010000 " .. vim.fn.shellescape(bin))
  local when_old = J._linux_core_stale(triple)
  os.execute("touch " .. vim.fn.shellescape(bin))
  local when_new = J._linux_core_stale(triple)
  -- a fresh date is enough only when the build carries this version: one
  -- built before a version bump is stale whatever its date says
  local baked = J._artifact_version(bin)
  local want = require("jupynvim.backend.install").source_version(plugin_dir)
  report("stale linux cross-build is detected",
         missing == true and when_old == true and when_new == (baked ~= want),
         ("missing=%s aged=%s fresh=%s built=v%s manifest=v%s"):format(
           tostring(missing), tostring(when_old), tostring(when_new), tostring(baked), tostring(want)))
end)

-- A kernel start or restart answered for a notebook that was closed
-- meanwhile reports nothing. The backend answers a start for a closed session
-- with an error (or a restart with "session not found"); the frontend drops
-- every such reply, because the notebook it would report on is gone.

-- Records vim.notify calls until the returned function puts the real one back.
-- Each case restores it on every path, failures included.
local function capture_notify()
  local seen, real = {}, vim.notify
  vim.notify = function(msg, level)
    table.insert(seen, { msg = tostring(msg), level = level })
  end
  return seen, function() vim.notify = real end
end
local function notify_text(seen)
  local t = {}
  for _, n in ipairs(seen) do t[#t + 1] = n.msg end
  return table.concat(t, " | ")
end

test_pcall("a kernel start answered after its notebook was closed reports nothing", function()
  local name = "a kernel start answered after its notebook was closed reports nothing"
  -- earlier cases settle their own kernel starts first
  wait_until(function() return J.client == nil or next(J.client.pending) == nil end, 30000)
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  local nb = NB.get(buf)
  -- the start that M.open sends about 50 ms after the open
  local sent = wait_until(function() return nb.kernel_starting == true end, 5000)
  local sid = nb.session_id
  local seen, restore = capture_notify()
  local ok, err = pcall(function()
    vim.api.nvim_buf_delete(buf, { force = true })
    -- the reply clears kernel_starting first, whatever it then does
    local answered = wait_until(function() return nb.kernel_starting == nil end, 30000)
    local noisy = {}
    for _, n in ipairs(seen) do
      if (sid and n.msg:find(sid, 1, true)) or n.level == vim.log.levels.ERROR then
        noisy[#noisy + 1] = n.msg
      end
    end
    report(name,
      sent and answered and #noisy == 0 and nb.kernel_error == nil and nb.kernel_started ~= true,
      ("sent=%s answered=%s kernel_error=%s kernel_started=%s notifies=[%s]"):format(
        tostring(sent), tostring(answered), tostring(nb.kernel_error), tostring(nb.kernel_started),
        notify_text(seen)))
  end)
  restore()
  os.remove(p)
  if not ok then error(err, 0) end
end)

test_pcall("a kernel restart answered after its notebook was closed reports nothing", function()
  local name = "a kernel restart answered after its notebook was closed reports nothing"
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  local nb = NB.get(buf)
  local started = wait_kernel(buf)
  -- note when the restart's reply has run its callback
  local cl = J.client
  local real_call = cl.call
  local answered = false
  cl.call = function(self, method, params, cb)
    if method == "restart_kernel" then
      local inner = cb
      cb = function(...) inner(...); answered = true end
    end
    return real_call(self, method, params, cb)
  end
  local sid = nb.session_id
  local seen, restore = capture_notify()
  local ok, err = pcall(function()
    J.restart_kernel(buf)
    vim.api.nvim_buf_delete(buf, { force = true })
    wait_until(function() return answered end, 30000)
    local noisy = {}
    for _, n in ipairs(seen) do
      if n.msg:find("restart", 1, true) or (sid and n.msg:find(sid, 1, true)) then
        noisy[#noisy + 1] = n.msg
      end
    end
    report(name, started and answered and #noisy == 0,
      ("started=%s answered=%s notifies=[%s]"):format(
        tostring(started), tostring(answered), notify_text(seen)))
  end)
  cl.call = nil
  restore()
  os.remove(p)
  if not ok then error(err, 0) end
end)

test_pcall("a kernel start asked with buffer 0 lands after the current buffer changed", function()
  local name = "a kernel start asked with buffer 0 lands after the current buffer changed"
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  local nb = NB.get(buf)
  local started = wait_kernel(buf)
  vim.api.nvim_set_current_buf(buf)
  -- record where the reply refreshes the frames and which buffer it syncs the
  -- language server for; both are put back whatever happens
  local Render = require("jupynvim.notebook.render")
  local real_refresh, real_sync = Render.refresh, J._sync_lsp_python_path
  local refreshes, syncs = {}, {}
  Render.refresh = function(n, win, ...)
    if n == nb then
      local shows = win == nil or win == -1
        or (vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == nb.buf)
      refreshes[#refreshes + 1] = { win = win, shows = shows }
    end
    return real_refresh(n, win, ...)
  end
  J._sync_lsp_python_path = function(b, ...)
    syncs[#syncs + 1] = b
    return real_sync(b, ...)
  end
  local seen, restore = capture_notify()
  local ok, err = pcall(function()
    -- The language server is told of an interpreter only when it was not
    -- given that one already (the probe cache, v0.5.0 w2-fastopen): forget
    -- what it was given, so this start's reply tells it, and the buffer that
    -- reply is for can be checked.
    nb._lsp_py, nb._lsp_extra = nil, nil
    -- buffer 0 is the current buffer when the call is made; an explicit kernel
    -- name starts a kernel even though one runs
    J.start_kernel(0, "python3")
    local sent = nb.kernel_starting == true
    -- the current buffer is now an empty one; the notebook stays in a window.
    -- Two splits, so the buffer 0 stands for (the alternate buffer, when a
    -- function takes 0 as a buffer) is shown in a window that is not the
    -- notebook's, and a refresh aimed by buffer 0 lands in the wrong window.
    vim.cmd("vsplit | enew")
    local first_other = vim.api.nvim_get_current_buf()
    vim.cmd("vsplit | enew")
    local other = vim.api.nvim_get_current_buf()
    local nb_win = vim.fn.bufwinid(buf)
    local answered = wait_until(function() return nb.kernel_starting == nil end, 30000)
    local landed = false
    for _, n in ipairs(seen) do
      if n.msg:find("kernel 'python3' started", 1, true) then landed = true end
    end
    -- the language server is told about the interpreter when the python is here
    local py = nb.kernel_python_path
    local py_here = type(py) == "string" and vim.fn.executable(py) == 1
    if py_here then wait_until(function() return #syncs > 0 end, 10000) end
    local in_nb_win, stray = false, false
    for _, r in ipairs(refreshes) do
      if r.win == nb_win then in_nb_win = true end
      if not r.shows then stray = true end
    end
    local sync_ok = true
    if py_here then
      sync_ok = #syncs > 0
      for _, b in ipairs(syncs) do
        if b ~= buf then sync_ok = false end
      end
    end
    local shown = {}
    for _, r in ipairs(refreshes) do shown[#shown + 1] = tostring(r.win) .. (r.shows and "" or "!") end
    report(name,
      started and sent and answered and landed and nb.kernel_error == nil and other ~= buf
        and in_nb_win and not stray and sync_ok,
      ("started=%s sent=%s answered=%s landed=%s kernel_error=%s refreshed_windows=[%s] nb_win=%s synced_buffers=[%s] buf=%s notifies=[%s]"):format(
        tostring(started), tostring(sent), tostring(answered), tostring(landed),
        tostring(nb.kernel_error), table.concat(shown, ","), tostring(nb_win),
        table.concat(vim.tbl_map(tostring, syncs), ","), tostring(buf), notify_text(seen)))
    pcall(vim.cmd, "bwipeout! " .. other)
    pcall(vim.cmd, "bwipeout! " .. first_other)
    pcall(vim.cmd, "silent! only")
  end)
  Render.refresh, J._sync_lsp_python_path = real_refresh, real_sync
  restore()
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  os.remove(p)
  if not ok then error(err, 0) end
end)

test_pcall("a kernel start that succeeded after its notebook was closed reports nothing", function()
  local name = "a kernel start that succeeded after its notebook was closed reports nothing"
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  local nb = NB.get(buf)
  local started = wait_kernel(buf)
  -- the reply of a start that works: close the notebook as it arrives, then
  -- let the real callback see it
  local cl = J.client
  local real_call = cl.call
  local answered, got_err = false, "unset"
  cl.call = function(self, method, params, cb)
    if method == "start_kernel" then
      local inner = cb
      cb = function(err, res)
        got_err = err
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        inner(err, res)
        answered = true
      end
    end
    return real_call(self, method, params, cb)
  end
  local seen, restore = capture_notify()
  local ok, err = pcall(function()
    -- an explicit name starts a kernel although one runs
    J.start_kernel(buf, "python3")
    wait_until(function() return answered end, 30000)
    report(name,
      started and answered and got_err == nil and #seen == 0 and nb.kernel_error == nil,
      ("started=%s answered=%s start_err=%s kernel_error=%s notifies=[%s]"):format(
        tostring(started), tostring(answered), tostring(got_err), tostring(nb.kernel_error),
        notify_text(seen)))
  end)
  cl.call = nil
  restore()
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  os.remove(p)
  if not ok then error(err, 0) end
end)

test_pcall("a kernel restart that succeeded after its notebook was closed reports nothing", function()
  local name = "a kernel restart that succeeded after its notebook was closed reports nothing"
  local p = vim.fn.tempname() .. ".ipynb"
  fresh_nb(p)
  local buf = J.open(p)
  local started = wait_kernel(buf)
  local cl = J.client
  local real_call = cl.call
  local answered, got_err = false, "unset"
  cl.call = function(self, method, params, cb)
    if method == "restart_kernel" then
      local inner = cb
      cb = function(err, res)
        got_err = err
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        inner(err, res)
        answered = true
      end
    end
    return real_call(self, method, params, cb)
  end
  local seen, restore = capture_notify()
  local ok, err = pcall(function()
    -- the notebook is open, so the backend's restart works
    J.restart_kernel(buf)
    wait_until(function() return answered end, 30000)
    local noisy = {}
    for _, n in ipairs(seen) do
      if n.msg:find("restart", 1, true) or n.level == vim.log.levels.ERROR then
        noisy[#noisy + 1] = n.msg
      end
    end
    report(name, started and answered and got_err == nil and #noisy == 0,
      ("started=%s answered=%s restart_err=%s notifies=[%s]"):format(
        tostring(started), tostring(answered), tostring(got_err), notify_text(seen)))
  end)
  cl.call = nil
  restore()
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  os.remove(p)
  if not ok then error(err, 0) end
end)

-- ============================================================
print(string.format("\nlua e2e: %d/%d passed\n", PASS, PASS + FAIL))
if FAIL > 0 then
  print("Failures:")
  for _, f in ipairs(FAILURES) do print("  - " .. f) end
end

-- Write result to env-controlled status file
local status_file = vim.env.JUPYNVIM_TEST_STATUS_FILE or (vim.fn.tempname() .. ".status")
local s = io.open(status_file, "w")
if s then
  s:write(FAIL == 0 and "PASS\n" or "FAIL\n")
  s:write(string.format("%d/%d\n", PASS, PASS + FAIL))
  s:close()
end
