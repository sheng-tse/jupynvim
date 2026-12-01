-- Kernels of its own, from any buffer, and the kernels of notebooks: the
-- kernel half of jupynvim.api.
--
-- A script kernel is a kernel-only session of a backend (core/src/rpc: the
-- requests kernel_open, start_kernel, execute_code, complete, inspect,
-- interrupt_kernel, restart_kernel and close). A handle stands for one of
-- them. The backend tells what happens to a kernel in notes: `code_event`
-- (the outputs of a run, and its end), `kernel_event` (the kernel's state,
-- that it started, was stopped or exited), and the client's exit. They reach
-- this module from backend/connect.lua, only when this module is loaded.
--
-- A notebook's handle (`notebook` = its buffer) stands for the kernel a
-- notebook owns. The notebook starts, restarts, interrupts and stops it (this
-- module asks through jupynvim's own functions, so the notebook's state stays
-- the one truth), and the handle runs, completes and inspects through the
-- notebook's session. Its client and session are read at every call and
-- every note, never kept: a notebook can get a new session (:e!) or lose its
-- backend. What happens to the notebook's kernel that no note says (its
-- session closed under it, a start that failed) is told by init.lua through
-- `_on_notebook_replaced` and `_on_notebook_failed`; the note that a kernel
-- started in the notebook's session is passed on to the notebook
-- (`_kernel_up`), since it comes before the answer of the request.
--
-- What every handle upholds:
--
-- * A run ends exactly once, through its `on_done`: the one function that
--   ends a run (`finish`) takes it out of the table of runs first, so a note
--   that comes late, or a second way to end it, finds nothing.
-- * A callback runs from the main loop, never inside the call that
--   registered it, and a callback that raises is reported (one notification
--   per failure) while the routing goes on.
-- * A handle's state changes only on a note, or on the reply of a request it
--   made itself, so the backend's word is the truth.
-- * A handle is given out (by start, find or list) only once its first start
--   is answered: until then only the notes of its session reach it, and a
--   start or find of the same kind waits for that start and gets its answer.

---@alias jupynvim.api.State "starting"|"idle"|"busy"|"dead"

---@class jupynvim.api.Output
---@field output_type "stream"|"execute_result"|"display_data"|"error"
---@field name? string
---@field text? string
---@field data? table<string, any>
---@field metadata? table
---@field execution_count? integer
---@field transient? table
---@field ename? string
---@field evalue? string
---@field traceback? string[]

---@class jupynvim.api.ExecuteOpts
---@field on_output? fun(output: jupynvim.api.Output)
---@field on_clear? fun(wait: boolean)
---@field on_update? fun(display_id: string, output: jupynvim.api.Output)
---@field on_done? fun(err: string|nil, result: {status: string, execution_count: integer|nil}|nil)
---@field store_history? boolean   default true
---@field silent? boolean          default false

---@class jupynvim.api.Kernel
---@field id string
---@field backend string
---@field notebook? integer
---@field name string
---@field display_name string
---@field language string
local Kernel = {}
Kernel.__index = Kernel

local K = {}
-- How long a run that the backend answered "kernel not started" during a restart waits for the restart's outcome
-- to end it, before it ends with those words (send_run).
K.HELD_MS = 30000

local handles = {}                                         -- id -> handle, once its first start is answered
local nbhandles = {}                                       -- notebook buffer -> its handle (also in handles)
local by_session = setmetatable({}, { __mode = "k" })      -- client -> { session_id -> handle }, from kernel_open on
local execs = {}                                           -- exec_id -> run
local starting = {}                                        -- key -> { callback, ... } of a start on its way
local counter = 0                                          -- handle numbers and run numbers
local tick = 0                                             -- order of use, newest highest

local function noop() end

local function J() return require("jupynvim") end
local function NBM() return require("jupynvim.notebook") end

-- ── callbacks ───────────────────────────────────────────────────────────

-- Runs a callback of the user's. What it raises is reported and goes no
-- further: one failure, one notification.
local function call(fn, ...)
  if type(fn) ~= "function" then return end
  local ok, err = xpcall(fn, debug.traceback, ...)
  if not ok then
    vim.notify("jupynvim.api: a callback failed:\n" .. tostring(err), vim.log.levels.ERROR)
  end
end

-- The same, from the main loop and not inside the call that is running now.
local function later(fn, ...)
  if type(fn) ~= "function" then return end
  local n, args = select("#", ...), { ... }
  vim.schedule(function() call(fn, unpack(args, 1, n)) end)
end

local function fn_or_noop(fn) return type(fn) == "function" and fn or noop end

local function clean(v)
  if v == vim.NIL then return nil end
  return v
end

local function next_tick()
  tick = tick + 1
  return tick
end

-- `err` of a request as text, nil for none.
local function errtext(err)
  if err == nil or err == vim.NIL then return nil end
  return tostring(err)
end

-- An error raised by a call into the plugin, without its file and line.
local function plain(err)
  err = tostring(err)
  return (err:gsub("^[^\n]-%.lua:%d+: ", ""))
end

local function client_alive(client)
  return client ~= nil and client.job ~= nil and not client.dead
end

-- ── events of a handle ──────────────────────────────────────────────────

local function fire(k, event, deferred, ...)
  local list = k._subs[event]
  if not list or #list == 0 then return end
  local snapshot = { unpack(list) }
  local n, args = select("#", ...), { ... }
  local function deliver()
    for _, sub in ipairs(snapshot) do
      if not sub.off then call(sub.fn, unpack(args, 1, n)) end
    end
  end
  if deferred then vim.schedule(deliver) else deliver() end
end

-- The state of a handle. A change fires `status`. `deferred`: the change is
-- made inside a call of the user's, so its event is delivered a moment later.
local function set_state(k, state, deferred)
  if k._state == state then return false end
  k._state = state
  fire(k, "status", deferred, state)
  return true
end

-- ── runs ────────────────────────────────────────────────────────────────

