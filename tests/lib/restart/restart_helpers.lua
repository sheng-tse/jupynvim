-- Shared helpers for the restart-recovery specs: the notebook fixture, a
-- canonical JSON writer, a notify capture, waits, kernel runs, spawn counting
-- and the old-kernel check. A spec loads them with
--   package.path = "./tests/?.lua;./tests/lib/outputs/?.lua;" .. package.path
--   local H = require("lib.restart.restart_helpers")
-- Processes are only ever stopped by the pid of a client or kernel the spec
-- found as its own child, never by name.
local H = {}

local EMPTY_MT = getmetatable(vim.empty_dict())

-- Bytewise key order, the order serde_json's sort_keys uses. Lua's own `<`
-- compares with the locale's collation in some builds.
local function key_less(a, b)
  local n = math.min(#a, #b)
  for i = 1, n do
    local x, y = a:byte(i), b:byte(i)
    if x ~= y then return x < y end
  end
  return #a < #b
end
H.key_less = key_less

local JESC = {
  ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
  ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}
local function jstr(s)
  local body = s:gsub('[%z\1-\31"\\]', function(c)
    return JESC[c] or string.format("\\u%04x", c:byte())
  end)
  return '"' .. body .. '"'
end

local function jenc(v, out)
  local t = type(v)
  if v == nil or v == vim.NIL then
    out[#out + 1] = "null"
  elseif t == "boolean" then
    out[#out + 1] = v and "true" or "false"
  elseif t == "number" then
    out[#out + 1] = string.format("%.17g", v)
  elseif t == "string" then
    out[#out + 1] = jstr(v)
  elseif t == "table" then
    if getmetatable(v) ~= EMPTY_MT and vim.islist(v) then
      out[#out + 1] = "["
      for i, x in ipairs(v) do
        if i > 1 then out[#out + 1] = "," end
        jenc(x, out)
      end
      out[#out + 1] = "]"
    else
      local keys = {}
      for k in pairs(v) do keys[#keys + 1] = k end
      table.sort(keys, key_less)
      out[#out + 1] = "{"
      for i, k in ipairs(keys) do
        if i > 1 then out[#out + 1] = "," end
        out[#out + 1] = jstr(k) .. ":"
        jenc(v[k], out)
      end
      out[#out + 1] = "}"
    end
  end
  return out
end

-- Compact JSON with every object's keys sorted (the way nbformat writes
-- them). Numbers use %.17g, so every value reads back exactly.
function H.json_sorted(v)
  return table.concat(jenc(v, {}))
end

-- The source string split the way nbformat stores it: every piece but the
-- last ends with a newline, and an empty source is no pieces.
function H.lines_of(s)
  local out = {}
  local pos = 1
  while pos <= #s do
    local j = s:find("\n", pos, true)
    if j then
      out[#out + 1] = s:sub(pos, j)
      pos = j + 1
    else
      out[#out + 1] = s:sub(pos)
      break
    end
  end
  return out
end

-- A 4x4 PNG as base64, from tests/lib/outputs/png_fixture.lua (no whitespace in it).
function H.png_b64(w, h, seed)
  return vim.base64.encode(require("png_fixture")(w, h, seed))
end
H.PNG4 = H.png_b64(4, 4, 1)

-- The notebook of plan section 10, as the Lua model the editor holds (source
-- strings, nil or vim.NIL for a null execution_count, plain tables for
-- empty arrays and vim.empty_dict() for empty objects).
function H.fixture_model()
  local png = H.PNG4
  return {
    nbformat = 4,
    nbformat_minor = 4,
    metadata = {
      kernelspec = { display_name = "Python 3", language = "python", name = "python3" },
      language_info = { name = "python" },
      -- n holds numbers the editor's msgpack encoder writes wrong.
      custom = {
        b = 2, a = { 1, { z = 1, y = "\u{e9}\u{1F642}" } }, f = 0.5,
        n = { big = -4294967297, small = -129 },
      },
      widgets = {
        ["application/vnd.jupyter.widget-state+json"] = {
          state = vim.empty_dict(), version_major = 2, version_minor = 0,
        },
      },
    },
    cells = {
      {
        cell_type = "markdown", id = "md",
        source = "# Title\n\nSome *text* ![dot](data:image/png;base64," .. png .. ")\nend",
        metadata = { tags = { "intro" } },
        attachments = { ["a.png"] = { ["image/png"] = png } },
      },
      {
        cell_type = "code", id = "c1", source = "x = 41\nprint('ran', x)", execution_count = 3,
        outputs = { { output_type = "stream", name = "stdout", text = { "ran 41\n" } } },
        metadata = {
          execution = {
            ["iopub.execute_input"] = "2026-01-01T00:00:00.000Z",
            ["shell.execute_reply"] = "2026-01-01T00:00:00.250Z",
          },
          tags = {},
        },
      },
      {
        cell_type = "code", id = "c2", source = "y = 2", execution_count = vim.NIL,
        outputs = {}, metadata = vim.empty_dict(),
      },
      {
        cell_type = "code", id = "c3", source = "print('third')", execution_count = 4,
        metadata = vim.empty_dict(),
        outputs = {
          {
            output_type = "execute_result", execution_count = 4,
            data = { ["text/plain"] = { "line 1\n", "line 2" }, ["image/png"] = png },
            metadata = { ["image/png"] = { width = 4 } },
          },
          { output_type = "display_data", data = { ["text/plain"] = "d" }, metadata = vim.empty_dict() },
          { output_type = "error", ename = "E", evalue = "v", traceback = { "\27[31mErr\27[0m" } },
        },
      },
      {
        cell_type = "code", id = "probe", source = "print('x' in globals())",
        execution_count = vim.NIL, outputs = {}, metadata = vim.empty_dict(),
      },
      {
        cell_type = "code", id = "slow", source = "import time\nprint('a', flush=True)\ntime.sleep(30)",
        execution_count = vim.NIL, outputs = {}, metadata = vim.empty_dict(),
      },
      { cell_type = "raw", id = "r1", source = "raw text", metadata = { format = "text/plain" } },
    },
  }
end

-- The file form of a model: sources as line arrays, as a file stores them.
function H.file_form(model)
  local f = {}
  for k, v in pairs(model) do f[k] = v end
  f.cells = {}
  for i, c in ipairs(model.cells) do
    local cc = {}
    for k, v in pairs(c) do cc[k] = v end
    if type(cc.source) == "string" then cc.source = H.lines_of(cc.source) end
    f.cells[i] = cc
  end
  return f
end

-- The fixture model with one saved widget model and an output that shows it:
-- an IntSliderModel `w1` (value 7) in the notebook's widget state, shown by a
-- widget-view output on c2. Small non-negative integers only, so a save writes
-- the entry back unchanged. Returns the model.
function H.with_widget(model)
  local key = "application/vnd.jupyter.widget-state+json"
  model.metadata.widgets[key].state = {
    w1 = {
      model_name = "IntSliderModel",
      model_module = "@jupyter-widgets/controls",
      model_module_version = "2.0.0",
      state = { description = "n", max = 10, min = 0, value = 7 },
    },
  }
  for _, c in ipairs(model.cells) do
    if c.id == "c2" then
      c.outputs = {
        {
          output_type = "display_data",
          data = {
            ["application/vnd.jupyter.widget-view+json"] = {
              model_id = "w1", version_major = 2, version_minor = 0,
            },
            ["text/plain"] = "IntSlider(value=7)",
          },
          metadata = vim.empty_dict(),
        },
      }
    end
  end
  return model
end

-- Writes the fixture to `path` and returns its Lua model (the expected values).
-- opts.widget: the variant with a saved widget model (H.with_widget).
function H.fixture(path, opts)
  local model = H.fixture_model()
  if opts and opts.widget then model = H.with_widget(model) end
  local f = assert(io.open(path, "wb"))
  f:write(H.json_sorted(H.file_form(model)))
  f:close()
  return model
end

-- The absolute path of the forms notebook (tests/fixtures/restart/forms.ipynb),
-- found from this helper's own path so it works from any working directory.
-- It holds what an editor's copy cannot: keys out of sorted order, integral
-- floats, image data with a newline or split into a list, empty arrays and
-- empty objects.
function H.forms_path()
  local here = debug.getinfo(1, "S").source:sub(2)
  local root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(here, ":p")))))
  return root .. "/tests/fixtures/restart/forms.ipynb"
end

-- Copies the file src to dst, byte for byte. Returns dst.
function H.copy_file(src, dst)
  local f = assert(io.open(src, "rb"))
  local data = f:read("*a")
  f:close()
  local o = assert(io.open(dst, "wb"))
  o:write(data)
  o:close()
  return dst
end

-- Writes the forms notebook to dst the way an older Jupyter or Colab writes
-- one: no cell ids (nbformat 4.0 to 4.4 have none). Everything else is the
-- fixture's own text. Returns dst.
function H.copy_forms_noids(dst)
  local f = assert(io.open(H.forms_path(), "rb"))
  local text = f:read("*a")
  f:close()
  local n
  text, n = text:gsub('\n[ \t]*"id": "[^"]*",', "")
  assert(n == 6, "the forms notebook has 6 cell ids, found " .. n)
  text, n = text:gsub('"nbformat_minor": 5', '"nbformat_minor": 4')
  assert(n == 1, "the forms notebook has one nbformat_minor")
  local o = assert(io.open(dst, "wb"))
  o:write(text)
  o:close()
  return dst
end

-- Writes the forms notebook to dst with the id of its second cell (f2)
-- replaced by the id of its first cell (f1): a file whose cells repeat an id,
-- as a notebook made by copying a cell in an editor that keeps its id can.
-- Everything else is the fixture's own text. Returns dst.
function H.copy_forms_repeated_id(dst)
  local f = assert(io.open(H.forms_path(), "rb"))
  local text = f:read("*a")
  f:close()
  local n
  text, n = text:gsub('"id": "f2"', '"id": "f1"')
  assert(n == 1, "the forms notebook has one cell id f2, found " .. n)
  local o = assert(io.open(dst, "wb"))
  o:write(text)
  o:close()
  return dst
end

-- Replaces vim.notify. Returns the list of { msg, level } and the function
-- that puts the original back.
function H.capture_notify()
  local list = {}
  local orig = vim.notify
  -- The editor fits its own lines to Neovim's message area, and tells Neovim's
  -- own vim.notify by the source of its function (J._own_notify: a notifier
  -- plugin gets the whole line). The recorder is made from a chunk named as
  -- that source is, so a check reads the line a user of Neovim's own would see;
  -- a spec that wants a notifier of another kind sets a function of its own.
  local info = type(orig) == "function" and debug.getinfo(orig, "S") or nil
  local make = load([[
    local list = ...
    return function(msg, level)
      list[#list + 1] = { msg = tostring(msg), level = level }
    end
  ]], info and info.source or "=capture_notify")
  vim.notify = make(list)
  return list, function() vim.notify = orig end
end

-- Waits up to ms for pred (processing events meanwhile). Without pred it
-- waits the full time. Returns whether pred held.
function H.wait(ms, pred)
  if pred then return vim.wait(ms, pred, 10) end
  vim.wait(ms)
  return true
end

function H.read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- The cell with this id in a notebook, or nil.
function H.cell(nb, id)
  return (nb:get_cell(id))
end

-- Runs cell `idx` (1-based) of the notebook in buf through the editor's own
-- run path, waits until a new run of it is idle, then 250 ms for the output
-- sync. Returns whether the run finished in time.
function H.run(J, buf, idx, timeout_ms)
  local nb = require("jupynvim.notebook").get(buf)
  local cell = nb.cells[idx]
  local function started()
    local st = nb.cell_state[cell.id]
    return st and st.started_ns
  end
  local before = started()
  local r = require("jupynvim.notebook.cellmode").ranges(buf)[idx]
  vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
  J.run_cell(buf)
  local done = H.wait(timeout_ms or 15000, function()
    local st = nb.cell_state[cell.id]
    return st ~= nil and st.exec_state == "idle" and st.started_ns ~= nil and st.started_ns ~= before
  end)
  H.wait(250)
  return done
end

-- The kernel python for specs that start a kernel: the run's kernel python
-- when the run set one, else python3 on the path.
function H.kernel_python()
  return vim.env.JUPYNVIM_TEST_PYTHON or vim.env.JNV_KERNEL_PYTHON or vim.fn.exepath("python3")
end

-- Points the editor's TTY at a file in `dir`, so kitty output from a headless
-- spec never reaches a terminal the person is using, and keeps the state
-- directory inside `dir`.
function H.setup_env(dir)
  vim.fn.mkdir(dir .. "/state", "p")
  local tty = dir .. "/tty"
  local f = assert(io.open(tty, "w"))
  f:close()
  vim.env.JUPYNVIM_TTY = tty
  vim.env.XDG_STATE_HOME = dir .. "/state"
end

-- Counts RPC.spawn calls. `intercept(client, n)`, when set, runs on each new
-- client right after it is spawned (before the editor uses it).
function H.spawn_counter(RPC)
  local c = { n = 0, clients = {}, intercept = nil }
  local orig = RPC.spawn
  RPC.spawn = function(opts)
    c.n = c.n + 1
    local client = orig(opts)
    c.clients[#c.clients + 1] = client
    if c.intercept then c.intercept(client, c.n) end
    return client
  end
  c.restore = function() RPC.spawn = orig end
  return c
end

local function same_process(k)
  local now = vim.trim(vim.fn.system({ "ps", "-o", "lstart=", "-p", tostring(k.pid) }))
  return now ~= "" and now == k.lstart
end

-- The state letter of one line of /proc/<pid>/task/<tid>/stat ("tid (comm) S ..."; a comm can hold ") X" itself, so
-- the letter after the last ") " is the state), or nil.
function H.proc_state(line)
  return type(line) == "string" and line:match("^.*%) (%a) ") or nil
end

-- Is every thread of process pid stopped? On Linux each /proc/<pid>/task/<tid>/stat in state T (stopped) or t (traced);
-- elsewhere ps's state of the process, which macOS gives as T once a SIGSTOP suspended the task, all of it at once.
function H.stopped(pid)
  local tasks = vim.fn.glob("/proc/" .. pid .. "/task/*/stat", true, true)
  if #tasks > 0 then
    for _, f in ipairs(tasks) do
      local st = H.proc_state(H.read(f))
      -- (a thread that ended between the listing and the read has no file)
      if st ~= nil and st ~= "T" and st ~= "t" then return false end
    end
    return true
  end
  return (vim.fn.system({ "ps", "-o", "stat=", "-p", tostring(pid) })):match("^%s*T") ~= nil
end

-- SIGSTOP to pid, then a wait of up to ms (5000) until every thread of it is stopped; true when they are. A request
-- written to a backend right after the kill can still be answered on Linux: the kill wakes one thread, which stops the
-- others when it next runs, and until then the thread the request wakes runs on. In a Linux container 6 of 200
-- requests written right after a SIGSTOP were answered, 89 of 200 with the CPUs loaded (none on macOS, which suspends
-- the whole task in the kill); on a loaded ubuntu runner restart_spec J3's replace_cells and restart_guard2_spec G49e's
-- fs_write were answered so.
-- With opts.no_loop the wait runs no event of the loop (for a caller that stands in for a call answered without it).
function H.sigstop(pid, ms, opts)
  vim.uv.kill(pid, "sigstop")
  if not (opts and opts.no_loop) then return H.wait(ms or 5000, function() return H.stopped(pid) end) end
  local t_end = vim.uv.hrtime() + (ms or 5000) * 1e6
  while not H.stopped(pid) do
    if vim.uv.hrtime() > t_end then return false end
    vim.uv.sleep(2)
  end
  return true
end

-- The ipykernel processes a backend started, recorded with their start time
-- (so a reused pid is never mistaken for the same process).
function H.kernel_pids(core_pid)
  local kernels = {}
  for _, line in ipairs(vim.fn.systemlist({ "pgrep", "-P", tostring(core_pid) })) do
    local pid = tonumber(line)
    if pid then
      local cmd = vim.fn.system({ "ps", "-o", "command=", "-p", tostring(pid) })
      if cmd:find("ipykernel", 1, true) then
        kernels[#kernels + 1] = {
          pid = pid,
          lstart = vim.trim(vim.fn.system({ "ps", "-o", "lstart=", "-p", tostring(pid) })),
        }
      end
    end
  end
  return kernels
end

-- Prints whether any recorded kernel is still the same process, then stops
-- each of those (SIGTERM, 3 s, then SIGKILL). Returns how many were running.
function H.stop_orphans(list)
  local still = {}
  for _, k in ipairs(list) do
    if same_process(k) then still[#still + 1] = k end
  end
  io.write("old kernel still running after the crash: " .. (#still > 0 and "yes" or "no") .. "\n")
  for _, k in ipairs(still) do
    vim.uv.kill(k.pid, 15)
    if not H.wait(3000, function() return not same_process(k) end) then
      vim.uv.kill(k.pid, 9)
      H.wait(1000, function() return not same_process(k) end)
    end
  end
  return #still
end

-- A restart spec runs whole, or as one part of it: the cases from the first
-- one whose first word is JNV_RESTART_FROM (unset: from the first case) up to,
-- and not including, the first case after it whose first word is
-- JNV_RESTART_BEFORE (unset: to the last case). tests/run_all.sh runs each
-- long spec as parts whose boundary words come from one ordered list, so the
-- parts take every case exactly once and each part has the whole room of the
-- suite's hang guard. JNV_RESTART_LIST=1 prints "case <name>" for every case
-- the run would take and runs none of them.
--   local part = H.part()
--   part.takes(name)   once per case, in order: true when the case runs
--   part.timed(name, t0)  after the case: prints its time
--   part.report(chk)   at the spec's end: the part's line, and a failed check
--                      for a boundary word no case has
function H.part()
  local function env(k)
    local v = vim.env[k]
    if v and vim.trim(v) ~= "" then return vim.trim(v) end
  end
  local function load1()
    local l = vim.uv.loadavg()
    return l
  end
  local from, before = env("JNV_RESTART_FROM"), env("JNV_RESTART_BEFORE")
  local list = vim.env.JNV_RESTART_LIST == "1"
  local p = { from = from, before = before, list = list, n = 0, started = from == nil, ended = false,
    early = false, t0 = vim.uv.hrtime(), load0 = load1() }
  function p.takes(name)
    local w = name:match("^%S+")
    if p.ended then return false end
    if not p.started then
      if before and w == before then p.early = true end
      if w ~= from then return false end
      p.started = true
    elseif before and w == before then
      p.ended = true
      return false
    end
    p.n = p.n + 1
    if list then
      io.write("case " .. name .. "\n")
      return false
    end
    return true
  end
  function p.timed(name, t0)
    io.write(("  .. time %s %.1f s\n"):format(name:match("^%S+"), (vim.uv.hrtime() - t0) / 1e9))
    io.stdout:flush()
  end
  function p.report(chk)
    if from then
      chk(("part: a case named %s starts it"):format(from), p.started)
    end
    if before then
      chk(("part: a case named %s ends it, after %s"):format(before, from or "the first case"),
        p.ended and not p.early, p.early and "it comes first" or "no such case after the start")
    end
    io.write(("  .. part %s to %s: %d cases, %.0f s, 1-minute load %.1f to %.1f\n"):format(
      from or "start", before or "end", p.n, (vim.uv.hrtime() - p.t0) / 1e9, p.load0, load1()))
    io.stdout:flush()
  end
  return p
end

return H
