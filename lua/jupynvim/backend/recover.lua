-- Backend loss and recovery.
--
-- When a backend process exits, every notebook bound to it is marked detached
-- at once, a new backend is started, and each notebook is restored on it from
-- the editor's own copy (restore_session), so the edits and the outputs made
-- since the last save survive. A kernel that was running is started again with
-- the kernelspec it was started with. The calls made meanwhile wait inside
-- lua/jupynvim/rpc.lua (hold, restored, kernel_ready) and go to the restored
-- session. Each notebook shows one notice line (lua/jupynvim/notebook/notice.lua).
--
-- A backend that cannot start, or that crashes three times within a minute, is
-- not started again by itself: a stub client answers every call with one line.
--
-- install(M) writes onto the main module table, like the other backend modules.

local RPC      = require("jupynvim.rpc")
local Log      = require("jupynvim.log")
local Notebook = require("jupynvim.notebook")
local Notice   = require("jupynvim.notebook.notice")
local Ipynb    = require("jupynvim.notebook.ipynb")
local W        = require("jupynvim.notebook.widgets")

local Recover = {}

-- The first line of a message, at most 120 bytes (cut between characters):
-- what goes inside a notice.
local function first_line(s)
  return RPC.cut_utf8(tostring(s):match("^[^\r\n]*"), 120)
end

