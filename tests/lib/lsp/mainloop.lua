-- A second Neovim whose main loop turns, for the specs of tests/spec/lsp that need what only a session's main loop
-- does. Neovim fires CursorMoved and CursorMovedI between two turns of its main loop, and a spec run by `luafile`
-- never reaches one (vim.wait handles events, not those checks), so a float that the next output frame would close
-- in a session stays open there. Such a case runs in a child: the same Neovim (vim.v.progpath), started --embed
-- --headless with the spec's environment (its isolation: the XDG folders and the plugin log of tests/lib/suite/
-- test_env.sh) and the plugin of the tree the spec runs in, and driven over RPC. Each call runs one Lua function in
-- the child and returns; between two calls the child's main loop turns, as a session's does between two keys or two
-- output frames. `dofile` this file in a spec; the child loads it too (ML.child is the child's side).
--
--   ML.start(root, lines, columns)   the child with the plugin set up (J.setup) and a screen of `lines` x `columns`;
--                                    its channel, or nil when it did not start
--   ML.call(ch, name, ...)           the child's function `name` (below) run with `...`; its result
--   ML.input(ch, keys)               keys typed in the child (nvim_input)
--   ML.wait(ch, pred, ms)            the child's state (`state` below) once pred(state) holds, or the last one after
--                                    `ms`; polled from here, every 50 ms
--   ML.stop(ch)
--   ML.float_cases(chk, o)           the floats of a notebook in a session while outputs are drawn above the cursor;
--                                    see there
--
-- The child's functions:
--   server(name, cmd, filetypes)     a language server config, enabled
--   open(path, names, held)          edit notebook `path` (no kernel starts), wait until the clients `names` are
--                                    initialized and hold it (`held(state of fake/state, uri)`); true when they do
--   cursor_on(text, col, mode)       the cursor on the row that is `text`, at byte `col`, in cell mode `mode`
--                                    ("command" or "edit")
--   arrive(idx, text)                cell `idx` gets the outputs `text`, written to its rows at once (O.arrive_now of
--                                    tests/lib/lsp/outputs.lua: an output frame)
--   lua(code, ...)                   Lua chunk `code` run with `...`
--   state()                          { floats = { { text, off } }, moved, row, col, srow, mode, hover_rows, hover_hl,
--                                    rows }: every float (`off`: its screen row less the cursor's), how many
--                                    CursorMoved and CursorMovedI fired since the setup, the cursor (0-based row, byte
--                                    column, screen row), the mode, the rows of Neovim's hover highlight (hover_hl:
--                                    whether this Neovim draws one) and the buffer's rows

local ML = {}
local C = {}
ML.child = C

-- ── the child's side ────────────────────────────────────────────────────────
function C.setup(root, lines, columns)
  package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
  vim.opt.runtimepath:prepend(root)
  vim.notify = function() end
  vim.o.lines, vim.o.columns = lines, columns
  C.J = require("jupynvim")
  C.J.setup({ log_level = "warn" })
  C.NB = require("jupynvim.notebook")
  C.CM = require("jupynvim.notebook.cellmode")
  C.O = dofile(root .. "/tests/lib/lsp/outputs.lua")
  C.moved = 0
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, { callback = function() C.moved = C.moved + 1 end })
  return vim.o.lines == lines
end

function C.server(name, cmd, filetypes)
  vim.lsp.config(name, { cmd = cmd, filetypes = filetypes })
  vim.lsp.enable(name)
  return true
end

function C.open(path, names)
  local start_kernel = C.J.start_kernel
  C.J.start_kernel = function() end
  local ok, buf = pcall(function()
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local b = vim.fn.bufnr(path)
    vim.wait(4000, function() return C.NB.get(b) ~= nil and vim.b[b].jupynvim_filetype ~= nil end, 20)
    vim.wait(300)
    return b
  end)
  C.J.start_kernel = start_kernel
  if not ok or not C.NB.get(buf) then return false end
  C.buf = buf
  local uri = vim.uri_from_bufnr(buf)
  for _, n in ipairs(names) do
    vim.wait(8000, function()
      local c = vim.lsp.get_clients({ bufnr = buf, name = n })[1]
      return c ~= nil and c.initialized
    end, 20)
    local c = vim.lsp.get_clients({ bufnr = buf, name = n })[1]
    if not c then return false end
    -- the server holds the notebook (the fake's own state: its documents, or its notebooks)
    local deadline = vim.uv.hrtime() / 1e6 + 5000
    while true do
      local res = c:request_sync("fake/state", {}, 2000, buf)
      local st = res and res.result
      if st and ((st.documents or {})[uri] ~= nil or (st.nb or {})[uri] ~= nil) then break end
      if vim.uv.hrtime() / 1e6 > deadline then return false end
      vim.wait(20)
    end
  end
  return true
end

local function row_of(text)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(C.buf, 0, -1, false)) do
    if l == text then return i - 1 end
  end
