-- An item Neovim sends back to a resolve request carries the rows of the answer it came in.
--
-- A code action picked from its menu is sent back to codeAction/resolve before anything is applied, when the server
-- announces resolveProvider (ruff does), and a completion item is sent back to completionItem/resolve when it is
-- selected (its documentation) or accepted (an auto-import the server adds then: pyright, basedpyright). Their rows
-- (an action's edit and diagnostics, an item's textEdit and additionalTextEdits) are the ones the bridge put on the
-- buffer when the answer came. The plugin draws meanwhile (a cell that prints adds output rows above), so the rows
-- now are not those rows: the bridge reads the item on the layout of its answer (ED.stamped_layout, a text-mode
-- state's comp_lay, a notebook-mode state's completion base), never on the layout now, and the server gets the item
-- as it made it: its rows, its document names, the versions it gave (lua/jupynvim/lsp/bridge.lua text_rows,
-- lua/jupynvim/lsp/translate.lua codeAction/resolve and completionItem/resolve). An empty `changes` map stays a map.
--
-- The stand-in server (tests/lib/lsp/fake_server.py --strict-resolve) answers a resolve the way ruff does: an item it
-- did not make is refused with an error answer and a window/showMessage of type 1, which Neovim shows as an error
-- message. `vim.ui.select` is replaced by a menu that picks 1000 ms after it is shown, and 40 output rows are drawn into
-- c1 meanwhile (tests/lib/lsp/outputs.lua), above the cell the item is about.
--
--   text mode (JNV_RESOLVE_PART text)
--     Z1r  a code action with an edit and a diagnostic, picked from the menu (documentChanges with the server's version;
--          changes), command and edit mode, a notebook with a markdown cell first as well, four output rows drawn before
--          the ask as well; control: no outputs
--     Z2t  a completion item with a textEdit, accepted after the menu showed: Neovim resolves it for its auto-import
--     Z5r  a round of two code-action servers whose first answer is kept while outputs arrive, the picked action resolved
--   notebook mode (JNV_RESOLVE_PART notebook)
--     Z3r  the code actions "fake: edit" (an edit of c3 and its diagnostic), "fake: fix all cells" (changes of c1 and c3)
--          and "fake: fix all cells dc" (documentChanges), picked from the menu and resolved, the same axes as Z1r
--     Z2nt a completion item resolved after outputs were drawn while its request was out, and while its menu was open
--     Z5nr the round of Z5r, notebook mode
--   The real ruff (tests/spec/lsp/edit_spec.lua, "R ruff organize imports resolved after the menu").
--
-- JNV_RESOLVE_PART picks the half (unset: both); tests/run_all.sh runs each half as a section, so that each stays well
-- under the 300 s a spec may run when the suite loads the machine.
--
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/resolve_spec.lua" -c 'cquit 3'
-- from the repository root, inside tests/lib/suite/test_env.sh.

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end

local PART = vim.env.JNV_RESOLVE_PART
if PART == nil or PART == "" then PART = "all" end

local ROOT = vim.fn.getcwd()
local FAKE = ROOT .. "/tests/lib/lsp/fake_server.py"
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local CM = require("jupynvim.notebook.cellmode")
local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
J.setup({ log_level = "warn" })

