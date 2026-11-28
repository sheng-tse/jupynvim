-- The first frame of an open is the framed notebook: every paint from the open
-- on, forced or automatic, shows the cells in their boxes and the markdown
-- rendered, never the rows with no frames that the buffer holds before the
-- first render. And no paint shows the read's stand-in: the open a read hands
-- on runs before Neovim paints again (init.lua after_read), so the blank rows
-- the read leaves, the empty buffer of a new notebook and the empty buffer of a
-- jupynvim:// URI are never on screen.
--
-- A paint is the on_win of a decoration provider made before the open, for the
-- buffer named by the notebook's path once the notebook exists and its lines
-- hold `import math`. What a paint shows is read from the buffer's extmarks in
-- the notebook's border namespace: framed(buf) is the number of marks whose
-- virtual lines hold the top-left corner of a box (render.lua's box_chars().tl)
-- and the kinds of mark (virt_text, virt_lines, conceal, hl_group) on the row
-- of the heading `# first paint`. Both must equal those of the same notebook
-- once it has settled, read 1.5 s after the open (and the settled value must be
-- a framed one: five boxes and a rendered heading).
--
-- Paints happen in the main loop, which a script that waits in vim.wait never
-- reaches, so the checks run in a child Neovim as steps driven by timers, the
-- way a user's editor spends its time: the parent runs the child and prints
-- what it said. A paint the main loop made has no Lua frame under the
-- provider's callback ("automatic"); one made by a `redraw` of the plugin or a
-- command has them ("forced": its traceback is printed with a failure).
--
--   FF1  every paint is framed, and at least one paint happened, and the open asks
--        for no render after its own (it renders the notebook once), for each of:
--        (a) :e of the notebook, the kernel's start carried by the open, so the
--            notices of the open are in it
--        (b) :e! of it
--        (c) :tabe of a second copy
--        (d) a reopen after :w and :bwipeout with the cursor on cell 4, so the
--            undo file and the cursor sidecar are read
--        (e) the image renderer that draws images as text ("text")
--        (f) a remote open through the stub transport of remote_async_open_spec
--            (the placeholder's paints are not notebook rows and are not judged)
--        (g) :e with a FileType handler that redraws, as a plugin's can (the
--            frames exist before the filetype is set)
--        (h) :e of a notebook with a markdown cell that holds a picture, which
--            the render sends to the terminal, and (i) the fixture's own code
--            cell picture, each with a redraw queued by the transmission (the
--            request waits where Neovim cannot encode the escape itself, and
--            what is queued runs in the wait: the render pass waits for
--            nothing, so no paint can land in the middle of it)
--        and, in (a), that the events of what the open does (BufFilePost,
--        OptionSet, FileType) fire inside it: the hand-off of a read is nested;
--        and, in each member that begins with a read, that the read's open
--        runs once (the SafeState and the scheduled function share one run)
--   FF2  Render.render_now drops a refresh scheduled before it: refresh then
--        render_now, in one tick, is one render. Guards: refresh then
--        refresh_sync is two, render_now then refresh is two. It asks for no
--        picture before it returns (the first frame does not wait for one) and
--        the pictures are asked for in the next tick
--   FF3  guard: Esc from edit mode (enter_command) still paints at once
--   FF4  no paint shows the read's stand-in, for each member above and for these
--        (also judged by FF1, with the checks of the member above):
--        (j) :e! typed in the window of (f)'s remote notebook, its answer held
--            as in (f): the placeholder line is painted, never a stand-in
--        (k) :e jupynvim://slow<path> typed for a second copy (the URI form
--            remote_async_open_spec uses; the empty URI buffer is watched too)
--        (l) :e of a path that does not exist (a new notebook: one framed
--            empty code cell; with a BufReadCmd Neovim never fires BufNewFile,
--            see (l2))
--        (l2) guard: the BufNewFile hand-off, run by taking the *.ipynb
--            BufReadCmd out of the group for the one :e
--        (m) a normal-mode mapping whose Lua callback runs vim.cmd.edit(path),
--            as file explorers open a file, its key fed as typed input
--        (n) an insert-mode mapping '<Cmd>stopinsert | edit path<CR>', as
--            pickers open their choice, fed as `i` and its key
--        (o) guard: vim.cmd.edit(path) inside a vim.defer_fn callback (a read
--            inside an event, which runs what it scheduled before the paint)
--        (p) :bdelete of a notebook, then :buffer of it typed (the read of an
--            unloaded notebook buffer, its old notebook kept)
--        A stand-in paint is a paint of a watched buffer (the member's target,
--        and the jupynvim:// buffer of (k)) in which every line is blank and the
--        buffer's notebook, when it has one, holds no box.
--
-- It prints the open's synchronous time, render_now's time, the time of the
-- forced redraws in the open and the renders from the read until the first
-- frame's follow-up work (the budgets of the plan).
-- Run from the repo root through tests/lib/suite/test_env.sh.

local CHILD = vim.env.JNV_FF_CHILD == "1"
if not CHILD then
  local spec = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
  local out = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-c", "luafile " .. spec },
    { text = true, env = vim.tbl_extend("force", vim.fn.environ(), { JNV_FF_CHILD = "1" }),
      timeout = 600000 }):wait()
  -- the plugin's graphics commands (the clear at exit) go to the child's stdout when no
  -- terminal UI is attached; they are not for the log
  local function clean(t) return ((t or ""):gsub("\27_G.-\27\\", ""):gsub("_Ga=[^\n\\]*\\", "")) end
  io.write(clean(out.stdout))
  io.write(clean(out.stderr))
  if out.code == 0 then
    vim.cmd("qa!")
  else
    io.write(("FAIL the child Neovim of the spec ended with %s\n"):format(tostring(out.code)))
    vim.cmd("cquit 1")
  end
  return
