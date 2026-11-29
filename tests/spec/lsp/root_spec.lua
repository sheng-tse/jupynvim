-- A notebook's language server starts in the notebook's own project, whatever
-- Neovim's working directory is (family F8, lua/jupynvim/lsp/root.lua).
--
-- A notebook buffer's 'buftype' is "acwrite", and vim.fs.root(buf, markers)
-- takes the working directory for such a buffer (runtime/lua/vim/fs.lua), so a
-- notebook opened while Neovim sat in another project got that project's
-- language-server root: its pyproject.toml, its Project.toml, its DESCRIPTION,
-- its files to scan. The root is now searched upward from the notebook's own
-- folder, on the machine that holds the notebook, and is the notebook's folder
-- when no marker is found; the server runs in it.
--
-- Every case runs with Neovim's working directory a foreign checkout
-- (<tmp>/cwdrepo: .git/, pyproject.toml, Project.toml, DESCRIPTION) and
-- fake servers (tests/lib/lsp/fake_server.py, one process each, never
-- in-process), one name per member. Each member asserts the client's
-- config.root_dir and first workspace folder, the rootUri and
-- workspaceFolders the server was sent, and for a local notebook the folder
-- the server's process runs in.
--
--   R1  root_markers: the markers above the notebook, in Neovim's own order
--       (a notebook beside its marker, and one under a nearer .git whose
--       outer folder holds a marker of a higher priority)
--   R2  root_markers with no marker above the notebook: its folder
--   R3  nested root_markers (Neovim 0.11.3 and later): Neovim's own lookup
--   R4  a function root_dir that looks markers up with vim.fs.root(buf, ...)
--       (nvim-lspconfig's r_language_server): the marker above the notebook,
--       else its folder (not the home directory, not the working directory);
--       a lookup for another buffer, or with 0, is Neovim's own; vim.fs.root
--       is Neovim's own function again afterwards, also after an error
--   R5  a function root_dir with no vim.fs.root lookup for the buffer: its
--       answer, or the folder for nil; one that never calls on_dir starts
--       nothing, one that fails is logged once and starts nothing, one that
--       calls on_dir twice starts one server
--   R6  a string root_dir is kept
--   R7  no markers and no root_dir: the notebook's folder
--   R8  the server's process runs in the root (cmd_cwd) for a local notebook
--       when the config sets none and the root is a directory
--   R9  a remote notebook: the remote walk from its remote folder with the
--       config's string markers (.git for a function root_dir or none), its
--       cached answer, the folder when the walk finds nothing or fails; no
--       cmd_cwd; the server starts when the walk answers, and the open does
--       not wait for it
--   R10 clients are shared within one root: two notebooks of one folder share
--       a client of a language of the kernel's environment, a notebook of
--       another folder gets its own
--   L   a config enabled after the open, with the working directory changed
--   B8  the lookup budget: no process and no RPC for a local notebook 12
--       folders deep, median <= 1 ms for the seven nvim-lspconfig marker lists;
--       M.attach returns in <= 5 ms while a remote walk is pending
--
-- Beside other sections of a parallel suite (JNV_SECTION_QUIET names a
-- file, given by tests/lib/suite/sections.sh) the host is never quiet: a
-- timed check over its limit is not judged there but deferred, and when no
-- check failed the spec names the deferred checks in that file and ends 0,
-- so the suite runs it again alone, where the load rule decides (a run over
-- its limit fails only when the 1-minute load average before and after it
-- was at most the CPU count, else it is measured again and then reported
-- UNDECIDED and passed, unless JNV_COALESCE_DECIDE=1, which makes it a
-- failure). JNV_COALESCE_FORCE_OVER=1 makes every timed run read as over its
-- limit (the tests of this rule only: tests/spec/suite/timed_beside_spec.sh).
--
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/root_spec.lua" -c 'cquit 3'
-- from the repository root, inside tests/lib/suite/test_env.sh.

local ROOT = vim.fn.getcwd()
package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;./lua/?.lua;./lua/?/init.lua;" .. package.path
vim.opt.runtimepath:prepend(ROOT)

local fails = 0
local QUIET = vim.env.JNV_SECTION_QUIET or ""
local FORCE_OVER = vim.env.JNV_COALESCE_FORCE_OVER == "1"
local DECIDE = vim.env.JNV_COALESCE_DECIDE == "1"
local deferred = {}
local TMP = ""  -- the run's folder, shortened to <tmp> in what is printed
local function short(text)
  text = tostring(text)
  if TMP ~= "" then text = text:gsub(vim.pesc(TMP), "<tmp>") end
  return text
end
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. short(name) .. "\n")
  else io.write("FAIL " .. short(name) .. (detail and ("  -- " .. short(detail)) or "") .. "\n"); fails = fails + 1 end
end
-- what the plugin reports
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
local function real(p) return vim.uv.fs_realpath(p) or p end

