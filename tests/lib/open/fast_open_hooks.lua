-- The measurement hooks of the fast-open timing harness
-- (tests/screen/open/fast_open_screen.sh). A real Neovim in a pane of the
-- private tmux server loads this file, from the minimal init
-- (tests/fixtures/fast_open/init.lua) or, for the LazyVim fixture, from its
-- options.lua (the JNV_FASTOPEN_HOOKS contract of tests/lib/open/lazyvim.sh).
-- It returns H:
--
--   H.on_lazyload(name)  makes the marks and the BufReadCmd that starts the
--                        window now (before the plugin's own autocmds exist,
--                        so it runs first), and installs the wraps when the
--                        plugin `name` has loaded (User LazyLoad, which
--                        lazy.nvim sends from a scheduled function) or, when
--                        it is loaded and the wraps are not in yet, at the
--                        first read of a notebook: the open that read hands
--                        on runs at the first SafeState, before what lazy.nvim
--                        scheduled, and must find the wraps in
--   H.after_setup()      installs the wraps at once (an init with no plugin
--                        manager calls it after setup)
--
-- Marks go to the file $JNV_FASTOPEN_MARKS names, one "<name> <epoch seconds>
-- <text>" line each (gettimeofday, the clock the harness's t0 is read from):
--
--   bufreadcmd   the BufReadCmd of a *.ipynb, the start of the window
--   open_call    the call of jupynvim.open
--   open_return  its return, the end of the window
--   ready        jupynvim._kernel_became_ready: the kernel answered kernel_info
--                (it is idle), the moment `kernel ready` means
--   vimenter, verylazy   VimEnter and the User VeryLazy lazy.nvim sends
--   hook_error   a wrap that could not be installed (the harness fails on it)
--
-- The trace ($JNV_FASTOPEN_TRACE, JSON, written at VimLeavePre) records, for
-- every call of jupynvim's and of the [C] frames Neovim's own runtime makes
-- (listed, never judged), with `win` true when it started inside the window
-- (from the BufReadCmd to the return of jupynvim.open):
--
--   waits  vim.wait (with its fast_only argument), vim.fn.system,
--          vim.fn.systemlist, vim.fn.jobwait (a system call of an
--          interpreter run as `python -c` is marked probe)
--   procs  vim.system (and, when the process was waited for, where and when
--          :wait() was called); an interpreter run as `python -c` is marked
--          probe (the site-packages probe goes through pcall, a [C] frame)
--   rpc    each Client call, call_sync and call_blocking with a summary of its
--          params (has_start: the open carries a start_kernel, tty, remote)
--
-- A call is jupynvim's when the first frame above it that is not under
-- $VIMRUNTIME/lua/ lies in lua/jupynvim/; a [C] frame ends the walk, so what
-- Neovim's own runtime does (its has('python3') probe under filetype) is
-- listed and not judged (tests/spec/open/fast_open_spec.lua has the same rule).
--
-- JNV_FASTOPEN_INJECT=paint:MS makes that BufReadCmd sleep MS ms (a slow
-- open: the harness must fail its paint and ready limits on it).
local H = {}

local uv = vim.uv
local MARKS = vim.env.JNV_FASTOPEN_MARKS
local TRACE = vim.env.JNV_FASTOPEN_TRACE
local VIMRT = (vim.env.VIMRUNTIME or "") .. "/lua/"

local S = {
  begun = false,
  installed = false,
  client_wrapped = false,
  win = false,
  read_t = nil,
  ret_t = nil,
  waits = {},
  procs = {},
  rpc = {},
  other = { wait = 0, proc = 0 },
}

local function now()
  local s, us = uv.gettimeofday()
  return s + us / 1e6
end

local function mark(name, text)
  if not MARKS or MARKS == "" then return end
  local f = io.open(MARKS, "a")
  if not f then return end
  f:write(string.format("%s %.6f %s\n", name, now(), text or ""))
  f:close()
end