end

vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local uv = vim.uv
local REPO = vim.fn.getcwd()
local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
local function note(fmt, ...) io.write("  # " .. string.format(fmt, ...) .. "\n") end

local KP = vim.env.JNV_KERNEL_PYTHON
if not KP or KP == "" or vim.fn.executable(KP) ~= 1 then
  io.write("FAIL JNV_KERNEL_PYTHON names an interpreter (run through tests/lib/suite/test_env.sh)\n")
  vim.cmd("cquit 1")
end
vim.env.MPLBACKEND = "Agg"

local tmp = vim.fn.tempname() .. "-firstframe"
vim.fn.mkdir(tmp, "p")
local RHOME = tmp .. "/rhome"
vim.fn.mkdir(RHOME, "p")
-- images go to a file, never to a terminal of the machine
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()
local CORE = vim.fn.fnamemodify("core/target/release/jupynvim-core", ":p")
local USERBASE = vim.trim(vim.fn.system({ KP, "-c", "import site; print(site.getuserbase())" }))
local RELAY = vim.fn.fnamemodify("tests/lib/remote/delay_relay.py", ":p")
local TRIGGER = tmp .. "/hold"
local FIXTURE = REPO .. "/tests/fixtures/fast_open/first_frame.ipynb"

-- ── the paints ───────────────────────────────────────────────────────────

