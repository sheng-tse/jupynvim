-- A notebook gets every language server the user's configuration names for
-- its filetype, when it opens or as soon as a configuration appears, and the
-- LSP layer arms no timer while it waits (family F7, lua/jupynvim/lsp/init.lua).
--
-- Neovim starts a server for a buffer through its own FileType callback only
-- when the buffer's buftype is empty, and a notebook's is "acwrite", so
-- jupynvim attaches the servers itself (M.attach). It used to look at
-- vim.lsp._enabled_configs once and, when there was none, try again every
-- 200 ms for as long as the notebook lived (a steady wakeup for a user whose
-- servers come from nvim-lspconfig's setup() alone, which registers no
-- vim.lsp.enable config), and a config enabled a moment after the open (the
-- way mason-lspconfig's automatic enable does once its registry is up) was
-- never attached to a notebook that was open already. Now:
--   * M.attach with no enabled config arms nothing;
--   * vim.lsp.enable is wrapped once (M.setup): the original runs, then one
--     vim.schedule attaches every open notebook whose filetype the newly
--     enabled configs name, with only those names;
--   * the legacy framework of nvim-lspconfig is asked too (M.attach): each of
--     its configs with a manager that names the notebook's filetype and has
--     no client on the buffer gets manager:try_add_wrapper(buf), after the
--     lazy.load step that runs its setup(); the clients that makes are
--     bridged at LspAttach like any other foreign client.
-- The legacy framework is a model (tests/fixtures/lsp/legacy/lua/lspconfig/init.lua
-- and lspconfig/configs.lua) of what nvim-lspconfig does today: setup()
-- registers a FileType autocmd, the manager starts the server through
-- vim.lsp.start, and a buffer that is loaded already gets no attach unless
-- setup runs again. Every server is a tests/lib/lsp/fake_server.py process
-- (never in-process).
--
--   A0  a vim.lsp.enable config at the open attaches, bridged, one server
--   A1  a legacy setup()-only config loaded before the open: attached,
--       bridged (the code view), given the Python settings, one server, and
--       zero timers from lua/jupynvim/lsp or _attach_lsp in the next 2 s;
--       the same for a project with no root (single_file_support)
--   A2  a legacy setup() run by lazy.load inside the attach: the client
--       attaches (bridged, one server); a config of another filetype, one
--       never set up and one whose root_dir raises start nothing and do not
--       keep the others from attaching; servers a plugin lazy.nvim loads
--       enables itself (mason-lspconfig) are one process each
--   A3  a second vim.lsp.enable 500 ms after the open attaches to the open
--       notebook (also when none was enabled at the open: nothing is armed
--       until then); a batch of enables in one tick (mason-lspconfig's) is one
--       attach per notebook with all the names; a notebook of another
--       filetype, a disable, a name enabled twice, a wrap made twice and a
--       failing enable; a Julia server enabled after the open starts in the
--       kernel's project; a remote notebook gets its servers on every path,
--       as a local one does
--   A4  a name in lsp_blocklist is attached on no path (enabled at the open,
--       enabled later, legacy through lazy.load, legacy before the open); a
--       local server on a remote buffer is let go of
--   A5  an enabled config and a legacy one together; the same name in both
--   A6  one client of a server per notebook: the enable pass, then the kernel's
--       attach while the first client starts (the row's order); the kernel's
--       attach reaches the one client's settings
--   A7  the kernel's attach first, then the enable pass while the client starts
--   A8  the kernel's attach, or the interpreter, while the first start waits
--       for its root (a root_dir that answers later): one client with it
--   A9  the same for ty and pylsp, two kernel attaches, the legacy framework
--       with the enable pass for one name (both orders), a client stopped
--       while it starts (a new one starts), a Julia and an R server whose
--       probe of the kernel is in flight
--   B4  no config at all: nothing attaches, nothing is armed, nothing is
--       reported; lazy.nvim knowing no language-server plugin is not asked to
--       load one
--
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/attach_spec.lua" -c 'cquit 3'
-- from the repository root, inside tests/lib/suite/test_env.sh.

local ROOT = vim.fn.getcwd()
local BASE_PATH = package.path
package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;./lua/?.lua;./lua/?/init.lua;" .. package.path
vim.opt.runtimepath:prepend(ROOT)
-- The legacy framework the cases run against: the model of tests/fixtures/lsp/legacy, or, to check
-- the model against the real thing by hand, a checkout of nvim-lspconfig named by
-- JNV_ATTACH_REAL_LSPCONFIG (read only: nothing is written there).
local REAL = vim.env.JNV_ATTACH_REAL_LSPCONFIG
local LEGACY_PATH = (REAL and REAL ~= "") and (REAL .. "/lua/?.lua;" .. REAL .. "/lua/?/init.lua;")
  or (ROOT .. "/tests/fixtures/lsp/legacy/lua/?.lua;" .. ROOT .. "/tests/fixtures/lsp/legacy/lua/?/init.lua;")

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end
-- what the plugin and the legacy framework report
local notes = {}
vim.notify = function(msg, level) notes[#notes + 1] = { msg = tostring(msg), level = level } end

local function dump(t) return vim.inspect(t):gsub("%s+", " ") end
local function section(name, fn)
  local ok, err = pcall(fn)
  if not ok then chk(name .. " ran to the end", false, tostring(err)) end
end
local function poll_for(fn, ms)
  local deadline = vim.uv.hrtime() / 1e6 + (ms or 8000)
  while true do
    local v = fn()
    if v then return v end
    if vim.uv.hrtime() / 1e6 > deadline then return false end
    vim.wait(20)
  end
end

-- ── the run's private world ─────────────────────────────────────────────────
local FAKE = ROOT .. "/tests/lib/lsp/fake_server.py"
local CAPS = vim.json.encode({ textDocumentSync = { openClose = true, change = 1 } })
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

-- the kernelspecs of the run (a Julia notebook's kernel), set before the backend starts
local JUPYTER = tmp .. "/jupyter"
vim.fn.mkdir(JUPYTER .. "/kernels", "p")
vim.env.JUPYTER_PATH = JUPYTER .. ((vim.env.JUPYTER_PATH and vim.env.JUPYTER_PATH ~= "") and (":" .. vim.env.JUPYTER_PATH) or "")
vim.env.JULIA_PROJECT, vim.env.JULIA_LOAD_PATH = nil, nil

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local LSP = require("jupynvim.lsp")
-- (a tree with no code view: what a server holds is then never the code view, and those checks fail)
local have_cv, CV = pcall(require, "jupynvim.lsp.codeview")
if not have_cv then CV = { text = function() return nil end } end
J.setup({ log_level = "warn" })
-- The plugin starts no kernel of its own here (E7 and the real-start cases run the real J.start_kernel). What a
-- start marks first stays: a start the open carried is in flight, so a Python server waits for the interpreter
-- its kernel's start names (M._after_paint), as it does for a real one, however late the backend says it.
local function no_start(buf, _, opts)
  local nb = NB.get(buf)
  if nb and type(opts) == "table" and opts.carried then nb.kernel_starting = true end
end
J.start_kernel = no_start
vim.cmd("filetype plugin on")

local function write(path, text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

-- ── servers ─────────────────────────────────────────────────────────────────
local function server_cmd(name, log)
  return { "python3", "-I", FAKE, "--log", log, "--caps", CAPS, "--name", name }
end
local function records(log)
  local out = {}
  local f = io.open(log)
  if not f then return out end
  for line in f:lines() do
    local ok, rec = pcall(vim.json.decode, line)
    if ok and type(rec) == "table" then out[#out + 1] = rec end
  end
  f:close()
  return out
end
-- one header per server process
local function processes(log)
  local n = 0
  for _, r in ipairs(records(log)) do if r.seq == 0 then n = n + 1 end end
  return n
end
local function methods(log, method)
  local out = {}
  for _, r in ipairs(records(log)) do
    if r.dir == "in" and r.msg and r.msg.method == method then out[#out + 1] = r.msg end
  end
  return out
end

-- the language servers of a notebook: its clients but the plugin's own kernel-backed one
local function servers_of(buf)
  local out = {}
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    if c.name ~= "jupynvim_kernel" then out[#out + 1] = c.name end
  end
  return out
end
local function client_of(buf, name)
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf, name = name })) do
    if c.initialized and not c:is_stopped() then return c end
  end
end
local function wait_client(buf, name, ms)
  poll_for(function() return client_of(buf, name) end, ms or 8000)
  return client_of(buf, name)
end
-- what the server holds of the buffer's document
local function held(client, buf)
  local res = client:request_sync("fake/state", {}, 5000, buf)
  if not res or not res.result then return nil end
  return res.result.documents[vim.uri_from_bufnr(buf)]
end
-- the client has the document (its didOpen has arrived)
local function wait_held(buf, name)
  local c = wait_client(buf, name)
  if c then poll_for(function() return held(c, buf) ~= nil end, 5000) end
  return c, c and held(c, buf)
end

-- a server config that is a stand-in process, enabled the way vim.lsp.enable does
local function enabled_config(label, name, o)
  o = o or {}
  local log = tmp .. "/" .. label .. "-" .. name .. ".log"
  vim.lsp.config(name, { cmd = server_cmd(name, log), filetypes = o.filetypes or { "python" }, root_dir = o.root })
  return log
end
-- a server definition of the legacy framework (what a custom server is: configs.name = {...})
local function legacy_config(label, name, o)
  o = o or {}
  local log = tmp .. "/" .. label .. "-" .. name .. ".log"
  local configs = require("lspconfig.configs")
  configs[name] = {
    default_config = {
      cmd = server_cmd(name, log),
      filetypes = o.filetypes or { "python" },
      root_dir = o.root_dir or function(fname) return vim.fs.root(fname, { ".git" }) end,
      single_file_support = true,
    },
  }
  return log
end

-- ── the legacy framework and lazy.nvim, as a case wants them ────────────────
local function drop_legacy()
  for k in pairs(package.loaded) do
    if k == "lspconfig" or k:find("^lspconfig%.") then package.loaded[k] = nil end
  end
  pcall(vim.api.nvim_del_augroup_by_name, "lspconfig")
end
local function legacy_world(on)
  drop_legacy()
  package.path = (on and LEGACY_PATH or "") .. BASE_PATH
  package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;./lua/?.lua;./lua/?/init.lua;" .. package.path
end
-- lazy.nvim as the plugin sees it: it knows `known`, and loading runs `on_load`
local function lazy_world(known, on_load)
  local loads = {}
  package.loaded.lazy = { load = function(o) loads[#loads + 1] = o and o.plugins; if on_load then on_load(o) end end }
  local plugins = {}
  for _, n in ipairs(known) do plugins[n] = {} end
  package.loaded["lazy.core.config"] = { plugins = plugins }
  return loads
end

-- every notebook wiped, every server stopped, nothing enabled, no legacy framework, no lazy.nvim
local function reset()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and NB.get(b) then
      pcall(vim.cmd, "bwipeout! " .. b)
      if NB.get(b) then NB.remove(b) end
    end
  end
  for n in pairs(vim.lsp._enabled_configs) do pcall(vim.lsp.enable, n, false) end
  for _, c in ipairs(vim.lsp.get_clients()) do pcall(c.stop, c, true) end
  vim.wait(1500, function() return #vim.lsp.get_clients() == 0 end, 20)
  legacy_world(false)
  package.loaded.lazy, package.loaded["lazy.core.config"] = nil, nil
  J.config.lsp_blocklist = {}
  notes = {}
end

-- ── notebooks ───────────────────────────────────────────────────────────────
-- an interpreter that prints what backend/probes.lua reads (its sys.path, prefix and user site) after `delay`
-- seconds: a slow one (a conda env) is what lets a server finish starting before the kernel's interpreter is known
local function fake_python(path, delay)
  local json = vim.json.encode({ paths = { "/not/a/package/dir", "/fake/lib/site-packages" },
                                 prefix = vim.fs.dirname(vim.fs.dirname(path)), user_site = vim.NIL })
  write(path, "#!/bin/sh\n" .. (delay and ("sleep " .. delay .. "\n") or "") .. "printf '%s\\n' '" .. json .. "'\n")
  vim.uv.fs_chmod(path, tonumber("755", 8))
end
-- a notebook of a project folder: a root marker and a Python of its own
local function world(label, o)
  o = o or {}
  local D = tmp .. "/" .. label
  local W = { D = D, py = D .. "/nb/.venv/bin/python" }
  fake_python(W.py, o.probe_delay)
  if not o.no_root then vim.fn.mkdir(D .. "/nb/.git", "p") end
  local lang = o.lang or "python"
  W.path = D .. "/nb/" .. (o.file or "n") .. ".ipynb"
  write(W.path, vim.json.encode({
    cells = {
      { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = "x = 1", execution_count = vim.NIL, outputs = {} },
      { cell_type = "markdown", id = "c2", metadata = vim.empty_dict(), source = "# a title" },
      { cell_type = "code", id = "c3", metadata = vim.empty_dict(), source = "y = x + 1", execution_count = vim.NIL, outputs = {} },
    },
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = lang, language = lang, name = lang == "python" and "python3" or lang },
                 language_info = { name = lang } },
  }))
  return W
end
local function open(path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local buf = vim.fn.bufnr(path)
  vim.wait(8000, function() return NB.get(buf) ~= nil and vim.b[buf].jupynvim_filetype ~= nil end, 20)
  return buf
end

-- ── timers ──────────────────────────────────────────────────────────────────
-- Every vim.defer_fn and vim.uv.new_timer the code calls DIRECTLY while fn
-- runs (a timer Neovim's own code arms for itself is not one of ours): `lsp`
-- counts those whose caller is a function of lua/jupynvim/lsp or is named
-- _attach_lsp, `all` every one jupynvim's own code arms, `sites` where.
local function with_timers(fn)
  local seen = { lsp = 0, all = 0, sites = {} }
  local defer_fn, new_timer = vim.defer_fn, vim.uv.new_timer
  local function note(level)
    local info = debug.getinfo(level, "Sln")
    if not info then return end
    local src = info.source or ""
    local ours = src:find("/lua/jupynvim/", 1, true) or src:find("^@lua/jupynvim/")
    if ours or info.name == "_attach_lsp" then
      seen.all = seen.all + 1
      local site = src:gsub("^@", ""):gsub("^.*/lua/jupynvim/", "") .. ":" .. tostring(info.currentline)
      seen.sites[site] = (seen.sites[site] or 0) + 1
      if src:find("jupynvim/lsp/", 1, true) or info.name == "_attach_lsp" then seen.lsp = seen.lsp + 1 end
    end
  end
  vim.defer_fn = function(f, ms)
    note(3)
    return defer_fn(f, ms)
  end
  vim.uv.new_timer = function(...)
    -- the one vim.defer_fn makes for itself is counted above, not here
    local caller = debug.getinfo(2, "S")
    if not (caller and (caller.source or ""):find("vim/_editor.lua", 1, true)) then note(3) end
    return new_timer(...)
  end
  local ok, err = pcall(fn)
  vim.defer_fn, vim.uv.new_timer = defer_fn, new_timer
  if not ok then error(err, 0) end
  return seen
end
local function sites_of(seen) return dump(seen.sites) end

local WINDOW = 2000

-- ═══ A0: a vim.lsp.enable config at the open ════════════════════════════════
io.write("-- A0 enabled at open\n")
section("A0", function()
  reset()
  local w = world("a0")
  local log = enabled_config("a0", "fk_a0", { root = w.D .. "/nb" })
  vim.lsp.enable("fk_a0")
  local buf
  local seen = with_timers(function()
    buf = open(w.path)
    vim.wait(WINDOW)
  end)
  local c, doc = wait_held(buf, "fk_a0")
  chk("A0 the notebook has the client", c ~= nil)
  chk("A0 it is bridged", c ~= nil and c._jnv ~= nil)
  chk("A0 it holds the code view", doc ~= nil and doc.text == CV.text(buf), dump(doc))
  chk("A0 one server process", processes(log) == 1, tostring(processes(log)))
  chk("A0 the LSP layer armed no timer", seen.lsp == 0, tostring(seen.lsp) .. " " .. sites_of(seen))
end)

-- ═══ A1: a legacy setup()-only config loaded before the open ════════════════
io.write("-- A1 legacy setup() before the open\n")
local function a1(label, o)
  reset()
  legacy_world(true)
  local w = world(label, o)
  local log = legacy_config(label, "pylsp", {})
  require("lspconfig").pylsp.setup({})
  chk(label .. " nothing is enabled through vim.lsp.enable", next(vim.lsp._enabled_configs) == nil)
  chk(label .. " the config has a manager and no server yet", require("lspconfig.configs").pylsp.manager ~= nil and processes(log) == 0)
  local buf
  local seen = with_timers(function()
    buf = open(w.path)
    vim.wait(WINDOW)
  end)
  local c, doc = wait_held(buf, "pylsp")
  chk(label .. " the notebook has its client", c ~= nil)
  chk(label .. " it is bridged", c ~= nil and c._jnv ~= nil)
  chk(label .. " it holds the code view, not the notebook's rows",
      doc ~= nil and doc.text == CV.text(buf) and not doc.text:find("a title", 1, true) and doc.text:find("y = x + 1", 1, true) ~= nil,
      dump(doc))
  -- a server the legacy framework started is told the kernel's interpreter once it is attached (LspAttach),
  -- a moment after its document is open: the server's log is read when that arrives
  poll_for(function() return #methods(log, "workspace/didChangeConfiguration") > 0 end, 4000)
  local dc = methods(log, "workspace/didChangeConfiguration")
  local pushed = dc[#dc] and dc[#dc].params and dc[#dc].params.settings
  if type(pushed) ~= "table" then pushed = {} end
  local jedi = ((pushed.pylsp or {}).plugins or {}).jedi or {}
  chk(label .. " it was given the kernel's Python settings", jedi.environment == w.py, dump(dc))
  chk(label .. " one server process", processes(log) == 1, tostring(processes(log)))
  chk(label .. " one client of that name on the notebook", #vim.lsp.get_clients({ bufnr = buf, name = "pylsp" }) == 1)
  chk(label .. " the LSP layer armed no timer in the next 2 s (BASE: about ten)", seen.lsp == 0, tostring(seen.lsp) .. " " .. sites_of(seen))
end
section("A1", function() a1("a1") end)
section("A1 single file", function() a1("a1s", { no_root = true }) end)
-- the server the legacy framework started at the open is attached long before a slow interpreter's probe is
-- done: the kernel's interpreter reaches it when the probe is (lsp.attach), none is sent before
section("A1 slow interpreter", function() a1("a1d", { probe_delay = 1.2 }) end)

-- ═══ A2: a legacy setup() run by lazy.load inside the attach ════════════════
io.write("-- A2 legacy setup() run by lazy.load\n")
section("A2", function()
  reset()
  legacy_world(true)
  local w = world("a2")
  local logs = {}
  local loads = lazy_world({ "nvim-lspconfig", "some-other-plugin" }, function()
    logs.main = legacy_config("a2", "fk_a2", {})
    logs.other = legacy_config("a2", "fk_a2_julia", { filetypes = { "julia" } })
    logs.unset = legacy_config("a2", "fk_a2_unset", {})
    logs.boom = legacy_config("a2", "fk_a2_boom", { root_dir = function() error("a root_dir that fails") end })
    local lc = require("lspconfig")
    lc.fk_a2.setup({})
    lc.fk_a2_julia.setup({})
    lc.fk_a2_boom.setup({})
    lc.fk_a2_unset.name = "never set up"
  end)
  chk("A2 lspconfig is not loaded before the open", package.loaded["lspconfig.configs"] == nil)
  local buf
  local seen = with_timers(function()
    buf = open(w.path)
    vim.wait(WINDOW)
  end)
  chk("A2 lazy.load asked for nvim-lspconfig only (the plugin lazy.nvim knows)", #loads == 1 and vim.deep_equal(loads[1], { "nvim-lspconfig" }), dump(loads))
  local c, doc = wait_held(buf, "fk_a2")
  chk("A2 the client attaches", c ~= nil)
  chk("A2 it is bridged", c ~= nil and c._jnv ~= nil)
  chk("A2 it holds the code view", doc ~= nil and doc.text == CV.text(buf), dump(doc))
  chk("A2 one server process", processes(logs.main) == 1, tostring(processes(logs.main)))
  chk("A2 a config of another filetype starts nothing", processes(logs.other) == 0)
  chk("A2 a config that was never set up starts nothing", processes(logs.unset) == 0)
  chk("A2 a root_dir that raises starts nothing and keeps the others", processes(logs.boom) == 0)
  chk("A2 the LSP layer armed no timer", seen.lsp == 0, tostring(seen.lsp) .. " " .. sites_of(seen))
end)

-- what mason-lspconfig does when lazy.nvim loads it inside the attach: one
-- vim.lsp.enable per installed server, in a loop, for servers a Python notebook
-- names. Each is started by the attach that is running; the pass the wrapper
-- schedules finds it there, still starting, and starts no second one (a Python
-- server is reused only once it is bridged, so a second start would be another
-- server).
section("A2 enabled by a plugin lazy.nvim loads (mason-lspconfig)", function()
  reset()
  local w = world("a2m")
  local logs = {
    pyright = enabled_config("a2m", "pyright", { root = w.D .. "/nb" }),
    pylsp = enabled_config("a2m", "pylsp", { root = w.D .. "/nb" }),
  }
  local loads = lazy_world({ "mason-lspconfig.nvim", "mason.nvim" }, function()
    for _, n in ipairs({ "pyright", "pylsp" }) do vim.lsp.enable(n) end
  end)
  local buf = open(w.path)
  local cp, dp = wait_held(buf, "pyright")
  local cl, dl = wait_held(buf, "pylsp")
  vim.wait(800)
  chk("A2 mason: lazy.load ran once with the plugins lazy.nvim knows", #loads == 1 and vim.deep_equal(loads[1], { "mason-lspconfig.nvim", "mason.nvim" }), dump(loads))
  chk("A2 mason: both servers attach, bridged, the code view",
      cp ~= nil and cp._jnv ~= nil and cl ~= nil and cl._jnv ~= nil and dp ~= nil and dl ~= nil
        and dp.text == CV.text(buf) and dl.text == CV.text(buf), dump({ dp, dl }))
  chk("A2 mason: one process each (the scheduled pass starts nothing more)",
      processes(logs.pyright) == 1 and processes(logs.pylsp) == 1, dump({ processes(logs.pyright), processes(logs.pylsp) }))
  chk("A2 mason: one client of each name on the notebook",
      #vim.lsp.get_clients({ bufnr = buf, name = "pyright" }) == 1 and #vim.lsp.get_clients({ bufnr = buf, name = "pylsp" }) == 1)
end)

-- ═══ A3: a config enabled after the open ════════════════════════════════════
io.write("-- A3 vim.lsp.enable after the open\n")
section("A3", function()
  reset()
  local w = world("a3")
  local la = enabled_config("a3", "fk_a3a", { root = w.D .. "/nb" })
  local lb = enabled_config("a3", "fk_a3b", { root = w.D .. "/nb" })
  vim.lsp.enable("fk_a3a")
  local buf, seen
  seen = with_timers(function()
    buf = open(w.path)
    wait_held(buf, "fk_a3a")
    vim.wait(500)
    vim.lsp.enable("fk_a3b")
    vim.wait(WINDOW)
  end)
  local ca = wait_held(buf, "fk_a3a")
  local cb, doc = wait_held(buf, "fk_a3b")
  chk("A3 the first config is attached", ca ~= nil and ca._jnv ~= nil)
  chk("A3 the second, enabled 500 ms after the open, attaches to the open notebook (BASE: never)", cb ~= nil)
  chk("A3 it is bridged and holds the code view", cb ~= nil and cb._jnv ~= nil and doc ~= nil and doc.text == CV.text(buf), dump(doc))
  chk("A3 one server process for each", processes(la) == 1 and processes(lb) == 1, dump({ processes(la), processes(lb) }))
  chk("A3 the LSP layer armed no timer", seen.lsp == 0, tostring(seen.lsp) .. " " .. sites_of(seen))
end)

section("A3 none at the open", function()
  reset()
  local w = world("a3n")
  local log = enabled_config("a3n", "fk_a3n", { root = w.D .. "/nb" })
  local buf
  local seen = with_timers(function()
    buf = open(w.path)
    vim.wait(WINDOW)
  end)
  chk("A3 none at the open: nothing is armed in the next 2 s (BASE: about ten)", seen.lsp == 0, tostring(seen.lsp) .. " " .. sites_of(seen))
  chk("A3 none at the open: no client, no server", #servers_of(buf) == 0 and processes(log) == 0, dump(servers_of(buf)))
  vim.lsp.enable("fk_a3n")
  local c, doc = wait_held(buf, "fk_a3n")
  chk("A3 none at the open: enabled later, it attaches to the open notebook (BASE: never)", c ~= nil and c._jnv ~= nil)
  chk("A3 none at the open: it holds the code view", doc ~= nil and doc.text == CV.text(buf), dump(doc))
  chk("A3 none at the open: one server process", processes(log) == 1, tostring(processes(log)))
end)

section("A3 a batch of enables", function()
  reset()
  local w1 = world("a3b1", { file = "one" })
  local w2 = world("a3b2", { file = "two" })
  local wj = world("a3bj", { file = "jl", lang = "julia" })
  local names = { "fk_a3x", "fk_a3y", "fk_a3z" }
  local logs = {}
  for _, n in ipairs(names) do logs[n] = enabled_config("a3b", n, { root = w1.D .. "/nb" }) end
  local calls = {}
  local attach = LSP.attach
  LSP.attach = function(buf, ft, py, extra, only)
    calls[#calls + 1] = { buf = buf, ft = ft, only = only and vim.tbl_keys(only) or nil }
    return attach(buf, ft, py, extra, only)
  end
  local buf1, buf2, bufj = open(w1.path), open(w2.path), open(wj.path)
  -- A Python notebook is attached once the first frame is out, its kernel's start has named the interpreter
  -- and that interpreter's site directories are known (M._after_paint), a moment after the open: the batch
  -- below is what a configuration enables after that.
  local function opened_attach()
    local seen = {}
    for _, call in ipairs(calls) do if not call.only then seen[call.buf] = true end end
    return seen[buf1] and seen[buf2] and seen[bufj]
  end
  chk("A3 a batch: the open's own attach of each notebook has run", poll_for(opened_attach, 20000))
  -- a .py file is no notebook: a flush leaves it alone
  vim.cmd("edit " .. vim.fn.fnameescape(tmp .. "/plain.py"))
  local plain = vim.api.nvim_get_current_buf()
  calls = {}
  -- what mason-lspconfig does once its registry is up: one enable per installed server, in one tick
  for _, n in ipairs(names) do vim.lsp.enable(n) end
  vim.wait(300)
  LSP.attach = attach
  local per_buf = {}
  for _, call in ipairs(calls) do
    per_buf[call.buf] = (per_buf[call.buf] or 0) + 1
    table.sort(call.only or {})
  end
  chk("A3 a batch: each open notebook of the filetype is attached once, the julia one and the .py file never",
      per_buf[buf1] == 1 and per_buf[buf2] == 1 and per_buf[bufj] == nil and per_buf[plain] == nil, dump(calls))
  chk("A3 a batch: with every name of the batch and no other",
      #calls >= 1 and vim.deep_equal(calls[1].only, { "fk_a3x", "fk_a3y", "fk_a3z" }), dump(calls))
  for _, n in ipairs(names) do
    for _, b in ipairs({ buf1, buf2 }) do
      local c, doc = wait_held(b, n)
      chk(("A3 a batch: %s attached to notebook %d, bridged, the code view"):format(n, b),
          c ~= nil and c._jnv ~= nil and doc ~= nil and doc.text == CV.text(b), dump(doc))
    end
    chk("A3 a batch: " .. n .. " is one server process (two notebooks share it)", processes(logs[n]) == 1, tostring(processes(logs[n])))
    chk("A3 a batch: " .. n .. " is not on the julia notebook", client_of(bufj, n) == nil)
  end
  -- a name enabled twice starts no second server
  local before = #calls
  vim.lsp.enable("fk_a3x")
  vim.wait(500)
  chk("A3 a name enabled again starts no second server", processes(logs.fk_a3x) == 1, tostring(processes(logs.fk_a3x)))
  chk("A3 a name enabled again keeps one client on the notebook", #vim.lsp.get_clients({ bufnr = buf1, name = "fk_a3x" }) == 1)
  -- a disable attaches nothing
  local lw = enabled_config("a3b", "fk_a3w", { root = w1.D .. "/nb" })
  vim.lsp.enable("fk_a3w", false)
  vim.wait(500)
  chk("A3 vim.lsp.enable(name, false) attaches nothing", processes(lw) == 0 and client_of(buf1, "fk_a3w") == nil)
  -- the wrap is made once: setup again does not stack a second one
  LSP.setup()
  J.setup({ log_level = "warn" })
  local n_calls = 0
  LSP.attach = function(buf, ft, py, extra, only)
    n_calls = n_calls + 1
    return attach(buf, ft, py, extra, only)
  end
  local lv = enabled_config("a3b", "fk_a3v", { root = w1.D .. "/nb" })
  vim.lsp.enable("fk_a3v")
  vim.wait(500)
  LSP.attach = attach
  chk("A3 setup run again does not wrap vim.lsp.enable twice (one attach per notebook)", n_calls == 2, tostring(n_calls))
  chk("A3 and the server is one process", processes(lv) == 1, tostring(processes(lv)))
  -- an enable Neovim refuses raises as it always did and attaches nothing
  local before_fail = #calls
  local ok_fail = pcall(vim.lsp.enable, 42)
  vim.wait(300)
  chk("A3 an enable that fails raises as before and arms no attach", not ok_fail and #calls == before_fail)
  vim.cmd("bwipeout! " .. plain)
end)

-- A Julia server enabled after a Julia notebook opened is started the way the
-- open starts it: in the kernel's project (lsp/env.lua).
section("A3 a Julia server enabled after the open", function()
  reset()
  local D = tmp .. "/a3j"
  local PROBE_BIN, SRV_BIN = D .. "/probe-bin", D .. "/srv-bin"
  vim.fn.mkdir(PROBE_BIN, "p")
  vim.fn.mkdir(SRV_BIN, "p")
  assert(vim.uv.fs_symlink(ROOT .. "/tests/lib/lsp/fake_julia.sh", PROBE_BIN .. "/julia"))
  assert(vim.uv.fs_symlink(ROOT .. "/tests/lib/lsp/fake_ls.sh", SRV_BIN .. "/julia"))
  local proj = D .. "/proj"
  write(proj .. "/Project.toml", 'name = "Proj"\n')
  write(JUPYTER .. "/kernels/jnv-a3j/kernel.json", vim.json.encode({
    argv = { PROBE_BIN .. "/julia", "-i", "--color=yes", "--project=" .. proj, "kernel.jl", "{connection_file}" },
    display_name = "jnv-a3j", language = "julia", env = vim.empty_dict(),
  }))
  local nbpath = D .. "/nb/n.ipynb"
  write(nbpath, vim.json.encode({
    cells = { { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = "x = 1", execution_count = vim.NIL, outputs = {} } },
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = "julia", language = "julia", name = "jnv-a3j" }, language_info = { name = "julia" } },
  }))
  local log = D .. "/server.log"
  local script = "using LanguageServer; LanguageServer.runserver()"
  vim.lsp.config("julials", {
    cmd = { SRV_BIN .. "/julia", "--startup-file=no", "--history-file=no", "-e", script },
    filetypes = { "julia" }, root_dir = D .. "/nb",
    cmd_env = { JNV_FAKE_LOG = log, JNV_FAKE_NAME = "julials" },
  })
  local buf
  local seen = with_timers(function()
    buf = open(nbpath)
    vim.wait(WINDOW)
  end)
  chk("A3 julia: nothing is armed and nothing started while no config is enabled", seen.lsp == 0 and processes(log) == 0, tostring(seen.lsp) .. " " .. tostring(processes(log)))
  vim.lsp.enable("julials")
  chk("A3 julia: enabled after the open, the server starts", poll_for(function() return processes(log) >= 1 end, 10000))
  local c = wait_client(buf, "julials", 10000)
  chk("A3 julia: it attaches to the open notebook", c ~= nil)
  local h
  for _, r in ipairs(records(log)) do if r.seq == 0 then h = r; break end end
  chk("A3 julia: it is started in the kernel's project, as the open does it",
      h ~= nil and h.argv[#h.argv] == proj and c ~= nil and c.config._jnv_env == proj, dump(h and h.argv))
  chk("A3 julia: one server process", processes(log) == 1, tostring(processes(log)))
end)

-- A remote notebook is opened on its remote's backend, and its buffer is named
-- by the path on the remote (a bare path, never a jupynvim:// name: the relay of
-- remote/lsp.lua is for those plain files). It gets the user's servers the way a
-- local notebook does, on every path: a config enabled at the open, a legacy
-- setup() run before the open (nvim-lspconfig's own FileType autocmd), one that
-- lazy.load runs inside the attach, and a config enabled after the open. The
-- remote here is the plugin's own backend started as a remote one, as
-- bridge_notebook_spec's N1 remote does it.
local REMOTE = "a3rstub"
local function remote_world()
  local rhome = tmp .. "/a3r-home"
  vim.fn.mkdir(rhome, "p")
  J.config.remote = J.config.remote or {}
  J.config.remote[REMOTE] = {
    host = REMOTE .. ".invalid",
    transport_cmd = { "env", "JNV_SIDE=remote", "HOME=" .. rhome,
                      vim.env.JUPYNVIM_TEST_CORE or vim.fn.fnamemodify("core/target/release/jupynvim-core", ":p") },
  }
  J.use_remote(REMOTE)
end
local function open_remote(path)
  local buf = J.open(path, { alias = REMOTE })
  vim.wait(8000, function() return buf ~= nil and NB.get(buf) ~= nil and vim.b[buf].jupynvim_filetype ~= nil end, 20)
  return buf
end
local function is_remote(buf)
  local nb = buf and NB.get(buf)
  return nb ~= nil and nb.alias == REMOTE and vim.api.nvim_buf_get_name(buf):sub(1, 1) == "/"
end

section("A3 a remote notebook", function()
  reset()
  legacy_world(true)
  remote_world()
  local w = world("a3r")
  local logs = {
    open = enabled_config("a3r", "fk_a3r_open", { root = w.D .. "/nb" }),
    late = enabled_config("a3r", "fk_a3r_late", { root = w.D .. "/nb" }),
    blocked_late = enabled_config("a3r", "fk_a3r_blocked_late", { root = w.D .. "/nb" }),
    blocked_open = enabled_config("a3r", "fk_a3r_blocked_open", { root = w.D .. "/nb" }),
    pyright = enabled_config("a3r", "pyright", { root = w.D .. "/nb" }),
    before = legacy_config("a3r", "fk_a3r_before", {}),
    blocked_before = legacy_config("a3r", "fk_a3r_blocked_before", {}),
  }
  require("lspconfig").fk_a3r_before.setup({})
  require("lspconfig").fk_a3r_blocked_before.setup({})
  -- lazy.nvim loads nvim-lspconfig (a legacy setup()) and mason-lspconfig (an
  -- enable) inside the attach
  lazy_world({ "nvim-lspconfig", "mason-lspconfig.nvim" }, function()
    logs.lazy = legacy_config("a3r", "fk_a3r_lazy", {})
    logs.blocked_lazy = legacy_config("a3r", "fk_a3r_blocked_lazy", {})
    require("lspconfig").fk_a3r_lazy.setup({})
    require("lspconfig").fk_a3r_blocked_lazy.setup({})
    vim.lsp.enable("pyright")
  end)
  J.config.lsp_blocklist = { "fk_a3r_blocked_late", "fk_a3r_blocked_lazy", "fk_a3r_blocked_open", "fk_a3r_blocked_before" }
  vim.lsp.enable({ "fk_a3r_open", "fk_a3r_blocked_open" })
  local buf = open_remote(w.path)
  chk("A3 remote: the notebook is open on its remote, its buffer named by the bare remote path", is_remote(buf),
      tostring(buf and NB.get(buf) and NB.get(buf).alias) .. " " .. tostring(buf and vim.api.nvim_buf_get_name(buf)))
  local function attached(name, label)
    local c, doc = wait_held(buf, name)
    chk("A3 remote: " .. label .. ": attached, bridged, the code view",
        c ~= nil and c._jnv ~= nil and doc ~= nil and doc.text == CV.text(buf), dump({ c ~= nil, c and c._jnv ~= nil, doc }))
  end
  attached("fk_a3r_open", "a config enabled at the open")
  attached("fk_a3r_before", "a legacy setup() run before the open")
  attached("fk_a3r_lazy", "a legacy setup() lazy.load runs inside the attach")
  vim.wait(500)
  attached("pyright", "a config a plugin lazy.nvim loads enables inside the attach")
  local seen = with_timers(function()
    vim.lsp.enable({ "fk_a3r_late", "fk_a3r_blocked_late" })
    wait_held(buf, "fk_a3r_late")
  end)
  attached("fk_a3r_late", "a config enabled 500 ms after the open")
  vim.wait(500)
  chk("A3 remote: one server process for each",
      processes(logs.open) == 1 and processes(logs.before) == 1 and processes(logs.lazy or "") == 1
        and processes(logs.late) == 1 and processes(logs.pyright) == 1,
      dump({ processes(logs.open), processes(logs.before), processes(logs.lazy or ""), processes(logs.late), processes(logs.pyright) }))
  chk("A3 remote: one client of each name on the notebook", (function()
    for _, n in ipairs({ "fk_a3r_open", "fk_a3r_before", "fk_a3r_lazy", "pyright", "fk_a3r_late" }) do
      if #vim.lsp.get_clients({ bufnr = buf, name = n }) ~= 1 then return false end
    end
    return true
  end)(), dump(servers_of(buf)))
  chk("A3 remote: a blocklisted name, enabled at the open or later or set up by lazy.load, is not attached and not started",
      client_of(buf, "fk_a3r_blocked_late") == nil and client_of(buf, "fk_a3r_blocked_lazy") == nil and client_of(buf, "fk_a3r_blocked_open") == nil
        and processes(logs.blocked_late) == 0 and processes(logs.blocked_lazy or "") == 0 and processes(logs.blocked_open) == 0,
      dump({ processes(logs.blocked_late), processes(logs.blocked_lazy or ""), processes(logs.blocked_open) }))
  -- nvim-lspconfig's own FileType autocmd starts the one set up before the open; LspAttach lets go of it
  chk("A3 remote: a blocklisted legacy setup() run before the open is not attached to the notebook",
      #vim.lsp.get_clients({ bufnr = buf, name = "fk_a3r_blocked_before" }) == 0 and processes(logs.blocked_before) <= 1,
      dump({ #vim.lsp.get_clients({ bufnr = buf, name = "fk_a3r_blocked_before" }), processes(logs.blocked_before) }))
  chk("A3 remote: the LSP layer armed no timer", seen.lsp == 0, tostring(seen.lsp) .. " " .. sites_of(seen))
  pcall(J.use_local)
end)

-- the probe the check of this case made: a remote notebook with no config at its
-- open, one enabled 500 ms later
section("A3 a remote notebook with none at the open", function()
  reset()
  remote_world()
  local w = world("a3rn")
  local log = enabled_config("a3rn", "fk_a3rn", { root = w.D .. "/nb" })
  local buf
  local seen = with_timers(function()
    buf = open_remote(w.path)
    vim.wait(WINDOW)
  end)
  chk("A3 remote none: the notebook is open on its remote", is_remote(buf))
  chk("A3 remote none: nothing is armed and nothing started while no config is enabled",
      seen.lsp == 0 and #servers_of(buf) == 0 and processes(log) == 0, tostring(seen.lsp) .. " " .. sites_of(seen) .. " " .. dump(servers_of(buf)))
  vim.lsp.enable("fk_a3rn")
  local c, doc = wait_held(buf, "fk_a3rn")
  chk("A3 remote none: enabled later, it attaches, bridged, the code view",
      c ~= nil and c._jnv ~= nil and doc ~= nil and doc.text == CV.text(buf), dump(doc))
  chk("A3 remote none: one server process", processes(log) == 1, tostring(processes(log)))
  pcall(J.use_local)
end)

-- A Julia server enabled after a remote Julia notebook opened is started the
-- way the open starts one for it: with the config's own command (the kernel of
-- a remote notebook is not probed, lsp/env.lua).
section("A3 a remote Julia notebook, a server enabled after the open", function()
  reset()
  remote_world()
  local D = tmp .. "/a3rj"
  local SRV_BIN = D .. "/srv-bin"
  vim.fn.mkdir(SRV_BIN, "p")
  assert(vim.uv.fs_symlink(ROOT .. "/tests/lib/lsp/fake_ls.sh", SRV_BIN .. "/julia"))
  local nbpath = D .. "/nb/n.ipynb"
  write(nbpath, vim.json.encode({
    cells = { { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = "x = 1", execution_count = vim.NIL, outputs = {} } },
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = "julia", language = "julia", name = "julia-1.11" }, language_info = { name = "julia" } },
  }))
  local log = D .. "/server.log"
  local script = "using LanguageServer; LanguageServer.runserver()"
  vim.lsp.config("julials", {
    cmd = { SRV_BIN .. "/julia", "--startup-file=no", "--history-file=no", "-e", script },
    filetypes = { "julia" }, root_dir = D .. "/nb",
    cmd_env = { JNV_FAKE_LOG = log, JNV_FAKE_NAME = "julials" },
  })
  local buf
  local seen = with_timers(function()
    buf = open_remote(nbpath)
    vim.wait(WINDOW)
  end)
  chk("A3 remote julia: the notebook is open on its remote", is_remote(buf))
  chk("A3 remote julia: nothing is armed and nothing started while no config is enabled", seen.lsp == 0 and processes(log) == 0,
      tostring(seen.lsp) .. " " .. tostring(processes(log)))
  vim.lsp.enable("julials")
  local c = wait_client(buf, "julials", 10000)
  chk("A3 remote julia: enabled after the open, it attaches", c ~= nil)
  local h
  for _, r in ipairs(records(log)) do if r.seq == 0 then h = r; break end end
  chk("A3 remote julia: it is started with the config's own command, no project, no JULIA_LOAD_PATH, as at the open",
      h ~= nil and h.argv[#h.argv] == script and type(h.env) == "table" and (h.env.JULIA_LOAD_PATH == nil or h.env.JULIA_LOAD_PATH == vim.NIL)
        and c ~= nil and c.config._jnv_env == "", dump(h and { h.argv, h.env and h.env.JULIA_LOAD_PATH, c and c.config._jnv_env }))
  chk("A3 remote julia: one server process", processes(log) == 1, tostring(processes(log)))
  vim.lsp.enable("julials", false)
  pcall(J.use_local)
end)

-- ═══ A4: a blocklisted name on every path ═══════════════════════════════════
io.write("-- A4 lsp_blocklist\n")
section("A4 enabled at the open and enabled later", function()
  reset()
  local w = world("a4e")
  local bl = enabled_config("a4e", "fk_a4_blocked", { root = w.D .. "/nb" })
  local ok1 = enabled_config("a4e", "fk_a4_ok", { root = w.D .. "/nb" })
  local bl2 = enabled_config("a4e", "fk_a4_blocked_late", { root = w.D .. "/nb" })
  local ok2 = enabled_config("a4e", "fk_a4_ok_late", { root = w.D .. "/nb" })
  J.config.lsp_blocklist = { "fk_a4_blocked", "fk_a4_blocked_late" }
  vim.lsp.enable({ "fk_a4_blocked", "fk_a4_ok" })
  local buf = open(w.path)
  wait_held(buf, "fk_a4_ok")
  vim.lsp.enable({ "fk_a4_blocked_late", "fk_a4_ok_late" })
  wait_held(buf, "fk_a4_ok_late")
  vim.wait(500)
  chk("A4 the open path: the unblocked name attaches", client_of(buf, "fk_a4_ok") ~= nil)
  chk("A4 the open path: the blocklisted name is not attached and not started", client_of(buf, "fk_a4_blocked") == nil and processes(bl) == 0, tostring(processes(bl)))
  chk("A4 the late path: the unblocked name attaches", client_of(buf, "fk_a4_ok_late") ~= nil)
  chk("A4 the late path: the blocklisted name is not attached and not started", client_of(buf, "fk_a4_blocked_late") == nil and processes(bl2) == 0, tostring(processes(bl2)))
  chk("A4 the unblocked servers are one process each", processes(ok1) == 1 and processes(ok2) == 1)
end)

section("A4 legacy through lazy.load", function()
  reset()
  legacy_world(true)
  local w = world("a4l")
  local logs = {}
  lazy_world({ "nvim-lspconfig" }, function()
    logs.blocked = legacy_config("a4l", "fk_a4l_blocked", {})
    logs.ok = legacy_config("a4l", "fk_a4l_ok", {})
    require("lspconfig").fk_a4l_blocked.setup({})
    require("lspconfig").fk_a4l_ok.setup({})
  end)
  J.config.lsp_blocklist = { "fk_a4l_blocked" }
  local buf = open(w.path)
  wait_held(buf, "fk_a4l_ok")
  vim.wait(500)
  chk("A4 legacy through lazy.load: the unblocked config attaches", client_of(buf, "fk_a4l_ok") ~= nil)
  chk("A4 legacy through lazy.load: the blocklisted one is not attached and not started", client_of(buf, "fk_a4l_blocked") == nil and processes(logs.blocked) == 0, tostring(processes(logs.blocked)))
end)

section("A4 legacy before the open", function()
  reset()
  legacy_world(true)
  local w = world("a4b")
  local lb = legacy_config("a4b", "fk_a4b_blocked", {})
  local lo = legacy_config("a4b", "fk_a4b_ok", {})
  require("lspconfig").fk_a4b_blocked.setup({})
  require("lspconfig").fk_a4b_ok.setup({})
  J.config.lsp_blocklist = { "fk_a4b_blocked" }
  local buf = open(w.path)
  wait_held(buf, "fk_a4b_ok")
  vim.wait(800)
  -- nvim-lspconfig's own FileType autocmd starts it; LspAttach lets go of it
  chk("A4 legacy before the open: the unblocked config attaches", client_of(buf, "fk_a4b_ok") ~= nil)
  chk("A4 legacy before the open: the blocklisted one is not attached to the notebook",
      #vim.lsp.get_clients({ bufnr = buf, name = "fk_a4b_blocked" }) == 0, tostring(#vim.lsp.get_clients({ bufnr = buf, name = "fk_a4b_blocked" })))
  -- and jupynvim's own attach never starts it again
  chk("A4 legacy before the open: one process of the blocklisted server at most", processes(lb) <= 1, tostring(processes(lb)))
  chk("A4 legacy before the open: the unblocked one is one process", processes(lo) == 1, tostring(processes(lo)))
end)

-- The same guard on a remote file buffer: a local server that attaches to a
-- jupynvim:// buffer (nvim-lspconfig's FileType autocmd does it) is let go of.
section("A4 a local server on a remote buffer", function()
  reset()
  local log = tmp .. "/a4r-guard.log"
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, "jupynvim://somewhere/a4r/a.py")
  vim.bo[buf].filetype = "python"
  local id = vim.lsp.start({ name = "fk_a4r_local", cmd = server_cmd("fk_a4r_local", log), root_dir = tmp }, { bufnr = buf })
  poll_for(function() local c = id and vim.lsp.get_client_by_id(id); return c and c.initialized end, 8000)
  vim.wait(600)
  chk("A4 remote buffer: a local server started for it", id ~= nil and processes(log) == 1)
  chk("A4 remote buffer: it is not attached to the buffer", #vim.lsp.get_clients({ bufnr = buf, name = "fk_a4r_local" }) == 0,
      tostring(#vim.lsp.get_clients({ bufnr = buf, name = "fk_a4r_local" })))
  pcall(vim.cmd, "bwipeout! " .. buf)
end)

-- ═══ A5: an enabled config and a legacy one together ════════════════════════
io.write("-- A5 enabled and legacy together\n")
section("A5", function()
  reset()
  legacy_world(true)
  local w = world("a5")
  local le = enabled_config("a5", "fk_a5_enabled", { root = w.D .. "/nb" })
  local ll = legacy_config("a5", "fk_a5_legacy", {})
  vim.lsp.enable("fk_a5_enabled")
  require("lspconfig").fk_a5_legacy.setup({})
  local buf
  local seen = with_timers(function()
    buf = open(w.path)
    vim.wait(WINDOW)
  end)
  local ce, de = wait_held(buf, "fk_a5_enabled")
  local cl, dl = wait_held(buf, "fk_a5_legacy")
  chk("A5 both attach, bridged, the code view",
      ce ~= nil and ce._jnv ~= nil and cl ~= nil and cl._jnv ~= nil and de ~= nil and dl ~= nil
        and de.text == CV.text(buf) and dl.text == CV.text(buf), dump({ de, dl }))
  chk("A5 one process each", processes(le) == 1 and processes(ll) == 1, dump({ processes(le), processes(ll) }))
  chk("A5 no timer", seen.lsp == 0, tostring(seen.lsp) .. " " .. sites_of(seen))
end)

-- A server both vim.lsp.enable and the legacy framework name (a plugin's setup
-- registered it with nvim-lspconfig too): the enabled config's attach is the
-- one that runs, and the legacy manager is not asked to start another. A
-- Python server is reused only once it is bridged, so a second start would be
-- a second server.
section("A5 the same name in both", function()
  reset()
  legacy_world(true)
  local w = world("a5s")
  local log = enabled_config("a5s", "pylsp", { root = w.D .. "/nb" })
  vim.lsp.enable("pylsp")
  lazy_world({ "nvim-lspconfig" }, function()
    legacy_config("a5s", "pylsp", {})
    require("lspconfig").pylsp.setup({})
  end)
  local buf = open(w.path)
  local c, doc = wait_held(buf, "pylsp")
  vim.wait(800)
  chk("A5 same name: the notebook has the server, bridged, the code view",
      c ~= nil and c._jnv ~= nil and doc ~= nil and doc.text == CV.text(buf), dump(doc))
  chk("A5 same name: one server process", processes(log) == 1, tostring(processes(log)))
  chk("A5 same name: one client of that name on the notebook", #vim.lsp.get_clients({ bufnr = buf, name = "pylsp" }) == 1)
end)

-- ═══ A6 to A9: one client of a server per notebook, whatever order its attaches come in ═══
-- (family F23, lua/jupynvim/lsp/init.lua M.attach). The enable wrapper's pass and the kernel's attach
-- (M._attach_lsp, which the open's _after_paint, the :e! path and the interpreter's probe all end in) come in
-- either order; a client Neovim has started is not initialized for a while (a Python server answers
-- initialize late; a Julia or R one waits for its probe first), and lsp.start's reuse_client refuses a client
-- the bridge has not met. Each case runs the fake under the config name of the real server with
-- --init-delay, opens a notebook with no kernel start (the kernel's attach is called by hand with PY and
-- EXTRA, as _after_paint calls it), and counts the clients of the name that are not stopped (started or not),
-- the initialize lines of the fake's log, its processes and the interpreter the client and the server hold.
io.write("-- A6 to A9 one client per notebook\n")
local PY = vim.fn.exepath("python3")
local function eq(a, b) return vim.deep_equal(a, b) end
local function slow_config(label, name, root, delay)
  local log = tmp .. "/" .. label .. "-" .. name .. ".log"
  local cmd = server_cmd(name, log)
  vim.list_extend(cmd, { "--init-delay", tostring(delay or 1500) })
  vim.lsp.config(name, { cmd = cmd, filetypes = { "python" }, root_dir = root })
  return log
end
-- the clients of `name` on `buf` that are not stopped, initialized or not
local function live(buf, name)
  local out = {}
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf, name = name, _uninitialized = true })) do
    if not c:is_stopped() then out[#out + 1] = c end
  end
  return out
end
-- the client that has started and is not initialized yet
local function starting(buf, name)
  return poll_for(function()
    for _, c in ipairs(live(buf, name)) do if not c.initialized then return c end end
  end, 8000)
end
-- initialized, and 500 ms more for a second client to show
local function settled(buf, name)
  local c = wait_client(buf, name, 10000)
  vim.wait(500)
  return c
end
-- the interpreter and the site directories in `s` (a client's settings, or what the server was sent)
local function interp_in(name, s)
  s = s or {}
  if name == "pylsp" then
    local j = vim.tbl_get(s, "pylsp", "plugins", "jedi") or {}
    return j.environment, j.extra_paths
  elseif name == "ty" then
    local e = vim.tbl_get(s, "ty", "configuration", "environment") or {}
    return e.python, e["extra-paths"]
  end
  return vim.tbl_get(s, "python", "pythonPath"), vim.tbl_get(s, "python", "analysis", "extraPaths")
end
-- the settings of the last didChangeConfiguration the server got that carries any (pyright's null one carries none)
local function told(log)
  local last
  for _, m in ipairs(methods(log, "workspace/didChangeConfiguration")) do
    if type(m.params and m.params.settings) == "table" then last = m.params.settings end
  end
  return last
end
-- the kernel's attach as init.lua's _after_paint makes it: the notebook records the interpreter, then M._attach_lsp
local function kernel_attach(buf, extra)
  local nb = NB.get(buf)
  nb.kernel_python_path, nb.kernel_extra_paths, nb._lsp_py, nb._lsp_extra = PY, extra, PY, extra
  return J._attach_lsp(buf, "python", PY, extra)
end
-- the open's own attach has run (M._after_paint attaches once the notebook's interpreter is known, which it
-- records in nb._lsp_py first): the cases then order the enable pass and the kernel's attach themselves
local function opened(buf)
  local nb = NB.get(buf)
  poll_for(function() return nb ~= nil and nb._lsp_py ~= nil end, 8000)
  vim.wait(50)
end
-- one live client of `name`, one initialize, one process, and the kernel's interpreter in the client and at the server
local function one_python(tag, buf, name, log, extra, first)
  local c = settled(buf, name)
  local n = #live(buf, name)
  chk(tag .. ": one client of " .. name .. " on the notebook", n == 1, tostring(n))
  chk(tag .. ": one initialize in the server's log", #methods(log, "initialize") == 1, tostring(#methods(log, "initialize")))
  chk(tag .. ": one server process", processes(log) == 1, tostring(processes(log)))
  if first then chk(tag .. ": it is the client that started first", c == first) end
  local py, ex = interp_in(name, c and c.settings)
  chk(tag .. ": the client holds the kernel's interpreter and site directories", py == PY and eq(ex, extra), dump({ py, ex }))
  local tpy, tex = interp_in(name, told(log))
  chk(tag .. ": the server was sent them (didChangeConfiguration at its initialization)", tpy == PY and eq(tex, extra), dump({ tpy, tex }))
  return c
end

-- A6 the row's order: the enable pass starts the first client, and the kernel's attach comes while it starts
local function a6(tag, name)
  reset()
  local w = world(tag)
  local extra = { w.D .. "/site" }
  local looked = 0
  local log = slow_config(tag, name, function(_, on_dir) looked = looked + 1; on_dir(w.D .. "/nb") end)
  local buf = open(w.path)
  opened(buf)
  vim.lsp.enable(name)
  local first = starting(buf, name)
  chk(tag .. ": the enable pass started the first client, which is not initialized yet", first ~= nil)
  kernel_attach(buf, extra)
  one_python(tag, buf, name, log, extra, first)
  chk(tag .. ": the root was looked up once (the kernel's attach found the client and asked for nothing)", looked == 1, tostring(looked))
end
section("A6 the enable pass, then the kernel's attach while the first client starts", function() a6("a6", "basedpyright") end)

-- A7 the other order: the kernel's attach starts the client, the enable pass comes while it starts
section("A7 the kernel's attach, then the enable pass while the client starts", function()
  reset()
  local w = world("a7")
  local extra = { w.D .. "/site" }
  local log = slow_config("a7", "basedpyright", w.D .. "/nb")
  local buf = open(w.path)
  opened(buf)
  vim.lsp.enable("basedpyright")
  -- (the enable's own pass is scheduled: the kernel's attach runs before it)
  kernel_attach(buf, extra)
  local first = starting(buf, "basedpyright")
  chk("A7: the kernel's attach started the client, which is not initialized yet", first ~= nil)
  vim.wait(200)
  one_python("A7", buf, "basedpyright", log, extra, first)
end)

-- A8 a start in flight: the root of the notebook is not known yet (a root_dir that answers later, as a remote
-- notebook's walk does), so no client exists when the kernel's attach comes
section("A8 the kernel's attach while the first start waits for its root", function()
  reset()
  local w = world("a8")
  local extra = { w.D .. "/site" }
  local root = w.D .. "/nb"
  local log = slow_config("a8", "basedpyright", root, 300)
  local looked = 0
  vim.lsp.config("basedpyright", { root_dir = function(_, cb) looked = looked + 1; vim.defer_fn(function() cb(root) end, 800) end })
  local buf = open(w.path)
  opened(buf)
  vim.lsp.enable("basedpyright")
  vim.wait(150)
  chk("A8: the enable pass has run and no client exists yet (the root is on its way)", #live(buf, "basedpyright") == 0)
  kernel_attach(buf, extra)
  chk("A8: the kernel's attach starts no client either", #live(buf, "basedpyright") == 0)
  chk("A8: the root answers, and one client starts", poll_for(function() return #live(buf, "basedpyright") >= 1 end, 5000))
  one_python("A8", buf, "basedpyright", log, extra)
  chk("A8: the root was looked up once (the start on its way is not asked for again)", looked == 1, tostring(looked))
end)

-- A8 the kernel's attach called with an interpreter the notebook has not recorded (nb._lsp_py unset, as in the
-- window of a kernel's restart before its site directories are known): the start that waits for its root
-- launches with the interpreter of the latest attach
section("A8 the latest attach's interpreter, the notebook's own not recorded", function()
  reset()
  local w = world("a8e")
  local extra = { w.D .. "/site" }
  local root = w.D .. "/nb"
  local log = slow_config("a8e", "basedpyright", root, 300)
  vim.lsp.config("basedpyright", { root_dir = function(_, cb) vim.defer_fn(function() cb(root) end, 800) end })
  local buf = open(w.path)
  opened(buf)
  local nb = NB.get(buf)
  vim.lsp.enable("basedpyright")
  vim.wait(150)
  nb.kernel_python_path, nb.kernel_extra_paths, nb._lsp_py, nb._lsp_extra = PY, extra, nil, nil
  J._attach_lsp(buf, "python", PY, extra)
  chk("A8e: the root answers, and one client starts", poll_for(function() return #live(buf, "basedpyright") >= 1 end, 5000))
  one_python("A8e", buf, "basedpyright", log, extra)
end)

-- A8 the interpreter named while the start waits for its root: the notebook's interpreter is read when the
-- client launches, not when the attach was made (the restart's reply, init.lua sync_kernel_python, names it)
section("A8 the interpreter named while the first start waits for its root", function()
  reset()
  local w = world("a8b")
  local extra = { w.D .. "/site" }
  local root = w.D .. "/nb"
  local log = slow_config("a8b", "basedpyright", root, 300)
  vim.lsp.config("basedpyright", { root_dir = function(_, cb) vim.defer_fn(function() cb(root) end, 800) end })
  local buf = open(w.path)
  opened(buf)
  local nb = NB.get(buf)
  vim.lsp.enable("basedpyright")
  vim.wait(150)
  chk("A8b: no client exists yet", #live(buf, "basedpyright") == 0)
  nb.kernel_python_path, nb.kernel_extra_paths, nb._lsp_py, nb._lsp_extra = PY, extra, PY, extra
  J._sync_lsp_python_path(buf, PY, extra)
  chk("A8b: the root answers, and one client starts", poll_for(function() return #live(buf, "basedpyright") >= 1 end, 5000))
  one_python("A8b", buf, "basedpyright", log, extra)
end)

-- A8 the notebook read again (:e!) while the first start waits for its root: the start of the notebook that
-- went away is abandoned (M.close clears it, and its answer finds another notebook in the buffer); the reread
-- notebook's own attach starts the one client
section("A8 :e! while the first start waits for its root", function()
  reset()
  local w = world("a8d")
  local root = w.D .. "/nb"
  local log = slow_config("a8d", "basedpyright", root, 1500)
  vim.lsp.config("basedpyright", { root_dir = function(_, cb) vim.defer_fn(function() cb(root) end, 800) end })
  local buf = open(w.path)
  opened(buf)
  local nb1 = NB.get(buf)
  vim.lsp.enable("basedpyright")
  vim.wait(150)
  chk("A8d: the start waits for its root (no client yet)", #live(buf, "basedpyright") == 0)
  vim.cmd("edit!")
  chk("A8d: the buffer holds a new notebook", poll_for(function() local n = NB.get(buf); return n ~= nil and n ~= nb1 end, 8000))
  chk("A8d: one client starts (the reread notebook's)", poll_for(function() return #live(buf, "basedpyright") >= 1 end, 10000))
  local c = settled(buf, "basedpyright")
  chk("A8d: one client of basedpyright on the notebook", #live(buf, "basedpyright") == 1, tostring(#live(buf, "basedpyright")))
  chk("A8d: one initialize and one server process", #methods(log, "initialize") == 1 and processes(log) == 1,
      dump({ #methods(log, "initialize"), processes(log) }))
  chk("A8d: it is bridged", c ~= nil and c._jnv ~= nil)
end)

-- A8 a remote notebook: its root is asked of the remote, and the walk takes its time (the remote's
-- jupynvim.remote.lsp.find_root answers 800 ms late here); the kernel's attach of a remote notebook (no
-- interpreter: the servers run here) comes while it is on its way
section("A8 a remote notebook's root walk is on its way when the next attach comes", function()
  reset()
  remote_world()
  local RL = require("jupynvim.remote.lsp")
  local orig = RL.find_root
  RL.find_root = function(_, folder, _, cb) vim.defer_fn(function() cb(folder) end, 800) end
  local ok, err = pcall(function()
    local w = world("a8r")
    local log = tmp .. "/a8r-basedpyright.log"
    vim.lsp.config.basedpyright = {}
    local cmd = server_cmd("basedpyright", log)
    vim.list_extend(cmd, { "--init-delay", "1500" })
    vim.lsp.config("basedpyright", { cmd = cmd, filetypes = { "python" }, root_markers = { ".git" } })
    local buf = open_remote(w.path)
    chk("A8r: the notebook is open on its remote", is_remote(buf))
    vim.wait(500)
    vim.lsp.enable("basedpyright")
    vim.wait(150)
    chk("A8r: the enable pass waits for the remote's walk (no client yet)", #live(buf, "basedpyright") == 0)
    J._attach_lsp(buf, "python", nil, {})
    chk("A8r: the next attach starts none either", #live(buf, "basedpyright") == 0)
    chk("A8r: the walk answers and one client starts", poll_for(function() return #live(buf, "basedpyright") >= 1 end, 10000))
    local c = settled(buf, "basedpyright")
    chk("A8r: one client of basedpyright on the notebook", #live(buf, "basedpyright") == 1, tostring(#live(buf, "basedpyright")))
    chk("A8r: one initialize and one server process", #methods(log, "initialize") == 1 and processes(log) == 1,
        dump({ #methods(log, "initialize"), processes(log) }))
    chk("A8r: it is bridged", c ~= nil and c._jnv ~= nil)
  end)
  RL.find_root = orig
  pcall(J.use_local)
  if not ok then error(err, 0) end
end)

-- A9 a root_dir that raised on the first attach: that start is over, and the next attach starts the client
section("A9 a root_dir that raised, then the kernel's attach", function()
  reset()
  local w = world("a9raise")
  local extra = { w.D .. "/site" }
  local root = w.D .. "/nb"
  local log = slow_config("a9raise", "basedpyright", root)
  local calls = 0
  vim.lsp.config("basedpyright", { root_dir = function(_, cb)
    calls = calls + 1
    if calls == 1 then error("no root yet") end
    cb(root)
  end })
  local buf = open(w.path)
  opened(buf)
  calls = 0
  vim.lsp.enable("basedpyright")
  vim.wait(200)
  chk("A9 raise: the enable pass ran the root function, which raised, and started nothing", calls == 1 and #live(buf, "basedpyright") == 0, tostring(calls))
  kernel_attach(buf, extra)
  chk("A9 raise: the kernel's attach ran it again and started the client", calls == 2 and #live(buf, "basedpyright") == 1, tostring(calls))
  one_python("A9 raise", buf, "basedpyright", log, extra)
end)

-- A9 a start that raised while its root was looked up (a root_markers list with a number in it makes vim.fs.root
-- raise): it is not on its way any more, and the config corrected, the kernel's attach starts the client
section("A9 a root lookup that raised, then the kernel's attach", function()
  reset()
  local w = world("a9raise2")
  local extra = { w.D .. "/site" }
  local log = tmp .. "/a9raise2-basedpyright.log"
  local cmd = server_cmd("basedpyright", log)
  vim.list_extend(cmd, { "--init-delay", "1500" })
  vim.lsp.config.basedpyright = {}
  vim.lsp.config("basedpyright", { cmd = cmd, filetypes = { "python" }, root_markers = { 5 } })
  local buf = open(w.path)
  opened(buf)
  vim.lsp.enable("basedpyright")
  vim.wait(200)
  chk("A9 raise2: the enable pass raised in the root lookup and started nothing", #live(buf, "basedpyright") == 0)
  vim.lsp.config.basedpyright = {}
  vim.lsp.config("basedpyright", { cmd = cmd, filetypes = { "python" }, root_dir = w.D .. "/nb" })
  kernel_attach(buf, extra)
  chk("A9 raise2: the kernel's attach started the client", #live(buf, "basedpyright") == 1, tostring(#live(buf, "basedpyright")))
  one_python("A9 raise2", buf, "basedpyright", log, extra)
end)

-- A9 another start puts a client of the name on the notebook while this one waits for its root (the user's own
-- vim.lsp.start, a plugin's manager): that client is the one, and this start leaves it alone
section("A9 a client started by other code while the start waits for its root", function()
  reset()
  local w = world("a9foreign")
  local extra = { w.D .. "/site" }
  local root = w.D .. "/nb"
  local log = slow_config("a9foreign", "basedpyright", root, 1500)
  vim.lsp.config("basedpyright", { root_dir = function(_, cb) vim.defer_fn(function() cb(root) end, 800) end })
  local buf = open(w.path)
  opened(buf)
  vim.lsp.enable("basedpyright")
  vim.wait(150)
  local cmd = server_cmd("basedpyright", log)
  vim.list_extend(cmd, { "--init-delay", "1500" })
  local id = vim.lsp.start({ name = "basedpyright", cmd = cmd, root_dir = root }, { bufnr = buf })
  chk("A9 foreign: the other code's client is on the notebook", id ~= nil and #live(buf, "basedpyright") == 1)
  kernel_attach(buf, extra)
  vim.wait(1200)
  one_python("A9 foreign", buf, "basedpyright", log, extra)
  chk("A9 foreign: it is the client the other code started", live(buf, "basedpyright")[1] and live(buf, "basedpyright")[1].id == id)
end)

-- A9 the same order with ty and pylsp, which take the interpreter inline in their own keys
for _, name in ipairs({ "ty", "pylsp" }) do
  section("A9 " .. name .. ": the enable pass, then the kernel's attach while the first client starts", function() a6("a9-" .. name, name) end)
end

-- A9 two kernel attaches while the first client starts (the :e! path and _after_paint)
section("A9 two kernel attaches while the client starts", function()
  reset()
  local w = world("a9two")
  local extra = { w.D .. "/site" }
  local log = slow_config("a9two", "basedpyright", w.D .. "/nb")
  local buf = open(w.path)
  opened(buf)
  vim.lsp.enable("basedpyright")
  local first = starting(buf, "basedpyright")
  kernel_attach(buf, extra)
  vim.wait(100)
  kernel_attach(buf, extra)
  one_python("A9 two attaches", buf, "basedpyright", log, extra, first)
end)

-- A9 the kernel's attach before any enable pass, twice, and the enable pass after both
section("A9 the kernel's attach twice, then the enable pass", function()
  reset()
  local w = world("a9two2")
  local extra = { w.D .. "/site" }
  local log = slow_config("a9two2", "basedpyright", w.D .. "/nb")
  local buf = open(w.path)
  opened(buf)
  vim.lsp.enable("basedpyright")
  kernel_attach(buf, extra)
  local first = starting(buf, "basedpyright")
  kernel_attach(buf, extra)
  vim.wait(200)
  one_python("A9 attach twice then the pass", buf, "basedpyright", log, extra, first)
end)

-- A9 the legacy framework and the enable pass for one name. The framework's manager is a stand-in that records
-- the calls it gets and starts the server through vim.lsp.start as nvim-lspconfig's does.
local function legacy_manager(name, log, root)
  local calls = 0
  local manager = {
    config = { filetypes = { "python" } },
    try_add_wrapper = function(_, b)
      calls = calls + 1
      local cmd = server_cmd(name, log)
      vim.list_extend(cmd, { "--init-delay", "1500" })
      vim.lsp.start({ name = name, cmd = cmd, root_dir = root }, { bufnr = b })
    end,
  }
  package.loaded["lspconfig.configs"] = { [name] = { name = name, manager = manager } }
  return function() return calls end
end
section("A9 the legacy framework starts the client, the enable pass names it too", function()
  reset()
  local w = world("a9leg")
  local extra = { w.D .. "/site" }
  local log = tmp .. "/a9leg-basedpyright.log"
  local calls = legacy_manager("basedpyright", log, w.D .. "/nb")
  local buf = open(w.path)
  local first = starting(buf, "basedpyright")
  chk("A9 legacy: the framework's manager started the first client at the open", first ~= nil and calls() == 1, tostring(calls()))
  -- the enable pass (only) and then the kernel's attach, both while it starts
  slow_config("a9leg-cfg", "basedpyright", w.D .. "/nb")
  vim.lsp.enable("basedpyright")
  vim.wait(150)
  kernel_attach(buf, extra)
  local c = settled(buf, "basedpyright")
  chk("A9 legacy: one client of the name on the notebook", #live(buf, "basedpyright") == 1, tostring(#live(buf, "basedpyright")))
  chk("A9 legacy: it is the framework's client", c == first)
  chk("A9 legacy: the manager was asked once", calls() == 1, tostring(calls()))
  chk("A9 legacy: one initialize in the log of the framework's server", #methods(log, "initialize") == 1, tostring(#methods(log, "initialize")))
  local py, ex = interp_in("basedpyright", c and c.settings)
  chk("A9 legacy: the kernel's interpreter reaches the framework's client", py == PY and eq(ex, extra), dump({ py, ex }))
  local tpy = interp_in("basedpyright", told(log))
  chk("A9 legacy: the server was sent it", tpy == PY, tostring(tpy))
end)

-- the name is enabled before the open (the open's own attach starts the client) and the framework names it too:
-- its manager is not asked (the enabled name is the enable path's), and the kernel's attach finds the client
section("A9 the open's attach starts the client, the legacy framework names it too", function()
  reset()
  local w = world("a9leg2")
  local extra = { w.D .. "/site" }
  local log = slow_config("a9leg2", "basedpyright", w.D .. "/nb")
  local framework_log = tmp .. "/a9leg2-framework.log"
  local calls = legacy_manager("basedpyright", framework_log, w.D .. "/nb")
  vim.lsp.enable("basedpyright")
  local buf = open(w.path)
  local first = starting(buf, "basedpyright")
  chk("A9 legacy second: the open's attach started the client", first ~= nil)
  kernel_attach(buf, extra)
  one_python("A9 legacy second", buf, "basedpyright", log, extra, first)
  chk("A9 legacy second: the framework's manager started nothing", calls() == 0, tostring(calls()))
  chk("A9 legacy second: no process of the framework's server", processes(framework_log) == 0)
end)

-- A9 a client stopped while it starts: the kernel's attach then starts a new one, and only one lives
section("A9 a client stopped while it starts, then the kernel's attach", function()
  reset()
  local w = world("a9stop")
  local extra = { w.D .. "/site" }
  local log = slow_config("a9stop", "basedpyright", w.D .. "/nb")
  local buf = open(w.path)
  opened(buf)
  vim.lsp.enable("basedpyright")
  local first = starting(buf, "basedpyright")
  chk("A9 stop: the first client is starting", first ~= nil)
  -- (its server process has started: it has the initialize in its log)
  poll_for(function() return #methods(log, "initialize") == 1 end, 8000)
  first:stop(true)
  chk("A9 stop: it is stopped", first:is_stopped())
  kernel_attach(buf, extra)
  local c = poll_for(function() return wait_client(buf, "basedpyright", 100) end, 10000)
  vim.wait(500)
  chk("A9 stop: a new client starts, and one lives", c and c ~= first and #live(buf, "basedpyright") == 1, tostring(#live(buf, "basedpyright")))
  chk("A9 stop: two server processes ran (the stopped one and the new one)", processes(log) == 2, tostring(processes(log)))
  local py, ex = interp_in("basedpyright", c and c.settings)
  chk("A9 stop: the new client holds the kernel's interpreter", py == PY and eq(ex, extra), dump({ py, ex }))
end)

-- A9 a Julia and an R server whose probe of the kernel is in flight (800 ms late): the kernel's attach comes
-- while the enable pass waits for it
local ENVTOOLS = tmp .. "/a9tools"
local function env_tools()
  local P, S = ENVTOOLS .. "/probe-bin", ENVTOOLS .. "/srv-bin"
  if vim.uv.fs_stat(P) then return P, S end
  vim.fn.mkdir(P, "p")
  vim.fn.mkdir(S, "p")
  for dst, src in pairs({ [P .. "/julia"] = "fake_julia.sh", [P .. "/R"] = "fake_r.sh", [P .. "/Rscript"] = "fake_r.sh",
                          [S .. "/julia"] = "fake_ls.sh", [S .. "/R"] = "fake_ls.sh" }) do
    assert(vim.uv.fs_symlink(ROOT .. "/tests/lib/lsp/" .. src, dst))
  end
  return P, S
end
-- `broken`: the config's root lookup raises (a number in root_markers makes vim.fs.root raise) once the probe has
-- answered; the config is corrected before the kernel's attach
local function env_case(tag, lang, name, filetype, kernel_argv, cmd, broken)
  reset()
  local P, S = env_tools()
  local D = tmp .. "/" .. tag
  local ks = "jnv-" .. tag
  write(JUPYTER .. "/kernels/" .. ks .. "/kernel.json", vim.json.encode({
    argv = kernel_argv(P), display_name = ks, language = lang,
    env = { JNV_PROBE_SLEEP = "0.8" },
  }))
  local nbpath = D .. "/nb/n.ipynb"
  write(nbpath, vim.json.encode({
    cells = { { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = "x = 1", execution_count = vim.NIL, outputs = {} } },
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = lang, language = lang, name = ks }, language_info = { name = lang } },
  }))
  local log = D .. "/server.log"
  local function configure(good)
    vim.lsp.config[name] = {}
    vim.lsp.config(name, { cmd = cmd(S), filetypes = { filetype }, root_dir = good and (D .. "/nb") or nil,
                           root_markers = (not good) and { 5 } or nil,
                           cmd_env = { JNV_FAKE_LOG = log, JNV_FAKE_NAME = name } })
  end
  configure(not broken)
  local buf = open(nbpath)
  vim.wait(500) -- the open's own attach, which finds no enabled config
  vim.lsp.enable(name)
  vim.wait(200)
  chk(tag .. ": the enable pass is waiting for the kernel's probe (no client yet)", #live(buf, name) == 0)
  if broken then
    vim.wait(2000) -- the probe answers, and the root lookup raises
    chk(tag .. ": the root lookup raised and started nothing", #live(buf, name) == 0 and processes(log) == 0)
    configure(true)
  end
  J._attach_lsp(buf, filetype, nil, {})
  local c = poll_for(function() return wait_client(buf, name, 100) end, 15000)
  vim.wait(500)
  chk(tag .. ": the server starts and the notebook has it", c ~= nil)
  chk(tag .. ": one client of " .. name .. " on the notebook", #live(buf, name) == 1, tostring(#live(buf, name)))
  chk(tag .. ": one initialize and one server process", #methods(log, "initialize") == 1 and processes(log) == 1,
      dump({ #methods(log, "initialize"), processes(log) }))
end
section("A9 a Julia server, the kernel's attach while its probe is in flight", function()
  env_case("a9jl", "julia", "julials", "julia",
    function(P) return { P .. "/julia", "-i", "--color=yes", "kernel.jl", "{connection_file}" } end,
    function(S) return { S .. "/julia", "--startup-file=no", "--history-file=no", "-e", "using LanguageServer; LanguageServer.runserver()" } end)
end)
section("A9 an R server, the kernel's attach while its probe is in flight", function()
  env_case("a9r", "R", "r_language_server", "r",
    function(P) return { P .. "/R", "--slave", "-e", "IRkernel::main()", "--args", "{connection_file}" } end,
    function(S) return { S .. "/R", "--no-echo", "-e", "languageserver::run()" } end)
end)
-- a Julia server whose root lookup raised after the probe answered: that start is over, and the kernel's attach
-- starts the client once the config is right
section("A9 a Julia server whose root lookup raised after its probe, then the kernel's attach", function()
  env_case("a9jlr", "julia", "julials", "julia",
    function(P) return { P .. "/julia", "-i", "--color=yes", "kernel.jl", "{connection_file}" } end,
    function(S) return { S .. "/julia", "--startup-file=no", "--history-file=no", "-e", "using LanguageServer; LanguageServer.runserver()" } end,
    true)
end)

-- the buffer read again while a Python start waits for its root, and the file now holds a Julia notebook: the
-- start of the notebook that went away is abandoned, and no Python server attaches to the Julia notebook
section("A8 the buffer read again as a Julia notebook while the Python start waits for its root", function()
  reset()
  local w = world("a8f")
  local root = w.D .. "/nb"
  local log = slow_config("a8f", "basedpyright", root, 300)
  vim.lsp.config("basedpyright", { root_dir = function(_, cb) vim.defer_fn(function() cb(root) end, 800) end })
  local buf = open(w.path)
  opened(buf)
  local nb1 = NB.get(buf)
  vim.lsp.enable("basedpyright")
  vim.wait(150)
  write(w.path, vim.json.encode({
    cells = { { cell_type = "code", id = "j1", metadata = vim.empty_dict(), source = "x = 1", execution_count = vim.NIL, outputs = {} } },
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = "julia", language = "julia", name = "julia" }, language_info = { name = "julia" } },
  }))
  vim.cmd("edit!")
  chk("A8f: the buffer holds the Julia notebook", poll_for(function()
    local n = NB.get(buf)
    return n ~= nil and n ~= nb1 and vim.b[buf].jupynvim_filetype == "julia"
  end, 8000), tostring(vim.b[buf].jupynvim_filetype))
  vim.wait(2500)
  chk("A8f: no Python server attached to the Julia notebook", #live(buf, "basedpyright") == 0 and processes(log) == 0,
      dump({ #live(buf, "basedpyright"), processes(log) }))
end)

-- ═══ B4: no configuration at all ════════════════════════════════════════════
io.write("-- B4 no configuration\n")
section("B4 no config", function()
  reset()
  local w = world("b4")
  local started = 0
  local cmd = vim.cmd
  vim.cmd = setmetatable({}, { __call = function(_, c, ...)
    if type(c) == "string" and c:find("LspStart", 1, true) then started = started + 1 end
    return cmd(c, ...)
  end, __index = cmd })
  local buf
  local seen = with_timers(function()
    buf = open(w.path)
    vim.wait(WINDOW)
  end)
  vim.cmd = cmd
  chk("B4 nothing is enabled and the plugin enabled nothing", next(vim.lsp._enabled_configs) == nil)
  chk("B4 the notebook has no language server", #servers_of(buf) == 0, dump(servers_of(buf)))
  chk("B4 no timer is armed (BASE: about ten)", seen.lsp == 0, tostring(seen.lsp) .. " " .. sites_of(seen))
  chk("B4 LspStart is not run", started == 0)
  local bad = {}
  for _, n in ipairs(notes) do
    if (n.level or 0) >= vim.log.levels.WARN then bad[#bad + 1] = n.msg end
  end
  chk("B4 nothing is reported", #bad == 0, dump(bad))
  chk("B4 the legacy framework was not looked for on disk", package.loaded["lspconfig.configs"] == nil)
end)

section("B4 lazy.nvim knows no language-server plugin", function()
  reset()
  local w = world("b4l")
  local loads = lazy_world({ "some-other-plugin" })
  local buf = open(w.path)
  vim.wait(300)
  chk("B4 lazy.load is not asked to load a plugin it does not know", #loads == 0, dump(loads))
  chk("B4 and nothing attaches", #servers_of(buf) == 0, dump(servers_of(buf)))
end)

pcall(function() reset() end)
pcall(function() vim.fn.delete(tmp, "rf") end)

if fails == 0 then
  io.write("\nALL ATTACH CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nATTACH: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
