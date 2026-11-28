-- The pinned LazyVim fixture (tests/fixtures/lazyvim): the config a LazyVim
-- user has, which the fast-open measurements and the first-frame screen run
-- jupynvim under. This spec reads the files as Neovim runs them, with no
-- plugin installed and no network: lazy.nvim is a stand-in that records what
-- it is given, and git is a script that records its arguments. The real
-- plugins, the merged options and the pins are checked against a bootstrapped
-- fixture by `bash tests/lib/open/lazyvim.sh check`.
--
-- What is checked, by rule:
--   Z0  the fixture's seven files are there
--   Z1  init.lua: with no lazy.nvim clone and no JNV_LAZYVIM_BOOTSTRAP the
--       start errors "LazyVim fixture not bootstrapped" and runs no git; with
--       JNV_LAZYVIM_BOOTSTRAP=1 it clones lazy.nvim into stdpath("data")/lazy
--       and checks out the commit lazy-lock.json pins, and with a clone there
--       it runs nothing but lazy.setup
--   Z2  init.lua puts JNV_TS_SITE_DIR first on the runtimepath (the run's
--       parsers) and sets vim.g.lazyvim_check_order to false; with no
--       JNV_TS_SITE_DIR it adds nothing
--   Z3  lazy.lua: the LazyVim import and the five extras (coding.mini-surround,
--       coding.yanky, editor.dial, lang.json, lang.python) before the user's
--       plugins; defaults lazy false and version false; install.missing only
--       with JNV_LAZYVIM_BOOTSTRAP=1, and the module cache (vim.loader) is on
--       except then; the checker, change detection and rocks off; the lockfile in stdpath("config"); the five rtp plugins disabled
--   Z4  plugins/jupynvim.lua is the user's shape: the repo as a local plugin
--       named jupynvim, loaded at start with priority 60, whose config calls
--       setup({})
--   Z5  plugins/offline.lua: the treesitter, mason and mason-lspconfig
--       ensure_installed lists end up empty, the builds of treesitter and
--       mason are off, mason's own refresh of its registry is off, every lspconfig server that is
--       not disabled gets mason = false (a bare `true` becomes a table), and
--       a disabled server and the "*" entry are left as they were
--   Z6  options.lua: with JNV_FASTOPEN_HOOKS set it loads that file and calls
--       on_lazyload("jupynvim") once; with none set it loads nothing
--   Z7  lazy-lock.json and lazyvim.json parse: every pin is a 40 digit commit,
--       lazy.nvim, LazyVim and the plugins of the extras are pinned, and
--       lazyvim.json is at the version LazyVim writes, so it asks for no
--       migration and no news
-- Run from the repo root through tests/lib/suite/test_env.sh.
vim.opt.runtimepath:prepend(vim.fn.getcwd())

local uv = vim.uv
local REPO = vim.fn.getcwd()
local FIX = REPO .. "/tests/fixtures/lazyvim"

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end