local NB = require("jupynvim.notebook")
local NS = vim.api.nvim_create_namespace("first_frame_spec")
local CORNER = "\u{256d}"   -- render.lua box_chars().tl
-- watch: the names of buffers other than the target whose paints are looked at for the read's
-- stand-in (the jupynvim:// buffer of a URI read); shows: what makes a paint one of the notebook
-- (default: its rows hold `import math`)
local P = { on = false, target = nil, watch = {}, shows = nil, list = {}, pre = {}, stand = {},
            opening = 0, starts = 0, errors = {} }

local function real(p) return uv.fs_realpath(p) or p end

local function framed_of(buf, nb, lines)
  local marks = vim.api.nvim_buf_get_extmarks(buf, nb.border_ns, 0, -1, { details = true })
  local row
  for i, l in ipairs(lines) do
    if l:find("# first paint", 1, true) then row = i - 1; break end
  end
  local corners, kinds = 0, {}
  for _, m in ipairs(marks) do
    local d = m[4] or {}
    if d.virt_lines then
      local has = false
      for _, vl in ipairs(d.virt_lines) do
        for _, chunk in ipairs(vl) do
          if type(chunk[1]) == "string" and chunk[1]:find(CORNER, 1, true) then has = true end
        end
      end
      if has then corners = corners + 1 end
    end
    if row and m[2] == row then
      if d.virt_text then kinds.virt_text = true end
      if d.virt_lines then kinds.virt_lines = true end
      if d.conceal ~= nil then kinds.conceal = true end
      if d.hl_group then kinds.hl_group = true end
    end
  end
  local names = {}
  for k in pairs(kinds) do names[#names + 1] = k end
  table.sort(names)
  return { corners = corners, kinds = table.concat(names, ",") }
end
local function same(a, b) return a.corners == b.corners and a.kinds == b.kinds end
local function show(f) return ("%d boxes, kinds [%s]"):format(f.corners, f.kinds) end

vim.api.nvim_set_decoration_provider(NS, {
  on_start = function() P.starts = P.starts + 1 end,
  on_win = function(_, _, buf)
    if not P.on then return end
    -- a paint the main loop made has no caller; one a command or a redraw made does
    local forced = debug.getinfo(2, "S") ~= nil
    local tb = forced and debug.traceback("", 2) or nil
    local ok, err = pcall(function()
      local name = real(vim.api.nvim_buf_get_name(buf))
      if name ~= P.target and not P.watch[name] then return end
      local nb = NB.get(buf)
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      -- the read's stand-in: every row blank, and no box of a notebook on them
      local blank = true
      for _, l in ipairs(lines) do
        if l:find("%S") then blank = false; break end
      end
      for _, l in ipairs(lines) do
        -- the remote open's placeholder line (init.lua opening_text)
        if l:find("  Opening slow:", 1, true) then P.opening = P.opening + 1; break end
      end
      if blank and (not nb or framed_of(buf, nb, lines).corners == 0) then
        P.stand[#P.stand + 1] = { forced = forced, tb = tb, lines = #lines, name = name, nb = nb ~= nil }
      end
      if name ~= P.target or not nb then return end
      local has = false
      if P.shows then
        has = P.shows(buf, nb, lines)
      else
        for _, l in ipairs(lines) do
          if l:find("import math", 1, true) then has = true; break end
        end
      end
      local f = framed_of(buf, nb, lines)
      if not has then
        -- the rows the read leaves until the open fills them (blank lines): the frames of the
        -- notebook that was there before must not be on them
        P.pre[#P.pre + 1] = { forced = forced, tb = tb, framed = f }
        return
      end
      P.list[#P.list + 1] = { n = #P.list + 1, forced = forced, tb = tb, framed = f }
    end)
    if not ok then P.errors[#P.errors + 1] = tostring(err) end
  end,
})

-- ── what the open does, in numbers ───────────────────────────────────────

local T = { armed = false, starts = {} }
vim.api.nvim_create_autocmd("BufReadCmd", {
  pattern = "*.ipynb",
  callback = function()
    if T.armed then
      T.armed = false
      T.t0, T.n0, T.open_ms, T.after_n, T.now_ms, T.redraw_ms = uv.hrtime(), nil, nil, nil, nil, nil
      T.now_done, T.refresh_after_now = nil, nil
    end
  end,
})

-- the events the open fires inside itself, after the read that handed it on. An autocommand that is
-- not nested blocks the events of what it does (BufFilePost, OptionSet, BufEnter), so a hand-off
-- that is not nested (init.lua after_read) would leave them out
local EV = {}
for _, e in ipairs({ "BufFilePost", "OptionSet", "FileType" }) do
  vim.api.nvim_create_autocmd(e, {
    callback = function() if T.t0 and not T.open_ms then EV[e] = (EV[e] or 0) + 1 end end,
  })
end

local J = require("jupynvim")
local Render = require("jupynvim.notebook.render")
local CellMode = require("jupynvim.notebook.cellmode")
local setup_opts = {
  core_path = CORE, auto_install = false, auto_venv = false, log_level = "warn",
  image_renderer = "placeholder",
  remote = {
    slow = { host = "slow.invalid",
             transport_cmd = { "python3", "-I", RELAY, TRIGGER, "env", "JNV_SIDE=remote", "HOME=" .. RHOME,
                               "PYTHONUSERBASE=" .. USERBASE, CORE } },
  },
}
J.setup(setup_opts)
do
  local real_open = J.open
  J.open = function(...)
    local t = uv.hrtime()
    if T.t0 then T.opens = (T.opens or 0) + 1 end
    if T.t0 and not T.n0 then T.n0 = Render._render_n or 0 end
    local r = vim.F.pack_len(real_open(...))
    if T.t0 and not T.open_ms then T.open_ms = (uv.hrtime() - t) / 1e6 end
    return vim.F.unpack_len(r)
  end
  local real_now = Render.render_now
  if real_now then
    Render.render_now = function(...)
      local t = uv.hrtime()
      local r = vim.F.pack_len(real_now(...))
      T.now_ms = (uv.hrtime() - t) / 1e6
      if T.t0 and not T.open_ms then T.now_done = true end
      return vim.F.unpack_len(r)
    end
  end
  -- a refresh asked for inside the open after its render: the second render of the open
  local real_ref = Render.refresh
  Render.refresh = function(...)
    if T.now_done and T.t0 and not T.open_ms then T.refresh_after_now = (T.refresh_after_now or 0) + 1 end
    return real_ref(...)
  end
  local real_start = J.start_kernel
  J.start_kernel = function(b, name, opts)
    T.starts[#T.starts + 1] = { carried = type(opts) == "table" and opts.carried == true }
    return real_start(b, name, opts)
  end
  local real_after = J._after_paint
  J._after_paint = function(...)
    if T.n0 and not T.after_n then T.after_n = (Render._render_n or 0) - T.n0 end
    return real_after(...)
  end
end
-- the time the open spends in its forced redraws: the paint of the framed notebook, which the
-- open now makes before it returns (it was made after it before)
do
  local real_cmd = vim.cmd
  vim.cmd = setmetatable({}, {
    __call = function(_, c, ...)
      if c == "redraw" and T.t0 and not T.open_ms then
        local t = uv.hrtime()
        local r = vim.F.pack_len(real_cmd(c, ...))
        T.redraw_ms = (T.redraw_ms or 0) + (uv.hrtime() - t) / 1e6
        return vim.F.unpack_len(r)
      end
      return real_cmd(c, ...)
    end,
    __index = function(_, k) return real_cmd[k] end,
  })
end
local notes = {}
vim.notify = function(msg, level) notes[#notes + 1] = { msg = tostring(msg), level = level } end

-- ── steps driven by timers ───────────────────────────────────────────────

local co
local function step(...)
  local ok, err = coroutine.resume(co, ...)
  if not ok then
    io.write("FAIL the spec stopped: " .. tostring(err) .. "\n")
    vim.cmd("cquit 2")
  end
end
-- wait up to ms for cond (or just ms), in the main loop, so it paints
local function wait(ms, cond, every)
  local t0 = uv.hrtime()
  local function poll()
    local done = cond and cond()
    if done or (uv.hrtime() - t0) / 1e6 >= ms then
      step(done and true or false)
      return
    end
    vim.defer_fn(poll, every or 10)
  end
  vim.defer_fn(poll, every or 10)
  return coroutine.yield()
end
local function case(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then chk(name .. " ran to its end", false, err) end
end

-- an Ex command run from the main loop's input, as a typed one is: the loop paints once it is
-- done, before the callbacks it scheduled (a command made by a call from a timer does not)
local function typed(cmd)
  vim.api.nvim_feedkeys(vim.keycode("<Cmd>" .. cmd .. "<CR>"), "nt", false)
end

local function find_buf(target)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and real(vim.api.nvim_buf_get_name(b)) == target then return b end
  end
end
local function has_code(buf)
  for _, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if l:find("import math", 1, true) then return true end
  end
  return false
end
local function copy(dir, name)
  vim.fn.mkdir(dir, "p")
  local p = dir .. "/" .. (name or "first_frame.ipynb")
  vim.fn.writefile(vim.fn.readfile(FIXTURE, "b"), p, "b")
  return p
end
-- the fixture with a markdown cell holding an embedded picture after its first code cell: the
-- picture is sent when the cell is rendered, so what the render waits for is met in the middle of
-- the pass
local function copy_with_md_image(dir)
  local text = table.concat(vim.fn.readfile(FIXTURE), "\n")
  local png = vim.json.decode(text).cells[4].outputs[1].data["image/png"]
  local marker = '  {\n   "cell_type": "markdown",\n   "id": "c3",'
  local at = assert(text:find(marker, 1, true), "the fixture's third cell")
  local cell = '  {\n   "cell_type": "markdown",\n   "id": "c9",\n   "metadata": {},\n   "source": "# pic\\n![p](data:image/png;base64,'
    .. png .. ')\\nend"\n  },\n'
  vim.fn.mkdir(dir, "p")
  local p = dir .. "/first_frame.ipynb"
  vim.fn.writefile(vim.split(text:sub(1, at - 1) .. cell .. text:sub(at), "\n"), p)
  return p
end
-- A picture's transmission is a request that waits where Neovim cannot encode the escape itself,
-- and what is queued runs in that wait: the outputs' rows arriving from the library redraw the
-- windows of notebooks (init.lua _on_outtext_doc). For the stretch of `fn`, every transmission
-- queues such a redraw, so the wait of a request made in the middle of a render pass is certain
-- to paint, whenever the library's rows would have come.
local function with_painting_transmit(fn)
  local Image = require("jupynvim.notebook.image")
  local orig = Image.ensure_transmitted
  Image.ensure_transmitted = function(...)
    vim.schedule(function() pcall(vim.cmd, "redraw") end)
    return orig(...)
  end
  local ok, err = pcall(fn)
  Image.ensure_transmitted = orig
  if not ok then error(err, 0) end
end
local function clear_all()
  pcall(vim.cmd, "silent! tabonly")
  pcall(vim.cmd, "silent! %bwipeout!")
  wait(300)
end

-- one member of FF1 and FF4: `go` starts the open (a command, a call); the notebook is up when a
-- buffer named `path` holds a notebook (a new one, when o.old is given) for which o.up(buf, nb)
-- holds (default: it shows the code); then 1.5 s. Options: o.old, o.no_read (the open does not
-- begin with a read), o.up, o.shows (what makes a paint one of the notebook), o.watch (names of
-- other buffers whose paints are judged for the stand-in), o.boxes (the settled notebook's boxes,
-- default five, with a rendered heading unless o.heading is false)
local function member(label, path, go, o)
  o = o or {}
  local old = o.old
  P.list, P.pre, P.errors, P.target, P.on = {}, {}, {}, real(path), true
  P.stand, P.watch, P.shows, P.opening = {}, {}, o.shows, 0
  for _, n in ipairs(o.watch or {}) do P.watch[n] = true end
  -- the numbers are of an open that begins with a read
  T.t0, T.n0, T.open_ms, T.after_n, T.now_ms, T.redraw_ms = nil, nil, nil, nil, nil, nil
  T.now_done, T.refresh_after_now, T.opens = nil, nil, nil
  T.armed = not o.no_read
  for k in pairs(EV) do EV[k] = nil end
  go()
  local buf, nb
  local up = wait(30000, function()
    buf = find_buf(real(path))
    nb = buf and NB.get(buf)
    if not (nb ~= nil and nb ~= old) then return false end
    if o.up then return o.up(buf, nb) end
    return has_code(buf)
  end)
  chk(("FF1 %s the notebook comes up"):format(label), up, not up and (buf and
    ("buffer %d %s, %s, %d line(s)%s"):format(buf, vim.api.nvim_buf_get_name(buf), nb and "a notebook" or "no notebook",
      vim.api.nvim_buf_line_count(buf), nb and (", " .. show(framed_of(buf, nb, vim.api.nvim_buf_get_lines(buf, 0, -1, false)))) or "")
    or ("no buffer of that name; notices: " .. vim.inspect(vim.list_slice(notes, math.max(1, #notes - 2))))))
  if not up then P.on = false; return nil end
  wait(1500)
  P.on = false
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local settled = framed_of(buf, nb, lines)
  local boxes = o.boxes or 5
  chk(("FF1 %s the settled notebook is framed (%d box%s%s): %s"):format(label, boxes, boxes == 1 and "" or "es",
        o.heading == false and "" or " and a rendered heading", show(settled)),
      settled.corners == boxes and (o.heading == false or settled.kinds ~= ""))
  chk(("FF1 %s at least one paint of the notebook happened"):format(label), #P.list >= 1, #P.list)
  local bad
  for _, p in ipairs(P.list) do
    if not same(p.framed, settled) then bad = p; break end
  end
  local nforced = 0
  for _, p in ipairs(P.list) do if p.forced then nforced = nforced + 1 end end
  note("%s: %d paints (%d forced, %d automatic)", label, #P.list, nforced, #P.list - nforced)
  note("budget %s: the open's synchronous part %s ms, render_now %s ms, its forced redraws %s ms, do_render calls from the read to the follow-up work: %s",
    label, T.open_ms and ("%.1f"):format(T.open_ms) or "(no read)", T.now_ms and ("%.1f"):format(T.now_ms) or "(none)",
    T.redraw_ms and ("%.1f"):format(T.redraw_ms) or "(none)", tostring(T.after_n))
  -- the hand-off runs the open of a read once, whichever of the SafeState and the scheduled function
  -- comes first
  if T.t0 then
    chk(("FF1 %s the read's open runs once (%d call(s) of open)"):format(label, T.opens or 0), T.opens == 1, T.opens)
  end
  if T.open_ms and T.now_ms then
    chk(("FF1 %s the open asks for no render after render_now (the notebook is rendered once)"):format(label),
        (T.refresh_after_now or 0) == 0, T.refresh_after_now)
  end
  chk(("FF1 %s every paint is framed"):format(label), bad == nil, bad and
    ("paint %d of %d, %s: %s, the settled notebook has %s%s"):format(bad.n, #P.list,
      bad.forced and "forced" or "automatic", show(bad.framed), show(settled),
      bad.tb and ("\n" .. bad.tb) or ""))
  local stale
  for _, p in ipairs(P.pre) do
    if p.framed.corners > 0 then stale = p; break end
  end
  chk(("FF1 %s no paint before the open fills the buffer shows frames on its blank rows (%d such paints)"):format(label, #P.pre),
    stale == nil, stale and ("%s, %s%s"):format(stale.forced and "forced" or "automatic", show(stale.framed),
      stale.tb and ("\n" .. stale.tb) or ""))
  chk(("FF1 %s no error in the paint's own reading"):format(label), #P.errors == 0, P.errors[1])
  if o.events then
    chk(("FF1 %s the events of the open fire in it (BufFilePost %d, OptionSet %d, FileType %d)"):format(label,
        EV.BufFilePost or 0, EV.OptionSet or 0, EV.FileType or 0),
      (EV.BufFilePost or 0) >= 1 and (EV.OptionSet or 0) >= 1 and (EV.FileType or 0) >= 1)
  end
  -- FF4: the read's stand-in is never painted
  local nauto = 0
  for _, p in ipairs(P.stand) do if not p.forced then nauto = nauto + 1 end end
  local first = P.stand[1]
  note("%s: %d stand-in paints (%d automatic)", label, #P.stand, nauto)
  chk(("FF4 %s no paint shows the read's stand-in (%d such paints)"):format(label, #P.stand), first == nil,
    first and ("the first: %s paint of %s, %d blank line(s), %s%s"):format(first.forced and "forced" or "automatic",
      first.name, first.lines, first.nb and "a notebook with no box" or "no notebook yet",
      first.tb and ("\n" .. first.tb) or ""))
  return buf, nb
end

-- the relay holds the remote backend's next answer for `ms`, so the placeholder of the open is on
-- screen first
local function hold(ms)
  local f = assert(io.open(TRIGGER .. ".new", "w"))
  f:write(tostring(ms))
  f:close()
  os.rename(TRIGGER .. ".new", TRIGGER)
end

local function main()
  -- ── (a) :e, the start carried ─────────────────────────────────────────
  local pa = copy(tmp .. "/a")
  local buf_a, nb_a
  local buf_f, nb_f, pf_f   -- (f)'s remote notebook, which (j) reads again
  case("FF1 (a)", function()
    buf_a, nb_a = member("(a) :e", pa, function() typed("edit " .. vim.fn.fnameescape(pa)) end, { events = true })
    chk("FF1 (a) the open carried the kernel's start (its notices are in the open)",
      #T.starts >= 1 and T.starts[1].carried == true, vim.inspect(T.starts))
  end)

  -- ── (b) :e! ───────────────────────────────────────────────────────────
  case("FF1 (b)", function()
    if buf_a and vim.api.nvim_buf_is_valid(buf_a) then
      vim.api.nvim_set_current_buf(buf_a)
      member("(b) :e!", pa, function() typed("edit!") end, { old = nb_a })
    else
      chk("FF1 (b) the notebook of (a) is there to be read again", false)
    end
  end)

  -- ── FF2, FF3 on the settled notebook ──────────────────────────────────
  case("FF2", function()
    clear_all()
    local pf = copy(tmp .. "/f2")
    vim.cmd("edit " .. vim.fn.fnameescape(pf))
    local buf, nb
    wait(30000, function()
      buf = find_buf(real(pf)); nb = buf and NB.get(buf)
      return nb ~= nil and has_code(buf) and nb.kernel_ready == true
    end)
    chk("FF2 the notebook is up with its kernel", nb ~= nil and nb.kernel_ready == true)
    if not nb then return end
    -- settled: no render for a while
    local last = Render._render_n
    for _ = 1, 40 do
      wait(100)
      if Render._render_n == last then break end
      last = Render._render_n
    end
    local function count(fn)
      local n0 = Render._render_n
      fn()
      wait(150)
      return Render._render_n - n0
    end
    local ok_now = type(Render.render_now) == "function"
    chk("FF2 Render.render_now exists", ok_now)
    if ok_now then
      local n = count(function() Render.refresh(nb); Render.render_now(nb) end)
      chk("FF2 refresh then render_now, in one tick, is one render", n == 1, n)
      n = count(function() Render.refresh(nb); Render.refresh_sync(nb) end)
      chk("FF2 guard: refresh then refresh_sync is two renders", n == 2, n)
      n = count(function() Render.render_now(nb); Render.refresh(nb) end)
      chk("FF2 guard: render_now then refresh is two renders (one asked for after it renders as usual)", n == 2, n)
      n = count(function() Render.refresh(nb); Render.refresh(nb) end)
      chk("FF2 guard: two refreshes in one tick are still one render", n == 1, n)
      -- the first frame is painted before any picture is sent: the pictures are prepared and sent from
      -- Image.sync_view, so render_now asks it for none before it returns
      local Image = require("jupynvim.notebook.image")
      local ask, asked = Image.sync_view, 0
      Image.sync_view = function(...) asked = asked + 1; return ask(...) end
      Render.render_now(nb)
      local at_return = asked
      wait(150)
      Image.sync_view = ask
      chk("FF2 render_now asks for no picture before it returns", at_return == 0, at_return)
      chk("FF2 the pictures are asked for in the next tick", asked >= 1, asked)
    end
    -- ── FF3 ───────────────────────────────────────────────────────────
    P.on = false
    CellMode.enter_edit(buf)
    wait(50)
    local s0 = P.starts
    CellMode.enter_command(buf)
    chk("FF3 enter_command from edit mode still paints at once", P.starts > s0, ("%d -> %d"):format(s0, P.starts))
  end)

  -- ── (c) :tabe of a second copy ────────────────────────────────────────
  case("FF1 (c)", function()
    clear_all()
    local pc = copy(tmp .. "/c")
    member("(c) :tabe", pc, function() typed("tabedit " .. vim.fn.fnameescape(pc)) end)
  end)

  -- ── (d) a reopen with the undo file and the cursor sidecar ───────────
  case("FF1 (d)", function()
    clear_all()
    local pd = copy(tmp .. "/d")
    vim.cmd("edit " .. vim.fn.fnameescape(pd))
    local buf, nb
    wait(30000, function()
      buf = find_buf(real(pd)); nb = buf and NB.get(buf)
      return nb ~= nil and has_code(buf)
    end)
    chk("FF1 (d) the first open of the notebook", nb ~= nil)
    if not nb then return end
    wait(800)
    local ranges = CellMode.ranges(buf)
    -- an edit in cell 5 (an undo step for the undo file) and the cursor in cell 4
    CellMode.with_modifiable(buf, function()
      local r5 = ranges[5]
      vim.api.nvim_buf_set_text(buf, r5.start, 5, r5.start, 5, { "2" })
    end)
    vim.api.nvim_win_set_cursor(0, { ranges[4].start + 1, 0 })
    vim.cmd("silent write")
    wait(300)
    local uf = vim.api.nvim_buf_call(buf, function() return vim.fn.undofile(pd) end)
    chk("FF1 (d) the write left an undo file", uf ~= "" and vim.fn.filereadable(uf) == 1, uf)
    vim.cmd("bwipeout! " .. buf)
    wait(500)
    member("(d) reopen with the undo file and the sidecar", pd, function() typed("edit " .. vim.fn.fnameescape(pd)) end)
  end)

  -- ── (e) images drawn as text ──────────────────────────────────────────
  case("FF1 (e)", function()
    clear_all()
    local pe = copy(tmp .. "/e")
    local was = J.config.image_renderer
    J.config.image_renderer = "text"
    local ok, err = pcall(member, "(e) images as text", pe, function() typed("edit " .. vim.fn.fnameescape(pe)) end)
    J.config.image_renderer = was
    if not ok then error(err, 0) end
  end)

  -- ── (g) a FileType handler that paints ───────────────────────────────
  case("FF1 (g)", function()
    clear_all()
    local pg = copy(tmp .. "/g")
    local group = vim.api.nvim_create_augroup("first_frame_spec_g", { clear = true })
    local ran = 0
    vim.api.nvim_create_autocmd("FileType", {
      group = group, pattern = "python",
      callback = function(a)
        if real(vim.api.nvim_buf_get_name(a.buf)) ~= real(pg) then return end
        ran = ran + 1
        vim.cmd("redraw")
        pcall(vim.api.nvim__redraw, { valid = false })
      end,
    })
    local ok, err = pcall(member, "(g) a FileType handler that redraws", pg,
      function() typed("edit " .. vim.fn.fnameescape(pg)) end)
    vim.api.nvim_del_augroup_by_id(group)
    chk("FF1 (g) the handler ran in the open", ran >= 1, ran)
    if not ok then error(err, 0) end
  end)

  -- ── (h) a markdown cell with an embedded picture ────────────────────
  case("FF1 (h)", function()
    clear_all()
    local ph = copy_with_md_image(tmp .. "/h")
    local buf
    with_painting_transmit(function()
      buf = member("(h) a markdown cell with an embedded picture", ph,
        function() typed("edit " .. vim.fn.fnameescape(ph)) end)
    end)
    local text = buf and table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") or ""
    chk("FF1 (h) the picture is in the notebook as its placeholder, not as the data", text:find("jupynvim-img:", 1, true) ~= nil
      and not text:find("base64", 1, true), text:sub(1, 200))
  end)

  -- ── (i) a code cell's picture sent while the notebook renders ─────────
  case("FF1 (i)", function()
    clear_all()
    local pi = copy(tmp .. "/i")
    with_painting_transmit(function()
      member("(i) a code cell's picture sent while the notebook renders", pi,
        function() typed("edit " .. vim.fn.fnameescape(pi)) end)
    end)
  end)

  -- ── (f) a remote open through the stub transport ─────────────────────
  case("FF1 (f)", function()
    clear_all()
    local pf = copy(RHOME, "first_frame.ipynb")
    local cl = J.client_for("slow")
    local err = cl:call_sync("fs_stat", { path = "/" }, 20000)
    chk("FF1 (f) the stub backend answers", not err, err)
    if err then return end
    -- the answer to the open is held back, so the placeholder is on screen first
    hold(400)
    local bf, nbf = member("(f) a remote open", pf, function() J.open(pf, { alias = "slow" }) end, { no_read = true })
    local buf = find_buf(real(pf))
    local nb = buf and NB.get(buf)
    chk("FF1 (f) it is the notebook of the remote", nb ~= nil and nb.alias == "slow")
    chk("FF1 (f) the placeholder line was painted", P.opening >= 1, P.opening)
    buf_f, nb_f, pf_f = bf, nbf, pf
  end)

  -- ── (j) :e! typed in the window of (f)'s remote notebook ─────────────
  case("FF1 (j)", function()
    if not (buf_f and vim.api.nvim_buf_is_valid(buf_f)) then
      chk("FF1 (j) the remote notebook of (f) is there to be read again", false)
      return
    end
    vim.api.nvim_set_current_buf(buf_f)
    local _, nb = member("(j) :e! of a remote notebook", pf_f, function() hold(400); typed("edit!") end, { old = nb_f })
    chk("FF1 (j) it is the notebook of the remote", nb ~= nil and nb.alias == "slow")
    chk("FF1 (j) the placeholder line was painted", P.opening >= 1, P.opening)
  end)

  -- ── (k) :e jupynvim://slow<path> typed for a second copy ─────────────
  case("FF1 (k)", function()
    clear_all()
    local pk = copy(RHOME .. "/k")
    local uri = "jupynvim://slow" .. pk
    local _, nb = member("(k) :e of a jupynvim:// URI", pk,
      function() hold(400); typed("edit " .. vim.fn.fnameescape(uri)) end, { watch = { uri } })
    chk("FF1 (k) it is the notebook of the remote", nb ~= nil and nb.alias == "slow")
    chk("FF1 (k) the placeholder line was painted", P.opening >= 1, P.opening)
    chk("FF1 (k) the URI buffer is gone", vim.fn.bufexists(uri) == 0, vim.fn.bufexists(uri))
  end)

  -- ── (l) :e of a path that does not exist: a new notebook ─────────────
  -- one empty code cell, in its box
  local new_nb = {
    up = function(buf, nb)
      return framed_of(buf, nb, vim.api.nvim_buf_get_lines(buf, 0, -1, false)).corners == 1
    end,
    shows = function() return true end,
    boxes = 1, heading = false,
  }
  case("FF1 (l)", function()
    clear_all()
    vim.fn.mkdir(tmp .. "/l", "p")
    -- the open names a new notebook by its directory's real path
    local pl = real(tmp .. "/l") .. "/new.ipynb"
    member("(l) :e of a path that does not exist", pl,
      function() typed("edit " .. vim.fn.fnameescape(pl)) end, new_nb)
  end)

  -- ── (l2) guard: the BufNewFile hand-off ──────────────────────────────
  -- Neovim fires BufNewFile for a file that does not exist only when no BufReadCmd matches it, so
  -- the BufReadCmds of the pattern are taken out for the one :e and put back
  case("FF1 (l2)", function()
    clear_all()
    vim.fn.mkdir(tmp .. "/l2", "p")
    local pl = real(tmp .. "/l2") .. "/new.ipynb"
    local saved = {}
    for _, a in ipairs(vim.api.nvim_get_autocmds({ event = "BufReadCmd", pattern = "*.ipynb" })) do
      saved[#saved + 1] = { group = a.group, callback = a.callback }
      vim.api.nvim_del_autocmd(a.id)
    end
    chk("FF1 (l2) the *.ipynb BufReadCmds were found", #saved >= 1, #saved)
    local fired = 0
    local id = vim.api.nvim_create_autocmd("BufNewFile", { pattern = "*.ipynb", callback = function() fired = fired + 1 end })
    local ok, err = pcall(member, "(l2) :e with the BufNewFile hand-off", pl,
      function() typed("edit " .. vim.fn.fnameescape(pl)) end,
      vim.tbl_extend("force", new_nb, { no_read = true }))
    pcall(vim.api.nvim_del_autocmd, id)
    for _, a in ipairs(saved) do
      vim.api.nvim_create_autocmd("BufReadCmd", { group = a.group, pattern = "*.ipynb", callback = a.callback })
    end
    chk("FF1 (l2) BufNewFile fired for the read", fired >= 1, fired)
    if not ok then error(err, 0) end
  end)

  -- ── (m) a normal-mode mapping that runs :edit (a file explorer) ──────
  case("FF1 (m)", function()
    clear_all()
    local pm = copy(tmp .. "/m")
    vim.keymap.set("n", "<F9>", function() vim.cmd.edit(vim.fn.fnameescape(pm)) end)
    local ok, err = pcall(member, "(m) a mapping that runs :edit", pm,
      function() vim.api.nvim_feedkeys(vim.keycode("<F9>"), "t", false) end)
    pcall(vim.keymap.del, "n", "<F9>")
    if not ok then error(err, 0) end
  end)

  -- ── (n) an insert-mode <Cmd> mapping that leaves insert mode (a picker) ─
  case("FF1 (n)", function()
    clear_all()
    local pn = copy(tmp .. "/n")
    vim.keymap.set("i", "<F10>", "<Cmd>stopinsert | edit " .. vim.fn.fnameescape(pn) .. "<CR>")
    local ok, err = pcall(member, "(n) an insert-mode <Cmd> mapping", pn,
      function() vim.api.nvim_feedkeys("i" .. vim.keycode("<F10>"), "t", false) end)
    pcall(vim.keymap.del, "i", "<F10>")
    pcall(vim.cmd, "stopinsert")
    if not ok then error(err, 0) end
  end)

  -- ── (o) guard: a read inside an event ────────────────────────────────
  case("FF1 (o)", function()
    clear_all()
    local po = copy(tmp .. "/o")
    member("(o) :edit inside a vim.defer_fn callback", po,
      function() vim.defer_fn(function() vim.cmd.edit(vim.fn.fnameescape(po)) end, 0) end)
  end)

  -- ── (p) :bdelete, then :buffer ───────────────────────────────────────
  case("FF1 (p)", function()
    clear_all()
    local pp = copy(tmp .. "/p")
    vim.cmd("edit " .. vim.fn.fnameescape(pp))
    local buf, nb
    wait(30000, function()
      buf = find_buf(real(pp)); nb = buf and NB.get(buf)
      return nb ~= nil and has_code(buf)
    end)
    chk("FF1 (p) the first open of the notebook", nb ~= nil)
    if not nb then return end
    wait(800)
    vim.cmd("bdelete " .. buf)
    wait(300)
    chk("FF1 (p) the notebook buffer is unloaded and its notebook kept", not vim.api.nvim_buf_is_loaded(buf)
      and NB.get(buf) == nb)
    member("(p) :bdelete, then :buffer", pp, function() typed("buffer " .. buf) end, { old = nb })
  end)

  clear_all()
  pcall(vim.fn.delete, tmp, "rf")
  if fails == 0 then
    io.write("\nALL FIRST-FRAME CHECKS PASSED\n")
    vim.cmd("qa!")
  else
    io.write(("\nFIRST-FRAME: %d CHECK(S) FAILED\n"):format(fails))
    vim.cmd("cquit 1")
  end
end

-- a watchdog, so a step that never ends cannot hold the suite
vim.defer_fn(function()
  io.write("FAIL the spec did not end within 400 s\n")
  vim.cmd("cquit 3")
end, 400000)

co = coroutine.create(main)
vim.schedule(function() step() end)