-- s without its terminal escape sequences: a CSI (ESC [, its parameters, a
-- final byte: colors), a string (ESC ], P, X, ^ or _ up to BEL or ESC \: a
-- window title from a login script) and any other ESC sequence (ESC, its
-- intermediates, a final byte). A string with no end runs to the end of s. An
-- ESC that starts nothing is dropped alone.
local function strip_escapes(s)
  if not s:find("\27", 1, true) then return s end
  local out, i, n = {}, 1, #s
  while i <= n do
    local e = s:find("\27", i, true)
    if not e then
      out[#out + 1] = s:sub(i)
      break
    end
    out[#out + 1] = s:sub(i, e - 1)
    local kind = s:sub(e + 1, e + 1)
    local stop
    if kind == "[" then
      stop = select(2, s:find("^%[[0-?]*[ -/]*[@-~]", e + 1))
    elseif kind ~= "" and ("]PX^_"):find(kind, 1, true) then
      local j = e + 2
      stop = n
      while j <= n do
        local b = s:byte(j)
        if b == 7 then stop = j; break end
        if b == 27 and s:byte(j + 1) == 92 then stop = j + 1; break end
        j = j + 1
      end
    else
      stop = select(2, s:find("^[ -/]*[0-~]", e + 1))
    end
    i = (stop or e) + 1
  end
  return table.concat(out)
end

-- The text of a backend's last stderr line as it is shown inside a notice: no
-- escape sequences (a colored error, a title), only what follows the last
-- carriage return (a progress line), no other control characters.
local function stderr_text(tail)
  local t = strip_escapes(tail)
  t = t:match("[^\r]*$"):gsub("%c", " ")
  return vim.trim(t)
end

-- Why a backend did not start or ended at once: the reason of its exit and,
-- when it wrote one, the last line of its stderr ("code=1: srun: Check ..."),
-- as one notice-sized line. `fallback` stands in for the reason of a client
-- with no recorded exit.
local function failed_why(cl, fallback)
  local why = cl.exit and cl.exit.reason or fallback
  if type(cl.stderr_tail) == "string" then
    local t = stderr_text(cl.stderr_tail)
    if t ~= "" then why = tostring(why) .. ": " .. t end
  end
  return first_line(why)
end

function Recover.install(M)

-- ---------- state ----------

M._crash_limit = 3          -- crashes inside the window that stop the restarts
M._crash_window_ms = 60000
M._crash_log = {}           -- alias -> { ms, ... } (monotonic, vim.uv.hrtime() / 1e6)
M._blocked = {}             -- alias -> true while a stub stands in for the backend
M._respawning = {}          -- alias -> true while _backend_exited is inside spawn_for
M._lifted_stubs = {}        -- alias -> the stub a reconnect took out of routing (connect.lua)
M._last_exit = nil          -- { alias, code, signal, reason, refine } of the last exit seen (refine: its name may still be refined, M._prev_exit)
M._last_restore_ms = nil    -- restore_session round trip of the last restore
M._start_failure_said = {}  -- alias -> the line a backend that did not start was said with (spawn_client clears it)
M._write_depth = 0          -- above 0 while the BufWriteCmd of a notebook runs (init.lua)
M._write_errors = {}        -- line -> true: held at ERROR at once during the write that runs (M._said_error_in_write)
M._write_holds = nil        -- true while the outermost write of a typed line or key runs where the mode line covers (M._bufwrite)
-- How long the restart's kernel start may go unanswered before the notebook is
-- blocked (D52): the backend's own start timeout (300 s, START_TIMEOUT in
-- core/src/kernel/mod.rs) and 30 s. The editor never gives up on a start the
-- backend still waits for. M._kernel_wait_ms, when set, stands in for it (the
-- specs make it short).
M.KERNEL_WAIT_MS = (300 + 30) * 1000
M._kernel_wait_ms = nil

-- Every line the user can be shown. From restarting to disconnected they are
-- winbar lines (Notice.set), and the guard, respawn_failed and restore_failed
-- are also notified; blocked_call, kernel_lost and kernel_stopped are what
-- calls fail with; the rest are only notified. A remote alias has its own respawn_failed,
-- blocked_call and remote_copy (the _remote ones): its connection may be what
-- is gone, and only :JupynvimConnect brings that back. An alias whose backend
-- runs in a Slurm job (:JupynvimUseJob, or a `slurm` profile) has the _slurm
-- ones: the job may be what ended, and only :JupynvimUseJob with a new job
-- brings that back (a restart through the ended job fails the same way). They
-- name it with a job id to fill in: typed without one, :JupynvimUseJob clears
-- the job and the backend goes back to the login node. The lines that name a
-- way back also have forms (M._own_forms, below): shorter wordings of the
-- same way back, from which the one that fits the room is shown.
M._notice_text = {
  restarting = "jupynvim: backend exited (%s); restarting it, your edits are kept",
  restarting_stop = "jupynvim: restarting the backend; your edits are kept",
  kernel = "jupynvim: backend restarted after a crash; restarting the kernel",
  kernel_stop = "jupynvim: backend restarted; restarting the kernel",
  restored_kernel = "jupynvim: backend restarted after a crash; kernel restarted, outputs kept",
  restored = "jupynvim: backend restarted after a crash; outputs kept",
  restored_stop_kernel = "jupynvim: backend restarted; kernel restarted, outputs kept",
  restored_stop = "jupynvim: backend restarted; outputs kept",
  kernel_failed = "jupynvim: backend restarted; the kernel did not start (%s), outputs kept",
  -- the restart's kernel start got no answer in the bound (%d is its seconds):
  -- the winbar of a notebook that is blocked for it
  kernel_timeout = "jupynvim: backend restarted; the kernel start got no answer in %d s, outputs kept. " ..
    ":JupynvimRecover restarts the backend; :w still saves",
  -- %s is "; log: <path>" (the path with the home directory as ~, or
  -- <alias>:<path> for a remote backend) or empty. The path comes before the
  -- hint: a window too narrow for the line loses its end, and the path is
  -- worth more than the hint, which the notify names as well. A closing
  -- parenthesis follows the path, where a terminal's word selection stops (a
  -- period or a semicolon would be taken with the path by some).
  guard = "jupynvim: the backend keeps crashing (%d times in %d s%s); :JupynvimRecover tries again",
  respawn_failed = "jupynvim: the backend could not be restarted (%s). " ..
    ":JupynvimRecover tries again; :w still saves",
  respawn_failed_remote = "jupynvim: the %s backend could not be restarted (%s). " ..
    ":JupynvimConnect %s if the connection is gone, then :JupynvimRecover; :w still saves",
  respawn_failed_slurm = "jupynvim: the %s backend could not be restarted (%s). " ..
    ":JupynvimUseJob %s <new jobid> if its job ended, :JupynvimConnect %s if the connection is gone, " ..
    "then :JupynvimRecover; :w still saves",
  restore_failed = "jupynvim: this notebook could not be restored (%s). " ..
    ":JupynvimRecover tries again; :w still saves",
  notebook_closed = "jupynvim: the notebook was closed",
  disconnected = "jupynvim: disconnected from %s; :JupynvimConnect %s, then :JupynvimRecover",
  unread_file = "jupynvim: the file on disk could not be read, and is not this notebook; :w! writes over it",
  -- what a blocked notebook's calls fail with, and what the stub of an alias
  -- (the local one included) answers to everything else: the explorer, the
  -- language server, an open
  blocked_call = "jupynvim: the backend is not running; :JupynvimRecover restarts it",
  -- what the calls of a notebook whose backend stopped answering fail with
  blocked_call_stalled = "jupynvim: the backend does not answer; :JupynvimRecover restarts it",
  blocked_call_remote = "jupynvim: the %s backend is not running; " ..
    ":JupynvimConnect %s if the connection is gone, then :JupynvimRecover",
  blocked_call_slurm = "jupynvim: the %s backend is not running; " ..
    ":JupynvimUseJob %s <new jobid> if its job ended, :JupynvimConnect %s if the connection is gone, " ..
    "then :JupynvimRecover",
  kernel_lost = "jupynvim: the backend exited (%s) before the kernel answered; the kernel is restarting",
  -- a stop whose reply was out at the exit: the user stopped that kernel, and
  -- nothing starts one again
  kernel_stopped = "jupynvim: the backend exited (%s); the kernel is stopped",
  remote_copy = "jupynvim: the %s backend is not running, so the notebook was saved to %s. " ..
    ":JupynvimConnect %s if the connection is gone, then :JupynvimRecover, then :w, saves it on %s",
  remote_copy_slurm = "jupynvim: the %s backend is not running, so the notebook was saved to %s. " ..
    ":JupynvimUseJob %s <new jobid> if its job ended, :JupynvimConnect %s if the connection is gone, " ..
    "then :JupynvimRecover, then :w, saves it on %s",
  no_notebook_exit = "jupynvim-core (%s) exited (%s)",
  -- what a call in flight at the exit of a remote backend fails with when
  -- nothing else is decided for it (a call of no notebook: a remote file's
  -- read or write, the explorer's, the language server's)
  exit_call_remote = "jupynvim: the %s backend exited (%s); :JupynvimConnect %s if the connection is gone",
  -- A remote backend that did not start with no notebook bound to it (an
  -- open, the explorer, :JupynvimUseJob started it): the warning, and what
  -- every call on it fails with. The local one has no_notebook_exit for both.
  start_failed_remote = "jupynvim: the %s backend could not be started (%s). " ..
    ":JupynvimConnect %s if the connection is gone",
  start_failed_slurm = "jupynvim: the %s backend could not be started (%s). " ..
    ":JupynvimUseJob %s <new jobid> if its job ended, :JupynvimConnect %s if the connection is gone",
  nothing_to_recover = "jupynvim: nothing to recover",
  recover_cleared = "jupynvim: the %s backend may start again; no notebook needed restoring",
  -- :JupynvimUseJob with a word that is not a Slurm job id (%s is the word, or
  -- the words when there were several); an ERROR. It has forms: the word is
  -- the user's, and the usage is what the line is for.
  use_job_usage = "jupynvim: :JupynvimUseJob <alias> [<jobid>]: %s is not a Slurm job id " ..
    "(digits, with _<task> or +<component>)",
  -- The image members an open left in the backend (stand-ins: the editor never
  -- fetched them) that could not be read back from the file: a restore after a
  -- crash (stand_ins_lost), a save from the editor's copy (stand_ins_left_out),
  -- a remote copy (the clause remote_copy_left, after the copy's line). The
  -- first %s is "<n> images" or "1 image" (images_of), then the file (the path
  -- with the home directory as ~, or <alias>:<path>), then the words that agree
  -- with the count.
  stand_ins_lost = "jupynvim: %s of %s could not be read back after the crash; " ..
    "the next :w saves the notebook without %s",
  stand_ins_left_out = "jupynvim: %s of %s %s not in the file any more and %s left out of the save",
  remote_copy_left = "; %s never shown %s left out of the copy and %s in %s:%s",
}

-- "<n> images", or "1 image".
local function images_of(n)
  return n == 1 and "1 image" or (tostring(n) .. " images")
end

local function text(key, ...)
  return M._notice_text[key]:format(...)
end

-- Whether the backend of this alias runs in a Slurm job: the alias has a job
-- from :JupynvimUseJob, or its profile has a `slurm` string (the two things
-- _build_ssh_cmd wraps the backend's command with).
local function slurm_alias(alias)
  if alias == nil or alias == "local" then return false end
  if M._slurm_cache and M._slurm_cache[alias] then return true end
  local profile = M.config and M.config.remote and M.config.remote[alias]
  return type(profile) == "table" and type(profile.slurm) == "string" and profile.slurm ~= ""
end

-- ---------- the names an exit is shown with ----------

-- The reasons the editor gives for the two codes it cannot take as they are.
-- ssh reports every end of a session by a signal as its own status 255 (sshd
-- sends `exit-signal` and the client turns each into 255, the status of a
-- dropped connection), and srun exits 253 for a step that ran out of memory.
-- Neither says what ended the session, so each is named for what it stands
-- for, and the signal itself is named by M._prev_exit once the next session
-- has read it from the record the wrapper of connect.lua keeps.
M._reason_lost = "session or connection lost"
M._reason_failed = "connection failed"
M._reason_oom = "out of memory (SIGKILL)"

-- The reason an exit of the backend of `alias` is shown with. `dead` is its
-- client (dead.heard: it answered once). A remote alias's exit with status 255
-- is a lost session or connection, or a failed connection when the backend
-- never answered; an alias that runs in a Slurm job (:JupynvimUseJob, or a
-- `slurm` profile) and exits 253 ran out of memory. Everything else is
-- rpc.lua's: a signal by its name, any other code as code=N (the local
-- backend's 255 and 253, a remote one's 253 with no srun, 1, 126, 127 and a
-- custom transport's own code stay codes, and their stderr line says why).
function M._exit_reason(dead, alias, code, signal)
  local c, sig = tonumber(code) or 0, tonumber(signal) or 0
  if sig == 0 and alias ~= nil and alias ~= "" and alias ~= "local" then
    if c == 255 then
      return (type(dead) == "table" and dead.heard) and M._reason_lost or M._reason_failed
    end
    if c == 253 and slurm_alias(alias) then return M._reason_oom end
  end
  return RPC.exit_reason(c, sig)
end

-- The lines that depend on whether the backend is the local one, a remote
-- alias's or one in a Slurm job: what a call on a blocked notebook fails with,
-- what the alias's stub answers, and the start failure.
local function blocked_call_text(alias)
  if alias == nil or alias == "local" then return text("blocked_call") end
  if slurm_alias(alias) then return text("blocked_call_slurm", alias, alias, alias) end
  return text("blocked_call_remote", alias, alias)
end

-- How many screen cells a message can use before Neovim raises a hit-enter
-- prompt: the last line (v:echospace, which leaves out the ruler and the
-- pending command) and, with a taller 'cmdheight', the lines above it. A
-- 'cmdheight' of 0 has no lines above the last one to give.
local function echo_room()
  return vim.v.echospace + math.max(vim.o.cmdheight - 1, 0) * vim.o.columns
end

-- ---------- forms of the lines that name a way back ----------

-- A line that names a way back (a command to type) is never cut: where the
-- whole line does not fit, a shorter wording of the same way back is shown. The
-- forms follow the whole line, longest first. A form is a string, or
-- { head, why, tail }, which stands for three tries: head (why) tail, the
-- reason cut with "..." to what is left, and head tail. A is the alias, W
-- the reason a backend gave, P the path of a copy with the home directory
-- as ~. The whole texts are M._notice_text's and do not change.
M._own_forms = {
  respawn_failed = function(_, w)
    return {
      { "jupynvim: the backend could not be restarted", w, ". :JupynvimRecover tries again; :w still saves" },
      "jupynvim: the backend could not be restarted; :JupynvimRecover",
      "jupynvim: backend not restarted; :JupynvimRecover",
    }
  end,
  respawn_failed_remote = function(a, w)
    return {
      { "jupynvim: the " .. a .. " backend could not be restarted", w,
        ". :JupynvimConnect " .. a .. " if the connection is gone, then :JupynvimRecover; :w still saves" },
      "jupynvim: the " .. a .. " backend could not be restarted; :JupynvimConnect " .. a .. ", then :JupynvimRecover",
      "jupynvim: " .. a .. " not restarted; :JupynvimConnect " .. a .. ", then :JupynvimRecover",
      "jupynvim: " .. a .. " down; :JupynvimConnect " .. a .. ", :JupynvimRecover",
    }
  end,
  respawn_failed_slurm = function(a, w)
    return {
      { "jupynvim: the " .. a .. " backend could not be restarted", w,
        ". :JupynvimUseJob " .. a .. " <new jobid> if its job ended, :JupynvimConnect " .. a ..
        " if the connection is gone, then :JupynvimRecover; :w still saves" },
      "jupynvim: the " .. a .. " backend could not be restarted; :JupynvimUseJob " .. a ..
        " <new jobid> or :JupynvimConnect " .. a .. ", then :JupynvimRecover",
      "jupynvim: the " .. a .. " backend could not be restarted; :JupynvimUseJob " .. a ..
        " <new jobid>, then :JupynvimRecover",
      "jupynvim: " .. a .. " not restarted; :JupynvimUseJob " .. a .. " <jobid>, :JupynvimRecover",
      "jupynvim: " .. a .. " down; :JupynvimUseJob " .. a .. " <jobid>, :JupynvimRecover",
    }
  end,
  restore_failed = function(_, w)
    return {
      { "jupynvim: this notebook could not be restored", w, ". :JupynvimRecover tries again; :w still saves" },
      "jupynvim: this notebook could not be restored; :JupynvimRecover",
      "jupynvim: notebook not restored; :JupynvimRecover",
    }
  end,
  start_failed_remote = function(a, w)
    return {
      { "jupynvim: the " .. a .. " backend could not be started", w,
        ". :JupynvimConnect " .. a .. " if the connection is gone" },
      "jupynvim: the " .. a .. " backend could not be started; :JupynvimConnect " .. a,
      "jupynvim: " .. a .. " did not start; :JupynvimConnect " .. a,
    }
  end,
  start_failed_slurm = function(a, w)
    return {
      { "jupynvim: the " .. a .. " backend could not be started", w,
        ". :JupynvimUseJob " .. a .. " <new jobid> if its job ended, :JupynvimConnect " .. a ..
        " if the connection is gone" },
      "jupynvim: the " .. a .. " backend could not be started; :JupynvimUseJob " .. a ..
        " <new jobid> or :JupynvimConnect " .. a,
      "jupynvim: the " .. a .. " backend could not be started; :JupynvimUseJob " .. a .. " <new jobid>",
      "jupynvim: " .. a .. " did not start; :JupynvimUseJob " .. a .. " <new jobid>",
    }
  end,
  -- :JupynvimDisconnect, and the write a failed :e! leaves a notebook unable to make
  disconnected = function(a, _, _, whole)
    return {
      whole,
      "jupynvim: " .. a .. " disconnected; :JupynvimConnect " .. a .. ", :JupynvimRecover",
      "jupynvim: " .. a .. " closed; :JupynvimConnect " .. a .. ", :JupynvimRecover",
    }
  end,
  unread_file = function(_, _, _, whole)
    return {
      whole,
      "jupynvim: the file on disk could not be read; :w! writes over it",
      "jupynvim: file on disk not read; :w! writes over it",
    }
  end,
  -- the restart after an exit: no way back to name, the restart is on its
  -- way. The reason (a lost session, out of memory) is worth more than the
  -- note on the edits, so a narrow window drops the note first, then cuts
  -- the reason, then drops it.
  restarting = function(_, w, _, whole)
    return {
      whole,
      { "jupynvim: backend exited", w, "; restarting it" },
      "jupynvim: restarting the backend",
    }
  end,
  -- the calls of no notebook a remote backend's exit leaves: the reason is
  -- kept before the words on when to connect
  exit_call_remote = function(a, w, _, whole)
    return {
      whole,
      { "jupynvim: the " .. a .. " backend exited", w, "; :JupynvimConnect " .. a },
      "jupynvim: " .. a .. " exited; :JupynvimConnect " .. a,
    }
  end,
  -- the exit of a backend that had answered, with no notebook open on it
  no_notebook_exit = function(a, w)
    return {
      { "jupynvim-core (" .. a .. ") exited", w, "" },
    }
  end,
  -- a restart whose kernel did not start: no way back to name, but the line
  -- keeps what it says of the outputs
  kernel_failed = function(_, w)
    return {
      { "jupynvim: backend restarted; the kernel did not start", w, ", outputs kept" },
      "jupynvim: backend restarted; kernel not started, outputs kept",
      "jupynvim: kernel not started, outputs kept",
    }
  end,
  -- the restart's kernel start got no answer: the way back, :JupynvimRecover,
  -- stays in every form; the note on the edits and the outputs go first. `w`
  -- is the bound in seconds.
  kernel_timeout = function(_, w, _, whole)
    local n = tostring(w)
    return {
      whole,
      "jupynvim: backend restarted; the kernel start got no answer in " .. n .. " s, outputs kept. " ..
        ":JupynvimRecover restarts the backend",
      "jupynvim: backend restarted; the kernel start got no answer in " .. n .. " s. " ..
        ":JupynvimRecover restarts the backend",
      "jupynvim: the kernel start got no answer in " .. n .. " s; :JupynvimRecover restarts the backend",
      "jupynvim: kernel start got no answer; :JupynvimRecover restarts the backend",
      "jupynvim: kernel start got no answer; :JupynvimRecover",
      "jupynvim: kernel not started; :JupynvimRecover",
    }
  end,
  -- what a held call fails with when its backend stopped answering
  blocked_call_stalled = function(_, _, _, whole)
    return {
      whole,
      "jupynvim: backend not answering; :JupynvimRecover restarts it",
      "jupynvim: backend not answering; :JupynvimRecover",
      "jupynvim: no answer; :JupynvimRecover",
    }
  end,
  -- :JupynvimUseJob with a word that is not a job id: the usage, then the word
  -- in a reason that is cut to the room, then the state alone
  use_job_usage = function(_, w, _, whole)
    return {
      whole,
      { "jupynvim: :JupynvimUseJob <alias> [<jobid>]: not a Slurm job id", w, "" },
      { "jupynvim: not a Slurm job id", w, "" },
      "jupynvim: not a Slurm job id",
    }
  end,
  -- the copies: `whole` is the whole line, which names the copy's own path;
  -- a form too narrow for the path says where it is written (the whole line
  -- is in lua.log). `copy` is what the line of several copies is made from
  -- (remote_copies, below).
  -- `left`, when the copy left images out, is how many: the whole line names
  -- them with where they stay, each shorter form says how many after its way
  -- back, and the forms without the count follow (the whole line is in lua.log).
  remote_copy = function(a, _, p, whole, left)
    return M._with_left_out({
      whole,
      "jupynvim: " .. a .. " down, a copy was saved to " .. p .. "; :JupynvimRecover, then :w",
      "jupynvim: " .. a .. " down, a copy was saved (path in lua.log); :JupynvimConnect " .. a ..
        ", then :JupynvimRecover, then :w",
      "jupynvim: " .. a .. " down, a copy was saved; :JupynvimConnect " .. a .. ", then :JupynvimRecover, then :w",
      "jupynvim: " .. a .. " down, a copy was saved (path in lua.log); :JupynvimRecover, then :w",
      "jupynvim: " .. a .. " down, a copy was saved; :JupynvimRecover, then :w",
      copy = { alias = a, step = ":JupynvimConnect " .. a },
    }, left, a)
  end,
  remote_copy_slurm = function(a, _, p, whole, left)
    return M._with_left_out({
      whole,
      "jupynvim: " .. a .. " down, a copy was saved to " .. p .. "; :JupynvimRecover, then :w",
      "jupynvim: " .. a .. " down, a copy was saved (path in lua.log); :JupynvimUseJob " .. a ..
        " <jobid>, :JupynvimRecover, :w",
      "jupynvim: " .. a .. " down, a copy was saved; :JupynvimUseJob " .. a .. " <jobid>, :JupynvimRecover, :w",
      "jupynvim: " .. a .. " down, a copy was saved (path in lua.log); :JupynvimRecover, then :w",
      "jupynvim: " .. a .. " down, a copy was saved; :JupynvimRecover, then :w",
      copy = { alias = a, step = ":JupynvimUseJob " .. a .. " <jobid>" },
    }, left, a)
  end,
  -- the images a restore could not read back (D65c); `n` is how many, `f` the
  -- file as the whole line names it. The file goes first, then the note on
  -- the next save; the count stays in every form.
  stand_ins_lost = function(n, f, _, whole)
    local imgs = images_of(n)
    local tail = vim.fn.fnamemodify(f, ":t")
    return {
      whole,
      "jupynvim: " .. imgs .. " of " .. tail .. " could not be read back after the crash; " ..
        "the next :w saves the notebook without " .. (n == 1 and "it" or "them"),
      "jupynvim: " .. imgs .. " could not be read back after the crash; :w saves without " .. (n == 1 and "it" or "them"),
      "jupynvim: " .. imgs .. " lost in the crash; :w saves without " .. (n == 1 and "it" or "them"),
      "jupynvim: " .. imgs .. " lost in the crash",
    }
  end,
  -- the images a save from the editor's copy left out (D65b)
  stand_ins_left_out = function(n, f, _, whole)
    local imgs = images_of(n)
    local tail = vim.fn.fnamemodify(f, ":t")
    local was, are = n == 1 and "was" or "were", n == 1 and "is" or "are"
    return {
      whole,
      "jupynvim: " .. imgs .. " of " .. tail .. " " .. was .. " not in the file any more and " .. are ..
        " left out of the save",
      "jupynvim: " .. imgs .. " " .. was .. " not in the file any more and " .. are .. " left out of the save",
      "jupynvim: " .. imgs .. " not in the file, left out of the save",
      "jupynvim: " .. imgs .. " left out of the save",
    }
  end,
  -- the copies one write saved (:wa over several remote notebooks), as one
  -- line: `copies` is the `copy` of each line, in the order they were said.
  -- Each alias is named once, with the command that brings its backend back;
  -- the narrower forms keep :JupynvimRecover and :w, which serve every alias.
  remote_copies = function(copies)
    local aliases, steps, seen = {}, {}, {}
    for _, c in ipairs(copies) do
      if not seen[c.alias] then
        seen[c.alias] = true
        aliases[#aliases + 1] = c.alias
        steps[#steps + 1] = c.step
      end
    end
    local n = #copies
    local down = "jupynvim: " .. table.concat(aliases, ", ") .. " down, " .. n
    local back = "; :JupynvimRecover, then :w"
    local each = "; " .. table.concat(steps, ", ") .. ", then :JupynvimRecover, then :w"
    return {
      down .. " copies were saved (paths in lua.log)" .. each,
      down .. " copies were saved" .. each,
      down .. " copies were saved (paths in lua.log)" .. back,
      down .. " copies were saved" .. back,
      down .. " copies saved" .. back,
      "jupynvim: " .. (#aliases > 1 and "backends" or "backend") .. " down, " .. n .. " copies saved" .. back,
      "jupynvim: " .. n .. " copies saved" .. back,
    }
  end,
}

-- The forms of a remote copy of `alias` that left `left` images out (nil:
-- none, the forms as they are): forms[1], the whole line, names them with
-- where they stay; each shorter form of the copy then says how many after its
-- way back, then two short forms with the count, and the same forms without
-- the count follow (the whole line is in lua.log).
function M._with_left_out(forms, left, alias)
  if left == nil then return forms end
  local out = { forms[1], copy = forms.copy }
  local note = "; " .. images_of(left) .. " left out"
  for i = 2, #forms do out[#out + 1] = forms[i] .. note end
  out[#out + 1] = "jupynvim: " .. alias .. " down, copy saved, " .. images_of(left) .. " left out; :JupynvimRecover, :w"
  out[#out + 1] = "jupynvim: " .. alias .. " down, copy without " .. images_of(left) .. "; :JupynvimRecover, :w"
  for i = 2, #forms do out[#out + 1] = forms[i] end
  return out
end

-- The cells a reason keeps at least, before the tries that drop it are taken.
M._REASON_MIN = 16

-- The longest start of s, cut between characters, that is at most n cells
-- wide. Cells are nvim_strwidth's, which is what the screen shows: a wide
-- character takes two, a byte that is not UTF-8 four (Neovim shows it as
-- <xx>), a control character two.
function M._cut_cells(s, n)
  local width = vim.api.nvim_strwidth
  if width(s) <= n then return s end
  local lo, hi = 0, #s
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if width(RPC.cut_utf8(s, mid)) <= n then lo = mid else hi = mid - 1 end
  end
  return RPC.cut_utf8(s, lo)
end

-- s cut to n cells, ending with "..." inside them so that the cut shows;
-- whole when it fits, and with no mark in a room of three cells or fewer
-- (nothing in a room of no cells or fewer).
function M._cut_marked(s, n)
  if vim.api.nvim_strwidth(s) <= n then return s end
  if n <= 3 then return M._cut_cells(s, n) end
  return M._cut_cells(s, n - 3) .. "..."
end

-- The first of forms that fits `room` cells (the message area's when not
-- given): each form whole, the reason cut when `left` cells remain for it,
-- the form without it; when none fits, the last form cut between characters,
-- with "..." at its end. Widths are nvim_strwidth's, so a wide alias or path
-- counts two cells a character, and the cuts are made by cells.
function M._fit_forms(forms, room)
  room = room or echo_room()
  local width = vim.api.nvim_strwidth
  for _, f in ipairs(forms) do
    if type(f) == "table" then
      local head, why, tail = f[1], f[2], f[3]
      local has = type(why) == "string" and why ~= ""
      local whole = has and (head .. " (" .. why .. ")" .. tail) or (head .. tail)
      if width(whole) <= room then return whole end
      if has then
        local left = room - width(head .. " ()" .. tail)
        if left >= M._REASON_MIN then
          return head .. " (" .. M._cut_cells(why, left - 3) .. "...)" .. tail
        end
        if width(head .. tail) <= room then return head .. tail end
      end
    elseif width(f) <= room then
      return f
    end
  end
  local last = forms[#forms]
  if type(last) == "table" then last = last[1] .. last[3] end
  return M._cut_marked(last, room)
end

-- Every wording that `forms` allows for `room` cells, in the order M._fit_forms
-- tries them, as strings: a form with a reason ({ head, why, tail }) gives
-- head (why) tail, the reason cut with "..." to what is left when that is at
-- least M._REASON_MIN cells, and head tail. For a caller that picks the first
-- that fits itself (M._notice) and cuts the last when none does.
function M._form_strings(forms, room)
  local width = vim.api.nvim_strwidth
  local out = {}
  for _, f in ipairs(forms) do
    if type(f) == "table" then
      local head, why, tail = f[1], f[2], f[3]
      if type(why) == "string" and why ~= "" then
        out[#out + 1] = head .. " (" .. why .. ")" .. tail
        local left = room - width(head .. " ()" .. tail)
        if left >= M._REASON_MIN then
          out[#out + 1] = head .. " (" .. M._cut_cells(why, left - 3) .. "...)" .. tail
        end
      end
      out[#out + 1] = head .. tail
    else
      out[#out + 1] = f
    end
  end
  return out
end

-- The forms of a whole line, by its text: a line is built once, with its forms
-- (`forms` given registers them, nothing given looks them up). The first
-- 512 texts are kept, the oldest one goes first. A line the table does not
-- know has no forms: M._fit_own gives it M._fit_line's answer.
local FORMS_CAP = 512
local forms_by, forms_ring, forms_first, forms_last = {}, {}, 1, 0
function M._forms_of(whole, forms)
  if forms == nil then return forms_by[whole] end
  if forms_by[whole] == nil then
    forms_last = forms_last + 1
    forms_ring[forms_last] = whole
    while forms_last - forms_first + 1 > FORMS_CAP do
      forms_by[forms_ring[forms_first]] = nil
      forms_ring[forms_first] = nil
      forms_first = forms_first + 1
    end
  end
  forms_by[whole] = forms
  return forms
end

-- The winbar takes its forms from here, and fits them to each window it is
-- shown in (lua/jupynvim/notebook/notice.lua).
Notice.forms_of = function(whole) return M._forms_of(whole) end
Notice.fit = function(forms, room) return M._fit_forms(forms, room) end

-- `whole`, with the forms of family `key` registered for it.
local function with_forms(key, whole, a, w, p)
  M._forms_of(whole, M._own_forms[key](a, w, p, whole))
  return whole
end

local function respawn_failed_text(alias, why)
  if alias == nil or alias == "local" then
    return with_forms("respawn_failed", text("respawn_failed", why), alias, why)
  end
  if slurm_alias(alias) then
    return with_forms("respawn_failed_slurm", text("respawn_failed_slurm", alias, why, alias, alias), alias, why)
  end
  return with_forms("respawn_failed_remote", text("respawn_failed_remote", alias, why, alias), alias, why)
end

local function restore_failed_text(why)
  return with_forms("restore_failed", text("restore_failed", why), nil, why)
end

-- The winbar line of a notebook whose backend exited and is restarting.
local function restarting_text(reason)
  return with_forms("restarting", text("restarting", reason), nil, reason)
end

-- The warning of an exit of a backend that had answered, with no notebook on it.
local function no_notebook_exit_text(alias, reason)
  return with_forms("no_notebook_exit", text("no_notebook_exit", alias, reason), alias, reason)
end

-- What the calls of no notebook that a remote backend's exit leaves fail with.
local function exit_call_text(alias, reason)
  return with_forms("exit_call_remote", text("exit_call_remote", alias, reason, alias), alias, reason)
end

-- A restart whose kernel did not start. The line is only a notice, and the
-- start was quiet: the whole line goes to the log here.
local function kernel_failed_text(why)
  local line = with_forms("kernel_failed", text("kernel_failed", why), nil, why)
  Log.warn(line)
  return line
end

-- The restart's kernel start got no answer in `secs` seconds. A notice only
-- (the start was quiet), so the whole line goes to the log here.
local function kernel_timeout_text(secs)
  local line = with_forms("kernel_timeout", text("kernel_timeout", secs), nil, secs)
  Log.warn(line)
  return line
end

-- What a notebook's calls fail with while its backend does not answer.
local function blocked_call_stalled_text()
  return with_forms("blocked_call_stalled", text("blocked_call_stalled"))
end

-- A remote backend that did not start, with no notebook bound to it.
local function start_failed_text(alias, why)
  if slurm_alias(alias) then
    return with_forms("start_failed_slurm", text("start_failed_slurm", alias, why, alias, alias), alias, why)
  end
  return with_forms("start_failed_remote", text("start_failed_remote", alias, why, alias), alias, why)
end

-- The line a disconnected notebook shows and fails its calls with, and the one
-- a write refused after a failed :e! says; each is built where it is used.
function M._disconnected_text(alias)
  return with_forms("disconnected", text("disconnected", alias, alias), alias)
end
function M._unread_file_text()
  return with_forms("unread_file", text("unread_file"))
end

-- The usage line of :JupynvimUseJob for `word`, with its forms.
function M._use_job_usage_text(word)
  return with_forms("use_job_usage", text("use_job_usage", word), nil, word)
end

-- The line that names where the recovery copy of a remote notebook is.
-- `left` is the list of image places the copy left out (Ipynb.encode with no
-- tree keeps only the stand-ins that carry their member): the line then says
-- how many and that they stay in the remote file, `path`.
local function remote_copy_text(alias, copy, left, path)
  local p = vim.fn.fnamemodify(copy, ":~")
  local key, whole
  if slurm_alias(alias) then
    key, whole = "remote_copy_slurm", text("remote_copy_slurm", alias, copy, alias, alias, alias)
  else
    key, whole = "remote_copy", text("remote_copy", alias, copy, alias, alias)
  end
  local n = type(left) == "table" and #left or 0
  if n == 0 then return with_forms(key, whole, alias, nil, p) end
  whole = whole .. text("remote_copy_left", images_of(n), n == 1 and "is" or "are", n == 1 and "stays" or "stay",
    alias, tostring(path))
  M._forms_of(whole, M._own_forms[key](alias, nil, p, whole, n))
  return whole
end

-- The file a notebook's lines name: the path with the home directory as ~,
-- or <alias>:<path> for a notebook of a remote backend.
local function file_of(nb)
  if nb.alias and nb.alias ~= "local" then return nb.alias .. ":" .. tostring(nb.path) end
  return vim.fn.fnamemodify(tostring(nb.path), ":~")
end

-- The line of the `n` images of nb a restore could not read back (D65c).
function M._stand_ins_lost_text(nb, n)
  return with_forms("stand_ins_lost", text("stand_ins_lost", images_of(n), file_of(nb), n == 1 and "it" or "them"),
    n, file_of(nb))
end

-- The line of the `n` images of nb a save from the editor's copy left out (D65b).
function M._stand_ins_left_out_text(nb, n)
  return with_forms("stand_ins_left_out", text("stand_ins_left_out", images_of(n), file_of(nb),
    n == 1 and "was" or "were", n == 1 and "is" or "are"), n, file_of(nb))
end

local function now_ms() return vim.uv.hrtime() / 1e6 end

-- Records a crash of this alias and returns how many fall inside the window
-- (this one included). Entries older than the window are dropped.
local function crash_count(alias)
  local t = now_ms()
  local keep = {}
  for _, ms in ipairs(M._crash_log[alias] or {}) do
    if t - ms <= M._crash_window_ms then keep[#keep + 1] = ms end
  end
  keep[#keep + 1] = t
  M._crash_log[alias] = keep
  return #keep
end

-- The guard line's pointer to the backend's log: "; log: <path>", or "" when
-- the backend did not say where it is. The local path shows the home directory
-- as ~. A remote path is the remote machine's, so it only gets the alias.
function M._guard_where(alias, log)
  if type(log) ~= "string" or log == "" then return "" end
  if alias == "local" then return "; log: " .. vim.fn.fnamemodify(log, ":~") end
  return "; log: " .. alias .. ":" .. log
end

-- The most of a line of the editor's own that the message area shows with no
-- hit-enter prompt: the whole line, else what it says before its first
-- semicolon (the state) with :JupynvimRecover when the line names that command,
-- else the state alone, else its start with "..." (M._cut_marked). `room` is
-- for tests; it defaults to the message area's.
function M._fit_line(msg, room)
  room = room or echo_room()
  local width = vim.api.nvim_strwidth
  if width(msg) <= room then return msg end
  local state = msg:match("^(.-);")
  if state then
    local short = state .. "; :JupynvimRecover"
    if msg:find(":JupynvimRecover", 1, true) and width(short) <= room then return short end
    if width(state) <= room then return state end
  end
  return M._cut_marked(msg, room)
end

-- A line of the editor's own fitted to `room` cells (the message area's when
-- not given): its forms when it has them (the lines that name a way back), else
-- M._fit_line's answer.
function M._fit_own(msg, room)
  local forms = M._forms_of(msg)
  if forms then return M._fit_forms(forms, room) end
  return M._fit_line(msg, room)
end

-- Whether vim.notify shows a line in Neovim's own message area, which a
-- fitted line is made for. Neovim's own function comes from its editor file
-- (the source is "@vim/_editor.lua" on Neovim 0.11 and "vim/_core/editor" on
-- 0.12) and calls no other Lua function. A function that holds Neovim's own
-- in an upvalue passes lines on to it: the filter a config puts around
-- vim.notify (local notify = vim.notify; vim.notify = function(msg, ...) ...
-- notify(msg, ...) end), or vim.schedule_wrap(vim.notify). Those are followed
-- through their upvalues, a few levels deep. A notifier plugin (snacks,
-- nvim-notify, noice, or a function that hands lines to one) shows a line in a
-- window that wraps and raises no prompt: it gets the whole line. The answer
-- is kept for the function it was asked about.
local NOTIFY_DEPTH = 4
local function editor_file(src)
  return type(src) == "string" and (src:find("^@?vim/_editor%.lua$") ~= nil or src:find("^@?vim/_core/editor$") ~= nil)
end
-- The functions `f` holds are looked at level by level, each one once however
-- many of the others hold it, so the cost is one look per function.
local function shows_in_neovim(f)
  local seen, level = { [f] = true }, { f }
  for depth = 0, NOTIFY_DEPTH do
    local held = {}
    for _, g in ipairs(level) do
      local calls = false
      for i = 1, 255 do
        local name, v = debug.getupvalue(g, i)
        if name == nil then break end
        if type(v) == "function" then
          calls = true
          if not seen[v] then
            seen[v] = true
            held[#held + 1] = v
          end
        elseif type(v) == "table" then
          local mt = getmetatable(v)
          if type(mt) == "table" and mt.__call ~= nil then calls = true end
        end
      end
      if not calls and editor_file(debug.getinfo(g, "S").source) then return true end
    end
    level = held
  end
  return false
end
local notify_seen, notify_own
function M._own_notify()
  local f = vim.notify
  if f ~= notify_seen then
    notify_own = type(f) == "function" and shows_in_neovim(f)
    notify_seen = f
  end
  return notify_own
end

-- Shows a line of the editor's own through vim.notify: fitted to the message
-- area when vim.notify is Neovim's own (M._own_notify), else whole. A function
-- the walk cannot see through may still pass the line on to Neovim's message
-- area at once (a filter that reaches Neovim's notify through a global or a
-- table field): for the call, vim.api.nvim_echo, which Neovim's own notify
-- shows its line with, is wrapped, and a message that is this line alone is
-- fitted there.
local function show_own(msg, level)
  if M._own_notify() then
    local line = M._fit_own(msg)
    vim.notify(line, level)
    return
  end
  local api = vim.api
  local echo = api.nvim_echo
  local function fitted(chunks, history, opts)
    local c = type(chunks) == "table" and #chunks == 1 and chunks[1]
    if type(c) == "table" and c[1] == msg then
      chunks = { { M._fit_own(msg), c[2] } }
    end
    return echo(chunks, history, opts)
  end
  api.nvim_echo = fitted
  local ok, err = pcall(vim.notify, msg, level)
  if api.nvim_echo == fitted then api.nvim_echo = echo end
  if not ok then error(err, 0) end
end

-- The line of an exit that strands no notebook: a backend that did not start
-- (its start failure) or one that had answered, with nothing open on it. It
-- is held above the message row like a connect or deploy notice, the first of
-- its forms that fits the message line with the whole line in :messages and
-- the Lua log (M._notice; `logged` says the log has the line already). A form with a reason ({ head, why, tail }) is
-- tried whole, then with the reason cut to the room, then without it
-- (M._form_strings), so a long reason still shows where it fits. While a
-- notebook or a jupynvim:// file is written the line is said as it is built
-- (M._say_own), kept for the end of the write.
--
-- `failure` is set for the line every call on the backend fails with (a start
-- that failed). Inside a write that line is why the write failed (the write's
-- own call fails with it, and M._call_failed does not say it again), so it is
-- an ERROR, as every failed write's line is: a literal :silent hides a WARN
-- and keeps it out of :messages, never an ERROR.
local function say_exit(alias, line, logged, failure)
  local L = vim.log.levels
  local level = (failure and M._write_depth > 0) and L.ERROR or L.WARN
  -- At 'cmdheight' 0 there is no message row for a write to say a line on: a
  -- plain line said inside it stands under Neovim's hit-enter prompt, which the
  -- failed write's interrupt puts there ("Interrupt: Press ENTER..."), so the
  -- held row, which nothing wipes, has it as it has every other notice.
  if M._write_depth > 0 and vim.o.cmdheight ~= 0 then
    return M._say_own(line, level)
  end
  if level == L.ERROR then M._write_error_said(line) end
  local short = M._form_strings(M._forms_of(line) or { line }, vim.v.echospace)
  M._notice(level, line, M._notice_forms(alias, short[1], short), not logged and line or nil)
end

-- ---------- what one write kept, as one line ----------

-- Neovim puts a second error of one turn of the loop under the first and
-- waits for Enter, so the lines a write kept (M._say_own) are shown as one
-- message. One line is its own fit. Several copies are the line of
-- M._own_forms.remote_copies. Any other mix is its first line with how
-- many more are in the log, in the widest form of that line that fits whole
-- with it (a way back is never cut to make room for the count); a first line
-- with no forms is cut to the room the count leaves, while that is at least
-- M._LEAD_MIN cells; else the line says how many there are and where. Every
-- whole line is in the log.
M._LEAD_MIN = 40
function M._said_forms(msgs, room)
  local width = vim.api.nvim_strwidth
  local copies = {}
  for _, m in ipairs(msgs) do
    local f = M._forms_of(m)
    if not (f and f.copy) then
      copies = nil
      break
    end
    copies[#copies + 1] = f.copy
  end
  if copies then return M._own_forms.remote_copies(copies) end
  local more = #msgs - 1
  local counts = { " (+" .. more .. " more in lua.log)", " (+" .. more .. " in lua.log)" }
  local lead = msgs[1]
  local own = M._forms_of(lead)
  local forms = {}
  for _, f in ipairs(own or { lead }) do
    for _, count in ipairs(counts) do
      if type(f) == "table" then
        forms[#forms + 1] = { f[1], f[2], f[3] .. count }
      else
        forms[#forms + 1] = f .. count
      end
    end
  end
  if not own then
    local left = room - width(counts[1])
    if left >= M._LEAD_MIN then forms[#forms + 1] = M._fit_line(lead, left) .. counts[1] end
  end
  forms[#forms + 1] = "jupynvim: " .. #msgs .. " errors in this write; the lines are in lua.log"
  forms[#forms + 1] = "jupynvim: " .. #msgs .. " write errors; see lua.log"
  return forms
end

-- The one line for `msgs` (whole lines, each once, in the order said), fitted
-- to `room` cells (the message area's when not given).
function M._fit_said(msgs, room)
  if #msgs == 1 then return M._fit_own(msgs[1], room) end
  room = room or echo_room()
  return M._fit_forms(M._said_forms(msgs, room), room)
end

-- Whether Neovim draws a line of its own over the last row, where a message
-- is said: the test Neovim's showmode() makes. A line said there in Insert,
-- Replace, Visual, Select or Terminal mode (or a Normal mode command run from
-- one of them with CTRL-O) stands about a second for an error, and not at all
-- for a warning, before the mode line ("-- INSERT --") is drawn over it.
function M._mode_line_covers()
  if vim.o.cmdheight ~= 1 then return false end   -- 0: no mode line; 2 and more: a message has its own row above it
  for _, ui in ipairs(vim.api.nvim_list_uis()) do
    if ui.ext_messages then return false end       -- that UI draws messages and the mode itself
  end
  if vim.fn.reg_recording() ~= "" then return true end   -- "recording @q" is drawn there in every mode
  if not vim.o.showmode then return false end
  local m = vim.fn.mode(1)
  local c = m:sub(1, 1)
  return c == "i" or c == "R" or c == "v" or c == "V" or c == "\22" or c == "s" or c == "S" or c == "\19"
    or c == "t" or m:sub(1, 2) == "ni" or m == "ntT"
end

-- Shows the lines one write kept (one, or several): Neovim's own notify gets
-- the one fitted line, with a newline at its end when `hold` is set (the line
-- of a key-driven write where the mode line covers the last row): Neovim
-- scrolls a message that ends in a newline and holds it under "Press ENTER or
-- type command to continue", as it holds a plain file's failed write, and
-- after the key the mode is the one before. A notifier of another kind gets
-- each whole line (it shows each in a window of its own). Those of them that
-- reach vim.api.nvim_echo meanwhile (a filter that passes lines on to
-- Neovim's notify through a global) are held back there, and shown as one
-- fitted line once the notifier has them all, echoed the way they came.
local function show_joined(msgs, level, hold)
  if M._own_notify() then
    local line = M._fit_said(msgs)
    vim.notify(hold and line .. "\n" or line, level)
    return
  end
  local api = vim.api
  local echo = api.nvim_echo
  local kept, reached, how = {}, {}, nil
  for _, m in ipairs(msgs) do kept[m] = true end
  local function held(chunks, history, opts)
    local c = type(chunks) == "table" and #chunks == 1 and chunks[1]
    local line = type(c) == "table" and c[1]
    if kept[line] ~= nil then
      if kept[line] then
        kept[line] = false
        reached[#reached + 1] = line
        how = { c[2], history, opts }
      end
      return
    end
    return echo(chunks, history, opts)
  end
  api.nvim_echo = held
  local failed
  for _, m in ipairs(msgs) do
    local ok, err = pcall(vim.notify, m, level)
    if not ok and not failed then failed = { err } end
  end
  if api.nvim_echo == held then api.nvim_echo = echo end
  if how then echo({ { M._fit_said(reached), how[1] } }, how[2], how[3]) end
  if failed then error(failed[1], 0) end
end

-- Says a line of the editor's own: the whole line goes to the log, and it is
-- shown as show_own says. `level` defaults to WARN.
--
-- Inside the write of a notebook an error comes with Neovim's header, "Error
-- in BufWriteCmd Autocommands", above it and waits for Enter. An error said
-- while a write runs is kept, and shown once no write runs: the end of the
-- outermost write puts the showing on the loop's next turn, and a turn that
-- comes while another write waits (the next buffer of :wa waits for its save)
-- leaves the lines to that write's end. What was kept is shown as one message
-- (show_joined), at the highest level kept: a line said more than once counts
-- once.
--
-- What a write a typed line or key drives says at WARN or above stays
-- readable until a key is pressed. Where Neovim draws a line of its own over
-- the last row (M._mode_line_covers), such a write (M._write_holds, set by
-- M._bufwrite) keeps a WARN for its end as it keeps an ERROR, and marks what
-- it kept (`wait`); the line is then said with a newline at its end when the
-- mode line still covers the row as it is said, so Neovim holds it under its
-- prompt. Nowhere else does a prompt come.
M._said_in_write = {}
local function show_said()
  if M._write_depth > 0 then return end
  local said = M._said_in_write
  if #said == 0 then return end
  M._said_in_write = {}
  local msgs, seen = {}, {}
  local level = said[1].level
  for _, l in ipairs(said) do
    level = math.max(level, l.level)
    if not seen[l.msg] then
      seen[l.msg] = true
      msgs[#msgs + 1] = l.msg
    end
  end
  show_joined(msgs, level, said.wait and M._mode_line_covers())
end
M._show_said = show_said
function M._write_enter()
  if M._write_depth == 0 then M._write_errors = {} end
  M._write_depth = M._write_depth + 1
end
-- A line held at ERROR at once (M._notice) during the write that runs, the
-- line its own call may fail with: M._call_failed does not say it again.
function M._write_error_said(line)
  if M._write_depth > 0 then M._write_errors[line] = true end
end
-- Whether `msg` was said at ERROR during the write that runs: kept for its end
-- (M._said_in_write) or held at once (M._write_error_said).
function M._said_error_in_write(msg)
  if M._write_depth == 0 then return false end
  if M._write_errors[msg] then return true end
  for _, l in ipairs(M._said_in_write) do
    if l.msg == msg and l.level >= vim.log.levels.ERROR then return true end
  end
  return false
end
function M._write_leave()
  M._write_depth = M._write_depth - 1
  if M._write_depth == 0 and #M._said_in_write > 0 then vim.schedule(show_said) end
end
-- Says a line of the write of a notebook or of a jupynvim:// file (a save that
-- failed, a write that is refused, a remote file that could not be written).
-- An ERROR said while a write runs is shown after the write (M._say_own keeps
-- it: inside the autocommand it comes with Neovim's header and waits for
-- Enter); any other line is said now. A WARN said through M._say_own during a
-- write that holds (M._write_holds) is kept as well (show_said).
function M._notify_write(msg, level)
  level = level or vim.log.levels.ERROR
  if level >= vim.log.levels.ERROR and M._write_depth > 0 then
    return M._say_own(msg, level)
  end
  vim.notify(msg, level)
end
function M._say_own(msg, level)
  level = level or vim.log.levels.WARN
  if level >= vim.log.levels.ERROR then Log.error(msg)
  elseif level >= vim.log.levels.WARN then Log.warn(msg)
  else Log.info(msg) end
  -- an ERROR during a write, and a WARN during a write that holds (show_said)
  if M._write_depth > 0
      and (level >= vim.log.levels.ERROR or (level >= vim.log.levels.WARN and M._write_holds)) then
    M._said_in_write[#M._said_in_write + 1] = { msg = msg, level = level }
  else
    show_own(msg, level)
  end
end

-- The cells a window needs to show the guard line's log path whole on its
-- winbar: the blanks before the line (Notice.INDENT), the line up to the end of
-- the path, and one more, since a line cut at the window's width ends with the
-- cut marker in the last column.
local function guard_path_cells(limit, secs, where)
  local head = M._notice_text.guard:match("^(.-)%%s") or ""
  return Notice.INDENT + vim.api.nvim_strwidth(head:format(limit, secs) .. where) + 1
end

-- The widths of the windows of the current tab page that show one of nbs. A
-- notebook seen only in another tab page counts as no window: its winbar is
-- not on the screen the user is looking at.
local function nb_widths(nbs)
  local bufs = {}
  for _, nb in ipairs(nbs) do bufs[nb.buf] = true end
  local t = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if bufs[vim.api.nvim_win_get_buf(win)] then
      t[#t + 1] = vim.api.nvim_win_get_width(win)
    end
  end
  return t
end

-- The line to notify when the guard stops the restarts. `full` names the log,
-- `short` does not. The full line is notified when the message area has room
-- for it, so `:messages` hold the path. The short line, which names
-- :JupynvimRecover without a prompt, only when it fits and the winbars carry
-- the path: at least one window shows a blocked notebook (`widths`) and each
-- of them is at least `need` cells wide. Otherwise the full line: a hit-enter
-- prompt then shows the path, and `:messages` hold it. Cells are counted
-- without a window (strdisplaywidth would add the current window's
-- showbreak). `room` is for tests; it defaults to the message area's.
function M._guard_notify_text(full, short, need, widths, room)
  room = room or echo_room()
  if vim.api.nvim_strwidth(full) <= room then return full end
  if #widths == 0 or vim.api.nvim_strwidth(short) > room then return full end
  for _, w in ipairs(widths) do
    if w < need then return full end
  end
  return short
end

-- A backend for this alias: the local one, or the remote one its profile names.
-- `on_registered` runs with a client this call starts, as soon as it is
-- registered (see spawn_client in connect.lua).
local function spawn_for(alias, on_registered)
  if alias == "local" then
    -- The alias's own client, never another backend and never a blocked stub:
    -- a local notebook restored on a remote backend would have its :w written
    -- to that machine. M.client is the local backend alone (a stub counts as
    -- one: its job is true), so _ensure_client would hand a blocked stub back
    -- where this starts a backend; the client started here is handed to
    -- on_registered the moment it is registered.
    local cur = M.clients["local"]
    if cur and cur.job and not cur.blocked then return cur end
    return M._spawn_local(on_registered)
  end
  return M.client_for(alias, on_registered)
end

-- Holds the calls of the sessions of nbs on the backend that replaces the one
-- they lost (Client:hold). Run the moment the client is registered, since a
-- timer-driven call made while its TTY attach waits (the deferred kernel start
-- 50 ms after an open) resolves the client afresh and must find the hold.
-- Returns the hook for spawn_for and a function that holds on a client the hook
-- did not see (one that was running already).
local function holder(nbs)
  local held_on
  local function hold_on(cl)
    held_on = cl
    for _, nb in ipairs(nbs) do cl:hold(nb.session_id, nb.had_kernel) end
  end
  local function ensure(cl)
    if held_on ~= cl then hold_on(cl) end
  end
  return hold_on, ensure
end

-- ---------- what becomes of the calls in flight ----------

-- The disposition of each call still pending when a backend exits (the
-- table rpc.lua reads): true re-sends the call to the new backend, a string
-- fails it with that text, and a call that is not listed is failed by rpc.lua
-- with its default message. `sids` is the set of session ids being restored.
-- A call of such a session is re-sent, except the ones that touch the kernel:
-- an execute may already have reached the old kernel, and sending it again
-- could run a cell twice. Those fail with the kernel_lost line, a stop with
-- the kernel_stopped one: the kernel was stopped on purpose, so the line must
-- not say it is restarting. A call with no session id is not recovery's.
function M._dispositions(pending, sids, reason)
  local disp = {}
  local lost = text("kernel_lost", reason)
  local stopped = text("kernel_stopped", reason)
  for id, rec in pairs(pending or {}) do
    local p = rec.params
    local sid = type(p) == "table" and p.session_id or nil
    if sid ~= nil and sids[sid] then
      if rec.method == "stop_kernel" then
        disp[id] = stopped
      else
        disp[id] = RPC.NO_REPLAY[rec.method] and lost or true
      end
    end
  end
  return disp
end

-- Every pending call fails with msg.
local function fail_all(pending, msg)
  local disp = {}
  for id in pairs(pending or {}) do disp[id] = msg end
  return disp
end

-- Every pending call that carries the session id of one of nbs fails with msg.
local function disposition_for(nbs, pending, msg)
  local sids = {}
  for _, nb in ipairs(nbs) do sids[nb.session_id] = true end
  local disp = {}
  for id, rec in pairs(pending or {}) do
    local p = rec.params
    local sid = type(p) == "table" and p.session_id or nil
    if sid ~= nil and sids[sid] then disp[id] = msg end
  end
  return disp
end

-- ---------- detach, block, restore ----------

-- The notebook has lost its session: remember the kernel it had, release its
-- runs, and say so. The release is main's (M._release_pending): the running
-- cell is finished as failed with its stopwatch stopped, the queued and
-- pending ones are released, and the notebook is redrawn when a cell changed.
-- The exit handler already released the notebooks whose runs went through the
-- dead client; this covers every notebook bound to it, whichever client object
-- its runs went through (a run made in the turn of the crash records the
-- backend that was dying, then runs on the new one).
local function detach(nb, alias, reason, crashed)
  nb._recover_gen = (nb._recover_gen or 0) + 1
  -- first, then the flags: a start still in flight counts as a kernel
  nb.had_kernel = nb.had_kernel or nb.kernel_started == true or nb.kernel_starting == true
  nb.kernel_started = false
  nb.kernel_starting = nil
  nb.detached = { alias = alias, reason = reason, crashed = crashed }
  -- Every widget model of the dead kernel turns dead at once, so a click says
  -- "not connected" instead of waiting in a hold for a kernel that never knew
  -- the comm.
  W.load(nb.session_id, W.export(nb.session_id))
  -- Whatever the release does (it redraws), the recovery goes on: a notebook
  -- left undetached would never be restored.
  local rok, rerr = pcall(M._release_pending, nb)
  if not rok then Log.warn("releasing the runs of a detached notebook: " .. tostring(rerr)) end
  Notice.set(nb, "restarting", crashed and restarting_text(reason) or text("restarting_stop"))
end

-- One notebook is blocked: nothing restarts it by itself. `call_msg` is what
-- its calls fail with (the hint to :JupynvimRecover when not given).
local function block_nb(nb, msg, call_msg)
  local d = nb.detached
  if d then
    d.blocked = true
    d.message = call_msg or blocked_call_text(d.alias)
  end
  nb._recover_client = nil
  Notice.set(nb, "blocked", msg)
end

-- Every notebook in nbs is blocked with msg, with no stub and no change to the
-- clients (a restore that was refused, a disconnect). One notify when asked:
-- `notify` is true for msg itself, or the text to notify instead. The winbar
-- is drawn first: a message longer than the screen line raises a hit-enter
-- prompt, and until it is answered the screen stays as it was last drawn, so
-- the first row would still show the notice from before. Not while an earlier
-- message waits for Enter: a redraw then wipes it before it was read, and the
-- prompt already on the screen carries the new message. `call_msg` goes to
-- block_nb. The line is said fitted to the message area (M._say_own), whole
-- to the log; `raw` says it as it is (the guard line, which M._guard_notify_text
-- has fitted to what its path and the winbars allow).
local function block_each(nbs, msg, notify, call_msg, raw)
  for _, nb in ipairs(nbs) do block_nb(nb, msg, call_msg) end
  if notify then
    if vim.fn.state("s") == "" then pcall(vim.cmd.redraw) end
    local line = notify == true and msg or notify
    if raw then vim.notify(line, vim.log.levels.WARN) else M._say_own(line, vim.log.levels.WARN) end
  end
end

-- The alias is blocked: a stub client stands in for its backend, so nothing
-- starts one by itself and every call fails fast with one line. The dead
-- client forwards to the stub (`dead` may be nil). A stub that stood in before
-- can be given as `reuse`. M.client is the local backend only: the stub stands
-- in there for the local alias alone, and a remote alias never changes it.
local function block_alias(alias, dead, nbs, msg, notify, reuse, raw)
  local stub = reuse or RPC.stub(blocked_call_text(alias))
  M.clients[alias] = stub
  if alias == "local" then M.client = stub end
  if dead and dead ~= stub then dead:set_successor(stub) end
  M._blocked[alias] = true
  block_each(nbs, msg, notify, nil, raw)
end

-- After a restore (D65c): every image member the editor never fetched (a
-- stand-in, Image.is_lazy) is replaced by a copy whose jnv_ref is the place
-- it sits at now, which is where the restored session holds its member
-- (restore_session put it there from the file), so a fetch asks the new
-- session for it. A copy, not the table changed in place: an entry that a
-- fetch to the dead backend failed takes a new stand-in as a new request, and
-- the render after the restore arms it again. Each place in `unresolved` (the
-- answer's list of { cell_id, index, mime }: no copy of the member was found)
-- loses its member here too, as the session did, and its image is released as
-- a cleared output's is; the cell's output rows are written again. Returns
-- how many members were lost.
function M._repoint_stand_ins(nb, unresolved)
  local Image = require("jupynvim.notebook.image")
  local gone = {}
  for _, u in ipairs(type(unresolved) == "table" and unresolved or {}) do
    if type(u) == "table" and u.cell_id ~= nil and tonumber(u.index) and type(u.mime) == "string" then
      gone[tostring(u.cell_id) .. "\0" .. tonumber(u.index) .. "\0" .. u.mime] = true
    end
  end
  local lost = 0
  for _, c in ipairs(nb.cells) do
    local dropped = false
    for j, o in ipairs(type(c.outputs) == "table" and c.outputs or {}) do
      local data = type(o) == "table" and o.data
      if type(data) == "table" then
        local mimes = {}
        for mime, v in pairs(data) do
          if Image.is_lazy(v) then mimes[#mimes + 1] = mime end
        end
        for _, mime in ipairs(mimes) do
          if gone[tostring(c.id) .. "\0" .. j .. "\0" .. mime] then
            data[mime] = nil
            lost = lost + 1
            dropped = true
            local key = Image.output_key(Image.output_owner(nb.buf, c.id), j)
            Image.clear_for_cell(key)
            Image._forget_output_key(key)
            if nb.image_ids then nb.image_ids[key] = nil end
            if nb.image_hooks then nb.image_hooks[key] = nil end
          else
            local copy = {}
            for k, x in pairs(data[mime]) do copy[k] = x end
            copy.jnv_ref = { cell_id = c.id, index = j, mime = mime }
            data[mime] = copy
          end
        end
      end
    end
    if dropped and vim.api.nvim_buf_is_valid(nb.buf) then M._queue_output_sync(nb.buf, nb, c.id) end
  end
  return lost
end

-- Sends the editor's copy of the notebook to the backend `cl` and makes the
-- notebook live again when it answers. The calls of the old session are
-- already held on cl (Client:hold).
local function restore(nb, cl)
  local gen = nb._recover_gen
  nb._recover_client = cl
  nb._renamed = nil
  pcall(M._sync_model, nb)
  local model = nb:to_model()
  -- numbers the editor's msgpack encoder would write as other numbers
  model.int_patches = Ipynb.int_patches(model)
  local sent = {}
  for i, c in ipairs(model.cells) do sent[i] = c.id end
  local t0 = vim.uv.hrtime()
  cl:call("restore_session", model, function(err, res)
    -- A newer exit (or a newer recover) owns this notebook now, or it was
    -- closed: a session this restore made is not wanted. A closed notebook
    -- has no session to wait for, so the calls held for it fail (a newer
    -- exit keeps them: its restore will answer them).
    local closed = Notebook.get(nb.buf) ~= nb
    if closed or nb._recover_gen ~= gen then
      if closed then cl:restore_failed(nb.session_id, text("notebook_closed")) end
      if not err and type(res) == "table" and res.session_id then
        cl:call("close", { session_id = res.session_id }, function() end)
        cl:kernel_ready(res.session_id)
      end
      return
    end
    if err or type(res) ~= "table" or not res.session_id then
      local msg = first_line(err or "no session in the reply")
      cl:restore_failed(nb.session_id, msg)
      block_each({ nb }, restore_failed_text(msg), true)
      return
    end
    -- The backend may give some cells new ids (a duplicate or a placeholder).
    -- The cell is the one at the same position when it still has the id that
    -- was sent (or the one a save from the editor's copy gave it meanwhile),
    -- else the one with the id that was sent.
    for i, want in ipairs(sent) do
      local got = res.ids and res.ids[i]
      if got and got ~= want then
        local c = nb.cells[i]
        local renamed = nb._renamed and nb._renamed[i]
        if not (c and (c.id == want or (renamed ~= nil and c.id == renamed))) then
          c = nb:get_cell(want)
        end
        if c then
          local was = c.id
          c.id = got
          if nb.cell_state[was] then
            nb.cell_state[got], nb.cell_state[was] = nb.cell_state[was], nil
          end
        end
      end
    end
    nb._renamed = nil
    -- the stand-ins now name their places in the restored session, and the
    -- members it could not read back are gone here too (said once)
    local lost = M._repoint_stand_ins(nb, res.unresolved)
    if lost > 0 then M._say_own(M._stand_ins_lost_text(nb, lost), vim.log.levels.WARN) end
    local crashed = nb.detached and nb.detached.crashed
    local old = nb.session_id
    -- the widget models follow the notebook to its new session (W.load fills
    -- the list it is given, so anything sent later is exported again)
    W.load(res.session_id, W.export(old))
    W.drop(old)
    nb.session_id = res.session_id
    nb.client = cl
    nb._recover_client = nil
    nb.detached = nil
    M._last_restore_ms = (vim.uv.hrtime() - t0) / 1e6
    cl:restored(old, res.session_id)
    Log.info(("restore_session %s: %d cells in %.1f ms"):format(
      tostring(nb.path), #model.cells, M._last_restore_ms))
    local sid = res.session_id
    if nb.had_kernel then
      Notice.set(nb, "kernel", crashed and text("kernel") or text("kernel_stop"))
      local kgen = nb._recover_gen
      -- The wait for this start is bounded (D52): a backend that never answers
      -- it would keep the user's runs queued and the notice on "restarting
      -- the kernel" for ever. `answered` and `timed_out` say which came first.
      local answered, timed_out = false, false
      local timer = vim.uv.new_timer()
      local function stop_timer()
        if timer and not timer:is_closing() then
          timer:stop()
          timer:close()
        end
      end
      if timer then
        local ms = math.max(1, math.floor(tonumber(M._kernel_wait_ms) or M.KERNEL_WAIT_MS))
        timer:start(ms, 0, vim.schedule_wrap(function()
          stop_timer()
          if answered or nb._recover_gen ~= kgen or Notebook.get(nb.buf) ~= nb then return end
          timed_out = true
          local kok, kerr = pcall(M._kernel_timed_out, nb, cl, sid, crashed)
          if not kok then Log.error("the kernel wait ran out and the notebook could not be blocked: " .. tostring(kerr)) end
        end))
      end
      M.start_kernel(nb.buf, nb._kernel_req and nb._kernel_req.name, {
        quiet = true,
        client = cl,
        -- past the hold: a start or a stop the user makes meanwhile waits
        -- for this one, with the session's other kernel calls
        now = true,
        on_done = function(kerr)
          answered = true
          stop_timer()
          -- detached again or closed meanwhile: that recovery owns the kernel.
          -- A start the bound gave up on that is answered late has started a
          -- kernel nobody waits for: it is stopped.
          if nb._recover_gen ~= kgen or Notebook.get(nb.buf) ~= nb then
            if timed_out and not cl.dead then
              pcall(cl._send, cl, "stop_kernel", { session_id = sid }, function() end)
            end
            return
          end
          -- a stop made during this start (it clears had_kernel) was held
          -- behind it and goes out now: the kernel stays stopped, or becomes
          -- the one a start held after that stop asks for
          local stopped = nb.had_kernel == nil
          cl:kernel_ready(sid)
          nb.had_kernel = nil
          if stopped then
            Notice.set(nb, "restored", crashed and text("restored") or text("restored_stop"))
          elseif kerr then
            Notice.set(nb, "restored", kernel_failed_text(first_line(kerr)))
          else
            Notice.set(nb, "restored",
              crashed and text("restored_kernel") or text("restored_stop_kernel"))
          end
        end,
      })
    else
      cl:kernel_ready(sid)
      Notice.set(nb, "restored", crashed and text("restored") or text("restored_stop"))
    end
    pcall(function()
      require("jupynvim.notebook.render").refresh(nb, vim.fn.bufwinid(nb.buf))
    end)
  end)
end

-- The restart's kernel start of a restored notebook got no answer in the bound
-- (D52). The notebook is blocked on that backend: it shows the kernel_timeout
-- notice, its held calls fail with blocked_call_stalled (as does every later
-- call on the session), its cells are released, and what the start answers
-- later finds the notebook given up on (restore's on_done stops that kernel).
-- It is detached with `stalled` set to the client, so that :JupynvimRecover
-- finds it and replaces that backend. The kernel it had stays asked for
-- (had_kernel), and the recovery starts it again.
function M._kernel_timed_out(nb, cl, sid, crashed)
  local secs = math.floor((tonumber(M._kernel_wait_ms) or M.KERNEL_WAIT_MS) / 1000)
  nb._recover_gen = (nb._recover_gen or 0) + 1
  nb.kernel_starting = nil
  nb.kernel_started = false
  nb.detached = { alias = nb.alias or "local", reason = "stalled", crashed = crashed, stalled = cl }
  local why = blocked_call_stalled_text()
  -- the held calls fail first (each answered on the next turn, with the line)
  cl:restore_failed(sid, why)
  local rok, rerr = pcall(M._release_pending, nb)
  if not rok then Log.warn("releasing the runs of a notebook whose kernel start got no answer: " .. tostring(rerr)) end
  block_nb(nb, kernel_timeout_text(secs), why)
end

-- ---------- the exit handler ----------

-- What the wrapper of the new session of `alias` (connect.lua) found about how
-- the one before ended, as rpc.lua reads it: `killed` (the old session's shell
-- is gone with no word from it: a signal ended it) or `oom` (the user slice's
-- kill count grew meanwhile), with its pid. `alive` (the old session has not
-- ended: the link dropped), `elsewhere` (the record is from another host) and
-- any other state say nothing. It renames only the last exit, when that is
-- this alias's lost session (the exit's `refine`), and only once: killed gives
-- SIGKILL, oom out of memory (SIGKILL). The new name goes to the log, to the
-- exit and to the notice of each notebook of the alias that still shows the
-- restart line of that exit. An exit that failed to start, or one that was
-- named some other way, is left as it was said.
function M._prev_exit(alias, _cl, state, _arg)
  local e = M._last_exit
  if type(e) ~= "table" or e.alias ~= alias or e.refine ~= true then return end
  e.refine = nil
  local name
  if state == "killed" then
    name = "SIGKILL"
  elseif state == "oom" then
    name = M._reason_oom
  else
    return
  end
  local was = text("restarting", e.reason)
  e.reason = name
  Log.warn(("jupynvim-core (%s) exited (%s)"):format(alias, name))
  -- only a notebook of the alias that still shows this exit's own line: a
  -- line that came after it (the guard's, a :JupynvimRecover's, the restored
  -- one) stays, and so does the same line of another alias's exit
  for _, nb in pairs(Notebook.all()) do
    local d = nb.detached
    if d and d.alias == alias and nb.notice and nb.notice.text == was then
      d.reason = name
      Notice.set(nb, "restarting", restarting_text(name))
    end
  end
end

-- The notebook lost its session with this client: the session lived there, or
-- a restore of it was on its way there.
function M._bound_to(nb, client)
  return nb.client == client or nb._recover_client == client
end

local backend_exited

-- Called from connect.lua when a backend process exits (in the main loop,
-- once per exit). `pending` is the table of calls still in flight; the return
-- value says what becomes of each (see M._dispositions). `bound` is the list
-- of notebooks bound to the dead client, which the exit's release of cells
-- gathered in its walk; only a caller without one walks them here, so an exit
-- walks the open notebooks once. backend_exited (below) decides; a call it
-- leaves undecided fails with rpc.lua's default line, which is shown whole as
-- a backend's error is. For a remote alias such a call (a remote file's write,
-- the explorer's) fails with the editor's own line instead, which names the
-- way back and is fitted where it is said (M._call_failed); the local backend
-- keeps rpc.lua's line.
--
-- `spoken` is the line a notice has already said for this exit (connect.lua:
-- the deploy's, for a backend that did not start, or the reason it left
-- unsaid), without its "jupynvim: ". The exit says nothing more of its own
-- then: a backend that did not start and has no notebook takes that line as
-- what its calls fail with, one that a restart could not start blocks its
-- notebooks with it, and a remote call left undecided fails with it.
function M._backend_exited(dead, alias, code, signal, pending, bound, spoken)
  local disp = backend_exited(dead, alias, code, signal, pending, bound, spoken)
  if alias == nil or alias == "local" then return disp end
  local line
  for id in pairs(pending or {}) do
    if type(disp) ~= "table" or disp[id] == nil then
      line = line or spoken or exit_call_text(alias, M._last_exit.reason)
      if type(disp) ~= "table" then disp = {} end
      disp[id] = line
    end
  end
  return disp
end

backend_exited = function(dead, alias, code, signal, pending, bound, spoken)
  local reason = M._exit_reason(dead, alias, code, signal)
  Log.warn(("jupynvim-core (%s) exited (%s)"):format(alias, reason))
  -- A lost session may still be named: the next session of the alias reads
  -- the record the lost one left and M._prev_exit says what ended it.
  M._last_exit = { alias = alias, code = code, signal = signal, reason = reason,
    refine = reason == M._reason_lost or nil }

  -- Neovim is quitting: nothing is restarted and nothing is said. Every call
  -- in flight is dropped, its callback never runs.
  if M._leaving or vim.v.exiting ~= vim.NIL then
    local all = {}
    for id in pairs(pending or {}) do all[id] = true end
    if type(dead.drop_held) == "function" then dead:drop_held() end
    return all
  end

  local nbs = bound
  if not nbs then
    nbs = {}
    for _, nb in pairs(Notebook.all()) do
      if M._bound_to(nb, dead) then nbs[#nbs + 1] = nb end
    end
  end
  table.sort(nbs, function(a, b) return a.buf < b.buf end)

  -- A backend that stopped answering and was replaced by :JupynvimRecover
  -- (M.recover stopped it): the notebooks it held are being restored on the
  -- new one, so nothing is detached, started or said here. Its calls still in
  -- flight fail with the line that says it did not answer.
  if dead.replaced_by_recover then
    Log.info(("jupynvim-core (%s) ended after :JupynvimRecover replaced it; %d notebook(s) already restored on the new backend")
      :format(alias, #nbs))
    return disposition_for(nbs, pending, blocked_call_stalled_text())
  end

  if #nbs == 0 then
    -- a respawn that died inside spawn_client: its caller reports it
    if M._respawning[alias] then return nil end
    if dead.stopping then return nil end
    -- A backend that exited with a code before it ever answered did not start
    -- (an open, the explorer or :JupynvimUseJob started it): the warning says
    -- why, and every call on it, in flight, held during its exit or made
    -- later, fails with that line. A remote one also names the way back,
    -- :JupynvimUseJob first for an alias in a Slurm job, whose restart through
    -- the same job would fail the same way. The local one keeps its line.
    if not dead.heard and (signal or 0) == 0 then
      local msg = spoken
      if not msg then
        local why = failed_why(dead, reason)
        if alias == nil or alias == "local" then
          msg = text("no_notebook_exit", alias or "local", why)
        else
          msg = start_failed_text(alias, why)
        end
      end
      dead.not_running_text = msg
      -- said once: the open that started it fails with this same line, which
      -- M._call_failed drops while the record stands (spawn_client clears it);
      -- inside a write it is the write's failure, an ERROR (say_exit)
      M._start_failure_said[alias or "local"] = msg
      if not spoken then say_exit(alias, msg, nil, true) end
      return fail_all(pending, msg)
    end
    -- the line the exit said is in the Lua log whole
    if not spoken then say_exit(alias, no_notebook_exit_text(alias, reason), true) end
    return nil
  end

  local crashed = not dead.stopping
  for _, nb in ipairs(nbs) do detach(nb, alias, reason, crashed) end

  -- :JupynvimDisconnect: the notebooks wait for a connection, and nothing is
  -- started (no stub either: the alias is simply not connected).
  if dead.detach_only then
    block_each(nbs, dead.detach_only, false, dead.detach_only)
    return disposition_for(nbs, pending, dead.detach_only)
  end

  -- A backend that exited with a code before it ever answered did not start:
  -- trying again would loop.
  if crashed and not dead.heard and (signal or 0) == 0 then
    block_alias(alias, dead, nbs, respawn_failed_text(alias, spoken or failed_why(dead, reason)), not spoken)
    return disposition_for(nbs, pending, blocked_call_text(alias))
  end
  if crashed and crash_count(alias) >= M._crash_limit then
    local where = M._guard_where(alias, type(dead.info) == "table" and dead.info.log or nil)
    local secs = math.floor(M._crash_window_ms / 1000)
    local full = text("guard", M._crash_limit, secs, where)
    local short = text("guard", M._crash_limit, secs, "")
    local need = guard_path_cells(M._crash_limit, secs, where)
    block_alias(alias, dead, nbs, full, M._guard_notify_text(full, short, need, nb_widths(nbs)), nil, true)
    return disposition_for(nbs, pending, blocked_call_text(alias))
  end

  -- Calls made on the dead client while the new one starts wait on it.
  dead.recovering = true
  M._respawning[alias] = true
  local hold_on, ensure_held = holder(nbs)
  local ok, new = pcall(spawn_for, alias, hold_on)
  M._respawning[alias] = nil
  if not ok then
    block_alias(alias, dead, nbs, respawn_failed_text(alias, first_line(new)), true)
    return disposition_for(nbs, pending, blocked_call_text(alias))
  end
  if new.dead then
    block_alias(alias, dead, nbs, respawn_failed_text(alias, failed_why(new, "exited at once")), true)
    return disposition_for(nbs, pending, blocked_call_text(alias))
  end

  -- spawn_for registered the new client (M.clients[alias], and M.client for the
  -- local alias) and held the calls of the old sessions on it; a stale
  -- reference to the dead remote client reaches it once set_successor runs below.
  ensure_held(new)
  local sids = {}
  for _, nb in ipairs(nbs) do sids[nb.session_id] = true end
  local disp = M._dispositions(pending, sids, reason)
  -- The calls go to the new backend in the order they were made, which the
  -- message ids give: walking the table with pairs is not that order, and two
  -- edits of one cell replayed the wrong way round leave the older source.
  local ids = {}
  for id, d in pairs(disp) do
    if d == true then ids[#ids + 1] = id end
  end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local rec = pending[id]
    new:call(rec.method, rec.params, rec.cb)
  end
  dead:set_successor(new)
  for _, nb in ipairs(nbs) do
    local rok, rerr = pcall(restore, nb, new)
    if not rok then
      local msg = first_line(rerr)
      new:restore_failed(nb.session_id, msg)
      block_each({ nb }, restore_failed_text(msg), true)
    end
  end
  return disp
end

-- Waits until the notebook is attached to a backend again or can no longer be
-- (blocked), up to timeout_ms. True when it is attached.
function M._recover_wait(nb, timeout_ms)
  vim.wait(timeout_ms, function()
    return nb.detached == nil or nb.detached.blocked == true
  end, 10)
  return nb.detached == nil
end

-- ---------- :JupynvimRecover ----------

-- Starts the backend again for every notebook that lost it (a guard trip, a
-- backend that did not start, a disconnect, a refused restore) and restores
-- each from the editor's copy. The crash history and the stub of an alias are
-- dropped first, so the new backend is not turned away by either.
function M.recover()
  local groups, order = {}, {}
  for _, nb in pairs(Notebook.all()) do
    local d = nb.detached
    if d then
      if not groups[d.alias] then
        groups[d.alias] = {}
        order[#order + 1] = d.alias
      end
      table.insert(groups[d.alias], nb)
    end
  end
  -- an alias whose stub still stands, with no notebook left to restore
  for alias in pairs(M._blocked) do
    if not groups[alias] then
      groups[alias] = {}
      order[#order + 1] = alias
    end
  end
  if #order == 0 then
    vim.notify(text("nothing_to_recover"), vim.log.levels.INFO)
    return
  end
  table.sort(order)

  -- A backend that stopped answering (a notebook of the group has `stalled`,
  -- M._kernel_timed_out) is replaced: every notebook restored on it goes along
  -- (it holds their sessions), it is stopped on purpose (its exit says
  -- nothing, M._backend_exited) and no longer stands for its alias, so the
  -- respawn below starts a backend.
  local replaced = {}
  for _, alias in ipairs(order) do
    local s
    for _, nb in ipairs(groups[alias]) do
      local c = nb.detached and nb.detached.stalled
      if c and c.job and not c.dead and not c.blocked then s = c end
    end
    if s then
      local member = {}
      for _, nb in ipairs(groups[alias]) do member[nb] = true end
      for _, nb in pairs(Notebook.all()) do
        if not member[nb] and M._bound_to(nb, s) then
          detach(nb, alias, "stalled", false)
          table.insert(groups[alias], nb)
        end
      end
      replaced[alias] = s
    end
  end
  for alias, s in pairs(replaced) do
    s.replaced_by_recover = true
    if M.clients[alias] == s then M.clients[alias] = nil end
    if alias == "local" and M.client == s then M.client = nil end
    pcall(s.stop, s)
  end

  for _, alias in ipairs(order) do
    local nbs = groups[alias]
    table.sort(nbs, function(a, b) return a.buf < b.buf end)
    M._crash_log[alias] = nil
    M._blocked[alias] = nil
    -- the stub that stands in for the backend goes; the backend takes its place
    local stub = M.clients[alias]
    if stub and stub.blocked then M.clients[alias] = nil else stub = nil end
    if alias == "local" and M.client and M.client.blocked then
      stub = stub or M.client
      M.client = nil
    end
    -- a stub that a reconnect took out of routing still has references
    stub = stub or M._lifted_stubs[alias]
    M._lifted_stubs[alias] = nil
    if #nbs == 0 then
      M._say_own(text("recover_cleared", alias), vim.log.levels.INFO)
    else
      M._respawning[alias] = true
      local hold_on, ensure_held = holder(nbs)
      local ok, new = pcall(spawn_for, alias, hold_on)
      M._respawning[alias] = nil
      local why
      if not ok then
        why = first_line(new)
      elseif new.dead then
        why = failed_why(new, "exited at once")
      end
      if why then
        block_alias(alias, ok and new or nil, nbs, respawn_failed_text(alias, why), true, stub)
      else
        -- every stale reference to the stub reaches the new backend
        if stub and stub ~= new then stub:retire(new) end
        ensure_held(new)
        for _, nb in ipairs(nbs) do
          nb._recover_gen = (nb._recover_gen or 0) + 1
          if nb.detached then
            nb.detached.blocked = nil
            nb.detached.message = nil
          end
          Notice.set(nb, "restarting", text("restarting_stop"))
          local rok, rerr = pcall(restore, nb, new)
          if not rok then
            local msg = first_line(rerr)
            new:restore_failed(nb.session_id, msg)
            block_each({ nb }, restore_failed_text(msg), true)
          end
        end
      end
    end
  end
end

-- ---------- :w from the editor's copy ----------

-- A file name for s that no other string maps to, on a file system that
-- ignores case as well (macOS): s itself when it is a plain name (lower-case
-- ASCII letters, digits, ".", "_" and "-" only, not "." or "..", at most 200
-- bytes, and not of the hashed form below); otherwise the first 16 hex digits
-- of its sha256, "_", and the last 180 bytes of s with every other byte as
-- "_". An upper-case letter makes a name hashed, so "psc" and "PSC" are two
-- folders.
local HASHED = "^" .. ("%x"):rep(16) .. "_"
function M._recovery_name(s)
  if #s <= 200 and s ~= "." and s ~= ".." and s:match("^[0-9a-z._-]+$") and not s:match(HASHED) then
    return s
  end
  return vim.fn.sha256(s):sub(1, 16) .. "_" .. (s:gsub("[^0-9A-Za-z._-]", "_")):sub(-180)
end

-- The tree (Ipynb.read_tree) of the file at path, or nil when it is missing,
-- cannot be read or is not JSON. The editor's copy cannot hold the file's key
-- order, 1.0 against 1 or the line breaks of image data, so the writer reads
-- the file it is about to replace and keeps its form for what did not change.
--
-- Only a regular file is read, and nothing waits on the path: opening a pipe
-- that nobody writes to blocks for ever, and Neovim, frozen there, would lose
-- every unsaved edit. So the file is opened non-blocking and its type is
-- checked on the open handle (not on the path, which could change in
-- between).
local function file_tree(path)
  local ok, tree = pcall(function()
    local C = vim.uv.constants
    if not C.O_NONBLOCK then return nil end
    local fd = vim.uv.fs_open(path, bit.bor(C.O_RDONLY or 0, C.O_NONBLOCK), 438)
    if not fd then return nil end
    local body
    local st = vim.uv.fs_fstat(fd)
    if st and st.type == "file" then body = vim.uv.fs_read(fd, st.size, 0) end
    vim.uv.fs_close(fd)
    if type(body) ~= "string" then return nil end
    return (Ipynb.read_tree(body))
  end)
  return ok and tree or nil
end

-- Writes the notebook from the editor's copy, with no backend: the same bytes
-- a backend save makes of it (lua/jupynvim/notebook/ipynb.lua), written
-- through a temporary file so a failure leaves the old file whole. The file
-- keeps its own form (key order, 1.0 against 1, image line breaks) for every
-- value the editor did not change, as the backend's restore does. A notebook
-- on a remote backend is written over one ssh channel when its host answers
-- (M._remote_save: the file on the remote, in its own form, with its mode and
-- its links), through the login host with BatchMode and never through srun;
-- when that fails, or the profile has no ssh host (a custom transport), it gets
-- a copy in the editor's state directory instead. That save is not complete,
-- so the buffer stays modified and the user is told where the copy is.
-- Returns true when the notebook's own file was written.
function M._save_from_model(nb)
  local ok, res = pcall(function()
    pcall(M._sync_model, nb)
    -- A restore in flight maps its cells by the ids it sent: remember what
    -- this save renames (restore reads nb._renamed).
    local before
    if nb._recover_client ~= nil then
      before = {}
      for i, c in ipairs(nb.cells) do before[i] = c.id end
    end
    Ipynb.assign_fresh_ids(nb)
    if before then
      for i, c in ipairs(nb.cells) do
        if c.id ~= before[i] then
          nb._renamed = nb._renamed or {}
          nb._renamed[i] = c.id
        end
      end
    end
    local model = nb:to_model()
    local data, left
    -- the image members an open left in the backend are read from the file
    -- the save replaces (Ipynb.encode); the ones it no longer holds are left
    -- out, and the save says how many, once
    local function say_left(places)
      if type(places) == "table" and #places > 0 then
        M._say_own(M._stand_ins_left_out_text(nb, #places), vim.log.levels.WARN)
      end
    end
    if nb.alias then
      -- the host may answer though the backend does not (the guard tripped, the
      -- restore did not answer in time): write the file itself
      -- (the script spells a home-relative "/~/x" out as the host's $HOME/x; a
      -- body that does not parse gives no tree, as file_tree)
      local wrote, why = M._remote_save(nb.alias, nb.path, function(body)
        local text_out
        text_out, left = Ipynb.encode(model, body and (Ipynb.read_tree(body)) or nil)
        return text_out
      end, M._remote_save_ms)
      if wrote then
        M._after_save(nb)
        say_left(left)
        return true
      end
      Log.error(("jupynvim: the remote save of %s:%s failed (%s); a copy is made instead"):format(nb.alias, nb.path, tostring(why)))
      -- with no tree only a stand-in that carries its member is written: the
      -- others stay in the remote file, which this does not change
      data, left = Ipynb.encode(model)
      local folder = vim.fn.stdpath("state") .. "/jupynvim/recovered/" .. M._recovery_name(nb.alias)
      -- outputs copied from a shared machine are for this user only; a folder
      -- another Neovim is making at the same moment is no failure here (a folder
      -- that cannot be made fails the write below, which says why)
      pcall(vim.fn.mkdir, folder, "p", tonumber("700", 8))
      local copy = folder .. "/" .. M._recovery_name(nb.path)
      local wok, werr = Ipynb.write_file(copy, data, tonumber("600", 8))
      if not wok then error(tostring(werr), 0) end
      M._say_own(remote_copy_text(nb.alias, copy, left, nb.path), vim.log.levels.ERROR)
      return false
    end
    -- a notebook reached through a symbolic link stays a link, as it does when
    -- the backend writes the file in place
    local real = vim.uv.fs_realpath(nb.path) or nb.path
    data, left = Ipynb.encode(model, file_tree(real))
    local wok, werr = Ipynb.write_file(real, data)
    if not wok then error(tostring(werr), 0) end
    M._after_save(nb)
    say_left(left)
    return true
  end)
  if not ok then
    M._say_own("jupynvim: save failed: " .. first_line(res), vim.log.levels.ERROR)
    return false
  end
  return res
end

end

return Recover