-- The one way a run ends. It is taken out of the table first: whatever comes
-- for it after this finds nothing.
local function finish(exec_id, err, res, deferred)
  local run = execs[exec_id]
  if not run then return false end
  execs[exec_id] = nil
  run.k._runs[exec_id] = nil
  if deferred then later(run.opts.on_done, err, res) else call(run.opts.on_done, err, res) end
  return true
end

-- Ends the runs of a handle with `err`, in the order they were issued.
-- `only`: a function that picks the runs (default every run).
local function fail_runs(k, err, only, deferred)
  local list = {}
  for _, run in pairs(k._runs) do
    if only == nil or only(run) then list[#list + 1] = run end
  end
  table.sort(list, function(a, b) return a.seq < b.seq end)
  for _, run in ipairs(list) do finish(run.id, err, nil, deferred) end
end

-- ── notebook handles ────────────────────────────────────────────────────

-- The notebook's session was closed under the handle (:e!, or a closed buffer
-- shown again): the kernel of that session is gone with no note, and the new
-- session starts another. The runs the old kernel had end, and the handle
-- waits for the new kernel (its `started` note ends the wait with a
-- `restart` event); a start that fails ends it too (see _on_notebook_failed).
-- Callbacks come a moment later: this runs inside the plugin's own code.
local function reset(k)
  if k._gone then return end
  k._sid = false
  k._resetting = true      -- the generation moves now: the new kernel's note does not move it again
  k._gen = k._gen + 1
  fail_runs(k, "the kernel restarted", nil, true)
  set_state(k, "starting", true)
end

-- A notebook's handle reads its notebook, its backend and its session at each
-- call. Returns why the notebook's kernel cannot be reached now, or nil (a
-- script's handle always can: its session is its own).
local function bind(k)
  if not k.notebook then return nil end
  local nb = (not k._gone) and NBM().get(k.notebook) or nil
  if not nb then return "the notebook was closed" end
  local cl = J()._live_client(nb)
  if not cl then return "the backend exited" end
  if k._sid ~= nb.session_id then reset(k) end
  k._client, k._sid = cl, nb.session_id
  return nil
end