end
C.row = row_of

function C.cursor_on(text, col, mode)
  local r = row_of(text)
  if not r then return false end
  vim.api.nvim_win_set_cursor(0, { r + 1, col })
  if mode == "edit" then
    if C.CM.is_command(C.buf) then C.CM.enter_edit(C.buf) end
  elseif not C.CM.is_command(C.buf) then
    C.CM.enter_command(C.buf)
  end
  r = row_of(text)
  vim.api.nvim_win_set_cursor(0, { r + 1, col })
  return C.CM.is_command(C.buf) == (mode ~= "edit")
end

function C.arrive(idx, text)
  C.O.arrive_now(C.buf, idx, text)
  return true
end

function C.lua(code, ...)
  return assert(loadstring(code))(...)
end

function C.state()
  local win = vim.api.nvim_get_current_win()
  local cur = vim.api.nvim_win_get_cursor(win)
  local sp = vim.fn.screenpos(win, cur[1], cur[2] + 1)
  local floats = {}
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then
      floats[#floats + 1] = {
        text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false), "\n"),
        off = vim.api.nvim_win_get_position(w)[1] + 1 - sp.row,
      }
    end
  end
  local hover_rows = {}
  local ns = vim.api.nvim_get_namespaces()["nvim.lsp.hover_range"]
  if ns and C.buf then
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(C.buf, ns, 0, -1, {})) do hover_rows[#hover_rows + 1] = m[2] end
  end
  return {
    floats = floats, moved = C.moved, row = cur[1] - 1, col = cur[2], srow = sp.row,
    mode = vim.api.nvim_get_mode().mode, hover_rows = hover_rows, hover_hl = ns ~= nil,
    rows = C.buf and vim.api.nvim_buf_get_lines(C.buf, 0, -1, false) or {},
  }
end

function C.close_floats()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then pcall(vim.api.nvim_win_close, w, true) end
  end
  return true
end

-- ── the spec's side ─────────────────────────────────────────────────────────
-- (no argument may be nil: the arguments go as one array)
function ML.call(ch, name, ...)
  return vim.rpcrequest(ch, "nvim_exec_lua", "local a = { ... }; return _G.__jnv_ml[a[1]](unpack(a, 2))", { name, ... })
end

function ML.start(root, lines, columns)
  local ch = vim.fn.jobstart({ vim.v.progpath, "--embed", "--headless", "-u", "NONE", "-i", "NONE", "-n" }, { rpc = true })
  if ch <= 0 then return nil end
  local ok = pcall(vim.rpcrequest, ch, "nvim_exec_lua", "_G.__jnv_ml = dofile(...).child; return true",
    { root .. "/tests/lib/lsp/mainloop.lua" })
  if not ok or not ML.call(ch, "setup", root, lines or 50, columns or 120) then
    pcall(vim.fn.jobstop, ch)
    return nil
  end
  return ch
end

function ML.input(ch, keys)
  return vim.rpcrequest(ch, "nvim_input", keys)
end

function ML.wait(ch, pred, ms)
  local deadline = vim.uv.hrtime() / 1e6 + (ms or 3000)
  while true do
    local s = ML.call(ch, "state")
    if pred(s) then return s end
    if vim.uv.hrtime() / 1e6 > deadline then return s end
    vim.wait(50)
  end
end

function ML.stop(ch)
  pcall(vim.rpcrequest, ch, "nvim_exec_lua", "vim.cmd('qa!')", {})
  pcall(vim.fn.jobstop, ch)
  vim.fn.jobwait({ ch }, 3000)
end

local function has(s, text)
  for _, f in ipairs(s.floats) do
    if f.text:find(text, 1, true) then return f end
  end
  return nil
end
ML.has = has

-- The floats an answer (or a diagnostic) opens on a notebook in a session, while output frames are drawn above the
-- cursor. For each case of `o.cases`, in a child started once: notebook `o.path(tag)` opened with the servers
-- `o.servers` ({ name, cmd }), the cursor on row `o.word` at byte `o.col` in cell mode `case.mode`, the notebook
-- changed once (cell 1's output replaced: a version above 0), `case.keys` typed first when it has some (insert mode),
-- then `case.ask` (Lua run in the child) opens a float holding `case.text`. Then four frames, each one a row longer
-- (cell 1's output), with the main loop turning after each: the float holds and stays the same number of screen rows
-- from the cursor, and the rows Neovim highlights for a hover (`case.hover_row`: the text of the row it is on) are
-- that row's as it is now; then `case.close` (keys) closes it. A case with `case.code_first` changes the code (a
-- character typed into row `o.edit_row` from outside, the cursor kept) before the frames: then the first frame closes
-- it. Each check goes through `chk(label, ok, detail)`.
function ML.float_cases(chk, o)
  local dump = function(t) return vim.inspect(t):gsub("%s+", " ") end
  local ch = ML.start(o.root, 50, 120)
  chk(o.label .. ": a child Neovim runs with its main loop (precondition)", ch ~= nil)
  if not ch then return end
  for _, s in ipairs(o.servers) do ML.call(ch, "server", s[1], s[2], { "python" }) end
  local names = vim.tbl_map(function(s) return s[1] end, o.servers)
  for i, case in ipairs(o.cases) do
    local label = ("%s [%s]"):format(o.label, case.name)
    local up = ML.call(ch, "open", o.path("ml" .. i), names)
    chk(label .. ": the notebook is open and its server holds it (precondition)", up)
    if up then
      ML.call(ch, "arrive", 1, "uno\n")
      vim.wait(300)
      local mode_ok = ML.call(ch, "cursor_on", o.word, o.col, case.mode)
      chk(label .. ": the cursor is on the word in cell " .. case.mode .. " mode (precondition)", mode_ok)
      if case.keys then
        ML.input(ch, case.keys)
        vim.wait(200)
      end
      ML.call(ch, "lua", case.ask)
      local s0 = ML.wait(ch, function(st) return has(st, case.text) ~= nil end, 5000)
      local f0 = has(s0, case.text)
      chk(label .. ": the float shows the answer (precondition)", f0 ~= nil, dump(s0.floats))
      if f0 then
        vim.wait(200)
        s0 = ML.call(ch, "state")
        f0 = has(s0, case.text)
        chk(label .. ": and it is open still before the frames (precondition)", f0 ~= nil, dump(s0.floats))
      end
      if f0 then
        if case.code_first then
          ML.call(ch, "lua", [[
            local C, text = _G.__jnv_ml, ...
            local r = C.row(text)
            vim.bo[C.buf].modifiable = true
            vim.api.nvim_buf_set_text(C.buf, r, 0, r, 0, { "x" })
          ]], o.edit_row)
          vim.wait(200)
          local se = ML.call(ch, "state")
          chk(label .. ": the code edit alone (the cursor kept) leaves it open, as on a file (precondition)",
              has(se, case.text) ~= nil, dump(se.floats))
        end
        local held, offs, s = true, {}, s0
        for k = 1, 4 do
          ML.call(ch, "arrive", 1, string.rep("line\n", k + 1))
          vim.wait(250)
          s = ML.call(ch, "state")
          local f = has(s, case.text)
          if not f then held = false end
          offs[#offs + 1] = f and f.off or "closed"
          if case.code_first then break end
        end
        local moved_rows = s.row - s0.row
        chk(label .. ": the frames moved the cursor's row and its screen row, and Neovim fired the cursor's move (precondition)",
            s.moved > s0.moved and moved_rows > 0 and s.srow > s0.srow,
            ("events %d then %d, cursor row %d then %d, screen row %d then %d"):format(s0.moved, s.moved, s0.row, s.row,
              s0.srow, s.srow))
        if case.code_first then
          chk(label .. ": control: the code changed, so the frame's move of the cursor closes the float", not held, dump(offs))
        else
          chk(label .. ": the float stays open over 4 frames", held, dump(offs))
          local same = held
          for _, v in ipairs(offs) do
            if v ~= f0.off then same = false end
          end
          chk(label .. ": and it stays beside the text it is about (its screen row less the cursor's: " .. f0.off .. ")",
              same, dump(offs))
          -- (Neovim 0.12 highlights a hover's range, 0.11 does not)
          if case.hover_row and s.hover_hl then
            local want
            for r, l in ipairs(s.rows) do
              if l == case.hover_row then want = r - 1 end
            end
            local hr = s.hover_rows
            chk(label .. ": the hovered range is highlighted on the rows now (" .. case.hover_row .. ")",
                #hr > 0 and hr[1] == want and hr[#hr] == want, ("highlighted rows %s, that row now %s"):format(dump(hr),
                  tostring(want)))
          end
          ML.input(ch, case.close)
          local s2 = ML.wait(ch, function(st) return has(st, case.text) == nil end, 2000)
          chk(label .. ": control: " .. case.close_says .. " closes it", has(s2, case.text) == nil, dump(s2.floats))
        end
      end
      ML.input(ch, "<Esc>")
      vim.wait(100)
      ML.call(ch, "close_floats")
      ML.call(ch, "lua", "pcall(vim.api.nvim_buf_delete, _G.__jnv_ml.buf, { force = true })")
    end
  end
  ML.stop(ch)
end

return ML