-- who called: "jupynvim", "other" (Neovim's runtime, another plugin) or "C",
-- and where. Called directly by a wrapper, so level 3 is the wrapper's caller.
local function who()
  local lvl = 3
  while true do
    local info = debug.getinfo(lvl, "Sl")
    if not info then return "other", "?" end
    if info.what == "C" then return "C", "[C]" end
    local src = info.source or ""
    local path = src:sub(1, 1) == "@" and src:sub(2) or src
    if not (VIMRT ~= "/lua/" and path:find(VIMRT, 1, true) == 1) then
      local where = path:gsub("^.*/lua/jupynvim/", "lua/jupynvim/") .. ":" .. tostring(info.currentline)
      return path:find("/lua/jupynvim/", 1, true) and "jupynvim" or "other", where
    end
    lvl = lvl + 1
  end
end

-- a command, shortened for the trace
local function cmd_brief(cmd)
  if type(cmd) == "table" then
    local out = {}
    for i = 1, math.min(#cmd, 12) do
      local a = tostring(cmd[i])
      out[i] = #a > 200 and (a:sub(1, 200) .. "...") or a
    end
    return out
  end
  local s = tostring(cmd)
  return #s > 200 and (s:sub(1, 200) .. "...") or s
end

local function params_brief(method, params)
  local p = type(params) == "table" and params or {}
  local keys = {}
  for k in pairs(p) do keys[#keys + 1] = tostring(k) end
  table.sort(keys)
  local out = { keys = keys }
  if method == "open" then out.has_start = p.start_kernel ~= nil end
  if method == "kitty_attach" then
    out.tty = p.tty
    out.remote = p.remote
  end
  return out
end

local function is_interpreter_probe(cmd)
  if type(cmd) ~= "table" then return false end
  local exe = tostring(cmd[1] or "")
  local base = exe:match("([^/]+)$") or exe
  -- the interpreter followed by -c: the probe of its site-packages. Neovim's own python
  -- provider check runs `python3 -W ignore -c` and is not it.
  return base:find("^python") ~= nil and cmd[2] == "-c"
end

local function install()
  if S.installed then return end
  S.installed = true
  local J = require("jupynvim")
  local RPC = require("jupynvim.rpc")

  -- the window and the marks of the open
  local real_open = J.open
  if type(real_open) == "function" then
    J.open = function(...)
      mark("open_call")
      local r = vim.F.pack_len(real_open(...))
      if S.win then
        S.win = false
        S.ret_t = now()
      end
      mark("open_return")
      return vim.F.unpack_len(r)
    end
  else
    mark("hook_error", "jupynvim.open is not a function")
  end
  local real_ready = J._kernel_became_ready
  if type(real_ready) == "function" then
    J._kernel_became_ready = function(nb, p)
      mark("ready", string.format("%s %s", tostring(nb and nb.kernel_id), tostring(type(p) == "table" and p.idle_ms or "?")))
      return real_ready(nb, p)
    end
  else
    mark("hook_error", "jupynvim._kernel_became_ready is not a function")
  end

  -- vim.wait and the synchronous process calls
  local real_wait = vim.wait
  vim.wait = function(...)
    local kind, where = who()
    local t, t0 = now(), uv.hrtime()
    local r = vim.F.pack_len(real_wait(...))
    if kind == "other" then
      S.other.wait = S.other.wait + 1
    else
      S.waits[#S.waits + 1] = {
        via = "vim.wait", who = kind, where = where, t = t, win = S.win,
        fast_only = (select(4, ...)) and true or false, ms = (uv.hrtime() - t0) / 1e6,
      }
    end
    return vim.F.unpack_len(r)
  end
  for _, name in ipairs({ "system", "systemlist", "jobwait" }) do
    local orig = vim.fn[name]
    vim.fn[name] = function(...)
      local kind, where = who()
      local t, t0 = now(), uv.hrtime()
      local r = vim.F.pack_len(orig(...))
      if kind == "other" then
        S.other.proc = S.other.proc + 1
      else
        S.waits[#S.waits + 1] = {
          via = "vim.fn." .. name, who = kind, where = where, t = t, win = S.win,
          cmd = name ~= "jobwait" and cmd_brief((...)) or nil, ms = (uv.hrtime() - t0) / 1e6,
          probe = name ~= "jobwait" and is_interpreter_probe((...)) or false,
        }
      end
      return vim.F.unpack_len(r)
    end
  end

  -- every process started through vim.system, and its :wait()
  local real_system = vim.system
  vim.system = function(cmd, opts, on_exit)
    local kind, where = who()
    local probe = is_interpreter_probe(cmd)
    local obj = real_system(cmd, opts, on_exit)
    if kind == "other" then
      S.other.proc = S.other.proc + 1
      return obj
    end
    local rec = { via = "vim.system", who = kind, where = where, t = now(), win = S.win, cmd = cmd_brief(cmd), probe = probe }
    S.procs[#S.procs + 1] = rec
    if kind == "jupynvim" then
      -- judged by who made the process: the caller of :wait() may be a tail
      -- call that has no frame of its own to name
      local real_obj_wait = obj.wait
      obj.wait = function(self, ...)
        rec.waited = { t = now(), win = S.win }
        return real_obj_wait(self, ...)
      end
    end
    return obj
  end

  -- every request the editor sends, with the way it sent it
  local function wrap_client(c)
    if S.client_wrapped or not c then return end
    local Client = getmetatable(c)
    if type(Client) ~= "table" then return end
    S.client_wrapped = true
    for _, via in ipairs({ "call", "call_sync", "call_blocking" }) do
      local orig = Client[via]
      if type(orig) == "function" then
        Client[via] = function(self, method, params, ...)
          local _, where = who()
          local rec = {
            via = via, method = tostring(method), t = now(), win = S.win, where = where,
            params = params_brief(tostring(method), params),
          }
          S.rpc[#S.rpc + 1] = rec
          if via == "call" then return orig(self, method, params, ...) end
          local t0 = uv.hrtime()
          local r = vim.F.pack_len(orig(self, method, params, ...))
          rec.ms = (uv.hrtime() - t0) / 1e6
          return vim.F.unpack_len(r)
        end
      end
    end
  end
  local real_spawn = RPC.spawn
  RPC.spawn = function(o)
    local c = real_spawn(o)
    wrap_client(c)
    return c
  end
end

local function write_trace()
  if not TRACE or TRACE == "" then return end
  local doc = {
    version = 1,
    nvim = tostring(vim.version()),
    window = { read = S.read_t, ret = S.ret_t },
    installed = S.installed,
    client_wrapped = S.client_wrapped,
    waits = S.waits,
    procs = S.procs,
    rpc = S.rpc,
    other = S.other,
  }
  local ok, text = pcall(vim.json.encode, doc)
  if not ok then text = vim.json.encode({ version = 1, error = tostring(text) }) end
  local f = io.open(TRACE, "w")
  if f then
    f:write(text)
    f:close()
  end
end

local function begin()
  if S.begun then return end
  S.begun = true
  local inject_ms
  local inject = vim.env.JNV_FASTOPEN_INJECT
  if inject and inject ~= "" then
    inject_ms = tonumber(inject:match("^paint:(%d+)$"))
  end
  vim.api.nvim_create_autocmd("BufReadCmd", {
    pattern = "*.ipynb",
    callback = function()
      if not S.installed and package.loaded["jupynvim"] then
        local ok, err = pcall(install)
        if not ok then mark("hook_error", "install: " .. tostring(err)) end
      end
      if not S.read_t then S.read_t = now() end
      S.win = true
      mark("bufreadcmd")
      if inject_ms then uv.sleep(inject_ms) end
    end,
  })
  vim.api.nvim_create_autocmd("VimEnter", {
    once = true,
    callback = function() mark("vimenter") end,
  })
  vim.api.nvim_create_autocmd("User", {
    pattern = "VeryLazy",
    once = true,
    callback = function() mark("verylazy") end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    callback = function()
      mark("quit")
      write_trace()
    end,
  })
end

function H.on_lazyload(name)
  begin()
  vim.api.nvim_create_autocmd("User", {
    pattern = "LazyLoad",
    callback = function(ev)
      if ev.data == name then
        local ok, err = pcall(install)
        if not ok then mark("hook_error", "install: " .. tostring(err)) end
      end
    end,
  })
end

function H.after_setup()
  begin()
  local ok, err = pcall(install)
  if not ok then mark("hook_error", "install: " .. tostring(err)) end
end

return H