-- The state of a handle. A script's is the noted one; a notebook's also
-- follows the notebook, which knows at once what its own keys did (a stop
-- before the backend's note, a start on its way, a kernel that is gone).
local function state_of(k)
  if not k.notebook then return k._state end
  local nb = (not k._gone) and NBM().get(k.notebook) or nil
  if not nb then return "dead" end
  if nb.kernel_starting then return "starting" end
  if not nb.kernel_started then
    -- a new session that has not started its kernel yet (see `reset`) is
    -- not a dead one: its kernel is about to come
    return k._state == "starting" and "starting" or "dead"
  end
  return k._state
end

-- The requests of runs go out one at a time: the next leaves when the
-- backend has answered the one before, which is when that run is queued for
-- the kernel. Requests the backend handles at once may reach it in either
-- order, and runs must go in the order they were issued. The backend writes a
-- kernel's runs to it one at a time, each once the run before it is over, so
-- its answer does not mean the kernel has the run yet.
local pump

local function send_run(k, run)
  -- the notebook may have changed since the run was issued
  local why = bind(k)
  if why then
    finish(run.id, why)
    return pump(k)
  end
  run.sent = true
  run.client, run.sid = k._client, k._sid
  k._inflight = run
  local o = run.opts
  k._client:call("execute_code", {
    session_id = k._sid, code = run.code, exec_id = run.id,
    store_history = o.store_history ~= false, silent = o.silent == true,
  }, function(err)
    if k._inflight == run then k._inflight = nil end
    -- the run may be over already (its notes can come before this answer)
    if err ~= nil and err ~= vim.NIL then
      local text = errtext(err)
      local now = state_of(k)
      if text:find("kernel not started", 1, true) and now ~= "idle" and now ~= "busy" then
        -- the backend had no kernel for it because the notebook's kernel is restarting or its restart failed:
        -- the restart's outcome ends it (its reason, or "the kernel restarted"), which can come after this answer
        -- on a slow machine; past HELD_MS it ends with the backend's own words
        vim.defer_fn(function() finish(run.id, text) end, K.HELD_MS)
      else
        finish(run.id, text)
      end
    end
    -- a restart waited for this answer: the run is in the old kernel's queue now
    local after = k._after_inflight
    if after and not k._inflight then
      k._after_inflight = nil
      after()
    end
    pump(k)
  end)
end

-- Sends the next waiting run, when none is on its way and the kernel is up.
-- A kernel that is restarting takes its runs when it is up. A notebook's is
-- restarting from the moment the notebook asked (state_of: its restart key,
-- :JupynvimRestart, a named start), before any note says so: a run that
-- waited behind an answer that came after that is the old kernel's and ends
-- with the restart (the new kernel's `started` note, or the failure), where it
-- went to a backend with no kernel for it and ended "kernel not started".
pump = function(k)
  -- (nor to a notebook whose kernel is not running: a restart that failed is known to the notebook before the
  -- handle hears of it, and a run sent then ended with the backend's "kernel not started" in place of the
  -- restart's reason; the handle's end, or the next kernel, takes the runs that wait)
  while not k._inflight and k._state ~= "starting" and k._state ~= "dead"
      and state_of(k) ~= "starting" and state_of(k) ~= "dead" do
    local run = k._queue[k._qhead]
    if run == nil then return end
    k._queue[k._qhead] = nil
    k._qhead = k._qhead + 1
    if execs[run.id] then return send_run(k, run) end   -- one that ended while it waited is passed over
  end
end

-- ── registry ────────────────────────────────────────────────────────────

-- The notes of the handle's session reach it from here on (a kernel can exit
-- while it starts); nothing gives the handle out yet.
local function register(k)
  local per = by_session[k._client]
  if not per then
    per = {}
    by_session[k._client] = per
  end
  per[k._sid] = k
end

-- The first start of the handle is answered: start, find and list give it out
-- from here on.
local function publish(k)
  handles[k.id] = k
end

-- A handle that nothing can reach any more: not listed, no note finds it.
local function unregister(k, why)
  k._gone = why
  handles[k.id] = nil
  if k.notebook then
    if nbhandles[k.notebook] == k then nbhandles[k.notebook] = nil end
    return
  end
  local per = by_session[k._client]
  if per then
    per[k._sid] = nil
    if next(per) == nil then by_session[k._client] = nil end
  end
end

-- A transition to dead: the runs end with `run_err`, then `status` and
-- `exit` (with `reason`) tell of it, once. `drop`: nothing can revive the
-- handle, so it is unregistered before `exit` is told. `deferred`: this runs
-- inside a call of the plugin's, so the callbacks come a moment later, in the
-- same order.
local function die(k, reason, run_err, drop, deferred)
  local first = k._state ~= "dead"
  k._state = "dead"
  k._resetting = nil
  fail_runs(k, run_err, nil, deferred)
  if drop and not k._gone then unregister(k, reason) end
  if first then
    fire(k, "status", deferred, "dead")
    fire(k, "exit", deferred, reason)
  end
  return first
end

-- ── hello ───────────────────────────────────────────────────────────────

local function refusal(alias, protocol)
  return ("the backend %s has no kernel API (protocol %d); update jupynvim-core there"):format(alias, protocol)
end

-- Asks the backend once for its protocol: a client that has answered is not
-- asked again (a refusal is remembered too). A failed request is no answer.
local function hello(client, alias, cb)
  local known = client._api_hello
  if known then return cb(known.err) end
  if client._api_hello_wait then
    table.insert(client._api_hello_wait, cb)
    return
  end
  client._api_hello_wait = { cb }
  client:call("hello", {}, function(err, res)
    local waiters = client._api_hello_wait or {}
    client._api_hello_wait = nil
    local answer, transient
    if err ~= nil and err ~= vim.NIL then
      if tostring(err):find("unknown method", 1, true) then
        answer = { err = refusal(alias, 0) }
      else
        transient = tostring(err)
      end
    else
      local protocol = type(res) == "table" and tonumber(res.protocol) or 0
      if protocol < 1 then
        answer = { err = refusal(alias, protocol) }
      else
        answer = { protocol = protocol, version = res.version }
      end
    end
    if answer then client._api_hello = answer end
    for _, w in ipairs(waiters) do w(answer and answer.err or transient) end
  end)
end

-- ── options ─────────────────────────────────────────────────────────────

local SAY = "say which kernel: notebook, kernelspec or language"

-- The directory a kernel starts in when `cwd` says none: the buffer's own
-- directory when it is a file here, the path's directory for a buffer of the
-- same remote, else the working directory (here) or the home (a remote).
local function default_cwd(backend, name, buf_alias, path)
  if backend ~= "local" then
    if buf_alias == backend and path then
      local dir = path:match("^(.*)/[^/]*$")
      if dir == nil then return "/~" end
      if dir == "" then return "/" end
      return dir
    end
    return "/~"
  end
  if name ~= "" and not buf_alias and not name:match("^%a[%w+.-]*://") then
    local dir = vim.fn.fnamemodify(name, ":p:h")
    if vim.fn.isdirectory(dir) == 1 then return dir end
  end
  return vim.fn.getcwd()
end

local function same_file(a, b)
  if a == b then return true end
  local ra, rb = vim.uv.fs_realpath(a), vim.uv.fs_realpath(b)
  return ra ~= nil and ra == rb
end

-- The open notebook `x` names: its buffer (0 is the current one), the
-- absolute path of a notebook of this machine, or `jupynvim://alias/path` for
-- a notebook of that remote. Returns its buffer, or nil and why.
local function find_notebook(x)
  local nbs = NBM()
  local none = "no open notebook: " .. tostring(x)
  if type(x) == "number" then
    local buf = x == 0 and vim.api.nvim_get_current_buf() or x
    if nbs.get(buf) then return buf end
    return nil, none
  end
  if type(x) ~= "string" then return nil, "notebook must be a buffer, 0 or a path" end
  local alias, rpath = J()._parse_uri(x)
  local want = (not alias) and vim.fs.normalize(vim.fn.fnamemodify(x, ":p")) or nil
  local expanded = alias and J()._remote_expand(alias, rpath) or nil
  local found
  for buf, nb in pairs(nbs.all()) do
    if alias then
      if nb.alias == alias and (nb.path == rpath or nb.path == expanded) then found = found and math.min(found, buf) or buf end
    elseif nb.alias == nil and type(nb.path) == "string" and same_file(vim.fs.normalize(nb.path), want) then
      found = found and math.min(found, buf) or buf
    end
  end
  if found then return found end
  return nil, none
end

-- The buffer of a notebook that `x` names and that is not open yet, or nil. A
-- notebook read with :edit is opened a moment later (the read hands the open
-- to the main loop, which waits for the backend's answer), so a call that
-- names it before then finds no notebook though one is on its way.
local function opening_buffer(x)
  local buf
  if type(x) == "number" then
    buf = x == 0 and vim.api.nvim_get_current_buf() or x
  elseif type(x) == "string" and not x:match("^jupynvim://") then
    local abs = vim.fn.fnamemodify(x, ":p")
    buf = vim.fn.bufexists(abs) == 1 and vim.fn.bufadd(abs) or nil
  end
  if not buf or not vim.api.nvim_buf_is_valid(buf) or NBM().get(buf) then return nil end
  if not vim.api.nvim_buf_get_name(buf):match("%.ipynb$") then return nil end
  return buf
end

-- Whether an open of the file `name` is on its way. The plugin keeps its
-- opens by the name the file was asked for; Neovim may have named the buffer
-- by the file's real path (a symlinked directory), so names are compared as
-- files.
local function is_opening(name)
  local opening = J()._opening
  if not opening or next(opening) == nil then return false end
  local alias, rpath = J()._parse_uri(name)
  if alias then return opening[rpath] == true end
  local abs = vim.fn.fnamemodify(name, ":p")
  for key in pairs(opening) do
    if key == abs or same_file(key, abs) then return true end
  end
  return false
end

-- Calls fn once the open of the notebook in `buf` has run its course (it
-- succeeded, or it failed and no open is on its way any more).
local function when_opened(buf, fn)
  local tries = 0
  local function check()
    tries = tries + 1
    local name = vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf) or ""
    if NBM().get(buf) or not is_opening(name) or tries > 700 then return fn() end
    vim.defer_fn(check, 50)
  end
  vim.schedule(check)
end

-- opts -> the kernel asked for, or nil and why.
local function resolve(opts)
  if opts == nil then opts = {} end
  if type(opts) ~= "table" then return nil, "opts must be a table" end
  local buf = opts.buf
  if buf == nil or buf == 0 then buf = vim.api.nvim_get_current_buf() end
  if type(buf) ~= "number" or not vim.api.nvim_buf_is_valid(buf) then
    return nil, "invalid buffer: " .. tostring(opts.buf)
  end
  for _, field in ipairs({ "kernelspec", "language", "cwd" }) do
    if opts[field] ~= nil and type(opts[field]) ~= "string" then return nil, field .. " must be a string" end
  end
  local name = vim.api.nvim_buf_get_name(buf)
  local buf_alias, path = J()._parse_uri(name)
  local backend = opts.backend
  if backend == nil or backend == "" then backend = buf_alias or "local" end
  if type(backend) ~= "string" then return nil, "backend must be a string" end

  if opts.notebook ~= nil then
    -- the notebook owns its kernel: nothing else of `opts` says which one
    local nbuf, nerr = find_notebook(opts.notebook)
    if not nbuf then return nil, nerr end
    return { notebook = nbuf, backend = NBM().get(nbuf).alias or "local", new = false, key = "\1nb\0" .. nbuf }
  end

  local kernelspec, language = opts.kernelspec, opts.language
  if kernelspec == "" then kernelspec = nil end
  if language == "" then language = nil end
  if not kernelspec and not language then
    local ft = vim.bo[buf].filetype or ""
    ft = ft:match("^[^.]+") or ""
    if ft == "" then return nil, SAY end
    language = ft
  end
  if language then language = language:lower() end

  local cwd = opts.cwd
  if cwd == nil or cwd == "" then
    cwd = default_cwd(backend, name, buf_alias, path)
  elseif backend == "local" then
    cwd = vim.fs.normalize(cwd)
  end
  return {
    backend = backend, kernelspec = kernelspec, language = language, cwd = cwd,
    new = opts.new == true, buf = buf,
    key = table.concat({ backend, kernelspec or "", language or "" }, "\0"),
  }
end

-- ── finding a running kernel ────────────────────────────────────────────

-- A kernelspec name and a language against what a kernel is: the name, or a
-- name that starts with it and a dash; the language without regard to case.
local function kind_matches(spec, name, language)
  if spec.kernelspec then
    local n, want = name or "", spec.kernelspec
    if n ~= want and n:sub(1, #want + 1) ~= want .. "-" then return false end
  end
  if spec.language and (language or ""):lower() ~= spec.language then return false end
  return true
end

-- `handles` holds only handles whose first start was answered; one that is
-- restarting is reused (its runs wait for the new kernel). A notebook's
-- handle is not looked at here: the notebooks come first (see `reuse`).
local function matches(h, spec)
  if h.notebook or h._state == "dead" or h.backend ~= spec.backend then return false end
  return kind_matches(spec, h.name, h.language)
end

-- The running kernel to reuse, the one used last first.
local function newest(spec)
  local best
  for _, h in pairs(handles) do
    if matches(h, spec) and (not best or h._used > best._used) then best = h end
  end
  return best
end

-- ── notebooks ───────────────────────────────────────────────────────────

-- Asks the backend of the notebook what its kernel is: cb(err, reply).
local function kernel_status(nb, cb)
  local cl = J()._live_client(nb)
  if not cl then return cb("the backend exited") end
  cl:call("kernel_status", { session_id = nb.session_id }, function(err, res)
    cb(errtext(err), type(res) == "table" and res or nil)
  end)
end

-- The notebook's buffer is wiped: its kernel went with it.
local function wiped(buf)
  local k = nbhandles[buf]
  if k and not k._gone then die(k, "closed", "the notebook was closed", true, true) end
end

local nb_group
-- The handle of the notebook in `buf`, made once and kept as long as the
-- buffer lives, with what its kernel is from `res` (a kernel_status reply that
-- says it runs).
local function nb_handle(buf, res)
  local nb = NBM().get(buf)
  if not nb then return nil end
  local k = nbhandles[buf]
  if not k then
    counter = counter + 1
    k = setmetatable({
      id = "k" .. counter,
      backend = nb.alias or "local",
      notebook = buf,
      name = "", display_name = "", language = "",
      _n = counter,
      _client = J()._live_client(nb),
      _sid = nb.session_id,
      _state = res.state == "busy" and "busy" or "idle",
      _started_once = true,        -- its kernel is up: the next `started` note is a restart
      _runs = {},
      _queue = {}, _qhead = 1, _qtail = 0,
      _gen = 0,
      _subs = { status = {}, restart = {}, exit = {} },
      _used = next_tick(),
    }, Kernel)
    nbhandles[buf] = k
    handles[k.id] = k
    nb_group = nb_group or vim.api.nvim_create_augroup("JupynvimApiNotebook", { clear = false })
    vim.api.nvim_create_autocmd("BufWipeout", { group = nb_group, buffer = buf, once = true, callback = function() wiped(buf) end })
  end
  if type(res.kernel_name) == "string" then k.name = res.kernel_name end
  if type(res.display_name) == "string" then k.display_name = res.display_name end
  if k.display_name == "" then k.display_name = k.name end
  if type(res.language) == "string" then k.language = res.language end
  return k
end

-- The handle of the notebook in spec.notebook, answered to done(err, handle).
-- A kernel that runs is asked what it is. One that does not is started, when
-- `start` (through the notebook's own start, which joins a start on its way:
-- the open's own, the start key, another caller); without `start` a start on
-- its way is waited for and there is no handle for a kernel that is not
-- running.
local function notebook_get(spec, start, done)
  local buf = spec.notebook
  local function ready(res)
    local k = nb_handle(buf, res)
    if not k then return done("the notebook was closed") end
    k._used = next_tick()
    done(nil, k)
  end
  -- what started, as the backend says
  local function seen(after)
    local nb = NBM().get(buf)
    if not nb then return done("the notebook was closed") end
    kernel_status(nb, function(err, res)
      if err then return done(err) end
      if res and res.running then return ready(res) end
      done(after)
    end)
  end
  local tries = 0
  local function step()
    tries = tries + 1
    local nb = NBM().get(buf)
    if not nb then return done("the notebook was closed") end
    local cl = J()._live_client(nb)
    if not cl then return done("the backend exited") end
    -- a backend from before the kernel API cannot run code for a script
    hello(cl, nb.alias or "local", function(herr)
      if herr then return done(herr) end
      nb = NBM().get(buf)
      if not nb then return done("the notebook was closed") end
      if nb.kernel_started then
        return kernel_status(nb, function(err, res)
          if err then return done(err) end
          if res and res.running then return ready(res) end
          -- no kernel in the session though the notebook thinks it has one: a
          -- note that tells so is on its way
          if not start then return done(nil, nil) end
          local now = NBM().get(buf)
          if now and not now.kernel_started and tries < 3 then return step() end
          J().restart_kernel(buf, { on_done = function(rerr)
            if rerr then return done(rerr) end
            seen("the kernel exited while it started")
          end })
        end)
      end
      if not start and not nb.kernel_starting then return done(nil, nil) end
      J().start_kernel(buf, nil, { on_done = function(serr)
        if serr then return done(serr) end
        seen("the kernel exited while it started")
      end })
    end)
  end
  step()
end

-- The notebooks whose kernel runs on `spec`'s backend, in the order of the
-- reuse: those shown in the current tab (window order), then the others, the
-- one used last first.
local function notebook_candidates(spec)
  local nbs = NBM()
  local out, seen = {}, {}
  local function usable(buf)
    local nb = nbs.get(buf)
    return nb ~= nil and vim.api.nvim_buf_is_valid(buf) and nb.session_id ~= nil and nb.kernel_started == true
      and (nb.alias or "local") == spec.backend and J()._live_client(nb) ~= nil
  end
  if next(nbs.all()) == nil then return out end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if not seen[buf] and usable(buf) then
      seen[buf] = true
      out[#out + 1] = buf
    end
  end
  local rest = {}
  for buf in pairs(nbs.all()) do
    if not seen[buf] and usable(buf) then
      local info = vim.fn.getbufinfo(buf)[1]
      rest[#rest + 1] = { buf = buf, used = info and info.lastused or 0 }
    end
  end
  table.sort(rest, function(a, b)
    if a.used ~= b.used then return a.used > b.used end
    return a.buf > b.buf
  end)
  for _, r in ipairs(rest) do out[#out + 1] = r.buf end
  return out
end

-- The running kernel `start` and `find` give for `spec`, answered to
-- cb(handle or nil): the notebooks' kernels first, each asked what it is in
-- turn, then the API's own, the one used last first.
local function reuse(spec, cb)
  local order = notebook_candidates(spec)
  local i = 0
  local function nxt()
    i = i + 1
    local buf = order[i]
    if not buf then return cb(newest(spec)) end
    local nb = NBM().get(buf)
    if not nb or not nb.kernel_started then return nxt() end
    kernel_status(nb, function(err, res)
      if not err and res and res.running and kind_matches(spec, res.kernel_name, res.language) then
        local h = nb_handle(buf, res)
        if h then return cb(h) end
      end
      nxt()
    end)
  end
  nxt()
end

-- ── starting ────────────────────────────────────────────────────────────

local function new_handle(client, spec, sid)
  counter = counter + 1
  local k = setmetatable({
    id = "k" .. counter,
    backend = spec.backend,
    notebook = nil,
    name = spec.kernelspec or "",
    display_name = spec.kernelspec or "",
    language = spec.language or "",
    _n = counter,
    _client = client,
    _sid = sid,
    -- what a restart asks for again
    _params = {
      session_id = sid, kernel_name = spec.kernelspec, language = spec.language,
      auto_venv = J().config.auto_venv ~= false,
    },
    _state = "starting",
    _started_once = false,
    _runs = {},
    _queue = {}, _qhead = 1, _qtail = 0,    -- runs waiting to be sent, in order
    _gen = 0,                               -- counts the restarts: a run belongs to the kernel it was issued to
    _subs = { status = {}, restart = {}, exit = {} },
    _used = next_tick(),
  }, Kernel)
  register(k)
  return k
end

-- The backend's client for an alias (spawned when it is not running).
local function client_of(alias)
  if alias == "local" then return J()._ensure_client() end
  return J().client_for(alias)
end

-- Starts one kernel for `spec` and gives the answer to `done(err, handle)`.
local function run_start(spec, done)
  local ok, client = pcall(client_of, spec.backend)
  if not ok then return done(plain(client)) end
  if not client then return done("no backend: " .. spec.backend) end
  hello(client, spec.backend, function(herr)
    if herr then return done(herr) end
    client:call("kernel_open", { cwd = spec.cwd }, function(err, res)
      if err ~= nil and err ~= vim.NIL then return done(errtext(err)) end
      local sid = type(res) == "table" and res.session_id or nil
      if not sid then return done("the backend opened no session") end
      local k = new_handle(client, spec, sid)
      client:call("start_kernel", k._params, function(serr, sres)
        if serr ~= nil and serr ~= vim.NIL then
          unregister(k, "failed")
          client:call("close", { session_id = sid })
          return done(errtext(serr))
        end
        if type(sres) == "table" then
          if sres.kernel_name then k.name = sres.kernel_name end
          if sres.language then k.language = sres.language end
        end
        if k.display_name == "" then k.display_name = k.name end
        if k._state == "dead" then
          -- the kernel exited before its start was answered
          unregister(k, "failed")
          client:call("close", { session_id = sid })
          return done("the kernel exited while it started")
        end
        k._state = k._state == "starting" and "idle" or k._state
        publish(k)
        done(nil, k)
      end)
    end)
  end)
end

---Starts a kernel of its own, or gives the running one that fits (see the
---reuse order in docs/api.md). `cb(err, kernel)` runs from the main loop.
---@param opts? {notebook?: integer|string, kernelspec?: string, language?: string, new?: boolean, backend?: string, cwd?: string, buf?: integer}
---@param cb fun(err: string|nil, kernel: jupynvim.api.Kernel|nil)
function K.start(opts, cb)
  cb = fn_or_noop(cb)
  local spec, why = resolve(opts)
  if not spec then
    local buf = type(opts) == "table" and not opts._opened and opening_buffer(opts.notebook)
    if buf then
      return when_opened(buf, function() K.start(vim.tbl_extend("force", opts, { _opened = true }), cb) end)
    end
    return later(cb, why)
  end
  local key = spec.key
  if not spec.new then
    -- a start of this kind is on its way (its kernel may be launching, or a
    -- running one is being looked for): share it
    local waiting = starting[key]
    if waiting then
      waiting[#waiting + 1] = cb
      return
    end
    starting[key] = { cb }
  end
  local function answer(err, k)
    local waiters
    if spec.new then
      waiters = { cb }
    else
      waiters = starting[key] or { cb }
      starting[key] = nil
    end
    for _, w in ipairs(waiters) do later(w, err, k) end
  end
  if spec.notebook then return notebook_get(spec, true, answer) end
  if spec.new then return run_start(spec, answer) end
  reuse(spec, function(h)
    if h then
      h._used = next_tick()
      return answer(nil, h)
    end
    run_start(spec, answer)
  end)
end

---The running kernel that `start` would reuse; `cb(nil, nil)` when none runs.
---While a start of that kind is on its way, its answer: the kernel once it is
---up, or the start's error.
---@param opts? table
---@param cb fun(err: string|nil, kernel: jupynvim.api.Kernel|nil)
function K.find(opts, cb)
  cb = fn_or_noop(cb)
  local spec, why = resolve(opts)
  if not spec then
    local buf = type(opts) == "table" and not opts._opened and opening_buffer(opts.notebook)
    if buf then
      return when_opened(buf, function() K.find(vim.tbl_extend("force", opts, { _opened = true }), cb) end)
    end
    return later(cb, why)
  end
  local function waiting_or_none()
    local waiting = starting[spec.key]
    if waiting then
      waiting[#waiting + 1] = cb
      return
    end
    later(cb, nil, nil)
  end
  if spec.notebook then
    local waiting = starting[spec.key]
    if waiting then
      waiting[#waiting + 1] = cb
      return
    end
    return notebook_get(spec, false, function(err, k) later(cb, err, k) end)
  end
  reuse(spec, function(h)
    if h then
      h._used = next_tick()
      return later(cb, nil, h)
    end
    waiting_or_none()
  end)
end

---Every kernel of its own that this editor holds, the oldest first; a kernel
---whose first start is not answered yet is not one of them.
---@return jupynvim.api.Kernel[]
function K.list()
  local out = {}
  for _, h in pairs(handles) do out[#out + 1] = h end
  table.sort(out, function(a, b) return a._n < b._n end)
  return out
end

-- ── notes from the backend ──────────────────────────────────────────────

local function output_of(ev)
  local kind = ev.kind
  if kind == "stream" then
    return { output_type = "stream", name = ev.name, text = ev.text }
  elseif kind == "display_data" then
    local o = { output_type = "display_data", data = ev.data or {}, metadata = ev.metadata or {} }
    if type(ev.transient) == "table" and next(ev.transient) ~= nil then o.transient = ev.transient end
    return o
  elseif kind == "execute_result" then
    return { output_type = "execute_result", execution_count = clean(ev.execution_count),
             data = ev.data or {}, metadata = ev.metadata or {} }
  elseif kind == "error" then
    return { output_type = "error", ename = ev.ename, evalue = ev.evalue, traceback = ev.traceback or {} }
  elseif kind == "update_display_data" then
    return { output_type = "display_data", data = ev.data or {}, metadata = ev.metadata or {} }
  end
end

---@private
---A `code_event` note: an output of a run, or its end. `from` is the client
---it came on: a run is only heard on the backend it went out on.
function K._on_code_event(p, from)
  if type(p) ~= "table" then return end
  local run = execs[p.exec_id]
  if not run or not run.sent or run.client ~= from or run.sid ~= p.session_id then return end
  local ev = p.event
  if type(ev) ~= "table" then return end
  local kind = ev.kind
  local opts = run.opts
  if kind == "stream" or kind == "display_data" or kind == "execute_result" or kind == "error" then
    local on_output = opts.on_output
    if on_output then call(on_output, output_of(ev)) end
  elseif kind == "done" then
    finish(p.exec_id, nil, { status = ev.status, execution_count = clean(ev.execution_count) })
  elseif kind == "clear_output" then
    call(opts.on_clear, ev.wait == true)
  elseif kind == "update_display_data" then
    if opts.on_update and type(ev.display_id) == "string" then
      call(opts.on_update, ev.display_id, output_of(ev))
    end
  end
end

-- The handle a note of `sid`, from `from`, is for: a script's by its session,
-- a notebook's by the session and backend its notebook has now.
local function handle_of(from, sid)
  local per = by_session[from]
  local k = per and per[sid]
  if k then return k end
  if next(nbhandles) == nil then return nil end
  local nbs = NBM()
  for buf, h in pairs(nbhandles) do
    local nb = nbs.get(buf)
    if nb and nb.session_id == sid and J()._live_client(nb) == from then return h end
  end
end

---@private
---A `kernel_event` note of a session: the state of its kernel, that a kernel
---started, was stopped or exited.
function K._on_kernel_event(p, from)
  if type(p) ~= "table" or type(p.event) ~= "table" then return end
  local k = handle_of(from, p.session_id)
  if not k or k._shutting then return end
  if k.notebook then
    -- a note of a session the handle did not know: its kernel was replaced
    if k._sid ~= p.session_id then reset(k) end
    k._client, k._sid = from, p.session_id
  end
  local ev = p.event
  local kind = ev.kind
  if kind == "status" then
    if (ev.state == "busy" or ev.state == "idle") and k._state ~= "dead" and k._state ~= "starting" then
      set_state(k, ev.state)
    end
  elseif kind == "started" then
    -- The notebook hears it first: a kernel runs in its session now, whoever
    -- asked for it, and the answer of that request comes after this note. A
    -- notebook's state is the handle's (state_of), so the events below find
    -- the handle up, also after a kernel that died or was stopped.
    if k.notebook then
      local nb = NBM().get(k.notebook)
      if nb and nb.session_id == p.session_id then J()._kernel_up(nb, ev) end
    end
    -- a new kernel process: whatever the old one still had is gone
    if type(ev.kernel_name) == "string" then k.name = ev.kernel_name end
    if type(ev.display_name) == "string" then k.display_name = ev.display_name end
    if type(ev.language) == "string" then k.language = ev.language end
    local replaced = k._started_once
    k._started_once = true
    -- The runs issued before this kernel was asked for were the old one's.
    -- (A restart this handle made, or a session the notebook replaced,
    -- counted already; one made another way counts here; the handle's first
    -- kernel replaces none, whenever its note comes.) Runs issued while it
    -- started wait for it.
    local counted = k._restarting or k._resetting
    k._resetting = nil
    if replaced and not counted then k._gen = k._gen + 1 end
    local gen = k._gen
    fail_runs(k, "the kernel restarted", function(run) return run.gen < gen end)
    set_state(k, "idle")
    if replaced then fire(k, "restart", false, { name = k.name, language = k.language }) end
    pump(k)
  elseif kind == "exited" then
    die(k, "died", "the kernel exited")
  elseif kind == "stopped" then
    die(k, "stopped", "the kernel was stopped")
  end
end

---@private
---The backend of `client` exited: its kernels went with it.
function K._on_client_exit(client)
  local list = {}
  for _, k in pairs(by_session[client] or {}) do list[#list + 1] = k end
  -- a notebook's handle stays: its notebook still holds it, and a backend
  -- that comes back for the notebook revives it with a `started` note
  for _, k in pairs(nbhandles) do
    if k._client == client then list[#list + 1] = k end
  end
  if #list == 0 then return end
  table.sort(list, function(a, b) return a._n < b._n end)
  for _, k in ipairs(list) do die(k, "backend", "the backend exited", not k.notebook) end
  by_session[client] = nil
end

---@private
---The notebook in `buf` has a new session: its old one was closed, its kernel
---with it, and a new kernel is on its way (:e!, or a buffer that was closed
---with :bdelete and is shown again).
function K._on_notebook_replaced(buf)
  local k = nbhandles[buf]
  if k then reset(k) end
end

---@private
---A start or a restart of the notebook's kernel failed (`what`: "start" or
---"restart"). A restart stops the old kernel first, so one that failed left
---none; a start that failed leaves the kernel that ran, if there was one.
---The handle that waited for a kernel, or whose kernel is gone, is dead now,
---with the reason. (A restart of the API's own tells its callback itself.)
function K._on_notebook_failed(buf, err, what)
  local k = nbhandles[buf]
  if not k or k._gone or k._restarting then return end
  if what == "start" then
    local waits = k._state == "starting" or (k._state == "dead" and next(k._runs) ~= nil)
    if not waits then return end
  end
  die(k, "failed", err, false, true)
end

-- ── the handle ──────────────────────────────────────────────────────────

-- Why a request cannot go to the kernel now, or nil.
local function unavailable(k)
  local why = bind(k)
  if why then return why end
  local state = state_of(k)
  if state == "dead" then return "the kernel is not running" end
  if state == "starting" then return "the kernel is restarting" end
end

-- A position in code points (what the Jupyter protocol counts), default the
-- end of the code.
local function code_points(code, pos)
  if type(pos) == "number" and pos >= 0 then return math.floor(pos) end
  local _, n = code:gsub("[^\128-\191]", "")
  return n
end

---Runs code on the kernel. Its outputs come to `opts.on_output` as they
---arrive; the run ends once, through `opts.on_done`. Returns the run's id, or
---nil when the run cannot start (the end is told through `on_done` still).
---@param code string
---@param opts? jupynvim.api.ExecuteOpts
---@return string|nil exec_id
function Kernel:execute(code, opts)
  if type(opts) ~= "table" then opts = {} end
  if type(code) ~= "string" then
    later(opts.on_done, "code must be a string")
    return nil
  end
  local why = bind(self)
  if why then
    later(opts.on_done, why)
    return nil
  end
  if state_of(self) == "dead" then
    later(opts.on_done, "the kernel is not running")
    return nil
  end
  counter = counter + 1
  local run = {
    id = "x" .. counter, seq = counter, k = self, code = code, opts = opts,
    sent = false, gen = self._gen,
  }
  execs[run.id] = run
  self._runs[run.id] = run
  self._qtail = self._qtail + 1
  self._queue[self._qtail] = run
  self._used = next_tick()
  pump(self)
  return run.id
end

---Asks the kernel for completions. `cursor_pos` counts code points, default
---the end of `code`. `cb(err, reply)`, the reply as the kernel gave it.
---@param code string
---@param cursor_pos? integer
---@param cb fun(err: string|nil, reply: table|nil)
function Kernel:complete(code, cursor_pos, cb)
  if type(cursor_pos) == "function" and cb == nil then cb, cursor_pos = cursor_pos, nil end
  cb = fn_or_noop(cb)
  if type(code) ~= "string" then return later(cb, "code must be a string") end
  local why = unavailable(self)
  if why then return later(cb, why) end
  self._client:call("complete", {
    session_id = self._sid, code = code, cursor_pos = code_points(code, cursor_pos),
  }, function(err, res) call(cb, errtext(err), res) end)
end

---Asks the kernel about the object at the cursor. `opts.detail_level` is 0
---(brief) or 1. `cb(err, reply)`.
---@param code string
---@param cursor_pos? integer
---@param opts? {detail_level?: integer}
---@param cb fun(err: string|nil, reply: table|nil)
function Kernel:inspect(code, cursor_pos, opts, cb)
  if type(cursor_pos) == "function" and cb == nil and opts == nil then cb, cursor_pos = cursor_pos, nil end
  if type(opts) == "function" and cb == nil then cb, opts = opts, nil end
  cb = fn_or_noop(cb)
  if type(code) ~= "string" then return later(cb, "code must be a string") end
  local why = unavailable(self)
  if why then return later(cb, why) end
  local level = type(opts) == "table" and tonumber(opts.detail_level) or 0
  self._client:call("inspect", {
    session_id = self._sid, code = code, cursor_pos = code_points(code, cursor_pos), detail_level = level,
  }, function(err, res) call(cb, errtext(err), res) end)
end

---Interrupts the run the kernel is busy with. `cb(err)`.
---@param cb? fun(err: string|nil)
function Kernel:interrupt(cb)
  cb = fn_or_noop(cb)
  local why = unavailable(self)
  if why then return later(cb, why) end
  if self.notebook then
    return J().interrupt_kernel(self.notebook, { on_done = function(err) call(cb, err) end })
  end
  self._client:call("interrupt_kernel", { session_id = self._sid }, function(err) call(cb, errtext(err)) end)
end

---Replaces the kernel with a new one of the same kind. The runs the old one
---had end `the kernel restarted`; runs issued meanwhile wait for the new one.
---A dead kernel is revived. `cb(err)`.
---@param cb? fun(err: string|nil)
function Kernel:restart(cb)
  cb = fn_or_noop(cb)
  if self._gone or self._shutting then
    return later(cb, self._gone == "backend" and "the backend exited"
      or self._gone == "closed" and "the notebook was closed" or "the kernel was shut down")
  end
  local why = bind(self)
  if why then return later(cb, why) end
  if not client_alive(self._client) then return later(cb, "the backend exited") end
  if self._restarting then
    table.insert(self._restart_waiters, cb)
    return
  end
  self._restarting = true
  self._restart_waiters = { cb }
  self._gen = self._gen + 1       -- what is issued from now on is for the new kernel
  set_state(self, "starting", true)
  local function request()
    local function reply(err)
      self._restarting = false
      local waiters = self._restart_waiters or {}
      self._restart_waiters = nil
      -- a shutdown that came meanwhile closes the session now: the new kernel
      -- is in it by this answer, and a close before would leave that kernel
      -- in a session nothing reaches
      local close = self._close_after_restart
      self._close_after_restart = nil
      if close then close() end
      if err ~= nil and err ~= vim.NIL then
        -- the old kernel is stopped and no new one came: its runs, and those
        -- that waited for the new one, end with the reason
        local msg = errtext(err)
        local alive = client_alive(self._client)
        if not self._shutting then die(self, alive and "failed" or "backend", msg, not alive and not self.notebook) end
        for _, w in ipairs(waiters) do call(w, msg) end
        return
      end
      -- the `started` note came first; it is the kernel's word
      if self._state == "starting" then
        set_state(self, "idle")
        pump(self)
      end
      for _, w in ipairs(waiters) do call(w, nil) end
    end
    if self.notebook then
      -- the notebook restarts its own kernel, and says so in its own way
      J().restart_kernel(self.notebook, { on_done = reply })
    else
      self._client:call("restart_kernel", self._params, reply)
    end
  end
  -- A run whose request is on its way reaches the old kernel first: the
  -- backend handles requests at once, and one that came after the restart
  -- would run on the new kernel although it ended with the old one.
  if self._inflight then self._after_inflight = request else request() end
end

---Stops the kernel and closes its session; the handle is gone from `list()`.
---`cb(err)`.
---@param cb? fun(err: string|nil)
function Kernel:shutdown(cb)
  cb = fn_or_noop(cb)
  if self._gone then return later(cb, nil) end
  if self.notebook then return later(cb, "a notebook owns its kernel; stop it from the notebook") end
  if self._shutting then
    table.insert(self._shut_waiters, cb)
    return
  end
  self._shutting = true
  self._shut_waiters = { cb }
  local was_dead = self._state == "dead"
  self._state = "dead"
  fail_runs(self, "the kernel was shut down", nil, true)
  local function close()
    self._client:call("close", { session_id = self._sid }, function(err)
      local waiters = self._shut_waiters
      self._shut_waiters = nil
      if not self._gone then unregister(self, "shutdown") end
      if not was_dead then
        fire(self, "status", false, "dead")
        fire(self, "exit", false, "shutdown")
      end
      for _, w in ipairs(waiters) do call(w, errtext(err)) end
    end)
  end
  -- a restart on its way finishes first (see restart)
  if self._restarting then self._close_after_restart = close else close() end
end

---The state of the kernel: `starting`, `idle`, `busy` or `dead`.
---@return jupynvim.api.State
function Kernel:status()
  return state_of(self)
end

---Subscribes to `status` (called with the state), `restart` (with
---`{name, language}`) or `exit` (with the reason: `died`, `stopped`,
---`shutdown`, `closed`, `backend` or `failed`). Returns the unsubscribe.
---@param event "status"|"restart"|"exit"
---@param fn function
---@return fun() unsubscribe
function Kernel:on(event, fn)
  local list = type(event) == "string" and self._subs[event] or nil
  if not list then
    error(("jupynvim.api: unknown event '%s' (status, restart or exit)"):format(tostring(event)), 2)
  end
  if type(fn) ~= "function" then error("jupynvim.api: on() needs a function", 2) end
  local sub = { fn = fn }
  list[#list + 1] = sub
  return function()
    if sub.off then return end
    sub.off = true
    for i, s in ipairs(list) do
      if s == sub then
        table.remove(list, i)
        break
      end
    end
  end
end

return K