local function read(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end
local function write(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

local TMP = vim.env.TMPDIR
if not TMP or TMP == "" then
  io.write("FAIL lazyvim_fixture_spec must run under tests/lib/suite/test_env.sh (no TMPDIR)\n")
  vim.cmd("cquit 1")
end
local WORK = vim.fn.tempname()
vim.fn.mkdir(WORK, "p")

-- every file the fixture is made of
local FILES = {
  "init.lua", "lazy-lock.json", "lazyvim.json", "lua/config/lazy.lua", "lua/config/options.lua",
  "lua/plugins/jupynvim.lua", "lua/plugins/offline.lua",
}
local missing = {}
for _, rel in ipairs(FILES) do
  if not uv.fs_stat(FIX .. "/" .. rel) then missing[#missing + 1] = rel end
end
chk("Z0 the fixture has all of its files", #missing == 0, "missing " .. table.concat(missing, ", "))
if #missing > 0 then
  io.write("lazyvim_fixture_spec: " .. fails .. " FAIL\n")
  vim.cmd("cquit 1")
end

-- the lockfile's pins
local lock = vim.json.decode(read(FIX .. "/lazy-lock.json"))

-- A config dir holding a copy of the fixture, and a data dir the case fills.
-- Returns the env a child Neovim runs with.
local n_home = 0
local function home(extra)
  n_home = n_home + 1
  local h = WORK .. "/h" .. n_home
  vim.fn.mkdir(h .. "/config", "p")
  vim.fn.mkdir(h .. "/data", "p")
  vim.fn.mkdir(h .. "/state", "p")
  vim.fn.mkdir(h .. "/cache", "p")
  vim.fn.system({ "cp", "-R", FIX, h .. "/config/nvim" })
  local env = {
    XDG_CONFIG_HOME = h .. "/config", XDG_DATA_HOME = h .. "/data",
    XDG_STATE_HOME = h .. "/state", XDG_CACHE_HOME = h .. "/cache",
    JNV_REPO = REPO,
    JNV_STUB_OUT = h .. "/setup.json",
    JNV_LAZYVIM_BOOTSTRAP = "", JNV_TS_SITE_DIR = "", JNV_FASTOPEN_HOOKS = "",
  }
  for k, v in pairs(extra or {}) do env[k] = v end
  return h, env
end

-- a lazy.nvim that records its setup() call, as the Lua files of a clone
local STUB_LAZY = [[
local M = {}
function M.setup(opts)
  local f = assert(io.open(vim.env.JNV_STUB_OUT, "w"))
  f:write(vim.json.encode({
    opts = opts, rtp = vim.o.rtp, check_order = vim.g.lazyvim_check_order,
    config = vim.fn.stdpath("config"),
  }))
  f:close()
end
return M
]]

-- a git that logs its arguments one line per call; a clone makes the stub
local FAKE_GIT = [[#!/bin/sh
printf '%s\n' "$*" >> "$JNV_FAKE_GIT_LOG"
case "$1" in
  clone)
    for last; do :; done
    mkdir -p "$last/lua/lazy"
    cat "$JNV_STUB_LAZY_FILE" > "$last/lua/lazy/init.lua"
    ;;
esac
exit 0
]]

local NVIM = vim.v.progpath
-- run a child Neovim on a home; returns exit code, stdout+stderr, the setup record
local function run_child(h, env, path_prefix)
  local full = vim.tbl_extend("force", {}, env)
  if path_prefix then full.PATH = path_prefix .. ":" .. vim.env.PATH end
  local r = vim.system({ NVIM, "--headless", "+qa" }, { env = full, text = true, timeout = 60000 }):wait()
  local rec = read(env.JNV_STUB_OUT)
  return r.code, (r.stdout or "") .. (r.stderr or ""), rec and vim.json.decode(rec) or nil
end

local stub_lazy_file = WORK .. "/stub_lazy.lua"
write(stub_lazy_file, STUB_LAZY)
local bin = WORK .. "/bin"
write(bin .. "/git", FAKE_GIT)
vim.fn.system({ "chmod", "+x", bin .. "/git" })

-- Z1 an unbootstrapped data dir
do
  local h, env = home({ JNV_FAKE_GIT_LOG = WORK .. "/git1.log", JNV_STUB_LAZY_FILE = stub_lazy_file })
  local code, out, rec = run_child(h, env, bin)
  chk("Z1 no clone and no bootstrap variable: the start says the fixture is not bootstrapped",
    out:find("LazyVim fixture not bootstrapped", 1, true) ~= nil, out)
  chk("Z1 ... and lazy.setup never ran", rec == nil)
  chk("Z1 ... and git never ran", read(WORK .. "/git1.log") == nil, read(WORK .. "/git1.log"))
  chk("Z1 ... and nothing was cloned", not uv.fs_stat(h .. "/data/nvim/lazy"))
end

-- Z1 the bootstrap clones lazy.nvim at its pin, then runs lazy.setup
do
  local h, env = home({
    JNV_FAKE_GIT_LOG = WORK .. "/git2.log", JNV_STUB_LAZY_FILE = stub_lazy_file,
    JNV_LAZYVIM_BOOTSTRAP = "1",
  })
  local code, out, rec = run_child(h, env, bin)
  local lazypath = h .. "/data/nvim/lazy/lazy.nvim"
  local lines = vim.split(read(WORK .. "/git2.log") or "", "\n", { trimempty = true })
  chk("Z1 bootstrap: a clone of lazy.nvim into stdpath(data)/lazy",
    lines[1] == "clone --filter=blob:none https://github.com/folke/lazy.nvim.git " .. lazypath, vim.inspect(lines))
  chk("Z1 bootstrap: then a checkout of the pinned commit",
    lines[2] == "-C " .. lazypath .. " checkout " .. lock["lazy.nvim"].commit, vim.inspect(lines))
  chk("Z1 bootstrap: nothing else runs git", #lines == 2, vim.inspect(lines))
  chk("Z1 bootstrap: lazy.setup ran", rec ~= nil, out)
  if rec then
    chk("Z1 bootstrap: the lazy.nvim clone is on the runtimepath", rec.rtp:find(lazypath, 1, true) ~= nil, rec.rtp)
  end
end

-- Z1 a clone in place: no git, setup runs, with no bootstrap variable
do
  local h, env = home({ JNV_FAKE_GIT_LOG = WORK .. "/git3.log", JNV_STUB_LAZY_FILE = stub_lazy_file })
  write(h .. "/data/nvim/lazy/lazy.nvim/lua/lazy/init.lua", STUB_LAZY)
  local code, out, rec = run_child(h, env, bin)
  chk("Z1 a clone in place: lazy.setup runs and git does not", rec ~= nil and read(WORK .. "/git3.log") == nil, out)
  if rec then
    chk("Z1 a clone in place: the config dir lazy sees is the fixture's", rec.config == h .. "/config/nvim", rec.config)
  end
end

-- Z2 the run's parsers first on the runtimepath, the load order check off
do
  local site = WORK .. "/site"
  vim.fn.mkdir(site .. "/parser", "p")
  local h, env = home({ JNV_STUB_LAZY_FILE = stub_lazy_file, JNV_TS_SITE_DIR = site })
  write(h .. "/data/nvim/lazy/lazy.nvim/lua/lazy/init.lua", STUB_LAZY)
  local _, out, rec = run_child(h, env, bin)
  chk("Z2 JNV_TS_SITE_DIR is first on the runtimepath", rec ~= nil and vim.split(rec.rtp, ",")[1] == site,
    rec and rec.rtp or out)
  chk("Z2 lazy.nvim's clone is on it too", rec ~= nil and rec.rtp:find(h .. "/data/nvim/lazy/lazy.nvim", 1, true) ~= nil)
  chk("Z2 vim.g.lazyvim_check_order is false", rec ~= nil and rec.check_order == false, vim.inspect(rec and rec.check_order))

  local h2, env2 = home({ JNV_STUB_LAZY_FILE = stub_lazy_file })
  write(h2 .. "/data/nvim/lazy/lazy.nvim/lua/lazy/init.lua", STUB_LAZY)
  local _, out2, rec2 = run_child(h2, env2, bin)
  chk("Z2 with no JNV_TS_SITE_DIR the runtimepath holds no empty or site entry",
    rec2 ~= nil and not rec2.rtp:find(",,", 1, true) and vim.split(rec2.rtp, ",")[1] ~= "", rec2 and rec2.rtp or out2)
end

-- Z3 the lazy.nvim options, read through a real start
local function lazy_opts(bootstrap)
  local h, env = home({ JNV_STUB_LAZY_FILE = stub_lazy_file, JNV_LAZYVIM_BOOTSTRAP = bootstrap and "1" or "" })
  write(h .. "/data/nvim/lazy/lazy.nvim/lua/lazy/init.lua", STUB_LAZY)
  local _, out, rec = run_child(h, env, bin)
  return rec and rec.opts, out, h
end
do
  local o, out, h = lazy_opts(false)
  chk("Z3 lazy.setup is called with the fixture's options", o ~= nil, out)
  if o then
    local spec = o.spec
    local imports = {}
    for _, s in ipairs(spec) do imports[#imports + 1] = s.import or "?" end
    chk("Z3 the spec is LazyVim, the five extras in order, then the user's plugins",
      vim.deep_equal(imports, {
        "lazyvim.plugins", "lazyvim.plugins.extras.coding.mini-surround", "lazyvim.plugins.extras.coding.yanky",
        "lazyvim.plugins.extras.editor.dial", "lazyvim.plugins.extras.lang.json",
        "lazyvim.plugins.extras.lang.python", "plugins",
      }), vim.inspect(imports))
    -- the record went through JSON, where the entry's plugin name, its first item, is the key "1"
    chk("Z3 the first entry is LazyVim/LazyVim", spec[1] and spec[1]["1"] == "LazyVim/LazyVim", vim.inspect(spec[1]))
    chk("Z3 defaults: lazy false, version false", o.defaults and o.defaults.lazy == false and o.defaults.version == false,
      vim.inspect(o.defaults))
    chk("Z3 install.missing is off without the bootstrap variable", o.install and o.install.missing == false,
      vim.inspect(o.install))
    chk("Z3 install.colorscheme names tokyonight", o.install and vim.deep_equal(o.install.colorscheme, { "tokyonight" }),
      vim.inspect(o.install))
    chk("Z3 the update checker is off", o.checker and o.checker.enabled == false, vim.inspect(o.checker))
    chk("Z3 change detection is off", o.change_detection and o.change_detection.enabled == false,
      vim.inspect(o.change_detection))
    chk("Z3 rocks are off", o.rocks and o.rocks.enabled == false, vim.inspect(o.rocks))
    chk("Z3 the lockfile is in the config dir", o.lockfile == h .. "/config/nvim/lazy-lock.json", vim.inspect(o.lockfile))
    chk("Z3 the module cache is on when a test runs", o.performance and o.performance.cache and o.performance.cache.enabled == true,
      vim.inspect(o.performance))
    local dis = o.performance and o.performance.rtp and o.performance.rtp.disabled_plugins or {}
    local sorted = vim.deepcopy(dis)
    table.sort(sorted)
    chk("Z3 the five rtp plugins are disabled",
      vim.deep_equal(sorted, { "gzip", "tarPlugin", "tohtml", "tutor", "zipPlugin" }), vim.inspect(dis))
  end
  local ob = lazy_opts(true)
  chk("Z3 install.missing is on with JNV_LAZYVIM_BOOTSTRAP=1", ob and ob.install and ob.install.missing == true,
    vim.inspect(ob and ob.install))
  chk("Z3 the module cache is off in the bootstrap, whose path is the longest",
    ob and ob.performance and ob.performance.cache and ob.performance.cache.enabled == false, vim.inspect(ob and ob.performance))
end

-- the spec files, run in this Neovim
local function load_spec(rel)
  local ok, res = pcall(dofile, FIX .. "/lua/" .. rel)
  return ok, res
end

-- Z4 the plugin spec of jupynvim
do
  local saved_repo, saved_pre = vim.env.JNV_REPO, package.preload["jupynvim"]
  vim.env.JNV_REPO = "/jnv/repo/path"
  local ok, spec = load_spec("plugins/jupynvim.lua")
  chk("Z4 plugins/jupynvim.lua returns a spec", ok and type(spec) == "table", spec)
  local s = ok and spec[1] or {}
  chk("Z4 one entry, a local plugin named jupynvim at the repo", #spec == 1 and s.name == "jupynvim" and s.dir == "/jnv/repo/path",
    vim.inspect(spec))
  chk("Z4 loaded at start with priority 60", s.lazy == false and s.priority == 60, vim.inspect({ s.lazy, s.priority }))
  local got
  package.preload["jupynvim"] = function() return { setup = function(o) got = { o } end } end
  package.loaded["jupynvim"] = nil
  local cok, cerr = pcall(s.config)
  chk("Z4 its config calls setup({}) and nothing else", cok and got and vim.deep_equal(got[1], {}), cerr or vim.inspect(got))
  package.loaded["jupynvim"] = nil
  package.preload["jupynvim"] = saved_pre
  vim.env.JNV_REPO = saved_repo
end

-- Z5 what the offline spec does to LazyVim's options
do
  local ok, spec = load_spec("plugins/offline.lua")
  chk("Z5 plugins/offline.lua returns a spec", ok and type(spec) == "table", spec)
  local by = {}
  for _, s in ipairs(ok and spec or {}) do by[s[1]] = s end
  local function apply(name, opts)
    local s = by[name]
    if not s then return nil, "no entry for " .. name end
    if type(s.opts) == "function" then
      local r = s.opts({}, opts)
      return r or opts
    end
    return vim.tbl_deep_extend("force", opts, s.opts or {})
  end
  local ts = apply("nvim-treesitter/nvim-treesitter", { ensure_installed = { "lua", "python", "ninja" }, highlight = { enable = true } })
  chk("Z5 treesitter installs no parser and keeps its other options",
    ts and vim.deep_equal(ts.ensure_installed, {}) and ts.highlight.enable == true, vim.inspect(ts))
  local mason = apply("mason-org/mason.nvim", { ensure_installed = { "stylua", "shfmt" }, ui = { border = "none" },
    registry_cache = { refresh = true, duration = 99 } })
  chk("Z5 mason installs no tool and keeps its other options",
    mason and vim.deep_equal(mason.ensure_installed, {}) and mason.ui.border == "none", vim.inspect(mason))
  chk("Z5 mason never refreshes its registry on its own, whatever it set for it before",
    mason and mason.registry_cache and mason.registry_cache.refresh == false and mason.registry_cache.duration == 99,
    vim.inspect(mason))
  chk("Z5 the builds of treesitter and mason (:TSUpdate, :MasonUpdate) are off",
    by["nvim-treesitter/nvim-treesitter"] and by["nvim-treesitter/nvim-treesitter"].build == false
    and by["mason-org/mason.nvim"] and by["mason-org/mason.nvim"].build == false,
    vim.inspect({ by["nvim-treesitter/nvim-treesitter"] and by["nvim-treesitter/nvim-treesitter"].build,
      by["mason-org/mason.nvim"] and by["mason-org/mason.nvim"].build }))
  local ml = apply("mason-org/mason-lspconfig.nvim", { ensure_installed = { "pyright" } })
  chk("Z5 mason-lspconfig installs no server", ml and vim.deep_equal(ml.ensure_installed, {}), vim.inspect(ml))
  local lsp = apply("neovim/nvim-lspconfig", {
    servers = {
      ["*"] = { capabilities = { x = 1 } },
      lua_ls = { settings = { Lua = {} } },
      pyright = true,
      ruff = {},
      jsonls = { mason = true },
      taplo = false,
    },
  })
  local sv = lsp and lsp.servers or {}
  chk("Z5 every server that is on gets mason = false", sv.lua_ls and sv.lua_ls.mason == false and sv.ruff and sv.ruff.mason == false
    and sv.jsonls and sv.jsonls.mason == false, vim.inspect(sv))
  chk("Z5 a server given as true becomes a table with mason = false", type(sv.pyright) == "table" and sv.pyright.mason == false,
    vim.inspect(sv.pyright))
  chk("Z5 a server's own settings stay", sv.lua_ls and sv.lua_ls.settings and sv.lua_ls.settings.Lua ~= nil, vim.inspect(sv.lua_ls))
  chk("Z5 a disabled server stays disabled and the * entry is untouched",
    sv.taplo == false and vim.deep_equal(sv["*"], { capabilities = { x = 1 } }), vim.inspect(sv))
end

-- Z6 the measurement hooks of options.lua
do
  local hooks = WORK .. "/hooks.lua"
  write(hooks, 'vim.g.jnv_hooks_loaded = (vim.g.jnv_hooks_loaded or 0) + 1\nreturn { on_lazyload = function(name) vim.g.jnv_hooks_name = (vim.g.jnv_hooks_name or "") .. name .. ";" end }\n')
  vim.env.JNV_FASTOPEN_HOOKS = nil
  vim.g.jnv_hooks_loaded, vim.g.jnv_hooks_name = nil, nil
  local ok0, err0 = pcall(dofile, FIX .. "/lua/config/options.lua")
  chk("Z6 with no JNV_FASTOPEN_HOOKS options.lua runs and loads nothing", ok0 and vim.g.jnv_hooks_loaded == nil, err0)
  vim.env.JNV_FASTOPEN_HOOKS = hooks
  local ok1, err1 = pcall(dofile, FIX .. "/lua/config/options.lua")
  chk("Z6 with it set the file is loaded once and on_lazyload gets jupynvim", ok1 and vim.g.jnv_hooks_loaded == 1
    and vim.g.jnv_hooks_name == "jupynvim;", err1 or vim.inspect({ vim.g.jnv_hooks_loaded, vim.g.jnv_hooks_name }))
  vim.env.JNV_FASTOPEN_HOOKS = nil
  vim.g.jnv_hooks_loaded, vim.g.jnv_hooks_name = nil, nil
end

-- Z7 the two json files
do
  local n, bad, names = 0, {}, {}
  for name, pin in pairs(lock) do
    n = n + 1
    names[name] = true
    if type(pin.commit) ~= "string" or not pin.commit:match("^%x+$") or #pin.commit ~= 40 then bad[#bad + 1] = name end
  end
  chk("Z7 lazy-lock.json pins 30 or more plugins, each at a 40 digit commit", n >= 30 and #bad == 0, vim.inspect({ n, bad }))
  local want = { "lazy.nvim", "LazyVim", "nvim-lspconfig", "mason.nvim", "nvim-treesitter", "mini.surround", "yanky.nvim",
    "dial.nvim", "SchemaStore.nvim", "venv-selector.nvim" }
  local absent = {}
  for _, w in ipairs(want) do if not names[w] then absent[#absent + 1] = w end end
  chk("Z7 lazy.nvim, LazyVim and the plugins of the five extras are pinned", #absent == 0, table.concat(absent, ", "))
  local lv = vim.json.decode(read(FIX .. "/lazyvim.json"))
  chk("Z7 lazyvim.json is at the version LazyVim writes, with its news read", lv.version == 8 and lv.install_version == 8
    and type(lv.news) == "table" and type(lv.news["NEWS.md"]) == "string" and vim.deep_equal(lv.extras, {}), vim.inspect(lv))
end

vim.fn.delete(WORK, "rf")
io.write(fails == 0 and "lazyvim_fixture_spec: all ok\n" or ("lazyvim_fixture_spec: " .. fails .. " FAIL\n"))
vim.cmd(fails == 0 and "qa!" or "cquit 1")
