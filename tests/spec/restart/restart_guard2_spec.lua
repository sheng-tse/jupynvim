-- Backend restart recovery when the backend cannot come back: the crash-loop
-- guard, a backend that does not start, :JupynvimDisconnect and the calls made
-- or in flight then, a restore the backend refuses, :JupynvimRecover (also one
-- that fails again, and a run made in its turn), and :w written from the
-- editor's copy (a remote notebook's as a local recovery copy with a name no
-- other notebook shares).
--
-- The second half of the guard specs (G24 and on); the first half is
-- tests/spec/restart/restart_guard_spec.lua, and tests/lib/restart/restart_guard.lua holds what both use.
--
--   G24 a restored remote notebook's own commands (insert, delete, move, cell
--       type, interrupt, restart, clear outputs, stop, close) reach the
--       backend that holds its session and start no local backend
--   G25 the single-backend pointer stays on the local backend when a remote
--       notebook opens; a local backend that dies while a remote notebook was
--       opened last is restored on a local backend, :w and the kernel
--       completion of each notebook go to its own backend
--   G26 a Slurm job that ended: the restart fails with srun's own last line
--       as the reason, also when srun refuses only after the backend's start
--       returned and when :JupynvimRecover runs before a new job; every line
--       names :JupynvimUseJob, :JupynvimUseJob with a new job parks the stub,
--       also while the connection is gone, and :JupynvimRecover restores the
--       notebook on the new job's backend
--   G26b the last stderr line of a backend that did not start, as the notice
--       shows it: cut between characters at 120 bytes, escape sequences and
--       title strings dropped, only what follows the last carriage return
--   G26c a profile with a `slurm` string has the Slurm lines too (no
--       :JupynvimUseJob needed), and a profile without one keeps the
--       connection lines
--   G26d a backend that does not start with no notebook open (an open,
--       :JupynvimUseJob with a wrong job, refused at once or later): the
--       warning and the failed open carry the stderr line and name
--       :JupynvimUseJob for a Slurm alias, :JupynvimConnect for another remote
--       one; the local line keeps its form and names neither. Each is said
--       once, fitted to the message area, whole in the Lua log: the open that
--       started the backend adds no line; a second open on the alias says it
--       again; two aliases that fail at once say two lines
--   G26e :JupynvimUseJob says the backend is starting in the job at once,
--       and says the alias runs in the job, and opens the explorer, once the
--       backend answered (or the wait for it ran out)
--   G26f every Slurm line names :JupynvimUseJob with a job id to fill in
--       (without one the command clears the job), and the command without
--       one says where the backend now runs: the login node, or the
--       profile's slurm command
--   G27 a remote backend killed by a signal is named by the signal, not by the
--       255 the ssh client exits with when a signal ended the remote command,
--       whichever login shell the remote host runs, also when the kill picks
--       the backend by name (pkill -f), which then reaches the backend alone
--   G28 :w from the editor's copy writes in place when a rename would not do:
--       a hard link stays one (same inode, both names hold the edit), and a
--       folder that cannot be written to still takes the save
--   G29 a notebook closed during its restore: a call held for it fails with
--       the closed text instead of waiting for ever
--   G30 an interrupt made in the turn a remote backend is killed says the
--       kernel was lost, once, at WARN (the editor's own line is not an error
--       behind a prefix), and a stop made after the restore reaches the
--       restored session
--   G31 :e! that does not end in a new notebook keeps the old one: blocked
--       (local and remote: its line, its text, its cursor, :w,
--       :JupynvimRecover), after :bdelete, a file that no longer parses on a
--       live backend (:w leaves that file, :w! writes over it), a read that
--       timed out, a backend that dies during the wait, an event during
--       the wait or with the answer, a stale output sync after it, an open
--       that throws, a buffer wiped during the wait, the undo history
--   G32 the wipe of a detached notebook reaches no backend, blocked on a
--       live one or with its restore on its way
--   G33 every action on a blocked notebook (run, run all, add, delete, move,
--       stop, interrupt, restart, start, pick kernel, cell type) shows the
--       blocked line once, as it is, at WARN, and never behind a prefix at
--       ERROR; no picker opens
--   G33b the same at ordinary widths: one row, the whole line when the
--       message area has room for it and the short one when not (local at 80
--       and 70 columns, remote and Slurm at 100), the whole line in the Lua log
--   G33c what else meets a blocked alias shows the line the same way: :e!, an
--       open, :JupynvimGrep, the pickers, a remote file read and written, a
--       terminal, with no prefix, and the callers of the alias's tools leave
--       a call's error to the one helper
--   G33d every notebook command (run, run all, add, delete, move, a cell's
--       content and type, the kernel's start, stop, interrupt, restart and
--       list, clearing outputs) says the backend's refusal once, with the
--       line and level it has always had, through the one M._call_failed;
--       a remote notebook's refusal reaches it with its alias and client
--   G33d2 the remote language server's probe and start say their refusals once,
--       through the same function
--   G33e a remote backend that exits at once after a deploy WARN has that
--       notice shown with no backend started, and nothing else of the exit:
--       the notebooks it strands take its words
--   G34 a start on a blocked notebook is no start that failed: the blocked
--       line is not kept as the start error a later run quotes, and a start
--       the backend refused still is
--   G35 a line of the editor's own fits the message area (J._fit_line): the
--       whole line, else its state with :JupynvimRecover, else the state, else
--       its start cut between characters, at the exact room of each and for
--       wide characters at every room from 8 to 130
--   G36 :w on a remote backend that does not answer keeps its error: no copy
--       of the notebook is written in its place and the buffer stays modified
--       (a local backend that does not answer is restart_spec J3: that :w
--       writes the file from the editor's copy)
--   G37 the forms of every line that names a way back (J._own_forms,
--       J._fit_forms): the exact lines at the rooms of 80 and 120 columns, and
--       at every room from 8 to 200 for a wide alias and a wide reason never
--       wider than the room, whole characters, the way back named from the
--       tightest form up; the table of forms keeps 512 lines
--   G38 a failed respawn said fitted in the message area and on the winbar, at
--       120 and 80 columns and every setting of 'showcmd', the ruler and
--       'cmdheight' 1 and 2, for a Slurm alias, a remote alias and the local
--       backend; the notice's text stays whole, the Lua log has the whole line
--   G39 a refused restore, G40 a remote copy: the same, at 80 and 120 columns
--   G40b a write of every changed buffer: what the notebooks' writes kept is
--       shown after the last write, as one message (two copies of one alias,
--       copies of two aliases, a copy with a refused write, a failed save with
--       a copy), also in a message area wide enough for each copy's path,
--       through a filter that reaches Neovim's notify by a global, and each
--       whole line to a notifier plugin
--   G40c the one line of what a write kept, without a notebook: the exact
--       lines, every room from 8 to 200, and the showing for each kind of
--       vim.notify
--   G41 the names an exit of a remote backend is shown with (J._exit_reason):
--       ssh's 255 on a remote alias is a lost session or connection (a failed
--       connection when the backend never answered), srun's 253 on an alias
--       that runs under srun is out of memory (SIGKILL), a signal is named by
--       itself and every other code stays code=N, with the backend's last
--       stderr line (G41b); J._prev_exit turns the record of the session that
--       ended before this start into the name the first line could not have
--   G42 a remote session killed by a signal, through fake_ssh.py in a process
--       group of its own: the group SIGKILLed (a lost session, then SIGKILL
--       once the next wrapper read the record), SIGTERMed (SIGTERM at once),
--       the backend alone, a stop at a quit (the record is removed, an old one
--       is swept), no XDG_STATE_HOME on the host, a state directory that
--       cannot be written, two editors on one alias, a login banner before the
--       record's line, a dropped connection, :JupynvimUseJob, the sweep after
--       7 days, a session that ends after a newer one started, a locale that
--       is not UTF-8, a record from another host (a cluster's login nodes), a
--       wrapper that cannot keep its record and every login shell the host has
--   G43 exit 253 of a Slurm alias, a respawn that fails after a lost session
--       (the first line stands) and a guard that trips before the respawn;
--       G43b the release check script of an out-of-memory step, dry run
--   G44 :w with only the backend gone writes the remote file over one ssh
--       channel (BatchMode, through the login host, the path as data) and
--       makes the local copy only when that write fails; G45 :JupynvimUseJob
--       takes only a Slurm job id, G45b use_job from Lua takes a whole number
--       as its digits and refuses every other number; nil, false and "" clear
--       the job
--   G46 'cmdheight' 0, G47 a notifier that is not Neovim's own gets the whole
--       line, G48 two notebooks side by side each fit their own window and a
--       split that narrows one fits it again
--   G49 every other place the editor says a line of its own (call_failed,
--       clear_failed, a held run, :JupynvimUseJob and its usage line, a failed save, a write that
--       a failed :e! refuses, a disconnected notebook, the images a save, a
--       restore and a remote copy left out), one row each; G49b a
--       fit is made only for a line with forms, a resize takes only the
--       windows that show one, a tab page entered fits the window resized while
--       it was away; G49f a restart whose kernel start got no answer in the
--       bound says so on the winbar with forms that keep :JupynvimRecover, and
--       the run it held says the backend does not answer, once, fitted; G49e
--       a remote file's write (and :silent write) in flight at the exit says
--       the exit at WARN and the write's own line fitted at ERROR, after the
--       write; G49g a :silent write whose respawn the deploy's notice speaks
--       for says that notice at ERROR, and one whose start failure was said
--       before it says its own line at ERROR
--
-- Requires a built backend (JUPYNVIM_TEST_CORE overrides its path) and a
-- python with ipykernel. JNV_RESTART_CASES (space-separated first words of
-- case names, for example "G33 G35") runs only those cases. JNV_RESTART_FROM
-- and JNV_RESTART_BEFORE (first words of case names) run one part of the
-- spec: the cases from the first one named FROM up to, not including, the
-- first one after it named BEFORE; JNV_RESTART_LIST=1 prints the cases it
-- would run and runs none (H.part() in tests/lib/restart/restart_helpers.lua;
-- tests/run_all.sh runs this spec in the parts tests/lib/restart/
-- restart_parts.sh names). With a part, JNV_RESTART_CASES picks among that
-- part's cases. Exits 0 when every check passes. Every process it starts is
-- stopped by its own pid; the kernels an old backend leaves behind are
-- stopped by pid and start time.
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/?.lua;./tests/lib/outputs/?.lua;" .. package.path

local G = require("lib.restart.restart_guard")
local H, J, NB, CM, dir, chk, info, need, case, WARN = G.H, G.J, G.NB, G.CM, G.dir, G.chk, G.info, G.need, G.case, G.WARN
local ERROR, INFO, notes, counter, CORE, FAKE_SSH = G.ERROR, G.INFO, G.notes, G.counter, G.CORE, G.FAKE_SSH
local idx_of, alive, level_since, bad_since, all_since = G.idx_of, G.alive, G.level_since, G.bad_since, G.all_since
local T, done, blocked, notice_of, ex, gone = G.T, G.done, G.blocked, G.notice_of, G.ex, G.gone
local reset_world, open_nb, open_fake, expected_copy = G.reset_world, G.open_nb, G.open_fake, G.expected_copy
local wait_kernel, kernels_of, strike_client, strike = G.wait_kernel, G.kernels_of, G.strike_client, G.strike
local ms_since, set_source, out_text, decode_file = G.ms_since, G.set_source, G.out_text, G.decode_file
local file_cell, src_of, model_bytes, first_diff = G.file_cell, G.src_of, G.model_bytes, G.first_diff
local without_ssh, errors_settled, warns_settled = G.without_ssh, G.errors_settled, G.warns_settled
local with_fake_ssh = G.with_fake_ssh

-- Records the calls a client gets (method, session id) and how each was
-- answered, in `log`. Returns the function that puts the client back.
local function tap(cl, log)
  local real = cl.call
  cl.call = function(self, method, params, cb)
    local rec = { method = method, sid = type(params) == "table" and params.session_id or nil }
    log[#log + 1] = rec
    return real(self, method, params, function(err, res)
      rec.answered, rec.err = true, err
      if cb then return cb(err, res) end
    end)
  end
  return function() cl.call = nil end
end

-- How many calls of `method` (for session `sid` when given) the log holds, how
-- many were answered, and the first error among them.
local function calls_of(log, method, sid)
  local n, answered, err = 0, 0, nil
  for _, r in ipairs(log) do
    if r.method == method and (sid == nil or r.sid == sid) then
      n = n + 1
      if r.answered then answered = answered + 1 end
      err = err or r.err
    end
  end
  return n, answered, err
end

-- ── G24: a restored remote notebook's own commands ─────────────────────────
-- After a crash of a remote alias's backend the notebook is restored on the
-- alias's new client, but the editor's single-backend pointer still names the
-- dead one. Every command of the notebook has to go to the backend that holds
-- its session (not start a local backend, which has no such session), and the
-- close when the buffer is wiped too.
case("G24 a restored remote notebook's actions reach its backend", function()
  reset_world()
  local o = open_fake("g24")
  local nb = o.nb
  need("G24 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local c1 = J.clients.fake
  local before_doc = decode_file(o.path)
  local had_outputs = false
  for _, c in ipairs(before_doc and before_doc.cells or {}) do
    if c.outputs and #c.outputs > 0 then had_outputs = true end
  end
  chk("G24 the file holds outputs before", had_outputs)
  strike_client(c1)
  need("G24 the notebook is restored", H.wait(20000, function() return done(nb) end), notice_of(nb))
  local c2 = J.clients.fake
  need("G24 a new backend of the alias carries the notebook",
    c2 ~= nil and c2 ~= c1 and nb.client == c2 and alive(c2.pid))
  need("G24 the kernel runs again", wait_kernel(nb), tostring(nb.kernel_error))
  local spawns = counter.n
  local log = {}
  local untap = tap(c2, log)
  local n0 = #notes
  local sid = nb.session_id
  vim.api.nvim_set_current_win(o.win)

  -- the editor's cells and the backend's, as "id:type" lists
  local function editor_cells()
    local t = {}
    for _, c in ipairs(nb.cells) do t[#t + 1] = c.id .. ":" .. (c.cell_type or "code") end
    return table.concat(t, ",")
  end
  local function backend_cells()
    local err, snap = c2:call_sync("snapshot", { session_id = nb.session_id }, 5000)
    if err then return "snapshot: " .. tostring(err) end
    local t = {}
    for _, c in ipairs(snap and snap.cells or {}) do t[#t + 1] = c.id .. ":" .. c.cell_type end
    return table.concat(t, ",")
  end
  local follow_fail = {}
  local function follows(step)
    local e, b = editor_cells(), backend_cells()
    if e ~= b then follow_fail[#follow_fail + 1] = step .. ": editor " .. e .. " / backend " .. b end
  end
  local function answered(method, count)
    return H.wait(8000, function()
      local _, a = calls_of(log, method, sid)
      return a >= (count or 1)
    end)
  end

  CM.goto_cell(o.buf, 2)
  local new_idx
  J.add_cell(o.buf, "below", function(i) new_idx = i end)
  answered("insert_cell")
  H.wait(2000, function() return new_idx ~= nil end)
  local new_id = nb.cells[3] and nb.cells[3].id
  chk("G24 the editor has the new cell", #nb.cells == 8 and new_idx == 3, #nb.cells .. " cells")
  follows("insert")

  J.delete_cell(o.buf)
  answered("delete_cell")
  H.wait(2000, function() return #nb.cells == 7 end)
  chk("G24 the editor dropped the cell", #nb.cells == 7 and idx_of(nb, new_id) == nil, editor_cells())
  follows("delete")

  CM.goto_cell(o.buf, 2)
  J.move_cell(o.buf, 1)
  answered("move_cell")
  H.wait(2000, function() return nb.cells[3] and nb.cells[3].id == "c1" end)
  chk("G24 the editor moved the cell", nb.cells[3] ~= nil and nb.cells[3].id == "c1", editor_cells())
  follows("move")

  J.set_cell_type(o.buf, "markdown")
  answered("set_cell_type", 1)
  follows("to markdown")
  J.set_cell_type(o.buf, "code")
  answered("set_cell_type", 2)
  follows("back to code")
  chk("G24 the cell is code again", H.cell(nb, "c1") ~= nil and H.cell(nb, "c1").cell_type == "code",
    editor_cells())

  J.interrupt_kernel(o.buf)
  answered("interrupt_kernel")
  J.restart_kernel(o.buf)
  H.wait(30000, function()
    local _, a = calls_of(log, "restart_kernel", sid)
    return a >= 1
  end)
  J.clear_outputs(o.buf)
  answered("clear_outputs")
  follows("clear outputs")
  vim.api.nvim_set_current_win(o.win)
  vim.cmd("write")
  local doc = decode_file(o.path)
  local left = {}
  for _, c in ipairs(doc and doc.cells or {}) do
    if c.cell_type == "code" and c.outputs and #c.outputs > 0 then left[#left + 1] = c.id end
  end
  chk("G24 the file has no outputs after clear outputs", doc ~= nil and #left == 0,
    doc and ("outputs left in " .. table.concat(left, ",")) or "no file")
  chk("G24 the backend's cells follow the edits", #follow_fail == 0, table.concat(follow_fail, " | "))
  J.stop_kernel(o.buf)
  answered("stop_kernel")

  for _, m in ipairs({ "insert_cell", "delete_cell", "move_cell", "set_cell_type", "interrupt_kernel",
                       "restart_kernel", "clear_outputs", "stop_kernel" }) do
    local n, a, err = calls_of(log, m, sid)
    chk("G24 " .. m .. " reached the alias's restored backend", n >= 1 and a >= 1 and err == nil,
      ("%d sent, %d answered, error %s"):format(n, a, tostring(err)))
  end
  chk("G24 no local backend was started", J.clients["local"] == nil and counter.n == spawns,
    ("%d -> %d spawns, local %s"):format(spawns, counter.n, tostring(J.clients["local"])))
  chk("G24 no warning or error", bad_since(n0) == "", bad_since(n0))

  vim.api.nvim_buf_delete(o.buf, { force = true })
  H.wait(2000, function()
    local _, a = calls_of(log, "close", sid)
    return a >= 1
  end)
  local cn, ca, cerr = calls_of(log, "close", sid)
  chk("G24 the close went to the alias's backend within 2 s", cn == 1 and ca == 1 and cerr == nil,
    ("%d sent, %d answered, error %s"):format(cn, ca, tostring(cerr)))
  chk("G24 still no local backend after the close", J.clients["local"] == nil and counter.n == spawns,
    ("%d -> %d spawns"):format(spawns, counter.n))
  untap()
  reset_world()
end)

-- ── G25: a local backend dies while a remote notebook was opened last ──────
-- M.client is the local backend alone: opening a remote notebook leaves it
-- where it was (the first check below). When the local backend then dies, its
-- notebook has to be restored on a new local backend, never on the remote one:
-- a local notebook restored there would have its :w written to that machine,
-- to the same path. recover.lua's spawn_for takes the alias's own client for
-- that, so a mutant that puts the pointer back on the remote client (the
-- state an older build had after a remote open) is caught here too. Each
-- notebook's save and kernel completion go to the backend that holds its
-- session.
case("G25 a local crash with a remote notebook opened last restores on a local backend", function()
  reset_world()
  local nl = open_nb("g25l")
  need("G25 the local kernel starts", wait_kernel(nl.nb), tostring(nl.nb.kernel_error))
  vim.cmd("vsplit | enew")
  local nr = open_fake("g25r")
  need("G25 the remote kernel starts", wait_kernel(nr.nb), tostring(nr.nb.kernel_error))
  local fake = J.clients.fake
  local local1 = J.clients["local"]
  chk("G25 the local pointer stays on the local backend", local1 ~= nil and J.client == local1,
    ("pointer pid %s, local pid %s, remote pid %s"):format(tostring(J.client and J.client.pid),
      tostring(local1 and local1.pid), tostring(fake and fake.pid)))
  need("G25 two backends carry the two notebooks",
    fake ~= nil and local1 ~= nil and fake ~= local1 and nl.nb.client == local1 and nr.nb.client == fake)
  local old_pid = local1.pid
  local n0 = #notes
  strike_client(local1)
  need("G25 the local notebook is restored", H.wait(20000, function() return done(nl.nb) end),
    notice_of(nl.nb) .. " / " .. all_since(n0))
  local lnew = J.clients["local"]
  chk("G25 the local notebook is restored on a local backend",
    lnew ~= nil and lnew ~= fake and nl.nb.client == lnew and alive(lnew.pid) and lnew.pid ~= old_pid
      and lnew.pid ~= fake.pid,
    ("local %s, notebook client pid %s, remote pid %s"):format(tostring(lnew and lnew.pid),
      tostring(nl.nb.client and nl.nb.client.pid), tostring(fake.pid)))
  chk("G25 the remote notebook was not touched", nr.nb.client == fake and nr.nb.notice == nil
    and nr.nb.detached == nil, notice_of(nr.nb))
  need("G25 the local kernel runs again", wait_kernel(nl.nb), tostring(nl.nb.kernel_error))

  local flog, llog = {}, {}
  local unfake = tap(fake, flog)
  local unlocal = lnew and tap(lnew, llog) or function() end
  local edit = "y = 22  # g25 edit"
  set_source(nl.nb, "c2", edit)
  J._sync_model(nl.nb)
  vim.api.nvim_set_current_win(nl.win)
  local n1 = #notes
  vim.cmd("write")
  local doc = decode_file(nl.path)
  local lsave = calls_of(llog, "save", nl.nb.session_id)
  local fsave = 0
  for _, r in ipairs(flog) do
    if r.sid == nl.nb.session_id or r.method == "save" or r.method == "replace_cells" then fsave = fsave + 1 end
  end
  chk("G25 nl's save went to the local backend only", lsave >= 1 and fsave == 0,
    ("local saves %d, calls on the remote backend %d: %s"):format(lsave, fsave, bad_since(n1)))
  chk("G25 the local file has the edit", doc ~= nil and src_of(file_cell(doc, "c2")) == edit,
    doc and tostring(src_of(file_cell(doc, "c2"))) or "no file")

  -- the remote notebook's kernel completion asks its own backend
  local lsp = vim.lsp.get_clients({ bufnr = nr.buf, name = "jupynvim_kernel" })[1]
  need("G25 the remote notebook has the kernel completion client", lsp ~= nil)
  local r = CM.ranges(nr.buf)[idx_of(nr.nb, "c2")]
  local res, rerr = lsp:request_sync("textDocument/completion", {
    textDocument = { uri = vim.uri_from_bufnr(nr.buf) },
    position = { line = r.start, character = 1 },
  }, 5000, nr.buf)
  local fc = calls_of(flog, "complete", nr.nb.session_id)
  local lc = calls_of(llog, "complete")
  chk("G25 the remote notebook's completion went to its own backend", fc >= 1 and lc == 0,
    ("remote %d, local %d, reply %s %s"):format(fc, lc, vim.inspect(res):gsub("%s+", " "):sub(1, 80),
      tostring(rerr)))
  unfake()
  unlocal()
  reset_world()
end)

-- ── G27: a remote backend killed by a signal ──────────────────────────────
-- The remote command used to end in `exec <backend>`, which made the backend
-- the ssh session's own process. When a signal (the OOM killer's SIGKILL) ends
-- that process, sshd reports `exit-signal` and the OpenSSH client exits with
-- 255, whatever the signal was: the notice read `backend exited (code=255)`,
-- the text of a dropped connection. The command now runs the backend under a
-- waiting /bin/sh that exits with the backend's status, so the client sees
-- 128 + n and the notice names the signal. That sh gets the backend's command
-- in its environment, not on its command line: a kill that picks processes by
-- name (`pkill -f jupynvim-core`, `kill $(pgrep -f jupynvim-core)`) must reach
-- the backend alone, because a signal that also ends the waiting sh brings the
-- 255 back.
--
-- tests/lib/remote/fake_ssh.py stands in for the ssh client: it runs the last word of
-- the command `J._build_ssh_cmd` builds under a login shell, as sshd does, and
-- exits 255 for a command a signal ended. The rounds use each login shell the
-- machine has (sh, bash, dash, ksh, mksh, zsh, fish), then kills by name with
-- SIGTERM, SIGKILL and SIGHUP, then tcsh and csh, and, last, a profile with a
-- setup_cmd (`bash -lc`, its text quoted twice on the way). The last rounds
-- run under an empty HOME, so no user file is read.
local LUALOG = require("jupynvim.log").path()

local function size_of(path)
  local st = type(path) == "string" and vim.uv.fs_stat(path) or nil
  return st and st.size or 0
end

-- What the Lua log gained after `offset` bytes.
local function log_from(offset)
  local f = io.open(LUALOG, "rb")
  if not f then return "" end
  f:seek("set", offset or 0)
  local s = f:read("*a")
  f:close()
  return s or ""
end

-- How many lines of text hold needle.
local function count_lines(text, needle)
  local n = 0
  for line in text:gmatch("[^\n]+") do
    if line:find(needle, 1, true) then n = n + 1 end
  end
  return n
end

local function ppid_of(pid)
  return tonumber(vim.trim(vim.fn.system({ "ps", "-o", "ppid=", "-p", tostring(pid) })))
end

-- Every process below `root` whose command line holds `needle`, as
-- `pkill -f <needle>` run on the remote host finds them (the ssh client, here
-- the transport `root`, is not on that host), and each process's parent.
local function named_under(root, needle)
  local kids, cmd, parent = {}, {}, {}
  for _, l in ipairs(vim.fn.systemlist({ "ps", "-A", "-o", "pid=,ppid=,args=" })) do
    local pid, ppid, c = l:match("^%s*(%d+)%s+(%d+)%s+(.*)$")
    if pid then
      pid, ppid = tonumber(pid), tonumber(ppid)
      kids[ppid] = kids[ppid] or {}
      table.insert(kids[ppid], pid)
      cmd[pid], parent[pid] = c, ppid
    end
  end
  local found, stack = {}, { root }
  while #stack > 0 do
    local p = table.remove(stack)
    for _, k in ipairs(kids[p] or {}) do
      stack[#stack + 1] = k
      if cmd[k]:find(needle, 1, true) then found[#found + 1] = { pid = k, cmd = cmd[k] } end
    end
  end
  return found, parent
end

-- Whether a process's environment has the variable `name` (Linux reads
-- /proc, macOS shows a process's environment to its user with ps -E).
local function env_has(pid, name)
  local f = io.open("/proc/" .. pid .. "/environ", "rb")
  if f then
    local s = f:read("*a") or ""
    f:close()
    return ("\0" .. s):find("\0" .. name .. "=", 1, true) ~= nil
  end
  local out = vim.fn.system({ "ps", "-E", "-ww", "-o", "command=", "-p", tostring(pid) })
  return out:find("%f[%w_]" .. name .. "=") ~= nil
end

-- The notebook is attached to a backend again: it was restored there and its
-- kernel is starting or started. (The last round runs under an empty HOME,
-- where an interpreter that keeps ipykernel in its user site cannot start the
-- kernel, so the notice may stay at "restarting the kernel"; the exit is what
-- the case is about.)
local function back(nb)
  return nb.detached == nil and nb.notice ~= nil and (nb.notice.kind == "kernel" or nb.notice.kind == "restored")
end

case("G27 a remote backend killed by a signal is named by it", function()
  reset_world()
  local python = vim.fn.exepath("python3")
  need("G27 python3 is found", python ~= "")
  local home0, zdotdir0, shell0 = vim.env.HOME, vim.env.ZDOTDIR, vim.env.JNV_FAKE_LOGIN_SHELL
  local empty_home = dir .. "/g27-home"
  vim.fn.mkdir(empty_home, "p")

  local rounds = {}
  for _, path in ipairs({ "/bin/sh", "/bin/bash" }) do
    if vim.fn.executable(path) == 1 then
      rounds[#rounds + 1] = { name = path:match("[^/]+$"), shell = path }
    end
  end
  -- (zsh reads no user file here: ZDOTDIR is the empty dir below; fish reads
  -- the run's XDG dirs)
  for _, name in ipairs({ "dash", "ksh", "mksh", "zsh", "fish" }) do
    local path = vim.fn.exepath(name)
    if path ~= "" then rounds[#rounds + 1] = { name = name, shell = path } end
  end
  -- kills that pick the backend by name, as `pkill -f jupynvim-core` on the
  -- remote host does
  for _, sig in ipairs({ "sigterm", "sigkill", "sighup" }) do
    rounds[#rounds + 1] = { name = "sh, a kill by name with " .. sig:upper(), shell = "/bin/sh", sig = sig, by_name = true }
  end
  -- csh and tcsh read ~/.cshrc or ~/.tcshrc for every shell they start, so
  -- they run under the empty HOME
  for _, name in ipairs({ "tcsh", "csh" }) do
    local path = vim.fn.exepath(name)
    if path ~= "" then rounds[#rounds + 1] = { name = name .. " with an empty HOME", shell = path, home = empty_home } end
  end
  -- a setup_cmd with quotes in it: its text is quoted for `bash -lc`, and that
  -- command again for the variable the waiting sh reads, so a quote is
  -- written with backslashes inside a quoted word; the backend starts only if
  -- `test` sees the words as written
  local setup = [[test 'a b' = "a b"]]
  rounds[#rounds + 1] = {
    name = "sh with a setup_cmd and an empty HOME", shell = "/bin/sh", setup = setup, home = empty_home,
  }
  rounds[#rounds + 1] = {
    name = "sh with a setup_cmd and an empty HOME, a kill by name with SIGKILL", shell = "/bin/sh", setup = setup,
    home = empty_home, sig = "sigkill", by_name = true,
  }
  local NAME = vim.fs.basename(CORE)
  info("rounds: " .. table.concat(vim.tbl_map(function(r) return r.name end, rounds), ", "))

  -- The wrapper's script is one word inside the login shell's single quotes:
  -- no ', no \ (fish reads it there), no ! (csh and tcsh expand it there), no
  -- newline (csh), and nothing but printable ASCII.
  do
    local built = J._build_ssh_cmd({ host = "fake-host", core_path = CORE, label = "fake" })
    -- the wrapper's own sh comes after the token: the word before it holds the inline
    -- core word, which has a /bin/sh -c of its own
    local script = (built[#built] or ""):match(" JNV_REC=%S+ /bin/sh %-c '(.*)'$")
    chk("G27 the wrapper's script is found in the command", script ~= nil and #script > 0, tostring(built[#built]))
    script = script or ""
    local bad = {}
    for i = 1, #script do
      local b = script:byte(i)
      if b < 0x20 or b > 0x7e or b == 0x27 or b == 0x5c or b == 0x21 then
        bad[#bad + 1] = ("%q at byte %d"):format(script:sub(i, i), i)
      end
    end
    chk("G27 the wrapper's script has no ', \\, ! or newline and is printable ASCII", #bad == 0, table.concat(bad, ", "))
  end

  -- Every word M._sh_quote makes puts each ' and each \ outside the quotes,
  -- behind a backslash: fish reads both as escapes inside single quotes, so
  -- between an opening quote and its closing one there is neither. The words:
  -- the setup_cmd, the wrapper's whole command word (it carries the inline
  -- word that resolves core_path = $HOME/bin/jupynvim-core, and the setup_cmd
  -- for bash -lc), and the same with a resolved path.
  do
    local function inside(word)
      local bad, i = {}, 1
      while i <= #word do
        local c = word:sub(i, i)
        if c == "'" then
          local j = word:find("'", i + 1, true)
          if not j then bad[#bad + 1] = ("the quote at byte %d is never closed"):format(i); break end
          if word:sub(i + 1, j - 1):find("\\", 1, true) then
            bad[#bad + 1] = ("a backslash between the quotes at bytes %d and %d: %s"):format(i, j, word:sub(i, j))
          end
          i = j + 1
        elseif c == "\\" then
          i = i + 2
        else
          i = i + 1
        end
      end
      return bad
    end
    local function word_of(cmd)
      return (cmd[#cmd] or ""):match("^exec env JNV_CMD=(.-) JNV_REC=")
    end
    local function read_back(word)
      return vim.fn.system({ "/bin/sh", "-c", "printf %s " .. word })
    end
    local setup_q = [[test 'a b' = "a b" && s='x\y']]
    local resolved0 = J._core_resolved.fake
    local w_setup = J._sh_quote(setup_q)
    local w_inline = word_of((J._build_ssh_cmd({ host = "fake-host", core_path = "$HOME/bin/jupynvim-core", label = "fake" })))
    local w_inline_setup = word_of((J._build_ssh_cmd({
      host = "fake-host", core_path = "$HOME/bin/jupynvim-core", label = "fake", setup_cmd = setup_q })))
    J._core_resolved.fake = { host = "fake-host", core_path = "/srv/bin/jupynvim-core", path = "/srv/bin/jupynvim-core" }
    local w_resolved = word_of((J._build_ssh_cmd({
      host = "fake-host", core_path = "/srv/bin/jupynvim-core", label = "fake", setup_cmd = setup_q })))
    J._core_resolved.fake = resolved0
    for _, w in ipairs({
      { "the setup_cmd", w_setup, setup_q },
      { "the wrapper's word with the inline core word of $HOME/bin/jupynvim-core", w_inline },
      { "the wrapper's word with that and a setup_cmd", w_inline_setup },
      { "the wrapper's word with a resolved path and a setup_cmd", w_resolved },
    }) do
      chk("G27 quoting: a word is found: " .. w[1], type(w[2]) == "string" and #w[2] > 0, tostring(w[2]))
      local word = w[2] or ""
      -- the words the wrapper's word holds are checked too: what sh reads back from it
      local inner = w[3] and word or read_back(word)
      chk("G27 quoting: no \\ and no ' between a word's quotes: " .. w[1], #inside(word) == 0
        and #inside(inner) == 0, table.concat(inside(word), "; ") .. " | " .. table.concat(inside(inner), "; "))
      if w[3] then
        chk("G27 quoting: sh reads the setup_cmd back as it was written: " .. w[1], read_back(word) == w[3],
          vim.inspect(read_back(word)))
      end
    end
  end

  -- A round's conditions hold for the backend spawned while they are set. The
  -- round before starts the backend this round kills, so they are set before
  -- that round's kill (the respawn reads them).
  local function apply(r)
    vim.env.JNV_FAKE_LOGIN_SHELL = r.shell
    vim.env.HOME = r.home or home0
    J.config.remote.fake.setup_cmd = r.setup
  end

  local shell_opt0 = vim.o.shell
  local ok, err = pcall(function()
    -- The command reads the same under every login shell found, whatever the
    -- local 'shell' option is (vim.fn.shellescape follows it: \ doubled for
    -- fish, ! escaped for csh): bash must get the setup_cmd as written (its
    -- quoted words keep their length: x\y three bytes, a! two), and the
    -- stand-in backend must run with no argument and without the variable
    -- that carried the command.
    local probe = dir .. "/g27-probe"
    vim.fn.writefile({ "#!/bin/sh", [[echo "probe ran: $# args, $(env | grep -c '^JNV_CMD=') JNV_CMD"]] }, probe)
    vim.fn.setfperm(probe, "rwxr-xr-x")
    local tricky = [[test 'a b' = "a b" && s='x\y' && test ${#s} = 3 && s='a!' && test ${#s} = 2 && test ! -e /nonexistent]]
    local seen = {}
    vim.env.HOME, vim.env.ZDOTDIR = empty_home, empty_home
    for _, opt in ipairs({ shell_opt0, "/usr/bin/fish", "/bin/tcsh" }) do
      vim.o.shell = opt
      local c = J._build_ssh_cmd({ host = "fake-host", core_path = probe, setup_cmd = tricky })
      vim.o.shell = shell_opt0
      for _, r in ipairs(rounds) do
        if not seen[opt .. "\0" .. r.shell] then
          seen[opt .. "\0" .. r.shell] = true
          local out = vim.fn.system({ r.shell, "-c", c[#c] })
          local rc = vim.v.shell_error
          chk(("G27 quoting: the command runs under %s, built with 'shell' %s"):format(r.shell, opt),
            rc == 0 and out == "probe ran: 0 args, 0 JNV_CMD\n",
            ("exit %d, output %s, command %s"):format(rc, vim.inspect(out), c[#c]))
        end
      end
    end
    vim.env.HOME, vim.env.ZDOTDIR = home0, zdotdir0

    J.config.remote = J.config.remote or {}
    J.config.remote.fake = {
      host = "fake-host",
      core_path = CORE,
      transport_cmd = function(spec)
        local cmd = J._build_ssh_cmd(spec)
        return { python, "-I", FAKE_SSH, cmd[#cmd] }
      end,
    }
    J._binary_verified = J._binary_verified or {}
    J._binary_verified.fake = true
    -- zsh reads $ZDOTDIR/.zshenv for every shell it starts, even for -c
    vim.env.ZDOTDIR = empty_home
    apply(rounds[1])
    local o = open_nb("g27", { alias = "fake" })
    local nb = o.nb
    need("G27 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))

    for i, r in ipairs(rounds) do
      local label = "G27 " .. r.name
      J._crash_log.fake = nil
      local cl = J.clients.fake
      need(label .. ": the backend sent its first frame",
        H.wait(10000, function() return cl.info ~= nil and tonumber(cl.info.pid) ~= nil end),
        "no backend_info from " .. tostring(cl.pid))
      local core = tonumber(cl.info.pid)
      local transport = cl.pid
      chk(label .. ": the backend is not the transport's own process", core ~= transport and alive(core),
        ("backend %s, transport %s"):format(tostring(core), tostring(transport)))
      chk(label .. ": the backend is not a direct child of the transport (a waiting shell is)",
        ppid_of(core) ~= transport, ("parent of %s is %s"):format(tostring(core), tostring(ppid_of(core))))
      chk(label .. ": the backend's environment does not carry the remote command", not env_has(core, "JNV_CMD"),
        "JNV_CMD is set in the environment of " .. tostring(core))

      -- what gets the signal: the backend by its pid, or every process on the
      -- "remote host" whose command line holds the backend's name
      local sig = r.sig or "sigkill"
      local SIG = sig:upper()
      local targets = { core }
      if r.by_name then
        local found, parent = named_under(transport, NAME)
        local hit = {}
        for _, f in ipairs(found) do hit[f.pid] = f.cmd end
        -- the processes the backend runs under, up to the transport
        local wrong, p = {}, parent[core]
        while p and p ~= transport and p > 1 do
          if hit[p] then wrong[#wrong + 1] = p .. " " .. hit[p] end
          p = parent[p]
        end
        chk(label .. ": a name match finds the backend and nothing it runs under",
          hit[core] ~= nil and p == transport and #wrong == 0,
          ("matched %s; the backend %s runs under %s"):format(
            table.concat(vim.tbl_map(function(f) return f.pid .. " " .. f.cmd end, found), " | "),
            tostring(core), #wrong > 0 and table.concat(wrong, " | ") or "nothing that matched"))
        targets = vim.tbl_map(function(f) return f.pid end, found)
      end

      -- the next round's conditions are in place before this backend dies
      if rounds[i + 1] then apply(rounds[i + 1]) end
      nb._notice_log = {}
      local l0, n0 = size_of(LUALOG), #notes
      local rec = { pid = core, kernels = H.kernel_pids(core) }
      for _, pid in ipairs(targets) do vim.uv.kill(pid, sig) end
      kernels_of(rec)
      need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end),
        "no notice after the " .. SIG .. " to " .. table.concat(targets, " "))
      need(label .. ": the notebook is restored on a new backend", H.wait(20000, function() return back(nb) end),
        notice_of(nb) .. " / " .. all_since(n0))

      local want = T("restarting", SIG)
      chk(label .. ": the notice names " .. SIG, want ~= "" and nb._notice_log[1] == want,
        vim.inspect(nb._notice_log[1]))
      local ltext = log_from(l0)
      local line = "jupynvim-core (fake) exited (" .. SIG .. ")"
      local lines = {}
      for l in ltext:gmatch("[^\n]+") do
        if l:find("exited (", 1, true) then lines[#lines + 1] = l end
      end
      chk(label .. ": the Lua log has " .. line .. " once and no code=255",
        count_lines(ltext, line) == 1 and not ltext:find("code=255", 1, true), table.concat(lines, " | "))
      local said = table.concat(nb._notice_log, " | ") .. " | " .. all_since(n0) .. " | " .. ltext
      chk(label .. ": nothing says code=255", not said:find("code=255", 1, true),
        table.concat(nb._notice_log, " | ") .. " | " .. all_since(n0))
      -- the restored kernel is up before the next backend is killed. Under the
      -- empty HOME it cannot start, and a backend that sees its kernel exit
      -- says so at once: that start is over, and its notice is in, before the
      -- next kill, or the notice would come between the kill and the
      -- restarting notice the next round reads first.
      if rounds[i + 1] then
        if not rounds[i + 1].home then
          H.wait(30000, function() return notice_of(nb) == T("restored_kernel") end)
        else
          H.wait(30000, function() return nb.detached == nil and not nb.kernel_starting end)
        end
      end
    end
  end)
  vim.env.HOME, vim.env.ZDOTDIR, vim.env.JNV_FAKE_LOGIN_SHELL = home0, zdotdir0, shell0
  vim.o.shell = shell_opt0
  reset_world()
  if not ok then error(err, 0) end
end)

-- ── G26: a Slurm job that ended ────────────────────────────────────────────
-- A backend that ran in a Slurm job (:JupynvimUseJob) exits when the job ends,
-- and the restart through `srun --jobid=<ended job>` fails with srun's own
-- line on stderr. The notice carries that line, and names :JupynvimUseJob,
-- which :JupynvimConnect and :JupynvimRecover cannot replace (they reuse the
-- dead job). :JupynvimUseJob with a new job parks the stub that stands in for
-- the backend, so :JupynvimRecover retires it and a reference to it reaches
-- the restored session. The fake srun (fake_srun below) refuses the jobs
-- listed in the file $JNV_FAKE_SRUN_ENDED and runs the command for any other.

-- Writes a stand-in for srun to `bin`/srun. A job listed in the file
-- $JNV_FAKE_SRUN_ENDED is refused with the two lines srun writes for a job
-- that ended or never existed (Slurm src/srun/allocate.c, existing_allocation:
-- the error, then the line about SLURM_JOB_ID) and exit 1; any other job runs
-- the command. What a refused job leaves as the reason of the failed start is
-- srun's last line, `why_ended(job)`. With $JNV_FAKE_SRUN_DELAY set, it first
-- waits that many seconds, as srun through ssh to a busy controller can: the
-- refusal, or the backend's first answer, then comes after the start of the
-- backend has returned to its caller (the TTY attach in it waits at most 4 s).
local function fake_srun(bin)
  vim.fn.mkdir(bin, "p")
  vim.fn.writefile({
    "#!/bin/sh",
    "job=",
    "while [ $# -gt 0 ]; do",
    '  case "$1" in',
    "    --jobid=*) job=${1#--jobid=}; shift ;;",
    "    -*) shift ;;",
    "    *) break ;;",
    "  esac",
    "done",
    'if [ -n "$JNV_FAKE_SRUN_DELAY" ]; then sleep "$JNV_FAKE_SRUN_DELAY"; fi',
    'if [ -n "$job" ] && [ -f "$JNV_FAKE_SRUN_ENDED" ] && grep -qx "$job" "$JNV_FAKE_SRUN_ENDED"; then',
    '  echo "srun: error: Unable to confirm allocation for job $job: Invalid job id specified" >&2',
    '  echo "srun: Check SLURM_JOB_ID environment variable. Expired or invalid job $job" >&2',
    "  exit 1",
    "fi",
    'exec "$@"',
  }, bin .. "/srun")
  vim.fn.setfperm(bin .. "/srun", "rwxr-xr-x")
end
local function why_ended(job)
  return "code=1: srun: Check SLURM_JOB_ID environment variable. Expired or invalid job " .. job
end
-- Where a line names `:JupynvimUseJob <alias>` with a job id to fill in after
-- it (a placeholder such as <new jobid>): the position, or nil when the line
-- names it without one or not at all. Typed without a job id, the command
-- clears the job (back to the login node), so every mention needs the id.
local function usejob_hint_at(text, alias)
  local first
  local pat = ":JupynvimUseJob " .. alias:gsub("%p", "%%%0")
  local i = 1
  while true do
    local s, e = text:find(pat, i)
    if not s then break end
    if not text:sub(e + 1):match("^ <[^>]*jobid>") then return nil end
    first = first or s
    i = e + 1
  end
  return first
end
-- The command a user types from a line's `:JupynvimUseJob ... if its job
-- ended`, with `job` in place of each placeholder; nil when there is none.
local function typed_hint(text, job)
  local hint = text:match(":(JupynvimUseJob .-) if its job ended")
  return hint and (hint:gsub("<[^>]*>", job))
end
-- How many INFO lines after the first `n0` notifies say that the alias's
-- backend is starting `where` (in job N, on the login node, ...): the line
-- :JupynvimUseJob says at once while srun starts the backend.
local function starting_said(n0, alias, where)
  local k = 0
  for i = n0 + 1, #notes do
    local n = notes[i]
    if n.level == INFO and n.msg == ("jupynvim: starting the %s backend %s"):format(alias, where) then k = k + 1 end
  end
  return k
end

case("G26 a Slurm job that ended", function()
  reset_world()
  local python = vim.fn.exepath("python3")
  need("G26 python3 is found", python ~= "")
  local bin = dir .. "/g26-bin"
  local ended = dir .. "/g26-ended"
  fake_srun(bin)
  local path0, ended0, shell0 = vim.env.PATH, vim.env.JNV_FAKE_SRUN_ENDED, vim.env.JNV_FAKE_LOGIN_SHELL
  local delay0 = vim.env.JNV_FAKE_SRUN_DELAY
  local cache0 = J._slurm_cache
  local ok, err = pcall(function()
    vim.env.PATH = bin .. ":" .. path0
    vim.env.JNV_FAKE_SRUN_ENDED = ended
    vim.env.JNV_FAKE_LOGIN_SHELL = "/bin/sh"
    vim.env.JNV_FAKE_SRUN_DELAY = nil
    J.config.remote = J.config.remote or {}
    J.config.remote.fake = {
      host = "fake-host",
      core_path = CORE,
      transport_cmd = function(spec)
        local cmd = J._build_ssh_cmd(spec)
        return { python, "-I", FAKE_SSH, cmd[#cmd] }
      end,
    }
    J._binary_verified = J._binary_verified or {}
    J._binary_verified.fake = true
    J._slurm_cache = { fake = "srun --jobid=12345 --overlap --unbuffered" }
    local built = J._build_ssh_cmd({ host = "fake-host", core_path = CORE, label = "fake" })
    chk("G26 the backend's command runs under srun for job 12345",
      built[#built]:find("srun --jobid=12345 --overlap --unbuffered", 1, true) ~= nil, built[#built])

    local o = open_nb("g26", { alias = "fake" })
    local nb = o.nb
    need("G26 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
    local cl = J.clients.fake
    need("G26 the backend sent its first frame",
      H.wait(10000, function() return cl.info ~= nil and tonumber(cl.info.pid) ~= nil end), "no backend_info")
    local core = tonumber(cl.info.pid)
    chk("G26 the notebook belongs to the Slurm backend", nb.client == cl and cl.blocked == nil)

    -- the job ends: Slurm stops the step, the backend gets SIGTERM, and the
    -- restart through the ended job is refused
    vim.fn.writefile({ "12345" }, ended)
    set_source(nb, "c2", "y = 2  # edit before the job ended")
    J._sync_model(nb)
    local n0, spawns = #notes, counter.n
    local rec = { pid = core, kernels = H.kernel_pids(core) }
    vim.uv.kill(core, "sigterm")
    kernels_of(rec)
    need("G26 the notebook is blocked", H.wait(15000, function() return blocked(nb) end), notice_of(nb) .. " / " .. all_since(n0))
    H.wait(500)
    local want = T("respawn_failed_slurm", "fake", why_ended(12345), "fake", "fake")
    chk("G26 the notice has srun's line as the reason and names :JupynvimUseJob",
      want ~= "" and notice_of(nb) == want, notice_of(nb))
    chk("G26 the notice names :JupynvimUseJob fake with a job id to fill in, before :JupynvimConnect fake",
      (function()
        local a = usejob_hint_at(notice_of(nb), "fake")
        local b = notice_of(nb):find(":JupynvimConnect fake if the connection is gone", 1, true)
        return a ~= nil and b ~= nil and a < b
      end)(), notice_of(nb))
    local warns = level_since(n0, WARN)
    -- said fitted to the message area (G38 has the exact lines), whole in the log
    chk("G26 one warning, the notice, fitted", #warns == 1 and warns[1] == J._fit_own(want), table.concat(warns, " | "))
    chk("G26 one restart was tried", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
    local stub = J.clients.fake
    need("G26 a stub stands in for the alias's backend", stub ~= nil and stub.blocked ~= nil)
    chk("G26 the stub's line names :JupynvimUseJob with a job id and no notebook",
      stub.blocked == T("blocked_call_slurm", "fake", "fake", "fake") and
      usejob_hint_at(stub.blocked, "fake") ~= nil and not stub.blocked:find("notebook", 1, true),
      tostring(stub.blocked))
    local call_err = J._nb_client(nb):call_sync("snapshot", { session_id = nb.session_id }, 2000)
    chk("G26 a call on the blocked notebook names :JupynvimUseJob",
      call_err == T("blocked_call_slurm", "fake", "fake", "fake"), tostring(call_err))

    local n1 = #notes
    vim.api.nvim_set_current_win(o.win)
    -- a failed write of a notebook stops the rest of a typed line (write_chain_spec): through pcall
    pcall(vim.cmd, "write")
    local copy = expected_copy(nb.path)
    local errs = errors_settled(n1)
    chk("G26 :w gives one error that names the copy and the way back (G40 has the exact lines)",
      #errs == 1 and errs[1] == J._fit_own(T("remote_copy_slurm", "fake", copy, "fake", "fake", "fake")) and
      errs[1]:find(":JupynvimRecover", 1, true) ~= nil, table.concat(errs, " | "))
    local got_copy = H.read(copy)
    chk("G26 the copy has the edit", got_copy ~= nil and got_copy:find("y = 2  # edit before the job ended", 1, true) ~= nil,
      got_copy and "no edit in the copy" or ("no file at " .. copy))

    -- :JupynvimRecover before a new job: the restart through the ended job is
    -- refused again, and the notice and its one warning carry srun's line
    -- again (not the bare exit code)
    local nr, spawnsr = #notes, counter.n
    ex("JupynvimRecover")
    need("G26 :JupynvimRecover through the ended job leaves the notebook blocked",
      H.wait(15000, function() return blocked(nb) and #level_since(nr, WARN) >= 1 end),
      notice_of(nb) .. " / " .. all_since(nr))
    H.wait(500)
    chk("G26 :JupynvimRecover through the ended job: the notice has srun's line again", notice_of(nb) == want,
      notice_of(nb))
    local warns_r = level_since(nr, WARN)
    chk("G26 :JupynvimRecover through the ended job: one warning, the notice, fitted",
      #warns_r == 1 and warns_r[1] == J._fit_own(want), table.concat(warns_r, " | "))
    chk("G26 :JupynvimRecover through the ended job: one restart was tried", counter.n == spawnsr + 1,
      ("%d -> %d"):format(spawnsr, counter.n))
    -- the stub that stands in now (a reference to the first one still reaches
    -- whatever replaces it)
    local stub_first = stub
    stub = J.clients.fake
    need("G26 a stub stands in after :JupynvimRecover", stub ~= nil and stub.blocked ==
      T("blocked_call_slurm", "fake", "fake", "fake"), tostring(stub and stub.blocked))

    -- a new job: the stub is parked, not dropped. The user types the command
    -- the notice names, with the new job's id in place of its placeholder.
    local typed = typed_hint(notice_of(nb), "67890")
    need("G26 the notice's :JupynvimUseJob, typed with the new job's id, names that job",
      typed == "JupynvimUseJob fake 67890", tostring(typed) .. " / " .. notice_of(nb))
    local master = { up = true, logins = 0, local_core = CORE }
    local n2, spawns2 = #notes, counter.n
    with_fake_ssh(master, function()
      local typed_ok, typed_err = ex(typed)
      need("G26 the typed command runs", typed_ok, tostring(typed_err))
      need("G26 :JupynvimUseJob starts a backend",
        H.wait(20000, function() return J.clients.fake ~= nil and J.clients.fake.blocked == nil end),
        tostring(J.clients.fake and J.clients.fake.blocked) .. " / " .. all_since(n2))
      need("G26 :JupynvimUseJob says the alias runs in the new job once its backend answered",
        H.wait(20000, function() return all_since(n2):find("jupynvim: fake -> job 67890", 1, true) ~= nil end) and
        J.clients.fake.heard == true, all_since(n2))
      chk("G26 the new job is the one the backend runs in",
        J._slurm_cache.fake == "srun --jobid='67890' --overlap --unbuffered", tostring(J._slurm_cache.fake))
      chk("G26 the stub is parked for :JupynvimRecover", J._lifted_stubs.fake == stub, vim.inspect(J._lifted_stubs))
      chk("G26 the alias has a live backend", J.clients.fake ~= stub and alive(J.clients.fake.pid))
      chk("G26 one backend was started", counter.n == spawns2 + 1, ("%d -> %d"):format(spawns2, counter.n))
      chk("G26 the notebook is still blocked", blocked(nb), notice_of(nb))
      chk("G26 the alias is still flagged blocked", J._blocked.fake == true)
    end, { keep_build = true })
    pcall(function() require("jupynvim.remote.explorer").reset("fake") end)

    ex("JupynvimRecover")
    need("G26 :JupynvimRecover restores the notebook", H.wait(30000, function() return done(nb) end),
      notice_of(nb) .. " / " .. all_since(n2))
    chk("G26 the notice is restored_kernel", notice_of(nb) == T("restored_kernel"), notice_of(nb))
    chk("G26 the notebook is on the new job's backend", nb.client == J.clients.fake and J.clients.fake.blocked == nil and
      alive(J.clients.fake.pid))
    chk("G26 no further backend was started", counter.n == spawns2 + 1, ("%d -> %d"):format(spawns2, counter.n))
    local serr, snap = stub:call_sync("snapshot", { session_id = nb.session_id }, 5000)
    chk("G26 a reference kept to the stub reaches the restored session", serr == nil and type(snap) == "table",
      tostring(serr))
    serr, snap = stub_first:call_sync("snapshot", { session_id = nb.session_id }, 5000)
    chk("G26 a reference kept to the first stub reaches the restored session", serr == nil and type(snap) == "table",
      tostring(serr))
    chk("G26 the parked stub is forgotten", next(J._lifted_stubs or {}) == nil, vim.inspect(J._lifted_stubs))
    chk("G26 the alias is not blocked", J._blocked.fake == nil)
    vim.api.nvim_set_current_win(o.win)
    vim.cmd("write")
    local doc = decode_file(o.path)
    chk("G26 :w writes the real file again", doc ~= nil and src_of(file_cell(doc, "c2")) == "y = 2  # edit before the job ended",
      tostring(doc and src_of(file_cell(doc, "c2"))))

    -- the second job ends too, and this time the connection went with it:
    -- :JupynvimUseJob parks the stub before it opens the login, and the
    -- backend the login starts restores the notebook. srun refuses the
    -- restart only after the backend's start has returned (a busy
    -- controller): the restore is under way on it when it exits, and the
    -- notice still carries srun's line.
    need("G26 the kernel is back on the second job's backend", wait_kernel(nb), tostring(nb.kernel_error))
    local cl2 = J.clients.fake
    need("G26 the second job's backend sent its first frame",
      H.wait(10000, function() return cl2.info ~= nil and tonumber(cl2.info.pid) ~= nil end), "no backend_info")
    vim.fn.writefile({ "12345", "67890" }, ended)
    vim.env.JNV_FAKE_SRUN_DELAY = "6"
    local n3 = #notes
    local core2 = tonumber(cl2.info.pid)
    local rec2 = { pid = core2, kernels = H.kernel_pids(core2) }
    vim.uv.kill(core2, "sigterm")
    kernels_of(rec2)
    need("G26 the restart through the second job outlives its start (the restore is sent to it)",
      H.wait(15000, function() return nb._recover_client ~= nil end), notice_of(nb) .. " / " .. all_since(n3))
    need("G26 the notebook is blocked again", H.wait(20000, function() return blocked(nb) end),
      notice_of(nb) .. " / " .. all_since(n3))
    vim.env.JNV_FAKE_SRUN_DELAY = nil
    H.wait(500)
    local want2 = T("respawn_failed_slurm", "fake", why_ended(67890), "fake", "fake")
    chk("G26 the second notice names the second job", notice_of(nb) == want2, notice_of(nb))
    local warns3 = level_since(n3, WARN)
    chk("G26 the second job's end: one warning, the notice, fitted", #warns3 == 1 and warns3[1] == J._fit_own(want2),
      table.concat(warns3, " | "))
    local stub2 = J.clients.fake
    need("G26 a stub stands in again", stub2 ~= nil and stub2.blocked ~= nil and stub2 ~= stub)
    local down = { up = false, logins = 0, local_core = CORE }
    local n4, spawns4 = #notes, counter.n
    with_fake_ssh(down, function()
      J.use_job("fake", "24680")
      chk("G26 with the connection gone, the stub is parked before the login", J._lifted_stubs.fake == stub2,
        vim.inspect(J._lifted_stubs))
      need("G26 the login ran", H.wait(10000, function() return down.logins == 1 end), tostring(down.logins))
      need("G26 after the login the alias has a live backend in the third job",
        H.wait(20000, function() return J.clients.fake ~= nil and J.clients.fake.blocked == nil end),
        tostring(J.clients.fake and J.clients.fake.blocked) .. " / " .. all_since(n4))
      chk("G26 the third job is the one the backend runs in",
        J._slurm_cache.fake == "srun --jobid='24680' --overlap --unbuffered", tostring(J._slurm_cache.fake))
      chk("G26 one backend was started after the login", counter.n == spawns4 + 1, ("%d -> %d"):format(spawns4, counter.n))
      chk("G26 the notebook is still blocked after the login", blocked(nb), notice_of(nb))
    end, { keep_build = true })
    pcall(function() require("jupynvim.remote.explorer").reset("fake") end)
    if not vim.api.nvim_win_is_valid(o.win) then o.win = vim.fn.bufwinid(o.buf) end
    ex("JupynvimRecover")
    need("G26 :JupynvimRecover restores the notebook on the third job's backend", H.wait(30000, function() return done(nb) end),
      notice_of(nb) .. " / " .. all_since(n4))
    chk("G26 the notice is restored_kernel again", notice_of(nb) == T("restored_kernel"), notice_of(nb))
    chk("G26 no backend beyond the login's was started", counter.n == spawns4 + 1, ("%d -> %d"):format(spawns4, counter.n))
    serr, snap = stub2:call_sync("snapshot", { session_id = nb.session_id }, 5000)
    chk("G26 a reference kept to the second stub reaches the restored session", serr == nil and type(snap) == "table",
      tostring(serr))
    chk("G26 the second parked stub is forgotten", next(J._lifted_stubs or {}) == nil, vim.inspect(J._lifted_stubs))
  end)
  vim.env.PATH, vim.env.JNV_FAKE_SRUN_ENDED, vim.env.JNV_FAKE_LOGIN_SHELL = path0, ended0, shell0
  vim.env.JNV_FAKE_SRUN_DELAY = delay0
  J._slurm_cache = cache0
  pcall(function() require("jupynvim.remote.explorer").reset("fake") end)
  reset_world()
  if not ok then error(err, 0) end
end)

-- ── G26b: the stderr line in the reason ────────────────────────────────────
-- The reason of a start failure is the exit code and the last line the
-- backend wrote on stderr, as one line of at most 120 bytes that is whole
-- characters, with no escape sequence (a colored error, a window title) and,
-- for a progress line, only what follows its last carriage return. Each round
-- restarts the backend through a command that writes the given bytes and
-- exits 1.
case("G26b the stderr line in a start failure's reason", function()
  reset_world()
  local rounds = {
    { name = "a line of 3-byte characters is cut between characters",
      err = ("\xe3\x81\x82"):rep(60), why = "code=1: " .. ("\xe3\x81\x82"):rep(37) },
    { name = "escape sequences are dropped",
      err = "\27[1;31mssh: connect to host h port 22: Connection refused\27[0m",
      why = "code=1: ssh: connect to host h port 22: Connection refused" },
    { name = "title strings and other escape sequences are dropped",
      err = "\27]0;user@login: ~\7\27(B\27=Permission denied (publickey).\27]2;done\27\\\27P1$r0m\27\\",
      why = "code=1: Permission denied (publickey)." },
    { name = "a progress line shows what follows its last carriage return",
      err = "10%\r20%\r30% done", why = "code=1: 30% done" },
    { name = "the last line counts, not the first",
      err = "first line\nsecond line\n\n  \n", why = "code=1: second line" },
  }
  for i, r in ipairs(rounds) do
    reset_world()
    local label = "G26b " .. r.name
    local errfile = dir .. "/g26b-err-" .. i
    local f = assert(io.open(errfile, "wb"))
    f:write(r.err, r.err:sub(-1) == "\n" and "" or "\n")
    f:close()
    local o = open_fake("g26b" .. i)
    local nb = o.nb
    need(label .. ": the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
    J.config.remote.fake.transport_cmd = { "/bin/sh", "-c", "cat " .. errfile .. " >&2; exit 1" }
    local n0 = #notes
    strike_client(J.clients.fake)
    need(label .. ": the notebook is blocked", H.wait(15000, function() return blocked(nb) end),
      notice_of(nb) .. " / " .. all_since(n0))
    H.wait(300)
    chk(label .. ": the reason", notice_of(nb) == T("respawn_failed_remote", "fake", r.why, "fake"), notice_of(nb))
  end
  reset_world()
end)

-- ── G26c: a profile with a slurm string ─────────────────────────────────────
-- An alias whose profile wraps the backend in `srun` (the `slurm` string, with
-- no :JupynvimUseJob) has the same job-ended lines as one with a job set.
case("G26c a profile's slurm string selects the Slurm lines", function()
  reset_world()
  local cache0 = J._slurm_cache
  J._slurm_cache = {}
  local ok, err = pcall(function()
    for _, r in ipairs({
      { name = "a profile with a slurm string", slurm = "srun -p GPU-shared -t 01:00:00", key = "respawn_failed_slurm" },
      { name = "a profile without one", slurm = false, key = "respawn_failed_remote" },
    }) do
      reset_world()
      local label = "G26c " .. r.name
      local o = open_fake("g26c")
      local nb = o.nb
      need(label .. ": the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
      J.config.remote.fake.slurm = r.slurm or nil
      J.config.remote.fake.transport_cmd = { "/usr/bin/false" }
      local n0 = #notes
      strike_client(J.clients.fake)
      need(label .. ": the notebook is blocked", H.wait(15000, function() return blocked(nb) end),
        notice_of(nb) .. " / " .. all_since(n0))
      H.wait(300)
      local want = r.slurm and T("respawn_failed_slurm", "fake", "code=1", "fake", "fake")
        or T("respawn_failed_remote", "fake", "code=1", "fake")
      chk(label .. ": the notice", want ~= "" and notice_of(nb) == want, notice_of(nb))
      local stub = J.clients.fake
      local want_stub = r.slurm and T("blocked_call_slurm", "fake", "fake", "fake") or T("blocked_call_remote", "fake", "fake")
      chk(label .. ": the stub's line", stub ~= nil and stub.blocked == want_stub, tostring(stub and stub.blocked))
      chk(label .. ": the Slurm line names :JupynvimUseJob only for the Slurm alias",
        (notice_of(nb):find(":JupynvimUseJob", 1, true) ~= nil) == (r.slurm and true or false), notice_of(nb))
    end
  end)
  J._slurm_cache = cache0
  reset_world()
  if not ok then error(err, 0) end
end)

-- ── G26d: a backend that does not start with no notebook open ─────────────
-- Opening a remote notebook, :JupynvimUseJob and the explorer start a backend
-- of their own. One that exits before it ever answered did not start,
-- and with no notebook bound to it the warning and every call on it say why
-- (the last stderr line) and name the way back: :JupynvimUseJob first for an
-- alias in a Slurm job, :JupynvimConnect for another remote alias. The local
-- backend's line keeps its form and gains the stderr line, and the calls on
-- it fail with that line too.
case("G26d a backend that does not start with no notebook open", function()
  reset_world()
  local python = vim.fn.exepath("python3")
  need("G26d python3 is found", python ~= "")
  local bin = dir .. "/g26d-bin"
  local ended = dir .. "/g26d-ended"
  fake_srun(bin)
  vim.fn.writefile({ "12345", "99999" }, ended)
  local path0, ended0, shell0 = vim.env.PATH, vim.env.JNV_FAKE_SRUN_ENDED, vim.env.JNV_FAKE_LOGIN_SHELL
  local delay0 = vim.env.JNV_FAKE_SRUN_DELAY
  local cache0 = J._slurm_cache
  local Explorer = require("jupynvim.remote.explorer")
  -- 120 columns with 'showcmd' and the ruler in the status line: the message
  -- area is 108 cells, so the lines below are the fitted ones
  local function room120()
    vim.o.columns, vim.o.cmdheight, vim.o.showcmd, vim.o.ruler, vim.o.laststatus = 120, 1, true, true, 2
  end
  local SLURM_108 = "jupynvim: the fake backend could not be started; :JupynvimUseJob fake <new jobid> or :JupynvimConnect fake"
  local REMOTE_108 = "jupynvim: the fake backend could not be started. :JupynvimConnect fake if the connection is gone"
  local ok, err = pcall(function()
    vim.env.PATH = bin .. ":" .. path0
    vim.env.JNV_FAKE_SRUN_ENDED = ended
    vim.env.JNV_FAKE_LOGIN_SHELL = "/bin/sh"
    vim.env.JNV_FAKE_SRUN_DELAY = nil
    local function slurm_profile()
      J.config.remote = J.config.remote or {}
      J.config.remote.fake = {
        host = "fake-host",
        core_path = CORE,
        transport_cmd = function(spec)
          local cmd = J._build_ssh_cmd(spec)
          return { python, "-I", FAKE_SSH, cmd[#cmd] }
        end,
      }
      J._binary_verified = J._binary_verified or {}
      J._binary_verified.fake = true
    end
    local function no_notebook()
      return next(NB.all()) == nil
    end

    -- a: a remote notebook opened through a job that ended
    slurm_profile()
    room120()
    J._slurm_cache = { fake = "srun --jobid=12345 --overlap --unbuffered" }
    need("G26d a: no notebook is open", no_notebook())
    local pa = dir .. "/g26d-a.ipynb"
    H.fixture(pa)
    local n0, spawns, l0 = #notes, counter.n, size_of(LUALOG)
    -- a call in flight when the backend exits (the explorer's first listing
    -- is one): written right after the spawn, never answered
    local inflight = { done = false }
    counter.intercept = function(cl)
      counter.intercept = nil
      cl:call("fs_list", { path = dir }, function(e) inflight.done, inflight.err = true, e end)
    end
    local buf = J.open(pa, { alias = "fake" })
    counter.intercept = nil
    warns_settled(n0, 10000)
    H.wait(500)
    local errs = level_since(n0, ERROR)
    local want = T("start_failed_slurm", "fake", why_ended(12345), "fake", "fake")
    local warns = level_since(n0, WARN)
    chk("G26d a: one warning, the line fitted to 108 cells, with :JupynvimUseJob fake before :JupynvimConnect fake, and no error",
      want ~= "" and #warns == 1 and warns[1] == SLURM_108 and #errs == 0 and
      usejob_hint_at(want, "fake") ~= nil and
      usejob_hint_at(want, "fake") < want:find(":JupynvimConnect fake", 1, true),
      table.concat(warns, " | ") .. " / " .. table.concat(errs, " | "))
    chk("G26d a: the failed open says nothing more, and the Lua log has the whole line, with srun's last line as the reason",
      count_lines(log_from(l0), want) >= 1 and J._start_failure_said.fake == want, log_from(l0):sub(-400))
    chk("G26d a: no message says ':JupynvimConnect first'", not all_since(n0):find(":JupynvimConnect first", 1, true),
      all_since(n0))
    chk("G26d a: a call in flight at the exit fails with the same line", inflight.done and inflight.err == want,
      tostring(inflight.err))
    -- (a remote open returns its placeholder at once and wipes it when the
    -- open fails, v0.5.0 w2-fastopen: nothing is left of it)
    chk("G26d a: nothing opened, one backend was started",
      (buf == nil or not vim.api.nvim_buf_is_valid(buf)) and no_notebook() and counter.n == spawns + 1,
      ("buf %s, %d -> %d"):format(tostring(buf), spawns, counter.n))

    -- b: :JupynvimUseJob with a job id that is not valid (the connection is up)
    reset_world()
    slurm_profile()
    room120()
    J._slurm_cache = {}
    local master = { up = true, logins = 0, local_core = CORE }
    local n1, spawns1 = #notes, counter.n
    with_fake_ssh(master, function()
      J.use_job("fake", "99999")
      H.wait(10000, function() return #level_since(n1, WARN) >= 1 end)
      H.wait(1000)
    end, { keep_build = true })
    local explorer_b = Explorer.visible_win("fake")
    pcall(function() Explorer.reset("fake") end)
    local want_b = T("start_failed_slurm", "fake", why_ended(99999), "fake", "fake")
    local warns_b = level_since(n1, WARN)
    chk("G26d b: :JupynvimUseJob with a job that is not valid warns once, the line fitted to 108 cells, naming :JupynvimUseJob fake",
      want_b ~= "" and #warns_b == 1 and warns_b[1] == SLURM_108, table.concat(warns_b, " | "))
    chk("G26d b: one backend was started", counter.n == spawns1 + 1, ("%d -> %d"):format(spawns1, counter.n))
    local claimed = false
    for _, m in ipairs(level_since(n1, INFO)) do
      if m:find("fake -> job 99999", 1, true) then claimed = true end
    end
    chk("G26d b: no message says the alias now runs in that job", not claimed, all_since(n1))
    chk("G26d b: the explorer is not opened", explorer_b == nil)

    -- b, slow: srun refuses the job only after the backend's start has
    -- returned (srun through ssh to a busy controller). :JupynvimUseJob
    -- decides on the backend's first answer or its exit, not on its state when
    -- the start returns.
    reset_world()
    slurm_profile()
    room120()
    J._slurm_cache = {}
    vim.env.JNV_FAKE_SRUN_DELAY = "6"
    local master_s = { up = true, logins = 0, local_core = CORE }
    local ns, spawns_s = #notes, counter.n
    local starting, start_line
    local explorer_s
    with_fake_ssh(master_s, function()
      J.use_job("fake", "99999")
      local cl = J.clients.fake
      starting = type(cl) == "table" and cl.heard ~= true and cl.dead ~= true
      start_line = starting_said(ns, "fake", "in job 99999")
      H.wait(20000, function() return #level_since(ns, WARN) >= 1 end)
      H.wait(1000)
      explorer_s = Explorer.visible_win("fake")
    end, { keep_build = true })
    vim.env.JNV_FAKE_SRUN_DELAY = nil
    pcall(function() Explorer.reset("fake") end)
    need("G26d b, slow refusal: the backend has neither answered nor exited when :JupynvimUseJob returns", starting)
    local warns_s = level_since(ns, WARN)
    chk("G26d b, slow refusal: one warning, the line fitted to 108 cells, naming :JupynvimUseJob fake",
      #warns_s == 1 and warns_s[1] == SLURM_108, table.concat(warns_s, " | "))
    chk("G26d b, slow refusal: one backend was started", counter.n == spawns_s + 1, ("%d -> %d"):format(spawns_s, counter.n))
    local claimed_s = false
    for _, m in ipairs(level_since(ns, INFO)) do
      if m:find("fake -> job 99999", 1, true) then claimed_s = true end
    end
    chk("G26d b, slow refusal: no message says the alias now runs in that job", not claimed_s, all_since(ns))
    chk("G26d b, slow refusal: one line says the backend is starting in the job when :JupynvimUseJob returns",
      start_line == 1 and starting_said(ns, "fake", "in job 99999") == 1, all_since(ns))
    chk("G26d b, slow refusal: the explorer is not opened", explorer_s == nil)

    -- c: another remote alias: the ssh client fails, the line names :JupynvimConnect
    reset_world()
    room120()
    J._slurm_cache = {}
    J.config.remote = J.config.remote or {}
    J.config.remote.fake = { host = "fake-host", transport_cmd = { "/bin/sh", "-c",
      "echo 'ssh: connect to host fake-host port 22: Connection refused' >&2; exit 255" } }
    J._binary_verified = J._binary_verified or {}
    J._binary_verified.fake = true
    local pc = dir .. "/g26d-c.ipynb"
    H.fixture(pc)
    local n2, l2 = #notes, size_of(LUALOG)
    -- the record of a said failure is gone when the next backend is spawned
    J._start_failure_said.fake = "a line said by an earlier spawn"
    local at_spawn = { n = 0 }
    counter.intercept = function()
      at_spawn.n = at_spawn.n + 1
      at_spawn.said = J._start_failure_said.fake
    end
    J.open(pc, { alias = "fake" })
    counter.intercept = nil
    warns_settled(n2, 10000)
    H.wait(500)
    local errs_c = level_since(n2, ERROR)
    local why_c = "connection failed: ssh: connect to host fake-host port 22: Connection refused"
    local want_c = T("start_failed_remote", "fake", why_c, "fake")
    local warns_c = level_since(n2, WARN)
    chk("G26d c: a remote alias's one warning is the line fitted to 108 cells, names :JupynvimConnect fake, not :JupynvimUseJob, and no error",
      want_c ~= "" and #warns_c == 1 and warns_c[1] == REMOTE_108 and #errs_c == 0 and
      REMOTE_108:find(":JupynvimConnect fake", 1, true) ~= nil and not REMOTE_108:find("UseJob", 1, true),
      table.concat(warns_c, " | ") .. " / " .. table.concat(errs_c, " | "))
    chk("G26d c: the Lua log has the whole line with ssh's line, and the record names it",
      count_lines(log_from(l2), want_c) >= 1 and J._start_failure_said.fake == want_c, log_from(l2):sub(-400))
    chk("G26d c: the record of an earlier failure is gone when a backend is spawned",
      at_spawn.n == 1 and at_spawn.said == nil, vim.inspect(at_spawn))

    -- c2: a second open on the alias spawns a backend again and says it again
    local n2b, spawns2b, l2b = #notes, counter.n, size_of(LUALOG)
    local pc2 = dir .. "/g26d-c2.ipynb"
    H.fixture(pc2)
    J.open(pc2, { alias = "fake" })
    warns_settled(n2b, 10000)
    H.wait(500)
    local warns_c2 = level_since(n2b, WARN)
    chk("G26d c2: a second open spawns a backend and says the line again, once, and no error",
      counter.n == spawns2b + 1 and #warns_c2 == 1 and warns_c2[1] == REMOTE_108 and #level_since(n2b, ERROR) == 0,
      ("%d -> %d / %s"):format(spawns2b, counter.n, table.concat(warns_c2, " | ")))
    chk("G26d c2: the Lua log has the whole line again", count_lines(log_from(l2b), want_c) >= 1, log_from(l2b):sub(-300))

    -- c3: two aliases that fail at once say two lines, one for each
    reset_world()
    room120()
    J._slurm_cache = {}
    J.config.remote = J.config.remote or {}
    for _, name in ipairs({ "fake", "fake2" }) do
      J.config.remote[name] = { host = name .. "-host", transport_cmd = { "/bin/sh", "-c",
        "echo 'ssh: connect to host " .. name .. "-host port 22: Connection refused' >&2; exit 255" } }
      J._binary_verified[name] = true
    end
    local n2c = #notes
    J.open(pc, { alias = "fake" })
    J.open(pc2, { alias = "fake2" })
    H.wait(10000, function() return #level_since(n2c, WARN) >= 2 end)
    H.wait(500)
    local warns_c3 = level_since(n2c, WARN)
    local want_f1 = "jupynvim: the fake backend could not be started. :JupynvimConnect fake if the connection is gone"
    local want_f2 = "jupynvim: the fake2 backend could not be started. :JupynvimConnect fake2 if the connection is gone"
    chk("G26d c3: two aliases give two lines, each naming its own, and no error",
      #warns_c3 == 2 and warns_c3[1] == want_f1 and warns_c3[2] == want_f2 and #level_since(n2c, ERROR) == 0,
      table.concat(warns_c3, " | "))
    J.config.remote.fake2 = nil

    -- d: the local backend keeps its line, with the stderr line as the reason
    reset_world()
    local core = dir .. "/g26d-core"
    vim.fn.writefile({ "#!/bin/sh", "echo 'jupynvim-core: the runtime directory is not writable' >&2", "exit 1" }, core)
    vim.fn.setfperm(core, "rwxr-xr-x")
    J.config.core_path = core
    local pd = dir .. "/g26d-d.ipynb"
    H.fixture(pd)
    local n3, spawns3 = #notes, counter.n
    room120()
    local buf_d = J.open(pd)
    local warns_d0 = warns_settled(n3, 10000)
    H.wait(500)
    local errs_d = level_since(n3, ERROR)
    local want_d = T("no_notebook_exit", "local", "code=1: jupynvim-core: the runtime directory is not writable")
    local warns_d = level_since(n3, WARN)
    chk("G26d d: the local backend's one warning keeps its form, has the stderr line, and the open adds no error",
      #warns_d0 >= 1 and #warns_d == 1 and warns_d[1] == want_d and #errs_d == 0,
      table.concat(warns_d, " | ") .. " / " .. table.concat(errs_d, " | "))
    chk("G26d d: no local message names :JupynvimConnect or :JupynvimUseJob",
      not all_since(n3):find("JupynvimConnect", 1, true) and not all_since(n3):find("UseJob", 1, true), all_since(n3))
    chk("G26d d: nothing opened, one backend was started", buf_d == nil and no_notebook() and counter.n == spawns3 + 1,
      ("buf %s, %d -> %d"):format(tostring(buf_d), spawns3, counter.n))
  end)
  vim.env.PATH, vim.env.JNV_FAKE_SRUN_ENDED, vim.env.JNV_FAKE_LOGIN_SHELL = path0, ended0, shell0
  vim.env.JNV_FAKE_SRUN_DELAY = delay0
  J._slurm_cache = cache0
  pcall(function() Explorer.reset("fake") end)
  reset_world()
  if not ok then error(err, 0) end
end)

-- ── G26e: :JupynvimUseJob waits for the backend's first answer ─────────────
-- The backend :JupynvimUseJob starts in a job can take seconds to answer
-- (srun through ssh to a busy controller). The line that says the alias runs
-- in the job, and the explorer, come once it has answered, not when its start
-- returns (G26d covers one that exits first: nothing more is said). A backend
-- still silent after the wait (J._use_job_wait_ms) gets the explorer and the
-- line then, as one that answered does.
case("G26e :JupynvimUseJob says where the alias runs once its backend answered", function()
  reset_world()
  local python = vim.fn.exepath("python3")
  need("G26e python3 is found", python ~= "")
  local bin = dir .. "/g26e-bin"
  local ended = dir .. "/g26e-ended"
  fake_srun(bin)
  vim.fn.writefile({ "12345" }, ended)
  local path0, ended0, shell0 = vim.env.PATH, vim.env.JNV_FAKE_SRUN_ENDED, vim.env.JNV_FAKE_LOGIN_SHELL
  local delay0 = vim.env.JNV_FAKE_SRUN_DELAY
  local cache0, wait0 = J._slurm_cache, J._use_job_wait_ms
  local Explorer = require("jupynvim.remote.explorer")
  local ok, err = pcall(function()
    vim.env.PATH = bin .. ":" .. path0
    vim.env.JNV_FAKE_SRUN_ENDED = ended
    vim.env.JNV_FAKE_LOGIN_SHELL = "/bin/sh"
    local function slurm_profile()
      J.config.remote = J.config.remote or {}
      J.config.remote.fake = {
        host = "fake-host",
        core_path = CORE,
        transport_cmd = function(spec)
          local cmd = J._build_ssh_cmd(spec)
          return { python, "-I", FAKE_SSH, cmd[#cmd] }
        end,
      }
      J._binary_verified = J._binary_verified or {}
      J._binary_verified.fake = true
    end
    -- the INFO lines since n0 that say the alias runs in job `job`
    local function said(n0, job)
      local k = 0
      for _, m in ipairs(level_since(n0, INFO)) do
        if m == ("jupynvim: fake -> job %s"):format(job) then k = k + 1 end
      end
      return k
    end

    for _, r in ipairs({
      -- a: the backend answers after its start has returned
      { name = "a", label = "a backend slow to answer", job = "55555", delay = "6" },
      -- b: the backend is still silent when the wait runs out
      { name = "b", label = "a backend still silent after the wait", job = "56789", delay = "8", wait_ms = 1000 },
    }) do
      reset_world()
      slurm_profile()
      J._slurm_cache = {}
      J._use_job_wait_ms = r.wait_ms or wait0
      vim.env.JNV_FAKE_SRUN_DELAY = r.delay
      local label = "G26e " .. r.name .. " (" .. r.label .. ")"
      local master = { up = true, logins = 0, local_core = CORE }
      local n0, spawns = #notes, counter.n
      local cl, starting, early, start_line, at_line, explorer
      with_fake_ssh(master, function()
        J.use_job("fake", r.job)
        cl = J.clients.fake
        starting = type(cl) == "table" and cl.heard ~= true and cl.dead ~= true
        early = said(n0, r.job)
        start_line = starting_said(n0, "fake", "in job " .. r.job)
        H.wait(25000, function() return said(n0, r.job) >= 1 end)
        at_line = { heard = cl and cl.heard == true, explorer = Explorer.visible_win("fake") ~= nil }
        H.wait(25000, function() return cl and cl.heard == true end)
        H.wait(500)
        explorer = Explorer.visible_win("fake")
      end, { keep_build = true })
      vim.env.JNV_FAKE_SRUN_DELAY = nil
      J._use_job_wait_ms = wait0
      pcall(function() Explorer.reset("fake") end)
      need(label .. ": the backend has neither answered nor exited when :JupynvimUseJob returns", starting)
      chk(label .. ": nothing says the alias runs in the job when :JupynvimUseJob returns", early == 0, all_since(n0))
      chk(label .. ": one line says the backend is starting in the job when :JupynvimUseJob returns",
        start_line == 1 and starting_said(n0, "fake", "in job " .. r.job) == 1, all_since(n0))
      chk(label .. ": the line comes once", said(n0, r.job) == 1, all_since(n0))
      if r.wait_ms then
        chk(label .. ": the line and the explorer come when the wait runs out, with the backend still starting",
          at_line.heard == false and at_line.explorer == true, vim.inspect(at_line, { newline = " ", indent = "" }))
      else
        chk(label .. ": the line and the explorer come once the backend answered",
          at_line.heard == true and at_line.explorer == true, vim.inspect(at_line, { newline = " ", indent = "" }))
      end
      chk(label .. ": the backend answered and the explorer shows it", cl.heard == true and cl.dead ~= true and explorer ~= nil)
      chk(label .. ": one backend was started", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
      chk(label .. ": no warning", #level_since(n0, WARN) == 0 and #level_since(n0, ERROR) == 0, bad_since(n0))
    end
  end)
  vim.env.PATH, vim.env.JNV_FAKE_SRUN_ENDED, vim.env.JNV_FAKE_LOGIN_SHELL = path0, ended0, shell0
  vim.env.JNV_FAKE_SRUN_DELAY = delay0
  J._slurm_cache, J._use_job_wait_ms = cache0, wait0
  pcall(function() Explorer.reset("fake") end)
  reset_world()
  if not ok then error(err, 0) end
end)

-- ── G26f: the job id in the way back ───────────────────────────────────────
-- Typed without a job id, :JupynvimUseJob <alias> clears the alias's job: its
-- backend goes back to the login node, or to the profile's own `slurm`
-- command. So every line that names it as the way back after a job ended
-- names a job id to fill in, and the command without one says where the
-- backend now runs, never "-> job " with no id. While the backend starts,
-- :JupynvimUseJob says at once that it is starting there.
case("G26f :JupynvimUseJob names a job id, and without one says where the backend runs", function()
  reset_world()
  -- a: every Slurm line, typed as written with a job id in its placeholder
  for _, k in ipairs({ "respawn_failed_slurm", "blocked_call_slurm", "remote_copy_slurm", "start_failed_slurm" }) do
    chk("G26f a: there is a " .. k .. " line", J._notice_text ~= nil and J._notice_text[k] ~= nil)
  end
  local keys = {}
  for k in pairs(J._notice_text or {}) do
    if k:match("_slurm$") then keys[#keys + 1] = k end
  end
  table.sort(keys)
  for _, k in ipairs(keys) do
    -- every %s is the alias here (the reason and the copy path too): a
    -- placeholder the alias filled would not count as one
    local line = T(k, "fake", "fake", "fake", "fake", "fake")
    chk("G26f a: " .. k .. " names :JupynvimUseJob fake with a job id to fill in", usejob_hint_at(line, "fake") ~= nil, line)
    local typed = typed_hint(line, "67890")
    chk("G26f a: " .. k .. ", typed with a job id, names that job", typed == "JupynvimUseJob fake 67890",
      tostring(typed))
  end

  -- b, c: :JupynvimUseJob fake with no job id, while the alias has a job
  local python = vim.fn.exepath("python3")
  need("G26f python3 is found", python ~= "")
  local bin = dir .. "/g26f-bin"
  fake_srun(bin)
  local path0, ended0, shell0 = vim.env.PATH, vim.env.JNV_FAKE_SRUN_ENDED, vim.env.JNV_FAKE_LOGIN_SHELL
  local delay0 = vim.env.JNV_FAKE_SRUN_DELAY
  local cache0 = J._slurm_cache
  local Explorer = require("jupynvim.remote.explorer")
  local ok, err = pcall(function()
    vim.env.PATH = bin .. ":" .. path0
    vim.env.JNV_FAKE_SRUN_ENDED = dir .. "/g26f-ended" -- no such file: srun runs every job
    vim.env.JNV_FAKE_LOGIN_SHELL = "/bin/sh"
    vim.env.JNV_FAKE_SRUN_DELAY = nil
    local profile_srun = "srun --partition=GPU-shared --time=01:00:00"
    for _, r in ipairs({
      { name = "b", label = "a profile with no slurm command", where = "on the login node",
        line = "jupynvim: fake -> login node (no slurm)" },
      { name = "c", label = "a profile with a slurm command", slurm = profile_srun,
        where = "with the profile's slurm command (" .. profile_srun .. ")",
        line = "jupynvim: fake -> the profile's slurm command (" .. profile_srun .. ")" },
    }) do
      reset_world()
      local label = "G26f " .. r.name .. " (" .. r.label .. ")"
      local built = {}
      J.config.remote = J.config.remote or {}
      J.config.remote.fake = {
        host = "fake-host",
        core_path = CORE,
        slurm = r.slurm,
        -- the transport takes 6 s to start (past the start's own waits), so
        -- the backend is still starting when :JupynvimUseJob returns
        transport_cmd = function(spec)
          local cmd = J._build_ssh_cmd(spec)
          built[#built + 1] = cmd[#cmd]
          return { "/bin/sh", "-c", 'sleep "$1"; shift; exec "$@"', "sh", "6", python, "-I", FAKE_SSH, cmd[#cmd] }
        end,
      }
      J._binary_verified = J._binary_verified or {}
      J._binary_verified.fake = true
      J._slurm_cache = { fake = "srun --jobid=40962291 --overlap --unbuffered" }
      local master = { up = true, logins = 0, local_core = CORE }
      local n0, spawns = #notes, counter.n
      local cl, starting, start_line
      with_fake_ssh(master, function()
        local typed_ok, typed_err = ex("JupynvimUseJob fake")
        need(label .. ": :JupynvimUseJob fake runs", typed_ok, tostring(typed_err))
        cl = J.clients.fake
        starting = type(cl) == "table" and cl.heard ~= true and cl.dead ~= true
        start_line = starting_said(n0, "fake", r.where)
        H.wait(25000, function() return all_since(n0):find(r.line, 1, true) ~= nil end)
        H.wait(25000, function() return cl and cl.heard == true end)
        H.wait(300)
      end, { keep_build = true })
      pcall(function() Explorer.reset("fake") end)
      need(label .. ": the backend has neither answered nor exited when :JupynvimUseJob returns", starting)
      chk(label .. ": the job is cleared", J._slurm_cache.fake == nil, tostring(J._slurm_cache.fake))
      chk(label .. ": one backend was started", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
      chk(label .. ": the backend runs " .. (r.slurm and "under the profile's slurm command" or "with no slurm command"),
        #built == 1 and (r.slurm and built[1]:find(r.slurm .. " ", 1, true) ~= nil or
          (not r.slurm and not built[1]:find("srun", 1, true))), table.concat(built, " | "))
      chk(label .. ": one line says the backend is starting there when :JupynvimUseJob returns",
        start_line == 1 and starting_said(n0, "fake", r.where) == 1, all_since(n0))
      local k = 0
      for _, m in ipairs(level_since(n0, INFO)) do
        if m == r.line then k = k + 1 end
      end
      chk(label .. ": once the backend answered, one line says where it runs", k == 1, all_since(n0))
      chk(label .. ": no line names a job", not all_since(n0):find("-> job", 1, true), all_since(n0))
      chk(label .. ": the backend answered", cl ~= nil and cl.heard == true and cl.dead ~= true)
      chk(label .. ": no warning", bad_since(n0) == "", bad_since(n0))
    end
  end)
  vim.env.PATH, vim.env.JNV_FAKE_SRUN_ENDED, vim.env.JNV_FAKE_LOGIN_SHELL = path0, ended0, shell0
  vim.env.JNV_FAKE_SRUN_DELAY = delay0
  J._slurm_cache = cache0
  pcall(function() Explorer.reset("fake") end)
  reset_world()
  if not ok then error(err, 0) end
end)

-- ── G28: :w from the editor's copy writes in place when a rename would not do ─
-- A rename puts a new file at the notebook's name: a second name for the same
-- file (a hard link) would keep the old one, and a folder that cannot be
-- written to has no room for the temporary file. The backend writes in place,
-- so the editor's copy does too in those two cases.
case("G28 :w from the editor's copy keeps a hard link and works in a read-only folder", function()
  reset_world()
  if vim.uv.os_get_passwd().uid == 0 then
    info("G28 skipped: a superuser can write to a directory without permission")
    return
  end
  J._crash_limit = 1
  local sub = dir .. "/g28"
  vim.fn.mkdir(sub, "p")
  local ro = false
  local ok, err = pcall(function()
    -- a hard link
    local o = open_nb("g28a", { dir = sub })
    need("G28 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    local link = sub .. "/g28a_link.ipynb"
    need("G28 a hard link is made", vim.uv.fs_link(o.path, link) == true)
    local ino = vim.uv.fs_stat(o.path).ino
    strike()
    need("G28 the notebook is blocked", H.wait(8000, function() return blocked(o.nb) end), notice_of(o.nb))
    set_source(o.nb, "c2", "y = 2  # through the hard link")
    J._sync_model(o.nb)
    local n0 = #notes
    vim.api.nvim_set_current_win(o.win)
    vim.cmd("write")
    local st, stl = vim.uv.fs_stat(o.path), vim.uv.fs_stat(link)
    chk("G28 the notebook's name and the link are still one file",
      st ~= nil and stl ~= nil and st.ino == ino and stl.ino == ino and st.nlink == 2,
      vim.inspect({ ino = ino, name = st and st.ino, link = stl and stl.ino, nlink = st and st.nlink }))
    local doc, doc2 = decode_file(o.path), decode_file(link)
    chk("G28 both names hold the edit",
      doc ~= nil and doc2 ~= nil and src_of(file_cell(doc, "c2")) == "y = 2  # through the hard link"
        and src_of(file_cell(doc2, "c2")) == "y = 2  # through the hard link",
      tostring(doc and src_of(file_cell(doc, "c2"))) .. " / " .. tostring(doc2 and src_of(file_cell(doc2, "c2"))))
    chk("G28 the file is what the editor's writer makes", H.read(o.path) == model_bytes(o.nb),
      first_diff(H.read(o.path), model_bytes(o.nb)))
    chk("G28 the buffer is not modified and no error", not vim.bo[o.buf].modified and #level_since(n0, ERROR) == 0,
      bad_since(n0))
    local leftovers = {}
    for name in vim.fs.dir(sub) do
      if name:find("%.tmp$") then leftovers[#leftovers + 1] = name end
    end
    chk("G28 no temporary file is left", #leftovers == 0, table.concat(leftovers, ","))
    reset_world()

    -- a folder that cannot be written to
    J._crash_limit = 1
    local rodir = dir .. "/g28ro"
    vim.fn.mkdir(rodir, "p")
    local r = open_nb("g28b", { dir = rodir })
    need("G28 the kernel starts in the folder", wait_kernel(r.nb), tostring(r.nb.kernel_error))
    strike()
    need("G28 the notebook in the folder is blocked", H.wait(8000, function() return blocked(r.nb) end),
      notice_of(r.nb))
    set_source(r.nb, "c2", "y = 3  # in a read-only folder")
    J._sync_model(r.nb)
    local n1 = #notes
    local ino_b = vim.uv.fs_stat(r.path).ino
    vim.uv.fs_chmod(rodir, tonumber("555", 8))
    ro = true
    vim.api.nvim_set_current_win(r.win)
    ex("write")
    vim.uv.fs_chmod(rodir, tonumber("755", 8))
    ro = false
    local doc3 = decode_file(r.path)
    chk("G28 the file in a read-only folder holds the edit, written in place",
      doc3 ~= nil and src_of(file_cell(doc3, "c2")) == "y = 3  # in a read-only folder"
        and vim.uv.fs_stat(r.path).ino == ino_b,
      tostring(doc3 and src_of(file_cell(doc3, "c2"))) .. " / " .. all_since(n1))
    chk("G28 no error and the buffer is not modified", #level_since(n1, ERROR) == 0 and not vim.bo[r.buf].modified,
      bad_since(n1))
  end)
  if ro then pcall(vim.uv.fs_chmod, dir .. "/g28ro", tonumber("755", 8)) end
  reset_world()
  if not ok then error(err, 0) end
end)

-- ── G29: a notebook closed during its restore ──────────────────────────────
-- A call made for the notebook's old session while the restore is on its way
-- waits for it. When the notebook is closed meanwhile, the restore's session
-- is not wanted and the call has nothing to wait for: it fails with the
-- closed text.
case("G29 a notebook closed during its restore", function()
  reset_world()
  local o = open_nb("g29")
  local nb = o.nb
  need("G29 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local old = nb.session_id
  local armed = counter.n + 1
  local held = false
  counter.intercept = function(client, n)
    if n ~= armed then return end
    local real = client.call
    client.call = function(self, method, params, cb)
      if method == "restore_session" and not held then
        held = true
        vim.defer_fn(function() real(self, method, params, cb) end, 3000)
        return
      end
      return real(self, method, params, cb)
    end
  end
  strike()
  need("G29 the restore is on its way", H.wait(10000, function() return nb._recover_client ~= nil and held end),
    notice_of(nb))
  counter.intercept = nil
  local got
  J._nb_client(nb):call("snapshot", { session_id = old }, function(err, res) got = { err = err, res = res } end)
  vim.api.nvim_buf_delete(o.buf, { force = true })
  local t0 = vim.uv.hrtime()
  local answered = H.wait(10000, function() return got ~= nil end)
  info(("G29 the held call was answered %.0f ms after the notebook was closed"):format(ms_since(t0)))
  chk("G29 the held call fails with the closed text within 10 s",
    answered and got.err == "jupynvim: the notebook was closed" and got.res == nil, vim.inspect(got))
  chk("G29 the closed notebook is gone", NB.get(o.buf) == nil)
  reset_world()
end)

-- ── G30: an interrupt and a stop right after a remote backend dies ─────────
-- The kill and the interrupt come in one turn, before the loop has seen the
-- exit. The interrupt touches the kernel, so the recovery does not send it to
-- the new backend: it fails it with its own line (the backend exited, the
-- kernel is restarting). That line is the editor's own and says what the
-- interrupt wanted to know, so it shows as it is at WARN, the color of the
-- notice; red stays for a backend that refused. A stop made once the restore is
-- done reaches the restored session on the new backend.
case("G30 stop and interrupt right after a remote backend dies", function()
  reset_world()
  local o = open_fake("g30")
  local nb = o.nb
  need("G30 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local c1 = J.clients.fake
  local n0 = #notes
  strike_client(c1)
  J.interrupt_kernel(o.buf)
  local restored = H.wait(20000, function() return done(nb) end)
  chk("G30 the notebook is restored", restored, notice_of(nb) .. " / " .. all_since(n0))
  local want = T("kernel_lost", J._last_exit and J._last_exit.reason or "")
  local warns, errs = level_since(n0, WARN), level_since(n0, ERROR)
  chk("G30 the interrupt made at the death says the kernel was lost, once, at WARN",
    #warns == 1 and warns[1] == want and want ~= "",
    ("want %q; WARN: %s | all: %s"):format(want, table.concat(warns, " | "), all_since(n0)))
  chk("G30 no ERROR", #errs == 0, table.concat(errs, " | "))

  -- the stop goes to the notebook's backend and its restored session; it is
  -- tapped before it is made, so a backend it starts itself would show here
  local c2 = J.clients.fake
  local log = {}
  local untap = function() end
  if c2 ~= nil and c2 ~= c1 then untap = tap(c2, log) end
  local n1 = #notes
  J.stop_kernel(o.buf)
  local replied = H.wait(5000, function()
    local _, a = calls_of(log, "stop_kernel", nb.session_id)
    return a >= 1
  end)
  local sn, sa, serr = calls_of(log, "stop_kernel", nb.session_id)
  chk("G30 the stop reached the restored session",
    restored and c2 ~= nil and c2 ~= c1 and nb.client == c2 and replied and sn == 1 and sa == 1 and serr == nil
      and #level_since(n1, ERROR) == 0,
    ("%d sent, %d answered, error %s; notebook on its own new backend %s; %s"):format(sn, sa, tostring(serr),
      tostring(c2 ~= nil and c2 ~= c1 and nb.client == c2), all_since(n1)))
  chk("G30 the stop shows no warning", #level_since(n1, WARN) == 0, all_since(n1))
  untap()
  reset_world()
end)

-- ── G31: a read of a notebook that does not end in a new notebook ──────────
-- :e! takes the buffer's text and its autocommands before the open runs, and
-- with them its syntax items, its treesitter highlighter and its language
-- clients. So the editor here has all three, as a user's has: the filetype
-- plugins and syntax, a server of the user's (it answers initialize, and
-- nothing else) and, while ts.on, a highlighter started on FileType, with
-- indentexpr and ]c bound there the way nvim-treesitter and its textobjects
-- bind them. Without a python parser the bundled lua parser stands in: only its
-- being active counts.
local function buf_lines(o) return vim.api.nvim_buf_get_lines(o.buf, 0, -1, false) end

local function fake_server()
  return function(dispatchers)
    local closing = false
    local srv = {}
    function srv.request(method, _, callback)
      vim.schedule(function()
        if method == "initialize" then callback(nil, { capabilities = { textDocumentSync = 1 } })
        else callback(nil, vim.NIL) end
      end)
      return true, 1
    end
    function srv.notify(method)
      if method == "exit" then closing = true; dispatchers.on_exit(0, 15) end
      return true
    end
    function srv.is_closing() return closing end
    function srv.terminate() closing = true end
    return srv
  end
end

vim.cmd("filetype plugin indent on")
vim.cmd("syntax on")
vim.lsp.config("pyright", { cmd = fake_server(), filetypes = { "python" } })
vim.lsp.enable("pyright")
local ts = { on = false, lang = pcall(vim.treesitter.get_string_parser, "x=1", "python") and "python" or "lua" }
if ts.lang == "lua" then vim.treesitter.language.register("lua", "python") end
local ts_group = vim.api.nvim_create_augroup("G31Treesitter", { clear = true })
vim.api.nvim_create_autocmd("FileType", {
  group = ts_group, pattern = "python",
  callback = function(a)
    vim.bo[a.buf].indentexpr = "nvim_treesitter#indent()"
    vim.keymap.set("n", "]c", function() end, { buffer = a.buf, desc = "Next Class Start" })
    if ts.on then vim.treesitter.start(a.buf, ts.lang) end
  end,
})

-- what ]c does in the buffer
local function next_key(buf)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
    if m.lhs == "]c" then return m.desc end
  end
end

local function client_names(buf)
  local names = {}
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf })) do names[#names + 1] = c.name end
  table.sort(names)
  return table.concat(names, " ")
end

-- What the kernel's client answers at the start of cell c1: "items" while a
-- kernel runs, "nothing" when none does, "no answer" when no client took it.
local function completion(o)
  local kernel
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = o.buf, name = "jupynvim_kernel" })) do kernel = c end
  if not kernel then return "no answer" end
  local row = CM.ranges(o.buf)[idx_of(NB.get(o.buf), "c1")].start
  local got = vim.lsp.buf_request_sync(o.buf, "textDocument/completion",
    { textDocument = { uri = vim.uri_from_bufnr(o.buf) }, position = { line = row, character = 0 } }, 3000)
  local answer = got and got[kernel.id]
  if not answer then return "no answer" end
  local items = answer.result and (answer.result.items or answer.result) or {}
  return #items > 0 and "items" or "nothing"
end

-- A new kernel answers its first completion only once the setup the editor
-- sends at kernel_started (a silent %matplotlib inline) has run and its
-- completer has loaded; on a loaded machine that outlasts the backend's 2 s
-- answer time, and that request answers "nothing". So a check of what the
-- kernel's client answers asks until it gets the answer it wants, up to
-- SETTLE_MS: a client that answers wrong never does, and only a failure waits
-- that long. Returns whether it came, and the last answer.
local SETTLE_MS = 60000
local function completion_settles(o, want)
  local last
  local came = H.wait(SETTLE_MS, function()
    last = completion(o)
    return last == want
  end)
  return came, last
end

-- The buffer's language tools as they stand.
local function tools_of(o)
  local state = {
    clients = client_names(o.buf),
    highlighter = vim.treesitter.highlighter.active[o.buf] ~= nil,
    syntax = vim.api.nvim_buf_call(o.buf, function() return #vim.fn.execute("syntax list") end),
    indent = vim.bo[o.buf].indentexpr,
  }
  -- a running kernel completes, a blocked notebook's client answers nothing
  local came
  came, state.answer = completion_settles(o, o.nb.kernel_started == true and "items" or "nothing")
  need("the notebook has its tools before the read", state.clients:find("jupynvim_kernel", 1, true) ~= nil
    and state.clients:find("pyright", 1, true) ~= nil and came
    and state.indent == "python#GetIndent(v:lnum)"
    and (ts.on and state.highlighter or (not ts.on and state.syntax > 1000)), vim.inspect(state))
  return state
end

local function reread(o, n0)
  vim.api.nvim_set_current_win(o.win)
  vim.api.nvim_set_current_buf(o.buf)
  o.tools = o.tools or tools_of(o)
  -- on a line past the first, to see that the read keeps it
  o.cursor = { CM.ranges(o.buf)[idx_of(o.nb, "c3")].start + 1, 0 }
  vim.api.nvim_win_set_cursor(o.win, o.cursor)
  -- and a place a cell remembers
  o.place = { CM.ranges(o.buf)[idx_of(o.nb, "c1")].start + 2, 3 }
  CM.set_position(o.buf, idx_of(o.nb, "c1"), o.place[1], o.place[2])
  local ok, err = ex("edit!")
  H.wait(3000, function() return #notes > n0 end)
  H.wait(300)
  return ok, err
end

-- The notebook is on the screen as it was, and everything that needs its
-- buffer works: its autocommands, nothing of the read in its undo history.
local function kept(name, o, nb, lines0, ok, err)
  chk(name .. " :e! raises no error", ok, tostring(err))
  chk(name .. " the notebook stays", NB.get(o.buf) == nb, tostring(NB.get(o.buf)))
  chk(name .. " the buffer shows it again", vim.deep_equal(buf_lines(o), lines0),
    #buf_lines(o) .. " lines, " .. #lines0 .. " before")
  chk(name .. " the buffer keeps its buftype and the write autocommand", vim.bo[o.buf].buftype == "acwrite" and
    #vim.api.nvim_get_autocmds({ group = "Jupynvim_" .. o.buf, event = "BufWriteCmd" }) == 1)
  chk(name .. " nothing of the read is left to undo", #vim.api.nvim_buf_call(o.buf, vim.fn.undotree).entries == 0,
    vim.inspect(vim.api.nvim_buf_call(o.buf, vim.fn.undotree).entries):sub(1, 200))
  chk(name .. " a read mark is not left behind", nb.reloading == nil, tostring(nb.reloading))
  chk(name .. " the cursor stays on its line", o.cursor == nil or
    vim.deep_equal(vim.api.nvim_win_get_cursor(o.win), o.cursor),
    vim.inspect(vim.api.nvim_win_get_cursor(o.win)) .. " / " .. vim.inspect(o.cursor))
  chk(name .. " the place the cell remembers stays", o.place == nil or
    vim.deep_equal(CM.get_positions(o.buf)[idx_of(nb, "c1")], o.place),
    vim.inspect(CM.get_positions(o.buf)))
  local want = o.tools
  chk(name .. " its language clients are the ones it had", H.wait(3000, function()
    return client_names(o.buf) == want.clients
  end), client_names(o.buf) .. " / " .. want.clients)
  local came, last = completion_settles(o, want.answer)
  chk(name .. " the kernel's client answers as it did", came, tostring(last) .. " / " .. want.answer)
  chk(name .. " the highlighter is as it was", H.wait(1000, function()
    return (vim.treesitter.highlighter.active[o.buf] ~= nil) == want.highlighter
  end), tostring(want.highlighter))
  local syntax = vim.api.nvim_buf_call(o.buf, function() return #vim.fn.execute("syntax list") end)
  chk(name .. " the syntax items are as they were", syntax == want.syntax, syntax .. " / " .. want.syntax)
  chk(name .. " indenting is as it was", vim.bo[o.buf].indentexpr == want.indent, vim.bo[o.buf].indentexpr)
  chk(name .. " ]c is the notebook's after the FileType plugins", H.wait(1000, function()
    return next_key(o.buf) == "Next cell"
  end), tostring(next_key(o.buf)))
end

case("G31 :e! on a blocked notebook keeps it", function()
  for _, r in ipairs({ { label = "G31 local" }, { label = "G31 remote", remote = true } }) do
    local name = r.label
    reset_world()
    local o = r.remote and open_fake("g31r") or open_nb("g31l")
    local nb = o.nb
    need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
    -- a client no configuration here names, as the remote relay's: only the
    -- buffer knows it was attached
    local relayed = "jupynvim:pyright@fake"
    need(name .. " a relayed client attaches", vim.lsp.start({ name = relayed, cmd = fake_server(), root_dir = "/" },
      { bufnr = o.buf, reuse_client = function() return false end }) ~= nil and
      H.wait(3000, function() return client_names(o.buf):find(relayed, 1, true) ~= nil end))
    -- and one the user took off this buffer earlier: the read does not bring it back
    local gone = "jupynvim:gone@fake"
    local gone_id = vim.lsp.start({ name = gone, cmd = fake_server(), root_dir = "/" },
      { bufnr = o.buf, reuse_client = function() return false end })
    need(name .. " a client attaches and is taken off", gone_id ~= nil and
      H.wait(3000, function() return client_names(o.buf):find(gone, 1, true) ~= nil end))
    vim.lsp.buf_detach_client(o.buf, gone_id)
    H.wait(100)
    set_source(nb, "c2", "y = 2  # kept through the read")
    J._sync_model(nb)
    if r.remote then
      J.config.remote.fake.transport_cmd = { "/usr/bin/false" }
      strike_client(J.clients.fake)
    else
      J._crash_limit = 1
      strike()
    end
    need(name .. " the notebook is blocked", H.wait(15000, function() return blocked(nb) end), notice_of(nb))
    H.wait(500)
    o.tools = tools_of(o)
    need(name .. " a relayed client is among them", o.tools.clients:find(relayed, 1, true) ~= nil, o.tools.clients)
    local lines0 = buf_lines(o)
    local notice0, spawns, n0 = notice_of(nb), counter.n, #notes
    local ok, err = reread(o, n0)
    kept(name, o, nb, lines0, ok, err)
    chk(name .. " says its blocked line once, as a warning, and no error",
      #level_since(n0, WARN) == 1 and level_since(n0, WARN)[1] == nb.detached.message
        and #level_since(n0, ERROR) == 0, all_since(n0))
    chk(name .. " nothing was started", counter.n == spawns, ("%d -> %d"):format(spawns, counter.n))
    chk(name .. " it stays blocked, with its notice", blocked(nb) and notice_of(nb) == notice0, notice_of(nb))
    chk(name .. " the edit the file does not have is kept, and the buffer says so",
      nb:get_cell("c2").source == "y = 2  # kept through the read" and vim.bo[o.buf].modified)

    local want = model_bytes(nb)
    local n1 = #notes
    local okw, errw = ex("write")
    chk(name .. " :w works", okw, tostring(errw))
    -- a remote notebook's goes to its recovery copy and stays modified (G4)
    local saved = r.remote and expected_copy(nb.path) or o.path
    H.wait(3000, function() return H.read(saved) == want end)
    chk(name .. " :w saved the editor's copy", want ~= nil and H.read(saved) == want
      and vim.bo[o.buf].modified == (r.remote == true), all_since(n1))

    if r.remote then J.config.remote.fake.transport_cmd = { CORE } end
    J.recover()
    chk(name .. " :JupynvimRecover restores it", H.wait(20000, function() return done(nb) end), notice_of(nb))
    chk(name .. " the kernel works again", H.run(J, o.buf, idx_of(nb, "probe"), 20000) == true)
    local came, last = completion_settles(o, "items")
    chk(name .. " and answers a completion", came, tostring(last))
    chk(name .. " the clients stay through the recovery", client_names(o.buf) == o.tools.clients,
      client_names(o.buf))
    for _, c in ipairs(vim.lsp.get_clients({ name = relayed })) do c:stop() end
    for _, c in ipairs(vim.lsp.get_clients({ name = gone })) do c:stop() end
  end
  reset_world()
end)

case("G31 :e! on a disconnected notebook starts nothing", function()
  local name = "G31 disconnected"
  reset_world()
  local o = open_fake("g31n")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  without_ssh(function() J.disconnect("fake") end)
  need(name .. " the notebook is blocked", H.wait(10000, function() return blocked(nb) end), notice_of(nb))
  H.wait(1200)
  local lines0, spawns, n0 = buf_lines(o), counter.n, #notes
  local ok, err = reread(o, n0)
  kept(name, o, nb, lines0, ok, err)
  chk(name .. " says its line, which names the connect, and no error", #level_since(n0, WARN) == 1 and
    level_since(n0, WARN)[1] == T("disconnected", "fake", "fake") and #level_since(n0, ERROR) == 0, all_since(n0))
  chk(name .. " no backend was started", counter.n == spawns and J.clients.fake == nil,
    ("%d -> %d"):format(spawns, counter.n))
  reset_world()
end)

case("G31 :edit of a blocked notebook closed with :bdelete shows it again", function()
  local name = "G31 bdelete"
  reset_world()
  local o = open_nb("g31d")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local ft = vim.bo[o.buf].filetype
  -- one key of each: the cell keys, and the notebook keys
  local function keys() return vim.fn.maparg("dd", "n", false, true).buffer == 1
    and vim.fn.maparg("]c", "n", false, true).buffer == 1 end
  need(name .. " the notebook has its filetype and keys", ft ~= "" and keys())
  o.tools = tools_of(o)
  -- the place a cell remembers, in the file an open reads it from
  local place = { CM.ranges(o.buf)[idx_of(nb, "c1")].start + 2, 3 }
  CM.set_position(o.buf, idx_of(nb, "c1"), place[1], place[2])
  J._persist_cursor_positions(nb, o.buf)
  J._crash_limit = 1
  strike()
  need(name .. " the notebook is blocked", H.wait(15000, function() return blocked(nb) end), notice_of(nb))
  H.wait(500)
  o.tools.answer = completion(o)
  local lines0 = buf_lines(o)
  vim.cmd("enew")
  local scratch = vim.api.nvim_get_current_buf()
  vim.cmd("bdelete " .. o.buf)
  need(name .. " :bdelete keeps the notebook and unloads the buffer",
    NB.get(o.buf) == nb and not vim.api.nvim_buf_is_loaded(o.buf))
  local n0 = #notes
  local ok, err = ex("edit " .. vim.fn.fnameescape(vim.api.nvim_buf_get_name(o.buf)))
  H.wait(3000, function() return #notes > n0 end)
  H.wait(300)
  chk(name .. " :edit raises no error", ok, tostring(err))
  chk(name .. " it opens in the same buffer", vim.api.nvim_get_current_buf() == o.buf,
    vim.api.nvim_get_current_buf() .. ", the notebook's is " .. o.buf .. ", the scratch one " .. scratch)
  o.win = vim.api.nvim_get_current_win()
  kept(name, o, nb, lines0, ok, err)
  chk(name .. " says its blocked line", level_since(n0, WARN)[1] == nb.detached.message, all_since(n0))
  chk(name .. " the buffer is not modified", not vim.bo[o.buf].modified)
  chk(name .. " the filetype, the b: vars and the keys are back", vim.bo[o.buf].filetype == ft and
    vim.b[o.buf].jupynvim_filetype == ft and keys(),
    vim.bo[o.buf].filetype .. " / " .. tostring(vim.b[o.buf].jupynvim_filetype))
  chk(name .. " the buffer has no swap file", vim.bo[o.buf].swapfile == false)
  chk(name .. " the ftplugin and the indent file ran", vim.b[o.buf].did_ftplugin == 1 and vim.b[o.buf].did_indent == 1)
  chk(name .. " the indent guides stay off", vim.b[o.buf].snacks_indent == false)
  chk(name .. " the place the cell remembers is read back",
    vim.deep_equal(CM.get_positions(o.buf)[idx_of(nb, "c1")], place), vim.inspect(CM.get_positions(o.buf)))

  -- clients that went while the notebook was closed start again, as on an open
  vim.cmd("enew")
  vim.cmd("bdelete " .. o.buf)
  for _, c in ipairs(vim.lsp.get_clients()) do c:stop() end
  need(name .. " the clients are gone", H.wait(3000, function() return #vim.lsp.get_clients() == 0 end))
  n0 = #notes
  ok, err = ex("edit " .. vim.fn.fnameescape(vim.api.nvim_buf_get_name(o.buf)))
  H.wait(3000, function() return #notes > n0 end)
  H.wait(300)
  chk(name .. " clients stopped in between start again", H.wait(3000, function()
    return client_names(o.buf) == o.tools.clients
  end), client_names(o.buf))
  reset_world()
end)

case("G31 every read that fails keeps the highlighter", function()
  for _, path in ipairs({ "blocked", "parse", "bdelete" }) do
    local name = "G31 treesitter " .. path
    reset_world()
    ts.on = true
    local o = open_nb("g31h" .. path)
    local nb = o.nb
    need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
    H.wait(500)
    o.tools = tools_of(o)
    if path == "parse" then
      local f = assert(io.open(o.path, "wb"))
      f:write("<<<<<<< HEAD\n{ this is no notebook\n")
      f:close()
    else
      J._crash_limit = 1
      strike()
      need(name .. " the notebook is blocked", H.wait(15000, function() return blocked(nb) end), notice_of(nb))
      H.wait(500)
      o.tools.answer = completion(o)
    end
    local lines0, n0 = buf_lines(o), #notes
    local ok, err
    if path == "bdelete" then
      vim.cmd("enew")
      vim.cmd("bdelete " .. o.buf)
      ok, err = ex("edit " .. vim.fn.fnameescape(vim.api.nvim_buf_get_name(o.buf)))
      H.wait(3000, function() return #notes > n0 end)
      H.wait(300)
      o.win = vim.api.nvim_get_current_win()
    else
      ok, err = reread(o, n0)
    end
    kept(name, o, nb, lines0, ok, err)
    chk(name .. " the highlighter runs", vim.treesitter.highlighter.active[o.buf] ~= nil)
    chk(name .. " the regex syntax stays off under it", vim.bo[o.buf].syntax == "", vim.bo[o.buf].syntax)
    reset_world()
  end
  ts.on = false
end)

case("G31 a read in cell command mode lays out its placeholder lines", function()
  local name = "G31 placeholders"
  reset_world()
  local o = open_nb("g31x")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  need(name .. " command mode locks the buffer", vim.bo[o.buf].modifiable == false)
  local rows = #buf_lines(o) + 10
  local f = assert(io.open(o.path, "wb"))
  f:write(string.rep("<<<<<<< HEAD\n", rows))
  f:close()
  local lines0, n0 = buf_lines(o), #notes
  o.tools = tools_of(o)
  vim.api.nvim_set_current_win(o.win)
  vim.api.nvim_set_current_buf(o.buf)
  local ok, err = ex("edit!")
  -- in the turn of the read, where a picker that grepped the file's json sets
  -- the cursor on the line it found
  local count = vim.api.nvim_buf_line_count(o.buf)
  local set = pcall(vim.api.nvim_win_set_cursor, o.win, { rows, 0 })
  chk(name .. " the read has a line for each line of the file", count == rows, count .. " / " .. rows)
  chk(name .. " the cursor can go to the last of them", set)
  H.wait(3000, function() return #notes > n0 end)
  H.wait(300)
  kept(name, o, nb, lines0, ok, err)
  chk(name .. " the buffer is locked again", vim.bo[o.buf].modifiable == false)
  reset_world()
end)

-- The local open's request goes by call_blocking (v0.5.0 w2-fastopen), by
-- call_sync where call_blocking cannot read the pipe itself: fn(real, self,
-- method, ...) answers the first open request made on cl, real being the
-- method it went by. Every other request, and every later open, goes as it
-- would; both methods are put back before fn runs.
local function on_open(cl, fn)
  local real_sync, real_blocking = cl.call_sync, cl.call_blocking
  local function restore() cl.call_sync, cl.call_blocking = real_sync, real_blocking end
  cl.call_sync = function(self, method, ...)
    if method ~= "open" then return real_sync(self, method, ...) end
    restore()
    return fn(real_sync, self, method, ...)
  end
  cl.call_blocking = function(self, method, ...)
    if method ~= "open" then return real_blocking(self, method, ...) end
    restore()
    return fn(real_blocking, self, method, ...)
  end
  return restore
end

case("G31 a buffer hidden while the read waits gets its tools back", function()
  local name = "G31 hidden"
  reset_world()
  local o = open_nb("g31z")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local f = assert(io.open(o.path, "wb"))
  f:write("<<<<<<< HEAD\n{ this is no notebook\n")
  f:close()
  local lines0, n0 = buf_lines(o), #notes
  o.tools = tools_of(o)
  local hidden0 = vim.go.hidden
  vim.go.hidden = true
  vim.api.nvim_set_current_win(o.win)
  vim.api.nvim_set_current_buf(o.buf)
  -- as :bufdo e! leaves it: the read runs once another buffer has the window
  local ok, err = ex("edit!")
  vim.cmd("enew")
  need(name .. " no window shows it", vim.fn.bufwinid(o.buf) == -1)
  H.wait(3000, function() return #notes > n0 end)
  H.wait(300)
  vim.api.nvim_win_set_buf(o.win, o.buf)
  H.wait(300)
  kept(name, o, nb, lines0, ok, err)
  chk(name .. " the only error is the file's", #level_since(n0, ERROR) == 1, all_since(n0))
  vim.go.hidden = hidden0
  reset_world()
end)

case("G31 a file that no longer parses keeps the notebook on its live backend", function()
  local name = "G31 parse"
  reset_world()
  local o = open_nb("g31p")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  need(name .. " c1 runs", H.run(J, o.buf, idx_of(nb, "c1"), 20000))
  local lines0, sid0 = buf_lines(o), nb.session_id
  local cl = J.client
  local good = H.read(o.path)
  local f = assert(io.open(o.path, "wb"))
  f:write("<<<<<<< HEAD\n{ this is no notebook\n")
  f:close()
  local n0 = #notes
  local ok, err = reread(o, n0)
  kept(name, o, nb, lines0, ok, err)
  chk(name .. " says why, once", #level_since(n0, ERROR) == 1 and
    level_since(n0, ERROR)[1]:find("jupynvim open failed: ", 1, true) == 1, all_since(n0))
  chk(name .. " the session is still the one it had", nb.session_id == sid0 and nb.client == cl)
  chk(name .. " its kernel still runs cells", H.run(J, o.buf, idx_of(nb, "probe"), 20000) == true)

  -- what the file holds is in no notebook: :w leaves it, and says how to write
  local broken = H.read(o.path)
  local n2 = #notes
  vim.api.nvim_set_current_win(o.win)
  vim.bo[o.buf].modified = true
  ex("write")
  H.wait(300)
  chk(name .. " :w leaves the file it could not read", H.read(o.path) == broken, tostring(H.read(o.path)):sub(1, 40))
  chk(name .. " and says :w! writes over it", #level_since(n2, ERROR) == 1 and
    level_since(n2, ERROR)[1] == J._notice_text.unread_file, all_since(n2))
  ex("write!")
  H.wait(3000, function() return H.read(o.path) ~= broken end)
  chk(name .. " :w! writes the notebook", decode_file(o.path) ~= nil, tostring(H.read(o.path)):sub(1, 40))
  f = assert(io.open(o.path, "wb"))
  f:write(broken)
  f:close()
  set_source(nb, "c2", "y = 2  # after the overwrite")
  ex("write")
  H.wait(3000, function() return H.read(o.path) ~= broken end)
  chk(name .. " and after it :w writes again", decode_file(o.path) ~= nil, tostring(H.read(o.path)):sub(1, 40))

  -- the same read that answers: the old session goes only after the new open
  f = assert(io.open(o.path, "wb"))
  f:write(good)
  f:close()
  local order = {}
  -- a local open asks with call_blocking (v0.5.0 w2-fastopen), which takes
  -- call_sync's path where it cannot read the pipe itself
  local real_sync, real_blocking, real_call = cl.call_sync, cl.call_blocking, cl.call
  cl.call_sync = function(self, method, ...)
    if method == "open" then order[#order + 1] = "open" end
    return real_sync(self, method, ...)
  end
  cl.call_blocking = function(self, method, ...)
    if method == "open" then order[#order + 1] = "open" end
    return real_blocking(self, method, ...)
  end
  cl.call = function(self, method, params, ...)
    if method == "close" and params.session_id == sid0 then order[#order + 1] = "close" end
    return real_call(self, method, params, ...)
  end
  local n1 = #notes
  vim.api.nvim_set_current_win(o.win)
  ex("edit!")
  H.wait(5000, function() return NB.get(o.buf) ~= nb and NB.get(o.buf) ~= nil end)
  cl.call_sync, cl.call_blocking, cl.call = real_sync, real_blocking, real_call
  chk(name .. " a read that answers replaces the notebook", NB.get(o.buf) ~= nil and NB.get(o.buf) ~= nb,
    all_since(n1))
  chk(name .. " the old session is closed once the new open answered, not before",
    table.concat(order, " ") == "open close", table.concat(order, " "))
  reset_world()
end)

case("G31 the backend dies while the read waits", function()
  local name = "G31 crash"
  reset_world()
  local o = open_nb("g31c")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  set_source(nb, "c2", "y = 2  # unsaved")
  J._sync_model(nb)
  local lines0, cells0 = buf_lines(o), #nb.cells
  local cl = J.client
  -- A local open asks with call_blocking (v0.5.0 w2-fastopen), whose wait
  -- runs no main loop event, so the backend is killed as the request goes out
  -- (stopped first, so it does not answer); a call_sync of the open (the
  -- fallback) kills it inside its wait, as before.
  local real, real_blocking = cl.call_sync, cl.call_blocking
  local struck, read_lines
  cl.call_sync = function(self, method, ...)
    if method ~= "open" then return real(self, method, ...) end
    cl.call_sync, cl.call_blocking = real, real_blocking
    H.sigstop(cl.pid)
    vim.defer_fn(function() struck = strike() end, 100)
    local e, res = real(self, method, ...)
    read_lines = table.concat(buf_lines(o), "")
    return e, res
  end
  cl.call_blocking = function(self, method, ...)
    if method ~= "open" then return real_blocking(self, method, ...) end
    cl.call_sync, cl.call_blocking = real, real_blocking
    H.sigstop(cl.pid, nil, { no_loop = true })
    struck = strike()
    -- (the third value says no answer came: the backend said nothing of the file)
    local e, res, answered = real_blocking(self, method, ...)
    read_lines = table.concat(buf_lines(o), "")
    return e, res, answered
  end
  local n0 = #notes
  local ok, err = reread(o, n0)
  chk(name .. " the backend died during the read", struck ~= nil)
  chk(name .. " the restore left the read's placeholder lines alone", read_lines == "", tostring(read_lines))
  chk(name .. " the notebook is restored", H.wait(20000, function() return done(nb) end), notice_of(nb))
  kept(name, o, nb, lines0, ok, err)
  chk(name .. " the model is whole, placeholder lines did not reach it",
    #nb.cells == cells0 and nb:get_cell("c2").source == "y = 2  # unsaved", tostring(nb:get_cell("c2").source))
  chk(name .. " the restored session holds the editor's cells",
    H.wait(3000, function()
      local e, res = nb.client:call_sync("snapshot", { session_id = nb.session_id }, 2000)
      if e or type(res) ~= "table" then return false end
      for _, c in ipairs(res.cells or {}) do
        if c.id == "c2" then return c.source == "y = 2  # unsaved" end
      end
      return false
    end))
  set_source(nb, "c2", "y = 2  # saved after the crash")
  ex("write")
  chk(name .. " a backend that died says nothing about the file: :w saves", H.wait(3000, function()
    return (H.read(o.path) or ""):find("# saved after the crash", 1, true) ~= nil
  end))
  reset_world()
end)

case("G31 an event during the read", function()
  local name = "G31 event"
  reset_world()
  local Render = require("jupynvim.notebook.render")
  local o = open_nb("g31e")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local lines0 = buf_lines(o)
  local cl = J.client
  -- a local open asks with call_blocking (v0.5.0 w2-fastopen), call_sync
  -- where it cannot read the pipe itself: the read is whichever comes
  local real, real_blocking = cl.call_sync, cl.call_blocking
  local during, drawn, tick
  local function during_read(self, method, ...)
    if method ~= "open" then return nil end
    cl.call_sync, cl.call_blocking = real, real_blocking
    drawn, tick = Render._render_n, vim.api.nvim_buf_get_changedtick(o.buf)
    J._handle_cell_event({ session_id = nb.session_id, cell_id = "c2",
      event = { kind = "stream", name = "stdout", text = "printed during the read\n" } }, cl)
    -- the output sync's timer and any refresh run in here
    H.wait(400)
    during = { draws = Render._render_n - drawn, ticks = vim.api.nvim_buf_get_changedtick(o.buf) - tick,
      lines = table.concat(buf_lines(o), "") }
    return "refused by this check"
  end
  cl.call_sync = function(self, method, ...)
    if method ~= "open" then return real(self, method, ...) end
    return during_read(self, method, ...)
  end
  cl.call_blocking = function(self, method, ...)
    if method ~= "open" then return real_blocking(self, method, ...) end
    return during_read(self, method, ...)
  end
  local n0 = #notes
  local ok, err = reread(o, n0)
  chk(name .. " the read was reached", during ~= nil)
  chk(name .. " nothing draws over the placeholder lines",
    during ~= nil and during.draws == 0 and during.ticks == 0 and during.lines == "", vim.inspect(during))
  chk(name .. " :e! raises no error", ok, tostring(err))
  chk(name .. " the notebook stays", NB.get(o.buf) == nb)
  chk(name .. " the event reached the model", out_text(nb:get_cell("c2")):find("printed during the read", 1, true) ~= nil,
    out_text(nb:get_cell("c2")))
  local text = table.concat(buf_lines(o), "\n")
  chk(name .. " the output is on the screen after the read", text:find("printed during the read", 1, true) ~= nil,
    #lines0 .. " lines before")
  chk(name .. " and the buffer says it changed", vim.bo[o.buf].modified)
  reset_world()
end)

case("G31 a read that timed out says nothing about the file", function()
  local name = "G31 timeout"
  reset_world()
  local o = open_nb("g31o")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local cl = J.client
  on_open(cl, function() return "timeout" end)
  local n0 = #notes
  local ok, err = reread(o, n0)
  chk(name .. " :e! raises no error", ok, tostring(err))
  chk(name .. " the notebook stays", NB.get(o.buf) == nb)
  set_source(nb, "c2", "y = 2  # after a timeout")
  ex("write")
  chk(name .. " :w saves", H.wait(3000, function()
    return (H.read(o.path) or ""):find("# after a timeout", 1, true) ~= nil
  end))
  reset_world()
end)

case("G31 an event in the turn of the answer", function()
  local name = "G31 late event"
  reset_world()
  local o = open_nb("g31a")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local cl = J.client
  on_open(cl, function(real, self, method, ...)
    local e, res, answered = real(self, method, ...)
    -- read from the pipe with the answer: the old notebook is still there
    J._handle_cell_event({ session_id = nb.session_id, cell_id = "c2",
      event = { kind = "stream", name = "stdout", text = "late\n" } }, cl)
    return e, res, answered
  end)
  vim.api.nvim_set_current_win(o.win)
  ex("edit!")
  H.wait(5000, function() return NB.get(o.buf) ~= nil and NB.get(o.buf) ~= nb end)
  need(name .. " the read replaced the notebook", NB.get(o.buf) ~= nb)
  H.wait(400)
  chk(name .. " the new notebook is not modified by the old one's event", not vim.bo[o.buf].modified)
  reset_world()
end)

case("G31 an output sync of the old notebook after the read", function()
  local name = "G31 stale"
  reset_world()
  local o = open_nb("g31s")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  -- an output only the old model has, its sync still queued at the read
  nb:apply_cell_event("c2", { kind = "stream", name = "stdout", text = "only in the old notebook\n" })
  J._queue_output_sync(o.buf, nb, "c2")
  vim.api.nvim_set_current_win(o.win)
  ex("edit!")
  H.wait(5000, function() return NB.get(o.buf) ~= nil and NB.get(o.buf) ~= nb end)
  need(name .. " the read replaced the notebook", NB.get(o.buf) ~= nb)
  H.wait(500)
  chk(name .. " it does not reach the new notebook's buffer",
    not table.concat(buf_lines(o), "\n"):find("only in the old notebook", 1, true))

  -- the same for an open that replaces a notebook closed with :bdelete: no read
  -- marked it, and its events go on arriving during the open's wait
  local Render = require("jupynvim.notebook.render")
  local nb2 = NB.get(o.buf)
  need(name .. " the new notebook's kernel starts", wait_kernel(nb2), tostring(nb2.kernel_error))
  vim.cmd("enew")
  vim.cmd("bdelete " .. o.buf)
  need(name .. " :bdelete keeps the notebook", NB.get(o.buf) == nb2 and not vim.api.nvim_buf_is_loaded(o.buf))
  nb2:apply_cell_event("c2", { kind = "stream", name = "stdout", text = "only in the closed notebook\n" })
  J._queue_output_sync(o.buf, nb2, "c2")
  local buf = J.open(o.path)
  need(name .. " the open replaced it", buf == o.buf and NB.get(o.buf) ~= nil and NB.get(o.buf) ~= nb2)
  H.wait(500)
  chk(name .. " nor the buffer of the notebook that replaced a closed one",
    not table.concat(buf_lines(o), "\n"):find("only in the closed notebook", 1, true))

  -- a refresh of the notebook it replaces, still on its way, takes no refresh
  -- of the new one with it
  local nb3 = NB.get(o.buf)
  nb2.reloading = true
  H.wait(300)
  local drawn = Render._render_n
  Render.refresh(nb2, -1)
  Render.refresh(nb3, vim.fn.bufwinid(o.buf))
  H.wait(1000, function() return Render._render_n ~= drawn end)
  chk(name .. " a refresh of the old notebook leaves the new one's", Render._render_n == drawn + 1,
    ("%d -> %d"):format(drawn, Render._render_n))
  reset_world()
end)

case("G31 an open that throws keeps the notebook", function()
  local name = "G31 throw"
  reset_world()
  local o = open_nb("g31t")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local lines0 = buf_lines(o)
  o.tools = tools_of(o)
  local open = J.open
  J.open = function() error("the open threw") end
  vim.api.nvim_set_current_win(o.win)
  local ok, err = ex("edit!")
  -- the error goes on to the event loop's handler, past this check
  H.wait(500)
  J.open = open
  kept(name, o, nb, lines0, ok, err)
  reset_world()
end)

case("G31 a buffer wiped while the read waits", function()
  local name = "G31 wipe"
  reset_world()
  local o = open_nb("g31w")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local cl, sid = J.client, nb.session_id
  local real_sync, real_call = cl.call_sync, cl.call
  local closed = 0
  cl.call = function(self, method, params, ...)
    if method == "close" and params.session_id == sid then closed = closed + 1 end
    return real_call(self, method, params, ...)
  end
  local wiped
  on_open(cl, function()
    wiped = pcall(vim.api.nvim_buf_delete, o.buf, { force = true })
    return "refused by this check"
  end)
  vim.api.nvim_set_current_win(o.win)
  local ok, err = ex("edit!")
  H.wait(500)
  cl.call = real_call
  chk(name .. " the wipe was made during the wait", wiped == true and ok, tostring(err))
  chk(name .. " the notebook is gone with its buffer", NB.get(o.buf) == nil)
  chk(name .. " its session is closed once", closed == 1, tostring(closed))
  reset_world()
end)

case("G31 the undo history of a saved notebook survives a read that failed", function()
  local name = "G31 undo"
  reset_world()
  local o = open_nb("g31u")
  local nb = o.nb
  need(name .. " the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local before = nb:get_cell("c2").source
  vim.api.nvim_set_current_win(o.win)
  set_source(nb, "c2", "y = 2  # saved edit")
  need(name .. " :w saves", (ex("write")))
  H.wait(3000, function() return not vim.bo[o.buf].modified end)
  need(name .. " the edit is saved", not vim.bo[o.buf].modified)
  J._crash_limit = 1
  strike()
  need(name .. " the notebook is blocked", H.wait(15000, function() return blocked(nb) end), notice_of(nb))
  H.wait(500)
  local n0 = #notes
  local ok, err = reread(o, n0)
  chk(name .. " :e! raises no error", ok, tostring(err))
  chk(name .. " the buffer is not modified: it is what was saved", not vim.bo[o.buf].modified)
  local ut = vim.api.nvim_buf_call(o.buf, vim.fn.undotree)
  chk(name .. " the history is read back", #ut.entries > 0)
  chk(name .. " the cell guard starts from it, not from the numbers of the rewrite",
    nb._seq_max == ut.seq_last and next(nb._rewrites) == nil, vim.inspect({ nb._seq_max, ut.seq_last, nb._rewrites }))
  vim.bo[o.buf].modifiable = true
  ex("undo")
  J._sync_model(nb)
  chk(name .. " u takes the saved edit back, and no blank lines", nb:get_cell("c2").source == before,
    tostring(nb:get_cell("c2").source))
  reset_world()
end)

-- the editor of the cases that follow has none of G31's tools
vim.lsp.enable("pyright", false)
vim.api.nvim_del_augroup_by_id(ts_group)
vim.cmd("syntax off")
vim.cmd("filetype off")

-- ── G32: the wipe of a detached notebook ────────────────────────────────────
-- Records every call made on a client from now on.
local function record_calls(client, log)
  local real = client.call
  client.call = function(self, method, params, cb)
    log[#log + 1] = { method = method, sid = type(params) == "table" and params.session_id or nil }
    return real(self, method, params, cb)
  end
end

case("G32 the wipe of a detached notebook reaches no backend", function()
  -- blocked on a live backend: the restore was refused, the backend runs on
  reset_world()
  local o = open_nb("g32a")
  local nb = o.nb
  need("G32 a: the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local old = nb.session_id
  local armed = counter.n + 1
  counter.intercept = function(client, n)
    if n ~= armed then return end
    local real = client.call
    client.call = function(self, method, params, cb)
      if method == "restore_session" then
        vim.schedule(function() cb("refused by this check") end)
        return
      end
      return real(self, method, params, cb)
    end
  end
  strike()
  need("G32 a: the notebook is blocked", H.wait(10000, function() return blocked(nb) end), notice_of(nb))
  counter.intercept = nil
  local live = J.client
  need("G32 a: its backend runs", live ~= nil and live.job ~= nil and live.blocked == nil)
  chk("G32 a: a blocked notebook has no live client, whichever runs", J._live_client(nb) == nil)
  local log = {}
  record_calls(live, log)
  vim.api.nvim_buf_delete(o.buf, { force = true })
  H.wait(300)
  local of_session = vim.tbl_filter(function(c) return c.sid ~= nil end, log)
  chk("G32 a: no call for a session reaches the backend", #of_session == 0 and old ~= nil, vim.inspect(log))
  chk("G32 a: the notebook is gone", NB.get(o.buf) == nil)

  -- its restore on its way
  reset_world()
  local p = open_nb("g32b")
  local pnb = p.nb
  need("G32 b: the kernel starts", wait_kernel(pnb), tostring(pnb.kernel_error))
  local psid = pnb.session_id
  armed = counter.n + 1
  local held, calls = false, {}
  counter.intercept = function(client, n)
    if n ~= armed then return end
    record_calls(client, calls)
    local real = client.call
    client.call = function(self, method, params, cb)
      if method == "restore_session" and not held then
        held = true
        vim.defer_fn(function() real(self, method, params, cb) end, 1000)
        return
      end
      return real(self, method, params, cb)
    end
  end
  strike()
  need("G32 b: the restore is on its way", H.wait(10000, function() return pnb._recover_client ~= nil and held end),
    notice_of(pnb))
  counter.intercept = nil
  vim.api.nvim_buf_delete(p.buf, { force = true })
  H.wait(1500)
  local closed_old = {}
  for _, c in ipairs(calls) do
    if c.sid == psid then closed_old[#closed_old + 1] = c.method end
  end
  chk("G32 b: no call for the dead session reaches a backend", #closed_old == 0, vim.inspect(calls))
  reset_world()
end)

-- ── G33: every action on a blocked notebook shows its line once, at WARN ───
-- The line of a notebook whose backend is not running is the editor's own
-- (text starting `jupynvim:`), shown as it is in the color of the notice, one
-- time, whatever the action asked: run, run all, add, delete, move, stop,
-- interrupt, restart and a cell type change. An error of the backend's own
-- keeps its prefix at ERROR (G7b's hint, `execute: ...`).
case("G33 every action on a blocked notebook shows its line once, at WARN", function()
  reset_world()
  J._crash_limit = 1
  local o = open_nb("g33")
  need("G33 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  strike()
  need("G33 the notebook is blocked", H.wait(8000, function() return blocked(o.nb) end), notice_of(o.nb))
  vim.api.nvim_set_current_win(o.win)
  local want = T("blocked_call")
  need("G33 the blocked line is known", want ~= "")
  local on_probe = function()
    vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
  end
  local actions = {
    { "run_cell", function() J.run_cell(o.buf) end },
    { "run_all", function() J.run_all(o.buf) end },
    { "add_cell", function() J.add_cell(o.buf, "below") end },
    { "delete_cell", function() J.delete_cell(o.buf) end },
    { "move_cell", function() J.move_cell(o.buf, 1) end },
    { "stop_kernel", function() J.stop_kernel(o.buf) end },
    { "interrupt_kernel", function() J.interrupt_kernel(o.buf) end },
    { "restart_kernel", function() J.restart_kernel(o.buf) end },
    { "start_kernel", function() J.start_kernel(o.buf) end },
    { "kernel_picker", function() J.kernel_picker(o.buf) end },
    -- last: it changes the cell's type in the editor's copy before the call
    { "set_cell_type", function() J.set_cell_type(o.buf, "markdown") end },
  }
  -- vim.ui.select is a recorder while the actions run, and put back through pcall
  local opened = false
  local orig_select = vim.ui.select
  vim.ui.select = function() opened = true end
  -- a line with no forms is never looked up in the forms: no fit is made
  local real_fit, fits = J._fit_forms, 0
  J._fit_forms = function(...) fits = fits + 1; return real_fit(...) end
  local pok, perr = pcall(function()
    for _, a in ipairs(actions) do
      on_probe()
      local n0 = #notes
      a[2]()
      H.wait(10000, function() return #level_since(n0, WARN) + #level_since(n0, ERROR) >= 1 end)
      H.wait(300)
      local warns, errs = level_since(n0, WARN), level_since(n0, ERROR)
      chk("G33 " .. a[1] .. ": one WARN, the blocked line as it is, and no ERROR",
        #warns == 1 and warns[1] == want and #errs == 0,
        ("WARN: %s | ERROR: %s"):format(table.concat(warns, " | "), table.concat(errs, " | ")))
    end
  end)
  vim.ui.select = orig_select
  J._fit_forms = real_fit
  chk("G33 every action ran", pok, tostring(perr))
  chk("G33 no picker opens", not opened)
  chk("G33 the actions made no fit of forms", fits == 0, tostring(fits))
  reset_world()
end)

-- ── G33b: every action at an ordinary width stays on one row ───────────────
-- A line longer than the message area raised a hit-enter prompt on every
-- action. What is shown is the most of the line that fits (J._fit_line): the
-- whole line, else the state with the command that brings the backend back.
-- A line that was cut is in the Lua log whole. A local notebook at 80 columns
-- has room for the whole line; at 70, and a remote one at 100, the short one.
case("G33b every action at an ordinary width stays on one row", function()
  local local_whole = "jupynvim: the backend is not running; :JupynvimRecover restarts it"
  local local_short = "jupynvim: the backend is not running; :JupynvimRecover"
  local remote_short = "jupynvim: the fake backend is not running; :JupynvimRecover"
  local remote_whole = "jupynvim: the fake backend is not running; :JupynvimConnect fake if the connection is gone, " ..
    "then :JupynvimRecover"
  local slurm_whole = "jupynvim: the fake backend is not running; :JupynvimUseJob fake <new jobid> if its job ended, " ..
    ":JupynvimConnect fake if the connection is gone, then :JupynvimRecover"
  local rounds = {
    { name = "local at 80 columns", cols = 80, shown = local_whole, whole = local_whole },
    { name = "local at 70 columns", cols = 70, shown = local_short, whole = local_whole },
    { name = "remote at 100 columns", cols = 100, alias = true, shown = remote_short, whole = remote_whole },
    { name = "Slurm at 100 columns", cols = 100, alias = true, slurm = true, shown = remote_short, whole = slurm_whole },
  }
  for _, r in ipairs(rounds) do
    reset_world()
    J._crash_limit = 1
    local cache0 = J._slurm_cache
    local pok, perr = pcall(function()
      local o = r.alias and open_fake("g33b") or open_nb("g33b")
      need("G33b " .. r.name .. ": the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
      if r.slurm then J._slurm_cache = { fake = "srun --jobid=1" } end
      if r.alias then strike_client(J.clients.fake) else strike() end
      need("G33b " .. r.name .. ": the notebook is blocked", H.wait(8000, function() return blocked(o.nb) end),
        notice_of(o.nb))
      vim.api.nvim_set_current_win(o.win)
      vim.o.columns = r.cols
      local on_probe = function()
        vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
      end
      local actions = {
        { "run_cell", function() J.run_cell(o.buf) end },
        { "interrupt_kernel", function() J.interrupt_kernel(o.buf) end },
        { "start_kernel", function() J.start_kernel(o.buf) end },
      }
      for _, a in ipairs(actions) do
        on_probe()
        local n0, l0 = #notes, size_of(LUALOG)
        a[2]()
        local warns = warns_settled(n0)
        local errs = level_since(n0, ERROR)
        chk(("G33b %s, %s: one WARN, %s, and no ERROR"):format(r.name, a[1],
          r.shown == r.whole and "the whole line" or "the short line"),
          #warns == 1 and warns[1] == r.shown and #errs == 0,
          ("WARN: %s | ERROR: %s"):format(table.concat(warns, " | "), table.concat(errs, " | ")))
        -- logged whole, so the user can read what a short line left out
        chk(("G33b %s, %s: the Lua log gained the whole line"):format(r.name, a[1]),
          count_lines(log_from(l0), r.whole) >= 1, log_from(l0))
      end
    end)
    J._slurm_cache = cache0
    chk("G33b " .. r.name .. ": every action ran", pok, tostring(perr))
    reset_world()
  end
end)

-- The text with the inside of every string literal and every comment blanked
-- (newlines kept, so a line number stays where it was): a parenthesis in one
-- neither ends nor extends a call.
local function code_only(text)
  local out, i, n = {}, 1, #text
  local function blank(t) return (t:gsub("[^\n]", " ")) end
  -- the end of the long bracket that opens at `at` ([[, [=[, ...), or nil
  local function long_end(at)
    local eq = text:match("^%[(=*)%[", at)
    if not eq then return nil end
    local _, close = text:find("]" .. eq .. "]", at + #eq + 2, true)
    return close or n, #eq + 2
  end
  while i <= n do
    local s = text:find("[\"'%-%[]", i)
    if not s then
      out[#out + 1] = text:sub(i)
      break
    end
    out[#out + 1] = text:sub(i, s - 1)
    local c = text:sub(s, s)
    if c == "-" and text:sub(s + 1, s + 1) == "-" then
      -- a comment: long, or to the end of its line
      local e = long_end(s + 2) or ((text:find("\n", s, true) or n + 1) - 1)
      out[#out + 1] = blank(text:sub(s, e))
      i = e + 1
    elseif c == "[" and long_end(s) then
      local e, open = long_end(s)
      out[#out + 1] = text:sub(s, s + open - 1) .. blank(text:sub(s + open, e - open)) .. text:sub(e - open + 1, e)
      i = e + 1
    elseif c == '"' or c == "'" then
      local j = s + 1
      while j <= n do
        local d = text:sub(j, j)
        if d == "\\" then j = j + 2
        elseif d == c or d == "\n" then break
        else j = j + 1 end
      end
      j = math.min(j, n)
      out[#out + 1] = c .. blank(text:sub(s + 1, j - 1)) .. text:sub(j, j)
      i = j + 1
    else
      out[#out + 1] = c
      i = s + 1
    end
  end
  return table.concat(out)
end

-- The lines of every vim.notify call in `text` that quotes a call's error by
-- hand: the whole call, however many lines it takes, read past what its
-- strings and comments hold.
local function quoted_errors(text)
  local lines = {}
  for at, call in code_only(text):gmatch("vim%.notify()(%b())") do
    local whole = text:sub(at, at + #call - 1)
    if whole:find("failed", 1, true) and whole:find("tostring(err)", 1, true) then
      local _, newlines = text:sub(1, at):gsub("\n", "")
      lines[#lines + 1] = newlines + 1
    end
  end
  return lines
end

-- ── G33c: what else meets a blocked alias ─────────────────────────────────
-- The stub of an alias answers everything with the blocked line, and an open or
-- a tool of the alias passes that on. A line of the editor's own is no failure
-- of the action: it comes with no prefix, at WARN, fitted, as G33's actions show
-- it. A remote file's write is the one action that fails with it (the buffer
-- stays modified): the same line, at ERROR, as every failed write's (H0747). A
-- window of 100 columns is ordinary, and the whole line wraps there.
case("G33c what else meets a blocked alias stays on one row", function()
  local short = "jupynvim: the fake backend is not running; :JupynvimRecover"
  local rounds = {
    { name = "remote", whole = "jupynvim: the fake backend is not running; :JupynvimConnect fake if the connection " ..
      "is gone, then :JupynvimRecover" },
    { name = "Slurm", slurm = true, whole = "jupynvim: the fake backend is not running; :JupynvimUseJob fake " ..
      "<new jobid> if its job ended, :JupynvimConnect fake if the connection is gone, then :JupynvimRecover" },
  }
  for _, r in ipairs(rounds) do
    reset_world()
    J._crash_limit = 1
    local cache0 = J._slurm_cache
    local pok, perr = pcall(function()
      local o = open_fake("g33c")
      need("G33c " .. r.name .. ": the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
      -- a remote file open when the alias goes (no extension: no language server)
      local remote_file = dir .. "/g33c-file-" .. r.name
      vim.fn.writefile({ "text" }, remote_file)
      ex("edit jupynvim://fake" .. remote_file)
      local file_buf = vim.api.nvim_get_current_buf()
      need("G33c " .. r.name .. ": the remote file is read", vim.b[file_buf].jupynvim_remote_path ~= nil)
      vim.api.nvim_set_current_buf(o.buf)
      if r.slurm then J._slurm_cache = { fake = "srun --jobid=1" } end
      strike_client(J.clients.fake)
      need("G33c " .. r.name .. ": the notebook is blocked", H.wait(8000, function() return blocked(o.nb) end),
        notice_of(o.nb))
      vim.api.nvim_set_current_win(o.win)
      vim.o.columns = 100
      local other = dir .. "/g33c-other.ipynb"
      H.fixture(other)
      local pick = require("jupynvim.remote.pick")
      local actions = {
        { ":e!", function() ex("edit!") end },
        { "an open on the alias", function() J.open(other, { alias = "fake" }) end },
        { ":JupynvimGrep", function() ex("JupynvimGrep fake pattern " .. dir) end },
        { "the file picker", function() pick.files("fake", dir) end },
        { "the search picker", function() pick.grep("fake", dir, "pattern") end },
        { "a remote file read", function() ex("edit jupynvim://fake" .. remote_file .. "-new") end },
        { "a remote file written", function()
          vim.api.nvim_set_current_buf(file_buf)
          ex("write")
        end, ERROR },
        -- no blocked alias is a shell that is missing
        { "a terminal", function() require("jupynvim.remote.term").open("fake", { cmd = "zsh" }) end },
      }
      for _, a in ipairs(actions) do
        local n0, l0 = #notes, size_of(LUALOG)
        a[2]()
        if a[3] == ERROR then
          local errs = errors_settled(n0)
          local warns = level_since(n0, WARN)
          chk(("G33c %s, %s: one ERROR, the short line, and no WARN"):format(r.name, a[1]),
            #errs == 1 and errs[1] == short and #warns == 0,
            ("WARN: %s | ERROR: %s"):format(table.concat(warns, " | "), table.concat(errs, " | ")))
        else
          local warns = warns_settled(n0)
          local errs = level_since(n0, ERROR)
          chk(("G33c %s, %s: one WARN, the short line, and no ERROR"):format(r.name, a[1]),
            #warns == 1 and warns[1] == short and #errs == 0,
            ("WARN: %s | ERROR: %s"):format(table.concat(warns, " | "), table.concat(errs, " | ")))
        end
        chk(("G33c %s, %s: the Lua log gained the whole line"):format(r.name, a[1]),
          count_lines(log_from(l0), r.whole) >= 1, log_from(l0))
      end
    end)
    J._slurm_cache = cache0
    chk("G33c " .. r.name .. ": every action ran", pok, tostring(perr))
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      local n = vim.api.nvim_buf_get_name(b)
      if n:find("^term://fake") or n:find("^jupynvim://fake") then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
    end
    reset_world()
  end
  -- what the backend refuses stays an error behind the action's name
  local n0, msgs = #notes, {}
  J._call_failed(nil, "search", "no such directory", nil)
  for _, m in ipairs(level_since(n0, ERROR)) do msgs[#msgs + 1] = m end
  chk("G33c a refusal keeps its prefix, at ERROR", #msgs == 1 and msgs[1] == "jupynvim: search failed: no such directory",
    table.concat(msgs, " | "))
  -- every caller the cases above cannot reach by a command (the explorer's
  -- keys, a language server's start) goes through the same helper
  local bad = {}
  for _, f in ipairs({ "init.lua", "backend/commands.lua", "remote/explorer.lua", "remote/explorer_picker.lua",
    "remote/pick.lua", "remote/term.lua", "remote/lsp.lua" }) do
    local text = table.concat(vim.fn.readfile("lua/jupynvim/" .. f), "\n")
    -- the blanking reads the file as Lua does, or the calls it finds are wrong
    local ok, err = load(code_only(text), "=" .. f)
    if not ok then bad[#bad + 1] = f .. " (" .. tostring(err) .. ")" end
    for _, line in ipairs(quoted_errors(text)) do bad[#bad + 1] = f .. ":" .. line end
  end
  chk("G33c no caller quotes a call's error by hand", #bad == 0, table.concat(bad, " "))
  -- a parenthesis in a string or a comment neither ends a call nor runs it on
  local probe = table.concat({
    'vim.notify("open (" .. name)',
    'if err then log("x failed: " .. tostring(err)) end',
    'vim.notify("x failed :) " .. tostring(err), vim.log.levels.ERROR)',
    '-- vim.notify("y failed: " .. tostring(err))',
    'vim.notify([[z (]] .. tostring(err)) --[[ failed ) ]]',
  }, "\n")
  chk("G33c the lint reads each call to its own closing parenthesis", vim.deep_equal(quoted_errors(probe), { 3 }),
    vim.inspect(quoted_errors(probe)))
end)

-- ── G33d: every caller of M._call_failed says its line ────────────────────
-- M._call_failed(alias, what, err, cl, opts) is the one place a failed call to
-- a backend is said. The notebook's own commands (run, the run chain, insert,
-- delete, move, a cell's content and type, the kernel's start, stop, interrupt,
-- restart and list) keep the line and the level they have always had when the
-- backend refuses (an error that is no line of the editor's own), by the real
-- command with a client that refuses that call: the call, the line, the level,
-- and that it is said once. A remote notebook's refusal reaches it with the
-- alias and the client it asked: the same command says a notice of the
-- connect kind when that backend never answered.
case("G33d every notebook command says a refusal once, by the one M._call_failed", function()
  reset_world()
  local ERR = "boom: no such session"
  local real_client = J._nb_client
  local o = open_nb("g33d")
  need("G33d the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  vim.api.nvim_set_current_win(o.win)
  local failing, asked = {}, {}
  local real = J._nb_client(o.nb)
  local function ask(_, method, params, cb)
    asked[#asked + 1] = method
    if failing[method] then return cb(ERR, nil) end
    return real:call(method, params, cb)
  end
  local stub = setmetatable({
    heard = true,
    call = ask,
    call_now = ask,
    call_checked = ask,
  }, { __index = function(_, k)
    local v = real[k]
    if type(v) == "function" then return function(_, ...) return v(real, ...) end end
    return v
  end })
  local function on_probe()
    vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
  end
  local rows = {
    { "run_cell, the source it sends first", "update_cell_source", ERROR, "update_cell_source: " .. ERR,
      function() on_probe(); J.run_cell(o.buf) end },
    { "run_cell, the execute", "execute", ERROR, "execute: " .. ERR, function() on_probe(); J.run_cell(o.buf) end },
    { "run_all, the source it sends first", "update_cell_source", ERROR, "update_cell_source: " .. ERR,
      function() J.run_all(o.buf) end },
    { "add_cell", "insert_cell", ERROR, "insert: " .. ERR, function() on_probe(); J.add_cell(o.buf, "below") end },
    { "set_cell_content, the source", "update_cell_source", WARN,
      "update_cell_source backend sync failed: " .. ERR,
      function() J.set_cell_content(o.buf, idx_of(o.nb, "probe"), { "x = 1" }, "code") end },
    { "set_cell_content, the type", "set_cell_type", WARN, "set_cell_type backend sync failed: " .. ERR,
      function() J.set_cell_content(o.buf, idx_of(o.nb, "probe"), { "x = 1" }, "markdown") end },
    { "set_cell_type", "set_cell_type", WARN, "set_cell_type backend sync failed: " .. ERR,
      function() on_probe(); J.set_cell_type(o.buf, "code") end },
    { "move_cell", "move_cell", ERROR, "move: " .. ERR, function() on_probe(); J.move_cell(o.buf, 1) end },
    { "delete_cell", "delete_cell", ERROR, "delete: " .. ERR, function() on_probe(); J.delete_cell(o.buf) end },
    { "stop_kernel", "stop_kernel", ERROR, "stop: " .. ERR, function() J.stop_kernel(o.buf) end },
    { "start_kernel", "start_kernel", ERROR, "start_kernel: " .. ERR, function()
      o.nb.kernel_started, o.nb.kernel_starting = false, nil
      J.start_kernel(o.buf)
    end },
    { "interrupt_kernel", "interrupt_kernel", ERROR, "interrupt: " .. ERR, function() J.interrupt_kernel(o.buf) end },
    { "restart_kernel", "restart_kernel", ERROR, "restart: " .. ERR, function() J.restart_kernel(o.buf) end },
    { "clear_outputs", "clear_outputs", WARN, "jupynvim: clear_outputs: " .. ERR, function() J.clear_outputs(o.buf) end },
    { "clear_cell_output", "clear_cell_output", WARN, "jupynvim: clear_cell_output: " .. ERR,
      function() on_probe(); J.clear_cell_output(o.buf) end },
    { "kernel_picker", "list_kernels", ERROR, "list_kernels: " .. ERR, function() J.kernel_picker(o.buf) end },
  }
  local ok, err = pcall(function()
    J._nb_client = function() return stub end
    for _, r in ipairs(rows) do
      local name, method, level, want, run = r[1], r[2], r[3], r[4], r[5]
      failing, asked = { [method] = true }, {}
      local n0 = #notes
      local pok, perr = pcall(run)
      H.wait(5000, function() return #level_since(n0, level) >= 1 end)
      H.wait(200)
      local got = level_since(n0, level)
      chk(("G33d %s: it ran and asked the backend for %s"):format(name, method),
        pok and vim.tbl_contains(asked, method), tostring(perr) .. " | asked: " .. table.concat(asked, " "))
      chk(("G33d %s: one line, the one it has always had, at %s"):format(name, level == ERROR and "ERROR" or "WARN"),
        #got == 1 and got[1] == want, table.concat(got, " | "))
    end
  end)
  J._nb_client = real_client
  chk("G33d every command ran", ok, tostring(err))
  -- a remote notebook: the alias and the client reach the one function. A backend that never answered
  -- has its failure said as a notice of the connect kind (a short form where the line does not fit);
  -- one that did answer says the whole line
  reset_world()
  local ra = open_fake("g33d-remote")
  need("G33d the remote kernel starts", wait_kernel(ra.nb), tostring(ra.nb.kernel_error))
  vim.api.nvim_set_current_win(ra.win)
  local rreal = J._nb_client(ra.nb)
  local asked_r = {}
  local function remote_stub(heard)
    return setmetatable({
      heard = heard,
      call = function(_, method, params, cb)
        asked_r[#asked_r + 1] = method
        if method == "set_cell_type" then return cb(ERR, nil) end
        return rreal:call(method, params, cb)
      end,
    }, { __index = function(_, k)
      local v = rreal[k]
      if type(v) == "function" then return function(_, ...) return v(rreal, ...) end end
      return v
    end })
  end
  local rok, rerr = pcall(function()
    for _, r in ipairs({ { "that never answered", false, "set_cell_type backend sync failed: " .. ERR, "markdown" },
                         { "that answered", true, "set_cell_type backend sync failed: " .. ERR, "code" } }) do
      J._nb_client = function() return remote_stub(r[2]) end
      vim.api.nvim_win_set_cursor(0, { CM.ranges(ra.buf)[idx_of(ra.nb, "probe")].start + 1, 0 })
      local n0 = #notes
      J.set_cell_type(ra.buf, r[4])
      H.wait(5000, function() return #level_since(n0, WARN) >= 1 end)
      H.wait(200)
      local got = level_since(n0, WARN)
      chk(("G33d a remote notebook, a backend %s: one WARN, the whole line at 200 columns"):format(r[1]),
        #got == 1 and got[1] == r[3], table.concat(got, " | ") .. " | asked: " .. table.concat(asked_r, " ")
          .. " | all: " .. all_since(n0))
    end
  end)
  J._nb_client = real_client
  chk("G33d the remote rows ran", rok, tostring(rerr))
end)

-- ── G33d2: the remote language server's two calls ─────────────────────────
-- The relay's probe of the server on the remote (`run`) and its start
-- (`lsp_start`) say a refusal through the one M._call_failed too, with the
-- alias and the client they asked: the probe's line at WARN, the start's at
-- ERROR, each once, and a backend that never answered says it as a held
-- notice (`vim.notify` at WARN, or the notice's ERROR on the message row).
case("G33d2 the remote language server's probe and start say their refusals once", function()
  reset_world()
  local Lsp = require("jupynvim.remote.lsp")
  local ERR = "boom: no such method"
  local mode
  local asked = {}
  local stubc = {
    heard = true, dead = false, job = 1,
    on = function() end,
    call = function(_, method, params, cb)
      asked[#asked + 1] = method
      if method == "run" and mode == "probe" then return cb(ERR, nil) end
      if method == "run" then return cb(nil, { code = 0, stdout = "/opt/bin/jnvls\n", stderr = "" }) end
      if method == "lsp_start" then return cb(ERR, nil) end
      return cb(nil, { code = 0, stdout = "/\n", stderr = "", entries = {} })
    end,
  }
  J.config.remote = J.config.remote or {}
  J.config.remote.fake = { host = "fake-host", transport_cmd = { CORE },
    lsp = { python = { name = "jnvls", cmd = { "jnvls" } } } }
  local real_cf = J.client_for
  local ok, err = pcall(function()
    vim.o.columns = 200
    J.client_for = function() return stubc end
    for _, r in ipairs({
      { "the probe", "probe", WARN, "jupynvim: LSP probe failed on fake: " .. ERR, "run", "jnvls_probe" },
      { "the start", "start", ERROR, "jupynvim: lsp_start jnvls_start failed: " .. ERR, "lsp_start", "jnvls_start" },
    }) do
      -- a server of its own for each row: the probe's answer is kept per alias and binary
      J.config.remote.fake.lsp.python = { name = r[6], cmd = { r[6] } }
      mode, asked = r[2], {}
      local buf = vim.api.nvim_create_buf(false, true)
      local n0 = #notes
      Lsp.attach(buf, "fake", "/home/u/a.py", "python")
      H.wait(5000, function() return #level_since(n0, r[3]) >= 1 end)
      H.wait(200)
      local got = level_since(n0, r[3])
      chk(("G33d2 %s: it asked the backend for %s"):format(r[1], r[5]), vim.tbl_contains(asked, r[5]),
        table.concat(asked, " "))
      chk(("G33d2 %s: one line, the one it has always had, at %s"):format(r[1], r[3] == ERROR and "ERROR" or "WARN"),
        #got == 1 and got[1] == r[4], table.concat(got, " | ") .. " | all: " .. all_since(n0)
          .. " | asked: " .. table.concat(asked, " "))
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end)
  J.client_for = real_cf
  J.config.remote.fake = nil
  chk("G33d2 the rows ran", ok, tostring(err))
  reset_world()
end)

-- ── G33e: an exit a notice has said is said once ──────────────────────────
-- A remote backend that exits at once (127: nothing at core_path), after this
-- session's deploy gave a WARN, has that notice shown again, with no backend
-- started (connect.lua on_exit), and passes the line it said on as `spoken`.
-- The exit says nothing of its own then: the notebooks it strands are blocked
-- with the notice's words on their winbars, the alias's calls fail with them,
-- and nothing more is notified. The same exit with no notice said is notified
-- (the contrast). A backend that never answered is a client of its own here,
-- as the exit of the respawn that did not start gives it.
case("G33e a backend that cannot start after a notice: the notebooks take its line and nothing is notified", function()
  local spoken = "fake: v0 backend refused: bad signature; no backend started"
  local function dead_client()
    return { dead = true, heard = false, pid = 0, pending = {}, set_successor = function() end,
      drop_held = function() end, stop = function() end }
  end
  for _, said in ipairs({ false, true }) do
    reset_world()
    local o = open_fake("g33e")
    need("G33e the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    local live = J.clients.fake
    local dead = dead_client()
    o.nb.client = dead
    local n0 = #notes
    local disp = J._backend_exited(dead, "fake", 127, nil, {}, { o.nb }, said and spoken or nil)
    H.wait(300)
    local warns = level_since(n0, WARN)
    local what = said and "after a notice" or "with no notice said"
    chk(("G33e %s: the notebook is blocked, with its calls told the way back"):format(what),
      blocked(o.nb) and J._blocked.fake == true and type(disp) == "table", notice_of(o.nb))
    if said then
      chk("G33e after a notice: the winbar says the restart could not start, with the notice's words as the reason",
        notice_of(o.nb):find("could not be restarted", 1, true) ~= nil and notice_of(o.nb):find(spoken, 1, true) ~= nil,
        notice_of(o.nb))
      chk("G33e after a notice: nothing is notified", #warns == 0 and #level_since(n0, ERROR) == 0,
        table.concat(warns, " | "))
    else
      chk("G33e with no notice said: the one WARN is the restart's line, with the exit's reason",
        #warns == 1 and warns[1]:find("could not be restarted", 1, true) ~= nil and warns[1]:find("code=127", 1, true) ~= nil,
        table.concat(warns, " | "))
    end
    if live and live.pid then pcall(function() live:stop() end) end
    reset_world()
  end
end)

-- ── G34: a start on a blocked notebook is no start that failed ─────────────
-- Nothing was tried, so the blocked line is not kept as the start error: a run
-- after the recovery would quote it, with the backend running again. A start
-- the backend refused is one, and a later run says why.
case("G34 a start on a blocked notebook leaves no start error", function()
  reset_world()
  J._crash_limit = 1
  local o = open_nb("g34")
  need("G34 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  J.stop_kernel(o.buf)
  H.wait(5000, function() return o.nb.kernel_started == false end)
  H.wait(300)
  strike()
  need("G34 the notebook is blocked", H.wait(8000, function() return blocked(o.nb) end), notice_of(o.nb))
  vim.api.nvim_set_current_win(o.win)
  J.start_kernel(o.buf)
  chk("G34 the start is answered", H.wait(10000, function() return o.nb.kernel_starting == nil end))
  chk("G34 the blocked line is not kept as a start error", o.nb.kernel_error == nil, tostring(o.nb.kernel_error))
  J._crash_limit = 3
  ex("JupynvimRecover")
  need("G34 :JupynvimRecover restores the notebook", H.wait(20000, function() return o.nb.detached == nil end),
    notice_of(o.nb))
  H.wait(500)
  chk("G34 the notebook has no kernel", o.nb.kernel_started == false, tostring(o.nb.kernel_started))
  local function on_probe()
    vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
  end
  on_probe()
  local n0 = #notes
  J.run_cell(o.buf)
  H.wait(10000, function() return #level_since(n0, ERROR) >= 1 end)
  H.wait(300)
  local errs = level_since(n0, ERROR)
  chk("G34 a run says the kernel is not started and quotes no blocked line",
    #errs == 1 and errs[1] == "execute: kernel not started" and #level_since(n0, WARN) == 0,
    table.concat(errs, " | ") .. " / " .. bad_since(n0))
  -- a start the backend refused
  local refused = "kernelspec not found: nope"
  local n1 = #notes
  local refuses = { call = function(_, _, _, cb) cb(refused, nil) end }
  refuses.call_checked = refuses.call
  J.start_kernel(o.buf, nil, { client = refuses })
  chk("G34 a start the backend refused is kept", o.nb.kernel_error == refused, tostring(o.nb.kernel_error))
  chk("G34 and shown behind the action at ERROR", bad_since(n1) == "start_kernel: " .. refused, bad_since(n1))
  on_probe()
  local n2 = #notes
  J.run_cell(o.buf)
  H.wait(10000, function() return #level_since(n2, ERROR) >= 1 end)
  H.wait(300)
  errs = level_since(n2, ERROR)
  chk("G34 a later run quotes it", #errs == 1 and
    errs[1] == "execute: kernel not started\n  last start_kernel error: " .. refused, table.concat(errs, " | "))
  reset_world()
end)


-- ── G35: a line of the editor's own fits the message area ──────────────────
-- J._fit_line(msg, room) picks the most of the line that `room` cells show with
-- no hit-enter prompt: the whole line; else what it says before its first
-- semicolon (the state) with `; :JupynvimRecover` when the line names that
-- command; else the state; else the start of the line, cut between characters
-- at no more bytes than cells. The room defaults to the message area's.
local function valid_utf8(s)
  local i, n = 1, #s
  while i <= n do
    local b = s:byte(i)
    local len = b < 0x80 and 1 or (b >= 0xC2 and b <= 0xDF) and 2 or (b >= 0xE0 and b <= 0xEF) and 3
      or (b >= 0xF0 and b <= 0xF4) and 4 or 0
    if len == 0 or i + len - 1 > n then return false end
    for k = 1, len - 1 do
      local c = s:byte(i + k)
      if c < 0x80 or c > 0xBF then return false end
    end
    i = i + len
  end
  return true
end

case("G35 a line of the editor's own fits the message area", function()
  reset_world()
  local fit = J._fit_line
  need("G35 J._fit_line exists", type(fit) == "function")
  local function width(s) return vim.api.nvim_strwidth(s) end
  local local_whole = "jupynvim: the backend is not running; :JupynvimRecover restarts it"
  local local_short = "jupynvim: the backend is not running; :JupynvimRecover"
  local local_state = "jupynvim: the backend is not running"
  chk("G35 the local line is the one this test spells", T("blocked_call") == local_whole, T("blocked_call"))
  -- the exact room of each form, and one cell less
  local function steps(label, whole, short, state)
    chk(("G35 %s: the whole line at %d cells"):format(label, width(whole)), fit(whole, width(whole)) == whole,
      fit(whole, width(whole)))
    if short then
      chk(("G35 %s: one cell less is the short line (%d cells)"):format(label, width(short)),
        fit(whole, width(whole) - 1) == short, fit(whole, width(whole) - 1))
      chk(("G35 %s: the short line at its own width"):format(label), fit(whole, width(short)) == short,
        fit(whole, width(short)))
    end
    local below = short or whole
    chk(("G35 %s: one cell less than that is the state (%d cells)"):format(label, width(state)),
      fit(whole, width(below) - 1) == state, fit(whole, width(below) - 1))
    chk(("G35 %s: the state at its own width"):format(label), fit(whole, width(state)) == state,
      fit(whole, width(state)))
    local cut = fit(whole, width(state) - 1)
    chk(("G35 %s: one cell less than the state is the line cut to %d cells, \"...\" at its end"):format(label, width(state) - 1),
      cut == whole:sub(1, width(state) - 4) .. "...", cut)
  end
  steps("the local line", local_whole, local_short, local_state)
  chk("G35 the local line at 65 and 54 cells is the short one",
    fit(local_whole, 65) == local_short and fit(local_whole, 54) == local_short)
  chk("G35 the local line at 53 and 36 cells is the state",
    fit(local_whole, 53) == local_state and fit(local_whole, 36) == local_state)
  chk("G35 the local line at 35 cells is its first 32 with \"...\"", fit(local_whole, 35) == local_whole:sub(1, 32) .. "...",
    fit(local_whole, 35))
  -- a room of three cells or fewer has no room for the mark
  chk("G35 rooms of 3, 2 and 1 cells are the line's start, with no mark",
    fit(local_whole, 3) == "jup" and fit(local_whole, 2) == "ju" and fit(local_whole, 1) == "j",
    fit(local_whole, 3) .. " / " .. fit(local_whole, 2) .. " / " .. fit(local_whole, 1))
  local remote_whole = T("blocked_call_remote", "psc", "psc")
  local slurm_whole = T("blocked_call_slurm", "psc", "psc", "psc")
  local remote_short = "jupynvim: the psc backend is not running; :JupynvimRecover"
  local remote_state = "jupynvim: the psc backend is not running"
  chk("G35 the remote line is the one this test spells", remote_whole == "jupynvim: the psc backend is not running; " ..
    ":JupynvimConnect psc if the connection is gone, then :JupynvimRecover", remote_whole)
  chk("G35 the Slurm line is the one this test spells", slurm_whole == "jupynvim: the psc backend is not running; " ..
    ":JupynvimUseJob psc <new jobid> if its job ended, :JupynvimConnect psc if the connection is gone, then " ..
    ":JupynvimRecover", slurm_whole)
  steps("the remote line", remote_whole, remote_short, remote_state)
  steps("the Slurm line", slurm_whole, remote_short, remote_state)
  chk("G35 the remote and Slurm lines at 88 cells are the short one",
    fit(remote_whole, 88) == remote_short and fit(slurm_whole, 88) == remote_short)
  chk("G35 the remote and Slurm lines at 41 cells are the state",
    fit(remote_whole, 41) == remote_state and fit(slurm_whole, 41) == remote_state)
  -- a line that does not name :JupynvimRecover gets no such step
  local lost = T("kernel_lost", "SIGKILL")
  local lost_state = "jupynvim: the backend exited (SIGKILL) before the kernel answered"
  chk("G35 the kernel_lost line is the one this test spells",
    lost == lost_state .. "; the kernel is restarting", lost)
  chk("G35 the kernel_lost line at 68 cells is the state, with no :JupynvimRecover added",
    fit(lost, 68) == lost_state, fit(lost, 68))
  -- the state with that command would fit from 84 cells: room for it, and
  -- still no such step
  chk("G35 the kernel_lost line at 85 and 90 cells is the state too, where the command would fit",
    width(lost_state .. "; :JupynvimRecover") <= 85 and width(lost) > 90 and
    fit(lost, 85) == lost_state and fit(lost, 90) == lost_state, fit(lost, 85) .. " / " .. fit(lost, 90))
  chk("G35 the kernel_lost line at its own width is whole", fit(lost, width(lost)) == lost)
  -- a disconnected notebook's short line names the one command that says what
  -- is missing; the whole line, with :JupynvimConnect first, is in the log
  local gone_line = T("disconnected", "psc", "psc")
  chk("G35 the disconnected line at 68 cells keeps :JupynvimRecover",
    width(gone_line) > 68 and fit(gone_line, 68) == "jupynvim: disconnected from psc; :JupynvimRecover", fit(gone_line, 68))
  chk("G35 a line with no semicolon is cut, not changed, and the cut shows", fit("jupynvim: no semicolon at all here", 12) ==
    "jupynvim:...", fit("jupynvim: no semicolon at all here", 12))
  -- the cut is made by cells: a byte that is not UTF-8 shows as <xx>, four
  -- cells, and a control character as ^X, two (a reason from a login with
  -- a Latin-1 locale has such bytes)
  local latin = "jupynvim: Verbindung zur Gegenstelle getrennt (\xe9chec \xe0 l'\xe9tape \1 \xe9\xe9\xe9\xe9\xe9\xe9\xe9\xe9\xe9)"
  local wide = {}
  for room = 4, 130 do
    local got = fit(latin, room)
    if width(got) > room or (width(latin) > room and got:sub(-3) ~= "...") then
      wide[#wide + 1] = ("room %d: width %d %q"):format(room, width(got), got)
    end
  end
  chk("G35 a line with bytes that are not UTF-8 is cut by the cells it shows in, rooms 4 to 130",
    #wide == 0, table.concat(wide, " | "):sub(1, 400))
  -- a name with wide characters: never wider than the room, never a cut character
  local alias = "\u{5317}\u{4EAC}\u{96C6}\u{7FA4}"
  local lines = {
    T("blocked_call"),
    T("blocked_call_remote", alias, alias),
    T("blocked_call_slurm", alias, alias, alias),
    T("kernel_lost", "SIGKILL"),
    T("kernel_lost", alias),
  }
  local bad = {}
  for li, line in ipairs(lines) do
    for room = 8, 130 do
      local got = fit(line, room)
      if width(got) > room or not valid_utf8(got) or got == "" then
        bad[#bad + 1] = ("line %d room %d: width %d, valid %s"):format(li, room, width(got), tostring(valid_utf8(got)))
      end
    end
  end
  chk("G35 no line is wider than its room or cut inside a character, rooms 8 to 130 with wide characters",
    #bad == 0, table.concat(bad, " | "):sub(1, 400))
  -- the default room is the message area's
  local cols0, ch0 = vim.o.columns, vim.o.cmdheight
  local pok, perr = pcall(function()
    vim.o.columns, vim.o.cmdheight = 100, 1
    local line = T("blocked_call_remote", "fake", "fake")
    chk("G35 the default room is v:echospace", fit(line) == fit(line, vim.v.echospace) and vim.v.echospace > 0,
      ("%s / echospace %d"):format(fit(line), vim.v.echospace))
    chk("G35 at 100 columns the remote line is shortened", fit(line) ~= line and width(fit(line)) <= vim.v.echospace,
      fit(line))
    vim.o.cmdheight = 2
    chk("G35 a taller 'cmdheight' gives the lines above the last one too",
      fit(line) == line and width(line) <= vim.v.echospace + vim.o.columns, fit(line))
  end)
  vim.o.columns, vim.o.cmdheight = cols0, ch0
  chk("G35 the room cases ran", pok, tostring(perr))
  reset_world()
end)

-- ── G36: :w on a remote backend that does not answer ───────────────────────
-- A local backend that answers nothing for 5 s is written around (restart_spec
-- J3). A remote one is not: a stalled link is dropped by ssh within the 30 s
-- the save waits, and the exit path takes over; a copy in the state folder is
-- not the notebook's file, and the buffer would stay modified behind a save
-- that did not happen. So the error stays, and nothing is written in place of
-- the notebook.
case("G36 :w on a remote backend that does not answer keeps the error", function()
  reset_world()
  local o = open_fake("g36")
  need("G36 the fake kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  vim.api.nvim_set_current_win(o.win)
  set_source(o.nb, "c2", "stalled = 1")
  local copy = expected_copy(o.path)
  local before = H.read(o.path)
  local n0 = #notes
  local real = J._nb_client
  J._nb_client = function()
    return { call_sync = function() return "timeout", nil end, call = function(_, _, _, cb) cb("timeout") end }
  end
  local errs
  local pok, perr = pcall(function()
    -- a failed write stops the line that typed it (write_chain_spec), so the call goes
    -- through pcall; the error is shown on the loop's next turn
    pcall(vim.cmd, "write")
    errs = errors_settled(n0, 1000)
  end)
  J._nb_client = real
  chk("G36 the :w ran", pok, tostring(perr))
  chk("G36 one ERROR, replace_cells failed: timeout",
    errs ~= nil and #errs == 1 and errs[1] == "replace_cells failed: timeout", table.concat(errs or {}, " | "))
  chk("G36 no recovery copy was written", vim.uv.fs_stat(copy) == nil, copy)
  chk("G36 the buffer is still modified", vim.bo[o.buf].modified)
  chk("G36 the file is as it was", H.read(o.path) == before)
  chk("G36 the notebook is not detached", o.nb.detached == nil)
  reset_world()
end)

-- ── Lines that fit, everywhere ─────────────────────────────────────────────
-- A line of the editor's own that names a way back (a command to type) is
-- never cut: it has forms, from the whole line to the shortest wording of the
-- same way back (J._own_forms, J._fit_forms), and the form that fits the
-- room is shown: in Neovim's message area (J._say_own, which gives a notifier
-- that is not Neovim's own the whole line) and, per window, on the winbar
-- (Notice.fit). The whole line goes to the Lua log. The exact lines below are
-- the forms computed by hand for the alias psc (G37) and fake (G38 on) with
-- srun's own error as the reason.
local Notice = require("jupynvim.notebook.notice")
local winbar = G.winbar
local FIT_ERR = "srun: error: Unable to confirm allocation for job 40962291: Invalid job id specified"
local FIT_WHY = "code=1: " .. FIT_ERR
local COPY_HOME = vim.fn.expand("~") ..
  "/.local/state/nvim/jupynvim/recovered/psc/0123456789abcdef__jet_home_slin32_train.ipynb"
local EXACT_PSC = {
  respawn_failed = {
    [68] = "jupynvim: the backend could not be restarted; :JupynvimRecover",
    [78] = "jupynvim: the backend could not be restarted; :JupynvimRecover",
    [108] = "jupynvim: the backend could not be restarted. :JupynvimRecover tries again; :w still saves",
    [118] = "jupynvim: the backend could not be restarted (code=1: srun: error: U...). :JupynvimRecover tries again; :w still saves",
  },
  respawn_failed_remote = {
    [68] = "jupynvim: psc down; :JupynvimConnect psc, :JupynvimRecover",
    [78] = "jupynvim: psc not restarted; :JupynvimConnect psc, then :JupynvimRecover",
    [108] = "jupynvim: the psc backend could not be restarted; :JupynvimConnect psc, then :JupynvimRecover",
    [118] = "jupynvim: the psc backend could not be restarted; :JupynvimConnect psc, then :JupynvimRecover",
  },
  respawn_failed_slurm = {
    [68] = "jupynvim: psc down; :JupynvimUseJob psc <jobid>, :JupynvimRecover",
    [78] = "jupynvim: psc not restarted; :JupynvimUseJob psc <jobid>, :JupynvimRecover",
    [108] = "jupynvim: the psc backend could not be restarted; :JupynvimUseJob psc <new jobid>, then :JupynvimRecover",
    [118] = "jupynvim: the psc backend could not be restarted; :JupynvimUseJob psc <new jobid>, then :JupynvimRecover",
  },
  restore_failed = {
    [68] = "jupynvim: this notebook could not be restored; :JupynvimRecover",
    [78] = "jupynvim: this notebook could not be restored; :JupynvimRecover",
    [108] = "jupynvim: this notebook could not be restored. :JupynvimRecover tries again; :w still saves",
    [118] = "jupynvim: this notebook could not be restored (code=1: srun: error: ...). :JupynvimRecover tries again; :w still saves",
  },
  start_failed_remote = {
    [68] = "jupynvim: the psc backend could not be started; :JupynvimConnect psc",
    [78] = "jupynvim: the psc backend could not be started; :JupynvimConnect psc",
    [108] = "jupynvim: the psc backend could not be started. :JupynvimConnect psc if the connection is gone",
    [118] = "jupynvim: the psc backend could not be started (code=1: srun: erro...). :JupynvimConnect psc if the connection is gone",
  },
  start_failed_slurm = {
    [68] = "jupynvim: psc did not start; :JupynvimUseJob psc <new jobid>",
    [78] = "jupynvim: psc did not start; :JupynvimUseJob psc <new jobid>",
    [108] = "jupynvim: the psc backend could not be started; :JupynvimUseJob psc <new jobid> or :JupynvimConnect psc",
    [118] = "jupynvim: the psc backend could not be started; :JupynvimUseJob psc <new jobid> or :JupynvimConnect psc",
  },
  remote_copy = {
    [68] = "jupynvim: psc down, a copy was saved; :JupynvimRecover, then :w",
    [78] = "jupynvim: psc down, a copy was saved; :JupynvimRecover, then :w",
    [88] = "jupynvim: psc down, a copy was saved (path in lua.log); :JupynvimRecover, then :w",
    [98] = "jupynvim: psc down, a copy was saved; :JupynvimConnect psc, then :JupynvimRecover, then :w",
    [108] = "jupynvim: psc down, a copy was saved (path in lua.log); :JupynvimConnect psc, then :JupynvimRecover, then :w",
    [118] = "jupynvim: psc down, a copy was saved (path in lua.log); :JupynvimConnect psc, then :JupynvimRecover, then :w",
  },
  remote_copy_slurm = {
    [68] = "jupynvim: psc down, a copy was saved; :JupynvimRecover, then :w",
    [78] = "jupynvim: psc down, a copy was saved; :JupynvimRecover, then :w",
    [88] = "jupynvim: psc down, a copy was saved; :JupynvimUseJob psc <jobid>, :JupynvimRecover, :w",
    [98] = "jupynvim: psc down, a copy was saved; :JupynvimUseJob psc <jobid>, :JupynvimRecover, :w",
    [108] = "jupynvim: psc down, a copy was saved (path in lua.log); :JupynvimUseJob psc <jobid>, :JupynvimRecover, :w",
    [118] = "jupynvim: psc down, a copy was saved (path in lua.log); :JupynvimUseJob psc <jobid>, :JupynvimRecover, :w",
  },
  -- a restart whose kernel did not start: no way back, the outputs kept
  kernel_failed = {
    [58] = "jupynvim: kernel not started, outputs kept",
    [68] = "jupynvim: backend restarted; the kernel did not start, outputs kept",
    [78] = "jupynvim: backend restarted; the kernel did not start, outputs kept",
    [108] = "jupynvim: backend restarted; the kernel did not start (code=1: srun: error: Unable to conf...), outputs kept",
    [118] = "jupynvim: backend restarted; the kernel did not start (code=1: srun: error: Unable to confirm alloca...), outputs kept",
  },
}
local EXACT_FAKE = {
  respawn_failed = {
    [51] = "jupynvim: backend not restarted; :JupynvimRecover",
    [61] = "jupynvim: backend not restarted; :JupynvimRecover",
    [68] = "jupynvim: the backend could not be restarted; :JupynvimRecover",
    [78] = "jupynvim: the backend could not be restarted; :JupynvimRecover",
    [79] = "jupynvim: the backend could not be restarted; :JupynvimRecover",
    [108] = "jupynvim: the backend could not be restarted. :JupynvimRecover tries again; :w still saves",
    [118] = "jupynvim: the backend could not be restarted (code=1: srun: error: U...). :JupynvimRecover tries again; :w still saves",
    [131] = "jupynvim: the backend could not be restarted (code=1: srun: error: Unable to conf...). :JupynvimRecover tries again; :w still saves",
    [141] = "jupynvim: the backend could not be restarted (code=1: srun: error: Unable to confirm alloca...). :JupynvimRecover tries again; :w still saves",
    [148] = "jupynvim: the backend could not be restarted (code=1: srun: error: Unable to confirm allocation fo...). :JupynvimRecover tries again; :w still saves",
    [159] = "jupynvim: the backend could not be restarted (code=1: srun: error: Unable to confirm allocation for job 40962...). :JupynvimRecover tries again; :w still saves",
  },
  respawn_failed_remote = {
    [51] = "jupynvim: fake down; :JupynvimConnect fake, :Jup...",
    [61] = "jupynvim: fake down; :JupynvimConnect fake, :JupynvimRecover",
    [68] = "jupynvim: fake down; :JupynvimConnect fake, :JupynvimRecover",
    [78] = "jupynvim: fake not restarted; :JupynvimConnect fake, then :JupynvimRecover",
    [79] = "jupynvim: fake not restarted; :JupynvimConnect fake, then :JupynvimRecover",
    [108] = "jupynvim: the fake backend could not be restarted; :JupynvimConnect fake, then :JupynvimRecover",
    [118] = "jupynvim: the fake backend could not be restarted; :JupynvimConnect fake, then :JupynvimRecover",
    [131] = "jupynvim: the fake backend could not be restarted; :JupynvimConnect fake, then :JupynvimRecover",
    [141] = "jupynvim: the fake backend could not be restarted. :JupynvimConnect fake if the connection is gone, then :JupynvimRecover; :w still saves",
    [148] = "jupynvim: the fake backend could not be restarted. :JupynvimConnect fake if the connection is gone, then :JupynvimRecover; :w still saves",
    [159] = "jupynvim: the fake backend could not be restarted (code=1: srun: er...). :JupynvimConnect fake if the connection is gone, then :JupynvimRecover; :w still saves",
  },
  respawn_failed_slurm = {
    [51] = "jupynvim: fake down; :JupynvimUseJob fake <jobid...",
    [61] = "jupynvim: fake down; :JupynvimUseJob fake <jobid>, :Jupynv...",
    [68] = "jupynvim: fake down; :JupynvimUseJob fake <jobid>, :JupynvimRecover",
    [78] = "jupynvim: fake not restarted; :JupynvimUseJob fake <jobid>, :JupynvimRecover",
    [79] = "jupynvim: fake not restarted; :JupynvimUseJob fake <jobid>, :JupynvimRecover",
    [108] = "jupynvim: the fake backend could not be restarted; :JupynvimUseJob fake <new jobid>, then :JupynvimRecover",
    [118] = "jupynvim: the fake backend could not be restarted; :JupynvimUseJob fake <new jobid>, then :JupynvimRecover",
    [131] = "jupynvim: the fake backend could not be restarted; :JupynvimUseJob fake <new jobid> or :JupynvimConnect fake, then :JupynvimRecover",
    [141] = "jupynvim: the fake backend could not be restarted; :JupynvimUseJob fake <new jobid> or :JupynvimConnect fake, then :JupynvimRecover",
    [148] = "jupynvim: the fake backend could not be restarted; :JupynvimUseJob fake <new jobid> or :JupynvimConnect fake, then :JupynvimRecover",
    [159] = "jupynvim: the fake backend could not be restarted; :JupynvimUseJob fake <new jobid> or :JupynvimConnect fake, then :JupynvimRecover",
  },
}
local EXACT_FAKE_COPY = {
  remote_copy = {
    [68] = "jupynvim: fake down, a copy was saved; :JupynvimRecover, then :w",
    [108] = "jupynvim: fake down, a copy was saved; :JupynvimConnect fake, then :JupynvimRecover, then :w",
  },
  remote_copy_slurm = {
    [68] = "jupynvim: fake down, a copy was saved; :JupynvimRecover, then :w",
    [108] = "jupynvim: fake down, a copy was saved (path in lua.log); :JupynvimUseJob fake <jobid>, :JupynvimRecover, :w",
  },
}

-- The whole line of a family (J._notice_text's), as the code builds it.
local function whole_of(key, a, w, copy)
  -- the kernel wait's bound in seconds, whatever reason the loops of G37 pass
  if key == "kernel_timeout" then return T(key, 330) end
  if key == "blocked_call_stalled" then return T(key) end
  if key == "respawn_failed" or key == "restore_failed" or key == "kernel_failed" then return T(key, w) end
  if key == "disconnected" then return T(key, a, a) end
  if key == "unread_file" then return T(key) end
  if key == "respawn_failed_remote" or key == "start_failed_remote" then return T(key, a, w, a) end
  if key == "respawn_failed_slurm" or key == "start_failed_slurm" then return T(key, a, w, a, a) end
  if key == "remote_copy" then return T(key, a, copy, a, a) end
  return T("remote_copy_slurm", a, copy, a, a, a)
end
local FAMILIES = { "respawn_failed", "respawn_failed_remote", "respawn_failed_slurm", "restore_failed",
  "start_failed_remote", "start_failed_slurm", "remote_copy", "remote_copy_slurm", "disconnected", "unread_file",
  "kernel_failed", "kernel_timeout", "blocked_call_stalled" }
-- the lines of a disconnected notebook and of a write that a failed :e! refuses
local EXACT_MORE = {
  disconnected = {
    [68] = "jupynvim: psc disconnected; :JupynvimConnect psc, :JupynvimRecover",
    [78] = "jupynvim: disconnected from psc; :JupynvimConnect psc, then :JupynvimRecover",
  },
  -- D52: the restart's kernel start got no answer (330 s), and what the held calls fail with
  kernel_timeout = {
    [58] = "jupynvim: kernel start got no answer; :JupynvimRecover",
    [68] = "jupynvim: kernel start got no answer; :JupynvimRecover",
    [78] = "jupynvim: kernel start got no answer; :JupynvimRecover restarts the backend",
    [108] = "jupynvim: backend restarted; the kernel start got no answer in 330 s. :JupynvimRecover restarts the backend",
    [118] = "jupynvim: backend restarted; the kernel start got no answer in 330 s. :JupynvimRecover restarts the backend",
  },
  blocked_call_stalled = {
    [58] = "jupynvim: backend not answering; :JupynvimRecover",
    [68] = "jupynvim: the backend does not answer; :JupynvimRecover restarts it",
    [78] = "jupynvim: the backend does not answer; :JupynvimRecover restarts it",
    [108] = "jupynvim: the backend does not answer; :JupynvimRecover restarts it",
    [118] = "jupynvim: the backend does not answer; :JupynvimRecover restarts it",
  },
  unread_file = {
    [58] = "jupynvim: file on disk not read; :w! writes over it",
    [68] = "jupynvim: the file on disk could not be read; :w! writes over it",
    [78] = "jupynvim: the file on disk could not be read; :w! writes over it",
    [108] = "jupynvim: the file on disk could not be read, and is not this notebook; :w! writes over it",
  },
}
-- the commands each family's tightest form names
local NAMES = {
  respawn_failed = { ":JupynvimRecover" },
  respawn_failed_remote = { ":JupynvimConnect", ":JupynvimRecover" },
  respawn_failed_slurm = { ":JupynvimUseJob", ":JupynvimRecover" },
  restore_failed = { ":JupynvimRecover" },
  start_failed_remote = { ":JupynvimConnect" },
  start_failed_slurm = { ":JupynvimUseJob" },
  remote_copy = { ":JupynvimRecover", ":w" },
  remote_copy_slurm = { ":JupynvimRecover", ":w" },
  disconnected = { ":JupynvimConnect", ":JupynvimRecover" },
  unread_file = { ":w!" },
  kernel_failed = { "outputs kept" },
  kernel_timeout = { ":JupynvimRecover" },
  blocked_call_stalled = { ":JupynvimRecover" },
}
local function forms_of_family(key, a, w, copy)
  -- the one argument of the kernel wait's forms is its bound in seconds, not a reason
  if key == "kernel_timeout" then w = 330 end
  return J._own_forms[key](a, w, vim.fn.fnamemodify(copy, ":~"), whole_of(key, a, w, copy))
end

-- G37: the forms, alone. Their whole text is the notice text; the exact lines
-- of each family at the rooms of 80 and 120 columns (68 and 78, 108 and 118);
-- at every room from 8 to 200, with a wide alias and a wide reason too, never
-- wider than the room, never cut inside a character, and from the width of the
-- tightest form up the line names every command of the form.
case("G37 every way-back line fits and keeps its way back", function()
  reset_world()
  need("G37 the forms exist", type(J._own_forms) == "table" and type(J._fit_forms) == "function" and
    type(J._fit_own) == "function" and type(J._forms_of) == "function" and type(J._say_own) == "function")
  local function width(s) return vim.api.nvim_strwidth(s) end
  -- the exact lines, alias psc
  for _, key in ipairs(FAMILIES) do
    local forms = forms_of_family(key, "psc", FIT_WHY, COPY_HOME)
    chk("G37 " .. key .. ": the first form is the whole line, as J._notice_text has it",
      J._fit_forms(forms, 1000) == whole_of(key, "psc", FIT_WHY, COPY_HOME), J._fit_forms(forms, 1000))
    for _, room in ipairs({ 58, 68, 78, 88, 98, 108, 118 }) do
      local want = (EXACT_PSC[key] or EXACT_MORE[key])[room]
      if want then
        local got = J._fit_forms(forms, room)
        chk(("G37 %s at %d cells is the exact line"):format(key, room), got == want, got .. " / " .. want)
      end
    end
  end
  -- the rooms of a window: 8 to 200 cells, three aliases (a short one, two
  -- cells a letter, and 40 bytes) and two reasons (ASCII, wide characters)
  local aliases = { "psc", "\u{8A08}\u{7B97}", ("x"):rep(40) }
  local reasons = { FIT_WHY, "code=1: \u{8A08}\u{7B97}\u{5931}\u{6557}\u{3067}\u{3059} srun: " .. ("\u{9332}"):rep(30) }
  local bad, n = {}, 0
  for _, key in ipairs(FAMILIES) do
    for _, a in ipairs(aliases) do
      for _, w in ipairs(reasons) do
        local forms = forms_of_family(key, a, w, COPY_HOME)
        local last = forms[#forms]
        local tight = width(type(last) == "table" and (last[1] .. last[3]) or last)
        for room = 8, 200 do
          n = n + 1
          local got = J._fit_forms(forms, room)
          if width(got) > room or not valid_utf8(got) or got == "" then
            bad[#bad + 1] = ("%s alias %q room %d: width %d valid %s"):format(key, a, room, width(got), tostring(valid_utf8(got)))
          elseif room >= tight then
            for _, cmd in ipairs(NAMES[key]) do
              if not got:find(cmd, 1, true) then
                bad[#bad + 1] = ("%s alias %q room %d (tightest %d): no %s in %q"):format(key, a, room, tight, cmd, got)
              end
            end
          end
        end
      end
    end
  end
  chk(("G37 %d fits (%d families, 3 aliases, 2 reasons, rooms 8 to 200): within the room, whole characters, the way back named from the tightest form up"):format(n, #FAMILIES),
    #bad == 0, table.concat(bad, " | "):sub(1, 600))
  -- no room at all (a window that is not there): nothing, whatever the family
  local roomless = {}
  for _, key in ipairs(FAMILIES) do
    local forms = forms_of_family(key, "psc", FIT_WHY, COPY_HOME)
    for _, room in ipairs({ -40, -1, 0 }) do
      if J._fit_forms(forms, room) ~= "" then roomless[#roomless + 1] = key .. " " .. room end
    end
  end
  chk("G37 a room of no cells or fewer shows nothing", #roomless == 0, table.concat(roomless, ", "))
  -- a reason with bytes that are not UTF-8 (a remote login with a Latin-1
  -- locale) and a control character: the cut is made by the cells the screen
  -- shows (<xx> is four, ^A two), so the line stays inside its room
  local latin = "code=255: ssh: connect to host psc: \xc9chec de la connexion \1 r\xe9seau \xe9\xe9\xe9\xe9\xe9\xe9\xe9\xe9 inaccessible"
  local over = {}
  for _, key in ipairs(FAMILIES) do
    local forms = forms_of_family(key, "psc", latin, COPY_HOME)
    for room = 8, 200 do
      local got = J._fit_forms(forms, room)
      if width(got) > room then over[#over + 1] = ("%s room %d: width %d"):format(key, room, width(got)) end
    end
  end
  chk("G37 a reason with bytes that are not UTF-8 never makes a line wider than its room", #over == 0,
    table.concat(over, " | "):sub(1, 400))
  local cut = J._fit_forms(forms_of_family("respawn_failed", "psc", latin, COPY_HOME), 160)
  chk("G37 such a reason is cut to the cells left for it, with \"...\"",
    cut:find("(code=255: ssh: connect to host psc: \xc9chec de la connexion \1", 1, true) ~= nil and
      cut:find("...). :JupynvimRecover", 1, true) ~= nil and width(cut) <= 160 and width(cut) >= 157, ("%d %q"):format(width(cut), cut))
  -- when no form fits, the last one is cut and ends with "..."
  local marked = {}
  for _, key in ipairs(FAMILIES) do
    local forms = forms_of_family(key, "psc", FIT_WHY, COPY_HOME)
    local last = forms[#forms]
    local tight = width(type(last) == "table" and (last[1] .. last[3]) or last)
    for room = 8, tight - 1 do
      local got = J._fit_forms(forms, room)
      if got:sub(-3) ~= "..." or width(got) > room or width(got) < room - 3 then
        marked[#marked + 1] = ("%s room %d: %q"):format(key, room, got)
      end
    end
  end
  chk("G37 a line cut below its tightest form ends with \"...\" inside the room", #marked == 0,
    table.concat(marked, " | "):sub(1, 400))
  -- a line with no forms gets J._fit_line's answer, at every room
  local lost = T("kernel_lost", "SIGKILL")
  local diff = {}
  for room = 8, 130 do
    if J._fit_own(lost, room) ~= J._fit_line(lost, room) then diff[#diff + 1] = room end
  end
  chk("G37 kernel_lost has no forms and gets _fit_line's answer, rooms 8 to 130",
    J._forms_of(lost) == nil and #diff == 0, table.concat(diff, ","))
  -- a line that was registered with its forms is fitted by them
  local forms = forms_of_family("respawn_failed_slurm", "psc", FIT_WHY, COPY_HOME)
  local whole = whole_of("respawn_failed_slurm", "psc", FIT_WHY, COPY_HOME)
  J._forms_of(whole, forms)
  chk("G37 a registered whole line is fitted by its forms",
    J._forms_of(whole) == forms and J._fit_own(whole, 78) == EXACT_PSC.respawn_failed_slurm[78], J._fit_own(whole, 78))
  -- the table keeps the first 512 texts, the oldest goes first
  for i = 1, 600 do J._forms_of("G37 fifo " .. i, { "G37 fifo " .. i }) end
  chk("G37 the forms of 512 lines are kept, the oldest are dropped",
    J._forms_of("G37 fifo 1") == nil and J._forms_of("G37 fifo 88") == nil and J._forms_of("G37 fifo 89") ~= nil and
    J._forms_of("G37 fifo 600") ~= nil, tostring(J._forms_of("G37 fifo 88")) .. " " .. tostring(J._forms_of("G37 fifo 89")))
  reset_world()
end)

-- The room at 80 columns with each setting of the options that take cells
-- from the last row (v:echospace), the same on Neovim 0.11 and 0.12.
local ROOM_ROWS = {
  { name = "'showcmd' on, the ruler in the status line", showcmd = true, cmdline_ruler = false, echo = 68 },
  { name = "'showcmd' off, the ruler in the status line", showcmd = false, cmdline_ruler = false, echo = 79 },
  { name = "'showcmd' on, the ruler in the command line", showcmd = true, cmdline_ruler = true, echo = 51 },
  { name = "'showcmd' off, the ruler in the command line", showcmd = false, cmdline_ruler = true, echo = 61 },
}
local function set_room(cols, showcmd, cmdline_ruler, ch)
  vim.o.columns = cols
  vim.o.cmdheight = ch or 1
  vim.o.showcmd = showcmd ~= false
  vim.o.ruler = true
  vim.o.laststatus = cmdline_ruler and 0 or 2
end
local function set_room_back()
  vim.o.columns, vim.o.cmdheight = 200, 1
  vim.o.showcmd, vim.o.ruler, vim.o.laststatus = G.ROOM0.showcmd, G.ROOM0.ruler, G.ROOM0.laststatus
end

local ROUNDS = {
  { name = "a Slurm alias", kind = "slurm", key = "respawn_failed_slurm" },
  { name = "a remote alias", kind = "remote", key = "respawn_failed_remote" },
  { name = "the local backend", kind = "local", key = "respawn_failed" },
}
local function round_whole(r)
  if r.kind == "slurm" then return T("respawn_failed_slurm", "fake", FIT_WHY, "fake", "fake") end
  if r.kind == "remote" then return T("respawn_failed_remote", "fake", FIT_WHY, "fake") end
  return T("respawn_failed", FIT_WHY)
end

-- A notebook whose backend cannot be started again: opened on the local
-- backend or on the alias fake (in a Slurm job, or not), then the way to start
-- a backend is replaced by a command that fails with srun's error line.
local function failing_respawn(name, kind)
  local o
  if kind == "local" then o = open_nb(name) else o = open_fake(name) end
  need("a failing respawn, " .. name .. ": the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  J._slurm_cache = kind == "slurm" and { fake = "srun --jobid=40962291 --overlap --unbuffered" } or {}
  if kind == "local" then
    local core = dir .. "/" .. name .. "-core"
    vim.fn.writefile({ "#!/bin/sh", "echo '" .. FIT_ERR .. "' >&2", "exit 1" }, core)
    vim.fn.setfperm(core, "rwxr-xr-x")
    J.config.core_path = core
  else
    J.config.remote.fake.transport_cmd = { "/bin/sh", "-c", "echo '" .. FIT_ERR .. "' >&2; exit 1" }
  end
  vim.api.nvim_set_current_win(o.win)
  return o
end
local function kill_backend(kind)
  if kind == "local" then return strike() end
  return strike_client(J.clients.fake)
end
-- :JupynvimRecover, which fails again the same way: the WARNs it says
local function recover_again(o, n1)
  J.recover()
  need(":JupynvimRecover failing again: the notebook is blocked again", H.wait(15000, function() return blocked(o.nb) end), notice_of(o.nb))
  return warns_settled(n1)
end

-- G38: a failed respawn, said in the message area and on the winbar, at the
-- rooms of 120 and 80 columns and of every setting of 'showcmd', the ruler and
-- 'cmdheight' (1 and 2), for a Slurm alias, a remote alias and the local
-- backend. The notice's own text stays whole, the Lua log has the whole line.
case("G38 a failed respawn is said fitted and its winbar keeps the way back", function()
  local cache0 = J._slurm_cache
  local ok, err = pcall(function()
    for _, r in ipairs(ROUNDS) do
      reset_world()
      local label = "G38 " .. r.name
      local want = EXACT_FAKE[r.key]
      local whole = round_whole(r)
      local o = failing_respawn("g38", r.kind)
      set_room(120)
      need(label .. ": at 120 columns the message area is 108 cells", vim.v.echospace == 108, tostring(vim.v.echospace))
      local n0, l0 = #notes, size_of(LUALOG)
      kill_backend(r.kind)
      need(label .. ": the notebook is blocked", H.wait(15000, function() return blocked(o.nb) end), notice_of(o.nb))
      local warns = warns_settled(n0)
      chk(label .. ": at 120 columns one WARN, the 108 line, and no ERROR",
        #warns == 1 and warns[1] == want[108] and #level_since(n0, ERROR) == 0,
        table.concat(warns, " | ") .. " / " .. bad_since(n0))
      chk(label .. ": the Lua log gained the whole line", count_lines(log_from(l0), whole) >= 1, log_from(l0):sub(-300))
      chk(label .. ": the notice's text is the whole line", notice_of(o.nb) == whole, notice_of(o.nb))
      chk(label .. ": at 120 columns the winbar is the 118 line", winbar(o.win) == Notice.winbar(want[118]), winbar(o.win))
      -- 80 columns: the editor resizes, the winbar follows
      set_room(80)
      need(label .. ": at 80 columns the message area is 68 cells", vim.v.echospace == 68, tostring(vim.v.echospace))
      vim.cmd("doautocmd VimResized")
      chk(label .. ": at 80 columns the winbar is the 78 line", winbar(o.win) == Notice.winbar(want[78]), winbar(o.win))
      -- every setting of the options that take cells from the last row, at 'cmdheight' 1 and 2
      for _, row in ipairs(ROOM_ROWS) do
        for ch = 1, 2 do
          set_room(80, row.showcmd, row.cmdline_ruler, ch)
          need(label .. ", " .. row.name .. ": the message area is " .. row.echo .. " cells", vim.v.echospace == row.echo,
            tostring(vim.v.echospace))
          local room = row.echo + (ch - 1) * 80
          local n1 = #notes
          local again = recover_again(o, n1)
          chk(("%s, %s, 'cmdheight' %d (%d cells): one WARN, the exact line"):format(label, row.name, ch, room),
            #again == 1 and again[1] == want[room] and #level_since(n1, ERROR) == 0, table.concat(again, " | "))
          chk(("%s, %s, 'cmdheight' %d: the winbar stays the 78 line"):format(label, row.name, ch),
            winbar(o.win) == Notice.winbar(want[78]), winbar(o.win))
        end
      end
    end
  end)
  J._slurm_cache = cache0
  set_room_back()
  chk("G38 every round ran", ok, tostring(err))
  reset_world()
end)

-- G39: a restore the backend refuses, said at 80 columns.
case("G39 a refused restore is said fitted", function()
  reset_world()
  local o = open_nb("g39")
  need("G39 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  vim.api.nvim_set_current_win(o.win)
  set_room(80)
  need("G39 at 80 columns the message area is 68 cells", vim.v.echospace == 68, tostring(vim.v.echospace))
  local armed = counter.n + 1
  counter.intercept = function(client, n)
    if n ~= armed then return end
    local real = client.call
    client.call = function(self, method, params, cb)
      if method == "restore_session" and params.path == o.nb.path then
        vim.schedule(function() cb("refused by the spec", nil) end)
        return
      end
      return real(self, method, params, cb)
    end
  end
  local n0, l0 = #notes, size_of(LUALOG)
  strike()
  local pok, perr = pcall(function()
    need("G39 the refused notebook is blocked", H.wait(20000, function() return blocked(o.nb) end), notice_of(o.nb))
    local warns = warns_settled(n0)
    chk("G39 at 80 columns one WARN, the 68 line, and no ERROR",
      #warns == 1 and warns[1] == EXACT_PSC.restore_failed[68] and #level_since(n0, ERROR) == 0,
      table.concat(warns, " | ") .. " / " .. bad_since(n0))
    local whole = T("restore_failed", "refused by the spec")
    chk("G39 the Lua log gained the whole line", whole ~= "" and count_lines(log_from(l0), whole) >= 1, log_from(l0):sub(-300))
    chk("G39 the notice's text is the whole line", notice_of(o.nb) == whole, notice_of(o.nb))
    chk("G39 the winbar is the 78 line", winbar(o.win) == Notice.winbar(EXACT_PSC.restore_failed[78]), winbar(o.win))
  end)
  counter.intercept = nil
  set_room_back()
  chk("G39 the round ran", pok, tostring(perr))
  reset_world()
end)

-- G39b: a restore that raises in the editor (the exit's, then :JupynvimRecover's)
-- says the same line, fitted: the two other places a refused restore is said from.
case("G39b a restore that raises is said fitted", function()
  reset_world()
  local o = open_nb("g39b")
  need("G39b the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  vim.api.nvim_set_current_win(o.win)
  set_room(80)
  local whole = T("restore_failed", "model is not built")
  o.nb.to_model = function() error("model is not built", 0) end
  local n0, l0 = #notes, size_of(LUALOG)
  strike()
  local pok, perr = pcall(function()
    need("G39b the notebook is blocked", H.wait(20000, function() return blocked(o.nb) end), notice_of(o.nb))
    local warns = warns_settled(n0)
    chk("G39b the exit's restore: one WARN, the 68 line", #warns == 1 and warns[1] == EXACT_PSC.restore_failed[68],
      table.concat(warns, " | "))
    chk("G39b the exit's restore: the Lua log has the whole line", whole ~= "" and count_lines(log_from(l0), whole) >= 1,
      log_from(l0):sub(-300))
    chk("G39b the exit's restore: the winbar is the 78 line", winbar(o.win) == Notice.winbar(EXACT_PSC.restore_failed[78]),
      winbar(o.win))
    -- another reason, so that the line is a new one: the forms of a line are
    -- found by its text, and the first round's would stand in for this one's
    local whole2 = T("restore_failed", "model is gone again")
    o.nb.to_model = function() error("model is gone again", 0) end
    local n1, l1 = #notes, size_of(LUALOG)
    J.recover()
    need("G39b the notebook is blocked again", H.wait(20000, function() return blocked(o.nb) end), notice_of(o.nb))
    local again = warns_settled(n1)
    chk("G39b :JupynvimRecover's restore: one WARN, the 68 line", #again == 1 and again[1] == EXACT_PSC.restore_failed[68],
      table.concat(again, " | "))
    chk("G39b :JupynvimRecover's restore: the Lua log has the whole line", count_lines(log_from(l1), whole2) >= 1,
      log_from(l1):sub(-300))
    chk("G39b :JupynvimRecover's restore: the winbar is the 78 line", winbar(o.win) == Notice.winbar(EXACT_PSC.restore_failed[78]),
      winbar(o.win))
  end)
  o.nb.to_model = nil
  set_room_back()
  chk("G39b the rounds ran", pok, tostring(perr))
  reset_world()
end)

-- G40: a remote notebook's copy, said at 80 and 120 columns: the line keeps
-- what the user does next, and the whole line, with the path, is in the log.
case("G40 a remote copy is said fitted, with its way back", function()
  local cache0 = J._slurm_cache
  local ok, err = pcall(function()
    for _, r in ipairs({ { name = "remote", key = "remote_copy" }, { name = "Slurm", key = "remote_copy_slurm" } }) do
      for _, cols in ipairs({ 120, 80 }) do
        reset_world()
        local label = ("G40 %s at %d columns"):format(r.name, cols)
        local o = open_fake("g40")
        need(label .. ": the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
        if r.key == "remote_copy_slurm" then J._slurm_cache = { fake = "srun --jobid=1" } end
        J.config.remote.fake.transport_cmd = { "/usr/bin/false" }
        strike_client(J.clients.fake)
        need(label .. ": the notebook is blocked", H.wait(15000, function() return blocked(o.nb) end), notice_of(o.nb))
        set_source(o.nb, "c2", "y = 2  # remote edit")
        J._sync_model(o.nb)
        vim.api.nvim_set_current_win(o.win)
        set_room(cols)
        local copy = expected_copy(o.nb.path)
        local whole = r.key == "remote_copy" and T("remote_copy", "fake", copy, "fake", "fake")
          or T("remote_copy_slurm", "fake", copy, "fake", "fake", "fake")
        need(label .. ": the path is too long for the form that names it", vim.api.nvim_strwidth(
          "jupynvim: fake down, a copy was saved to " .. vim.fn.fnamemodify(copy, ":~") .. "; :JupynvimRecover, then :w") > 118)
        local n1, l0 = #notes, size_of(LUALOG)
        pcall(vim.cmd, "write")
        -- inside the write an error comes with Neovim's header and waits for
        -- Enter: it is said on the loop's next turn, after the write
        chk(label .. ": the error is not said inside the write", #level_since(n1, ERROR) == 0,
          table.concat(level_since(n1, ERROR), " | "))
        local errs = errors_settled(n1)
        chk(label .. ": one ERROR, the exact line", #errs == 1 and errs[1] == EXACT_FAKE_COPY[r.key][cols == 120 and 108 or 68],
          table.concat(errs, " | "))
        chk(label .. ": the Lua log gained the whole line", count_lines(log_from(l0), whole) >= 1, log_from(l0):sub(-300))
        local named = whole:match("saved to (.-)%. :Jupynvim")
        chk(label .. ": the whole line names the copy, and the copy is there", named == copy and H.read(copy) == model_bytes(o.nb),
          tostring(named))
      end
    end
  end)
  J._slurm_cache = cache0
  set_room_back()
  chk("G40 every round ran", ok, tostring(err))
  reset_world()
end)

-- G40b: a write of every changed buffer (:wa) where a notebook whose error is
-- kept for after the write comes before a notebook whose save waits on the
-- loop: the error is not shown inside that other notebook's write (where
-- Neovim would put its header, naming that buffer, above it, and wait for
-- Enter), but once no write runs, and what the write kept is one message
-- (Neovim puts a second error under the first and waits for Enter). The
-- rounds: the remote copy, two notebooks of one alias (one line that counts
-- the copies), notebooks of two aliases (one line that names both), the
-- write a failed :e! refuses, a save of a copy that fails, a copy with a
-- refused write and a failed save with a copy (one line that says how many
-- more are in the log), and the failing notebook the only one changed; then
-- two notebooks of one alias in a message area wide enough for each copy's
-- path, and the same writes through a filter that reaches Neovim's notify by
-- a global and through a notifier plugin (each whole line).
-- The exact line for two copies of the alias fake and for one copy on each of
-- fake and fakeb, at the rooms of 80, 120 and 130 columns.
local JOIN_FAKE = {
  [68] = "jupynvim: fake down, 2 copies were saved; :JupynvimRecover, then :w",
  [108] = "jupynvim: fake down, 2 copies were saved; :JupynvimConnect fake, then :JupynvimRecover, then :w",
  [118] = "jupynvim: fake down, 2 copies were saved (paths in lua.log); :JupynvimConnect fake, then :JupynvimRecover, then :w",
}
local JOIN_FAKE_TWO = {
  [68] = "jupynvim: backends down, 2 copies saved; :JupynvimRecover, then :w",
  [108] = "jupynvim: fake, fakeb down, 2 copies were saved (paths in lua.log); :JupynvimRecover, then :w",
}
case("G40b an error said in a write-all is shown after the last write", function()
  local Ipynb = require("jupynvim.notebook.ipynb")
  local real_write = Ipynb.write_file
  local G40B_NOTIFY = vim.notify
  local ok, err = pcall(function()
    -- a remote notebook blocked with nothing to restart its backend; `n`
    -- notebooks of the alias, each with an edit
    local function blocked_remote(names, alias)
      alias = alias or "fake"
      local list = {}
      for _, name in ipairs(names) do
        local o
        if alias == "fake" then
          o = open_fake(name)
        else
          J.config.remote = J.config.remote or {}
          J.config.remote[alias] = { host = alias .. "-host", transport_cmd = { CORE } }
          o = open_nb(name, { alias = alias })
        end
        need("G40b " .. name .. ": the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
        list[#list + 1] = o
      end
      J.config.remote[alias].transport_cmd = { "/usr/bin/false" }
      strike_client(J.clients[alias])
      for _, o in ipairs(list) do
        need("G40b " .. o.nb.path .. ": blocked", H.wait(15000, function() return blocked(o.nb) end), notice_of(o.nb))
        set_source(o.nb, "c2", "y = 2  # remote edit")
        J._sync_model(o.nb)
      end
      return list
    end
    -- a local notebook opened after them, with an edit: its save waits on the loop
    local function healthy(name)
      local o = open_nb(name)
      need("G40b " .. name .. ": the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
      set_source(o.nb, "c2", "y = 3  # local edit")
      return o
    end
    -- :wa, then what it said: nothing at ERROR inside it, then `want` once
    local function write_all(label, want, h, wholes)
      local n1, l1 = #notes, size_of(LUALOG)
      local wok, werr = pcall(vim.cmd, "wa")
      local inside = level_since(n1, ERROR)
      chk(label .. ": :wa ran", wok, tostring(werr))
      chk(label .. ": no error is shown inside the write of another notebook", #inside == 0, table.concat(inside, " | "))
      local errs = errors_settled(n1)
      chk(label .. ": after the write one ERROR, the exact line", #errs == 1 and errs[1] == want, table.concat(errs, " | "))
      chk(label .. ": the notebook after it was saved", h == nil or (not vim.bo[h.buf].modified and
        (H.read(h.path) or ""):find("local edit", 1, true) ~= nil), h and tostring(vim.bo[h.buf].modified) or "")
      chk(label .. ": nothing is kept for later", #J._said_in_write == 0, tostring(#J._said_in_write))
      local unlogged = {}
      for _, whole in ipairs(wholes or {}) do
        if count_lines(log_from(l1), whole) < 1 then unlogged[#unlogged + 1] = whole end
      end
      chk(label .. ": the Lua log has each whole line", #unlogged == 0, table.concat(unlogged, " | "):sub(1, 400))
    end
    -- the whole line of a remote notebook's copy
    local function copy_whole(o, alias)
      alias = alias or "fake"
      local copy = expected_copy(o.nb.path)
      if alias ~= "fake" then copy = copy:gsub("/recovered/fake/", "/recovered/" .. alias .. "/", 1) end
      return T("remote_copy", alias, copy, alias, alias), copy
    end
    for _, cols in ipairs({ 120, 80 }) do
      local room = cols == 120 and 108 or 68
      local label = ("G40b at %d columns"):format(cols)
      -- the copy of a remote notebook, then a local notebook that saves
      reset_world()
      blocked_remote({ "g40b" })
      local h = healthy("g40b-local")
      set_room(cols)
      write_all(label .. ", the copy before a save", EXACT_FAKE_COPY.remote_copy[room], h)
      -- two notebooks of the alias: one line that counts the copies
      reset_world()
      local two = blocked_remote({ "g40c", "g40d" })
      h = healthy("g40c-local")
      set_room(cols)
      write_all(label .. ", two copies of one alias before a save", JOIN_FAKE[room], h,
        { (copy_whole(two[1])), (copy_whole(two[2])) })
      -- notebooks of two aliases: one line for both
      reset_world()
      local a = blocked_remote({ "g40j" })
      local b = blocked_remote({ "g40k" }, "fakeb")
      h = healthy("g40j-local")
      set_room(cols)
      write_all(label .. ", copies of two aliases before a save", JOIN_FAKE_TWO[room], h,
        { (copy_whole(a[1])), (copy_whole(b[1], "fakeb")) })
      J.config.remote.fakeb = nil
      -- a copy, then the write a failed :e! refuses: the copy's line, and how
      -- many more are in the log (at 80 columns the copy's line leaves no room
      -- for that: the line says where the lines are)
      reset_world()
      a = blocked_remote({ "g40l" })
      local r = open_nb("g40m")
      need("G40b g40m: the kernel starts", wait_kernel(r.nb), tostring(r.nb.kernel_error))
      set_source(r.nb, "c2", "y = 5  # unread edit")
      r.nb.unread_file = true
      h = healthy("g40l-local")
      set_room(cols)
      write_all(label .. ", a copy and a refused write before a save", room == 108 and
        "jupynvim: fake down, a copy was saved; :JupynvimConnect fake, then :JupynvimRecover, then :w (+1 in lua.log)" or
        "jupynvim: 2 errors in this write; the lines are in lua.log", h,
        { (copy_whole(a[1])), T("unread_file") })
      r.nb.unread_file = nil
      -- a save of a copy that fails, then a copy that is saved: the failed
      -- save's line, and one more in the log
      reset_world()
      two = blocked_remote({ "g40n", "g40o" })
      h = healthy("g40n-local")
      set_room(cols)
      local full = "the state folder is full; " .. ("x"):rep(60)
      Ipynb.write_file = function(path, ...)
        if path:find("/recovered/", 1, true) and path:find("g40n", 1, true) then return false, full end
        return real_write(path, ...)
      end
      write_all(label .. ", a failed save and a copy before a save",
        "jupynvim: save failed: the state folder is full (+1 more in lua.log)", h,
        { "jupynvim: save failed: " .. full, (copy_whole(two[2])) })
      Ipynb.write_file = real_write
      -- the copy alone: the failing notebook the only changed one
      reset_world()
      blocked_remote({ "g40e" })
      set_room(cols)
      write_all(label .. ", the copy the only write", EXACT_FAKE_COPY.remote_copy[room], nil)
      -- a save of the copy that fails, then a local notebook that saves
      reset_world()
      blocked_remote({ "g40f" })
      h = healthy("g40f-local")
      set_room(cols)
      local fail_text = "the state folder is full; " .. ("x"):rep(60)
      Ipynb.write_file = function(path, ...)
        if path:find("/recovered/", 1, true) then return false, fail_text end
        return real_write(path, ...)
      end
      write_all(label .. ", a failed save before a save", J._fit_line("jupynvim: save failed: " .. fail_text, room), h)
      Ipynb.write_file = real_write
      -- the write a failed :e! refuses, then a local notebook that saves
      reset_world()
      local u = open_nb("g40g")
      need("G40b g40g: the kernel starts", wait_kernel(u.nb), tostring(u.nb.kernel_error))
      set_source(u.nb, "c2", "y = 4  # unread edit")
      u.nb.unread_file = true
      h = healthy("g40g-local")
      set_room(cols)
      local unread = room == 108 and "jupynvim: the file on disk could not be read, and is not this notebook; :w! writes over it"
        or "jupynvim: the file on disk could not be read; :w! writes over it"
      write_all(label .. ", a refused write before a save", unread, h)
      u.nb.unread_file = nil
      set_room_back()
    end
    -- two notebooks of one alias in a message area wide enough for the form
    -- that names each copy's path: the two lines differ there, and are still
    -- one message
    reset_world()
    local wide = blocked_remote({ "g40p", "g40q" })
    local h = healthy("g40p-local")
    set_room(1000)
    local w1, c1 = copy_whole(wide[1])
    local w2, c2 = copy_whole(wide[2])
    need("G40b a wide message area: each copy's line fits whole, and they differ",
      vim.api.nvim_strwidth(w1) <= vim.v.echospace and vim.api.nvim_strwidth(w2) <= vim.v.echospace and w1 ~= w2 and c1 ~= c2,
      vim.api.nvim_strwidth(w1) .. " " .. vim.v.echospace)
    write_all("G40b at 1000 columns, two copies of one alias before a save", JOIN_FAKE[118], h, { w1, w2 })
    -- one copy at that width is its whole line, as before
    reset_world()
    wide = blocked_remote({ "g40r" })
    set_room(1000)
    write_all("G40b at 1000 columns, one copy", (copy_whole(wide[1])), nil, { (copy_whole(wide[1])) })
    set_room_back()
    -- a filter that reaches Neovim's notify through a global: the copies'
    -- lines reach the message area there, as one fitted line, after the write
    local function own_shown()
      local t = {}
      for _, l in ipairs(vim.split(vim.fn.execute("messages"), "\n", { plain = true })) do
        if l:sub(1, 10) == "jupynvim: " then t[#t + 1] = l end
      end
      return t
    end
    local saved = vim.notify
    for _, round in ipairs({
      { name = "two copies of one alias", second = "fake", want = JOIN_FAKE[68] },
      { name = "copies of two aliases", second = "fakeb", want = JOIN_FAKE_TWO[68] },
    }) do
      local label = "G40b a filter through a global, " .. round.name
      reset_world()
      if round.second == "fake" then
        blocked_remote({ "g40h", "g40i" })
      else
        blocked_remote({ "g40h" })
        blocked_remote({ "g40i" }, "fakeb")
      end
      h = healthy("g40h-local")
      set_room(80)
      vim.cmd("messages clear")
      local echo0 = vim.api.nvim_echo
      _G.__g40b_nvim = function(msg, level)
        vim.api.nvim_echo({ { msg, level == WARN and "WarningMsg" or nil } }, true, { err = level == ERROR })
      end
      vim.notify = function(msg, ...) return _G.__g40b_nvim(msg, ...) end
      local wok, werr = pcall(vim.cmd, "wa")
      local inside = own_shown()
      H.wait(500)
      local after = own_shown()
      vim.notify, _G.__g40b_nvim = saved, nil
      chk(label .. ": :wa ran", wok, tostring(werr))
      chk(label .. ": nothing is shown inside the write", #inside == 0, table.concat(inside, " | "))
      chk(label .. ": after the write one line of the editor's own, the exact line", #after == 1 and after[1] == round.want,
        table.concat(after, " | "))
      chk(label .. ": vim.api.nvim_echo is Neovim's own again", vim.api.nvim_echo == echo0)
      chk(label .. ": the local notebook was saved",
        not vim.bo[h.buf].modified and (H.read(h.path) or ""):find("local edit", 1, true) ~= nil)
      J.config.remote.fakeb = nil
      set_room_back()
    end
    -- a notifier plugin shows each line in its own window: it gets each whole
    -- line, after the write
    reset_world()
    local pa = blocked_remote({ "g40s" })
    local pb = blocked_remote({ "g40t" }, "fakeb")
    h = healthy("g40s-local")
    set_room(80)
    local rec = {}
    vim.notify = load("local rec = ...; return function(msg, level) rec[#rec + 1] = { msg = msg, level = level } end",
      "@/home/user/.local/share/nvim/lazy/nvim-notify/lua/notify/init.lua")(rec)
    local wok, werr = pcall(vim.cmd, "wa")
    local inside = #rec
    H.wait(500)
    vim.notify = saved
    local wa, wb = copy_whole(pa[1]), copy_whole(pb[1], "fakeb")
    chk("G40b a notifier plugin: :wa ran", wok, tostring(werr))
    chk("G40b a notifier plugin: nothing is shown inside the write", inside == 0, tostring(inside))
    chk("G40b a notifier plugin: after the write each whole line, once, at ERROR",
      #rec == 2 and rec[1].msg == wa and rec[2].msg == wb and rec[1].level == ERROR and rec[2].level == ERROR,
      #rec .. " " .. tostring(rec[1] and rec[1].msg) .. " | " .. tostring(rec[2] and rec[2].msg))
    J.config.remote.fakeb = nil
    set_room_back()
  end)
  vim.notify = G40B_NOTIFY
  if J.config.remote then J.config.remote.fakeb = nil end
  Ipynb.write_file = real_write
  set_room_back()
  chk("G40b every round ran", ok, tostring(err))
  reset_world()
end)

-- G40c: what one write kept, as one line (J._fit_said), without a notebook:
-- the exact lines for the copies of one alias, of a Slurm alias, of two and
-- three aliases and of a 40 byte alias; a copy with another line, a refused
-- write with a copy, a failed save with a copy, and three lines; every room
-- from 8 to 200; then the showing itself (J._write_enter, J._say_own,
-- J._write_leave) for each kind of vim.notify.
local JOIN_PSC = {
  [51] = "jupynvim: 2 copies saved; :JupynvimRecover, then :w",
  [61] = "jupynvim: psc down, 2 copies saved; :JupynvimRecover, then :w",
  [68] = "jupynvim: psc down, 2 copies were saved; :JupynvimRecover, then :w",
  [78] = "jupynvim: psc down, 2 copies were saved; :JupynvimRecover, then :w",
  [88] = "jupynvim: psc down, 2 copies were saved (paths in lua.log); :JupynvimRecover, then :w",
  [108] = "jupynvim: psc down, 2 copies were saved; :JupynvimConnect psc, then :JupynvimRecover, then :w",
  [118] = "jupynvim: psc down, 2 copies were saved (paths in lua.log); :JupynvimConnect psc, then :JupynvimRecover, then :w",
  [1000] = "jupynvim: psc down, 2 copies were saved (paths in lua.log); :JupynvimConnect psc, then :JupynvimRecover, then :w",
}
local JOIN_PSC_SLURM = {
  [68] = "jupynvim: psc down, 2 copies were saved; :JupynvimRecover, then :w",
  [108] = "jupynvim: psc down, 2 copies were saved; :JupynvimUseJob psc <jobid>, then :JupynvimRecover, then :w",
  [128] = "jupynvim: psc down, 2 copies were saved (paths in lua.log); :JupynvimUseJob psc <jobid>, then :JupynvimRecover, then :w",
}
local JOIN_PSC_AWS = {
  [51] = "jupynvim: 2 copies saved; :JupynvimRecover, then :w",
  [68] = "jupynvim: psc, aws down, 2 copies saved; :JupynvimRecover, then :w",
  [78] = "jupynvim: psc, aws down, 2 copies were saved; :JupynvimRecover, then :w",
  [108] = "jupynvim: psc, aws down, 2 copies were saved (paths in lua.log); :JupynvimRecover, then :w",
  [128] = "jupynvim: psc, aws down, 2 copies were saved; :JupynvimConnect psc, :JupynvimConnect aws, then :JupynvimRecover, then :w",
  [148] = "jupynvim: psc, aws down, 2 copies were saved (paths in lua.log); :JupynvimConnect psc, :JupynvimConnect aws, then :JupynvimRecover, then :w",
}
local JOIN_THREE = {
  [68] = "jupynvim: backends down, 3 copies saved; :JupynvimRecover, then :w",
  [78] = "jupynvim: psc, aws, bridges2 down, 3 copies saved; :JupynvimRecover, then :w",
  [108] = "jupynvim: psc, aws, bridges2 down, 3 copies were saved (paths in lua.log); :JupynvimRecover, then :w",
  [188] = "jupynvim: psc, aws, bridges2 down, 3 copies were saved (paths in lua.log); :JupynvimConnect psc, :JupynvimConnect aws, :JupynvimUseJob bridges2 <jobid>, then :JupynvimRecover, then :w",
}
case("G40c the lines kept in one write are one message that fits", function()
  reset_world()
  need("G40c the pieces exist", type(J._fit_said) == "function" and type(J._write_enter) == "function" and
    type(J._write_leave) == "function" and type(J._show_said) == "function")
  local function width(s) return vim.api.nvim_strwidth(s) end
  local n_copy = 0
  -- the whole line of a copy on alias `a` (a new path each time), registered
  -- with its forms as the code registers it
  local function copy_line(a, slurm)
    n_copy = n_copy + 1
    local key = slurm and "remote_copy_slurm" or "remote_copy"
    local copy = COPY_HOME:gsub("train", "train" .. n_copy)
    local whole = whole_of(key, a, nil, copy)
    J._forms_of(whole, forms_of_family(key, a, nil, copy))
    return whole
  end
  local function exact(name, msgs, table_of)
    for room, want in pairs(table_of) do
      local got = J._fit_said(msgs, room)
      chk(("G40c %s at %d cells is the exact line"):format(name, room), got == want, got .. " / " .. want)
    end
  end
  -- the copies
  local psc2 = { copy_line("psc"), copy_line("psc") }
  exact("two copies on psc", psc2, JOIN_PSC)
  exact("two copies on psc in a Slurm job", { copy_line("psc", true), copy_line("psc", true) }, JOIN_PSC_SLURM)
  local two = { copy_line("psc"), copy_line("aws") }
  exact("a copy on psc and one on aws", two, JOIN_PSC_AWS)
  exact("copies on psc, aws and a Slurm alias", { copy_line("psc"), copy_line("aws"), copy_line("bridges2", true) }, JOIN_THREE)
  local long = ("x"):rep(40)
  chk("G40c two copies on a 40 byte alias at 68 cells say the backend is down",
    J._fit_said({ copy_line(long), copy_line(long) }, 68) == "jupynvim: backend down, 2 copies saved; :JupynvimRecover, then :w",
    J._fit_said({ copy_line(long), copy_line(long) }, 68))
  local twelve = {}
  for i = 1, 12 do twelve[i] = copy_line("psc") end
  chk("G40c twelve copies on psc at 68 cells are counted",
    J._fit_said(twelve, 68) == "jupynvim: psc down, 12 copies were saved; :JupynvimRecover, then :w", J._fit_said(twelve, 68))
  chk("G40c three copies of two aliases name each alias once",
    J._fit_said({ copy_line("psc"), copy_line("aws"), copy_line("psc") }, 78) ==
      "jupynvim: psc, aws down, 3 copies were saved; :JupynvimRecover, then :w",
    J._fit_said({ copy_line("psc"), copy_line("aws"), copy_line("psc") }, 78))
  -- one line is that line's own fit
  local one = copy_line("psc")
  local same = {}
  for room = 8, 200 do
    if J._fit_said({ one }, room) ~= J._fit_own(one, room) then same[#same + 1] = room end
  end
  chk("G40c one line is fitted as that line alone, rooms 8 to 200", #same == 0, table.concat(same, ","))
  -- a mix: the first line with how many more are in the log, while a form of
  -- it fits whole with that; else where the lines are
  local unread = J._unread_file_text()
  local failed = "jupynvim: save failed: the state folder is full; " .. ("x"):rep(60)
  local copy = copy_line("psc")
  exact("a copy, then a refused write", { copy, unread }, {
    [118] = "jupynvim: psc down, a copy was saved; :JupynvimConnect psc, then :JupynvimRecover, then :w (+1 more in lua.log)",
    [108] = "jupynvim: psc down, a copy was saved; :JupynvimConnect psc, then :JupynvimRecover, then :w (+1 in lua.log)",
    [98] = "jupynvim: psc down, a copy was saved (path in lua.log); :JupynvimRecover, then :w (+1 in lua.log)",
    [88] = "jupynvim: psc down, a copy was saved; :JupynvimRecover, then :w (+1 more in lua.log)",
    [79] = "jupynvim: psc down, a copy was saved; :JupynvimRecover, then :w (+1 in lua.log)",
    [78] = "jupynvim: 2 errors in this write; the lines are in lua.log",
    [68] = "jupynvim: 2 errors in this write; the lines are in lua.log",
    [51] = "jupynvim: 2 write errors; see lua.log",
    [30] = "jupynvim: 2 write errors; s...",
  })
  exact("a refused write, then a copy", { unread, copy }, {
    [108] = "jupynvim: the file on disk could not be read, and is not this notebook; :w! writes over it (+1 in lua.log)",
    [88] = "jupynvim: the file on disk could not be read; :w! writes over it (+1 more in lua.log)",
    [78] = "jupynvim: file on disk not read; :w! writes over it (+1 more in lua.log)",
    [68] = "jupynvim: file on disk not read; :w! writes over it (+1 in lua.log)",
    [61] = "jupynvim: 2 errors in this write; the lines are in lua.log",
  })
  exact("a failed save, then a copy", { failed, copy }, {
    [138] = failed .. " (+1 more in lua.log)",
    [128] = failed .. " (+1 in lua.log)",
    [108] = "jupynvim: save failed: the state folder is full (+1 more in lua.log)",
    [68] = "jupynvim: save failed: the state folder is full (+1 more in lua.log)",
    [61] = "jupynvim: save failed: the state fold... (+1 more in lua.log)",
    [60] = "jupynvim: 2 errors in this write; the lines are in lua.log",
  })
  exact("a copy, a refused write and a failed save", { copy, unread, failed }, {
    [118] = "jupynvim: psc down, a copy was saved; :JupynvimConnect psc, then :JupynvimRecover, then :w (+2 more in lua.log)",
    [68] = "jupynvim: 3 errors in this write; the lines are in lua.log",
  })
  -- a first line whose form carries a reason: the count follows the form
  local reasoned = "G40c a line with a reason (it is long enough to be cut where the room is small). :JupynvimRecover"
  J._forms_of(reasoned, { { "G40c a line with a reason", "it is long enough to be cut where the room is small", ". :JupynvimRecover" },
    "G40c a line; :JupynvimRecover" })
  exact("a line with a reason, then a copy", { reasoned, copy }, {
    [118] = reasoned .. " (+1 more in lua.log)",
    [90] = "G40c a line with a reason (it is long enough to...). :JupynvimRecover (+1 more in lua.log)",
    [68] = "G40c a line with a reason. :JupynvimRecover (+1 more in lua.log)",
    [51] = "G40c a line; :JupynvimRecover (+1 more in lua.log)",
  })
  -- every room: within the room, whole characters, and from the tightest
  -- form up the copies name their way back
  local wide_a = "\u{8A08}\u{7B97}"
  local sets = {
    { name = "two copies on psc", msgs = psc2, tight = 51, names = { ":JupynvimRecover", ":w" } },
    { name = "psc and aws", msgs = two, tight = 51, names = { ":JupynvimRecover", ":w" } },
    { name = "two copies on a wide alias", msgs = { copy_line(wide_a), copy_line(wide_a) }, tight = 51, names = { ":JupynvimRecover", ":w" } },
    { name = "a 40 byte alias and psc", msgs = { copy_line(long), copy_line("psc") }, tight = 51, names = { ":JupynvimRecover", ":w" } },
    { name = "a copy and a refused write", msgs = { copy, unread }, tight = 37, names = { "lua.log" } },
    { name = "a refused write and a copy", msgs = { unread, copy }, tight = 37, names = { "lua.log" } },
    { name = "a failed save and a copy", msgs = { failed, copy }, tight = 37, names = { "lua.log" } },
  }
  local bad, n = {}, 0
  for _, set in ipairs(sets) do
    for room = 8, 200 do
      n = n + 1
      local got = J._fit_said(set.msgs, room)
      if width(got) > room or not valid_utf8(got) or got == "" then
        bad[#bad + 1] = ("%s room %d: width %d"):format(set.name, room, width(got))
      elseif room >= set.tight then
        for _, word in ipairs(set.names) do
          if not got:find(word, 1, true) then bad[#bad + 1] = ("%s room %d: no %s in %q"):format(set.name, room, word, got) end
        end
        if got:sub(-3) == "..." then bad[#bad + 1] = ("%s room %d: cut: %q"):format(set.name, room, got) end
      elseif got:sub(-3) ~= "..." then
        bad[#bad + 1] = ("%s room %d: below the tightest form, no mark: %q"):format(set.name, room, got)
      end
    end
  end
  chk(("G40c %d fits (7 sets of lines, rooms 8 to 200): within the room, whole characters, never cut from the tightest form up"):format(n),
    #bad == 0, table.concat(bad, " | "):sub(1, 600))

  -- the showing. `said` runs one write that says `msgs` at ERROR and gives the
  -- ERRORs the harness's recorder (Neovim's own) got after it
  local function say_in_write(msgs)
    J._write_enter()
    for _, m in ipairs(msgs) do J._say_own(m, ERROR) end
    J._write_leave()
  end
  local function said(msgs)
    local n0 = #notes
    say_in_write(msgs)
    local inside = #level_since(n0, ERROR)
    H.wait(300)
    return level_since(n0, ERROR), inside
  end
  local saved = vim.notify
  local ok, err = pcall(function()
    set_room(120)
    local l0 = size_of(LUALOG)
    local errs, inside = said(two)
    chk("G40c two aliases at 120 columns: nothing inside the write, then one ERROR, the exact line",
      inside == 0 and #errs == 1 and errs[1] == JOIN_PSC_AWS[108], inside .. " " .. table.concat(errs, " | "))
    chk("G40c two aliases: the Lua log has each whole line",
      count_lines(log_from(l0), two[1]) == 1 and count_lines(log_from(l0), two[2]) == 1, log_from(l0):sub(-300))
    set_room(80)
    errs = said(two)
    chk("G40c two aliases at 80 columns: one ERROR, the exact line", #errs == 1 and errs[1] == JOIN_PSC_AWS[68],
      table.concat(errs, " | "))
    errs = said(psc2)
    chk("G40c two copies of one alias at 80 columns: one ERROR, the exact line", #errs == 1 and errs[1] == JOIN_PSC[68],
      table.concat(errs, " | "))
    set_room(80, true, false, 2)
    errs = said(psc2)
    chk("G40c two copies of one alias at 80 columns and 'cmdheight' 2 (148 cells): one ERROR, the exact line",
      #errs == 1 and errs[1] == JOIN_PSC[118], table.concat(errs, " | "))
    set_room(80, true, true)
    errs = said(psc2)
    chk("G40c two copies of one alias, the ruler in the command line (51 cells): one ERROR, the exact line",
      #errs == 1 and errs[1] == JOIN_PSC[51], table.concat(errs, " | "))
    set_room(80)
    -- a line said twice (two notebooks a failed :e! left unread) is one line, as it is
    errs = said({ unread, unread })
    chk("G40c the same line twice is that line, once", #errs == 1 and errs[1] == EXACT_MORE.unread_file[68], table.concat(errs, " | "))
    errs = said({ unread, copy, unread })
    chk("G40c a line said twice counts once among the others",
      #errs == 1 and errs[1] == "jupynvim: file on disk not read; :w! writes over it (+1 in lua.log)", table.concat(errs, " | "))
    errs = said({ copy })
    chk("G40c one copy is its own line", #errs == 1 and errs[1] == EXACT_PSC.remote_copy[68], table.concat(errs, " | "))
    errs = said({ failed, copy })
    chk("G40c a failed save and a copy at 80 columns: one ERROR, the exact line",
      #errs == 1 and errs[1] == "jupynvim: save failed: the state folder is full (+1 more in lua.log)", table.concat(errs, " | "))
    -- a write inside a write: shown when the outer one ends
    local n0 = #notes
    J._write_enter()
    say_in_write(two)
    H.wait(300)
    local early = #level_since(n0, ERROR)
    J._write_leave()
    H.wait(300)
    chk("G40c lines kept by a write inside a write are shown when the outer write ends, once",
      early == 0 and #level_since(n0, ERROR) == 1, early .. " " .. #level_since(n0, ERROR))
    -- a WARN said during the write is shown at once; the kept lines after it
    n0 = #notes
    J._write_enter()
    J._say_own(T("kernel_lost", "SIGKILL"), WARN)
    local warned = #level_since(n0, WARN)
    J._say_own(two[1], ERROR)
    J._say_own(two[2], ERROR)
    J._write_leave()
    H.wait(300)
    chk("G40c a WARN said in the write is shown at once, the kept lines as one ERROR after it",
      warned == 1 and #level_since(n0, WARN) == 1 and #level_since(n0, ERROR) == 1 and
      level_since(n0, ERROR)[1] == JOIN_PSC_AWS[68], warned .. " " .. bad_since(n0))

    -- the kinds of vim.notify. A filter of the config around Neovim's own, and
    -- vim.schedule_wrap of it: one fitted line
    local nv = saved
    vim.notify = function(msg, ...)
      if tostring(msg):match("offset_encodings") then return end
      return nv(msg, ...)
    end
    errs = said(two)
    chk("G40c a filter around Neovim's own: one ERROR, the exact line", #errs == 1 and errs[1] == JOIN_PSC_AWS[68],
      table.concat(errs, " | "))
    vim.notify = vim.schedule_wrap(nv)
    errs = said(two)
    chk("G40c vim.schedule_wrap of Neovim's own: one ERROR, the exact line", #errs == 1 and errs[1] == JOIN_PSC_AWS[68],
      table.concat(errs, " | "))
    -- a notifier plugin: each whole line, and no fit is made
    local rec = {}
    local real_fit, fits = J._fit_forms, 0
    J._fit_forms = function(...) fits = fits + 1; return real_fit(...) end
    vim.notify = load("local rec = ...; return function(msg, level) rec[#rec + 1] = msg end",
      "@/home/user/.local/share/nvim/lazy/snacks.nvim/lua/snacks/notifier/init.lua")(rec)
    say_in_write({ copy, unread, failed })
    H.wait(300)
    J._fit_forms = real_fit
    chk("G40c a notifier plugin gets each whole line, in the order said",
      #rec == 3 and rec[1] == copy and rec[2] == unread and rec[3] == failed, #rec .. " " .. tostring(rec[1]))
    chk("G40c a notifier plugin: no form is looked for", fits == 0, tostring(fits))
    -- a filter that reaches Neovim's notify through a global: the lines that
    -- reach vim.api.nvim_echo are shown there as one fitted line
    local function own_shown()
      local t = {}
      for _, l in ipairs(vim.split(vim.fn.execute("messages"), "\n", { plain = true })) do
        if l ~= "" then t[#t + 1] = l end
      end
      return t
    end
    local echo0 = vim.api.nvim_echo
    local function nvim_like(msg, level)
      vim.api.nvim_echo({ { msg, level == WARN and "WarningMsg" or nil } }, true, { err = level == ERROR })
    end
    _G.__g40c_nvim = nvim_like
    vim.notify = function(msg, ...) return _G.__g40c_nvim(msg, ...) end
    vim.cmd("messages clear")
    -- what reaches Neovim's own nvim_echo, recorded under the editor's wrapper
    local echoed = {}
    local function echo_rec(chunks, history, opts)
      echoed[#echoed + 1] = { chunks = chunks, history = history, opts = opts }
      return echo0(chunks, history, opts)
    end
    vim.api.nvim_echo = echo_rec
    say_in_write(two)
    H.wait(300)
    local shown = own_shown()
    chk("G40c a filter through a global: the message area gets one line, the exact line",
      #shown == 1 and shown[1] == JOIN_PSC_AWS[68], table.concat(shown, " | "))
    chk("G40c a filter through a global: nvim_echo is what it was again", vim.api.nvim_echo == echo_rec)
    vim.api.nvim_echo = echo0
    local e = echoed[1] or {}
    chk("G40c a filter through a global: the one line is echoed as the filter's lines were (one chunk, kept in the messages, an error)",
      #echoed == 1 and type(e.chunks) == "table" and #e.chunks == 1 and e.chunks[1][2] == nil and e.history == true and
      type(e.opts) == "table" and e.opts.err == true, vim.inspect(echoed):sub(1, 300))
    -- the same at WARN's highlight, were the lines shown with one
    _G.__g40c_nvim = function(msg) vim.api.nvim_echo({ { msg, "WarningMsg" } }, true, {}) end
    echoed = {}
    vim.api.nvim_echo = echo_rec
    say_in_write(two)
    H.wait(300)
    vim.api.nvim_echo = echo0
    e = echoed[1] or {}
    chk("G40c a filter through a global: the one line keeps the highlight the lines came with",
      #echoed == 1 and e.chunks[1][1] == JOIN_PSC_AWS[68] and e.chunks[1][2] == "WarningMsg" and e.opts.err == nil,
      vim.inspect(echoed):sub(1, 300))
    _G.__g40c_nvim = nvim_like
    -- a failed save and a copy: the room is the message area's
    vim.cmd("messages clear")
    say_in_write({ failed, copy })
    H.wait(300)
    shown = own_shown()
    chk("G40c a filter through a global, a failed save and a copy: the exact line",
      #shown == 1 and shown[1] == "jupynvim: save failed: the state folder is full (+1 more in lua.log)", table.concat(shown, " | "))
    -- the filter drops one of the lines: the other is fitted as that line alone
    vim.notify = function(msg, ...)
      if msg == two[2] then return end
      return _G.__g40c_nvim(msg, ...)
    end
    vim.cmd("messages clear")
    say_in_write(two)
    H.wait(300)
    shown = own_shown()
    chk("G40c a filter that drops one of two lines: the other, fitted alone",
      #shown == 1 and shown[1] == J._fit_own(two[1], 68) and shown[1] == EXACT_PSC.remote_copy[68], table.concat(shown, " | "))
    -- a line of the filter's own in the same call is left as it is
    local own_line = "G40c a line of the filter's own, wider than the message area at 80 columns; " .. ("x"):rep(40)
    vim.notify = function(msg, ...)
      if msg == two[1] then vim.api.nvim_echo({ { own_line } }, true, {}) end
      return _G.__g40c_nvim(msg, ...)
    end
    vim.cmd("messages clear")
    say_in_write(two)
    H.wait(300)
    shown = own_shown()
    chk("G40c a filter that shows a line of its own: that line whole, then the one fitted line",
      #shown == 2 and shown[1] == own_line and shown[2] == JOIN_PSC_AWS[68], table.concat(shown, " | "))
    -- a line that reaches the message area twice is shown once
    vim.notify = function(msg, ...)
      _G.__g40c_nvim(msg, ...)
      return _G.__g40c_nvim(msg, ...)
    end
    vim.cmd("messages clear")
    say_in_write(two)
    H.wait(300)
    shown = own_shown()
    chk("G40c a filter that passes each line on twice: one line", #shown == 1 and shown[1] == JOIN_PSC_AWS[68],
      table.concat(shown, " | "))
    -- a message of two chunks that starts with a kept line is not that line
    -- alone: it is left as it is
    vim.notify = function(msg) vim.api.nvim_echo({ { msg }, { " [more]" } }, true, {}) end
    vim.cmd("messages clear")
    say_in_write(two)
    H.wait(300)
    shown = own_shown()
    chk("G40c a filter that echoes a kept line with a chunk after it: both messages as they are",
      #shown == 2 and shown[1] == two[1] .. " [more]" and shown[2] == two[2] .. " [more]", table.concat(shown, " | "):sub(1, 300))
    -- an echo that is not a list of chunks, or whose chunk is not one, fails
    -- with Neovim's own error
    local why = {}
    vim.notify = function(msg)
      if msg ~= two[1] then return end
      local _, e1 = pcall(vim.api.nvim_echo, 42, true, {})
      local _, e2 = pcall(vim.api.nvim_echo, { 42 }, true, {})
      local _, w1 = pcall(echo0, 42, true, {})
      local _, w2 = pcall(echo0, { 42 }, true, {})
      why = { e1, e2, w1, w2 }
    end
    say_in_write(two)
    H.wait(300)
    chk("G40c an echo with no list of chunks fails as Neovim's own does", why[1] ~= nil and why[1] == why[3],
      tostring(why[1]) .. " / " .. tostring(why[3]))
    chk("G40c an echo whose chunk is not a list fails as Neovim's own does", why[2] ~= nil and why[2] == why[4],
      tostring(why[2]) .. " / " .. tostring(why[4]))
    -- a notifier that raises on each line: every line still goes out, the
    -- first error goes on, and nvim_echo is put back
    local got = {}
    vim.notify = function(msg)
      got[#got + 1] = msg
      _G.__g40c_nvim(msg, ERROR)
      error("G40c the notifier failed " .. #got, 0)
    end
    vim.cmd("messages clear")
    J._write_enter()
    J._say_own(two[1], ERROR)
    J._say_own(two[2], ERROR)
    J._write_depth = 0
    local rok, rerr = pcall(J._show_said)
    shown = own_shown()
    chk("G40c a notifier that raises on each of two lines: the first error goes on, both lines went out, one line is shown",
      not rok and rerr == "G40c the notifier failed 1" and #got == 2 and #shown == 1 and shown[1] == JOIN_PSC_AWS[68],
      tostring(rerr) .. " " .. #got .. " " .. table.concat(shown, " | "))
    chk("G40c a notifier that raises: vim.api.nvim_echo is Neovim's own again, nothing is kept",
      vim.api.nvim_echo == echo0 and #J._said_in_write == 0)
    -- a notifier that puts its own function in place of nvim_echo keeps it
    local theirs = function(...) return echo0(...) end
    vim.notify = function(msg, ...) vim.api.nvim_echo = theirs; return nvim_like(msg, ...) end
    say_in_write(two)
    H.wait(300)
    chk("G40c a function another put in place of nvim_echo during the showing stays there", vim.api.nvim_echo == theirs)
    vim.api.nvim_echo = echo0
    _G.__g40c_nvim = nil
  end)
  vim.notify = saved
  J._write_depth, J._said_in_write = 0, {}
  set_room_back()
  chk("G40c the rounds ran", ok, tostring(err))
  reset_world()
end)

-- ── G41 to G43: the names an exit of a remote backend is shown with ─────────
-- An ssh session that ends by a signal (the OOM killer taking the session's
-- scope, `kill -9 -- -<pgid>`) reaches the editor as the ssh client's 255, and
-- a Slurm step that runs out of memory as srun's 253. Neither is a code the
-- user can read, so the editor names what they stand for (J._exit_reason): 255
-- on a remote alias is a lost session or connection (a connection that failed
-- when the backend never answered), 253 on an alias that runs under srun is
-- out of memory (SIGKILL). Every other code stays code=N with the backend's
-- last stderr line, a signal is named by itself, and 255 or 253 anywhere else
-- stay codes. The wrapper of the remote command keeps a record of its
-- session under $XDG_STATE_HOME/jupynvim/exits (J._exit_token names the
-- file), and the next wrapper of the token prints how that session ended,
-- which J._prev_exit turns into the name the first line could not have.

-- the editor's token for the alias fake ("no-token" on a tree that has none)
local function token_of()
  local ok, t = pcall(function() return J._exit_token("fake") end)
  return ok and t or "no-token"
end

local function pgid_of(pid)
  return tonumber(vim.trim(vim.fn.system({ "ps", "-o", "pgid=", "-p", tostring(pid) })))
end

-- Whether any of the notebook's notices, the notifies since n0 or the Lua log
-- since l0 shows code=255 (or code=253 when asked).
local function shows_code(nb, n0, l0, what)
  local said = table.concat(nb._notice_log or {}, " | ") .. " | " .. all_since(n0) .. " | " .. log_from(l0)
  return said:find(what or "code=255", 1, true) ~= nil
end

-- Every line of the notice log that holds `what`.
local function notices_with(nb, what)
  local t = {}
  for _, l in ipairs(nb._notice_log or {}) do
    if l:find(what, 1, true) then t[#t + 1] = l end
  end
  return t
end

-- G41: J._exit_reason and J._prev_exit with no process.
--
-- A row is { name, alias kind, heard, code, signal, reason }: the kinds are
-- remote (an alias with no Slurm), slurm (a job from :JupynvimUseJob), profile
-- (a profile with a `slurm` string) and local.
local SIGNUM = {}
for _, name in ipairs({ "SIGHUP", "SIGINT", "SIGQUIT", "SIGILL", "SIGTRAP", "SIGABRT", "SIGFPE", "SIGKILL", "SIGBUS",
  "SIGSEGV", "SIGPIPE", "SIGALRM", "SIGTERM" }) do
  SIGNUM[name] = vim.uv.constants and vim.uv.constants[name] or nil
end
-- the numbers a Linux shell adds 128 to
local LINUX = { SIGHUP = 1, SIGINT = 2, SIGQUIT = 3, SIGILL = 4, SIGTRAP = 5, SIGABRT = 6, SIGBUS = 7, SIGFPE = 8,
  SIGKILL = 9, SIGSEGV = 11, SIGPIPE = 13, SIGALRM = 14, SIGTERM = 15 }

local G41_ROWS = {
  { "255 heard", "remote", true, 255, 0, "session or connection lost" },
  { "255 never answered", "remote", false, 255, 0, "connection failed" },
  { "255 heard under Slurm", "slurm", true, 255, 0, "session or connection lost" },
  { "255 never answered under Slurm", "slurm", false, 255, 0, "connection failed" },
  { "255 heard, a profile's slurm string", "profile", true, 255, 0, "session or connection lost" },
  { "253 under Slurm, heard", "slurm", true, 253, 0, "out of memory (SIGKILL)" },
  { "253 under Slurm, never answered", "slurm", false, 253, 0, "out of memory (SIGKILL)" },
  { "253 under a profile's slurm string", "profile", true, 253, 0, "out of memory (SIGKILL)" },
  { "253 without Slurm", "remote", true, 253, 0, "code=253" },
  { "253 without Slurm, never answered", "remote", false, 253, 0, "code=253" },
  { "253 local", "local", true, 253, 0, "code=253" },
  { "255 local", "local", true, 255, 0, "code=255" },
  { "255 local, never answered", "local", false, 255, 0, "code=255" },
  { "255 with no alias", "nil", true, 255, 0, "code=255" },
  { "sighup code", "remote", true, 129, 0, "SIGHUP" },
  { "sigint code", "remote", true, 130, 0, "SIGINT" },
  { "sigterm code", "remote", true, 143, 0, "SIGTERM" },
  { "sigkill code", "remote", true, 137, 0, "SIGKILL" },
  { "sigpipe code", "remote", true, 141, 0, "SIGPIPE" },
  { "sighup signal", "remote", true, 0, "SIGHUP", "SIGHUP" },
  { "sigint signal", "remote", true, 0, "SIGINT", "SIGINT" },
  { "sigterm signal", "remote", true, 0, "SIGTERM", "SIGTERM" },
  { "sigkill signal", "remote", true, 0, "SIGKILL", "SIGKILL" },
  { "sigkill signal under Slurm", "slurm", true, 0, "SIGKILL", "SIGKILL" },
  { "sigkill signal, never answered", "remote", false, 0, "SIGKILL", "SIGKILL" },
  { "sigpipe signal", "remote", true, 0, "SIGPIPE", "SIGPIPE" },
  { "sigquit signal", "remote", true, 0, "SIGQUIT", "SIGQUIT" },
  { "sigquit code", "remote", true, 131, 0, "SIGQUIT" },
  { "sigtrap signal", "remote", true, 0, "SIGTRAP", "SIGTRAP" },
  { "sigtrap code", "remote", true, 133, 0, "SIGTRAP" },
  { "sigalrm signal", "remote", true, 0, "SIGALRM", "SIGALRM" },
  { "sigalrm code", "remote", true, 142, 0, "SIGALRM" },
  { "sigterm signal, local", "local", true, 0, "SIGTERM", "SIGTERM" },
  { "sigkill signal, local", "local", true, 0, "SIGKILL", "SIGKILL" },
  { "code 1", "remote", true, 1, 0, "code=1" },
  { "code 1, never answered", "remote", false, 1, 0, "code=1" },
  { "code 1 under Slurm", "slurm", false, 1, 0, "code=1" },
  { "code 127, the backend or srun missing", "remote", false, 127, 0, "code=127" },
  { "code 126, not executable", "remote", false, 126, 0, "code=126" },
  { "code 127 under Slurm", "slurm", false, 127, 0, "code=127" },
  { "a custom transport code", "remote", false, 42, 0, "code=42" },
  { "a custom transport code, heard", "remote", true, 42, 0, "code=42" },
  { "code 0", "remote", true, 0, 0, "code=0" },
  { "code 254", "remote", true, 254, 0, "code=254" },
  { "code 252 under Slurm", "slurm", true, 252, 0, "code=252" },
  { "code 128", "remote", true, 128, 0, "code=128" },
  { "code 160", "remote", true, 160, 0, "code=160" },
}
-- the crash signals, as rows only: none is ever sent to a process (a crash of
-- a process in an app bundle raises a dialog on the user's screen)
for _, name in ipairs({ "SIGSEGV", "SIGBUS", "SIGABRT", "SIGILL", "SIGFPE" }) do
  local n = SIGNUM[name]
  if n then
    G41_ROWS[#G41_ROWS + 1] = { name .. " signal", "local", true, 0, n, name }
    G41_ROWS[#G41_ROWS + 1] = { name .. " signal, remote", "remote", true, 0, n, name }
  end
  G41_ROWS[#G41_ROWS + 1] = { name .. " code of a Linux shell", "remote", true, 128 + LINUX[name], 0, name }
end

case("G41 exit names", function()
  reset_world()
  local cache0, remote0 = J._slurm_cache, J.config.remote
  local ok, err = pcall(function()
    J.config.remote = { fake = { host = "fake-host" }, prof = { host = "fake-host", slurm = "srun -p GPU-shared" } }
    J._slurm_cache = { job = "srun --jobid=5 --overlap --unbuffered" }
    J.config.remote.job = { host = "fake-host" }
    local aliases = { remote = "fake", slurm = "job", profile = "prof", ["local"] = "local" }
    local function exit_reason(...)
      if type(J._exit_reason) ~= "function" then return "no J._exit_reason" end
      local ok2, r2 = pcall(J._exit_reason, ...)
      return ok2 and r2 or ("raised: " .. tostring(r2))
    end
    local function prev_exit(...)
      if type(J._prev_exit) ~= "function" then return false, "no J._prev_exit" end
      return pcall(J._prev_exit, ...)
    end
    for _, r in ipairs(G41_ROWS) do
      local name, kind, heard, code, signal, want = unpack(r)
      -- a row names a signal by its name (looked up here) or by its number
      local num = type(signal) == "string" and SIGNUM[signal] or signal
      local alias = aliases[kind]
      local got = exit_reason({ heard = heard }, alias, code, num)
      chk("G41 " .. name .. ": " .. want, got == want, tostring(got))
    end

    -- the local backend's reason is rpc.lua's own for everything else
    for _, c in ipairs({ 0, 1, 2, 3, 126, 127, 128, 129, 143, 255 }) do
      chk("G41 a local exit with code " .. c .. " is RPC.exit_reason's", exit_reason({ heard = true }, "local", c, 0) ==
        require("jupynvim.rpc").exit_reason(c, 0))
    end
    chk("G41 a table with no heard key is not heard", exit_reason({}, "fake", 255, 0) == "connection failed")

    -- the editor's token of an alias: hex digits (a file name and a word of
    -- the remote command), kept for the alias, another for another alias
    do
      local keep = J._exit_tokens
      J._exit_tokens = {}
      local ta, tb = J._exit_token("a"), J._exit_token("b")
      chk("G41 a token is hex digits, 16 or more", ta:match("^%x+$") ~= nil and #ta >= 16, ta)
      chk("G41 the token of an alias is kept", J._exit_token("a") == ta, ta)
      chk("G41 another alias has another token", tb ~= ta and tb:match("^%x+$") ~= nil, ta .. " / " .. tb)
      J._exit_tokens = keep
    end

    -- J._prev_exit: the exit before this start was a kill or an OOM kill
    local function rec(refine, alias, reason)
      return { alias = alias or "fake", code = 255, signal = 0, reason = reason or "session or connection lost", refine = refine }
    end
    local l0 = size_of(LUALOG)
    J._last_exit = rec(true)
    prev_exit("fake", {}, "killed", "123")
    chk("G41 killed names SIGKILL", J._last_exit.reason == "SIGKILL" and not J._last_exit.refine, vim.inspect(J._last_exit))
    chk("G41 the Lua log has the signal once", count_lines(log_from(l0), "jupynvim-core (fake) exited (SIGKILL)") == 1,
      log_from(l0))
    prev_exit("fake", {}, "oom", "123")
    chk("G41 a second call changes nothing", J._last_exit.reason == "SIGKILL" and not J._last_exit.refine and
      count_lines(log_from(l0), "exited (") == 1, vim.inspect(J._last_exit) .. " / " .. log_from(l0))
    J._last_exit = rec(true)
    local l1 = size_of(LUALOG)
    prev_exit("fake", {}, "oom", "123")
    chk("G41 oom names out of memory (SIGKILL)", J._last_exit.reason == "out of memory (SIGKILL)" and not J._last_exit.refine,
      vim.inspect(J._last_exit))
    chk("G41 the Lua log has the OOM name once", count_lines(log_from(l1), "jupynvim-core (fake) exited (out of memory (SIGKILL))") == 1,
      log_from(l1))
    for _, state in ipairs({ "alive", "elsewhere", "run", "weird", "", "KILLED" }) do
      J._last_exit = rec(true)
      local l2 = size_of(LUALOG)
      prev_exit("fake", {}, state, "9")
      chk("G41 " .. (state == "" and "an empty state" or state) .. " changes no name and clears the refinement",
        J._last_exit.reason == "session or connection lost" and not J._last_exit.refine and
        count_lines(log_from(l2), "exited (") == 0, vim.inspect(J._last_exit) .. " / " .. log_from(l2))
    end
    -- another alias, an exit that is already final and no exit at all
    J._last_exit = rec(true, "other")
    prev_exit("fake", {}, "killed", "1")
    chk("G41 another alias's exit is left as it is", J._last_exit.reason == "session or connection lost" and
      J._last_exit.refine == true, vim.inspect(J._last_exit))
    J._last_exit = rec(nil, "fake", "SIGKILL")
    local l3 = size_of(LUALOG)
    prev_exit("fake", {}, "oom", "1")
    chk("G41 an exit with no refinement due keeps its name and logs nothing", J._last_exit.reason == "SIGKILL" and
      count_lines(log_from(l3), "exited (") == 0, vim.inspect(J._last_exit) .. " / " .. log_from(l3))
    J._last_exit = rec(false)
    prev_exit("fake", {}, "killed", "1")
    chk("G41 refine false is no refinement due", J._last_exit.reason == "session or connection lost", vim.inspect(J._last_exit))
    J._last_exit = nil
    chk("G41 no exit seen: nothing to refine, no error", prev_exit("fake", {}, "killed", "1"))

    -- the notices: only a notebook of the alias that still shows the exit's own
    -- line is renamed (plain tables stand in for notebooks here: the walk reads
    -- their notice and detached state, and a notebook with no buffer shows no
    -- winbar)
    do
      local Notebook = require("jupynvim.notebook")
      local own = T("restarting", "session or connection lost")
      local function fake_nb(buf, alias, text, kind)
        return { buf = buf, detached = { alias = alias, reason = "session or connection lost", crashed = true },
          notice = { kind = kind or "restarting", text = text }, _notice_log = {} }
      end
      local reg = Notebook.all()
      local nbs = {
        mine = fake_nb(990001, "fake", own),
        mine2 = fake_nb(990002, "fake", own),
        other = fake_nb(990003, "other", own),
        later = fake_nb(990004, "fake", T("restarting_stop"), "restarting"),
        guarded = fake_nb(990005, "fake", "jupynvim: the backend keeps crashing", "blocked"),
        restored = fake_nb(990006, "fake", T("restored_kernel"), "restored"),
      }
      local saved = {}
      for _, nb in pairs(nbs) do saved[nb.buf] = reg[nb.buf]; reg[nb.buf] = nb end
      local ok2, err2 = pcall(function()
        J._last_exit = rec(true)
        prev_exit("fake", {}, "killed", "123")
        local want = T("restarting", "SIGKILL")
        chk("G41 the notice of each notebook of the alias that shows the exit's line is renamed",
          nbs.mine.notice.text == want and nbs.mine2.notice.text == want and nbs.mine.notice.kind == "restarting" and
          nbs.mine._notice_log[#nbs.mine._notice_log] == want and #nbs.mine._notice_log == 1 and nbs.mine2._notice_log[1] == want,
          vim.inspect({ nbs.mine.notice, nbs.mine._notice_log }))
        chk("G41 and so is its detached reason", nbs.mine.detached.reason == "SIGKILL" and nbs.mine2.detached.reason == "SIGKILL",
          vim.inspect(nbs.mine.detached))
        chk("G41 another alias's notebook with the same line is left as it was",
          nbs.other.notice.text == own and #nbs.other._notice_log == 0 and nbs.other.detached.reason == "session or connection lost",
          vim.inspect(nbs.other))
        chk("G41 a later line (a recover's, the guard's, the restored one) is left as it was",
          nbs.later.notice.text == T("restarting_stop") and nbs.guarded.notice.text == "jupynvim: the backend keeps crashing" and
          nbs.restored.notice.text == T("restored_kernel") and #nbs.later._notice_log == 0 and #nbs.guarded._notice_log == 0 and
          #nbs.restored._notice_log == 0, vim.inspect({ nbs.later.notice, nbs.guarded.notice, nbs.restored.notice }))
        -- oom: the same walk with its own name
        for _, nb in pairs(nbs) do
          if nb.buf == 990001 then nb.notice = { kind = "restarting", text = own }; nb._notice_log = {} end
        end
        J._last_exit = rec(true)
        prev_exit("fake", {}, "oom", "123")
        chk("G41 oom is named in the notice too", nbs.mine.notice.text == T("restarting", "out of memory (SIGKILL)"),
          vim.inspect(nbs.mine.notice))
        -- a state that changes no name changes no notice
        for _, nb in pairs(nbs) do
          if nb.buf == 990001 then nb.notice = { kind = "restarting", text = own }; nb._notice_log = {} end
        end
        J._last_exit = rec(true)
        prev_exit("fake", {}, "alive", "123")
        chk("G41 alive leaves the notice", nbs.mine.notice.text == own and #nbs.mine._notice_log == 0, vim.inspect(nbs.mine.notice))
      end)
      for buf, was in pairs(saved) do reg[buf] = was end
      for _, nb in pairs(nbs) do reg[nb.buf] = nil end
      J._last_exit = nil
      if not ok2 then error(err2, 0) end
    end
  end)
  J._slurm_cache, J.config.remote = cache0, remote0
  J._last_exit = nil
  chk("G41 the rows ran", ok, tostring(err))
  reset_world()
end)

-- G41 b: what a backend that exits shows, at each row of the table that a
-- process can make (nothing is sent but SIGKILL to the editor's own backend):
-- the notice of a respawn that fails, with the backend's last stderr line.
case("G41b a respawn that fails shows the name and the stderr line", function()
  local cache0 = J._slurm_cache
  local ok, err = pcall(function()
    local rows = {
      { "code 1", "remote", 1, "srun: error: Unable to confirm allocation for job 7: Invalid job id specified", "code=1" },
      { "code 127 (srun missing on the remote PATH)", "remote", 127, "sh: 1: srun: not found", "code=127" },
      { "code 126 (not executable)", "remote", 126, "sh: 1: /home/u/.local/bin/jupynvim-core: Permission denied", "code=126" },
      { "a custom transport's own code", "remote", 42, "transport: refused by the gateway", "code=42" },
      { "255 that never answered", "remote", 255, "ssh: connect to host fake port 22: Connection refused", "connection failed" },
      { "255 that never answered under Slurm", "slurm", 255, "ssh: connect to host fake port 22: Connection refused",
        "connection failed" },
      { "253 under Slurm that never answered", "slurm", 253, "srun: error: task 0 oom-kill event", "out of memory (SIGKILL)" },
      { "253 without Slurm", "remote", 253, "wrapper: something exited 253", "code=253" },
      { "code 1 under Slurm", "slurm", 1, "srun: error: Unable to allocate resources", "code=1" },
      { "local code 255", "local", 255, "jupynvim-core: no runtime directory", "code=255" },
      { "local code 253", "local", 253, "jupynvim-core: no runtime directory", "code=253" },
      { "local code 127", "local", 127, "jupynvim-core: not found", "code=127" },
    }
    for i, r in ipairs(rows) do
      local name, kind, code, line, reason = unpack(r)
      reset_world()
      local label = "G41b " .. name
      local o = kind == "local" and open_nb("g41b" .. i) or open_fake("g41b" .. i)
      need(label .. ": the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
      J._slurm_cache = kind == "slurm" and { fake = "srun --jobid=40962291 --overlap --unbuffered" } or {}
      if kind == "local" then
        local core = dir .. "/g41b-core-" .. i
        vim.fn.writefile({ "#!/bin/sh", "echo '" .. line .. "' >&2", "exit " .. code }, core)
        vim.fn.setfperm(core, "rwxr-xr-x")
        J.config.core_path = core
      else
        J.config.remote.fake.transport_cmd = { "/bin/sh", "-c", "echo '" .. line .. "' >&2; exit " .. code }
      end
      local n0, l0 = #notes, size_of(LUALOG)
      if kind == "local" then strike() else strike_client(J.clients.fake) end
      need(label .. ": the notebook is blocked", H.wait(20000, function() return blocked(o.nb) end),
        notice_of(o.nb) .. " / " .. all_since(n0))
      H.wait(300)
      local why = reason .. ": " .. line
      local want
      if kind == "local" then want = T("respawn_failed", why)
      elseif kind == "slurm" then want = T("respawn_failed_slurm", "fake", why, "fake", "fake")
      else want = T("respawn_failed_remote", "fake", why, "fake") end
      chk(label .. ": the notice names " .. reason .. " with its stderr line", want ~= "" and notice_of(o.nb) == want,
        notice_of(o.nb))
      local other = code == 255 and "code=255" or (code == 253 and "code=253" or nil)
      if other and reason ~= other then
        chk(label .. ": " .. other .. " is shown nowhere", not shows_code(o.nb, n0, l0, other), notice_of(o.nb))
      end
      chk(label .. ": the Lua log names the reason", count_lines(log_from(l0), "jupynvim-core (" ..
        (kind == "local" and "local" or "fake") .. ") exited (" .. reason .. ")") >= 1, log_from(l0))
    end
  end)
  J._slurm_cache = cache0
  chk("G41b the rounds ran", ok, tostring(err))
  reset_world()
end)

-- G41c: the restart line of an exit fits the window that shows it
-- (families.md F22). The forms at every width: the whole line, then without
-- the note on the edits, the reason cut, without the reason, the state alone,
-- and that cut. Then a real exit of the alias fake's backend, whose transport
-- exits 255 (as ssh does when the session goes) or, under Slurm, 253 (srun's
-- out of memory) once the backend is killed: at 80 columns (78 cells on the
-- winbar) the lost session and the out of memory keep their reason, the name
-- M._prev_exit gives later is fitted the same way, and at 120 columns the whole
-- line shows. The next backend takes a few seconds to answer, so the restart
-- line stands while the rows are read.
case("G41c the restart line of an exit fits its window", function()
  local cache0 = J._slurm_cache
  local LOST, OOM = "session or connection lost", "out of memory (SIGKILL)"
  local LOST68 = "jupynvim: backend exited (session or connection lost); restarting it"
  local OOM65 = "jupynvim: backend exited (out of memory (SIGKILL)); restarting it"
  local ok, err = pcall(function()
    local rows = {
      { LOST, 118, T("restarting", LOST) },
      { LOST, 89, T("restarting", LOST) },
      { LOST, 88, LOST68 },
      { LOST, 78, LOST68 },
      { LOST, 68, LOST68 },
      { LOST, 67, "jupynvim: backend exited (session or connection ...); restarting it" },
      { LOST, 58, "jupynvim: backend exited (session or co...); restarting it" },
      { LOST, 57, "jupynvim: backend exited; restarting it" },
      { LOST, 39, "jupynvim: backend exited; restarting it" },
      { LOST, 38, "jupynvim: restarting the backend" },
      { LOST, 32, "jupynvim: restarting the backend" },
      { LOST, 31, "jupynvim: restarting the bac..." },
      { OOM, 86, T("restarting", OOM) },
      { OOM, 85, OOM65 },
      { OOM, 78, OOM65 },
      { "SIGKILL", 78, T("restarting", "SIGKILL") },
      { "code=255", 78, T("restarting", "code=255") },
    }
    local forms = J._own_forms and J._own_forms.restarting
    for _, r in ipairs(rows) do
      local reason, room, want = unpack(r)
      local got = forms and J._fit_forms(forms(nil, reason, nil, T("restarting", reason)), room) or "no forms"
      chk(("G41c %s in %d cells: %s"):format(reason, room, want), got == want and vim.api.nvim_strwidth(got) <= room, got)
    end

    local function exit_round(label, name, code, slurm)
      reset_world()
      J.config.remote = J.config.remote or {}
      J.config.remote.fake = { host = "fake-host", transport_cmd = { "/bin/sh", "-c", '"$@"; exit ' .. code, "sh", CORE } }
      J._slurm_cache = slurm and { fake = "srun --jobid=40962291 --overlap --unbuffered" } or {}
      local o = open_nb(name, { alias = "fake" })
      need(label .. ": the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
      local cl = J.clients.fake
      need(label .. ": the backend sent its first frame",
        H.wait(10000, function() return cl.info ~= nil and tonumber(cl.info.pid) ~= nil end), "no backend_info")
      local core = tonumber(cl.info.pid)
      J.config.remote.fake.transport_cmd = { "/bin/sh", "-c", 'sleep 6; exec "$@"', "sh", CORE }
      set_room(80)
      need(label .. ": the window is 80 cells wide", vim.api.nvim_win_get_width(o.win) == 80,
        tostring(vim.api.nvim_win_get_width(o.win)))
      local rec = { pid = core, kernels = H.kernel_pids(core) }
      vim.uv.kill(core, "sigkill")
      kernels_of(rec)
      need(label .. ": the restart line is up",
        H.wait(20000, function() return o.nb.notice ~= nil and o.nb.notice.kind == "restarting" end), notice_of(o.nb))
      return o
    end
    local function restored(o)
      return H.wait(40000, function() return notice_of(o.nb) == T("restored_kernel") end)
    end

    do
      local label = "G41c a lost session"
      local o = exit_round(label, "g41c-lost", 255, false)
      chk(label .. ": the notice keeps the whole line", notice_of(o.nb) == T("restarting", LOST), notice_of(o.nb))
      chk(label .. ": at 80 columns the winbar is the 68 cell form", winbar(o.win) == Notice.winbar(LOST68), winbar(o.win))
      -- the name the next session's record gives, as rpc.lua hands it over
      J._prev_exit("fake", nil, "oom", "1")
      chk(label .. ": out of memory renames the notice", notice_of(o.nb) == T("restarting", OOM), notice_of(o.nb))
      chk(label .. ": and the renamed winbar is the 65 cell form", winbar(o.win) == Notice.winbar(OOM65), winbar(o.win))
      set_room(120)
      vim.cmd("doautocmd VimResized")
      chk(label .. ": at 120 columns the winbar is the whole line", winbar(o.win) == Notice.winbar(T("restarting", OOM)),
        winbar(o.win))
      need(label .. ": the notebook is restored", restored(o), notice_of(o.nb))
    end
    do
      local label = "G41c out of memory under Slurm"
      local o = exit_round(label, "g41c-oom", 253, true)
      chk(label .. ": the notice keeps the whole line", notice_of(o.nb) == T("restarting", OOM), notice_of(o.nb))
      chk(label .. ": at 80 columns the winbar is the 65 cell form", winbar(o.win) == Notice.winbar(OOM65), winbar(o.win))
      need(label .. ": the notebook is restored", restored(o), notice_of(o.nb))
    end
  end)
  J._slurm_cache = cache0
  set_room_back()
  chk("G41c the rounds ran", ok, tostring(err))
  reset_world()
end)

-- G42: a remote session that ends by a signal.
--
-- Every round runs the editor's own backend through tests/lib/remote/fake_ssh.py
-- (its command from J._build_ssh_cmd, so the login shell gets what a host gets)
-- with JNV_FAKE_SESSION=1, which puts the session in a process group of its
-- own that a round can signal as the OOM killer or `kill -- -<pgid>` does.
local function use_fake_session()
  local python = vim.fn.exepath("python3")
  local orig = J._build_ssh_cmd
  J.config.remote = J.config.remote or {}
  J.config.remote.fake = { host = "fake-host", core_path = CORE }
  J._binary_verified = J._binary_verified or {}
  J._binary_verified.fake = true
  J._build_ssh_cmd = function(spec)
    local c = orig(spec)
    return { python, "-I", FAKE_SSH, spec.host, c[#c] }
  end
  return function() J._build_ssh_cmd = orig end
end

local FAKE_ENV = { "JNV_FAKE_SESSION", "JNV_FAKE_EXIT", "JNV_FAKE_BANNER", "JNV_FAKE_HOME", "JNV_FAKE_LOGIN_SHELL" }
local function save_fake_env()
  local saved = {}
  for _, k in ipairs(FAKE_ENV) do saved[k] = vim.env[k] end
  return function() for _, k in ipairs(FAKE_ENV) do vim.env[k] = saved[k] end end
end

-- where the wrapper keeps its records: under $XDG_STATE_HOME, or under HOME
-- when a host sets none (JNV_FAKE_HOME)
local function exits_dir(home)
  if home then return home .. "/.local/state/jupynvim/exits" end
  return vim.env.XDG_STATE_HOME .. "/jupynvim/exits"
end

-- A notebook of the alias fake on a live backend with its kernel: the
-- backend's pid, and its process group (the ssh session's, its shell's pid).
local function live_remote(name)
  local o = open_nb(name, { alias = "fake" })
  need(name .. ": the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local cl = J.clients.fake
  need(name .. ": the backend sent its first frame",
    H.wait(10000, function() return cl.info ~= nil and tonumber(cl.info.pid) ~= nil end), "no backend_info")
  local core = tonumber(cl.info.pid)
  return { o = o, nb = o.nb, cl = cl, core = core, pgid = pgid_of(core) }
end

-- The processes of a session: the members of the process group whose leader is
-- pgid (the wrapper's sh, which ssh made the leader of a session of its own),
-- the leader first. The host's OOM killer takes a whole cgroup and
-- `kill -- -<pgid>` a whole group; the specs signal by pid (tests/audit), so
-- each member gets the signal on its own, the leader first: the wrapper's sh
-- dies before it can run another line, as it does when the whole session goes
-- at once.
local function session_pids(pgid)
  local pids = {}
  for _, l in ipairs(vim.fn.systemlist({ "ps", "-axo", "pid=,pgid=" })) do
    local pid, pg = l:match("^%s*(%d+)%s+(%d+)")
    if pid and tonumber(pg) == pgid then pids[#pids + 1] = tonumber(pid) end
  end
  table.sort(pids)
  return pids
end

local function kill_session(pgid, sig)
  for _, pid in ipairs(session_pids(pgid)) do vim.uv.kill(pid, sig) end
end

-- signals the whole session (or one process), the kernels it leaves are
-- stopped with the spec
local function signal_session(s, sig, pid)
  local rec = { pid = s.core, kernels = H.kernel_pids(s.core) }
  if pid then vim.uv.kill(pid, sig) else kill_session(s.pgid, sig) end
  kernels_of(rec)
end

-- A stand-in backend that only sleeps and says so (one line in <path>.up for
-- each start): a round that signals the session's group waits for it first. A
-- signal sent while the wrapper's sh has not forked its command yet can miss
-- the process that fork makes, which then outlives the session and keeps ssh's
-- pipes open.
local function make_sleeper(path)
  vim.fn.delete(path .. ".up")
  vim.fn.writefile({ "#!/bin/sh", [[echo up >> "$0.up"]], "exec sleep 60" }, path)
  vim.fn.setfperm(path, "rwxr-xr-x")
end

local function sleepers_up(path)
  local f = io.open(path .. ".up", "rb")
  if not f then return 0 end
  local t = f:read("*a")
  f:close()
  return select(2, t:gsub("up\n", ""))
end

-- What a wrapper run ended with: vim.system's result, or, when it gave none (a
-- process kept the pipes open past the wait), a result that says so: the check
-- that reads it then fails by its name, and the rounds after it still run.
local function ended(obj, ms)
  local ok, res = pcall(obj.wait, obj, ms)
  if ok and type(res) == "table" then return res end
  return { code = "none: the run gave no result within " .. ms .. " ms", signal = 0, stdout = "", stderr = "" }
end

local function read_record(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local t = f:read("*a")
  f:close()
  return t
end

-- the notebook is on a backend again with its kernel
local function restored_with_kernel(nb)
  return H.wait(40000, function() return notice_of(nb) == T("restored_kernel") end)
end

case("G42 a killed remote session is named", function()
  reset_world()
  local python = vim.fn.exepath("python3")
  need("G42 python3 is found", python ~= "")
  local env_back = save_fake_env()
  local restore_build
  local home0 = vim.env.HOME
  local ok, err = pcall(function()
    restore_build = use_fake_session()
    local function round_start(label, extra_env)
      reset_world()
      restore_build()
      restore_build = use_fake_session()
      for _, k in ipairs(FAKE_ENV) do vim.env[k] = nil end
      vim.env.JNV_FAKE_SESSION = "1"
      for k, v in pairs(extra_env or {}) do vim.env[k] = v end
      J._exit_tokens = {}
      J._last_exit = nil
      vim.fn.delete(vim.env.XDG_STATE_HOME .. "/jupynvim/exits", "rf")
      vim.fn.delete(dir .. "/g42-home", "rf")
    end

    -- round 1: the session's group SIGKILLed (a cgroup kill, kill -9 -- -<pgid>)
    round_start("round 1")
    do
      local label = "G42 round 1"
      local s = live_remote("g42r1")
      local nb = s.nb
      local rec_path = exits_dir() .. "/" .. token_of()
      chk(label .. ": the wrapper keeps a record of the live session", (read_record(rec_path) or ""):match("^run " .. s.pgid .. " ") ~= nil,
        vim.inspect(read_record(rec_path)))
      nb._notice_log = {}
      local n0, l0 = #notes, size_of(LUALOG)
      signal_session(s, "sigkill")
      need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
      chk(label .. ": the first notice reads a lost session or connection",
        nb._notice_log[1] == T("restarting", "session or connection lost"), vim.inspect(nb._notice_log[1]))
      need(label .. ": the notebook is restored with its kernel", restored_with_kernel(nb), notice_of(nb) .. " / " .. all_since(n0))
      chk(label .. ": the notice log then holds the name the record gave",
        #notices_with(nb, T("restarting", "SIGKILL")) == 1, table.concat(nb._notice_log, " | "))
      local ltext = log_from(l0)
      chk(label .. ": the Lua log has exited (SIGKILL) once", count_lines(ltext, "jupynvim-core (fake) exited (SIGKILL)") == 1,
        ltext)
      chk(label .. ": and the lost session once", count_lines(ltext, "jupynvim-core (fake) exited (session or connection lost)") == 1, ltext)
      chk(label .. ": code=255 is shown nowhere (notifies, notice log, Lua log)", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
      chk(label .. ": the new session has a record of its own",
        (read_record(rec_path) or ""):match("^run (%d+) ") ~= nil and not (read_record(rec_path) or ""):match("^run " .. s.pgid .. " "),
        vim.inspect(read_record(rec_path)))
      chk(label .. ": the kernel runs again", nb.kernel_started == true)
    end

    -- round 2: the group SIGTERMed: the backend and the shell are both asked to
    -- end, and the status that reaches the editor is the backend's, 143
    round_start("round 2")
    do
      local label = "G42 round 2"
      local s = live_remote("g42r2")
      local nb = s.nb
      nb._notice_log = {}
      local n0, l0 = #notes, size_of(LUALOG)
      signal_session(s, "sigterm")
      need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
      chk(label .. ": the first notice names SIGTERM", nb._notice_log[1] == T("restarting", "SIGTERM"), vim.inspect(nb._notice_log[1]))
      need(label .. ": the notebook is restored", H.wait(40000, function() return back(nb) end), notice_of(nb))
      H.wait(2000, function() return notice_of(nb) == T("restored_kernel") end)
      local ltext = log_from(l0)
      chk(label .. ": the Lua log names SIGTERM once", count_lines(ltext, "jupynvim-core (fake) exited (SIGTERM)") == 1, ltext)
      chk(label .. ": nothing says lost, SIGKILL or code=255", not ltext:find("session or connection lost", 1, true) and
        not ltext:find("(SIGKILL)", 1, true) and not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
      chk(label .. ": no prev-exit line was printed", not ltext:find("jupynvim-prev-exit", 1, true), ltext)
    end

    -- round 3: the backend alone SIGKILLed: its shell reports 137 at once, and
    -- the shell's end removed the record, so nothing refines it
    round_start("round 3")
    do
      local label = "G42 round 3"
      local s = live_remote("g42r3")
      local nb = s.nb
      nb._notice_log = {}
      local n0, l0 = #notes, size_of(LUALOG)
      signal_session(s, "sigkill", s.core)
      need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
      chk(label .. ": the first notice names SIGKILL", nb._notice_log[1] == T("restarting", "SIGKILL"), vim.inspect(nb._notice_log[1]))
      need(label .. ": the notebook is restored", H.wait(40000, function() return back(nb) end), notice_of(nb))
      H.wait(2000, function() return notice_of(nb) == T("restored_kernel") end)
      local ltext = log_from(l0)
      chk(label .. ": the Lua log names SIGKILL once and no refinement came",
        count_lines(ltext, "jupynvim-core (fake) exited (SIGKILL)") == 1 and not ltext:find("jupynvim-prev-exit", 1, true), ltext)
      chk(label .. ": one notice names SIGKILL", #notices_with(nb, T("restarting", "SIGKILL")) == 1, table.concat(nb._notice_log, " | "))
      chk(label .. ": nothing says lost or code=255", not ltext:find("session or connection lost", 1, true) and
        not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
    end

    -- round 4: a stop at a simulated quit removes the record; a record older
    -- than 7 days is swept by the next start and a younger one is kept
    round_start("round 4")
    do
      local label = "G42 round 4"
      local the_quit
      for _, au in ipairs(vim.api.nvim_get_autocmds({ event = "VimLeavePre" })) do
        if type(au.callback) == "function" and debug.getinfo(au.callback, "S").source:find("backend/commands.lua", 1, true) then
          the_quit = au.callback
        end
      end
      need(label .. ": the quit's autocmd is found", the_quit ~= nil)
      local s = live_remote("g42r4")
      local rec_path = exits_dir() .. "/" .. token_of()
      need(label .. ": the live session has a record", read_record(rec_path) ~= nil)
      s.nb._notice_log = {}
      the_quit()
      local gone_ok = H.wait(15000, function() return vim.uv.fs_stat(rec_path) == nil end)
      J._leaving = nil
      chk(label .. ": the record is gone once the session was stopped", gone_ok, vim.inspect(read_record(rec_path)))
      H.wait(500)
      chk(label .. ": the editor says nothing of it", #s.nb._notice_log == 0, table.concat(s.nb._notice_log, " | "))
      -- plant an old and a younger record
      local old, young = exits_dir() .. "/old-token", exits_dir() .. "/young-token"
      vim.fn.writefile({ "run 999999 " }, old)
      vim.fn.writefile({ "run 999998 " }, young)
      local now = os.time()
      vim.uv.fs_utime(old, now - 8 * 86400, now - 8 * 86400)
      vim.uv.fs_utime(young, now - 6 * 86400, now - 6 * 86400)
      local l4 = size_of(LUALOG)
      reset_world()
      restore_build()
      restore_build = use_fake_session()
      local s2 = live_remote("g42r4b")
      chk(label .. ": the record of 8 days back is swept by the next start", vim.uv.fs_stat(old) == nil)
      chk(label .. ": the record of 6 days back is kept", vim.uv.fs_stat(young) ~= nil)
      chk(label .. ": the new session's record is there", read_record(exits_dir() .. "/" .. token_of()) ~= nil)
      chk(label .. ": the new start printed no prev-exit line for the stopped session",
        not log_from(l4):find("jupynvim-prev-exit", 1, true), log_from(l4))
      chk(label .. ": the second session is live", s2.cl.heard == true)
    end

    -- round 5: a host that sets no XDG_STATE_HOME keeps the record under
    -- $HOME/.local/state/jupynvim/exits
    round_start("round 5")
    do
      local label = "G42 round 5"
      local home = dir .. "/g42-home"
      vim.fn.mkdir(home, "p")
      vim.env.JNV_FAKE_HOME = home
      local o = open_nb("g42r5", { alias = "fake" })
      local nb, cl = o.nb, J.clients.fake
      need(label .. ": the backend sent its first frame",
        H.wait(10000, function() return cl.info ~= nil and tonumber(cl.info.pid) ~= nil end), "no backend_info")
      local core = tonumber(cl.info.pid)
      local pg = pgid_of(core)
      local rec_path = exits_dir(home) .. "/" .. token_of()
      chk(label .. ": the record is under $HOME/.local/state/jupynvim/exits", (read_record(rec_path) or ""):match("^run " .. pg .. " ") ~= nil,
        vim.inspect(read_record(rec_path)))
      chk(label .. ": and not under the editor's own XDG_STATE_HOME", vim.uv.fs_stat(exits_dir() .. "/" .. token_of()) == nil)
      nb._notice_log = {}
      local n0, l0 = #notes, size_of(LUALOG)
      local rec = { pid = core, kernels = H.kernel_pids(core) }
      kill_session(pg, "sigkill")
      kernels_of(rec)
      need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
      chk(label .. ": the first notice reads a lost session or connection",
        nb._notice_log[1] == T("restarting", "session or connection lost"), vim.inspect(nb._notice_log[1]))
      need(label .. ": the notebook is restored", H.wait(40000, function() return back(nb) end), notice_of(nb))
      H.wait(1500, function() return #notices_with(nb, T("restarting", "SIGKILL")) >= 1 end)
      chk(label .. ": the record gave the name SIGKILL", #notices_with(nb, T("restarting", "SIGKILL")) == 1 and
        count_lines(log_from(l0), "jupynvim-core (fake) exited (SIGKILL)") == 1, table.concat(nb._notice_log, " | "))
      chk(label .. ": code=255 is shown nowhere", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
    end

    -- round 6: a state directory that cannot be written: the backend still
    -- starts and the notice stays a lost session, once, with no refinement and
    -- nothing on stderr
    round_start("round 6")
    do
      local label = "G42 round 6"
      local d = exits_dir()
      vim.fn.mkdir(d, "p")
      vim.uv.fs_chmod(d, tonumber("500", 8))
      local ok6, err6 = pcall(function()
        local l00 = size_of(LUALOG)
        local s = live_remote("g42r6")
        local nb = s.nb
        chk(label .. ": the backend started and no record could be kept", #vim.fn.glob(d .. "/*", false, true) == 0,
          table.concat(vim.fn.glob(d .. "/*", false, true), " "))
        chk(label .. ": the shell said nothing about the directory",
          not log_from(l00):find("core stderr", 1, true), log_from(l00))
        nb._notice_log = {}
        local n0, l0 = #notes, size_of(LUALOG)
        signal_session(s, "sigkill")
        need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
        chk(label .. ": the first notice reads a lost session or connection",
          nb._notice_log[1] == T("restarting", "session or connection lost"), vim.inspect(nb._notice_log[1]))
        need(label .. ": the notebook is restored with its kernel", restored_with_kernel(nb), notice_of(nb))
        H.wait(500)
        local ltext = log_from(l0)
        chk(label .. ": the lost session is said once and never refined",
          count_lines(ltext, "jupynvim-core (fake) exited (session or connection lost)") == 1 and
          not ltext:find("(SIGKILL)", 1, true) and not ltext:find("jupynvim-prev-exit", 1, true) and
          #notices_with(nb, "SIGKILL") == 0, ltext)
        chk(label .. ": the shell still said nothing", not ltext:find("core stderr", 1, true), ltext)
        chk(label .. ": code=255 is shown nowhere", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
      end)
      vim.uv.fs_chmod(d, tonumber("700", 8))
      if not ok6 then error(err6, 0) end
    end

    -- round 7: two editors on one alias keep records under their own tokens
    -- and neither reads the other's
    round_start("round 7")
    do
      local label = "G42 round 7"
      local s = live_remote("g42r7")
      local nb = s.nb
      local tok_a = token_of()
      -- the second editor: its own token, its own session (a backend that only sleeps)
      local sleeper = dir .. "/g42-sleeper"
      make_sleeper(sleeper)
      local second_tokens = {}
      local function second_editor(core_path)
        local keep = J._exit_tokens
        J._exit_tokens = second_tokens
        local cmd = J._build_ssh_cmd({ host = "fake-host", core_path = core_path, label = "fake" })
        J._exit_tokens = keep
        return vim.system(cmd, { text = true })
      end
      local tok_b
      do
        local keep = J._exit_tokens
        J._exit_tokens = second_tokens
        tok_b = token_of()
        J._exit_tokens = keep
      end
      chk(label .. ": the two editors have different tokens", tok_a ~= tok_b and tok_a ~= "" and tok_b ~= "", tok_a .. " / " .. tok_b)
      local b = second_editor(sleeper)
      local rec_b = exits_dir() .. "/" .. tok_b
      need(label .. ": the second editor's session has a record", H.wait(10000, function() return (read_record(rec_b) or ""):match("^run %d+ ") ~= nil end), "no record")
      need(label .. ": the second editor's backend is up", H.wait(10000, function() return sleepers_up(sleeper) >= 1 end), "no sleeper")
      local pg_b = tonumber((read_record(rec_b) or ""):match("^run (%d+) "))
      need(label .. ": the record names its session", pg_b ~= nil and pg_b ~= s.pgid, vim.inspect(read_record(rec_b)))
      kill_session(pg_b, "sigkill")
      local res_b = ended(b, 10000)
      chk(label .. ": the second editor's session was killed", res_b.code == 255, vim.inspect(res_b))
      local before_b = read_record(rec_b)
      chk(label .. ": its record stays", before_b ~= nil and before_b:match("^run " .. pg_b .. " ") ~= nil, vim.inspect(before_b))
      -- the first editor's session is killed and restarted
      nb._notice_log = {}
      local n0, l0 = #notes, size_of(LUALOG)
      local rec_a_pg = s.pgid
      signal_session(s, "sigkill")
      need(label .. ": the first editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
      need(label .. ": its notebook is restored", restored_with_kernel(nb), notice_of(nb))
      H.wait(500)
      local ltext = log_from(l0)
      chk(label .. ": the first editor read its own record, once",
        count_lines(ltext, "jupynvim-prev-exit: killed " .. rec_a_pg) == 1 and not ltext:find("jupynvim-prev-exit: killed " .. pg_b, 1, true), ltext)
      chk(label .. ": the first editor's session is named SIGKILL", #notices_with(nb, T("restarting", "SIGKILL")) == 1 and
        count_lines(ltext, "jupynvim-core (fake) exited (SIGKILL)") == 1, table.concat(nb._notice_log, " | "))
      chk(label .. ": the second editor's record is as it was", read_record(rec_b) == before_b, vim.inspect(read_record(rec_b)))
      -- the second editor starts again and reads its own record only
      local keep = J._exit_tokens
      J._exit_tokens = second_tokens
      local cmd = J._build_ssh_cmd({ host = "fake-host", core_path = "/usr/bin/true", label = "fake" })
      J._exit_tokens = keep
      local again = ended(vim.system(cmd, { text = true }), 10000)
      chk(label .. ": the second editor's next start reads its own record",
        (again.stderr or ""):find("jupynvim-prev-exit: killed " .. pg_b, 1, true) ~= nil and
        not (again.stderr or ""):find("jupynvim-prev-exit: killed " .. rec_a_pg, 1, true), vim.inspect(again))
    end

    -- round 8: a login banner on stderr before the prev-exit line (a cluster's
    -- login node prints one for every session): the line is read, and the
    -- banner stays what stderr_tail holds
    round_start("round 8", { JNV_FAKE_BANNER = "3" })
    do
      local label = "G42 round 8"
      local s = live_remote("g42r8")
      local nb = s.nb
      nb._notice_log = {}
      local n0, l0 = #notes, size_of(LUALOG)
      signal_session(s, "sigkill")
      need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
      chk(label .. ": the first notice reads a lost session or connection",
        nb._notice_log[1] == T("restarting", "session or connection lost"), vim.inspect(nb._notice_log[1]))
      need(label .. ": the notebook is restored with its kernel", restored_with_kernel(nb), notice_of(nb))
      H.wait(500)
      local ltext = log_from(l0)
      chk(label .. ": the line was read after the banner", #notices_with(nb, T("restarting", "SIGKILL")) == 1 and
        count_lines(ltext, "jupynvim-core (fake) exited (SIGKILL)") == 1, table.concat(nb._notice_log, " | ") .. " / " .. ltext)
      chk(label .. ": the banner is what the new backend's stderr_tail keeps",
        J.clients.fake.stderr_tail == "fake-ssh banner line 3: authorized use only", vim.inspect(J.clients.fake.stderr_tail))
      chk(label .. ": code=255 is shown nowhere", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
    end

    -- round 9: the connection drops: the remote shell is hung up and ends its
    -- session itself, so it leaves no record, and the lost session stays what
    -- it was called, once
    round_start("round 9")
    do
      local label = "G42 round 9"
      local s = live_remote("g42r9")
      local nb = s.nb
      local rec_path = exits_dir() .. "/" .. token_of()
      nb._notice_log = {}
      local n0, l0 = #notes, size_of(LUALOG)
      local rec = { pid = s.core, kernels = H.kernel_pids(s.core) }
      vim.uv.kill(s.cl.pid, "sigusr1")
      kernels_of(rec)
      need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
      chk(label .. ": the first notice reads a lost session or connection",
        nb._notice_log[1] == T("restarting", "session or connection lost"), vim.inspect(nb._notice_log[1]))
      need(label .. ": the notebook is restored", H.wait(40000, function() return back(nb) end), notice_of(nb))
      H.wait(2000, function() return notice_of(nb) == T("restored_kernel") end)
      local ltext = log_from(l0)
      chk(label .. ": the lost session is said once and no signal is named",
        count_lines(ltext, "jupynvim-core (fake) exited (session or connection lost)") == 1 and
        not ltext:find("(SIGKILL)", 1, true) and #notices_with(nb, "SIGKILL") == 0, ltext)
      chk(label .. ": code=255 is shown nowhere", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
      chk(label .. ": the ended session left no record behind", (read_record(rec_path) or ""):match("^run " .. s.pgid .. " ") == nil,
        vim.inspect(read_record(rec_path)))
    end

    -- round 10: the token survives :JupynvimUseJob on the same alias
    round_start("round 10")
    do
      local label = "G42 round 10"
      local bin = dir .. "/g42-bin"
      fake_srun(bin)
      local path0 = vim.env.PATH
      local cache0 = J._slurm_cache
      local wait0 = J._use_job_wait_ms
      local ok10, err10 = pcall(function()
        vim.env.PATH = bin .. ":" .. path0
        J._slurm_cache = {}
        local tok = token_of()
        local built = J._build_ssh_cmd({ host = "fake-host", core_path = CORE, label = "fake" })
        chk(label .. ": the command carries the token", built[#built]:find(" JNV_REC=" .. tok .. " ", 1, true) ~= nil, built[#built])
        local s = live_remote("g42r10")
        chk(label .. ": the live session's record is the token's", read_record(exits_dir() .. "/" .. tok) ~= nil)
        J._use_job_wait_ms = 1000
        local master = { up = true, logins = 0, local_core = CORE }
        local cl2
        with_fake_ssh(master, function()
          J.use_job("fake", "55555")
          cl2 = J.clients.fake
          H.wait(25000, function() return cl2 and cl2.heard == true end)
        end, { keep_build = true })
        chk(label .. ": the token is the same after the job was set", token_of() == tok, token_of())
        local built2 = J._build_ssh_cmd({ host = "fake-host", core_path = CORE, label = "fake" })
        chk(label .. ": the new command carries the same token", built2[#built2]:find(" JNV_REC=" .. tok .. " ", 1, true) ~= nil and
          built2[#built2]:find("srun --jobid='\\''55555'\\'' --overlap --unbuffered", 1, true) ~= nil, built2[#built2])
        chk(label .. ": the backend started in the job keeps its record under the token", cl2 ~= nil and cl2.heard == true and
          (read_record(exits_dir() .. "/" .. tok) or ""):match("^run %d+ ") ~= nil, vim.inspect(read_record(exits_dir() .. "/" .. tok)))
        chk(label .. ": and one record was kept for the alias", #vim.fn.glob(exits_dir() .. "/*", false, true) == 1,
          table.concat(vim.fn.glob(exits_dir() .. "/*", false, true), " "))
      end)
      vim.env.PATH = path0
      J._slurm_cache, J._use_job_wait_ms = cache0, wait0
      pcall(function() require("jupynvim.remote.explorer").reset("fake") end)
      if not ok10 then error(err10, 0) end
    end

    -- round 11: a record older than 7 days is swept at the next start, one of
    -- 7 days or less is kept, whatever its name
    round_start("round 11")
    do
      local label = "G42 round 11"
      local d = exits_dir()
      vim.fn.mkdir(d, "p")
      local now = os.time()
      local planted = {
        { "stale-a", 30 }, { "stale-b", 9 }, { "stale-c", 8 }, { "kept-a", 7 }, { "kept-b", 3 }, { "kept-c", 0 },
        { "name with space", 20 }, { "trailing space ", 12 },
      }
      for _, p in ipairs(planted) do
        vim.fn.writefile({ "run 999999 " }, d .. "/" .. p[1])
        vim.uv.fs_utime(d .. "/" .. p[1], now - p[2] * 86400, now - p[2] * 86400)
      end
      -- a directory with an old date is not a record
      vim.fn.mkdir(d .. "/subdir", "p")
      vim.uv.fs_utime(d .. "/subdir", now - 30 * 86400, now - 30 * 86400)
      local s = live_remote("g42r11")
      for _, p in ipairs(planted) do
        local exists = vim.uv.fs_stat(d .. "/" .. p[1]) ~= nil
        local swept = p[2] > 7
        chk(label .. ": the record of " .. p[2] .. " days (" .. p[1] .. ") is " .. (swept and "swept" or "kept"), exists == not swept)
      end
      chk(label .. ": a folder is left alone", vim.uv.fs_stat(d .. "/subdir") ~= nil)
      chk(label .. ": the session is live", s.cl.heard == true)
    end

    -- round 12: the session's shell alone SIGKILLed (the backend lives on
    -- until it finds its stdin closed): the record stays and names it
    round_start("round 12")
    do
      local label = "G42 round 12"
      local s = live_remote("g42r12")
      local nb = s.nb
      nb._notice_log = {}
      local n0, l0 = #notes, size_of(LUALOG)
      signal_session(s, "sigkill", s.pgid)
      need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
      chk(label .. ": the first notice reads a lost session or connection",
        nb._notice_log[1] == T("restarting", "session or connection lost"), vim.inspect(nb._notice_log[1]))
      need(label .. ": the notebook is restored", H.wait(40000, function() return back(nb) end), notice_of(nb))
      H.wait(1500, function() return #notices_with(nb, T("restarting", "SIGKILL")) >= 1 end)
      chk(label .. ": the record gave the name SIGKILL", #notices_with(nb, T("restarting", "SIGKILL")) == 1 and
        count_lines(log_from(l0), "jupynvim-core (fake) exited (SIGKILL)") == 1, table.concat(nb._notice_log, " | "))
      chk(label .. ": code=255 is shown nowhere", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
    end

    -- round 13: a session that ends after a newer one of the same token has
    -- started leaves the newer one's record (a :JupynvimUseJob stops the old
    -- backend while the new one starts)
    round_start("round 13")
    do
      local label = "G42 round 13"
      local sleeper = dir .. "/g42-sleeper13"
      make_sleeper(sleeper)
      local function wrapper(core_path)
        local cmd = J._build_ssh_cmd({ host = "fake-host", core_path = core_path, label = "fake" })
        return vim.system(cmd, { text = true })
      end
      local rec_path = exits_dir() .. "/" .. token_of()
      local a = wrapper(sleeper)
      need(label .. ": the older session has a record", H.wait(10000, function() return (read_record(rec_path) or ""):match("^run %d+ ") ~= nil end), "no record")
      local pa = tonumber((read_record(rec_path) or ""):match("^run (%d+) "))
      need(label .. ": the older session's backend is up", H.wait(10000, function() return sleepers_up(sleeper) >= 1 end), "no sleeper")
      local b = wrapper(sleeper)
      need(label .. ": the newer session replaces it", H.wait(10000, function()
        local p = tonumber((read_record(rec_path) or ""):match("^run (%d+) "))
        return p ~= nil and p ~= pa
      end), vim.inspect(read_record(rec_path)))
      local pb = tonumber((read_record(rec_path) or ""):match("^run (%d+) "))
      need(label .. ": the newer session's backend is up", H.wait(10000, function() return sleepers_up(sleeper) >= 2 end), "no sleeper")
      kill_session(pa, "sigterm")
      local res_a = ended(a, 10000)
      chk(label .. ": the older session ended with the backend's status", res_a.code == 143, vim.inspect(res_a))
      chk(label .. ": the newer session's record stays", (read_record(rec_path) or ""):match("^run " .. pb .. " ") ~= nil,
        vim.inspect(read_record(rec_path)))
      kill_session(pb, "sigkill")
      local res_b = ended(b, 10000)
      chk(label .. ": the newer session found the older one still running", (res_b.stderr or ""):find("jupynvim-prev-exit: alive " .. pa, 1, true) ~= nil,
        vim.inspect(res_b))
      local c = ended(wrapper("/usr/bin/true"), 10000)
      chk(label .. ": the next start finds the newer session killed", (c.stderr or ""):find("jupynvim-prev-exit: killed " .. pb, 1, true) ~= nil,
        vim.inspect(c))
      -- and a session that ends by itself leaves no record: the next start prints nothing
      local d = ended(wrapper("/usr/bin/true"), 10000)
      chk(label .. ": a session that ended by itself leaves no line for the next", not (d.stderr or ""):find("jupynvim-prev-exit", 1, true),
        vim.inspect(d))
      chk(label .. ": and no record", read_record(rec_path) == nil, vim.inspect(read_record(rec_path)))
    end

    -- round 14: a locale that is not UTF-8: the wrapper's words are ASCII
    round_start("round 14")
    do
      local label = "G42 round 14"
      local built = J._build_ssh_cmd({ host = "fake-host", core_path = CORE, label = "fake" })
      chk(label .. ": the remote command is ASCII", not built[#built]:find("[\128-\255]"), built[#built])
      local locales = { "C", "POSIX" }
      for _, l in ipairs(vim.fn.systemlist({ "locale", "-a" })) do
        if l:lower():find("iso.?8859") and #locales < 3 then locales[#locales + 1] = l end
      end
      local lc0 = vim.env.LC_ALL
      for _, loc in ipairs(locales) do
        reset_world()
        restore_build()
        restore_build = use_fake_session()
        for _, k in ipairs(FAKE_ENV) do vim.env[k] = nil end
        vim.env.JNV_FAKE_SESSION = "1"
        J._exit_tokens = {}
        J._last_exit = nil
        vim.env.LC_ALL = loc
        local s = live_remote("g42r14")
        local nb = s.nb
        nb._notice_log = {}
        local n0, l0 = #notes, size_of(LUALOG)
        signal_session(s, "sigkill")
        need(label .. " (" .. loc .. "): the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
        need(label .. " (" .. loc .. "): the notebook is restored", restored_with_kernel(nb), notice_of(nb))
        H.wait(500)
        chk(label .. " (" .. loc .. "): the record named the signal",
          #notices_with(nb, T("restarting", "SIGKILL")) == 1 and count_lines(log_from(l0), "jupynvim-core (fake) exited (SIGKILL)") == 1,
          table.concat(nb._notice_log, " | "))
        chk(label .. " (" .. loc .. "): code=255 is shown nowhere", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
      end
      vim.env.LC_ALL = lc0
    end

    -- round 16: a wrapper that cannot keep its record says nothing on stderr and
    -- passes the command's status on, whatever is wrong with the state
    -- directory: unwritable, below a file, or a HOME that cannot hold one
    round_start("round 16")
    do
      local label = "G42 round 16"
      local function run(core_path, env)
        local cmd = J._build_ssh_cmd({ host = "fake-host", core_path = core_path, label = "fake" })
        return ended(vim.system(cmd, { text = true, env = env }), 10000)
      end
      local blocked_dir = exits_dir()
      vim.fn.mkdir(blocked_dir, "p")
      local afile = dir .. "/g42-a-file"
      vim.fn.writefile({ "x" }, afile)
      local states = {
        { "an unwritable state directory", function() vim.uv.fs_chmod(blocked_dir, tonumber("500", 8)) end, nil },
        { "a state directory below a file", function() end, { XDG_STATE_HOME = afile .. "/state" } },
        { "a HOME that cannot hold one", function() end, { JNV_FAKE_HOME = "/nonexistent-g42-home" } },
        { "a state directory that cannot be listed", function() vim.uv.fs_chmod(blocked_dir, tonumber("300", 8)) end, nil },
      }
      local ok16, err16 = pcall(function()
        for _, st in ipairs(states) do
          st[2]()
          local done_ = run("/usr/bin/true", st[3])
          chk(label .. " (" .. st[1] .. "): the wrapper ends well and says nothing", done_.code == 0 and (done_.stderr or "") == "",
            vim.inspect(done_))
          local seven = run([[sh -c "exit 7"]], st[3])
          chk(label .. " (" .. st[1] .. "): the command's status is the wrapper's", seven.code == 7 and (seven.stderr or "") == "",
            vim.inspect(seven))
        end
      end)
      vim.uv.fs_chmod(blocked_dir, tonumber("700", 8))
      if not ok16 then error(err16, 0) end
      local seven = run([[sh -c "exit 7"]])
      chk(label .. " (a state directory that works): the command's status is the wrapper's, no record is left",
        seven.code == 7 and (seven.stderr or "") == "" and #vim.fn.glob(blocked_dir .. "/*", false, true) == 0, vim.inspect(seven))
      -- a record that is not the wrapper's own (garbage, an empty file) is no
      -- session that was killed: no line about it, and the new session's record
      -- replaces it
      for i, body in ipairs({ { "garbage here" }, {} }) do
        vim.fn.writefile(body, blocked_dir .. "/" .. token_of())
        local r = run("/usr/bin/true")
        chk(label .. " (a record that is not the wrapper's, form " .. i .. "): no line about it and the record is gone",
          (r.stderr or "") == "" and r.code == 0 and vim.uv.fs_stat(blocked_dir .. "/" .. token_of()) == nil, vim.inspect(r))
      end
    end

    -- round 17: a record from another host. A cluster's login nodes share the
    -- home directory and a new connection may reach another one, where the old
    -- session's pid says nothing: the next start prints `elsewhere`, the editor
    -- keeps the lost session as it was said and names no signal. The record
    -- carries the host's name (`uname -n`), and a record with no name (or this
    -- host's) is judged by its pid as before.
    round_start("round 17")
    do
      local label = "G42 round 17"
      local host = vim.trim(vim.fn.system({ "uname", "-n" }))
      need(label .. ": the host has a name", host ~= "" and not host:find("%s"), host)
      local function wrapper_stderr(record)
        vim.fn.mkdir(exits_dir(), "p")
        vim.fn.writefile({ record }, exits_dir() .. "/" .. token_of())
        local cmd = J._build_ssh_cmd({ host = "fake-host", core_path = "/usr/bin/true", label = "fake" })
        local r = ended(vim.system(cmd, { text = true }), 10000)
        return r
      end
      local other = wrapper_stderr("run 999999 other-node-g42 0")
      chk(label .. ": a record of another host prints elsewhere", other.code == 0 and
        (other.stderr or ""):find("jupynvim-prev-exit: elsewhere 999999", 1, true) ~= nil and
        not (other.stderr or ""):find("killed", 1, true), vim.inspect(other))
      local same = wrapper_stderr("run 999999 " .. host .. " 0")
      chk(label .. ": a record of this host with a dead pid prints killed", same.code == 0 and
        (same.stderr or ""):find("jupynvim-prev-exit: killed 999999", 1, true) ~= nil, vim.inspect(same))
      local nameless = wrapper_stderr("run 999999 ")
      chk(label .. ": a record with no host name is judged by its pid", nameless.code == 0 and
        (nameless.stderr or ""):find("jupynvim-prev-exit: killed 999999", 1, true) ~= nil, vim.inspect(nameless))

      local s = live_remote("g42r17")
      local nb = s.nb
      local rec_path = exits_dir() .. "/" .. token_of()
      local prefix = "run " .. s.pgid .. " " .. host
      chk(label .. ": the wrapper's record names its host", (read_record(rec_path) or ""):sub(1, #prefix) == prefix,
        vim.inspect(read_record(rec_path)))
      vim.fn.writefile({ "run " .. s.pgid .. " other-node-g42 " }, rec_path)
      nb._notice_log = {}
      local n0, l0 = #notes, size_of(LUALOG)
      signal_session(s, "sigkill")
      need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
      chk(label .. ": the first notice reads a lost session or connection",
        nb._notice_log[1] == T("restarting", "session or connection lost"), vim.inspect(nb._notice_log[1]))
      need(label .. ": the notebook is restored with its kernel", restored_with_kernel(nb), notice_of(nb))
      H.wait(500)
      local ltext = log_from(l0)
      chk(label .. ": the new start said the record is from elsewhere",
        count_lines(ltext, "jupynvim-prev-exit: elsewhere " .. s.pgid) == 1, ltext)
      chk(label .. ": the lost session stays what it was said, once, and no signal is named",
        count_lines(ltext, "jupynvim-core (fake) exited (session or connection lost)") == 1 and
        not ltext:find("(SIGKILL)", 1, true) and #notices_with(nb, "SIGKILL") == 0, table.concat(nb._notice_log, " | "))
      chk(label .. ": code=255 is shown nowhere", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
    end

    -- round 18: the command runs with the default dispositions of HUP, INT
    -- and TERM. The waiting sh traps them with a command, and a caught signal
    -- is the default again in the program it starts; a signal the sh ignored
    -- would stay ignored in the backend and its kernels (an ignored SIGINT
    -- breaks the kernel interrupt).
    round_start("round 18")
    do
      local label = "G42 round 18"
      local py = dir .. "/g42-dispositions.py"
      vim.fn.writefile({
        "import signal as s",
        "names = [n for n in ('SIGHUP', 'SIGINT', 'SIGTERM') if s.getsignal(getattr(s, n)) == s.SIG_IGN]",
        "print('ignored: ' + (' '.join(names) or 'none'))",
      }, py)
      local probe = dir .. "/g42-dispositions"
      vim.fn.writefile({ "#!/bin/sh", 'exec "' .. python .. '" -I "' .. py .. '"' }, probe)
      vim.fn.setfperm(probe, "rwxr-xr-x")
      local cmd = J._build_ssh_cmd({ host = "fake-host", core_path = probe, label = "fake" })
      local r = ended(vim.system(cmd, { text = true }), 10000)
      chk(label .. ": the command ran under the wrapper", r.code == 0 and (r.stdout or ""):find("ignored: ", 1, true) ~= nil,
        vim.inspect(r))
      chk(label .. ": HUP, INT and TERM are not ignored in it", (r.stdout or ""):find("ignored: none", 1, true) ~= nil,
        vim.inspect(r.stdout))
    end

    -- round 19: a session that has run for more than 7 days keeps its record
    -- when another editor's start sweeps the folder, and a kill of it is then
    -- named; a record of 9 days whose shell is gone, and one of another host,
    -- are swept
    round_start("round 19")
    do
      local label = "G42 round 19"
      local sleeper = dir .. "/g42-sleeper19"
      make_sleeper(sleeper)
      local tokens_a, tokens_b = {}, {}
      local function with_tokens(tokens, f)
        local keep = J._exit_tokens
        J._exit_tokens = tokens
        local res = f()
        J._exit_tokens = keep
        return res
      end
      local function wrapper(tokens, core_path)
        local cmd = with_tokens(tokens, function()
          return J._build_ssh_cmd({ host = "fake-host", core_path = core_path, label = "fake" })
        end)
        return vim.system(cmd, { text = true })
      end
      local d = exits_dir()
      local rec_a = d .. "/" .. with_tokens(tokens_a, token_of)
      local a = wrapper(tokens_a, sleeper)
      need(label .. ": the long session has a record", H.wait(10000, function() return (read_record(rec_a) or ""):match("^run %d+ ") ~= nil end),
        "no record")
      need(label .. ": its backend is up", H.wait(10000, function() return sleepers_up(sleeper) >= 1 end), "no sleeper")
      local pa = tonumber((read_record(rec_a) or ""):match("^run (%d+) "))
      local host = vim.trim(vim.fn.system({ "uname", "-n" }))
      need(label .. ": the host has a name", host ~= "" and (read_record(rec_a) or ""):find(" " .. host .. " ", 1, true) ~= nil,
        host .. " / " .. vim.inspect(read_record(rec_a)))
      local old = os.time() - 9 * 86400
      vim.uv.fs_utime(rec_a, old, old)
      vim.fn.writefile({ "run 999999 " .. host .. " " }, d .. "/gone-here")
      vim.fn.writefile({ "run " .. vim.fn.getpid() .. " another-host " }, d .. "/another-host")
      vim.uv.fs_utime(d .. "/gone-here", old, old)
      vim.uv.fs_utime(d .. "/another-host", old, old)
      local b = ended(wrapper(tokens_b, "/usr/bin/true"), 10000)
      chk(label .. ": another editor's session started and ended", b.code == 0, vim.inspect(b))
      chk(label .. ": the record of the session that still runs is kept", (read_record(rec_a) or ""):match("^run " .. pa .. " ") ~= nil,
        vim.inspect(read_record(rec_a)))
      chk(label .. ": a record of this host whose shell is gone is swept", vim.uv.fs_stat(d .. "/gone-here") == nil)
      chk(label .. ": a record of another host is swept", vim.uv.fs_stat(d .. "/another-host") == nil)
      kill_session(pa, "sigkill")
      local res_a = ended(a, 10000)
      chk(label .. ": the long session was killed", res_a.code == 255, vim.inspect(res_a))
      local c = ended(wrapper(tokens_a, "/usr/bin/true"), 10000)
      chk(label .. ": its next start names the kill", (c.stderr or ""):find("jupynvim-prev-exit: killed " .. pa, 1, true) ~= nil,
        vim.inspect(c))
      -- a record that cannot be read is swept quietly, and judged by nothing the
      -- start read before it: here the record of the token's session that
      -- still runs, of this host
      local sleeper2 = dir .. "/g42-sleeper19b"
      make_sleeper(sleeper2)
      local a2 = wrapper(tokens_a, sleeper2)
      need(label .. ": a second long session has a record", H.wait(10000, function()
        local p = tonumber((read_record(rec_a) or ""):match("^run (%d+) "))
        return p ~= nil and p ~= pa
      end), vim.inspect(read_record(rec_a)))
      need(label .. ": its backend is up", H.wait(10000, function() return sleepers_up(sleeper2) >= 1 end), "no sleeper")
      local pa2 = tonumber((read_record(rec_a) or ""):match("^run (%d+) "))
      vim.fn.writefile({ "run 999999 " .. host .. " " }, d .. "/unreadable")
      vim.uv.fs_utime(d .. "/unreadable", old, old)
      vim.uv.fs_chmod(d .. "/unreadable", 0)
      local e = ended(wrapper(tokens_a, "/usr/bin/true"), 10000)
      vim.uv.fs_chmod(d .. "/unreadable", tonumber("600", 8))
      chk(label .. ": the start read the session that still runs", (e.stderr or ""):find("jupynvim-prev-exit: alive " .. pa2, 1, true) ~= nil,
        vim.inspect(e))
      chk(label .. ": an old record that cannot be read is swept", vim.uv.fs_stat(d .. "/unreadable") == nil)
      chk(label .. ": and nothing but the prev-exit line is on stderr", vim.trim(e.stderr or "") == "jupynvim-prev-exit: alive " .. pa2,
        vim.inspect(e.stderr))
      -- a folder the sweep cannot remove from: the old record stays, nothing is said
      vim.fn.writefile({ "run 999999 " .. host .. " " }, d .. "/stuck")
      vim.uv.fs_utime(d .. "/stuck", old, old)
      vim.uv.fs_chmod(d, tonumber("500", 8))
      local f = ended(wrapper(tokens_b, "/usr/bin/true"), 10000)
      vim.uv.fs_chmod(d, tonumber("700", 8))
      chk(label .. ": a sweep that cannot remove says nothing", f.code == 0 and (f.stderr or "") == "", vim.inspect(f))
      chk(label .. ": and the record stays", vim.uv.fs_stat(d .. "/stuck") ~= nil)
      kill_session(pa2, "sigkill")
      ended(a2, 10000)
    end

    -- round 15: every login shell the host has runs the wrapper the same way
    -- (the record is kept and read, the name is the same)
    do
      local empty_home = dir .. "/g42-shell-home"
      vim.fn.mkdir(empty_home, "p")
      local shells = {}
      for _, path in ipairs({ "/bin/sh", "/bin/bash" }) do
        if vim.fn.executable(path) == 1 then shells[#shells + 1] = { name = path:match("[^/]+$"), shell = path } end
      end
      for _, name in ipairs({ "dash", "ksh", "mksh", "zsh", "fish" }) do
        local path = vim.fn.exepath(name)
        if path ~= "" then shells[#shells + 1] = { name = name, shell = path } end
      end
      for _, name in ipairs({ "tcsh", "csh" }) do
        local path = vim.fn.exepath(name)
        if path ~= "" then shells[#shells + 1] = { name = name, shell = path, home = empty_home } end
      end
      info("G42 round 15 shells: " .. table.concat(vim.tbl_map(function(r) return r.name end, shells), ", "))
      local zdotdir0 = vim.env.ZDOTDIR
      for _, r in ipairs(shells) do
        local label = "G42 round 15 " .. r.name
        round_start(label, { JNV_FAKE_LOGIN_SHELL = r.shell })
        vim.env.HOME = r.home or home0
        vim.env.ZDOTDIR = empty_home
        local o = open_nb("g42r15", { alias = "fake" })
        local nb, cl = o.nb, J.clients.fake
        need(label .. ": the backend sent its first frame",
          H.wait(10000, function() return cl.info ~= nil and tonumber(cl.info.pid) ~= nil end), "no backend_info")
        local core = tonumber(cl.info.pid)
        local pg = pgid_of(core)
        local rec_path = exits_dir() .. "/" .. token_of()
        chk(label .. ": the shell keeps a record of its session", (read_record(rec_path) or ""):match("^run " .. pg .. " ") ~= nil,
          vim.inspect(read_record(rec_path)))
        nb._notice_log = {}
        local n0, l0 = #notes, size_of(LUALOG)
        local rec = { pid = core, kernels = H.kernel_pids(core) }
        kill_session(pg, "sigkill")
        kernels_of(rec)
        need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
        chk(label .. ": the first notice reads a lost session or connection",
          nb._notice_log[1] == T("restarting", "session or connection lost"), vim.inspect(nb._notice_log[1]))
        need(label .. ": the notebook is restored", H.wait(40000, function() return back(nb) end), notice_of(nb))
        H.wait(5000, function() return #notices_with(nb, T("restarting", "SIGKILL")) >= 1 end)
        chk(label .. ": the record gave the name SIGKILL", #notices_with(nb, T("restarting", "SIGKILL")) == 1 and
          count_lines(log_from(l0), "jupynvim-core (fake) exited (SIGKILL)") == 1, table.concat(nb._notice_log, " | "))
        chk(label .. ": code=255 is shown nowhere", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
      end
      vim.env.ZDOTDIR = zdotdir0
      vim.env.HOME = home0
    end
  end)
  vim.env.HOME = home0
  env_back()
  if restore_build then restore_build() end
  chk("G42 the rounds ran", ok, tostring(err))
  reset_world()
end)

-- G43: exit 253 of a Slurm alias, and the lines a refinement must not rewrite.
--
-- round 1: srun exits 253 for a step that ran out of memory; the relay here
-- (`/bin/sh -c "$CORE; exit 253"`) exits 253 when its backend ends, whatever
-- ended it. Round 2: the respawn fails, so the first line stands and a record
-- the editor reads later does not rename the failure. Round 3: the guard
-- trips before a respawn is tried, and the guard's line stands.
case("G43 exit 253", function()
  reset_world()
  local cache0 = J._slurm_cache
  local env_back = save_fake_env()
  local restore_build
  local ok, err = pcall(function()
    local relay = { "/bin/sh", "-c", CORE .. "; exit 253" }
    for i, r in ipairs({
      { "under a Slurm job", "cache", "out of memory (SIGKILL)" },
      { "under a profile's slurm string", "profile", "out of memory (SIGKILL)" },
      { "without Slurm", nil, "code=253" },
    }) do
      reset_world()
      local label = "G43 round 1 " .. r[1]
      J._slurm_cache = r[2] == "cache" and { fake = "srun --jobid=40962291 --overlap --unbuffered" } or {}
      J.config.remote = J.config.remote or {}
      J.config.remote.fake = { host = "fake-host", transport_cmd = relay, slurm = r[2] == "profile" and "srun -p GPU-shared" or nil }
      J._binary_verified = J._binary_verified or {}
      J._binary_verified.fake = true
      local o = open_nb("g43r1-" .. i, { alias = "fake" })
      local nb = o.nb
      need(label .. ": the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
      local cl = J.clients.fake
      need(label .. ": the backend answered", H.wait(10000, function() return cl.heard == true and cl.info ~= nil end), "no backend_info")
      nb._notice_log = {}
      local n0, l0 = #notes, size_of(LUALOG)
      local rec = { pid = tonumber(cl.info.pid), kernels = H.kernel_pids(cl.info.pid) }
      vim.uv.kill(tonumber(cl.info.pid), "sigkill")
      kernels_of(rec)
      need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
      chk(label .. ": the first notice names " .. r[3], nb._notice_log[1] == T("restarting", r[3]), vim.inspect(nb._notice_log[1]))
      need(label .. ": the notebook is restored", H.wait(40000, function() return back(nb) end), notice_of(nb))
      H.wait(2000, function() return notice_of(nb) == T("restored_kernel") end)
      local ltext = log_from(l0)
      chk(label .. ": the Lua log has " .. r[3] .. " once",
        count_lines(ltext, "jupynvim-core (fake) exited (" .. r[3] .. ")") == 1, ltext)
      chk(label .. ": code=253 is shown only as the code it is", (r[3] == "code=253") == shows_code(nb, n0, l0, "code=253"),
        table.concat(nb._notice_log, " | "))
      chk(label .. ": there was no prev-exit line and no refinement", not ltext:find("jupynvim-prev-exit", 1, true), ltext)
    end

    restore_build = use_fake_session()
    -- round 2: the respawn fails; the first line stands and a later record
    -- does not rename the failure
    do
      reset_world()
      restore_build()
      restore_build = use_fake_session()
      for _, k in ipairs(FAKE_ENV) do vim.env[k] = nil end
      vim.env.JNV_FAKE_SESSION = "1"
      J._exit_tokens = {}
      J._last_exit = nil
      vim.fn.delete(vim.env.XDG_STATE_HOME .. "/jupynvim/exits", "rf")
      local label = "G43 round 2"
      local s = live_remote("g43r2")
      local nb = s.nb
      -- the new session is refused with a banner line: the host never answers
      vim.env.JNV_FAKE_EXIT, vim.env.JNV_FAKE_BANNER = "255", "1"
      nb._notice_log = {}
      local n0, l0 = #notes, size_of(LUALOG)
      signal_session(s, "sigkill")
      need(label .. ": the editor noticed the exit", H.wait(20000, function() return #nb._notice_log >= 1 end), "no notice")
      chk(label .. ": the first notice reads a lost session or connection",
        nb._notice_log[1] == T("restarting", "session or connection lost"), vim.inspect(nb._notice_log[1]))
      need(label .. ": the notebook is blocked", H.wait(20000, function() return blocked(nb) end), notice_of(nb) .. " / " .. all_since(n0))
      H.wait(300)
      local why = "connection failed: fake-ssh banner line 1: authorized use only"
      chk(label .. ": the failed respawn says a failed connection with the stderr line",
        notice_of(nb) == T("respawn_failed_remote", "fake", why, "fake"), notice_of(nb))
      chk(label .. ": code=255 is shown nowhere", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
      -- the host is back: the new session reads the record of the old one
      vim.env.JNV_FAKE_EXIT, vim.env.JNV_FAKE_BANNER = nil, nil
      J.recover()
      need(label .. ": the notebook is restored by :JupynvimRecover", H.wait(40000, function() return nb.detached == nil and back(nb) end), notice_of(nb))
      H.wait(2000, function() return notice_of(nb) == T("restored_kernel") end)
      local ltext = log_from(l0)
      chk(label .. ": the record read later renames neither the failure nor the first line",
        #notices_with(nb, "SIGKILL") == 0 and not ltext:find("(SIGKILL)", 1, true) and
        count_lines(ltext, "jupynvim-core (fake) exited (session or connection lost)") == 1, table.concat(nb._notice_log, " | ") .. " / " .. ltext)
      chk(label .. ": the failed start is named once", count_lines(ltext, "jupynvim-core (fake) exited (connection failed)") == 1, ltext)
      chk(label .. ": code=255 is shown nowhere after the recovery", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
    end

    -- round 3: the guard trips on the exit, so no respawn is tried and no
    -- notice of a restart is replaced; :JupynvimRecover reads the record
    -- afterwards and the Lua log names the signal, the guard's line stays
    do
      reset_world()
      restore_build()
      restore_build = use_fake_session()
      for _, k in ipairs(FAKE_ENV) do vim.env[k] = nil end
      vim.env.JNV_FAKE_SESSION = "1"
      J._exit_tokens = {}
      J._last_exit = nil
      vim.fn.delete(vim.env.XDG_STATE_HOME .. "/jupynvim/exits", "rf")
      local label = "G43 round 3"
      local s = live_remote("g43r3")
      local nb = s.nb
      J._crash_limit = 1
      nb._notice_log = {}
      local n0, l0 = #notes, size_of(LUALOG)
      local spawns = counter.n
      signal_session(s, "sigkill")
      need(label .. ": the notebook is blocked by the guard", H.wait(20000, function() return blocked(nb) end), notice_of(nb) .. " / " .. all_since(n0))
      H.wait(500)
      chk(label .. ": no respawn was tried", counter.n == spawns, ("%d -> %d"):format(spawns, counter.n))
      chk(label .. ": the first notice reads a lost session or connection",
        nb._notice_log[1] == T("restarting", "session or connection lost"), vim.inspect(nb._notice_log[1]))
      local guard_text = notice_of(nb)
      chk(label .. ": the guard's line stands", guard_text:find("keeps crashing", 1, true) ~= nil, guard_text)
      chk(label .. ": the exit is waiting for its record", J._last_exit ~= nil and J._last_exit.refine == true, vim.inspect(J._last_exit))
      chk(label .. ": code=255 is shown nowhere", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
      J._crash_limit = 3
      J.recover()
      need(label .. ": the notebook is restored by :JupynvimRecover", H.wait(40000, function() return nb.detached == nil and back(nb) end), notice_of(nb))
      H.wait(2000, function() return notice_of(nb) == T("restored_kernel") end)
      H.wait(300)
      local ltext = log_from(l0)
      chk(label .. ": the Lua log names the signal once, when the record was read",
        count_lines(ltext, "jupynvim-core (fake) exited (SIGKILL)") == 1, ltext)
      chk(label .. ": no notice of a restart took the guard's place", #notices_with(nb, T("restarting", "SIGKILL")) == 0,
        table.concat(nb._notice_log, " | "))
      chk(label .. ": code=255 is shown nowhere after the recovery", not shows_code(nb, n0, l0), table.concat(nb._notice_log, " | "))
    end
  end)
  J._slurm_cache = cache0
  J._crash_limit = 3
  env_back()
  if restore_build then restore_build() end
  chk("G43 the rounds ran", ok, tostring(err))
  reset_world()
end)

-- G43b: the release check of a step that runs out of memory
-- (tests/lib/restart/psc_exit_check.sh) needs a cluster and a job, so a run on
-- the real thing is a release step by hand. Here it runs through
-- tests/lib/remote/fake_ssh.py with a fake srun: with srun's 253 it prints
-- 253 twice (the step as the login shell gets it, then the backend's command
-- in the wrapper J._build_ssh_cmd makes) and passes; with anything else it
-- fails and says which run ended with what.
case("G43b the PSC exit check script, dry run through fake ssh", function()
  local python = vim.fn.exepath("python3")
  need("G43b python3 is found", python ~= "")
  local script = vim.fn.getcwd() .. "/tests/lib/restart/psc_exit_check.sh"
  local bin = dir .. "/g43b-bin"
  vim.fn.mkdir(bin, "p")
  local function fake_srun(code)
    vim.fn.writefile({ "#!/bin/sh", "exit " .. code }, bin .. "/srun")
    vim.fn.setfperm(bin .. "/srun", "rwxr-xr-x")
  end
  local function run(args, env)
    local e = vim.tbl_extend("force", vim.fn.environ(), { PATH = bin .. ":" .. vim.env.PATH }, env or {})
    return vim.system(vim.list_extend({ "bash", script }, args), { text = true, env = e }):wait(120000)
  end
  local function lines_with(text, needle)
    local n = 0
    for l in (text or ""):gmatch("[^\n]+") do
      if l:find(needle, 1, true) then n = n + 1 end
    end
    return n
  end
  local ssh = { python, "-I", FAKE_SSH, "fake-host" }
  local with_job = vim.list_extend(vim.list_slice(ssh), { "--", "12345" })

  local syntax = vim.system({ "bash", "-n", script }, { text = true }):wait(20000)
  chk("G43b the script parses", syntax.code == 0, vim.inspect(syntax))

  fake_srun(253)
  local ok = run(with_job)
  chk("G43b srun's 253 passes", ok.code == 0, vim.inspect(ok))
  chk("G43b it prints 253 twice, once per run", lines_with(ok.stdout, "exit 253") == 2 and
    lines_with(ok.stdout, "plain: exit 253") == 1 and lines_with(ok.stdout, "wrapper: exit 253") == 1, vim.inspect(ok.stdout))
  for _, code in ipairs({ 0, 1, 137, 143 }) do
    fake_srun(code)
    local bad = run(with_job)
    chk("G43b srun exiting " .. code .. " fails", bad.code == 1 and lines_with(bad.stdout, "exit " .. code) == 2 and
      (bad.stderr or ""):find("ended with " .. code .. ", not 253", 1, true) ~= nil, vim.inspect(bad))
  end
  fake_srun(253)
  local dead = run(with_job, { JNV_FAKE_EXIT = "255" })
  chk("G43b a host that never answers fails with its 255", dead.code == 1 and lines_with(dead.stdout, "exit 255") == 2,
    vim.inspect(dead))
  local nojob = run(vim.list_slice(ssh))
  chk("G43b no job id is a usage error", nojob.code == 2 and (nojob.stderr or ""):find("usage:", 1, true) ~= nil, vim.inspect(nojob))
  local badjob = run(vim.list_extend(vim.list_slice(ssh), { "--", "12 345" }))
  chk("G43b a job id that is not one is a usage error", badjob.code == 2, vim.inspect(badjob))
  local nohost = run({ "--", "12345" })
  chk("G43b no ssh words is a usage error", nohost.code == 2, vim.inspect(nohost))
  -- Run by hand: the script's folder is in the caller's temp dir and goes at
  -- the end, also when the script is interrupted
  local function alone(extra)
    return vim.tbl_extend("force", vim.fn.environ(), { PATH = bin .. ":" .. vim.env.PATH }, extra or {})
  end
  -- TMPDIR unset (a Linux login has none): the system's temp dir, never the
  -- home folder (here one it cannot write)
  do
    local home = dir .. "/g43b-home"
    vim.fn.mkdir(home, "p")
    vim.fn.setfperm(home, "r-x------")
    local e = alone({ HOME = home })
    e.TMPDIR = nil
    local r = vim.system(vim.list_extend({ "bash", script }, with_job), { text = true, env = e, clear_env = true }):wait(120000)
    vim.fn.setfperm(home, "rwx------")
    chk("G43b with TMPDIR unset the check runs and prints 253 twice", r.code == 0 and lines_with(r.stdout, "exit 253") == 2,
      vim.inspect(r))
    chk("G43b and leaves nothing in the home folder", #vim.fn.readdir(home) == 0, table.concat(vim.fn.readdir(home), " "))
  end
  -- interrupted while the first run waits (INT from the keyboard, TERM from a
  -- kill, HUP from a closed terminal): nothing is left in its temp dir. The
  -- signal goes to every process of the check, as a terminal sends it to its
  -- foreground job (by pid, tests/audit): bash takes an INT that its child
  -- outlived for the child's own and carries on
  local function tree(root)
    local kids, all = {}, { root }
    for _, l in ipairs(vim.fn.systemlist({ "ps", "-axo", "pid=,ppid=" })) do
      local pid, ppid = l:match("^%s*(%d+)%s+(%d+)")
      if pid then kids[tonumber(ppid)] = kids[tonumber(ppid)] or {}; table.insert(kids[tonumber(ppid)], tonumber(pid)) end
    end
    local i = 1
    while all[i] do
      for _, k in ipairs(kids[all[i]] or {}) do all[#all + 1] = k end
      i = i + 1
    end
    return all
  end
  for _, sig in ipairs({ { "sigint", 130 }, { "sigterm", 143 }, { "sighup", 129 } }) do
    local tmp = dir .. "/g43b-tmp-" .. sig[1]
    vim.fn.delete(tmp, "rf")
    vim.fn.mkdir(tmp, "p")
    vim.fn.writefile({ "#!/bin/sh", "sleep 3", "exit 253" }, bin .. "/srun")
    local p = vim.system(vim.list_extend({ "bash", script }, with_job), { text = true, env = alone({ TMPDIR = tmp }), clear_env = true })
    local made = H.wait(30000, function() return vim.fn.glob(tmp .. "/psc-exit-check.*") ~= "" end)
    chk("G43b " .. sig[1] .. ": the check had made its folder", made, table.concat(vim.fn.readdir(tmp), " "))
    for _, pid in ipairs(tree(p.pid)) do vim.uv.kill(pid, sig[1]) end
    local r = p:wait(30000)
    chk("G43b " .. sig[1] .. ": the check ends with " .. sig[2] .. " and makes no second run",
      r.code == sig[2] and lines_with(r.stdout, "wrapper:") == 0, vim.inspect(r))
    chk("G43b " .. sig[1] .. ": and leaves nothing in its temp dir", #vim.fn.readdir(tmp) == 0, table.concat(vim.fn.readdir(tmp), " "))
  end
  fake_srun(253)

  -- what each run sends: the step plain, then the backend's command in the
  -- wrapper (the srun words, the editor's token for the check)
  local seen = dir .. "/g43b-words"
  vim.fn.delete(seen)
  vim.fn.writefile({ "#!/bin/sh", [[for a; do last=$a; done]], [[printf '%s\n' "$last" >> ]] .. seen, "exit 253" }, bin .. "/ssh")
  vim.fn.setfperm(bin .. "/ssh", "rwxr-xr-x")
  local recorded = run({ "ssh", "-o", "BatchMode=yes", "psc", "--", "40962291" })
  local words = vim.fn.filereadable(seen) == 1 and vim.fn.readfile(seen) or {}
  chk("G43b the real ssh words are used and the check passes", recorded.code == 0 and #words == 2, vim.inspect({ recorded, words }))
  chk("G43b the plain run is the step as it is", words[1] == [[srun --jobid=40962291 --overlap --mem=64M python3 -c "b=bytearray(512<<20)"]],
    vim.inspect(words[1]))
  local prefix = [[exec env JNV_CMD='srun --jobid=40962291 --overlap --mem=64M python3 -c "b=bytearray(512<<20)"' JNV_REC=]]
  local second = words[2] or ""
  chk("G43b the second run is the wrapper around the same step",
    second:sub(1, #prefix) == prefix and second:sub(#prefix + 1):match("^%x+ /bin/sh %-c '") ~= nil, vim.inspect(second))
  vim.fn.delete(bin .. "/ssh")
end)

-- G44: with only the backend gone and the host reachable, :w writes the remote
-- file itself, over one ssh channel (J._remote_save): the editor's copy in the
-- file's own form, its mode and its link kept, and the copy in the state
-- directory only when that write fails. Every round runs a real backend
-- through tests/lib/remote/fake_ssh.py, kills its session so that the guard
-- trips (J._crash_limit 1) and the notebook is blocked, edits a cell and types
-- :w. The save's own `ssh` word is a stand-in first on PATH (g44_ssh.py,
-- written here): it logs its argv, fails as ssh does with no BatchMode=yes
-- (it would ask for a password) or on a terminal, and otherwise hands the
-- command to fake_ssh.py, so the script runs under a real /bin/sh on local
-- paths. Every notebook holds a 200 KiB PNG output, so each round's bytes
-- cross the pipe both ways in many chunks.
--   1 a plain file keeps its mode, a symlink keeps its link and its target is
--   written, a read-only folder writes in place; 2 the host gone: the copy,
--   the buffer modified, the line fitted, and a second :w tries ssh again;
--   3 the argv: BatchMode=yes, the alias's control socket, the login host,
--   no probe; 4 a Slurm alias whose job ended goes through the login host,
--   never srun; 5 a path with a space, quotes, $ and non-ASCII letters, and
--   one with shell syntax, is data; 6 a read-only file in a writable folder is
--   replaced keeping its mode, in a read-only folder the copy is made; 7 a
--   file changed since the open is written over; 8 :wa with two notebooks:
--   one channel each, in order; 9 :w!; 10 a host that is slow past the bound:
--   the process killed, the copy; 11 a file that is missing is made; 12 a
--   notebook whose restore is in flight waits for it and saves through the
--   backend, no ssh; 13 a jupynvim:// plain file (D54: no session, its write
--   fails with its line and keeps its edits); 14 a link that drops while the
--   bytes are sent leaves the file whole; 15 a banner on stdout before the
--   answer; 16 every login shell the host has; 17 a host with no realpath
--   keeps a link; 18 "/~/x" is the host's $HOME/x; 19 a hard link is written
--   in place; 20 an encoder that raises changes nothing; 21 a profile with a
--   custom transport (or none, or no host) has no channel to write through;
--   22 an answer that is not the script's changes nothing; 23 a file that does
--   not parse gives no tree; 24 a pipe at the path is refused at once; 25 a
--   file its own user cannot read is replaced in the default form.
case("G44 :w writes the remote file when only the backend is gone", function()
  local Ipynb = require("jupynvim.notebook.ipynb")
  local python = vim.fn.exepath("python3")
  need("G44 python3 is found", python ~= "")
  local function sq(s) return "'" .. (s:gsub("'", [['\'']])) .. "'" end
  local bin = dir .. "/g44-bin"
  vim.fn.mkdir(bin, "p")
  local calls_log = dir .. "/g44-calls.jsonl"
  vim.fn.writefile(vim.split([=[
import json, os, subprocess, sys
argv = sys.argv[1:]
log = os.environ.get("JNV_G44_LOG")

def note(kind, **kw):
    if log:
        with open(log, "a") as f:
            f.write(json.dumps(dict(kind=kind, **kw)) + "\n")

if "-O" in argv:
    note("probe", argv=argv)
    sys.exit(255)
batch = any(argv[i] == "-o" and argv[i + 1] == "BatchMode=yes" for i in range(len(argv) - 1))
note("save", argv=argv, tty=os.isatty(0), batch=batch, pid=os.getpid())
if not batch or os.isatty(0):
    sys.stderr.write("fake-ssh: would ask for a password\n")
    sys.exit(255)
if os.environ.get("JNV_G44_SLEEP"):
    os.execv("/bin/sleep", ["sleep", os.environ["JNV_G44_SLEEP"]])
if os.environ.get("JNV_G44_GARBAGE"):
    sys.stdout.write("jupynvim-old not-a-number\n")
    sys.stdout.flush()
    sys.exit(0)
if os.environ.get("JNV_G44_BANNER_OUT"):
    sys.stdout.write("Welcome to fake-host\nUse of this system is monitored\n")
    sys.stdout.flush()
cmd = [sys.executable, "-I", os.environ["JNV_G44_FAKE_SSH"]] + argv
cut = os.environ.get("JNV_G44_CUT")
if not cut:
    os.execv(sys.executable, cmd)
p = subprocess.Popen(cmd, stdin=subprocess.PIPE)
data, want = b"", int(cut)
while len(data) < want:
    chunk = os.read(0, want - len(data))
    if not chunk:
        break
    data += chunk
p.stdin.write(data)
p.stdin.close()
sys.exit(p.wait())
]=], "\n", { plain = true }), bin .. "/g44_ssh.py")
  vim.fn.writefile({ "#!/bin/sh", ("exec %s -I %s \"$@\""):format(sq(python), sq(bin .. "/g44_ssh.py")) }, bin .. "/ssh")
  vim.fn.setfperm(bin .. "/ssh", "rwxr-xr-x")

  local function calls()
    local saves, probes = {}, 0
    if vim.fn.filereadable(calls_log) == 1 then
      for _, l in ipairs(vim.fn.readfile(calls_log)) do
        local dok, rec = pcall(vim.json.decode, l)
        if dok and type(rec) == "table" then
          if rec.kind == "save" then saves[#saves + 1] = rec else probes = probes + 1 end
        end
      end
    end
    return saves, probes
  end
  local recovered = vim.fn.stdpath("state") .. "/jupynvim/recovered"
  local function recovered_files()
    local t = {}
    for _, p in ipairs(vim.fn.globpath(recovered, "**", true, true)) do
      if vim.fn.isdirectory(p) == 0 then t[#t + 1] = p end
    end
    return t
  end
  local function big_notebook(path)
    local model = H.fixture_model()
    model.cells[4].outputs[1].data["image/png"] = vim.base64.encode(require("png_fixture")(256, 201, 7))
    -- no kernel for this language: the start fails at once and starts no process
    model.metadata.kernelspec = { display_name = "none", language = "g44none", name = "g44-none" }
    model.metadata.language_info = { name = "g44none" }
    local f = assert(io.open(path, "wb"))
    f:write(H.json_sorted(H.file_form(model)))
    f:close()
    return model.cells[4].outputs[1].data["image/png"]
  end
  local function sh_out(cmd) return vim.trim(vim.fn.system({ "sh", "-c", cmd })) end
  local function mode_of(path) local st = vim.uv.fs_stat(path); return st and st.mode % 4096 or nil end
  local function octal(m) return m and ("%o"):format(m) or "nil" end

  local SHIM_ENV = { "JNV_G44_LOG", "JNV_G44_FAKE_SSH", "JNV_G44_SLEEP", "JNV_G44_BANNER_OUT", "JNV_G44_CUT", "JNV_G44_GARBAGE" }
  local path0, home0, zdotdir0 = vim.env.PATH, vim.env.HOME, vim.env.ZDOTDIR
  local env_back = save_fake_env()
  local cache0, restore_build = J._slurm_cache, nil
  local perms = {}   -- folders made read-only, put back at the end
  local plain_bufs = {}

  local function new_round(label, opts)
    opts = opts or {}
    reset_world()
    if restore_build then restore_build() end
    restore_build = use_fake_session()
    for _, k in ipairs(FAKE_ENV) do vim.env[k] = nil end
    for _, k in ipairs(SHIM_ENV) do vim.env[k] = nil end
    vim.env.JNV_FAKE_SESSION = "1"
    vim.env.JNV_G44_LOG, vim.env.JNV_G44_FAKE_SSH = calls_log, FAKE_SSH
    vim.fn.delete(calls_log)
    J._slurm_cache = {}
    J._crash_limit = opts.limit or 1
    J._remote_save_ms = opts.bound or 10000
    local rs = {}
    for i, name in ipairs(opts.names or { opts.name }) do
      local path = (opts.dir or dir) .. "/" .. name
      local real = (opts.reals and opts.reals[i]) or path
      local png = big_notebook(real)
      local n0 = #notes
      local buf = J.open(path, { alias = "fake" })
      -- a remote open returns with its placeholder and fills it on the answer
      -- (v0.5.0 w2-fastopen)
      H.wait(30000, function() return buf ~= nil and NB.get(buf) ~= nil end)
      local nb = buf and NB.get(buf)
      need(label .. ": the notebook " .. name .. " opens", nb ~= nil, all_since(n0))
      rs[#rs + 1] = { nb = nb, buf = buf, win = vim.api.nvim_get_current_win(), path = path, real = real, png = png, label = label }
    end
    local cl = J.clients.fake
    need(label .. ": the backend answered", H.wait(15000, function()
      return cl ~= nil and cl.info ~= nil and tonumber(cl.info.pid) ~= nil
    end), "no backend_info")
    for _, r in ipairs(rs) do wait_kernel(r.nb) end
    local core = tonumber(cl.info.pid)
    for _, r in ipairs(rs) do r.core, r.pgid, r.cl = core, pgid_of(core), cl end
    return rs[1], rs
  end
  -- the backend's session ends with a signal; the guard trips at the first crash
  local function crash(r)
    signal_session(r, "sigkill")
    need(r.label .. ": the notebook is blocked", H.wait(20000, function() return blocked(r.nb) end), notice_of(r.nb))
  end
  local function edit(r, text)
    set_source(r.nb, "c2", text)
    J._sync_model(r.nb)
  end
  -- one :w (or other command); how long it took, and what the notifies and the log gained
  local function typed(cmd)
    local rec = { n1 = #notes, l1 = size_of(LUALOG), before = #recovered_files(), t0 = vim.uv.hrtime() }
    rec.ok, rec.err = pcall(vim.cmd, cmd or "write")
    rec.ms = ms_since(rec.t0)
    return rec
  end
  local function expect(r, old)
    return Ipynb.encode(r.nb:to_model(), old and (Ipynb.read_tree(old)) or nil)
  end
  -- every check of a write that went through
  local function saved(label, r, old, rec, what)
    local got = H.read(r.real)
    local want = expect(r, old)
    H.wait(300)
    local errs = level_since(rec.n1, ERROR)
    chk(label .. ": the write ran", rec.ok, tostring(rec.err))
    chk(label .. ": the buffer is not modified", vim.bo[r.buf].modified == false)
    chk(label .. ": the file is the editor's copy in the file's own form", got == want, first_diff(got, want))
    local doc = decode_file(r.real)
    chk(label .. ": the edit is in it", src_of(file_cell(doc, "c2")) == (what or "y = 2  # g44 edit"), vim.inspect(src_of(file_cell(doc, "c2"))))
    local png = file_cell(doc, "c3") and file_cell(doc, "c3").outputs[1].data["image/png"]
    chk(label .. ": the 200 KiB image is whole", png == r.png and #png > 200 * 1024, tostring(png and #png))
    chk(label .. ": no ERROR", #errs == 0, table.concat(errs, " | "))
    chk(label .. ": nothing new under recovered/", #recovered_files() == rec.before, table.concat(recovered_files(), " "))
    chk(label .. ": within the bound", rec.ms < 9000, tostring(rec.ms))
    local saves = calls()
    chk(label .. ": one ssh channel", #saves >= 1, tostring(#saves))
  end
  -- the argv of a channel: BatchMode, the alias's control socket, the login host, no srun, no terminal
  local function argv_ok(label, c)
    local a = c.argv
    local words = " " .. table.concat(a, " ", 1, #a - 1) .. " "
    chk(label .. ": the argv has -T and -o BatchMode=yes, and stdin is no terminal",
      words:find(" -T ", 1, true) ~= nil and words:find(" -o BatchMode=yes ", 1, true) ~= nil and c.batch == true and c.tty == false, words)
    chk(label .. ": the argv names the alias's control socket",
      words:find(" -o ControlPath=" .. vim.fn.stdpath("cache") .. "/jupynvim/cm-fake ", 1, true) ~= nil, words)
    chk(label .. ": the host is the last word before the command", a[#a - 1] == "fake-host", tostring(a[#a - 1]))
    chk(label .. ": no srun anywhere", not table.concat(a, " "):find("srun", 1, true), table.concat(a, " "))
    local script = (a[#a] or ""):match("^exec env JNV_P=.* /bin/sh %-c '([^']*)'$")
    chk(label .. ": the command is exec env JNV_P=<path> /bin/sh -c '<script>'", script ~= nil, tostring(a[#a]))
    chk(label .. ": the script is one line of printable ASCII with no quote, backslash or bang",
      script ~= nil and not script:find("[^%g ]") and not script:find("[\\!']"), tostring(script))
    return script
  end
  local function copy_line(r)
    local whole = T("remote_copy", "fake", expected_copy(r.path), "fake", "fake")
    return whole
  end
  -- every check of a write that failed and made the copy
  local function copied(label, r, old_bytes, rec)
    local errs = errors_settled(rec.n1, 10000)
    local copy = expected_copy(r.path)
    chk(label .. ": the remote file is as it was", H.read(r.real) == old_bytes, first_diff(H.read(r.real), old_bytes))
    chk(label .. ": the buffer is still modified", vim.bo[r.buf].modified == true)
    chk(label .. ": the copy is the editor's copy", H.read(copy) == model_bytes(r.nb), first_diff(H.read(copy), model_bytes(r.nb)))
    local want = J._fit_own(copy_line(r))
    chk(label .. ": one ERROR, the copy line fitted", #errs == 1 and errs[1] == want and vim.api.nvim_strwidth(errs[1]) <= vim.v.echospace,
      table.concat(errs, " | "))
    chk(label .. ": the Lua log has the whole line and names the remote path",
      count_lines(log_from(rec.l1), copy_line(r)) >= 1 and count_lines(log_from(rec.l1), "fake:" .. r.real) >= 1, log_from(rec.l1):sub(-400))
    chk(label .. ": one copy more under recovered/", #recovered_files() == rec.before + 1, table.concat(recovered_files(), " "))
    chk(label .. ": within the bound", rec.ms < (J._remote_save_ms or 10000) + 5000, tostring(rec.ms))
  end

  local ok, err = pcall(function()
    vim.env.PATH = bin .. ":" .. path0

    -- round 1: a plain file keeps its mode; a symlink stays a link and its
    -- target is written; a folder that cannot be written to takes the write in place
    do
      local label = "G44 round 1 plain"
      local r = new_round(label, { name = "g44r1.ipynb" })
      vim.fn.setfperm(r.real, "rw-r-----")
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      local rec = typed()
      saved(label, r, old, rec)
      chk(label .. ": the mode is the old one", mode_of(r.real) == tonumber("640", 8), octal(mode_of(r.real)))
      local saves, probes = calls()
      chk(label .. ": exactly one channel, and no probe of the master", #saves == 1 and probes == 0, ("%d %d"):format(#saves, probes))
      if saves[1] then argv_ok(label, saves[1]) end
    end
    do
      local label = "G44 round 1 symlink"
      vim.fn.mkdir(dir .. "/g44-real", "p")
      local link, target = dir .. "/g44r1l.ipynb", dir .. "/g44-real/g44r1t.ipynb"
      vim.fn.delete(link)
      vim.uv.fs_symlink(target, link)
      local r = new_round(label, { name = "g44r1l.ipynb", reals = { target } })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(target)
      local ino0 = vim.uv.fs_stat(target).ino
      local rec = typed()
      r.real = target
      saved(label, r, old, rec)
      chk(label .. ": the target was replaced through a temporary file (a new inode: a failure would have left the old file whole)",
        vim.uv.fs_stat(target).ino ~= ino0)
      local st = vim.uv.fs_lstat(link)
      chk(label .. ": the link is still a link to the same target", st and st.type == "link" and vim.uv.fs_readlink(link) == target,
        vim.inspect(st and st.type) .. " " .. tostring(vim.uv.fs_readlink(link)))
    end
    do
      local label = "G44 round 1 read-only folder"
      local sub = dir .. "/g44-rodir"
      vim.fn.delete(sub, "rf")
      vim.fn.mkdir(sub, "p")
      local r = new_round(label, { name = "g44r1d.ipynb", dir = sub })
      crash(r)
      vim.fn.setfperm(sub, "r-xr-xr-x")
      perms[#perms + 1] = sub
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      local rec = typed()
      saved(label, r, old, rec)
      chk(label .. ": the folder holds the notebook only (written in place, no temporary file left)",
        table.concat(vim.fn.readdir(sub), " ") == "g44r1d.ipynb", table.concat(vim.fn.readdir(sub), " "))
      vim.fn.setfperm(sub, "rwxr-xr-x")
    end

    -- round 2: the host does not answer: the copy, the buffer modified, and a
    -- second :w tries ssh again
    do
      local label = "G44 round 2"
      local r = new_round(label, { name = "g44r2.ipynb" })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      vim.env.JNV_FAKE_EXIT = "255"
      local rec = typed()
      copied(label, r, old, rec)
      chk(label .. ": ssh was tried once", #calls() == 1, tostring(#calls()))
      vim.env.JNV_FAKE_EXIT = nil
      local rec2 = typed()
      saved(label .. " part 2", r, old, rec2)
      chk(label .. " part 2: ssh was tried again (two channels in all)", #calls() == 2, tostring(#calls()))
    end

    -- round 3: no ControlMaster up (the stand-in answers `ssh -O check` with 255 and a prompt
    -- would fail): the save asks for none
    do
      local label = "G44 round 3"
      local r = new_round(label, { name = "g44r3.ipynb" })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      local rec = typed()
      saved(label, r, old, rec)
      local saves, probes = calls()
      chk(label .. ": one channel, BatchMode, no terminal, no probe", #saves == 1 and probes == 0 and saves[1].batch == true and saves[1].tty == false,
        vim.inspect(saves))
      -- the profile's own ssh_args (a list, or a function of the profile) come before the host
      J.config.remote.fake.ssh_args = { "-o", "Compression=no" }
      edit(r, "y = 2  # g44 edit 2")
      local rec2 = typed()
      J.config.remote.fake.ssh_args = function() return { "-o", "ServerAliveCountMax=9" } end
      edit(r, "y = 2  # g44 edit 3")
      local rec3 = typed()
      local all = calls()
      local w2 = all[2] and (" " .. table.concat(all[2].argv, " ", 1, #all[2].argv - 1) .. " ") or ""
      local w3 = all[3] and (" " .. table.concat(all[3].argv, " ", 1, #all[3].argv - 1) .. " ") or ""
      chk(label .. ": the profile's ssh_args list is in the argv, before the host", w2:find(" -o Compression=no fake%-host ") ~= nil, w2)
      chk(label .. ": and a function's list", w3:find(" -o ServerAliveCountMax=9 fake%-host ") ~= nil and not w3:find("Compression", 1, true), w3)
      chk(label .. ": both writes went through", rec2.ok and rec3.ok and vim.bo[r.buf].modified == false and
        src_of(file_cell(decode_file(r.real), "c2")) == "y = 2  # g44 edit 3", tostring(rec2.err or rec3.err))
    end

    -- round 4: a Slurm alias whose job ended while the login node answers: the
    -- save goes through the login host, never through srun
    do
      local label = "G44 round 4"
      local r = new_round(label, { name = "g44r4.ipynb" })
      crash(r)
      J._slurm_cache = { fake = "srun --jobid='4096' --overlap --unbuffered" }
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      local rec = typed()
      saved(label, r, old, rec)
      local saves = calls()
      chk(label .. ": one channel, and its argv names the login host and no srun", #saves == 1 and saves[1].argv[#saves[1].argv - 1] == "fake-host" and
        not table.concat(saves[1].argv, " "):find("srun", 1, true), vim.inspect(saves))
      J._slurm_cache = {}
    end

    -- round 5: the path is data, never part of the script
    for i, name in ipairs({ "nb $x 'q' \u{8a08}\u{7b97}.ipynb", "a;b|c&d`true`$(true)<e>f*?\"g.ipynb" }) do
      local label = "G44 round 5 " .. i
      local marker = dir .. "/g44-marker" .. i
      vim.fn.delete(marker)
      local r = new_round(label, { name = name })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      local rec = typed()
      saved(label, r, old, rec)
      local saves = calls()
      local script = saves[1] and (saves[1].argv[#saves[1].argv]:match("/bin/sh %-c '([^']*)'$") or "")
      chk(label .. ": the script does not hold the path", script ~= nil and not script:find(name, 1, true) and not script:find("$x", 1, true) and
        not script:find("\u{8a08}", 1, true), tostring(script))
      chk(label .. ": the file is at the path as named, and no other file was made", vim.fn.filereadable(r.real) == 1 and
        vim.fn.filereadable(marker) == 0, table.concat(vim.fn.readdir(dir), " "))
    end

    -- round 6: a read-only file in a writable folder is replaced keeping its
    -- mode; in a read-only folder it cannot be and the copy is made
    do
      local label = "G44 round 6a"
      local r = new_round(label, { name = "g44r6a.ipynb" })
      vim.fn.setfperm(r.real, "r--r--r--")
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      -- `write!`: the path exists here, so Neovim itself refuses a plain :w on a
      -- file this user cannot write (E505); a remote file has no local path
      local rec = typed("write!")
      saved(label, r, old, rec)
      chk(label .. ": the mode is r--r--r--", mode_of(r.real) == tonumber("444", 8), octal(mode_of(r.real)))
      chk(label .. ": no temporary file is left", table.concat(vim.tbl_filter(function(n) return n:find("jupynvim-save", 1, true) end,
        vim.fn.readdir(dir)), " ") == "")
    end
    do
      local label = "G44 round 6b"
      local sub = dir .. "/g44-rodir6"
      vim.fn.delete(sub, "rf")
      vim.fn.mkdir(sub, "p")
      local r = new_round(label, { name = "g44r6b.ipynb", dir = sub })
      vim.fn.setfperm(r.real, "r--r--r--")
      crash(r)
      vim.fn.setfperm(sub, "r-xr-xr-x")
      perms[#perms + 1] = sub
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      local rec = typed("write!")
      copied(label, r, old, rec)
      vim.fn.setfperm(sub, "rwxr-xr-x")
    end

    -- round 7: a file changed on the remote since the open is written over, as a
    -- local :w does, in the form of the file as it is now
    do
      local label = "G44 round 7"
      local r = new_round(label, { name = "g44r7.ipynb" })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local other = H.fixture_model()
      other.cells[3].source = "z = 3  # changed on the remote"
      local f = assert(io.open(r.real, "wb"))
      f:write(vim.json.encode(H.file_form(other)) .. "\n")
      f:close()
      local old = H.read(r.real)
      local rec = typed()
      saved(label, r, old, rec)
      chk(label .. ": the changed file's form (not sorted, one line more) guided the write", H.read(r.real) ~= expect(r, nil))
    end

    -- round 8: :wa with two notebooks of one alias: one channel each, in order
    do
      local label = "G44 round 8"
      local r, rs = new_round(label, { names = { "g44r8a.ipynb", "g44r8b.ipynb" } })
      crash(rs[1])
      for _, x in ipairs(rs) do edit(x, "y = 2  # g44 edit") end
      local olds = { H.read(rs[1].real), H.read(rs[2].real) }
      local rec = typed("wall")
      for i, x in ipairs(rs) do saved(label .. " " .. i, x, olds[i], rec) end
      local saves = calls()
      local order = {}
      for _, c in ipairs(saves) do
        for i, x in ipairs(rs) do
          if c.argv[#c.argv]:find(x.real, 1, true) then order[#order + 1] = i end
        end
      end
      chk(label .. ": two channels, the first notebook's first", #saves == 2 and table.concat(order, ",") == "1,2", table.concat(order, ",") .. " / " .. #saves)
    end

    -- round 9: :w! writes the same path
    do
      local label = "G44 round 9"
      local r = new_round(label, { name = "g44r9.ipynb" })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      local rec = typed("write!")
      saved(label, r, old, rec)
      chk(label .. ": one channel", #calls() == 1, tostring(#calls()))
    end

    -- round 10: a host that answers too slowly: the process is killed at the
    -- bound, no process of the stand-in is left, and the copy is made
    do
      local label = "G44 round 10"
      local r = new_round(label, { name = "g44r10.ipynb", bound = 1500 })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      vim.env.JNV_G44_SLEEP = "120"
      local rec = typed()
      copied(label, r, old, rec)
      local saves = calls()
      chk(label .. ": the write waited for the bound", rec.ms >= 1400, tostring(rec.ms))
      local pid = saves[1] and saves[1].pid
      chk(label .. ": the stand-in's process is gone", pid ~= nil and H.wait(5000, function() return not alive(pid) end), tostring(pid))
      vim.env.JNV_G44_SLEEP = nil
    end

    -- round 11: a file that is missing is made, in the form of a new notebook,
    -- with the mode a plain write has
    do
      local label = "G44 round 11"
      local r = new_round(label, { name = "g44r11.ipynb" })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      vim.fn.delete(r.real)
      local rec = typed()
      saved(label, r, nil, rec)
      local um = tonumber(sh_out("umask"), 8)
      local want = bit.band(tonumber("666", 8), bit.bnot(um))
      chk(label .. ": the mode is the one a plain write has", mode_of(r.real) == want, octal(mode_of(r.real)) .. " want " .. octal(want))
    end

    -- round 12: a notebook whose restore is in flight waits for it, then saves
    -- through its new backend, with no ssh channel
    do
      local label = "G44 round 12"
      local r = new_round(label, { name = "g44r12.ipynb", limit = 3 })
      local build = J._build_ssh_cmd
      J._build_ssh_cmd = function(spec)
        local c = build(spec)
        return { "/bin/sh", "-c", 'sleep 3; exec "$@"', "sh", unpack(c) }
      end
      edit(r, "y = 2  # g44 edit")
      signal_session(r, "sigkill")
      need(label .. ": the notebook is detached, its restore on its way",
        H.wait(20000, function() return r.nb.detached ~= nil end), notice_of(r.nb))
      chk(label .. ": the restore is not over", r.nb.detached ~= nil and not r.nb.detached.blocked)
      local rec = typed()
      J._build_ssh_cmd = build
      H.wait(300)
      chk(label .. ": the write ran and the buffer is not modified", rec.ok and vim.bo[r.buf].modified == false, tostring(rec.err))
      chk(label .. ": the save waited for the restore", rec.ms >= 2000 and rec.ms < 30000, tostring(rec.ms))
      local doc = decode_file(r.real)
      chk(label .. ": the file holds the edit", src_of(file_cell(doc, "c2")) == "y = 2  # g44 edit", vim.inspect(src_of(file_cell(doc, "c2"))))
      chk(label .. ": no ssh channel, nothing under recovered/", #calls() == 0 and #recovered_files() == rec.before,
        ("%d %d"):format(#calls(), #recovered_files()))
    end

    -- round 13 (D54): a jupynvim:// plain file has no session: its write fails with
    -- its line fitted, an ERROR as every failed write's line (H0747), and keeps
    -- its edits; nothing over ssh, no copy
    do
      local label = "G44 round 13"
      local r = new_round(label, { name = "g44r13.ipynb" })
      local plain = dir .. "/g44r13.txt"
      vim.fn.writefile({ "one" }, plain)
      vim.cmd("edit " .. vim.fn.fnameescape("jupynvim://fake" .. plain))
      local pbuf = vim.api.nvim_get_current_buf()
      need(label .. ": the plain file is read", H.wait(15000, function()
        return vim.api.nvim_buf_get_lines(pbuf, 0, 1, false)[1] == "one"
      end), table.concat(vim.api.nvim_buf_get_lines(pbuf, 0, -1, false), "|"))
      crash(r)
      vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "two" })
      local rec = typed()
      H.wait(500)
      local whole = T("blocked_call_remote", "fake", "fake")
      local warns, errs = level_since(rec.n1, WARN), level_since(rec.n1, ERROR)
      chk(label .. ": one ERROR, the blocked line fitted, and no WARN", #errs == 1 and errs[1] == J._fit_own(whole) and #warns == 0,
        table.concat(warns, " | ") .. " / " .. table.concat(errs, " | "))
      chk(label .. ": the buffer is still modified", vim.bo[pbuf].modified == true)
      chk(label .. ": the file is as it was", vim.fn.readfile(plain)[1] == "one", vim.inspect(vim.fn.readfile(plain)))
      chk(label .. ": nothing went over ssh and nothing is under recovered/", #calls() == 0 and #recovered_files() == rec.before,
        ("%d %d"):format(#calls(), #recovered_files()))
      pcall(vim.api.nvim_buf_delete, pbuf, { force = true })
    end

    -- round 14: a link that drops while the bytes are sent leaves the file whole
    do
      local label = "G44 round 14"
      local r = new_round(label, { name = "g44r14.ipynb" })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      vim.env.JNV_G44_CUT = "6000"
      local rec = typed()
      copied(label, r, old, rec)
      chk(label .. ": no temporary file is left next to the notebook", table.concat(vim.tbl_filter(function(n) return n:find("jupynvim-save", 1, true) end,
        vim.fn.readdir(dir)), " ") == "")
      vim.env.JNV_G44_CUT = nil
    end

    -- round 15: a banner on stdout before the answer (a shell startup file that
    -- prints) does not hide it
    do
      local label = "G44 round 15"
      local r = new_round(label, { name = "g44r15.ipynb" })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      vim.env.JNV_G44_BANNER_OUT = "1"
      local rec = typed()
      saved(label, r, old, rec)
      vim.env.JNV_G44_BANNER_OUT = nil
    end

    -- round 16: every login shell the host has reads the command the same way
    do
      local empty_home = dir .. "/g44-shell-home"
      vim.fn.mkdir(empty_home, "p")
      local shells = {}
      for _, p in ipairs({ "/bin/sh", "/bin/bash" }) do
        if vim.fn.executable(p) == 1 then shells[#shells + 1] = { name = p:match("[^/]+$"), shell = p } end
      end
      for _, name in ipairs({ "dash", "ksh", "mksh", "zsh", "fish" }) do
        local p = vim.fn.exepath(name)
        if p ~= "" then shells[#shells + 1] = { name = name, shell = p } end
      end
      for _, name in ipairs({ "tcsh", "csh" }) do
        local p = vim.fn.exepath(name)
        if p ~= "" then shells[#shells + 1] = { name = name, shell = p, home = empty_home } end
      end
      info("G44 round 16 shells: " .. table.concat(vim.tbl_map(function(s) return s.name end, shells), ", "))
      for _, s in ipairs(shells) do
        local label = "G44 round 16 " .. s.name
        local r = new_round(label, { name = "g44r16" .. s.name .. ".ipynb" })
        crash(r)
        edit(r, "y = 2  # g44 edit")
        local old = H.read(r.real)
        vim.env.JNV_FAKE_LOGIN_SHELL = s.shell
        vim.env.HOME = s.home or home0
        vim.env.ZDOTDIR = empty_home
        local rec = typed()
        vim.env.JNV_FAKE_LOGIN_SHELL = nil
        vim.env.HOME, vim.env.ZDOTDIR = home0, zdotdir0
        saved(label, r, old, rec)
      end
    end

    -- round 17: a host with no realpath: a symbolic link still stays a link
    -- (written through, in place)
    do
      local label = "G44 round 17"
      local tools = dir .. "/g44-tools"
      vim.fn.mkdir(tools, "p")
      for _, t in ipairs({ "cat", "dirname", "wc", "stat", "mktemp", "rm", "chmod", "mv", "env" }) do
        local exe = vim.fn.exepath(t)
        if exe ~= "" and not vim.uv.fs_lstat(tools .. "/" .. t) then vim.uv.fs_symlink(exe, tools .. "/" .. t) end
      end
      need(label .. ": the stand-in tools have no realpath", vim.uv.fs_lstat(tools .. "/realpath") == nil)
      vim.fn.mkdir(dir .. "/g44-real17", "p")
      local link, target = dir .. "/g44r17.ipynb", dir .. "/g44-real17/g44r17t.ipynb"
      vim.fn.delete(link)
      vim.uv.fs_symlink(target, link)
      local r = new_round(label, { name = "g44r17.ipynb", reals = { target } })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(target)
      local ino0 = vim.uv.fs_stat(target).ino
      vim.env.PATH = bin .. ":" .. tools
      local rec = typed()
      vim.env.PATH = bin .. ":" .. path0
      r.real = target
      saved(label, r, old, rec)
      local st = vim.uv.fs_lstat(link)
      chk(label .. ": the link is still a link to the same target", st and st.type == "link" and vim.uv.fs_readlink(link) == target,
        vim.inspect(st and st.type))
      chk(label .. ": the target was written in place (the same inode)", vim.uv.fs_stat(target).ino == ino0)
    end

    -- round 18: the name "/~/x" is the home of the host, spelled as the backend does
    do
      local label = "G44 round 18"
      local r = new_round(label, { name = "g44r18.ipynb" })
      local home = dir .. "/g44-home"
      vim.fn.mkdir(home, "p")
      vim.fn.delete(home .. "/g44r18.ipynb")
      local f = assert(io.open(home .. "/g44r18.ipynb", "wb"))
      f:write("OLD BODY")
      f:close()
      vim.env.JNV_FAKE_HOME = home
      local seen
      local wok, why = J._remote_save("fake", "/~/g44r18.ipynb", function(body) seen = body; return "NEW BODY" end, 10000)
      vim.env.JNV_FAKE_HOME = nil
      chk(label .. ": the write went through", wok == true, tostring(why))
      chk(label .. ": the encoder got the old body of $HOME/g44r18.ipynb", seen == "OLD BODY", tostring(seen))
      chk(label .. ": the file in the home holds the new body", H.read(home .. "/g44r18.ipynb") == "NEW BODY", tostring(H.read(home .. "/g44r18.ipynb")))
      chk(label .. ": and no file named /~ or ~ was made", vim.fn.isdirectory(dir .. "/~") == 0 and vim.fn.filereadable("/~/g44r18.ipynb") == 0)
    end

    -- round 19: a notebook with another name (a hard link) is written in place,
    -- so both names hold the edit
    do
      local label = "G44 round 19"
      local r = new_round(label, { name = "g44r19.ipynb" })
      local twin = dir .. "/g44r19-twin.ipynb"
      vim.fn.delete(twin)
      vim.uv.fs_link(r.real, twin)
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      local rec = typed()
      saved(label, r, old, rec)
      chk(label .. ": the other name holds the edit too, as the same file", H.read(twin) == H.read(r.real) and
        vim.uv.fs_stat(twin).ino == vim.uv.fs_stat(r.real).ino and vim.uv.fs_stat(twin).nlink == 2,
        tostring(vim.uv.fs_stat(twin).nlink))
    end

    -- round 20: an encoder that raises changes nothing
    do
      local label = "G44 round 20"
      local r = new_round(label, { name = "g44r20.ipynb" })
      local old = H.read(r.real)
      local ok2, res, why = pcall(J._remote_save, "fake", r.real, function() error("boom") end, 10000)
      chk(label .. ": the call gave nil and a reason", ok2 and res == nil and tostring(why):find("could not be encoded", 1, true) ~= nil,
        vim.inspect({ ok2, res, why }))
      chk(label .. ": the file is as it was and no temporary file is left", H.read(r.real) == old and table.concat(vim.tbl_filter(
        function(n) return n:find("jupynvim-save", 1, true) end, vim.fn.readdir(dir)), " ") == "")
    end

    -- round 21: a profile with a custom transport has no ssh channel: the copy, no ssh
    do
      local label = "G44 round 21 transport"
      local r = new_round(label, { name = "g44r21.ipynb" })
      crash(r)
      J.config.remote.fake.transport_cmd = { "/usr/bin/false" }
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      local rec = typed()
      copied(label, r, old, rec)
      chk(label .. ": no ssh channel was tried", #calls() == 0, tostring(#calls()))
    end
    -- the profile is missing, or has no host
    do
      local label = "G44 round 21 profile"
      local r = new_round(label, { name = "g44r21b.ipynb" })
      local enc = function() return "x" end
      local ok1, res1, why1 = pcall(J._remote_save, "nosuchalias", r.real, enc, 1000)
      J.config.remote.fake.host = nil
      local ok2, res2, why2 = pcall(J._remote_save, "fake", r.real, enc, 1000)
      chk(label .. ": an alias with no profile and a profile with no host give nil and a reason, and no ssh was run",
        ok1 and res1 == nil and why1 ~= nil and ok2 and res2 == nil and why2 ~= nil and #calls() == 0, vim.inspect({ ok1, res1, why1, ok2, res2, why2 }))
    end

    -- round 22: an answer that is not the save script's changes nothing and says so
    do
      local label = "G44 round 22"
      local r = new_round(label, { name = "g44r22.ipynb" })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local old = H.read(r.real)
      vim.env.JNV_G44_GARBAGE = "1"
      local rec = typed()
      copied(label, r, old, rec)
      chk(label .. ": the log says why", count_lines(log_from(rec.l1), "not the save script") >= 1, log_from(rec.l1):sub(-300))
      vim.env.JNV_G44_GARBAGE = nil
    end

    -- round 23: a file that does not parse gives no tree: the editor's copy in the default form
    do
      local label = "G44 round 23"
      local r = new_round(label, { name = "g44r23.ipynb" })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      local f = assert(io.open(r.real, "wb"))
      f:write("this is not json\n")
      f:close()
      local old = H.read(r.real)
      local rec = typed()
      saved(label, r, nil, rec)
      chk(label .. ": and it replaced the text that was there", H.read(r.real) ~= old)
    end

    -- round 24: a path that is not a regular file (a pipe) is refused at once: a
    -- write into it would wait for a reader
    do
      local label = "G44 round 24"
      local r = new_round(label, { name = "g44r24.ipynb" })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      vim.fn.delete(r.real)
      need(label .. ": the notebook's path is a pipe now", vim.system({ "mkfifo", r.real }):wait(10000).code == 0)
      local before = #recovered_files()
      local rec = typed("write!")
      local errs = errors_settled(rec.n1, 10000)
      local st = vim.uv.fs_lstat(r.real)
      chk(label .. ": the write ran and the buffer is still modified", rec.ok and vim.bo[r.buf].modified == true, tostring(rec.err))
      chk(label .. ": the path is still a pipe", st ~= nil and st.type == "fifo", vim.inspect(st and st.type))
      chk(label .. ": the copy was made, one ERROR", #recovered_files() == before + 1 and #errs == 1, table.concat(errs, " | "))
      chk(label .. ": at once (not at the bound), and the log says why", rec.ms < 5000 and
        count_lines(log_from(rec.l1), "not a regular file: ") >= 1, tostring(rec.ms) .. " " .. log_from(rec.l1):sub(-300))
    end

    -- round 25: a file its own user cannot read has no old form to keep: the
    -- editor's copy in the default form replaces it, with its mode
    do
      local label = "G44 round 25"
      local r = new_round(label, { name = "g44r25.ipynb" })
      crash(r)
      edit(r, "y = 2  # g44 edit")
      vim.fn.setfperm(r.real, "---------")
      local rec = typed("write!")
      vim.fn.setfperm(r.real, "rw-------")
      saved(label, r, nil, rec)
    end
  end)
  vim.env.PATH, vim.env.HOME, vim.env.ZDOTDIR = path0, home0, zdotdir0
  for _, p in ipairs(perms) do vim.fn.setfperm(p, "rwxr-xr-x") end
  for _, k in ipairs(SHIM_ENV) do vim.env[k] = nil end
  env_back()
  J._slurm_cache, J._remote_save_ms = cache0, nil
  if restore_build then restore_build() end
  chk("G44 the rounds ran", ok, tostring(err))
  reset_world()
end)

-- G45: :JupynvimUseJob takes a Slurm job id and nothing else: digits, with a
-- _<task> or +<component> part. Anything else (the placeholder of a hint typed
-- as written, a word, two words) is a usage error that touches nothing: the
-- running backend stays, nothing starts, the cache is as it was. The id goes
-- into the srun words in single quotes, which the remote /bin/sh takes off.
case("G45 :JupynvimUseJob takes only a Slurm job id", function()
  local cache0 = J._slurm_cache
  local python = vim.fn.exepath("python3")
  need("G45 python3 is found", python ~= "")
  local Explorer = require("jupynvim.remote.explorer")
  local ok, err = pcall(function()
    reset_world()
    J.config.remote = J.config.remote or {}
    J.config.remote.fake = { host = "fake-host", core_path = CORE }
    J._binary_verified = J._binary_verified or {}
    J._binary_verified.fake = true
    local OLD = "srun --jobid='5' --overlap --unbuffered"
    J._slurm_cache = { fake = OLD }
    local marker = dir .. "/g45-marker"
    vim.fn.delete(marker)
    local master = { up = true, logins = 0, local_core = CORE }
    local real_build = J._build_ssh_cmd   -- with_fake_ssh puts its own in the way
    with_fake_ssh(master, function()
      local cl = J.client_for("fake")
      need("G45 a backend of the alias runs", H.wait(15000, function()
        return cl.heard == true and cl.info ~= nil and tonumber(cl.info.pid) ~= nil
      end), "no answer")
      local pid0, spawns0 = cl.pid, counter.n
      -- the hint typed as written, a word, a bad part, two words, shell syntax
      for _, word in ipairs({ "<new jobid>", "<jobid>", "12a", "1;2", "1 2", "4096_", "_7", "4096+", "+1", "4096_7_8", "4096+1+2",
        "4096.5", "-5", "0x10", "1e3", "\u{663}\u{664}", "1;touch " .. marker, "$(touch " .. marker .. ")", "`touch " .. marker .. "`" }) do
        local label = "G45 " .. word
        local n0 = #notes
        local rok, rerr = ex("JupynvimUseJob fake " .. word)
        local errs = level_since(n0, ERROR)
        chk(label .. ": the command ran", rok, tostring(rerr))
        chk(label .. ": one ERROR, the usage line naming the word", #errs == 1 and errs[1] == J._fit_own(T("use_job_usage", word)),
          table.concat(errs, " | ") .. " / want " .. T("use_job_usage", word))
        -- not by the notice table alone (a table that dropped the word would agree with itself)
        -- (a word too long for the room is cut in the shorter forms: its first 12 bytes stay)
        chk(label .. ": the line has the word as typed and says it is not a Slurm job id",
          errs[1] ~= nil and errs[1]:find(word:sub(1, 12), 1, true) ~= nil and errs[1]:find("not a Slurm job id", 1, true) ~= nil,
          tostring(errs[1]))
        chk(label .. ": the cache is as it was", J._slurm_cache.fake == OLD, tostring(J._slurm_cache.fake))
        chk(label .. ": the running backend is the same one, and nothing was started",
          J.clients.fake == cl and cl.pid == pid0 and alive(pid0) and counter.n == spawns0, ("%s %s %d %d"):format(tostring(J.clients.fake == cl), tostring(alive(pid0)),
          counter.n, spawns0))
      end
      chk("G45 no shell syntax ran", vim.fn.filereadable(marker) == 0)
      -- the ids it takes
      for _, id in ipairs({ "4096", "4096_7", "4096+1", "0042", "12345678901234567890" }) do
        local label = "G45 " .. id
        local n0 = #notes
        local rok, rerr = ex("JupynvimUseJob fake " .. id)
        chk(label .. ": the command ran, no ERROR", rok and #level_since(n0, ERROR) == 0, tostring(rerr) .. " " .. table.concat(level_since(n0, ERROR), " | "))
        chk(label .. ": the cache holds the id quoted", J._slurm_cache.fake == ("srun --jobid='%s' --overlap --unbuffered"):format(id), tostring(J._slurm_cache.fake))
        need(label .. ": the alias runs in the job", H.wait(20000, function()
          return all_since(n0):find("jupynvim: fake -> job " .. id, 1, true) ~= nil
        end), all_since(n0))
        pcall(function() Explorer.reset("fake") end)
        chk(label .. ": a new backend answered", J.clients.fake ~= nil and J.clients.fake ~= cl and J.clients.fake.heard == true)
        cl = J.clients.fake
        -- the words the remote shell reads: the srun stand-in sees the id as it was typed
        local bin = dir .. "/g45-bin"
        vim.fn.mkdir(bin, "p")
        local seen = dir .. "/g45-seen"
        vim.fn.delete(seen)
        vim.fn.writefile({ "#!/bin/sh", [[printf '%s\n' "$@" > ]] .. seen }, bin .. "/srun")
        vim.fn.setfperm(bin .. "/srun", "rwxr-xr-x")
        local c = real_build({ host = "fake-host", label = "fake", core_path = "/usr/bin/true" })
        local env = vim.tbl_extend("force", vim.fn.environ(), { PATH = bin .. ":" .. vim.env.PATH })
        local run = vim.system({ python, "-I", FAKE_SSH, "fake-host", c[#c] }, { text = true, env = env }):wait(30000)
        local got = vim.fn.filereadable(seen) == 1 and vim.fn.readfile(seen) or {}
        chk(label .. ": srun gets --jobid=" .. id .. " without quotes", run.code == 0 and got[1] == "--jobid=" .. id,
          vim.inspect(run) .. " " .. vim.inspect(got))
      end
      -- no id clears the job
      local n1 = #notes
      local rok = ex("JupynvimUseJob fake")
      chk("G45 no id clears the job, no ERROR", rok and J._slurm_cache.fake == nil and #level_since(n1, ERROR) == 0, tostring(J._slurm_cache.fake))
      H.wait(5000, function() return all_since(n1):find("jupynvim: fake -> ", 1, true) ~= nil end)
      pcall(function() Explorer.reset("fake") end)
    end)
  end)
  J._slurm_cache = cache0
  chk("G45 the rounds ran", ok, tostring(err))
  reset_world()
end)

-- G45b: use_job called from Lua (a config or a script) with a number, not the
-- word the command passes: a whole number from 0 to 2^53 - 1 is its decimal
-- digits (the released version put a number into the srun words through %s),
-- and every other number, and true or a table, is refused with the usage line
-- like any other word that is not a job id. No job (nil), false (the Lua "no
-- value" of `use_job(alias, in_job and id)`) and the empty word clear it, as
-- the released version did and as G45 shows for the command.
case("G45b use_job takes a whole number as its digits", function()
  local cache0 = J._slurm_cache
  local python = vim.fn.exepath("python3")
  need("G45b python3 is found", python ~= "")
  local Explorer = require("jupynvim.remote.explorer")
  local ok, err = pcall(function()
    reset_world()
    J.config.remote = J.config.remote or {}
    J.config.remote.fake = { host = "fake-host", core_path = CORE }
    J._binary_verified = J._binary_verified or {}
    J._binary_verified.fake = true
    local OLD = "srun --jobid='5' --overlap --unbuffered"
    J._slurm_cache = { fake = OLD }
    local master = { up = true, logins = 0, local_core = CORE }
    local real_build = J._build_ssh_cmd   -- with_fake_ssh puts its own in the way
    with_fake_ssh(master, function()
      local cl = J.client_for("fake")
      need("G45b a backend of the alias runs", H.wait(15000, function()
        return cl.heard == true and cl.info ~= nil and tonumber(cl.info.pid) ~= nil
      end), "no answer")
      -- a whole number below 2^53 is taken as its digits (the digits spelled out, so the
      -- case does not agree with the code through the same format call)
      for _, row in ipairs({ { 4096, "4096" }, { 2 ^ 31, "2147483648" }, { 2 ^ 53 - 1, "9007199254740991" } }) do
        local v, d = row[1], row[2]
        local label = "G45b " .. d
        chk(label .. ": the digits are those of string.format", d == string.format("%d", v), d)
        local n0 = #notes
        local rok, rerr = pcall(J.use_job, "fake", v)
        chk(label .. ": the call raised nothing, no ERROR", rok and #level_since(n0, ERROR) == 0,
          tostring(rerr) .. " " .. table.concat(level_since(n0, ERROR), " | "))
        chk(label .. ": the cache holds the digits quoted", J._slurm_cache.fake == ("srun --jobid='%s' --overlap --unbuffered"):format(d),
          tostring(J._slurm_cache.fake))
        -- chk, not need: every whole number is its own round, each one's result stands alone
        chk(label .. ": the alias runs in the job", H.wait(20000, function()
          return all_since(n0):find("jupynvim: fake -> job " .. d, 1, true) ~= nil
        end), all_since(n0))
        pcall(function() Explorer.reset("fake") end)
        chk(label .. ": a new backend answered", J.clients.fake ~= nil and J.clients.fake ~= cl and J.clients.fake.heard == true)
        cl = J.clients.fake
        if v == 4096 then
          -- the words the remote shell reads: the srun stand-in sees the digits
          local bin = dir .. "/g45b-bin"
          vim.fn.mkdir(bin, "p")
          local seen = dir .. "/g45b-seen"
          vim.fn.delete(seen)
          vim.fn.writefile({ "#!/bin/sh", [[printf '%s\n' "$@" > ]] .. seen }, bin .. "/srun")
          vim.fn.setfperm(bin .. "/srun", "rwxr-xr-x")
          local c = real_build({ host = "fake-host", label = "fake", core_path = "/usr/bin/true" })
          local env = vim.tbl_extend("force", vim.fn.environ(), { PATH = bin .. ":" .. vim.env.PATH })
          local run = vim.system({ python, "-I", FAKE_SSH, "fake-host", c[#c] }, { text = true, env = env }):wait(30000)
          local got = vim.fn.filereadable(seen) == 1 and vim.fn.readfile(seen) or {}
          chk(label .. ": srun gets --jobid=" .. d .. " without quotes", run.code == 0 and got[1] == "--jobid=" .. d,
            vim.inspect(run) .. " " .. vim.inspect(got))
        end
      end
      -- every other number, and a value that is not a number or a string: the usage
      -- line, once, and nothing else is touched
      local pid0, spawns0 = cl.pid, counter.n
      local before = J._slurm_cache.fake
      for _, row in ipairs({ { 4096.5, "4096.5" }, { -5, "-5" }, { math.huge, "math.huge" }, { 0 / 0, "0/0" },
        { 2 ^ 53, "2^53" }, { true, "true" }, { {}, "a table" } }) do
        local v = row[1]
        local label = "G45b " .. row[2]
        local n0 = #notes
        local rok, rerr = pcall(J.use_job, "fake", v)
        local errs = level_since(n0, ERROR)
        chk(label .. ": the call raised nothing", rok, tostring(rerr))
        chk(label .. ": one ERROR, the usage line naming the word", #errs == 1 and errs[1] == J._fit_own(T("use_job_usage", tostring(v))),
          table.concat(errs, " | ") .. " / want " .. T("use_job_usage", tostring(v)))
        -- not by the notice table alone (a table that dropped the word would agree with itself)
        chk(label .. ": the line has the value as tostring writes it and says it is not a Slurm job id",
          errs[1] ~= nil and errs[1]:find(tostring(v):sub(1, 12), 1, true) ~= nil and errs[1]:find("not a Slurm job id", 1, true) ~= nil,
          tostring(errs[1]))
        chk(label .. ": the cache is as it was", J._slurm_cache.fake == before, tostring(J._slurm_cache.fake))
        chk(label .. ": the running backend is the same one, and nothing was started",
          J.clients.fake == cl and cl.pid == pid0 and alive(pid0) and counter.n == spawns0, ("%s %s %d %d"):format(tostring(J.clients.fake == cl),
          tostring(alive(pid0)), counter.n, spawns0))
      end
      -- no job, false and the empty word clear it (a job is set again before each):
      -- the cache is empty, no ERROR, and the alias is said to run on the login node
      -- (the profile has no slurm command of its own)
      for _, round in ipairs({ { "no job", function() return pcall(J.use_job, "fake") end },
        { "false", function() return pcall(J.use_job, "fake", false) end },
        { "the empty word", function() return pcall(J.use_job, "fake", "") end } }) do
        J._slurm_cache.fake = OLD
        local n1 = #notes
        local rok, rerr = round[2]()
        chk("G45b " .. round[1] .. " clears it, no ERROR", rok and J._slurm_cache.fake == nil and #level_since(n1, ERROR) == 0,
          tostring(rerr) .. " " .. tostring(J._slurm_cache.fake) .. " " .. table.concat(level_since(n1, ERROR), " | "))
        chk("G45b " .. round[1] .. ": the alias runs on the login node", H.wait(20000, function()
          return all_since(n1):find("jupynvim: fake -> login node (no slurm)", 1, true) ~= nil
        end), all_since(n1))
        pcall(function() Explorer.reset("fake") end)
      end
    end)
  end)
  J._slurm_cache = cache0
  chk("G45b the rounds ran", ok, tostring(err))
  reset_world()
end)

-- G46: 'cmdheight' 0 has no lines above the last one to give: the room is the
-- last row's, as at 'cmdheight' 1.
case("G46 a message area of 'cmdheight' 0 is as wide as one of 1", function()
  local cache0 = J._slurm_cache
  local ok, err = pcall(function()
    for _, r in ipairs(ROUNDS) do
      reset_world()
      local label = "G46 " .. r.name
      local want = EXACT_FAKE[r.key]
      local whole = round_whole(r)
      local o = failing_respawn("g46", r.kind)
      set_room(120, true, false, 0)
      need(label .. ": at 120 columns the message area is 108 cells", vim.v.echospace == 108, tostring(vim.v.echospace))
      local n0 = #notes
      kill_backend(r.kind)
      need(label .. ": the notebook is blocked", H.wait(15000, function() return blocked(o.nb) end), notice_of(o.nb))
      local warns = warns_settled(n0)
      chk(label .. ": at 'cmdheight' 0 and 120 columns one WARN, the 108 line", #warns == 1 and warns[1] == want[108],
        table.concat(warns, " | "))
      set_room(80, true, false, 0)
      need(label .. ": at 80 columns the message area is 68 cells", vim.v.echospace == 68, tostring(vim.v.echospace))
      chk(label .. ": the room of a line shown now is 68 cells", J._fit_own(whole) == want[68], J._fit_own(whole))
      local n1 = #notes
      local again = recover_again(o, n1)
      chk(label .. ": at 'cmdheight' 0 and 80 columns one WARN, the 68 line", #again == 1 and again[1] == want[68],
        table.concat(again, " | "))
    end
  end)
  J._slurm_cache = cache0
  set_room_back()
  chk("G46 every round ran", ok, tostring(err))
  reset_world()
end)

-- G47: a notifier that is not Neovim's own (snacks, nvim-notify, noice shows
-- a line in a window that wraps) gets the whole line; Neovim's own is known
-- by the source of its function.
case("G47 a notifier that is not Neovim's own gets the whole line", function()
  local cache0 = J._slurm_cache
  local real_fit, saved = J._fit_forms, vim.notify
  local counted = 0
  local ok, err = pcall(function()
    reset_world()
    local want = EXACT_FAKE.respawn_failed_slurm
    local whole = round_whole(ROUNDS[1])
    local o = failing_respawn("g47", "slurm")
    set_room(80)
    local n0 = #notes
    kill_backend("slurm")
    need("G47 the notebook is blocked", H.wait(15000, function() return blocked(o.nb) end), notice_of(o.nb))
    warns_settled(n0)
    -- the kinds of function a notifier can be
    local function made(chunkname)
      return load("local rec = ...; return function(msg, level) rec[#rec + 1] = msg end", chunkname)({})
    end
    chk("G47 the harness's recorder is taken for Neovim's own", J._own_notify() == true)
    vim.notify = function() end
    chk("G47 a function of the spec is a notifier of another kind", J._own_notify() == false)
    vim.notify = setmetatable({}, { __call = function() end })
    chk("G47 a callable table (nvim-notify) is a notifier of another kind", J._own_notify() == false)
    vim.notify = made("@vim/_editor.lua")
    chk("G47 a function from \"@vim/_editor.lua\" (Neovim 0.11) is Neovim's own", J._own_notify() == true)
    vim.notify = made("vim/_core/editor")
    chk("G47 a function from \"vim/_core/editor\" (Neovim 0.12) is Neovim's own", J._own_notify() == true)
    vim.notify = made("@/home/user/.local/share/nvim/lazy/nvim-notify/lua/notify/init.lua")
    chk("G47 a function from a plugin's file is a notifier of another kind", J._own_notify() == false)
    -- a function that passes lines on to Neovim's own shows them in Neovim's
    -- message area: the filter a config puts around vim.notify, a filter
    -- around that one, vim.schedule_wrap of Neovim's own. The harness's
    -- recorder stands for Neovim's own.
    local nv = saved
    local function filter(inner)
      return function(msg, ...)
        if tostring(msg):match("offset_encodings") then return end
        return inner(msg, ...)
      end
    end
    vim.notify = filter(nv)
    chk("G47 a filter of the config around Neovim's own is Neovim's own", J._own_notify() == true)
    vim.notify = filter(filter(nv))
    chk("G47 a filter around a filter around Neovim's own is Neovim's own", J._own_notify() == true)
    vim.notify = vim.schedule_wrap(nv)
    chk("G47 vim.schedule_wrap of Neovim's own is Neovim's own", J._own_notify() == true)
    vim.notify = filter(vim.schedule_wrap(nv))
    chk("G47 a filter around vim.schedule_wrap of Neovim's own is Neovim's own", J._own_notify() == true)
    -- the same around a notifier of another kind
    local plugin_rec = {}
    local plugin = load("local rec = ...; return function(msg, level) rec[#rec + 1] = msg end",
      "@/home/user/.local/share/nvim/lazy/nvim-notify/lua/notify/init.lua")(plugin_rec)
    local callable = setmetatable({}, { __call = function() end })
    vim.notify = filter(plugin)
    chk("G47 a filter around a plugin's notifier is a notifier of another kind", J._own_notify() == false)
    vim.notify = vim.schedule_wrap(plugin)
    chk("G47 vim.schedule_wrap of a plugin's notifier is a notifier of another kind", J._own_notify() == false)
    vim.notify = filter(callable)
    chk("G47 a filter around a callable table (nvim-notify) is a notifier of another kind", J._own_notify() == false)
    vim.notify = vim.schedule_wrap(callable)
    chk("G47 vim.schedule_wrap of a callable table is a notifier of another kind", J._own_notify() == false)
    -- a Neovim function that is not its notify, held by a plugin's notifier
    -- (vim.tbl_extend comes from "vim/_core/shared" on Neovim 0.12)
    local helper = load("return function(t) return t end", "vim/_core/shared")()
    vim.notify = load("local helper = ...; return function(msg) return helper(msg) end",
      "@/home/user/.local/share/nvim/lazy/snacks.nvim/lua/snacks/notifier/init.lua")(helper)
    chk("G47 a plugin's notifier holding a Neovim function other than notify is a notifier of another kind",
      J._own_notify() == false)
    -- a filter that calls itself
    local again
    again = function(msg, ...) if msg == "again" then return again("x") end return nv(msg, ...) end
    vim.notify = again
    chk("G47 a filter that calls itself and Neovim's own is Neovim's own", J._own_notify() == true)
    local loop
    loop = function(msg) if msg then return loop() end end
    vim.notify = loop
    chk("G47 a function that calls only itself is a notifier of another kind", J._own_notify() == false)
    -- filters are followed four levels deep, no further
    local chain = nv
    for _ = 1, 4 do chain = filter(chain) end
    vim.notify = chain
    chk("G47 four filters around Neovim's own are Neovim's own", J._own_notify() == true)
    chain = nv
    for _ = 1, 6 do chain = filter(chain) end
    vim.notify = chain
    chk("G47 six filters deep are past the levels followed: a notifier of another kind", J._own_notify() == false)
    -- functions that hold each other (24, each holding the 23 others): each
    -- is looked at once, however many ways lead to it
    local names = {}
    for i = 1, 24 do names[i] = "f" .. i end
    local src = { "local nv, " .. table.concat(names, ", ") .. " = ..." }
    for i = 1, 24 do
      local others = {}
      for j = 1, 24 do if j ~= i then others[#others + 1] = names[j] end end
      src[#src + 1] = ("f%d = function(msg) return %s%s end"):format(i, table.concat(others, ", "), i == 24 and ", nv" or "")
    end
    src[#src + 1] = "return f1"
    local chunk = load(table.concat(src, "\n"), "@/home/user/.config/nvim/lua/config/notify.lua")
    local real_up, ups = debug.getupvalue, 0
    debug.getupvalue = function(...) ups = ups + 1; return real_up(...) end
    vim.notify = chunk(nil)
    local held = J._own_notify()
    local ups_plain = ups
    ups = 0
    vim.notify = chunk(nv)
    local held_nv = J._own_notify()
    debug.getupvalue = real_up
    chk("G47 24 functions that hold each other are a notifier of another kind, each looked at once",
      held == false and ups_plain <= 24 * 25, tostring(held) .. " " .. ups_plain)
    chk("G47 the same with Neovim's own held by one of them: Neovim's own, each looked at once",
      held_nv == true and ups <= 25 * 26, tostring(held_nv) .. " " .. ups)
    -- the line each one is given
    vim.notify = filter(nv)
    local n_f = #notes
    J._say_own(whole, WARN)
    local through = level_since(n_f, WARN)
    chk("G47 a filter around Neovim's own is given the fitted line", #through == 1 and through[1] == want[68],
      table.concat(through, " | "))
    -- vim.schedule_wrap(vim.notify) shows the line later, after the call: the
    -- walk is what gives it the fitted line
    vim.notify = vim.schedule_wrap(nv)
    local n_s = #notes
    J._say_own(whole, WARN)
    H.wait(300)
    local later = level_since(n_s, WARN)
    chk("G47 vim.schedule_wrap of Neovim's own is given the fitted line", #later == 1 and later[1] == want[68],
      table.concat(later, " | "))
    vim.notify = filter(plugin)
    J._say_own(whole, WARN)
    chk("G47 a filter around a plugin's notifier is given the whole line", #plugin_rec == 1 and plugin_rec[1] == whole,
      tostring(plugin_rec[1]))
    -- a function the walk cannot see through that passes the line on to
    -- Neovim's message area at once, through a global or a table field: the
    -- line is fitted where it reaches vim.api.nvim_echo, which Neovim's own
    -- notify shows a line with (nvim_like does what it does); the line shown is
    -- read back from :messages
    local function nvim_like(msg, level)
      vim.api.nvim_echo({ { msg, level == WARN and "WarningMsg" or nil } }, true, { err = level == ERROR })
    end
    local function messages_tail(n)
      local lines = {}
      for _, l in ipairs(vim.split(vim.fn.execute("messages"), "\n", { plain = true })) do
        if l ~= "" then lines[#lines + 1] = l end
      end
      return table.concat(lines, "\n", math.max(#lines - n + 1, 1))
    end
    local echo0 = vim.api.nvim_echo
    _G.__g47_nvim = nvim_like
    vim.notify = function(msg, ...) return _G.__g47_nvim(msg, ...) end
    chk("G47 a filter that reaches Neovim's notify through a global is not seen through by the walk", J._own_notify() == false)
    J._say_own(whole, WARN)
    chk("G47 a filter through a global: the message area shows the fitted line", messages_tail(1) == want[68], messages_tail(1))
    chk("G47 a filter through a global: vim.api.nvim_echo is Neovim's own again after the line", vim.api.nvim_echo == echo0)
    local holder = { orig = nvim_like }
    vim.notify = function(msg, ...) return holder.orig(msg, ...) end
    J._say_own(whole, WARN)
    chk("G47 a filter through a table field: the message area shows the fitted line", messages_tail(1) == want[68], messages_tail(1))
    -- a line of the filter's own, shown in the same call, is left as it is
    -- (it is wider than the message area, so a fit would change it)
    local own_line = "G47 a line of the filter's own, wider than the message area at 80 columns; " .. ("x"):rep(40)
    vim.notify = function(msg, ...)
      vim.api.nvim_echo({ { own_line } }, true, {})
      return _G.__g47_nvim(msg, ...)
    end
    J._say_own(whole, WARN)
    chk("G47 a filter that shows a line of its own first: that line whole, then the fitted line",
      messages_tail(2) == own_line .. "\n" .. want[68], messages_tail(2))
    -- a notifier that puts its own function in place of nvim_echo meanwhile keeps it
    local theirs = function(...) return echo0(...) end
    vim.notify = function(msg, ...) vim.api.nvim_echo = theirs; return nvim_like(msg, ...) end
    J._say_own(whole, WARN)
    chk("G47 a function another put in place of nvim_echo during the line stays there", vim.api.nvim_echo == theirs)
    vim.api.nvim_echo = echo0
    -- a notifier that raises: the error goes on, and nvim_echo is put back
    vim.notify = function(msg) _G.__g47_nvim(msg); error("G47 the notifier failed", 0) end
    local rok, rerr = pcall(J._say_own, whole, WARN)
    chk("G47 a notifier that raises: the error goes on and vim.api.nvim_echo is Neovim's own again",
      not rok and rerr == "G47 the notifier failed" and vim.api.nvim_echo == echo0, tostring(rerr))
    -- a notifier of another kind that echoes nothing gets the whole line and no fit is made
    _G.__g47_nvim = nil
    -- the source of a function is read once, whatever the number of lines said
    local real_info, reads = debug.getinfo, 0
    debug.getinfo = function(...) reads = reads + 1; return real_info(...) end
    vim.notify = made("@/home/user/.local/share/nvim/lazy/snacks.nvim/lua/snacks/notifier/init.lua")
    for _ = 1, 5 do J._own_notify() end
    debug.getinfo = real_info
    chk("G47 the source of vim.notify is read once for the function it is", reads == 1, tostring(reads))
    -- a recording function in place of vim.notify
    local rec = {}
    vim.notify = function(msg, level) rec[#rec + 1] = { msg = msg, level = level } end
    J._fit_forms = function(...) counted = counted + 1; return real_fit(...) end
    local l0 = size_of(LUALOG)
    J._say_own(whole, WARN)
    chk("G47 the notifier gets the whole line at WARN", #rec == 1 and rec[1].msg == whole and rec[1].level == WARN,
      #rec .. " " .. tostring(rec[1] and rec[1].msg))
    chk("G47 no form is looked for", counted == 0, tostring(counted))
    chk("G47 the Lua log has the whole line", count_lines(log_from(l0), whole) >= 1)
    -- the winbar is Neovim's own, whoever shows the notification
    rec = {}
    local n1 = #notes
    J.recover()
    need("G47 the notebook is blocked again", H.wait(15000, function() return blocked(o.nb) end), notice_of(o.nb))
    H.wait(500)
    chk("G47 :JupynvimRecover failing again gives the notifier the whole line, once",
      #rec == 1 and rec[1].msg == whole, #rec .. " " .. tostring(rec[1] and rec[1].msg))
    chk("G47 the winbar is still the 78 line", winbar(o.win) == Notice.winbar(want[78]), winbar(o.win))
    chk("G47 the winbar's fit was made (the counter moved for it, not for the notification)", counted >= 1)
  end)
  J._fit_forms, vim.notify = real_fit, saved
  J._slurm_cache = cache0
  set_room_back()
  chk("G47 the rounds ran", ok, tostring(err))
  reset_world()
end)

-- G48: two notebooks side by side, each winbar fitted to its own window; a
-- split that narrows a window fits it again.
case("G48 two notebooks side by side each fit their own window", function()
  local ok, err = pcall(function()
    -- what an earlier case can leave on the window (an explorer's or a
    -- terminal split's fixed width, `vim.wo[w].winfixwidth = true` sets it
    -- local and global): reset_world clears it, so the splits below get the
    -- widths they ask for whatever ran before
    vim.cmd("set winfixwidth winfixheight")
    reset_world()
    local gw = vim.api.nvim_get_option_value("winfixwidth", { scope = "global" })
    local gh = vim.api.nvim_get_option_value("winfixheight", { scope = "global" })
    need("G48 the window left by reset_world has no fixed size",
      not vim.wo.winfixwidth and not vim.wo.winfixheight and not gw and not gh,
      ("local %s %s, global %s %s"):format(tostring(vim.wo.winfixwidth), tostring(vim.wo.winfixheight),
        tostring(gw), tostring(gh)))
    local o1 = open_nb("g48a")
    vim.cmd("vsplit | enew")
    local o2 = open_nb("g48b")
    need("G48 both kernels start", wait_kernel(o1.nb) and wait_kernel(o2.nb),
      tostring(o1.nb.kernel_error) .. " / " .. tostring(o2.nb.kernel_error))
    local core = dir .. "/g48-core"
    vim.fn.writefile({ "#!/bin/sh", "echo '" .. FIT_ERR .. "' >&2", "exit 1" }, core)
    vim.fn.setfperm(core, "rwxr-xr-x")
    J.config.core_path = core
    set_room(161)
    vim.api.nvim_win_set_width(o2.win, 60)
    need("G48 the windows are 60 and 100 cells wide",
      vim.api.nvim_win_get_width(o2.win) == 60 and vim.api.nvim_win_get_width(o1.win) == 100,
      vim.api.nvim_win_get_width(o2.win) .. " " .. vim.api.nvim_win_get_width(o1.win))
    local L58 = "jupynvim: backend not restarted; :JupynvimRecover"
    local L64 = "jupynvim: the backend could not be restarted; :JupynvimRecover"
    local L98 = "jupynvim: the backend could not be restarted. :JupynvimRecover tries again; :w still saves"
    strike()
    need("G48 both notebooks are blocked", H.wait(15000, function() return blocked(o1.nb) and blocked(o2.nb) end),
      notice_of(o1.nb) .. " / " .. notice_of(o2.nb))
    H.wait(300)
    chk("G48 the notebook in the 60 cell window shows the 58 cell form", winbar(o2.win) == Notice.winbar(L58), winbar(o2.win))
    chk("G48 the notebook in the 100 cell window shows the 98 cell form", winbar(o1.win) == Notice.winbar(L98), winbar(o1.win))
    chk("G48 both notices keep the whole text", notice_of(o1.nb) == T("respawn_failed", FIT_WHY) and
      notice_of(o2.nb) == T("respawn_failed", FIT_WHY), notice_of(o1.nb))
    -- a split that takes cells from the 100 cell window only
    vim.o.equalalways = false
    vim.api.nvim_set_current_win(o1.win)
    vim.cmd("vsplit | enew")
    local fresh = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_width(fresh, 33)
    need("G48 the window of the notebook is 66 cells wide now", vim.api.nvim_win_get_width(o1.win) == 66,
      tostring(vim.api.nvim_win_get_width(o1.win)))
    -- Neovim fires WinResized at the next turn of its main loop, which a
    -- headless script never reaches (the screen run does: restart_screen.sh
    -- case 19); here the event is run by hand, as Neovim would
    vim.cmd("doautocmd WinResized")
    chk("G48 the narrowed window shows the 64 cell form", winbar(o1.win) == Notice.winbar(L64), winbar(o1.win))
    chk("G48 the other notebook's winbar is as it was", winbar(o2.win) == Notice.winbar(L58), winbar(o2.win))
    chk("G48 the window of no notebook has no notice", winbar(fresh) == "", winbar(fresh))
  end)
  J.config.core_path = G.CORE_CFG
  vim.o.equalalways = true
  set_room_back()
  chk("G48 the rounds ran", ok, tostring(err))
  reset_world()
end)


-- G49: every place the editor says a line of its own, at 80 columns (the
-- message area is 68 cells): the line shown fits, and the whole line is in the
-- Lua log. One row for each site found by grepping vim.notify, Notice.set and
-- call_failed over recover.lua, connect.lua, commands.lua, init.lua and
-- notice.lua; a constant line that is not wider than 68 cells has its width
-- checked and nothing more. The sites with forms (a failed respawn, a refused
-- restore, a start that failed, a copy) are G38 to G40 and G26d.
case("G49 every line of the editor's own fits the message area, site by site", function()
  local Log = require("jupynvim.log")
  local Ipynb = require("jupynvim.notebook.ipynb")
  local real_client, real_write = J._nb_client, Ipynb.write_file
  local cache0 = J._slurm_cache
  local function width(s) return vim.api.nvim_strwidth(s) end
  local ok, err = pcall(function()
    Log.set_level("info")
    reset_world()
    set_room(80)
    need("G49 the message area is 68 cells", vim.v.echospace == 68, tostring(vim.v.echospace))
    -- site NAME: run() makes the site speak once at `level`; `want` is the exact
    -- line shown, `whole` the line the log must hold
    local function site(name, level, whole, want, run)
      local n0, l0 = #notes, size_of(LUALOG)
      local pok, perr = pcall(run)
      H.wait(10000, function() return #level_since(n0, level) >= 1 end)
      H.wait(300)
      local got = level_since(n0, level)
      chk(("G49 %s: it ran"):format(name), pok, tostring(perr))
      chk(("G49 %s: one line, the exact fitted line, within 68 cells"):format(name),
        #got == 1 and got[1] == want and width(got[1]) <= 68, table.concat(got, " | "))
      chk(("G49 %s: the Lua log has the whole line"):format(name), count_lines(log_from(l0), whole) >= 1,
        log_from(l0):sub(-300))
    end
    -- a live notebook on the local backend
    local o = open_nb("g49")
    need("G49 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    vim.api.nvim_set_current_win(o.win)
    local probe = function()
      vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
    end

    -- call_failed: a line of the editor's own, with and without a way back
    local blocked_whole = T("blocked_call_remote", "fake", "fake")
    site("call_failed, an own line", WARN, blocked_whole, J._fit_line(blocked_whole, 68),
      function() J._call_failed(nil, "open", blocked_whole, nil, { line = "jupynvim open failed: " .. blocked_whole }) end)
    -- clear_failed: the backend's own words behind the name of the action, and the hint for an old backend
    local long_err = "no such session: " .. ("s"):rep(150)
    J._nb_client = function() return { call = function(_, _, _, cb) cb(long_err, nil) end } end
    local clear_whole = "jupynvim: clear_outputs: " .. long_err
    site("clear_failed, a long error from the backend", WARN, clear_whole, J._fit_line(clear_whole, 68),
      function() J.clear_outputs(o.buf) end)
    J._nb_client = function() return { call = function(_, _, _, cb) cb("unknown method 'clear_outputs'", nil) end } end
    local hint_whole = "jupynvim: backend doesn't support clear_outputs yet; rebuild with `cargo build --release`"
    site("clear_failed, the hint for a backend that does not know the method", WARN, hint_whole,
      J._fit_line(hint_whole, 68), function() J.clear_outputs(o.buf) end)
    -- the held run's "kernel is still starting"
    o.nb.kernel_starting = true
    J._nb_client = function()
      return { call = function(_, method, _, cb) if method == "execute" then cb("kernel not started") else cb(nil, {}) end end }
    end
    local starting_whole = "jupynvim: kernel is still starting (first use of an env may install ipykernel; can take a minute). " ..
      "Run the cell again once \"kernel started\" appears."
    probe()
    site("a held run's kernel is still starting", WARN, starting_whole, "jupynvim: kernel is still starting; run the cell again",
      function() J.run_cell(o.buf) end)
    o.nb.kernel_starting = nil
    J._nb_client = real_client
    -- the kernel died, and the two lines that fit at 68 whatever the notebook
    local died = "jupynvim: the kernel died; :JupynvimRestart starts a new one"
    local n0 = #notes
    J._handle_kernel_event({ session_id = o.nb.session_id, event = { kind = "exited" } }, nil)
    chk("G49 the kernel died: a constant line within 68 cells", level_since(n0, WARN)[1] == died and width(died) <= 68,
      table.concat(level_since(n0, WARN), " | "))
    o.nb.kernel_started = true
    chk("G49 notebook_closed and nothing_to_recover: constant lines within 68 cells",
      width(T("notebook_closed")) <= 68 and width(T("nothing_to_recover")) <= 68)
    -- :JupynvimRecover with nothing to recover, and with a stub left for an alias with a long name
    local n_rec = #notes
    J.recover()
    chk("G49 nothing to recover: a constant line within 68 cells", level_since(n_rec, INFO)[1] == T("nothing_to_recover") and
      width(T("nothing_to_recover")) <= 68, table.concat(level_since(n_rec, INFO), " | "))
    J._blocked.averylongaliasname = true
    local cleared_whole = T("recover_cleared", "averylongaliasname")
    site("a stub left for an alias with no notebook", INFO, cleared_whole, J._fit_line(cleared_whole, 68),
      function() J.recover() end)
    -- a save from the editor's copy that fails
    Ipynb.write_file = function() return false, "the folder is read only; " .. ("x"):rep(80) end
    local saved_whole = "jupynvim: save failed: the folder is read only; " .. ("x"):rep(80)
    site("a save from the editor's copy that fails", ERROR, saved_whole, J._fit_line(saved_whole, 68),
      function() J._save_from_model(o.nb) end)
    Ipynb.write_file = real_write
    -- the write a failed :e! leaves the notebook unable to make
    o.nb.unread_file = true
    site("a write refused after a failed :e!", ERROR, T("unread_file"),
      "jupynvim: the file on disk could not be read; :w! writes over it", function() pcall(vim.cmd, "write") end)
    o.nb.unread_file = nil
    -- The image members an open left in the backend that no file holds any
    -- more: a stand-in whose sum no member of the file has, in a code cell's
    -- outputs. A save from the editor's copy leaves it out and says so, and a
    -- restore after a crash cannot read it back and says so, once.
    local function lost_stand_in(nb)
      local c
      for _, x in ipairs(nb.cells) do
        if x.cell_type == "code" then c = x; break end
      end
      c.outputs = c.outputs or {}
      local j = #c.outputs + 1
      c.outputs[j] = { output_type = "display_data", metadata = vim.empty_dict(), data = {
        ["image/png"] = { jnv_ref = { cell_id = c.id, index = j, mime = "image/png" }, format = 1, w = 4, h = 4,
                          bytes = 70, sum = "0123456789abcdef" },
        ["text/plain"] = "<Figure size 4x4 with 1 Axes>" } }
      return c, j
    end
    local lc, lj = lost_stand_in(o.nb)
    site("a save from the editor's copy that left an image out", WARN, J._stand_ins_left_out_text(o.nb, 1),
      "jupynvim: 1 image not in the file, left out of the save", function() J._save_from_model(o.nb) end)
    site("a restore that could not read an image back", WARN, J._stand_ins_lost_text(o.nb, 1),
      "jupynvim: 1 image lost in the crash; :w saves without it", function() strike() end)
    need("G49 the notebook is restored", H.wait(20000, function() return done(o.nb) end), notice_of(o.nb))
    local lout = o.nb:get_cell(lc.id) and o.nb:get_cell(lc.id).outputs[lj]
    chk("G49 the image the restore could not read back is gone from the editor's copy too",
      lout ~= nil and lout.data["image/png"] == nil and lout.data["text/plain"] ~= nil, vim.inspect(lout))
    -- the start of a local backend that does not start, with no notebook open
    -- is G26d; a notebook on a blocked alias: :e!, an open, a run
    reset_world()
    set_room(80)
    local f = open_fake("g49f")
    need("G49 the fake kernel starts", wait_kernel(f.nb), tostring(f.nb.kernel_error))
    J.config.remote.fake.transport_cmd = { "/usr/bin/false" }
    strike_client(J.clients.fake)
    need("G49 the remote notebook is blocked", H.wait(15000, function() return blocked(f.nb) end), notice_of(f.nb))
    warns_settled(0 + #notes - 1, 1)
    vim.api.nvim_set_current_win(f.win)
    local rem_whole = T("blocked_call_remote", "fake", "fake")
    site(":e! on a blocked notebook", WARN, rem_whole, J._fit_line(rem_whole, 68), function() vim.cmd("edit!") end)
    local other = dir .. "/g49-other.ipynb"
    H.fixture(other)
    site("an open through a blocked alias", WARN, rem_whole, J._fit_line(rem_whole, 68),
      function() J.open(other, { alias = "fake" }) end)
    -- the recovery copy of a remote notebook that left an image out: the
    -- image stays in the remote file, and the copy's line says how many
    lost_stand_in(f.nb)
    local copy_whole = T("remote_copy", "fake", expected_copy(f.path), "fake", "fake") ..
      T("remote_copy_left", "1 image", "is", "stays", "fake", f.path)
    site("a remote copy that left an image out", ERROR, copy_whole,
      "jupynvim: fake down, copy without 1 image; :JupynvimRecover, :w", function() J._save_from_model(f.nb) end)
    -- a disconnected notebook: a run says the line fitted, and its winbar is the form that fits its window
    reset_world()
    set_room(80)
    local d = open_fake("g49d")
    need("G49 the fake kernel starts again", wait_kernel(d.nb), tostring(d.nb.kernel_error))
    without_ssh(function() J.disconnect("fake") end)
    need("G49 the disconnected notebook is blocked", H.wait(10000, function() return blocked(d.nb) end), notice_of(d.nb))
    H.wait(500)
    vim.api.nvim_set_current_win(d.win)
    local gone_whole = T("disconnected", "fake", "fake")
    vim.api.nvim_win_set_cursor(0, { CM.ranges(d.buf)[idx_of(d.nb, "probe")].start + 1, 0 })
    site("a run on a disconnected notebook", WARN, gone_whole, "jupynvim: fake disconnected; :JupynvimConnect fake, :JupynvimRecover",
      function() J.run_cell(d.buf) end)
    chk("G49 a disconnected notebook's winbar is the whole line in an 80 cell window",
      winbar(d.win) == Notice.winbar(gone_whole), winbar(d.win))
    vim.o.columns = 64
    vim.cmd("doautocmd VimResized")
    chk("G49 a disconnected notebook's winbar is the 62 cell form in a 64 cell window",
      winbar(d.win) == Notice.winbar("jupynvim: fake closed; :JupynvimConnect fake, :JupynvimRecover"), winbar(d.win))
    -- :JupynvimUseJob with a word that is not a Slurm job id: the usage line, whole in
    -- the log and fitted on the screen (the hint typed as written; a long word
    -- at 120 columns has its reason cut)
    reset_world()
    set_room(80)
    local usage_whole = T("use_job_usage", "<new jobid>")
    site(":JupynvimUseJob with the hint typed as written", ERROR, usage_whole,
      "jupynvim: :JupynvimUseJob <alias> [<jobid>]: not a Slurm job id", function() ex("JupynvimUseJob fake <new jobid>") end)
    set_room(120)
    local long_word = ("x"):rep(60)
    local long_whole = T("use_job_usage", long_word)
    local n_long, l_long = #notes, size_of(LUALOG)
    ex("JupynvimUseJob fake " .. long_word)
    H.wait(10000, function() return #level_since(n_long, ERROR) >= 1 end)
    H.wait(300)
    local long_got = level_since(n_long, ERROR)
    chk("G49 :JupynvimUseJob with a long word: one line, the word cut to the room, within 108 cells",
      #long_got == 1 and long_got[1] == "jupynvim: :JupynvimUseJob <alias> [<jobid>]: not a Slurm job id (" .. ("x"):rep(39) .. "...)" and
      width(long_got[1]) <= 108, table.concat(long_got, " | "))
    chk("G49 :JupynvimUseJob with a long word: the Lua log has the whole line", count_lines(log_from(l_long), long_whole) >= 1,
      log_from(l_long):sub(-300))
    -- :JupynvimUseJob with a profile whose slurm command is long: the three lines it says
    reset_world()
    set_room(80)
    local slurm = "srun --partition=GPU-shared --time=01:00:00 --gres=gpu:v100-32:1 --ntasks=1 --cpus-per-task=5"
    J.config.remote = J.config.remote or {}
    J.config.remote.fake = { host = "fake-host", core_path = CORE, slurm = slurm,
      transport_cmd = { "/bin/sh", "-c", 'sleep 2; exec "$@"', "sh", CORE } }
    J._binary_verified = J._binary_verified or {}
    J._binary_verified.fake = true
    J._slurm_cache = {}
    local desc = "the profile's slurm command (" .. slurm .. ")"
    local n1, l1 = #notes, size_of(LUALOG)
    local Explorer = require("jupynvim.remote.explorer")
    with_fake_ssh({ up = true, logins = 0, local_core = CORE }, function()
      ex("JupynvimUseJob fake")
      H.wait(20000, function() return all_since(n1):find("jupynvim: fake -> ", 1, true) ~= nil end)
      H.wait(300)
    end, { keep_build = false })
    pcall(function() Explorer.reset("fake") end)
    local infos = level_since(n1, INFO)
    local start_whole = "jupynvim: starting the fake backend with " .. desc
    local at_whole = "jupynvim: fake -> " .. desc
    -- held like a connect notice (M._notice): the first of its forms that fits, else the last cut to the room
    -- (no "..."); the whole lines, which name the command the forms leave out, are in the log
    local start_cut = ("jupynvim: starting with " .. desc):sub(1, 68)
    chk("G49 :JupynvimUseJob says where it starts the backend, in the last form cut to the room",
      #infos >= 2 and infos[1] == start_cut and width(infos[1]) <= 68, table.concat(infos, " | "))
    chk("G49 :JupynvimUseJob says where the alias runs, in the form that fits",
      infos[2] == "jupynvim: fake -> the profile's slurm command" and width(infos[2]) <= 68, table.concat(infos, " | "))
    local logged = log_from(l1)
    chk("G49 :JupynvimUseJob's two lines are whole in the Lua log", count_lines(logged, start_whole) >= 1 and
      count_lines(logged, at_whole) >= 1, logged:sub(-400))
    -- the third line, while the connection is made
    reset_world()
    set_room(80)
    J.config.remote.fake = { host = "fake-host", core_path = CORE, slurm = slurm, transport_cmd = { CORE } }
    J._binary_verified.fake = true
    J._slurm_cache = {}
    local n2, l2 = #notes, size_of(LUALOG)
    with_fake_ssh({ up = false, logins = 0, local_core = CORE }, function()
      ex("JupynvimUseJob fake")
      H.wait(10000, function() return all_since(n2):find("(connecting)", 1, true) ~= nil end)
    end)
    pcall(function() vim.cmd("silent! bwipeout!") end)
    local conn_whole = "jupynvim: fake -> " .. desc .. " (connecting)"
    local infos2 = level_since(n2, INFO)
    local connecting
    for _, m in ipairs(infos2) do
      if m:find("^jupynvim: fake %-> ") then connecting = m end
    end
    -- the line does not fit whole at 80 columns, so it is its first short form that does: where the alias runs
    chk("G49 :JupynvimUseJob says it is connecting, in the form that fits",
      connecting == "jupynvim: fake -> the profile's slurm command" and width(connecting or "") <= 68,
      table.concat(infos2, " | "))
    chk("G49 the connecting line is whole in the Lua log", count_lines(log_from(l2), conn_whole) >= 1, log_from(l2):sub(-300))
  end)
  Log.set_level("warn")
  J._nb_client, Ipynb.write_file, J._slurm_cache = real_client, real_write, cache0
  J._blocked.averylongaliasname = nil
  set_room_back()
  chk("G49 every site ran", ok, tostring(err))
  reset_world()
end)

-- G49c: a restart whose kernel did not start says so on the winbar only (the
-- start is quiet): the notice keeps the whole line, the winbar shows the form
-- that fits its window, and the whole line goes to the Lua log.
case("G49c a restart whose kernel did not start fits its winbar and logs the whole line", function()
  reset_world()
  local o = open_nb("g49c")
  need("G49c the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  vim.api.nvim_set_current_win(o.win)
  local why = "kernelspec python3 not found: /opt/conda/envs/train/bin/python: No such file or directory (errno 2)"
  local armed = counter.n + 1
  counter.intercept = function(client, n)
    if n ~= armed then return end
    for _, k in ipairs({ "call", "call_now" }) do
      local real = client[k]
      client[k] = function(self, method, params, cb)
        if method == "start_kernel" then
          vim.schedule(function() cb(why, nil) end)
          return
        end
        return real(self, method, params, cb)
      end
    end
  end
  local l0 = size_of(LUALOG)
  strike()
  local pok, perr = pcall(function()
    local whole = T("kernel_failed", why)
    need("G49c the notebook is restored without its kernel",
      H.wait(20000, function() return notice_of(o.nb) == whole end), notice_of(o.nb))
    chk("G49c the Lua log has the whole line", count_lines(log_from(l0), whole) >= 1, log_from(l0):sub(-300))
    set_room(120)
    vim.cmd("doautocmd VimResized")
    chk("G49c at 120 columns the winbar is the 118 line", winbar(o.win) == Notice.winbar(
      "jupynvim: backend restarted; the kernel did not start (kernelspec python3 not found: /opt/conda/envs...), outputs kept"),
      winbar(o.win))
    set_room(80)
    vim.cmd("doautocmd VimResized")
    chk("G49c at 80 columns the winbar is the 78 line", winbar(o.win) == Notice.winbar(
      "jupynvim: backend restarted; the kernel did not start, outputs kept"), winbar(o.win))
    vim.o.columns = 50
    vim.cmd("doautocmd VimResized")
    chk("G49c at 50 columns the winbar is the shortest form", winbar(o.win) == Notice.winbar(
      "jupynvim: kernel not started, outputs kept"), winbar(o.win))
  end)
  counter.intercept = nil
  set_room_back()
  chk("G49c the round ran", pok, tostring(perr))
  reset_world()
end)

-- G49f: a restart whose kernel start got no answer in the bound (D52) says so on
-- the winbar, with the forms of J._own_forms.kernel_timeout (every form names
-- :JupynvimRecover), and the whole line goes to the Lua log; the run held for
-- that kernel fails with the line that says the backend does not answer, said
-- once, fitted to the message area (its forms: blocked_call_stalled). The bound
-- is 2 s here (J._kernel_wait_ms), and the restart's start is written to nobody.
case("G49f a kernel start that got no answer fits its winbar, and the run it held says the backend does not answer", function()
  reset_world()
  local o = open_nb("g49f")
  need("G49f the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  vim.api.nvim_set_current_win(o.win)
  J._kernel_wait_ms = 2000
  local armed = counter.n + 1
  counter.intercept = function(client, n)
    if n ~= armed then return end
    for _, k in ipairs({ "call", "call_now" }) do
      local real = client[k]
      client[k] = function(self, method, params, cb)
        if method == "start_kernel" then return end   -- no answer, ever
        return real(self, method, params, cb)
      end
    end
  end
  set_room(80)
  local l0, n0 = size_of(LUALOG), #notes
  strike()
  local pok, perr = pcall(function()
    local whole = J._notice_text.kernel_timeout and T("kernel_timeout", 2) or "(there is no kernel_timeout text)"
    local stalled = J._notice_text.blocked_call_stalled and T("blocked_call_stalled") or "(there is no blocked_call_stalled text)"
    need("G49f the restart's kernel start is out",
      H.wait(20000, function() return o.nb.notice ~= nil and o.nb.notice.kind == "kernel" end), notice_of(o.nb))
    -- a run made in the window: its update is answered, its execute is held for the kernel
    vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
    J.run_cell(o.buf)
    need("G49f the notice changes after the bound",
      H.wait(20000, function() return o.nb.notice ~= nil and o.nb.notice.kind == "blocked" end), notice_of(o.nb))
    H.wait(500)
    chk("G49f the notice keeps the whole line", notice_of(o.nb) == whole, notice_of(o.nb))
    chk("G49f the Lua log has the whole line", count_lines(log_from(l0), whole) >= 1, log_from(l0):sub(-300))
    local said = level_since(n0, WARN)
    chk("G49f the held run said the line that says the backend does not answer, once, within 68 cells",
      #said == 1 and said[1] == J._fit_line(stalled, 68) and vim.api.nvim_strwidth(said[1]) <= 68, table.concat(said, " | "))
    chk("G49f the Lua log has the whole line of the held run", count_lines(log_from(l0), stalled) >= 1, log_from(l0):sub(-300))
    set_room(120)
    vim.cmd("doautocmd VimResized")
    chk("G49f at 120 columns the winbar is the 105 cell form", winbar(o.win) == Notice.winbar(
      "jupynvim: backend restarted; the kernel start got no answer in 2 s. :JupynvimRecover restarts the backend"), winbar(o.win))
    set_room(80)
    vim.cmd("doautocmd VimResized")
    chk("G49f at 80 columns the winbar is the 75 cell form", winbar(o.win) == Notice.winbar(
      "jupynvim: kernel start got no answer; :JupynvimRecover restarts the backend"), winbar(o.win))
    vim.o.columns = 50
    vim.cmd("doautocmd VimResized")
    chk("G49f at 50 columns the winbar is the shortest form", winbar(o.win) == Notice.winbar(
      "jupynvim: kernel not started; :JupynvimRecover"), winbar(o.win))
    -- another run: the notebook is blocked, its call fails at once with the same line, fitted to the room
    set_room(70)
    local n1 = #notes
    vim.api.nvim_set_current_win(o.win)
    J.run_cell(o.buf)
    H.wait(1000, function() return #level_since(n1, WARN) >= 1 end)
    local again = level_since(n1, WARN)
    chk("G49f at 70 columns (58 cells) a run says the 49 cell form of the line",
      #again == 1 and again[1] == "jupynvim: backend not answering; :JupynvimRecover", table.concat(again, " | "))
  end)
  counter.intercept = nil
  J._kernel_wait_ms = nil
  set_room_back()
  chk("G49f the round ran", pok, tostring(perr))
  reset_world()
end)

-- G49d: the exit of a backend that had answered, with no notebook open on it
-- (the explorer's, a :JupynvimUseJob's), is said fitted to the message area
-- (families.md F22): at 80 columns, for an alias with a long name, the reason
-- is cut, and the Lua log has the whole line once.
case("G49d an exit with no notebook open fits the message area", function()
  local A = "bridges2-gpu-shared"
  local ok, err = pcall(function()
    reset_world()
    set_room(80)
    need("G49d the message area is 68 cells", vim.v.echospace == 68, tostring(vim.v.echospace))
    J.config.remote = J.config.remote or {}
    J.config.remote[A] = { host = "fake-host", transport_cmd = { "/bin/sh", "-c", '"$@"; exit 255', "sh", CORE } }
    J._binary_verified = J._binary_verified or {}
    J._binary_verified[A] = true
    local cl = J.client_for(A)
    need("G49d the backend answered", H.wait(15000, function()
      return cl ~= nil and cl.heard == true and cl.info ~= nil and tonumber(cl.info.pid) ~= nil
    end), "no answer")
    local core = tonumber(cl.info.pid)
    local whole = "jupynvim-core (" .. A .. ") exited (session or connection lost)"
    local want = "jupynvim-core (" .. A .. ") exited (session or connectio...)"
    local n0, l0 = #notes, size_of(LUALOG)
    vim.uv.kill(core, "sigkill")
    H.wait(10000, function() return #level_since(n0, WARN) >= 1 end)
    H.wait(300)
    local got = level_since(n0, WARN)
    chk("G49d one WARN, the exact fitted line, within 68 cells",
      #got == 1 and got[1] == want and vim.api.nvim_strwidth(got[1]) <= 68, table.concat(got, " | "))
    chk("G49d the Lua log has the whole line once", count_lines(log_from(l0), whole) == 1, log_from(l0):sub(-400))
  end)
  if J.config.remote then J.config.remote[A] = nil end
  set_room_back()
  chk("G49d the rounds ran", ok, tostring(err))
  reset_world()
end)

-- G49e: a call of no notebook in flight when a remote backend exits (the :w of
-- a remote file while the connection drops) fails with the editor's own line,
-- which names the way back and is fitted to the message area (families.md
-- F22), not with rpc.lua's default, which a backend's error is shown whole as.
-- The write's line is an ERROR said after the write, which a :silent write
-- shows too (H0747); the exit's own line is a WARN.
-- The backend is stopped (SIGSTOP) so the write waits, then killed: its
-- transport exits 255, as ssh does when the session goes.
case("G49e a remote file's write in flight at the exit is said fitted", function()
  local WHOLE = "jupynvim: the fake backend exited (session or connection lost); :JupynvimConnect fake if the connection is gone"
  local W108 = "jupynvim: the fake backend exited (session or connection lost); :JupynvimConnect fake"
  local W68 = "jupynvim: the fake backend exited; :JupynvimConnect fake"
  local EXIT = "jupynvim-core (fake) exited (session or connection lost)"
  local ok, err = pcall(function()
    reset_world()
    -- the forms, room by room
    local forms = J._own_forms and J._own_forms.exit_call_remote
    for _, r in ipairs({
      { 111, WHOLE }, { 110, W108 }, { 85, W108 },
      { 84, "jupynvim: the fake backend exited (session or connection ...); :JupynvimConnect fake" },
      { 75, "jupynvim: the fake backend exited (session or co...); :JupynvimConnect fake" },
      { 74, W68 }, { 56, W68 },
      { 55, "jupynvim: fake exited; :JupynvimConnect fake" }, { 44, "jupynvim: fake exited; :JupynvimConnect fake" },
      { 43, "jupynvim: fake exited; :JupynvimConnect ..." },
    }) do
      local got = forms and J._fit_forms(forms("fake", "session or connection lost", nil, WHOLE), r[1]) or "no forms"
      chk(("G49e the line in %d cells: %s"):format(r[1], r[2]), got == r[2] and vim.api.nvim_strwidth(got) <= r[1], got)
    end
    -- the local backend's calls keep rpc.lua's line (it names no alias)
    do
      local cl = J._ensure_client()
      need("G49e the local backend answered", cl ~= nil and H.wait(15000, function()
        return cl.heard == true and cl.info ~= nil and tonumber(cl.info.pid) ~= nil
      end), "no answer")
      local core = tonumber(cl.info.pid)
      need("G49e the local backend is stopped", H.sigstop(core), "still running after 5 s")
      local got
      cl:call("fs_stat", { path = dir }, function(e) got = e or "no error" end)
      vim.uv.kill(core, "sigkill")
      H.wait(10000, function() return got ~= nil end)
      chk("G49e a local call in flight at the exit keeps rpc.lua's line",
        got == "backend exited (SIGKILL) - not connected? :JupynvimConnect", tostring(got))
      H.wait(500)
    end
    reset_world()
    J.config.remote = J.config.remote or {}
    J.config.remote.fake = { host = "fake-host", transport_cmd = { "/bin/sh", "-c", '"$@"; exit 255', "sh", CORE } }
    J._binary_verified = J._binary_verified or {}
    J._binary_verified.fake = true
    local file = dir .. "/g49e.txt"
    vim.fn.writefile({ "one" }, file)
    vim.cmd("edit " .. vim.fn.fnameescape("jupynvim://fake" .. file))
    local buf = vim.api.nvim_get_current_buf()
    need("G49e the remote file is read", H.wait(15000, function()
      return vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "one"
    end), table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "|"))
    -- A write that fails says why at ERROR, after the write (H0747): the exit's
    -- own line is a WARN said as it comes, the write's line an ERROR kept for
    -- the end of the write, so a literal :silent, which hides a WARN, shows it.
    for _, r in ipairs({ { cols = 80, room = 68, want = W68 }, { cols = 120, room = 108, want = W108 } }) do
      for _, how in ipairs({ "write", "silent write" }) do
        local label = ("G49e at %d columns"):format(r.cols) .. (how == "write" and "" or ", :" .. how)
        set_room(r.cols)
        need(label .. ": the message area is " .. r.room .. " cells", vim.v.echospace == r.room, tostring(vim.v.echospace))
        -- a backend that answered: a write that goes through first (it starts
        -- one again after the round before)
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "two " .. r.cols })
        pcall(vim.cmd, "write")
        local cl = J.clients.fake
        need(label .. ": the backend answered", cl ~= nil and H.wait(15000, function()
          return cl.heard == true and cl.info ~= nil and tonumber(cl.info.pid) ~= nil
        end), "no answer")
        local core = tonumber(cl.info.pid)
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "three " .. r.cols })
        -- (stopped whole before the write: on Linux the thread a request wakes runs on until the kill's thread stops
        -- the others, and on a loaded runner the write went through)
        need(label .. ": the backend is stopped", H.sigstop(core), "still running after 5 s")
        vim.defer_fn(function() vim.uv.kill(core, "sigkill") end, 300)
        local n0, l0 = #notes, size_of(LUALOG)
        pcall(vim.cmd, how)
        local upto = #notes
        H.wait(10000, function() return #level_since(n0, ERROR) >= 1 end)
        H.wait(300)
        local warns, errs = level_since(n0, WARN), level_since(n0, ERROR)
        chk(label .. ": the exit's line at WARN, then the write's own line fitted at ERROR, each once",
          #warns == 1 and warns[1] == EXIT and #errs == 1 and errs[1] == r.want and vim.api.nvim_strwidth(errs[1]) <= r.room,
          table.concat(warns, " | ") .. " / " .. table.concat(errs, " | "))
        local inside = {}
        for i = n0 + 1, upto do
          if notes[i].level == ERROR then inside[#inside + 1] = notes[i].msg end
        end
        chk(label .. ": the ERROR is said after the write, not inside it", #inside == 0 and #errs == 1,
          table.concat(inside, " | "))
        chk(label .. ": the buffer is still modified", vim.bo[buf].modified == true)
        chk(label .. ": the Lua log has the whole line", count_lines(log_from(l0), WHOLE) >= 1, log_from(l0):sub(-400))
        chk(label .. ": the file keeps what the last write that went through wrote", vim.fn.readfile(file)[1] == "two " .. r.cols,
          vim.inspect(vim.fn.readfile(file)))
      end
    end
  end)
  pcall(vim.cmd, "silent! bwipeout!")
  if J.config.remote then J.config.remote.fake = nil end
  set_room_back()
  chk("G49e the rounds ran", ok, tostring(err))
  reset_world()
end)

-- G49g: a remote file's :silent write that fails says why at ERROR (H0747).
-- (a) The respawn of its backend exits before it answers after this session's
-- deploy gave a WARN (spawn_client's notice of the deploy, `spoken`): that
-- notice is the write's failure, an ERROR, said once, and the write's own line
-- is not said again. (a2) The same for the notice of a reason the deploy only
-- logged, with a wrapper in front of the backend. (b) A start failure said
-- before the write (its record stands) is not the write's line: the write's
-- own call that fails with the same line says it, at ERROR, after the write.
-- (c) A listing that fails with the same line in the same turn as the write
-- does not take the write's ERROR.
case("G49g a remote file's :silent write that fails says why at ERROR", function()
  local build0, notify0, client_for0 = J._build_ssh_cmd, vim.notify, J.client_for
  local ok, err = pcall(function()
    reset_world()
    set_room(80)
    local function uri_buf(name)
      local path = dir .. "/" .. name .. ".txt"
      vim.fn.writefile({ "one" }, path)
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, "jupynvim://fake" .. path)
      vim.bo[buf].buftype = "acwrite"
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "one" })
      vim.bo[buf].modified = false
      vim.b[buf].jupynvim_alias = "fake"
      vim.b[buf].jupynvim_remote_path = path
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "two" })
      return buf, path
    end

    -- (a) a bare spawn (no transport_cmd, no setup_cmd, no Slurm) that exits
    -- 127 before it answers, after a deploy WARN of this session; the notifier
    -- is not Neovim's own, so the notice's level reaches the list
    do
      local label = "G49g (a) the deploy's notice for a backend that did not start"
      J.config.remote = J.config.remote or {}
      J.config.remote.fake = { host = "fake-host" }
      J._binary_verified = J._binary_verified or {}
      J._binary_verified.fake = true
      J._deploy_said.fake = { level = WARN, line = "jupynvim: fake: g49g deploy warning", short = "jupynvim: fake: g49g" }
      J._build_ssh_cmd = function() return { "/bin/sh", "-c", "exit 127" } end
      local seen = {}
      vim.notify = function(msg, level) seen[#seen + 1] = { msg = tostring(msg), level = level } end
      local buf, path = uri_buf("g49g-a")
      local l0 = size_of(LUALOG)
      pcall(vim.cmd, "silent write")
      H.wait(10000, function()
        for _, n in ipairs(seen) do if n.level == ERROR then return true end end
        return false
      end)
      H.wait(300)
      vim.notify = notify0
      J._build_ssh_cmd = build0
      local LINE = "jupynvim: fake: g49g deploy warning; no backend started"
      local errs, warns = {}, {}
      for _, n in ipairs(seen) do
        if n.level == ERROR then errs[#errs + 1] = n.msg elseif n.level == WARN then warns[#warns + 1] = n.msg end
      end
      chk(label .. ": its line is an ERROR, said once (the write's own line is not said again), and no WARN",
        #errs == 1 and errs[1] == LINE and #warns == 0,
        table.concat(warns, " | ") .. " / " .. table.concat(errs, " | "))
      chk(label .. ": the Lua log has the exit and the deploy's line",
        log_from(l0):find("remote fake: jupynvim-core exited (code=127) before it answered, after the deploy said: "
          .. "jupynvim: fake: g49g deploy warning", 1, true) ~= nil, log_from(l0):sub(-400))
      chk(label .. ": the buffer is still modified, the file as it was",
        vim.bo[buf].modified == true and vim.fn.readfile(path)[1] == "one", vim.inspect(vim.fn.readfile(path)))
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
      J._deploy_said.fake = nil
      J._start_failure_said.fake = nil
      J.clients.fake = nil
    end

    -- (a2) the same with a wrapper in front (a transport_cmd) that exits 127
    -- before it answers, after a deploy that only logged its reason
    -- (`unsaid`), on a host no backend has answered from: the notice names
    -- that reason, and is the write's failure, an ERROR
    do
      local label = "G49g (a2) the notice of a reason the deploy did not say"
      J.config.remote.fake = { host = "g49g-host", transport_cmd = { "/bin/sh", "-c", "exit 127" } }
      J._binary_verified.fake = true
      J._deploy_said.fake = { level = WARN, line = "jupynvim: fake: g49g logged line",
        unsaid = "g49g unsaid reason", unsaid_short = "g49g unsaid" }
      local seen = {}
      vim.notify = function(msg, level) seen[#seen + 1] = { msg = tostring(msg), level = level } end
      local buf, path = uri_buf("g49g-a2")
      pcall(vim.cmd, "silent write")
      H.wait(10000, function()
        for _, n in ipairs(seen) do if n.level == ERROR then return true end end
        return false
      end)
      H.wait(300)
      vim.notify = notify0
      local LINE = "jupynvim-core (fake) exited (code=127); g49g unsaid reason"
      local errs, warns = {}, {}
      for _, n in ipairs(seen) do
        if n.level == ERROR then errs[#errs + 1] = n.msg elseif n.level == WARN then warns[#warns + 1] = n.msg end
      end
      chk(label .. ": its line is an ERROR, said once (the write's own line is not said again), and no WARN",
        #errs == 1 and errs[1] == LINE and #warns == 0,
        table.concat(warns, " | ") .. " / " .. table.concat(errs, " | "))
      chk(label .. ": the buffer is still modified, the file as it was",
        vim.bo[buf].modified == true and vim.fn.readfile(path)[1] == "one", vim.inspect(vim.fn.readfile(path)))
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
      J._deploy_said.fake = nil
      J._start_failure_said.fake = nil
      J.clients.fake = nil
    end

    -- (b) the record of a start failure said before the write
    do
      local label = "G49g (b) a start failure said before the write"
      local LINE = "jupynvim: the fake backend could not be started; :JupynvimConnect fake"
      J._start_failure_said.fake = LINE
      J.client_for = function()
        return { call_sync = function(_, method)
          if method == "fs_write" then return LINE end
          return nil, {}
        end }
      end
      local buf = uri_buf("g49g-b")
      local n0 = #notes
      pcall(vim.cmd, "silent write")
      local upto = #notes
      H.wait(5000, function() return #level_since(n0, ERROR) >= 1 end)
      H.wait(300)
      J.client_for = client_for0
      local errs, warns = level_since(n0, ERROR), level_since(n0, WARN)
      chk(label .. ": the write says it at ERROR, once, after the write, and no WARN",
        #errs == 1 and errs[1] == J._fit_own(LINE) and #warns == 0 and upto == n0,
        table.concat(warns, " | ") .. " / " .. table.concat(errs, " | ") .. " / inside: " .. (upto - n0))
      chk(label .. ": the buffer is still modified", vim.bo[buf].modified == true)
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
      J._start_failure_said.fake = nil
    end

    -- (c) an exit fails the explorer's listing and the write in one turn with
    -- the same line: the listing's WARN, said first, does not take the
    -- write's ERROR (whichever call the exit fails first)
    do
      local label = "G49g (c) a listing and the write fail with one line in one turn"
      local LINE = "jupynvim: the fake backend exited (SIGKILL); :JupynvimConnect fake if the connection is gone"
      local n0 = #notes
      J._write_enter()
      J._call_failed("fake", "fs_list", LINE, nil)
      J._call_failed("fake", "fs_write", LINE, nil, { write = true })
      local upto = #notes
      J._write_leave()
      H.wait(5000, function() return #level_since(n0, ERROR) >= 1 end)
      H.wait(300)
      local errs, warns = level_since(n0, ERROR), level_since(n0, WARN)
      chk(label .. ": the listing's line at WARN at once, the write's at ERROR after the write",
        #warns == 1 and warns[1] == J._fit_own(LINE) and #errs == 1 and errs[1] == J._fit_own(LINE) and upto == n0 + 1,
        table.concat(warns, " | ") .. " / " .. table.concat(errs, " | ") .. " / inside: " .. (upto - n0))
    end
  end)
  vim.notify, J._build_ssh_cmd, J.client_for = notify0, build0, client_for0
  if J._deploy_said then J._deploy_said.fake = nil end
  if J.config.remote then J.config.remote.fake = nil end
  set_room_back()
  chk("G49g the rounds ran", ok, tostring(err))
  reset_world()
end)

-- P26: a fit runs only when a line with forms is shown, and a resize fits
-- only the windows that show a notice with forms.
case("G49b a fit is made only for a line with forms", function()
  reset_world()
  local real_fit, count = J._fit_forms, 0
  J._fit_forms = function(...) count = count + 1; return real_fit(...) end
  local ok, err = pcall(function()
    local o = open_nb("g49b")
    need("G49b the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    vim.api.nvim_set_current_win(o.win)
    set_room(80)
    -- successful actions on a live notebook
    vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
    J.run_cell(o.buf)
    J.add_cell(o.buf, "below")
    H.wait(1500)
    vim.cmd("doautocmd VimResized")
    vim.cmd("doautocmd WinResized")
    chk("G49b successful actions and a resize make no fit", count == 0, tostring(count))
    -- a notice with no forms: a resize leaves it alone
    Notice.set(o.nb, "restarting", T("restarting_stop"))
    vim.cmd("doautocmd VimResized")
    vim.cmd("doautocmd WinResized")
    vim.cmd("doautocmd TabEnter")
    chk("G49b a notice with no forms is never fitted", count == 0 and winbar(o.win) == Notice.winbar(T("restarting_stop")),
      tostring(count))
    -- a notice with forms: one fit when it is set, one for each resize event
    Notice.clear(o.nb)
    local whole = T("respawn_failed", FIT_WHY)
    J._forms_of(whole, J._own_forms.respawn_failed(nil, FIT_WHY))
    Notice.set(o.nb, "blocked", whole)
    chk("G49b a notice with forms is fitted once for its one window", count == 1, tostring(count))
    count = 0
    vim.cmd("doautocmd VimResized")
    chk("G49b VimResized fits the one window that shows the notice", count == 1, tostring(count))
    vim.cmd("doautocmd WinResized")
    chk("G49b WinResized fits it again", count == 2, tostring(count))
    vim.cmd("doautocmd TabEnter")
    chk("G49b TabEnter fits it again", count == 3, tostring(count))
    -- a window with no notebook is not looked at for a fit
    vim.cmd("vsplit | enew")
    count = 0
    vim.cmd("doautocmd VimResized")
    chk("G49b a window with no notebook costs no fit", count == 1, tostring(count))
    -- a fit that fails leaves the whole text on the winbar
    local real_notice_fit = Notice.fit
    Notice.fit = function() error("the fit failed") end
    Notice.set(o.nb, "blocked", whole)
    Notice.fit = real_notice_fit
    chk("G49b a fit that fails leaves the whole text on the winbar", winbar(o.win) == Notice.winbar(whole), winbar(o.win))
    Notice.set(o.nb, "blocked", whole)
    -- a second notebook in the window made above: it has no notice, and a
    -- resize takes only the first notebook's window again
    set_room(161)
    vim.o.equalalways = false
    local o2 = open_nb("g49b2")
    vim.api.nvim_win_set_width(o2.win, 100)
    local real_apply, applied = Notice.apply, 0
    Notice.apply = function(...) applied = applied + 1; return real_apply(...) end
    vim.cmd("doautocmd VimResized")
    Notice.apply = real_apply
    chk("G49b a resize takes again only the window that shows a notice with forms", applied == 1, tostring(applied))
    -- a window whose width changed while its tab page was not shown (:tabdo
    -- wincmd = does it; Neovim fires WinResized for the shown tab page only):
    -- entering the tab page fits it
    Notice.set(o2.nb, "blocked", whole)
    chk("G49b the second notebook's winbar is the form for its 100 cells", winbar(o2.win) ==
      Notice.winbar(J._fit_forms(J._forms_of(whole), 98)), winbar(o2.win))
    vim.api.nvim_set_current_win(o.win)
    vim.cmd("tabnew")
    vim.api.nvim_win_set_width(o2.win, 70)
    vim.cmd("tabprevious")
    chk("G49b entering the tab page fits the window that was resized while it was away",
      vim.api.nvim_win_get_width(o2.win) == 70 and winbar(o2.win) == Notice.winbar(EXACT_FAKE.respawn_failed[68]) and
      winbar(o2.win) ~= Notice.winbar(J._fit_forms(J._forms_of(whole), 98)), winbar(o2.win))
    vim.o.equalalways = true
  end)
  J._fit_forms = real_fit
  set_room_back()
  chk("G49b the rounds ran", ok, tostring(err))
  reset_world()
end)

-- ── cleanup ─────────────────────────────────────────────────────────────────
G.finish()