-- a timed check: over its limit it is measured again when the host was loaded,
-- and deferred beside other sections of a parallel suite (see the header)
local cpus = vim.uv.available_parallelism()
local function load1() return (vim.uv.loadavg()) end
local function budgeted(label, limit, measure)
  -- the limit held at this machine's speed: times the run's machine factor (tests/lib/suite/machine_factor.lua)
  limit = (package.loaded.jnv_machine_factor or dofile((vim.env.JNV_REPO or vim.fn.getcwd())
    .. "/tests/lib/suite/machine_factor.lua")).limit(limit)
  local lastv
  for _ = 1, 4 do
    local before = load1()
    local v = measure()
    local after_ = load1()
    lastv = v
    local over = v > limit or FORCE_OVER
    if not over then
      chk(("%s: %.3f ms <= %.1f ms"):format(label, v, limit), true)
      return
    end
    if QUIET ~= "" then
      io.write(("  DEFERRED beside other sections (run again alone): %s: %.3f ms > %.1f ms%s (load %.1f/%.1f on %d CPUs)\n")
        :format(label, v, limit, FORCE_OVER and " (JNV_COALESCE_FORCE_OVER=1)" or "", before, after_, cpus))
      deferred[#deferred + 1] = label
      return
    end
    if before <= cpus and after_ <= cpus then
      chk(("%s: %.3f ms <= %.1f ms"):format(label, v, limit), false, ("load %.1f/%.1f on %d CPUs"):format(before, after_, cpus))
      return
    end
  end
  if DECIDE then
    chk(label, false, ("UNDECIDED (JNV_COALESCE_DECIDE=1): load %.1f on %d CPUs, last %.3f ms"):format(load1(), cpus, lastv))
  else
    io.write(("  ok %s UNDECIDED (load %.1f on %d CPUs), last %.3f ms\n"):format(label, load1(), cpus, lastv))
  end
end

-- ── the run's private world ─────────────────────────────────────────────────
local FAKE = ROOT .. "/tests/lib/lsp/fake_server.py"
local CAPS = vim.json.encode({ textDocumentSync = { openClose = true, change = 1 } })
local tmp0 = vim.fn.tempname()
vim.fn.mkdir(tmp0, "p")
local tmp = real(tmp0)
TMP = tmp

local function write(path, text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

-- the kernelspecs of the run: a Julia and an R kernel that are not there, so
-- the kernel's environment probe of a notebook of those languages fails at
-- once and the server starts without it (lsp/env.lua)
local JUPYTER = tmp .. "/jupyter"
write(JUPYTER .. "/kernels/jnv-t8j/kernel.json", vim.json.encode({
  argv = { tmp .. "/no-such-julia", "{connection_file}" }, display_name = "jnv-t8j", language = "julia", env = vim.empty_dict() }))
write(JUPYTER .. "/kernels/jnv-t8r/kernel.json", vim.json.encode({
  argv = { tmp .. "/no-such-R", "{connection_file}" }, display_name = "jnv-t8r", language = "R", env = vim.empty_dict() }))
vim.env.JUPYTER_PATH = JUPYTER .. ((vim.env.JUPYTER_PATH and vim.env.JUPYTER_PATH ~= "") and (":" .. vim.env.JUPYTER_PATH) or "")
vim.env.JULIA_PROJECT, vim.env.JULIA_LOAD_PATH = nil, nil

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
J.setup({ log_level = "warn" })
-- no kernel is ever started: the open's own start is held back
J.start_kernel = function() end
vim.cmd("filetype plugin on")
local ORIG_ROOT = vim.fs.root

-- ── the files ───────────────────────────────────────────────────────────────
-- Neovim's working directory: a checkout with every marker of every config
local W = { cwdrepo = tmp .. "/cwdrepo" }
vim.fn.mkdir(W.cwdrepo .. "/.git", "p")
for _, m in ipairs({ "pyproject.toml", "Project.toml", "DESCRIPTION" }) do write(W.cwdrepo .. "/" .. m, "") end
-- <tmp>/proj holds pyproject.toml; a.ipynb is two folders below it, top.ipynb beside it
W.proj, W.sub = tmp .. "/proj", tmp .. "/proj/sub"
write(W.proj .. "/pyproject.toml", "")
-- no marker anywhere above <tmp>/loose
W.loose = tmp .. "/loose"
-- <tmp>/gitproj holds .git; c.ipynb is in nb below it
W.gitproj = tmp .. "/gitproj"
vim.fn.mkdir(W.gitproj .. "/.git", "p")
-- <tmp>/mono holds pyproject.toml, its folder svc holds .git (a nearer, lower priority marker)
W.mono, W.svc = tmp .. "/mono", tmp .. "/mono/svc"
write(W.mono .. "/pyproject.toml", "")
vim.fn.mkdir(W.svc .. "/.git", "p")
-- folders that are roots a config names
W.elsewhere, W.strroot, W.keepcwd = tmp .. "/elsewhere", tmp .. "/strroot", tmp .. "/keepcwd"
for _, d in ipairs({ W.elsewhere, W.strroot, W.keepcwd, W.loose }) do vim.fn.mkdir(d, "p") end
W.gone = tmp .. "/no-such-folder"

local function write_nb(path, lang)
  local kname = ({ python = "python3", julia = "jnv-t8j", r = "jnv-t8r" })[lang]
  write(path, vim.json.encode({
    cells = {
      { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = "x = 1", execution_count = vim.NIL, outputs = {} },
      { cell_type = "markdown", id = "c2", metadata = vim.empty_dict(), source = "# a title" },
    },
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = lang, language = lang, name = kname }, language_info = { name = lang } },
  }))
  return path