local function wait_for(fn, ms) return vim.wait(ms or 5000, fn, 10) end
-- (polled from here, never from inside vim.wait's predicate: the condition itself asks a server)
local function poll_for(fn, ms)
  local deadline = vim.uv.hrtime() / 1e6 + (ms or 5000)
  while true do
    local v = fn()
    if v then return v end
    if vim.uv.hrtime() / 1e6 > deadline then return false end
    vim.wait(20)
  end
end
local function dump(t) return vim.inspect(t):gsub("%s+", " ") end
local function client_of(buf, name) return vim.lsp.get_clients({ bufnr = buf, name = name })[1] end
local function lines_of(buf) return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end
local function buf_row(buf, text)
  for i, l in ipairs(lines_of(buf)) do
    if l == text then return i - 1 end
  end
end

-- what is printed (Neovim prints `newer than edits`) and every message shown (a server's window/showMessage)
local printed, zmsgs = {}, {}
print = function(...)
  local t = {}
  for i = 1, select("#", ...) do t[#t + 1] = tostring((select(i, ...))) end
  printed[#printed + 1] = table.concat(t, " ")
end
vim.notify = function(msg, lvl) zmsgs[#zmsgs + 1] = { tostring(msg), lvl or vim.log.levels.INFO } end
local function z_warns()
  local out = {}
  for _, m in ipairs(zmsgs) do
    if m[2] >= vim.log.levels.WARN then out[#out + 1] = m[1] end
  end
  return out
end

-- ── notebooks ───────────────────────────────────────────────────────────────
local function write_nb(name, cells)
  local p = tmp .. "/" .. name .. ".ipynb"
  local cs = {}
  for i, c in ipairs(cells) do
    local cc = { cell_type = c[1], id = c.id or ("c" .. i), metadata = vim.empty_dict(), source = c[2] }
    if c[1] == "code" then cc.execution_count = vim.NIL; cc.outputs = c.outputs or {} end
    cs[#cs + 1] = cc
  end
  local f = io.open(p, "w")
  f:write(vim.json.encode({
    cells = cs, nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = "python", language = "python", name = "python3" },
                 language_info = { name = "python" } },
  }))
  f:close()
  return p
end

-- open `path`; the kernel start after the open is held back (no kernel is needed, and one starting mid-check would
-- change the notebook)
local function edit(path)
  local start_kernel = J.start_kernel
  J.start_kernel = function() end
  local ok, res = pcall(function()
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local buf = vim.fn.bufnr(path)
    vim.wait(4000, function() return NB.get(buf) ~= nil and vim.b[buf].jupynvim_filetype ~= nil end, 20)
    vim.wait(300)
    return buf
  end)
  J.start_kernel = start_kernel
  if not ok then error(res, 0) end
  return res
end

-- ── the fake servers ───────────────────────────────────────────────────────
local function log_records(name)
  local out = {}
  local f = io.open(tmp .. "/" .. name .. ".log")
  if not f then return out end
  for line in f:lines() do
    local ok, rec = pcall(vim.json.decode, line)
    if ok and rec then out[#out + 1] = rec end
  end
  f:close()
  return out
end

-- the codeAction/resolve requests (or those of `method`) server `name` got, how many it refused (an error answer:
-- --strict-resolve) and the message of the last refusal
local function z_resolves(name, method)
  method = method or "codeAction/resolve"
  local ids, n, refused, why = {}, 0, 0, nil
  for _, r in ipairs(log_records(name)) do
    local m = r.msg
    if r.dir == "in" and m and m.method == method then
      n = n + 1
      ids[m.id] = true
    elseif r.dir == "out" and m and m.id ~= nil and ids[m.id] and m.error ~= nil then
      refused = refused + 1
      why = m.error.message
    end
  end
  return n, refused, why
end

local MENU_MS = 1000
local OUT40 = {}
for i = 1, 40 do OUT40[i] = "out " .. i end
OUT40 = table.concat(OUT40, "\n") .. "\n"
local OUT4 = "lag a\nlag b\nlag c\nlag d\n"

-- vim.ui.select replaced: the menu is "shown" when Neovim calls it and picks the first item `pick(item)` names MENU_MS
-- later, as a person who read the menu would
local function z_menu(pick)
  local st = { shown = false, picked = false }
  local orig = vim.ui.select
  vim.ui.select = function(items, _, on_choice)
    st.shown = true
    local choice
    for _, it in ipairs(items) do
      if pick(it) then choice = it; break end
    end
    st.chosen = choice
    vim.defer_fn(function()
      st.picked = true
      on_choice(choice)
    end, MENU_MS)
  end
  return st, function() vim.ui.select = orig end
end
local function title_is(t) return function(it) return it.action.title == t end end
local function z_insert_before(rows, row0, text)
  local out = vim.list_slice(rows, 1, row0)
  out[#out + 1] = text
  for i = row0 + 1, #rows do out[#out + 1] = rows[i] end
  return out
end
local function z_row_of(rows, text)
  for i, l in ipairs(rows) do
    if l == text then return i - 1 end
  end
end
local z_n = 0

-- ═══ text mode: a server shown the notebook's code view ═══════════════════════
if PART == "text" or PART == "all" then
  io.write("-- text mode\n")
  -- what the server holds of the buffer's document: { text, version } or nil
  local function held(client, buf)
    local res = client:request_sync("fake/state", {}, 5000, buf)
    if not res or not res.result then return nil end
    return res.result.documents[vim.uri_from_bufnr(buf)]
  end
  local function settle(buf, names)
    for _, n in ipairs(names) do
      wait_for(function() local c = client_of(buf, n); return c ~= nil and c.initialized end, 8000)
      local c = client_of(buf, n)
      if c then poll_for(function() return held(c, buf) ~= nil end, 4000) end
    end
  end
  -- another notebook open beside the one asked about (a code action's answer may name every notebook a server holds)
  local bufA = edit(write_nb("other", {
    { "code", "import os\nv = 1", id = "o1" },
    { "markdown", "other notes", id = "o2" },
    { "code", "w = v + 1", id = "o3" },
  }))
  local function z_caps(o)
    o = o or {}
    return {
      textDocumentSync = { openClose = true, change = 2, save = { includeText = true } },
      codeActionProvider = o.resolve and { resolveProvider = true } or true, renameProvider = true,
      documentFormattingProvider = true, completionProvider = { resolveProvider = o.comp_resolve == true },
      executeCommandProvider = { commands = { "fake.apply", "fake.applydc" } },
    }
  end
  local function z_server(flags, caps)
    z_n = z_n + 1
    local name = "zfake" .. z_n
    local cmd = { "python3", "-I", FAKE, "--log", tmp .. "/" .. name .. ".log", "--caps", vim.json.encode(caps or z_caps()),
                  "--name", name, "--edits" }
    vim.list_extend(cmd, flags or {})
    vim.lsp.config(name, { cmd = cmd, filetypes = { "python" } })
    vim.lsp.enable(name)
    return name
  end
  local function z_stop(names)
    for _, n in ipairs(names) do
      vim.lsp.enable(n, false)
      for _, cl in ipairs(vim.lsp.get_clients({ name = n })) do cl:stop(true) end
    end
    vim.wait(1500, function()
      for _, n in ipairs(names) do
        if #vim.lsp.get_clients({ name = n }) > 0 then return false end
      end
      return true
    end, 10)
  end
  local ZCELLS = {
    plain = {
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2", id = "c3" },
    },
    md_first = {
      { "markdown", "# Title", id = "c0" },
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2", id = "c3" },
    },
  }
  local z_nbn = 0
  -- the notebook `cells` open with the servers `names` settled and changed once (Neovim's version of a buffer that was
  -- never changed is 0, which no check reads), the cursor in c3 on `at`; the index of c1 comes back too
  local function z_open(cells, names, mode, at)
    z_nbn = z_nbn + 1
    local buf = edit(write_nb("zf" .. z_nbn, cells))
    vim.cmd("buffer " .. buf)
    settle(buf, names)
    local ci
    for i, c in ipairs(cells) do
      if c.id == "c1" then ci = i end
    end
    O.arrive_now(buf, ci, "uno\n")
    -- (a server is sent nothing for outputs, so the code is changed and changed back: a space at the end of c1's first
    -- row, then taken away; the server then holds Neovim's version, above 0)
    local r1 = 0
    for i, l in ipairs(lines_of(buf)) do
      if l == "x=1" or l == "a = 1" then r1 = i - 1; break end
    end
    local modifiable = vim.bo[buf].modifiable
    vim.bo[buf].modifiable = true
    local len = #lines_of(buf)[r1 + 1]
    vim.api.nvim_buf_set_text(buf, r1, len, r1, len, { " " })
    for _, n in ipairs(names) do held(client_of(buf, n), buf) end
    vim.api.nvim_buf_set_text(buf, r1, len, r1, len + 1, { "" })
    vim.bo[buf].modifiable = modifiable
    for _, n in ipairs(names) do
      local c = client_of(buf, n)
      poll_for(function()
        local d = held(c, buf)
        return d ~= nil and d.version == vim.lsp.util.buf_versions[buf]
      end, 3000)
    end
    local crow = buf_row(buf, at)
    vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
    if mode == "edit" then CM.enter_edit(buf) end
    vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
    return buf, ci
  end
  -- (the servers have been sent what Neovim's change tracking held: a request goes after it)
  local function z_in_step(buf, names)
    for _, n in ipairs(names) do held(client_of(buf, n), buf) end
  end
  local function z_close(buf)
    vim.cmd("buffer " .. bufA)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  -- (c3 has an import row of its own: the auto-import goes between it and the next row, where a row that was moved by
  -- the output rows drawn above would be one of the blank rows of the code view and the import would land above c3)
  local Z2CELLS = {
    { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
    { "markdown", "notes", id = "c2" },
    { "code", "import sys\nb = a + 1\no", id = "c3" },
  }
  -- the row of c3's second row once c1's output is replaced (what the server is told to put the import at)
  local import_at
  do
    local b0 = edit(write_nb("z2probe", Z2CELLS))
    vim.cmd("buffer " .. b0)
    O.arrive_now(b0, 1, "uno\n")
    import_at = buf_row(b0, "b = a + 1")
    z_close(b0)
  end

  -- ═══ Z1r: the action picked from the menu is resolved first (a server that announces codeAction resolveProvider:
  -- Neovim sends the picked action back to codeAction/resolve before it applies anything) ═══
  -- The server (--strict-resolve, ruff's way) refuses a resolve whose action is not the one it made, with an error
  -- message (window/showMessage type 1): the action's edit and diagnostic must come back on the rows the server holds
  -- exactly. The rows of the action are the ones of its answer, while the cells moved down by the output rows drawn
  -- during the menu.
  io.write("-- Z1r a code action resolved when it is picked from the menu\n")
  do
    for _, form in ipairs({ "dc", "changes" }) do
      local flags = { "--strict-resolve" }
      if form == "dc" then flags[#flags + 1] = "--action-dc" end
      local name = z_server(flags, z_caps({ resolve = true }))
      for _, shape in ipairs({ "plain", "md_first" }) do
        for _, mode in ipairs({ "command", "edit" }) do
          for _, variant in ipairs({ "arrive", "lag", "none" }) do
            if shape == "plain" or variant == "arrive" then
              local label = ("Z1r code action %s resolved and applied after the menu [%s, %s, %s]"):format(
                  form == "dc" and "documentChanges" or "changes", mode, shape,
                  variant == "arrive" and "outputs drawn during the menu" or variant == "none" and "control: no outputs"
                  or "four output rows drawn before the ask, outputs drawn during the menu")
              local buf, ci = z_open(ZCELLS[shape], { name }, mode, "c = a * 2")
              if variant == "lag" then
                O.arrive_now(buf, ci, OUT4)
                z_in_step(buf, { name })
              end
              local resolves0, refused0 = z_resolves(name)
              printed, zmsgs = {}, {}
              local st, restore = z_menu(title_is("fake: edit"))
              vim.lsp.buf.code_action()
              chk(label .. ": the menu is shown (precondition)", poll_for(function() return st.shown end, 3000) and st.chosen ~= nil)
              local rows0 = vim.api.nvim_buf_line_count(buf)
              if variant ~= "none" then
                vim.wait(300)
                O.arrive_now(buf, ci, OUT40)
                chk(label .. ": the outputs added rows while the menu was open (precondition)",
                    vim.api.nvim_buf_line_count(buf) > rows0 + 30)
              end
              local mid = lines_of(buf)
              local crow = buf_row(buf, "c = a * 2")
              poll_for(function() return st.picked end, MENU_MS + 3000)
              poll_for(function() return z_resolves(name) > resolves0 end, 3000)
              vim.wait(500)
              restore()
              local now = lines_of(buf)
              local resolves1, refused1, why = z_resolves(name)
              chk(label .. ": the picked action was sent to codeAction/resolve (precondition)", resolves1 == resolves0 + 1,
                  resolves1 - resolves0)
              chk(label .. ": the server took the action as the one it made (no resolve refused)", refused1 == refused0,
                  tostring(why))
              local want = z_insert_before(mid, crow, "# fixed")
              chk(label .. ": `# fixed` is the row above c3's `c = a * 2` now and every other row is as it is now",
                  vim.deep_equal(now, want), dump(now) .. " wanted " .. dump(want))
              chk(label .. ": nothing printed", #printed == 0, dump(printed))
              chk(label .. ": no warning or error message", #z_warns() == 0, dump(z_warns()))
              z_close(buf)
            end
          end
        end
      end
      z_stop({ name })
    end
  end

  -- ═══ Z2t: a completion item sent back to completionItem/resolve after outputs were drawn while the menu was open ═══
  -- (pyright's and basedpyright's items carry a textEdit, and Neovim resolves the selected item for its documentation and
  -- an accepted one for its auto-import: the item's rows are those of the answer, while the cells moved down)
  io.write("-- Z2t completion, the accepted item resolved after the menu\n")
  do
    local name = z_server({ "--autoimport-after", tostring(import_at), "--autoimport-resolve", "--strict-resolve" },
        z_caps({ comp_resolve = true }))
    for _, variant in ipairs({ "arrive", "none" }) do
      local label = ("Z2t completion item with a textEdit, resolved when it is accepted, the import at c3's second row [edit mode, %s]")
          :format(variant == "arrive" and "outputs drawn while the menu is open" or "control: no outputs")
      local buf, ci = z_open(Z2CELLS, { name }, "edit", "o")
      local c = client_of(buf, name)
      vim.api.nvim_win_set_cursor(0, { buf_row(buf, "o") + 1, 1 })
      vim.lsp.completion.enable(true, c.id, buf, { autotrigger = false })
      local resolves0, refused0 = z_resolves(name, "completionItem/resolve")
      local got = {}
      _G.__z_comp = function()
        got.mode = vim.api.nvim_get_mode().mode
        vim.lsp.completion.get()
        vim.wait(1800, function() return #(vim.fn.complete_info({ "items" }).items or {}) > 0 end, 20)
        got.items = vim.tbl_map(function(i) return i.word end, vim.fn.complete_info({ "items" }).items or {})
        local r0 = vim.api.nvim_buf_line_count(buf)
        if variant == "arrive" then
          vim.wait(300)
          O.arrive_now(buf, ci, OUT40)
        end
        got.added = vim.api.nvim_buf_line_count(buf) - r0
        vim.wait(500)
        got.before = lines_of(buf)
        -- (accepted as Z2 accepts it: the item has no additionalTextEdits, so Neovim's completion resolves it first)
        local pick
        for _, it in ipairs(vim.fn.complete_info({ "items" }).items or {}) do
          if it.word == "os" then pick = it end
        end
        got.picked = pick ~= nil
        O.accept(buf, pick)
        vim.wait(800, function() return z_resolves(name, "completionItem/resolve") > resolves0 end, 10)
        vim.wait(400)
      end
      printed, zmsgs = {}, {}
      vim.api.nvim_feedkeys(vim.keycode("A<Cmd>lua __z_comp()<CR><Esc>"), "nx", false)
      _G.__z_comp = nil
      vim.wait(300)
      chk(label .. ": the completion was asked in insert mode and offers `os` (precondition)",
          (got.mode == "i" or got.mode == "ic") and vim.tbl_contains(got.items or {}, "os"), dump(got.items))
      if variant == "arrive" then
        chk(label .. ": the outputs added rows while the menu was open (precondition)", (got.added or 0) > 30, dump(got.added))
      end
      local resolves1, refused1, why = z_resolves(name, "completionItem/resolve")
      chk(label .. ": the accepted item was sent to the server's completionItem/resolve", got.picked and resolves1 == resolves0 + 1,
          resolves1 - resolves0)
      chk(label .. ": the server took the item as the one it made (no resolve refused)", refused1 == refused0, tostring(why))
      local before = got.before or {}
      local want = z_row_of(before, "b = a + 1") and z_insert_before(before, z_row_of(before, "b = a + 1"), "import os")
      chk(label .. ": `import os` is the row above c3's `b = a + 1` now and no other row moved",
          want and vim.deep_equal(lines_of(buf), want), dump(lines_of(buf)) .. " wanted " .. dump(want))
      chk(label .. ": no warning or error message", #z_warns() == 0, dump(z_warns()))
      z_close(buf)
    end
    z_stop({ name })
  end

  -- ═══ Z5r: a round of two code-action servers, the first answer kept while outputs arrive ═══
  -- (ruff and ty both answer a code action on a notebook: the answer of the one that is quicker is kept in Neovim's round
  -- until the other has answered, and the menu comes after that)
  io.write("-- Z5r a round of two servers\n")
  do
    -- (A resolves the picked action first, ruff's way: the action of the kept answer was moved to the layout of the
    -- moment the round was read, and is sent back on those rows)
    for _, form in ipairs({ "changes", "dc" }) do
      local g_name = z_server(form == "dc" and { "--strict-resolve", "--action-dc" } or { "--strict-resolve" },
          z_caps({ resolve = true }))
      local h_name = z_server({ "--answer-delay", "600" })
      for _, mode in ipairs({ "command", "edit" }) do
        local label = ("Z5r round of two servers, A's action (%s) kept while outputs arrive, resolved when picked after the menu [%s]")
            :format(form == "dc" and "documentChanges" or "changes", mode)
        local buf, ci = z_open(ZCELLS.plain, { g_name, h_name }, mode, "c = a * 2")
        local cg = client_of(buf, g_name)
        local resolves0, refused0 = z_resolves(g_name)
        printed, zmsgs = {}, {}
        local st, restore = z_menu(function(it) return it.action.title == "fake: edit" and it.ctx.client_id == cg.id end)
        vim.lsp.buf.code_action()
        vim.wait(250)
        O.arrive_now(buf, ci, OUT4)
        chk(label .. ": the menu is shown after B's answer (precondition)", poll_for(function() return st.shown end, 3000) and st.chosen ~= nil)
        vim.wait(300)
        O.arrive_now(buf, ci, OUT40)
        local mid = lines_of(buf)
        poll_for(function() return st.picked end, MENU_MS + 3000)
        poll_for(function() return z_resolves(g_name) > resolves0 end, 3000)
        vim.wait(500)
        restore()
        local resolves1, refused1, why = z_resolves(g_name)
        chk(label .. ": the picked action was sent to codeAction/resolve (precondition)", resolves1 == resolves0 + 1,
            resolves1 - resolves0)
        chk(label .. ": the server took the action as the one it made (no resolve refused)", refused1 == refused0, tostring(why))
        local want = z_insert_before(mid, z_row_of(mid, "c = a * 2"), "# fixed")
        chk(label .. ": `# fixed` is the row above c3's `c = a * 2` now, once, and every other row is as it is now",
            vim.deep_equal(lines_of(buf), want), dump(lines_of(buf)) .. " wanted " .. dump(want))
        chk(label .. ": nothing printed and no warning or error message", #printed == 0 and #z_warns() == 0,
            dump(printed) .. dump(z_warns()))
        z_close(buf)
      end
      z_stop({ g_name, h_name })
    end
  end
end

-- ═══ notebook mode: a server that holds the cells (the LSP notebook protocol) ═══
if PART == "notebook" or PART == "all" then
  io.write("-- notebook mode\n")
  local SEL_PY = { { notebook = { notebookType = "jupyter-notebook", scheme = "file" }, cells = { { language = "python" } } } }
  local function fake_state(client, buf)
    local res = client:request_sync("fake/state", {}, 5000, buf)
    return res and res.result or nil
  end
  -- the client is up and holds the notebook of `buf`
  local function settle(buf, name)
    local uri = vim.uri_from_bufnr(buf)
    wait_for(function() local c = client_of(buf, name); return c ~= nil and c.initialized end, 8000)
    local c = client_of(buf, name)
    if c then
      poll_for(function()
        local st = fake_state(c, buf)
        return st and st.nb[uri] ~= nil
      end, 5000)
    end
    return c
  end
  local function z_caps(resolve)
    return {
      textDocumentSync = { openClose = true, change = 2 },
      notebookDocumentSync = { notebookSelector = SEL_PY, save = true },
      codeActionProvider = true, renameProvider = true, documentFormattingProvider = true,
      completionProvider = { resolveProvider = resolve == true },
      executeCommandProvider = { commands = { "fake.apply", "fake.applydc", "fake.fixall", "fake.fixalldc" } },
    }
  end
  local function z_server(flags, resolve, caps)
    z_n = z_n + 1
    local name = "nbz" .. z_n
    local cmd = { "python3", "-I", FAKE, "--log", tmp .. "/" .. name .. ".log", "--caps", vim.json.encode(caps or z_caps(resolve)),
                  "--name", name, "--edits", "--fixall", "--fixall-cells" }
    vim.list_extend(cmd, flags or {})
    vim.lsp.config(name, { cmd = cmd, filetypes = { "python" } })
    vim.lsp.enable(name)
    return name
  end
  -- a server that resolves code actions the way ruff does (--strict-resolve), with `flags` besides
  local function z_strict_server(flags)
    local caps = z_caps()
    caps.codeActionProvider = { resolveProvider = true }
    local f = { "--strict-resolve" }
    vim.list_extend(f, flags or {})
    return z_server(f, false, caps)
  end
  local function z_stop(name)
    vim.lsp.enable(name, false)
    for _, cl in ipairs(vim.lsp.get_clients({ name = name })) do cl:stop(true) end
    vim.wait(1500, function() return #vim.lsp.get_clients({ name = name }) == 0 end, 10)
  end
  local ZNB = {
    plain = {
      { "code", "x=1\nprint(x)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "import re\ny=2\nprint(y)", id = "c3" },
    },
    md_first = {
      { "markdown", "# Title", id = "c0" },
      { "code", "x=1\nprint(x)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "import re\ny=2\nprint(y)", id = "c3" },
    },
    comp = {
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2\no", id = "c3" },
    },
  }
  local z_nbn = 0
  local function z_open(cells, name, mode, at)
    z_nbn = z_nbn + 1
    local buf = edit(write_nb("znb" .. z_nbn, cells))
    vim.cmd("buffer " .. buf)
    local c = settle(buf, name)
    local ci
    for i, cc in ipairs(cells) do
      if cc.id == "c1" then ci = i end
    end
    -- a notebook that has been changed before (Neovim's version of a buffer that was never changed is 0)
    O.arrive_now(buf, ci, "uno\n")
    vim.wait(500)
    local crow = buf_row(buf, at)
    vim.api.nvim_win_set_cursor(0, { crow + 1, 1 })
    if mode == "edit" then CM.enter_edit(buf) end
    vim.api.nvim_win_set_cursor(0, { crow + 1, 1 })
    return buf, ci, c
  end
  local function z_close(buf)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  -- the notebook's rows with every cell fixed the way --fixall fixes it: `import re` taken away, NAME=VALUE written
  -- NAME = VALUE
  local function z_fixed(rows)
    local out = {}
    for _, r in ipairs(rows) do
      if r ~= "import re" and r ~= "import os" then
        out[#out + 1] = r == "x=1" and "x = 1" or r == "y=2" and "y = 2" or r
      end
    end
    return out
  end

  -- ═══ Z3r: the action picked from the menu is resolved first (a server that announces codeAction resolveProvider,
  -- as ruff does: Neovim sends the picked action back to codeAction/resolve before it applies anything) ═══
  -- The server (--strict-resolve) refuses a resolve whose action is not the one it made, with ruff's error message
  -- (window/showMessage type 1): the action's edit and diagnostics must come back on the cells' own rows exactly, and
  -- an empty `changes` must be a map. The rows of the action are the ones of its answer, while the cells moved down by
  -- the output rows drawn during the menu.
  io.write("-- Z3r a code action resolved when it is picked from the menu, notebook mode\n")
  do
    local name = z_strict_server()
    for _, title in ipairs({ "fake: edit", "fake: fix all cells", "fake: fix all cells dc" }) do
      for _, shape in ipairs({ "plain", "md_first" }) do
        for _, mode in ipairs({ "command", "edit" }) do
          for _, variant in ipairs({ "arrive", "lag", "none" }) do
            if shape == "plain" or variant == "arrive" then
              local label = ("Z3r %s resolved and applied after the menu [%s, %s, %s]"):format(title, mode, shape,
                  variant == "arrive" and "outputs drawn during the menu" or variant == "none" and "control: no outputs"
                  or "four output rows drawn before the ask, outputs drawn during the menu")
              local buf, ci = z_open(ZNB[shape], name, mode, "print(y)")
              if variant == "lag" then
                O.arrive_now(buf, ci, "lag a\nlag b\nlag c\nlag d\n")
                vim.wait(500)
              end
              local resolves0, refused0 = z_resolves(name)
              printed, zmsgs = {}, {}
              local st, restore = z_menu(title_is(title))
              vim.lsp.buf.code_action()
              chk(label .. ": the menu is shown and holds the action (precondition)",
                  poll_for(function() return st.shown end, 4000) and st.chosen ~= nil)
              local rows0 = vim.api.nvim_buf_line_count(buf)
              if variant ~= "none" then
                vim.wait(300)
                O.arrive_now(buf, ci, OUT40)
                chk(label .. ": the outputs added rows while the menu was open (precondition)",
                    vim.api.nvim_buf_line_count(buf) > rows0 + 30)
              end
              local mid = lines_of(buf)
              local prow = buf_row(buf, "print(y)")
              poll_for(function() return st.picked end, MENU_MS + 3000)
              poll_for(function() return z_resolves(name) > resolves0 end, 3000)
              vim.wait(500)
              restore()
              local now = lines_of(buf)
              local resolves1, refused1, why = z_resolves(name)
              chk(label .. ": the picked action was sent to codeAction/resolve (precondition)", resolves1 == resolves0 + 1,
                  resolves1 - resolves0)
              chk(label .. ": the server took the action as the one it made (no resolve refused)", refused1 == refused0,
                  tostring(why))
              local want = title == "fake: edit" and z_insert_before(mid, prow, "# fixed") or z_fixed(mid)
              chk(label .. ": the resolved edit is applied on the rows now and every other row is as it is now",
                  vim.deep_equal(now, want), dump(now) .. " wanted " .. dump(want))
              chk(label .. ": nothing printed", #printed == 0, dump(printed))
              chk(label .. ": no warning or error message", #z_warns() == 0, dump(z_warns()))
              z_close(buf)
            end
          end
        end
      end
    end
    z_stop(name)
  end

  -- ═══ Z2nt: a completion item sent back to completionItem/resolve, its rows those of the answer ═══
  -- (the item's textEdit is put on the cell's rows when the answer comes; output rows drawn while the request was out
  -- move the cell between the ask and the answer, and rows drawn while the menu is open move it after: the server must get
  -- the item's rows as it made them, the cell's own)
  io.write("-- Z2nt completion item resolved, notebook mode\n")
  do
    local name = z_server({ "--answer-delay", "300" }, true)
    for _, variant in ipairs({ "flight", "menu", "none" }) do
      local label = ("Z2nt completion item resolved, the server gets its textEdit on the cell's rows [edit mode, %s]"):format(
          variant == "flight" and "outputs drawn while the completion request is out"
          or variant == "menu" and "outputs drawn while the menu is open" or "control: no outputs")
      local buf, ci, c = z_open(ZNB.comp, name, "edit", "o")
      vim.api.nvim_win_set_cursor(0, { buf_row(buf, "o") + 1, 1 })
      local got
      c:request("textDocument/completion", vim.lsp.util.make_position_params(0, c.offset_encoding),
          function(err, res) got = { err = err, res = res } end, buf)
      if variant == "flight" then
        vim.wait(100)
        O.arrive_now(buf, ci, OUT40)
      end
      poll_for(function() return got ~= nil end, 3000)
      if variant == "menu" then
        O.arrive_now(buf, ci, OUT40)
        vim.wait(300)
      end
      local item
      for _, it in ipairs(got and got.res and (got.res.items or got.res) or {}) do
        if it.label == "c" and it.textEdit then item = it end
      end
      local orow = buf_row(buf, "o")
      chk(label .. ": the item `c` came with its textEdit on the cursor's row (precondition)", item ~= nil
          and (variant == "menu" or item.textEdit.range.start.line == orow), dump(item))
      local res = item and c:request_sync("completionItem/resolve", item, 5000, buf)
      local detail = res and res.result and res.result.detail or ""
      chk(label .. ": the server got the item's textEdit on the cell's row 2 (`o`)", detail:find("got textEdit row 2$") ~= nil,
          detail)
      z_close(buf)
    end
    z_stop(name)
  end

  -- ═══ Z5nr: a round of two notebook-mode servers, the first answer kept while outputs arrive ═══
  io.write("-- Z5nr a round of two servers, notebook mode\n")
  do
    -- (A resolves the picked action first, ruff's way: the action of the kept answer was moved to the layout of the
    -- moment the round was read, and is sent back on those rows)
    local c_name = z_strict_server()
    local d_name = z_server({ "--answer-delay", "600" })
    for _, title in ipairs({ "fake: edit", "fake: fix all cells", "fake: fix all cells dc" }) do
      for _, mode in ipairs({ "command", "edit" }) do
        local label = ("Z5nr round of two servers, A's %s kept while outputs arrive, resolved when picked after the menu [%s]")
            :format(title, mode)
        local buf, ci, cc = z_open(ZNB.plain, c_name, mode, "print(y)")
        settle(buf, d_name)
        local resolves0, refused0 = z_resolves(c_name)
        printed, zmsgs = {}, {}
        local st, restore = z_menu(function(it) return it.action.title == title and it.ctx.client_id == cc.id end)
        vim.lsp.buf.code_action()
        vim.wait(250)
        O.arrive_now(buf, ci, "lag a\nlag b\nlag c\nlag d\n")
        chk(label .. ": the menu is shown after B's answer and holds A's action (precondition)",
            poll_for(function() return st.shown end, 4000) and st.chosen ~= nil)
        vim.wait(300)
        O.arrive_now(buf, ci, OUT40)
        local mid = lines_of(buf)
        local prow = buf_row(buf, "print(y)")
        poll_for(function() return st.picked end, MENU_MS + 3000)
        poll_for(function() return z_resolves(c_name) > resolves0 end, 3000)
        vim.wait(500)
        restore()
        local resolves1, refused1, why = z_resolves(c_name)
        chk(label .. ": the picked action was sent to codeAction/resolve (precondition)", resolves1 == resolves0 + 1,
            resolves1 - resolves0)
        chk(label .. ": the server took the action as the one it made (no resolve refused)", refused1 == refused0, tostring(why))
        local want = title == "fake: edit" and z_insert_before(mid, prow, "# fixed") or z_fixed(mid)
        chk(label .. ": the resolved edit is applied on the rows now, every other row is as it is now",
            vim.deep_equal(lines_of(buf), want), dump(lines_of(buf)) .. " wanted " .. dump(want))
        chk(label .. ": nothing printed and no warning or error message", #printed == 0 and #z_warns() == 0,
            dump(printed) .. dump(z_warns()))
        z_close(buf)
      end
    end
    z_stop(c_name)
    z_stop(d_name)
  end
end

pcall(function() vim.fn.delete(tmp, "rf") end)

if fails == 0 then
  io.write("\nALL RESOLVE CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nRESOLVE: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