end
local NBS = {
  a = write_nb(W.sub .. "/a.ipynb", "python"),
  top = write_nb(W.proj .. "/top.ipynb", "python"),
  b = write_nb(W.loose .. "/b.ipynb", "python"),
  r = write_nb(W.loose .. "/r.ipynb", "r"),
  c = write_nb(W.gitproj .. "/nb/c.ipynb", "python"),
  m = write_nb(W.svc .. "/m.ipynb", "python"),
  j1 = write_nb(W.sub .. "/j1.ipynb", "julia"),
  j2 = write_nb(W.sub .. "/j2.ipynb", "julia"),
  j3 = write_nb(W.loose .. "/j3.ipynb", "julia"),
}
vim.cmd("cd " .. vim.fn.fnameescape(W.cwdrepo))

-- no marker of any config may sit above the loose folder (or the cases that rely on it prove nothing)
section("precheck", function()
  local markers = { ".git", "pyproject.toml", "setup.py", "setup.cfg", "requirements.txt", "Pipfile", "pyrightconfig.json",
                    "Project.toml", "JuliaProject.toml", "DESCRIPTION", "ruff.toml", ".ruff.toml", "ty.toml", ".Rproj" }
  local bad
  for _, m in ipairs(markers) do
    local hit = vim.fs.find(m, { upward = true, path = W.loose, limit = 1 })[1]
    if hit then bad = hit; break end
  end
  chk("precheck: no root marker above " .. W.loose, bad == nil, "found " .. tostring(bad))
  chk("precheck: Neovim's working directory is the foreign checkout", real(vim.fn.getcwd()) == W.cwdrepo, vim.fn.getcwd())
  local home = vim.uv.os_homedir()
  chk("precheck: the home directory is neither the loose folder nor the checkout",
      home ~= W.loose and home ~= W.cwdrepo, tostring(home))
end)

-- ── servers ─────────────────────────────────────────────────────────────────
local logs = {}
local function server_cmd(name, log)
  return { "python3", "-I", FAKE, "--log", log, "--caps", CAPS, "--name", name }
end
-- one fake server config, one log; `extra` overrides the defaults
local function reg(name, extra)
  local log = tmp .. "/" .. name .. ".log"
  logs[name] = log
  local cfg = { cmd = server_cmd(name, log), filetypes = { "python" } }
  for k, v in pairs(extra or {}) do cfg[k] = v end
  vim.lsp.config(name, cfg)
  return log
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
-- one entry per server process of a log: its header and the initialize params it was sent
local function groups(log)
  local out, cur = {}, nil
  for _, r in ipairs(records(log)) do
    if r.seq == 0 then
      cur = { head = r }
      out[#out + 1] = cur
    elseif cur and r.dir == "in" and r.msg and r.msg.method == "initialize" then
      cur.init = r.msg.params
    end
  end
  return out
end
local function processes(log) return #groups(log) end
-- the last process of the log that was sent this root
local function group_for(log, root)
  local want = vim.uri_from_fname(root)
  local found
  for _, g in ipairs(groups(log)) do
    if g.init and g.init.rootUri == want then found = g end
  end
  return found
end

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
  poll_for(function() return client_of(buf, name) end, ms or 15000)
  return client_of(buf, name)
end

-- every member's check: the client, its root, its workspace folder, what the
-- server was sent, the folder it runs in
--   o.cwd    the folder the process runs in (default: the root); "nvim" is Neovim's own
--   o.remote a remote notebook: no cmd_cwd, no folder asserted
local function member(label, buf, name, root, o)
  o = o or {}
  local c = wait_client(buf, name, o.wait)
  chk(label .. ": the client attached", c ~= nil, dump(servers_of(buf)))
  if not c then return end
  chk(label .. ": config.root_dir is " .. root, c.config.root_dir == root, tostring(c.config.root_dir))
  local wf = c.workspace_folders and c.workspace_folders[1]
  chk(label .. ": the first workspace folder is " .. root,
      wf ~= nil and wf.name == root and wf.uri == vim.uri_from_fname(root), dump(c.workspace_folders))
  local g = group_for(logs[name], c.config.root_dir) or group_for(logs[name], root)
  local sent = g and g.init or {}
  chk(label .. ": the server was sent rootUri and workspaceFolders of " .. root,
      sent.rootUri == vim.uri_from_fname(root) and sent.workspaceFolders ~= nil and sent.workspaceFolders[1] ~= nil
        and sent.workspaceFolders[1].uri == vim.uri_from_fname(root) and sent.workspaceFolders[1].name == root,
      dump({ sent.rootUri, sent.workspaceFolders }))
  if o.remote then
    chk(label .. ": no cmd_cwd for a remote notebook", c.config.cmd_cwd == nil, tostring(c.config.cmd_cwd))
  elseif g then
    local want = o.cwd == "nvim" and W.cwdrepo or (o.cwd or root)
    chk(label .. ": the server runs in " .. want, g.head.cwd ~= nil and real(g.head.cwd) == real(want), tostring(g.head.cwd))
  end
  return c
end

-- every notebook wiped, every server stopped, nothing enabled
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
  vim.cmd("cd " .. vim.fn.fnameescape(W.cwdrepo))
  notes = {}
end
local function open(path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local buf = vim.fn.bufnr(path)
  vim.wait(8000, function() return NB.get(buf) ~= nil and vim.b[buf].jupynvim_filetype ~= nil end, 20)
  return buf
end
-- enable the configs, then open the notebook (the open attaches them)
local function enabled_open(names, path)
  reset()
  for _, n in ipairs(names) do vim.lsp.enable(n) end
  return open(path)
end

-- ── the configs of the members ──────────────────────────────────────────────
local HOME = vim.uv.os_homedir()
reg("rmark", { root_markers = { "pyproject.toml", ".git" } })
reg("rgit", { root_markers = { ".git", "pyproject.toml" } })
reg("rnest", { root_markers = { { "pyproject.toml", "setup.py" }, ".git" } })
-- nvim-lspconfig's r_language_server form
reg("rfn", { filetypes = { "python", "r" },
  root_dir = function(bufnr, on_dir) on_dir(vim.fs.root(bufnr, ".git") or vim.uv.os_homedir()) end })
-- the same with the current buffer
reg("rfn0", { root_dir = function(_, on_dir) on_dir(vim.fs.root(0, ".git") or vim.uv.os_homedir()) end })
-- the same, looked up with the notebook's own path
reg("rfnpath", { root_dir = function(bufnr, on_dir)
  on_dir(vim.fs.root(vim.api.nvim_buf_get_name(bufnr), ".git") or vim.uv.os_homedir())
end })
-- two lookups, the second finds it
reg("rfn2", { root_dir = function(bufnr, on_dir)
  on_dir(vim.fs.root(bufnr, "Project.toml") or vim.fs.root(bufnr, ".git") or vim.uv.os_homedir())
end })
-- a lookup for a file of another project is Neovim's own: the notebook asked nothing
local OTHER = W.gitproj .. "/other.txt"
reg("rother", { root_dir = function(_, on_dir)
  local other = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_name(other, OTHER)
  local r = vim.fs.root(other, ".git")
  vim.api.nvim_buf_delete(other, { force = true })
  on_dir(r)
end })
reg("rname", { root_dir = function(_, on_dir) on_dir(W.elsewhere) end })
reg("rnil", { root_dir = function(_, on_dir) on_dir(nil) end })
reg("rnever", { root_dir = function() end })
reg("rtwice", { root_dir = function(_, on_dir) on_dir(W.elsewhere); on_dir(W.strroot) end })
reg("rboom", { root_dir = function() error("a root_dir that fails") end })
reg("rstr", { root_dir = W.strroot })
reg("rgone", { root_dir = W.gone })
reg("rnone")
reg("rcwd", { root_markers = { "pyproject.toml", ".git" }, cmd_cwd = W.keepcwd })
reg("rlate", { root_markers = { "pyproject.toml", ".git" } })
reg("rlatefn", { root_dir = function(bufnr, on_dir) on_dir(vim.fs.root(bufnr, "pyproject.toml") or HOME) end })
reg("rjl", { filetypes = { "julia" }, root_markers = { "pyproject.toml" } })

local function restored() return vim.fs.root == ORIG_ROOT end

-- ═══ R1 R3 R4 R5 R6 R7 R8: a.ipynb, two folders under proj, Neovim in cwdrepo ═══
io.write("-- a.ipynb (proj/sub)\n")
section("a.ipynb", function()
  local names = { "rmark", "rgit", "rnest", "rfn", "rfn0", "rfnpath", "rfn2", "rother", "rname", "rnil", "rstr", "rgone", "rnone", "rcwd" }
  local buf = enabled_open(names, NBS.a)
  member("R1 root_markers on a.ipynb", buf, "rmark", W.proj)
  member("R1 root_markers in another order on a.ipynb", buf, "rgit", W.proj)
  if vim.fn.has("nvim-0.11.3") == 1 then
    member("R3 nested root_markers on a.ipynb", buf, "rnest", W.proj)
  else
    io.write("  n/a R3 nested root_markers need Neovim 0.11.3\n")
  end
  -- no .git above a.ipynb: the lookups find nothing, so the folder, not HOME and not cwdrepo
  member("R4 lspconfig r_language_server form on a.ipynb (no .git above)", buf, "rfn", W.sub)
  member("R4 the same with vim.fs.root(0, ...)", buf, "rfn0", W.sub)
  member("R4 the same with the notebook's own path", buf, "rfnpath", W.sub)
  member("R4 two lookups, none found", buf, "rfn2", W.sub)
  member("R4 a lookup for another buffer is Neovim's own", buf, "rother", W.gitproj)
  member("R5 a function root_dir with no lookup keeps its answer", buf, "rname", W.elsewhere)
  member("R5 a function root_dir answering nil gives the folder", buf, "rnil", W.sub)
  member("R6 a string root_dir is kept", buf, "rstr", W.strroot)
  member("R6 a string root_dir that is no folder is kept, the server runs in Neovim's folder", buf, "rgone", W.gone,
    { cwd = "nvim" })
  member("R7 no markers and no root_dir: the notebook's folder", buf, "rnone", W.sub)
  member("R8 a config's own cmd_cwd is kept", buf, "rcwd", W.proj, { cwd = W.keepcwd })
  chk("R4 vim.fs.root is Neovim's own function again", restored(), tostring(vim.fs.root))
end)

-- a function root_dir that never answers, answers twice or fails
section("function root_dir edge cases", function()
  local buf = enabled_open({ "rmark", "rnever", "rtwice", "rboom", "rnone" }, NBS.top)
  member("R5 on_dir called twice: the first answer", buf, "rtwice", W.elsewhere)
  member("the other servers of the notebook are not kept from starting by one that fails", buf, "rmark", W.proj)
  member("the other servers of the notebook are not kept from starting by one that never answers", buf, "rnone", W.proj)
  vim.wait(300)
  chk("R5 a root_dir that never calls on_dir starts nothing", client_of(buf, "rnever") == nil and processes(logs.rnever) == 0,
      tostring(processes(logs.rnever)))
  chk("R5 on_dir called twice starts one server", processes(logs.rtwice) == 1, tostring(processes(logs.rtwice)))
  chk("R5 a root_dir that fails starts nothing", client_of(buf, "rboom") == nil and processes(logs.rboom) == 0,
      tostring(processes(logs.rboom)))
  local function boom_notes()
    local n = 0
    for _, x in ipairs(notes) do
      if x.msg:find("^jupynvim LSP rboom: root_dir: ") and x.msg:find("a root_dir that fails", 1, true) then n = n + 1 end
    end
    return n
  end
  chk("R5 a root_dir that fails is reported as jupynvim LSP rboom: root_dir: <error>", boom_notes() == 1, dump(notes))
  J._attach_lsp(buf, "python")
  vim.wait(200)
  chk("R5 and reported once", boom_notes() == 1, dump(notes))
  chk("R4 vim.fs.root is Neovim's own function again, also after an error", restored(), tostring(vim.fs.root))
end)

-- the notebook beside its marker, and under a nearer .git of a folder holding a marker of a higher priority
section("top.ipynb and m.ipynb", function()
  local buf = enabled_open({ "rmark", "rgit", "rnest" }, NBS.top)
  member("R1 a notebook in the folder of its marker", buf, "rmark", W.proj)
  buf = enabled_open({ "rmark", "rgit", "rnest" }, NBS.m)
  -- Neovim looks the first marker up through every folder above before the next one
  local want_pri = ORIG_ROOT(NBS.m, { "pyproject.toml", ".git" })
  local want_git = ORIG_ROOT(NBS.m, { ".git", "pyproject.toml" })
  chk("R1 the spec's expectation is Neovim's own lookup from the notebook's path",
      want_pri == W.mono and want_git == W.svc, dump({ want_pri, want_git }))
  member("R1 pyproject.toml first: the folder above the nearer .git", buf, "rmark", W.mono)
  member("R1 .git first: the nearer .git", buf, "rgit", W.svc)
  if vim.fn.has("nvim-0.11.3") == 1 then
    member("R3 nested root_markers: Neovim's own lookup", buf, "rnest", W.mono)
  end
end)

-- ═══ R2 R4 R7 R8: b.ipynb, no marker above it ═══
io.write("-- b.ipynb (loose)\n")
section("b.ipynb", function()
  local buf = enabled_open({ "rmark", "rnest", "rfn", "rnone", "rcwd" }, NBS.b)
  member("R2 root_markers on b.ipynb (nothing above): the notebook's folder", buf, "rmark", W.loose)
  if vim.fn.has("nvim-0.11.3") == 1 then member("R2 nested root_markers on b.ipynb", buf, "rnest", W.loose) end
  member("R4 lspconfig r_language_server form on b.ipynb: the folder, not the home directory", buf, "rfn", W.loose)
  member("R7 no markers and no root_dir on b.ipynb", buf, "rnone", W.loose)
  member("R8 a config's own cmd_cwd is kept (root_markers, nothing above)", buf, "rcwd", W.loose, { cwd = W.keepcwd })
end)

-- ═══ R4 R7: c.ipynb under gitproj/.git ═══
io.write("-- c.ipynb (gitproj/nb)\n")
section("c.ipynb", function()
  local buf = enabled_open({ "rmark", "rfn", "rfn0", "rfnpath", "rfn2", "rnone" }, NBS.c)
  member("R1 root_markers on c.ipynb: .git above it", buf, "rmark", W.gitproj)
  member("R4 lspconfig r_language_server form on c.ipynb: the .git above it", buf, "rfn", W.gitproj)
  member("R4 the same with vim.fs.root(0, ...)", buf, "rfn0", W.gitproj)
  member("R4 the same with the notebook's own path", buf, "rfnpath", W.gitproj)
  member("R4 two lookups, the second finds it", buf, "rfn2", W.gitproj)
  member("R7 no markers and no root_dir on c.ipynb: its folder", buf, "rnone", W.gitproj .. "/nb")
  chk("R4 vim.fs.root is Neovim's own function again", restored(), tostring(vim.fs.root))
end)

-- ═══ R4: r.ipynb (an R notebook) beside no marker ═══
io.write("-- r.ipynb (loose, R)\n")
section("r.ipynb", function()
  local buf = enabled_open({ "rfn" }, NBS.r)
  chk("R4 r.ipynb is an R notebook", vim.bo[buf].filetype == "r", vim.bo[buf].filetype)
  local c = member("R4 lspconfig r_language_server form on r.ipynb: the folder", buf, "rfn", W.loose)
  chk("R4 neither the home directory nor the working directory",
      c ~= nil and c.config.root_dir ~= HOME and c.config.root_dir ~= W.cwdrepo, tostring(c and c.config.root_dir))
  chk("R4 vim.fs.root is Neovim's own function again", restored(), tostring(vim.fs.root))
end)

-- ═══ L: a config enabled after the open, in another working directory ═══
io.write("-- late enable\n")
section("late enable", function()
  reset()
  local buf = open(NBS.a)
  vim.cmd("cd " .. vim.fn.fnameescape(W.gitproj))
  chk("L Neovim's working directory is the gitproj checkout", real(vim.fn.getcwd()) == W.gitproj, vim.fn.getcwd())
  vim.lsp.enable({ "rlate", "rlatefn" })
  member("L root_markers enabled after the open, in another working directory", buf, "rlate", W.proj, { cwd = W.proj })
  member("L a function root_dir enabled after the open (home directory fallback never used)", buf, "rlatefn", W.proj, { cwd = W.proj })
  chk("L vim.fs.root is Neovim's own function again", restored(), tostring(vim.fs.root))
  vim.cmd("cd " .. vim.fn.fnameescape(W.cwdrepo))
end)

-- ═══ R10: clients shared within one root ═══
io.write("-- shared clients\n")
section("R10", function()
  reset()
  vim.lsp.enable("rjl")
  local b1, b2 = open(NBS.j1), open(NBS.j2)
  local c1 = wait_client(b1, "rjl")
  local c2 = wait_client(b2, "rjl")
  chk("R10 two Julia notebooks of one folder share one client", c1 ~= nil and c2 ~= nil and c1.id == c2.id,
      dump({ c1 and c1.id, c2 and c2.id }))
  chk("R10 the shared client's root is the folder holding pyproject.toml", c1 ~= nil and c1.config.root_dir == W.proj,
      tostring(c1 and c1.config.root_dir))
  local b3 = open(NBS.j3)
  local c3 = wait_client(b3, "rjl")
  chk("R10 a Julia notebook of another folder gets another client",
      c3 ~= nil and c1 ~= nil and c3.id ~= c1.id and c3.config.root_dir == W.loose, dump({ c3 and c3.id, c3 and c3.config.root_dir }))
  vim.wait(300)
  chk("R10 two server processes, one per root", processes(logs.rjl) == 2, tostring(processes(logs.rjl)))
  chk("R10 the shared client serves both notebooks", c1 ~= nil and c1.attached_buffers[b1] and c1.attached_buffers[b2],
      dump(c1 and c1.attached_buffers))
  member("R8 the Julia server of proj runs in proj", b1, "rjl", W.proj)
end)

-- ═══ R9: a remote notebook ═══
io.write("-- remote notebook\n")
local REMOTE = "t8rstub"
section("R9 remote", function()
  reset()
  local rhome = tmp .. "/t8r-home"
  vim.fn.mkdir(rhome, "p")
  J.config.remote = J.config.remote or {}
  J.config.remote[REMOTE] = {
    host = REMOTE .. ".invalid",
    transport_cmd = { "env", "JNV_SIDE=remote", "HOME=" .. rhome,
                      vim.env.JUPYNVIM_TEST_CORE or (ROOT .. "/core/target/release/jupynvim-core") },
  }
  J.use_remote(REMOTE)
  local cl = J.client_for(REMOTE)
  -- the stub answers the remote walk (the `run` call that holds an sh script) as the case says
  local runs = {}
  local mode = { answer = nil, hold = false, err = nil, passthrough = true }
  local held = {}
  local orig_call = getmetatable(cl).__index.call
  cl.call = function(self, method, params, cb)
    if method == "run" and type(params) == "table" and type(params.argv) == "table" and params.argv[1] == "sh"
        and tostring(params.argv[3]):find("while [ \"$d\" != / ]", 1, true) then
      runs[#runs + 1] = params.argv[3]
      if mode.passthrough then return orig_call(self, method, params, cb) end
      local function answer()
        if mode.err then return cb(mode.err) end
        return cb(nil, { stdout = mode.answer or "", stderr = "", code = 0 })
      end
      if mode.hold then
        held[#held + 1] = answer
      else
        vim.schedule(answer)
      end
      return
    end
    return orig_call(self, method, params, cb)
  end
  local function release()
    local fs = held
    held = {}
    for _, f in ipairs(fs) do f() end
  end
  local function is_remote(buf)
    local nb = buf and NB.get(buf)
    return nb ~= nil and nb.alias == REMOTE and vim.api.nvim_buf_get_name(buf):sub(1, 1) == "/"
  end
  local function open_remote(path)
    local buf = J.open(path, { alias = REMOTE })
    vim.wait(8000, function() return buf ~= nil and NB.get(buf) ~= nil and vim.b[buf].jupynvim_filetype ~= nil end, 20)
    return buf
  end
  local function script_of(n) return runs[n] or "" end

  local R = {
    proj = write_nb(rhome .. "/proj/sub/n.ipynb", "python"),
    proj2 = write_nb(rhome .. "/proj/sub/o.ipynb", "python"),
    empty = write_nb(rhome .. "/empty/sub/n.ipynb", "python"),
    fn = write_nb(rhome .. "/fnp/sub/n.ipynb", "python"),
    str = write_nb(rhome .. "/strp/sub/n.ipynb", "python"),
    fail = write_nb(rhome .. "/failp/sub/n.ipynb", "python"),
    real = write_nb(rhome .. "/realp/deep/er/n.ipynb", "python"),
    wipe = write_nb(rhome .. "/wipe/sub/n.ipynb", "python"),
  }
  write(rhome .. "/realp/pyproject.toml", "")
  local function hold_attach_timing()
    local times = {}
    local orig = J._attach_lsp
    J._attach_lsp = function(...)
      local t0 = vim.uv.hrtime()
      local ok, e = pcall(orig, ...)
      times[#times + 1] = (vim.uv.hrtime() - t0) / 1e6
      if not ok then error(e, 0) end
    end
    return times, function() J._attach_lsp = orig end
  end

  -- R9 the walk answers the project folder; the open does not wait for it
  mode = { answer = rhome .. "/proj\n", hold = true }
  reset()
  vim.lsp.enable({ "rmark", "rfn", "rstr" })
  local times, unwrap = hold_attach_timing()
  local n_before = processes(logs.rmark)
  local buf = open_remote(R.proj)
  unwrap()
  chk("R9 the notebook is open on its remote, its buffer named by the bare remote path", is_remote(buf),
      tostring(buf and NB.get(buf) and NB.get(buf).alias) .. " " .. tostring(buf and vim.api.nvim_buf_get_name(buf)))
  vim.wait(500)
  chk("R9 the walk is pending: rmark's server is not started", client_of(buf, "rmark") == nil and processes(logs.rmark) == n_before,
      tostring(processes(logs.rmark) - n_before))
  -- B8: the open's own attach (M._attach_lsp, the plugin's hook) and five more while the walk is pending return at once
  budgeted("B8 M.attach returns while a remote walk is pending (median of 6 calls)", 5, function()
    local ms = { times[1] }
    for _ = 1, 5 do
      local t0 = vim.uv.hrtime()
      J._attach_lsp(buf, "python")
      ms[#ms + 1] = (vim.uv.hrtime() - t0) / 1e6
    end
    table.sort(ms)
    io.write(("    M.attach with the walk pending: %s ms\n"):format(table.concat(vim.tbl_map(function(x) return ("%.2f"):format(x) end, ms), " ")))
    return ms[math.ceil(#ms / 2)]
  end)
  local walks = #runs
  chk("R9 a walk of rmark and one of rfn asked of the remote (rstr's string root_dir asks none)", walks >= 2, tostring(walks))
  local script_rmark
  for _, s in ipairs(runs) do if s:find("'pyproject.toml' '.git'", 1, true) then script_rmark = s end end
  chk("R9 the remote walk starts at the notebook's remote folder and has the config's markers",
      script_rmark ~= nil and script_rmark:find("d='" .. rhome .. "/proj/sub';", 1, true) ~= nil, dump(runs))
  local script_fn
  for _, s in ipairs(runs) do if s:find("for m in '.git';", 1, true) then script_fn = s end end
  chk("R9 a function root_dir walks with .git", script_fn ~= nil and script_fn:find("d='" .. rhome .. "/proj/sub';", 1, true) ~= nil, dump(runs))
  release()
  member("R9 rmark: the project folder the remote walk answered", buf, "rmark", rhome .. "/proj", { remote = true })
  member("R9 rfn: the folder the remote walk answered", buf, "rfn", rhome .. "/proj", { remote = true })
  member("R9 rstr: a string root_dir is kept", buf, "rstr", W.strroot, { remote = true })
  vim.wait(300)
  chk("R9 the walks that were pending at once start one server process, not one each", (function()
    local n = 0
    for _, g in ipairs(groups(logs.rmark)) do if g.init and g.init.rootUri == vim.uri_from_fname(rhome .. "/proj") then n = n + 1 end end
    return n == 1
  end)(), tostring(processes(logs.rmark)))
  -- a second notebook of the same remote folder: cached, no second walk, the same client
  local before = #runs
  mode = { answer = rhome .. "/proj\n" }
  local buf2 = open_remote(R.proj2)
  local c1 = client_of(buf, "rmark")
  local c2 = wait_client(buf2, "rmark")
  chk("R9 a second notebook of the folder: one cached answer, no second remote walk", #runs == before, tostring(#runs - before))
  chk("R9 and the same client", c1 ~= nil and c2 ~= nil and c1.id == c2.id)

  -- an empty answer: the notebook's remote folder
  mode = { answer = "" }
  reset()
  vim.lsp.enable({ "rmark" })
  local be = open_remote(R.empty)
  member("R9 an empty answer: the notebook's remote folder", be, "rmark", rhome .. "/empty/sub", { remote = true })

  -- a failed walk: the folder
  mode = { err = "ssh went away" }
  reset()
  vim.lsp.enable({ "rmark" })
  local bf = open_remote(R.fail)
  member("R9 a walk that fails: the notebook's remote folder", bf, "rmark", rhome .. "/failp/sub", { remote = true })

  -- a function root_dir: the walk with .git, answered
  mode = { answer = rhome .. "/fnp\n" }
  reset()
  local n0 = #runs
  vim.lsp.enable({ "rfn" })
  local bn = open_remote(R.fn)
  member("R9 a function root_dir: the folder the .git walk answered", bn, "rfn", rhome .. "/fnp", { remote = true })
  chk("R9 and the walk looked for .git only", runs[n0 + 1] ~= nil and runs[n0 + 1]:find("for m in '.git';", 1, true) ~= nil,
      tostring(runs[n0 + 1]))

  -- a string root_dir asks the remote nothing
  mode = { answer = "never\n" }
  reset()
  n0 = #runs
  vim.lsp.enable({ "rstr" })
  local bs = open_remote(R.str)
  member("R9 a string root_dir is kept for a remote notebook", bs, "rstr", W.strroot, { remote = true })
  chk("R9 and no remote walk is made for it", #runs == n0, tostring(#runs - n0))

  -- a notebook closed while its walk is pending starts nothing
  mode = { answer = rhome .. "/wipe\n", hold = true }
  reset()
  vim.lsp.enable({ "rmark" })
  local bw = open_remote(R.wipe)
  vim.wait(300)
  pcall(vim.cmd, "bwipeout! " .. bw)
  if NB.get(bw) then NB.remove(bw) end
  local n_wipe = processes(logs.rmark)
  release()
  vim.wait(500)
  chk("R9 a notebook closed while its walk is pending starts no server and reports nothing",
      processes(logs.rmark) == n_wipe and #notes == 0, dump({ processes(logs.rmark) - n_wipe, notes }))

  -- the real remote: the walk runs on the backend (here the same machine) and finds the marker
  mode = { passthrough = true }
  reset()
  vim.lsp.enable({ "rmark", "rfn" })
  local br = open_remote(R.real)
  member("R9 the real remote walk finds pyproject.toml above the notebook", br, "rmark", rhome .. "/realp", { remote = true })
  member("R9 the real remote walk of a function root_dir finds nothing (.git): the remote folder", br, "rfn",
    rhome .. "/realp/deep/er", { remote = true })

  cl.call = nil
  pcall(J.use_local)
end)

-- ═══ B8: the lookup budget ═══
io.write("-- budget B8\n")
section("B8", function()
  -- the seven marker lists of nvim-lspconfig's Python, Julia and R servers, and its r_language_server function
  local LISTS = {
    pyright = { "pyrightconfig.json", "pyproject.toml", "setup.py", "setup.cfg", "requirements.txt", "Pipfile", ".git" },
    basedpyright = { "pyrightconfig.json", "pyproject.toml", "setup.py", "setup.cfg", "requirements.txt", "Pipfile", ".git" },
    pylsp = { "pyproject.toml", "setup.py", "setup.cfg", "requirements.txt", "Pipfile", ".git" },
    ruff = { "pyproject.toml", "ruff.toml", ".ruff.toml", ".git" },
    ty = { "ty.toml", "pyproject.toml", ".git" },
    julials = { "Project.toml", "JuliaProject.toml", ".git" },
    r_language_server = { ".git", "DESCRIPTION", ".Rproj" },
  }
  -- a notebook 12 folders deep; the only marker is at the top of those folders
  local deep = tmp .. "/b8"
  vim.fn.mkdir(deep .. "/.git", "p")
  for i = 1, 12 do deep = deep .. "/d" .. i end
  local path = write_nb(deep .. "/n.ipynb", "python")
  reset()
  local buf = open(path)
  chk("B8 the notebook is open 12 folders deep", NB.get(buf) ~= nil and select(2, path:gsub("/d%d+", "")) == 12)
  local RT = require("jupynvim.lsp.root")
  local procs, rpcs = 0, 0
  local function count(tbl, key)
    local orig = tbl[key]
    tbl[key] = function(...) procs = procs + 1; return orig(...) end
    return function() tbl[key] = orig end
  end
  local undo = {
    count(vim, "system"), count(vim.fn, "system"), count(vim.fn, "jobstart"), count(vim.uv, "spawn"),
  }
  local cl = J._live_client and J._live_client(NB.get(buf))
  local orig_call, orig_sync
  if cl then
    orig_call, orig_sync = cl.call, cl.call_sync
    cl.call = function(self, ...) rpcs = rpcs + 1; return getmetatable(cl).__index.call(self, ...) end
    cl.call_sync = function(self, ...) rpcs = rpcs + 1; return getmetatable(cl).__index.call_sync(self, ...) end
  end
  local function median(list) table.sort(list); return list[math.ceil(#list / 2)] end
  local function lookup(cfg)
    local got
    local t0 = vim.uv.hrtime()
    RT.find(buf, "b8", cfg, function(root) got = root end)
    return (vim.uv.hrtime() - t0) / 1e6, got
  end
  local worst, worst_name = 0, ""
  local wrong = {}
  budgeted("B8 root lookup 12 folders deep, seven marker lists and the function form (median of 20 each, the worst)", 1, function()
    worst, worst_name = 0, ""
    local cfgs = {}
    for name, list in pairs(LISTS) do cfgs[#cfgs + 1] = { name = name, cfg = { root_markers = list } } end
    cfgs[#cfgs + 1] = { name = "r_language_server (function)", cfg = { root_dir = function(bufnr, on_dir)
      on_dir(vim.fs.root(bufnr, ".git") or vim.uv.os_homedir())
    end } }
    for _, e in ipairs(cfgs) do
      local times = {}
      for i = 1, 20 do
        local ms, got = lookup(e.cfg)
        times[i] = ms
        if got ~= tmp .. "/b8" and not (e.name == "julials" and got == tmp .. "/b8") then wrong[e.name] = got end
      end
      local m = median(times)
      if m > worst then worst, worst_name = m, e.name end
    end
    return worst
  end)
  io.write(("    the slowest list: %s, median %.3f ms\n"):format(worst_name, worst))
  chk("B8 every list found the marker at the top of the 12 folders", next(wrong) == nil, dump(wrong))
  for _, u in ipairs(undo) do u() end
  if cl then cl.call, cl.call_sync = orig_call, orig_sync end
  chk("B8 no process was started by a lookup", procs == 0, tostring(procs))
  chk("B8 no RPC was sent by a lookup", rpcs == 0, tostring(rpcs))
end)

pcall(function() reset() end)
pcall(function() vim.fn.delete(tmp0, "rf") end)

if fails == 0 and #deferred > 0 then
  local f = assert(io.open(QUIET, "w"))
  f:write(("%d timing check(s) over their limit beside other sections: %s\n"):format(#deferred,
    table.concat(deferred, "; ")))
  f:close()
  io.write(("\n%d TIMING CHECK(S) DEFERRED: the suite runs this spec again alone\n"):format(#deferred))
  vim.cmd("qa!")
elseif fails == 0 then
  io.write("\nALL ROOT CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nROOT: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
