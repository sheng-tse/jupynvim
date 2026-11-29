-- libjupynvim, the in-process library, seen from Lua.
--
-- The library is a Rust cdylib that cargo builds next to jupynvim-core
-- (core/target/release/libjupynvim.dylib or .so). Neovim loads it through
-- LuaJIT's FFI. Heavy work runs on its worker threads, never on the UI
-- thread; a finished batch writes one byte to a pipe that Neovim's event
-- loop watches, and one scheduled pump hands the results to their callbacks
-- on the main loop. Documents are passed by pointer and results are read in
-- place. The editor works without it: available() is false and callers
-- keep their own code path (of the images only PNG shows).
--
-- A job is submitted (submit, or submit_ptr for a request that points at
-- the caller's text) and its callback runs on the main loop. await(ids,
-- budget_ms) waits a bounded time on the main thread for chosen jobs:
-- callbacks of jobs submitted with opts.inline that the wait polls or
-- waits for run inside it, every other completion it polls, a web engine
-- event included, is stashed for the pump, which hands it over in poll
-- order. Synchronous calls are
-- counted by kind (ctx.stats.calls), so a caller can show that none ran on
-- a hot path.
--
-- Standalone: it requires only ffi (guarded), vim and, lazily, jupynvim.log,
-- so the installer's probe can load it by path with dofile.
--
-- Discovery: JUPYNVIM_NATIVE (off, 0, false or no turns it off; any other
-- value is the library's path), then setup({ native = { enabled, path,
-- workers } }) (native = false is enabled = false), then <plugin
-- root>/core/target/release/libjupynvim.<ext>. A relative path is taken
-- from the current directory at the first load. Nothing loads at require
-- or setup(): the first available() (or any call) does, once per process.
--
-- A consumer on an interactive path (a notebook open, a buffer being
-- typed in) calls warm() as early as its path allows and when_ready(cb)
-- before its first job in a buffer, never available(): the first dlopen of
-- a file the system has not opened before can take tens of milliseconds,
-- and when_ready does it away from the UI thread, then calls cb(ok,
-- status()) on the main loop. available() stays for :checkhealth, tests
-- and callers that must know at once.
--
-- State lives in the Lua registry, so reloading this module never loads a
-- second copy or starts a second worker pool, and no loaded library is ever
-- released: a worker thread may still be running its code. One context per
-- process (the default one); tests open private ones.
--
-- The web engine (jupynvim.web) reaches the library through the web_*
-- methods: a request is copied by the library and answered through the
-- same pump, and records that belong to no job (job 0: the engine's
-- events) go to the handler on_event registered for their kind. The pump
-- (and an await, for the batches it polls) reads every web record of a
-- batch and fetches the frame it names before
-- any callback of that batch runs: the library keeps a reply's frame only
-- until the next jnv_poll, and a callback that runs the event loop starts
-- a nested pump whose poll would end that hold for the rest of the batch.
-- That frame is lent to the record's callback (or handler) only while it
-- runs: the pump frees it when the callback returns, unless the callback
-- took it with keep(buf) (then it is the caller's, to free with free(buf))
-- or freed it itself. A frame is a mapping of megabytes behind a cdata the
-- size of a pointer, which the garbage collector cannot weigh, so none is
-- ever left to it.

local M = {}

local REG = debug.getregistry()
REG.jupynvim_native = REG.jupynvim_native
  or { state = "unloaded", clibs = {}, graveyard = {}, cdefs = {}, notified = false }
local S = REG.jupynvim_native
-- handlers of job-0 records by kind, for the default context (on_event)
S.event_handlers = S.event_handlers or {}
-- the frames lent to callbacks that are running now, innermost last (a
-- nested pump lends on top): { frame = jnv_buf*, kept = bool }
S.lent = S.lent or {}

local has_ffi, ffi = pcall(require, "ffi")
if not has_ffi then ffi = nil end

M.ABI_MAJOR, M.ABI_MINOR = 1, 5
-- WEB and WEB_EVENT are the web engine's completion kinds (never submitted).
M.KIND = {
  NOP = 1, ECHO = 2, BYTESUM = 3, PTR = 4, SLEEP = 5, PANIC = 6, FILL = 7,
  IMAGE_PROBE = 1280, IMAGE_PREPARE = 1281, IMAGE_UNLINK = 1282, IMAGE_QUERY = 1283,
  TMUX_WRAP = 1284, TTY_SIZE = 1285, B64_ENCODE = 1286, IMAGE_SHM_STAT = 1287, DISPLAY_SCALE = 1288, FONT_DIR = 1289,
  OUTTEXT = 1536, OUTTEXT_WINDOW = 1537, OUTTEXT_STORE_WINDOW = 1538,
  PALETTE = 2048, PALETTE_SCHEMA = 2049, PALETTE_READABLE = 2050,
  WEB = 2304, WEB_EVENT = 2305,
}
M.STATUS = { OK = 0, ERR = 1, PANIC = 2, CANCELLED = 3, EINVAL = 4, EKIND = 5, ESHUTDOWN = 6, ENOJOB = 7 }
M.PRIO = { visible = 0, normal = 1, background = 2 }
M.FLAG_COPY = 256
-- Kinds whose input is a request holding the address of the caller's memory
-- (1280 and 1281, an image PROBE and PREPARE whose request names the source
-- by address and length; kind 1537, a jnv_outtext_req, and kind 1538, a
-- jnv_outtext_store_req whose text is a jnv_text store): the library reads
-- that memory. Only
-- call_raw_ptr and submit_ptr send one, from a cdata request; call,
-- call_raw and submit refuse them without calling the library, so text that
-- came from a kernel (a Lua string) can never be read as a request. A
-- submitted one is read by a worker, so submit_ptr keeps the text the
-- request points at (its anchor) until the completion is dispatched.
M.PTR_KINDS = { [1280] = true, [1281] = true, [1537] = true, [1538] = true }
-- jnv_web_send's ops, and CACHE, its one flag (a render the library may
-- answer from its frame cache).
M.WEB = {
  RENDER = 2, VIEW_OPEN = 3, VIEW_LOAD = 4, VIEW_RESIZE = 5, VIEW_INPUT = 6, VIEW_POST = 7,
  VIEW_EVAL = 8, VIEW_CAPTURE = 9, VIEW_VISIBLE = 10, VIEW_CLOSE = 11, PING = 13, DEBUG = 15, CACHE = 4,
}
-- The most worker threads the library takes (MAX_WORKERS in pool.rs).
M.MAX_WORKERS = 64

-- The declarations between the markers of core/native/include/jupynvim.h,
-- verbatim (tests/spec/native/native_spec.lua compares them).
M._CDEF = [[
typedef struct jnv_ctx jnv_ctx;
typedef struct jnv_frames jnv_frames;
typedef struct jnv_text jnv_text;
typedef struct jnv_buf { const uint8_t *ptr; size_t len; } jnv_buf;
typedef struct jnv_done { uint64_t job; uint32_t kind; int32_t status; jnv_buf *result; } jnv_done;
enum {
  JNV_OK = 0, JNV_ERR = 1, JNV_PANIC = 2, JNV_CANCELLED = 3,
  JNV_EINVAL = 4, JNV_EKIND = 5, JNV_ESHUTDOWN = 6, JNV_ENOJOB = 7
};
enum { JNV_PRIO_VISIBLE = 0, JNV_PRIO_NORMAL = 1, JNV_PRIO_BACKGROUND = 2, JNV_FLAG_COPY = 256 };
enum {
  JNV_KIND_NOP = 1, JNV_KIND_ECHO = 2, JNV_KIND_BYTESUM = 3, JNV_KIND_PTR = 4,
  JNV_KIND_SLEEP = 5, JNV_KIND_PANIC = 6, JNV_KIND_FILL = 7
};
enum {
  JNV_KIND_IMAGE_PROBE = 1280, JNV_KIND_IMAGE_PREPARE = 1281, JNV_KIND_IMAGE_UNLINK = 1282,
  JNV_KIND_IMAGE_QUERY = 1283, JNV_KIND_TMUX_WRAP = 1284, JNV_KIND_TTY_SIZE = 1285,
  JNV_KIND_B64_ENCODE = 1286, JNV_KIND_IMAGE_SHM_STAT = 1287, JNV_KIND_DISPLAY_SCALE = 1288,
  JNV_KIND_FONT_DIR = 1289
};
enum { JNV_KIND_OUTTEXT = 1536, JNV_KIND_OUTTEXT_WINDOW = 1537, JNV_KIND_OUTTEXT_STORE_WINDOW = 1538 };
typedef struct jnv_outtext_req { uint64_t text; uint64_t len; uint32_t head; uint32_t tail; } jnv_outtext_req;
typedef struct jnv_outtext_store_req { uint64_t text; uint64_t len; uint32_t head; uint32_t tail; } jnv_outtext_store_req;
enum { JNV_KIND_PALETTE = 2048, JNV_KIND_PALETTE_SCHEMA = 2049, JNV_KIND_PALETTE_READABLE = 2050 };
enum { JNV_SIZEOF_BUF = 1, JNV_SIZEOF_DONE = 2 };
uint32_t jnv_abi_version(void);
const char *jnv_version(void);
size_t jnv_sizeof(uint32_t which);
int32_t jnv_kind_supported(uint32_t kind);
uint64_t jnv_live_buffers(void);
void jnv_buf_free(jnv_buf *buf);
jnv_ctx *jnv_open(uint32_t workers, jnv_buf **err);
int32_t jnv_wake_fd(jnv_ctx *ctx);
uint32_t jnv_workers(const jnv_ctx *ctx);
void jnv_close(jnv_ctx *ctx);
int32_t jnv_call(jnv_ctx *ctx, uint32_t kind, const char *data, size_t len, jnv_buf **out);
int32_t jnv_submit(jnv_ctx *ctx, uint32_t kind, uint32_t flags, const char *data, size_t len, uint64_t *job);
int32_t jnv_cancel(jnv_ctx *ctx, uint64_t job);
size_t jnv_poll(jnv_ctx *ctx, jnv_done *out, size_t cap);
jnv_frames *jnv_frames_new(void);
int32_t jnv_frames_push(jnv_frames *f, const char *data, size_t len);
int32_t jnv_frames_next(jnv_frames *f, const uint8_t **ptr, size_t *len);
void jnv_frames_free(jnv_frames *f);
jnv_text *jnv_text_new(const char *borrowed, size_t len);
int32_t jnv_text_append(jnv_text *t, const char *data, size_t len);
uint64_t jnv_text_len(const jnv_text *t);
void jnv_text_free(jnv_text *t);
enum { JNV_KIND_WEB = 2304, JNV_KIND_WEB_EVENT = 2305 };
enum {
  JNV_WEB_RENDER = 2, JNV_WEB_VIEW_OPEN = 3, JNV_WEB_VIEW_LOAD = 4, JNV_WEB_VIEW_RESIZE = 5,
  JNV_WEB_VIEW_INPUT = 6, JNV_WEB_VIEW_POST = 7, JNV_WEB_VIEW_EVAL = 8, JNV_WEB_VIEW_CAPTURE = 9,
  JNV_WEB_VIEW_VISIBLE = 10, JNV_WEB_VIEW_CLOSE = 11, JNV_WEB_PING = 13, JNV_WEB_DEBUG = 15
};
enum { JNV_WEB_CACHE = 4 };
int32_t jnv_web_config(jnv_ctx *ctx, const char *text, size_t len);
int32_t jnv_web_send(jnv_ctx *ctx, uint32_t op, uint64_t view, uint32_t flags, const char *head, size_t head_len, const char *body, size_t body_len, uint64_t *job);
int32_t jnv_web_frame(jnv_ctx *ctx, uint64_t frame, jnv_buf **out);
int32_t jnv_web_state(jnv_ctx *ctx, jnv_buf **out);
int32_t jnv_web_stop(jnv_ctx *ctx);
]]

-- Every export, in the order a stale or foreign build is checked for them
-- (header order), so a library without one is refused at load, naming it.
local SYMBOLS = {
  "jnv_abi_version", "jnv_version", "jnv_sizeof", "jnv_kind_supported", "jnv_live_buffers",
  "jnv_buf_free", "jnv_open", "jnv_wake_fd", "jnv_workers", "jnv_close", "jnv_call",
  "jnv_submit", "jnv_cancel", "jnv_poll",
  "jnv_frames_new", "jnv_frames_push", "jnv_frames_next", "jnv_frames_free",
  "jnv_text_new", "jnv_text_append", "jnv_text_len", "jnv_text_free",
  "jnv_web_config", "jnv_web_send", "jnv_web_frame", "jnv_web_state", "jnv_web_stop",
}
M._SYMBOLS = SYMBOLS -- read only by the specs

local STATUS_NAME = {}
for name, code in pairs(M.STATUS) do STATUS_NAME[code] = name end
-- The result buffers handed out raw (call_raw, call_raw_ptr, opts.raw) and
-- the web engine's frames (web_frame, and a frame lent to a callback until
-- the pump gives it back): a weak-keyed set of the ones still to free.
-- M.free and M.tostring free a listed buffer once and leave any other alone,
-- so freeing twice, or freeing what the library did not hand out raw, never
-- reaches jnv_buf_free again (malloc aborts the process on a double free);
-- M.view of an unlisted one raises instead of reading freed memory.
local RAW = setmetatable({}, { __mode = "k" })
local function hand_out(buf)
  RAW[buf] = true
  return buf
end

local function status_name(code) return STATUS_NAME[code] or ("status " .. tostring(code)) end

local BATCH = 64            -- completions per jnv_poll
local TICK_NS = 2e6         -- a pump tick hands over the main loop after 2 ms
local NO_LUAJIT = "needs LuaJIT, and this Neovim was built without it"
local function noop() end
-- Specs only: fn(n, depth) after each jnv_poll of a pump, n the records it
-- returned, depth 1 for the outermost pump and more for a nested one.
M._on_batch = nil

-- ── helpers ──────────────────────────────────────────────────────────────

-- Through jupynvim.log, required lazily; never throws. Its first require
-- touches vim.fn, which a fast event (a luv callback) may not, so a message
-- from one waits for the main loop.
local function log(level, msg)
  local function write()
    local ok, L = pcall(require, "jupynvim.log")
    if ok and type(L) == "table" and type(L[level]) == "function" then pcall(L[level], msg) end
  end
  if vim.in_fast_event() then vim.schedule(write) else write() end
end

local function exists(path) return vim.uv.fs_stat(path) ~= nil end

-- A path the user gave, ~ and $VARS expanded and made absolute against the
-- current directory: dlopen of a name without a slash searches the library
-- path on glibc, never the current directory, so the file checked would not
-- be the file loaded. Only luv and string, so it works in a fast event.
local function absolute(p)
  p = vim.fs.normalize(p)
  if p:sub(1, 1) ~= "/" then p = vim.fs.normalize((vim.uv.cwd() or ".") .. "/" .. p) end
  return p
end

-- The plugin's directory: up from this file to the one that holds
-- lua/jupynvim/init.lua. Only luv and string work, so a load from a fast
-- event works too.
local root_memo
local function plugin_root()
  if root_memo ~= nil then return root_memo or nil end
  root_memo = false
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) ~= "@" then return nil end
  src = src:sub(2)
  if src:sub(1, 1) ~= "/" then src = (vim.uv.cwd() or ".") .. "/" .. src end
  local dir = vim.fs.normalize(src):match("^(.*)/[^/]*$")
  for _ = 1, 8 do
    if not dir or dir == "" then break end
    if exists(dir .. "/lua/jupynvim/init.lua") then
      root_memo = dir
      return dir
    end
    dir = dir:match("^(.*)/[^/]*$")
  end
  return nil
end

-- The plugin's version: the first version line of core/Cargo.toml.
local function plugin_version(root)
  local f = root and io.open(root .. "/core/Cargo.toml", "r")
  if not f then return nil end
  for line in f:lines() do
    local v = line:match('^version%s*=%s*"([^"]+)"')
    if v then
      f:close()
      return v
    end
  end
  f:close()
  return nil
end

local function lib_filename()
  if type(jit) ~= "table" then return nil end
  if jit.os == "OSX" then return "libjupynvim.dylib" end
  if jit.os == "Linux" or jit.os == "BSD" then return "libjupynvim.so" end
  return nil
end

-- setup({ native = false }) is setup({ native = { enabled = false } }); this
-- table stands for it, so the reason can say which one was written.
local OFF_CFG = { enabled = false }

local function config()
  local J = package.loaded["jupynvim"]
  if type(J) ~= "table" or type(J.config) ~= "table" then return {} end
  local c = J.config.native
  if c == false then return OFF_CFG end
  return type(c) == "table" and c or {}
end

-- 0 picks the count automatically; anything that is not a whole number
-- of at least 0 means that too. A count above MAX_WORKERS runs that many.
local function workers_of(w)
  w = tonumber(w)
  if not w or w < 0 or w ~= math.floor(w) then return 0 end
  if w > M.MAX_WORKERS then return M.MAX_WORKERS end
  return w
end

-- What to do about a library that is missing or does not load. A file the
-- user named is fixed by changing that setting: an install or a rebuild in
-- core/ would not change what loads. :checkhealth and the one notice both
-- print this text.
local NAMED_BY = {
  env = "JUPYNVIM_NATIVE names this file; unset it",
  setup = "native.path in setup() names this file; remove it",
}
local function fix_for(state, source)
  if state ~= "missing" and state ~= "mismatch" and state ~= "error" then return nil end
  local named = NAMED_BY[source]
  if named then
    if state == "missing" then return named .. ", or point it at a library you built" end
    return named .. ", or point it at a library built from this version of the plugin, then restart Neovim"
  end
  local root = plugin_root()
  local fix = (root and exists(root .. "/core/target/release/.fingerprint"))
    and "Rebuild it: cargo build --release in core/" or "Run :JupynvimInstall"
  if state ~= "missing" then fix = fix .. ", then restart Neovim" end
  return fix
end

local OFF = { off = true, ["0"] = true, ["false"] = true, no = true }

-- Where the library is: a path, nil, nil and where the path came from
-- ("env", "setup" or "plugin"), or nil, state, reason. os.getenv sees what
-- vim.env sets and, unlike vim.env, works in a fast event.
local function resolve()
  local env = os.getenv("JUPYNVIM_NATIVE")
  if env == "" then env = nil end
  if env and OFF[env:lower()] then return nil, "disabled", "turned off by JUPYNVIM_NATIVE=" .. env end
  local cfg = config()
  if not env and cfg.enabled == false then
    return nil, "disabled", cfg == OFF_CFG and "turned off in setup() (native = false)"
      or "turned off in setup() (native.enabled = false)"
  end
  if type(jit) ~= "table" or not ffi then return nil, "unsupported", NO_LUAJIT end
  if not ffi.abi("64bit") or not ffi.abi("le") then
    return nil, "unsupported", "needs a 64-bit little-endian platform"
  end
  local name = lib_filename()
  if not name then
    return nil, "unsupported", ("is not built for %s %s"):format(tostring(jit.os), tostring(jit.arch))
  end
  if env then return absolute(env), nil, nil, "env" end
  if type(cfg.path) == "string" and cfg.path ~= "" then return absolute(cfg.path), nil, nil, "setup" end
  local root = plugin_root()
  if not root then return nil, "missing", "not found: the plugin's directory could not be located" end
  return root .. "/core/target/release/" .. name, nil, nil, "plugin"
end

-- Whether the library the installer puts in the plugin's place is the
-- one this Neovim would load: false, and why, when it is turned off, a
-- file of the user's own is named, or this Neovim cannot load it.
-- Settings only: no dlopen, no change to the loader's state, and safe
-- in a fast event.
function M.plugin_lib_wanted()
  local ok, path, state, reason, source = pcall(resolve)
  if not ok then return false, "could not tell: " .. tostring(path) end
  if path and source == "plugin" then return true end
  if path then
    return false, source == "env" and "JUPYNVIM_NATIVE names a library of your own"
      or "native.path in setup() names a library of your own"
  end
  return false, reason or state
end

local function ensure_cdef()
  if not S.cdef_done then
    ffi.cdef(M._CDEF)
    S.cdef_done = true
  end
end

-- Declarations a later feature adds, once per name per process.
function M.cdef(name, decls)
  if not ffi then error("libjupynvim: " .. NO_LUAJIT, 2) end
  ensure_cdef()
  if S.cdefs[name] then return end
  ffi.cdef(decls)
  S.cdefs[name] = true
end

-- Open the library at path and check it: every export present, the ABI, the
-- struct layout and (unless opts.skip_version) the version opts.want.
-- Returns the clib, "ok", nil, info or nil, state, reason, info; info holds
-- the version and ABI when the library could tell them.
function M._open_lib(path, opts)
  opts = opts or {}
  if not ffi then return nil, "unsupported", NO_LUAJIT end
  ensure_cdef()
  if type(path) ~= "string" or not exists(path) then
    return nil, "missing", "not found at " .. tostring(path)
  end
  local lib = S.clibs[path]
  if not lib then
    local ok, res = pcall(ffi.load, path)
    if not ok then
      local why = tostring(res):gsub("%s+$", "")
      return nil, "error", ("could not be loaded from %s: %s"):format(path, why)
    end
    lib = res
    S.clibs[path] = lib -- never released
  end
  for _, name in ipairs(SYMBOLS) do
    if not pcall(function() return lib[name] end) then
      return nil, "mismatch", ("at %s lacks %s (an older or foreign build)"):format(path, name)
    end
  end
  local v = tonumber(lib.jnv_abi_version())
  local major, minor = math.floor(v / 65536), v % 65536
  local vp = lib.jnv_version()
  local info = { abi = major .. "." .. minor, major = major, minor = minor,
                 version = vp ~= nil and ffi.string(vp) or nil }
  local need = opts.need_minor or M.ABI_MINOR
  if major ~= M.ABI_MAJOR or minor < need then
    return nil, "mismatch", ("at %s has ABI %d.%d, this plugin needs %d.%d or a later %d.x"):format(
      path, major, minor, M.ABI_MAJOR, need, M.ABI_MAJOR), info
  end
  for _, s in ipairs({ { 1, "jnv_buf" }, { 2, "jnv_done" } }) do
    local have, want = tonumber(lib.jnv_sizeof(s[1])), ffi.sizeof(s[2])
    if have ~= want then
      return nil, "mismatch", ("at %s has a different struct layout (%s %d bytes, expected %d)"):format(
        path, s[2], have, want), info
    end
  end
  if not opts.skip_version and info.version ~= opts.want then
    return nil, "mismatch", ("at %s is v%s but the plugin is v%s"):format(
      path, tostring(info.version), tostring(opts.want)), info
  end
  return lib, "ok", nil, info
end

-- The checks alone, no context (the installer's probe). Never throws.
function M._probe(path)
  local ok, lib, state, reason, info = pcall(M._open_lib, path, { skip_version = true })
  if not ok then return { ok = false, state = "error", reason = "probe failed: " .. tostring(lib) } end
  info = info or {}
  return { ok = lib ~= nil, state = state, version = info.version, abi = info.abi, reason = reason }
end

-- ── loading without blocking ─────────────────────────────────────────────
-- On macOS the first dlopen of a library file no process has opened yet
-- checks its code signature, tens of milliseconds, and holds dyld's lock
-- all that time: even with the open on a thread of its own, the main
-- thread's next library load (a treesitter parser, a first ffi.C lookup)
-- waits for it. Another process's open holds no lock of this one, and once
-- any process has opened the file the system keeps it checked, so the open
-- here then takes under a millisecond. So the first open happens in a
-- short Neovim of its own, the installer's probe (native_probe.lua, which
-- also runs the checks), and this process loads the library on the main
-- loop once the probe is done. A library that kills the process that loads
-- it, or whose load never returns, is then never loaded here. Elsewhere a
-- first open is fast: it happens on the main loop at once.

-- How long the probe may take. Past it the loader stops the probe itself,
-- with SIGKILL (a process stuck inside a library's load never runs the
-- event loop that would act on a TERM), and refuses that file for the rest
-- of the session: loading it here would never return either. Tests lower it.
M._probe_ms = 10000
local function probe_limit()
  local ms = tonumber(M._probe_ms)
  return (ms and ms > 0) and ms or 10000
end
-- How the probe's Neovim may stop without the library having done it: its
-- terminal going away, which ends the editor too. The loader's own stops
-- (the limit, the editor's exit) are marked on the probe. Any other signal
-- is the library's, SIGKILL included: on macOS it is how the system ends a
-- process that maps a library page whose code signature fails (a build
-- copied over a library some process holds open).
local STOPS = { SIGHUP = true, SIGINT = true, SIGPIPE = true }
local SIGNAL_NAME = {}
local ALIAS = { SIGIOT = true, SIGCLD = true, SIGPOLL = true }
for name, n in pairs(vim.uv.constants or {}) do
  if type(name) == "string" and name:match("^SIG[%u%d]+$") and not ALIAS[name] and type(n) == "number" then
    SIGNAL_NAME[n] = name
  end
end

local function open_elsewhere() return type(jit) == "table" and jit.os == "OSX" end

-- A first use that finds the plugin's own library missing or unusable asks,
-- once per process, for the background install a notebook open starts:
-- .md files and remote notebooks never start a local backend, so that open
-- never comes for them. Scheduled, never inside the load. It does nothing
-- where jupynvim is not set up (the probe's and the install job's Neovims).
local function ask_install()
  if S.install_asked then return end
  S.install_asked = true
  vim.schedule(function()
    local J = package.loaded["jupynvim"]
    local f = type(J) == "table" and J._maybe_fetch_lib
    local root = plugin_root()
    if type(f) == "function" and root then
      local ok, err = pcall(f, root, plugin_version(root))
      if not ok then log("warn", "libjupynvim: could not ask for an install: " .. tostring(err)) end
    end
  end)
end

local STALE = { missing = true, mismatch = true, error = true }

-- Load, then call every when_ready callback waiting, each with its own
-- status(). Runs on the main loop, never in a fast event.
local function finish_ready()
  local ok = M.load()
  if S.source == "plugin" and STALE[S.state] then ask_install() end
  local waiters = S.waiters or {}
  S.waiters = {}
  for _, cb in ipairs(waiters) do
    local okc, err = xpcall(cb, debug.traceback, ok, M.status())
    if not okc then log("error", "libjupynvim when_ready callback: " .. tostring(err)) end
  end
end

local function wake_waiters()
  if S.waiters and #S.waiters > 0 then vim.schedule(finish_ready) end
end

local function close_timer(w)
  local t = w.timer
  w.timer = nil
  if t and not t:is_closing() then
    t:stop()
    t:close()
  end
end

-- The probe ended (a fast event): what it learned, then the waiters. After
-- the limit or at the editor's exit there is nothing left to learn.
local function probe_done(w, res)
  w.exited = true
  close_timer(w)
  if w.done or w.leaving then return end
  w.done = true
  w.ms = (vim.uv.hrtime() - w.t0) / 1e6
  local sig = res and tonumber(res.signal) or 0
  local name = SIGNAL_NAME[sig]
  local out = res and res.stdout or ""
  if not res then
    w.fallback = "the probe gave no result"
  elseif sig ~= 0 and not STOPS[name] then
    w.killed = ("a separate Neovim that loaded it first was killed by signal %d (%s)"):format(sig, tostring(name))
  elseif sig ~= 0 then
    w.fallback = "the probe was stopped by " .. tostring(name)
  else
    w.err = out:match("jnv%-probe err ([^\n]*)")
    if not w.err and not out:find("jnv-probe ok", 1, true) then
      w.fallback = "the probe said nothing (exit " .. tostring(res.code) .. ")"
    end
  end
  if w.fallback then log("debug", "libjupynvim: " .. w.fallback .. "; it is loaded here") end
  wake_waiters()
end

-- The limit passed with the probe still running (a fast event): stop it
-- for good and answer the waiters now, without waiting for its exit (a
-- process stuck on a stalled file system may take long to die).
local function probe_late(w)
  close_timer(w)
  if w.done or w.leaving then return end
  w.done = true
  w.ms = (vim.uv.hrtime() - w.t0) / 1e6
  w.late = ("a separate Neovim that loaded it first gave no answer within %g s"):format(w.limit / 1000)
  if w.proc then pcall(w.proc.kill, w.proc, "sigkill") end
  log("debug", "libjupynvim: " .. w.late .. "; it is not loaded here")
  wake_waiters()
end

-- Start the probe for w (on the main loop: vim.v and the spawn's error path
-- are not for a fast event), with the loader's own limit. A Neovim that
-- exits while it runs stops it, with SIGKILL as at the limit.
local function start_probe(w)
  local root = plugin_root()
  local script = root and (root .. "/lua/jupynvim/backend/native_probe.lua")
  if not script or not exists(script) then error("the probe script is not next to the loader") end
  local timer = assert(vim.uv.new_timer(), "no timer for the probe's limit")
  w.limit = probe_limit()
  local ok, proc = pcall(vim.system, { vim.v.progpath, "--clean", "--headless", "-l", script, w.path, root },
    { text = true }, function(res) probe_done(w, res) end)
  if not ok then
    timer:close()
    error(proc, 0)
  end
  w.proc, w.timer = proc, timer
  -- from now, not from the loop's cached time, which may lag
  vim.uv.update_time()
  if not w.exited then timer:start(w.limit, 0, function() probe_late(w) end) end
  pcall(vim.api.nvim_create_autocmd, "VimLeavePre", {
    group = vim.api.nvim_create_augroup("jupynvim_native_probe", { clear = true }),
    callback = function()
      if w.proc and not w.exited then
        w.leaving = true
        pcall(w.proc.kill, w.proc, "sigkill")
      end
    end,
  })
end

-- Start the first open of the library away from the UI thread, once per
-- process. True when one runs or ran, or the library is loaded; false when
-- there is nothing to open (turned off, unsupported, no such file) or the
-- state is final. Never throws, never blocks, safe in a fast event.
function M.warm()
  if S.state ~= "unloaded" then return S.state == "ok" end
  if S.warm then return true end
  local okr, path = pcall(resolve)
  if not okr or type(path) ~= "string" or not exists(path) then return false end
  local w = { path = path, t0 = vim.uv.hrtime(), done = false }
  S.warm = w
  if not open_elsewhere() then
    -- a first open is fast here: it happens on the main loop
    w.done, w.ms, w.how = true, 0, "here"
    return true
  end
  w.how = "probe"
  local function start()
    local ok, err = pcall(start_probe, w)
    if not ok then
      -- no probe: the main loop opens it, as a first available() would
      w.done, w.fallback = true, "the probe could not start: " .. tostring(err)
      log("debug", "libjupynvim: " .. w.fallback .. "; it is loaded here")
      wake_waiters()
    end
  end
  if vim.in_fast_event() then vim.schedule(start) else start() end
  return true
end

-- cb(ok, status()) on the main loop once the library is loaded (or found
-- missing, turned off, unusable): after the first open warm() starts away
-- from the UI thread, or at once, scheduled, when there is nothing to wait
-- for. Never in a fast event and never before when_ready returns; an error
-- in cb is logged.
function M.when_ready(cb)
  if type(cb) ~= "function" then error("libjupynvim when_ready: cb must be a function", 2) end
  S.waiters = S.waiters or {}
  S.waiters[#S.waiters + 1] = cb
  if S.state == "unloaded" and not S.warm then M.warm() end
  if S.state ~= "unloaded" or not S.warm or S.warm.done then vim.schedule(finish_ready) end
end

-- ── contexts ─────────────────────────────────────────────────────────────

local Ctx = {}
Ctx.__index = Ctx

function Ctx.new(lib, workers)
  local err = ffi.new("jnv_buf*[1]")
  local ptr = lib.jnv_open(workers, err)
  if ptr == nil then
    local msg = "no reason given"
    if err[0] ~= nil then
      msg = ffi.string(err[0].ptr, tonumber(err[0].len))
      lib.jnv_buf_free(err[0])
    end
    return nil, "could not start: " .. msg
  end
  local fd = lib.jnv_wake_fd(ptr)
  if fd < 0 then
    lib.jnv_close(ptr)
    return nil, "could not start: the library gave no wake descriptor"
  end
  local pipe = vim.uv.new_pipe(false)
  local opened, perr = false, "no pipe handle"
  if pipe then opened, perr = pipe:open(fd) end
  if not opened then
    if pipe then pipe:close() end
    vim.uv.fs_close(fd)
    lib.jnv_close(ptr)
    return nil, "could not start: cannot watch the wake descriptor: " .. tostring(perr)
  end
  local self = setmetatable({
    lib = lib,
    ptr = ptr,
    pipe = pipe,
    workers = tonumber(lib.jnv_workers(ptr)),
    closed = false,
    scheduled = false,
    depth = 0,
    pending = {},
    stats = { wakes = 0, pumps = 0, done = 0, nested = 0, max_tick_ns = 0, polls = 0, calls = {} },
    stash = {},
    await_depth = 0,
    await_buf = ffi.new("jnv_done[?]", BATCH),
    done_buf = ffi.new("jnv_done[?]", BATCH),
    -- the batches being dispatched, innermost last (see push_frame)
    nframes = 0,
    frame_buf = {},
    frame_n = {},
    frame_await = {},
    frame_pre = {},
    out1 = ffi.new("jnv_buf*[1]"),
    id1 = ffi.new("uint64_t[1]"),
  }, Ctx)
  -- A fast event: only count the wake and schedule the pump.
  local started, serr = pipe:read_start(function(e, data)
    if e or not data then
      if not pipe:is_closing() then pipe:close() end
      return
    end
    self.stats.wakes = self.stats.wakes + 1
    self:_schedule()
  end)
  if not started then
    self.closed = true
    lib.jnv_close(ptr)
    self.ptr = nil
    if not pipe:is_closing() then pipe:close() end
    return nil, "could not start: cannot watch the wake descriptor: " .. tostring(serr)
  end
  return self
end

function Ctx:_schedule()
  if not self.scheduled then
    self.scheduled = true
    vim.schedule(function() self:_pump() end)
  end
end

-- The batches being dispatched (frames), innermost last: the jnv_done
-- array of one polled batch, its length, whether an await (not a pump)
-- polled it, and what the pre-pass read of its web records (its side
-- table by record index, or nil). A callback may await, and the
-- completions it waits for may already be off the library's queue in a
-- batch below it, so Ctx:await looks there first (Ctx:_take_held). A
-- record taken out of its batch is marked with kind 0 (the library gives
-- every record a kind, and job 0 alone is a web engine event, a record of
-- no job), and its batch skips it.
local function push_frame(self, buf, n, by_await, pre)
  local k = self.nframes + 1
  self.nframes = k
  self.frame_buf[k], self.frame_n[k], self.frame_await[k], self.frame_pre[k] = buf, n, by_await, pre
  return k
end

local function pop_frames(self, base)
  for k = self.nframes, base + 1, -1 do self.frame_buf[k], self.frame_pre[k] = nil, nil end
  self.nframes = base
end

-- Mark a record taken out of its batch (see push_frame).
local function take(rec)
  rec.job, rec.kind, rec.result = 0, 0, nil
end

-- One record (a jnv_done of a polled batch, or a stash entry, which has
-- the same fields) handed over: to its job's callback or, for a record of
-- no job, to its kind's handler, with the frame the pre-pass fetched for it
-- lent while that runs (Ctx:_give_back frees it after, unless it was kept
-- or freed). Under a pcall of its own: an error there (ffi.string failing
-- to allocate) loses that one completion, never the rest of its batch,
-- which the library has already handed over.
local function hand(self, rec, p, who)
  local lend = p ~= nil and p.frame ~= nil
  if lend then S.lent[#S.lent + 1] = p end
  local okf, ferr = pcall(self._finish, self, rec, p)
  if not okf then log("error", "libjupynvim " .. who .. ": " .. tostring(ferr)) end
  if lend then self:_give_back(p) end
end

-- A stashed record that will never be dispatched (the context closed
-- first): the frame the pre-pass fetched for it is freed now, never left
-- to the garbage collector, which cannot weigh its mapping; its result
-- buffer is the collector's (see stash_record).
local function drop_stashed(self, r)
  local p = r and r.pre
  local b = p and p.frame
  if b ~= nil then
    p.frame = nil
    RAW[b] = nil
    ffi.gc(b, nil)
    self.lib.jnv_buf_free(b)
  end
end

-- Hand finished jobs to their callbacks in the order they were polled, for
-- at most TICK_NS per main loop tick (then the rest waits for the next
-- tick). The completions an await took off the library's queue and left
-- here (the stash) were polled before anything the library still holds,
-- so the stash goes first, and again after any batch whose callbacks
-- stashed more, before the next poll. The library's own completions come
-- BATCH at a time, and the pre-pass reads each batch's web records before
-- any of its callbacks runs. A callback may run the event loop (vim.wait),
-- which can start a nested pump: that one polls into its own array (and
-- pre-reads into its own side table), so the records the outer pump has
-- not dispatched yet stay intact (they follow what the nested pump handed
-- over), and no pump polls once a callback closed the context. Each record
-- is handed over under a pcall of its own (see hand).
function Ctx:_pump()
  self.scheduled = false
  if self.closed then return end
  local t0 = vim.uv.hrtime()
  self.stats.pumps = self.stats.pumps + 1
  -- the outermost pump reuses the preallocated array; a nested one gets its own
  local buf = self.depth == 0 and self.done_buf or ffi.new("jnv_done[?]", BATCH)
  if self.depth > 0 then self.stats.nested = self.stats.nested + 1 end
  self.depth = self.depth + 1
  local base = self.nframes
  local ok, err = pcall(function()
    while not self.closed do
      if #self.stash > 0 and not self:_drain_stash(t0) then return end
      local n = tonumber(self.lib.jnv_poll(self.ptr, buf, BATCH))
      local hook = M._on_batch
      if hook then pcall(hook, n, self.depth) end
      if n > 0 then
        local pre = self:_prefetch(buf, n)
        local k = push_frame(self, buf, n, false, pre)
        for i = 0, n - 1 do
          local rec = buf[i]
          if rec.kind ~= 0 then
            hand(self, rec, pre and pre[i], "pump")
          end
        end
        pop_frames(self, k - 1)
      end
      if n < BATCH and #self.stash == 0 then break end
      if vim.uv.hrtime() - t0 > TICK_NS then self:_schedule(); break end
    end
  end)
  pop_frames(self, base)
  self.depth = self.depth - 1
  if not ok then log("error", "libjupynvim pump: " .. tostring(err)) end
  local dt = vim.uv.hrtime() - t0
  if dt > self.stats.max_tick_ns then self.stats.max_tick_ns = dt end
end

-- Dispatch the stash in order, within the tick that started at t0: true
-- once it is empty, false when the tick ran out first (the rest stays at
-- the front of the stash, ahead of what callbacks stashed since, and the
-- pump is scheduled) or a callback closed the context (the rest is
-- dropped, its frames freed).
function Ctx:_drain_stash(t0)
  while #self.stash > 0 do
    local st = self.stash
    self.stash = {}
    local n = #st
    for i = 1, n do
      local r = st[i]
      st[i] = false
      hand(self, r, r.pre, "pump")
      if self.closed then
        for j = i + 1, n do drop_stashed(self, st[j]) end
        return false
      end
      if (i < n or #self.stash > 0) and vim.uv.hrtime() - t0 > TICK_NS then
        local rest = {}
        for j = i + 1, n do rest[#rest + 1] = st[j] end
        for _, later in ipairs(self.stash) do rest[#rest + 1] = later end
        self.stash = rest
        self:_schedule()
        return false
      end
    end
  end
  return true
end

local KIND_WEB, KIND_WEB_EVENT, OK = M.KIND.WEB, M.KIND.WEB_EVENT, M.STATUS.OK

-- One web record of a batch, before any callback of it runs: its text,
-- read once (the result buffer is freed at once), and the frame it names,
-- fetched now while the library still holds it, when something will get
-- it (a reply whose job waits for it, an event while its kind has a
-- handler). The frame id is the library's own splice at the end of the
-- text: `"frame":<id>,"cached":<bool>}` on a reply, `"frame":<id>}` on an
-- event; only the tail is searched, so a large reply costs no more.
local function prefetch_one(self, rec)
  local r = rec.result
  if r == nil then return { text = nil } end
  local text = ffi.string(r.ptr, tonumber(r.len))
  rec.result = nil
  self.lib.jnv_buf_free(r)
  local p = { text = text }
  local tail = #text > 64 and text:sub(-64) or text
  local id
  if rec.kind == KIND_WEB then
    if self.pending[tonumber(rec.job)] ~= nil then id = tail:match('"frame":(%d+),"cached":%a+}$') end
  elseif not self.closed and self:_handler(KIND_WEB_EVENT) ~= nil then
    id = tail:match('"frame":(%d+)}$')
  end
  if id then p.frame = self:web_frame(tonumber(id)) end
  return p
end

-- The pre-pass over a batch of n records, a pump's or an await's (the
-- library holds a reply's frame only until the next jnv_poll): a side
-- table by record index for the web replies that succeeded and the web
-- events, or nil when the batch has none (nothing is done for other
-- kinds).
function Ctx:_prefetch(buf, n)
  local side
  for i = 0, n - 1 do
    local rec = buf[i]
    local kind = rec.kind
    if (kind == KIND_WEB and rec.status == OK) or kind == KIND_WEB_EVENT then
      local okp, p = pcall(prefetch_one, self, rec)
      if okp then
        side = side or {}
        side[i] = p
      else
        log("error", "libjupynvim pump: " .. tostring(p))
      end
    end
  end
  return side
end

-- The frame lent to a record's callback, once that returned: off the lent
-- list and freed, unless the callback kept it (keep) or freed it (free).
function Ctx:_give_back(p)
  local lent = S.lent
  for k = #lent, 1, -1 do
    if lent[k] == p then
      table.remove(lent, k)
      break
    end
  end
  local b = p.frame
  p.frame = nil
  if b ~= nil and not p.kept then
    RAW[b] = nil
    ffi.gc(b, nil)
    self.lib.jnv_buf_free(b)
  end
end

-- The handler for a record of `kind` that belongs to no job: this context's
-- own, then, for the default context, the one on_event registered.
function Ctx:_handler(kind)
  local own = self.event_handlers
  local h = own and own[kind]
  if h == nil and self == S.ctx then h = S.event_handlers[kind] end
  return h
end

-- One completion, from the pump, an await or the stash: rec is a record
-- of a polled batch or a stash entry (the same fields). Its fields are
-- read first: a callback may run a nested pump or close the context. pre
-- is what the pre-pass read of a web record (its text and frame); its
-- result buffer is gone then.
function Ctx:_finish(rec, pre)
  local job, status, result, kind = rec.job, rec.status, rec.result, rec.kind
  local lib = self.lib
  local id = tonumber(job)
  local buf = result ~= nil and ffi.gc(result, lib.jnv_buf_free) or nil
  local e = self.pending[id]
  self.pending[id] = nil -- releases the input's anchor
  if not e then
    -- an event (job 0), or a job closed by an earlier callback (the entry
    -- was dropped or is in the graveyard): its kind's handler, if any,
    -- while open
    local h = not self.closed and self:_handler(tonumber(kind)) or nil
    local text = pre and pre.text
    if buf then
      if h then text = ffi.string(buf.ptr, tonumber(buf.len)) end
      ffi.gc(buf, nil)
      lib.jnv_buf_free(buf)
    end
    if h then
      local ok, err = xpcall(h, debug.traceback, status, text, pre and pre.frame)
      if not ok then log("error", "libjupynvim event handler: " .. tostring(err)) end
    end
    return
  end
  self.stats.done = self.stats.done + 1
  local ok, err
  if status == OK and e.raw then
    ok, err = xpcall(e.cb, debug.traceback, true, hand_out(buf))
  else
    local text = pre and pre.text
    if buf then
      text = ffi.string(buf.ptr, tonumber(buf.len))
      ffi.gc(buf, nil)
      lib.jnv_buf_free(buf)
    end
    if status == OK and e.web then
      ok, err = xpcall(e.cb, debug.traceback, true, text, pre and pre.frame)
    elseif status == OK then
      ok, err = xpcall(e.cb, debug.traceback, true, text)
    else
      ok, err = xpcall(e.cb, debug.traceback, false, text or status_name(status), status)
    end
  end
  if not ok then log("error", "libjupynvim callback: " .. tostring(err)) end
end

local usleep_ready

-- Copy a polled record to the stash and mark its entry (a web engine event
-- has none), with what the pre-pass read of it: a result that is never
-- dispatched (the context closed first) is freed by the collector, a
-- frame by drop_stashed.
local function stash_record(self, e, job, kind, status, result, pre)
  if e then e.stashed = true end
  self.stash[#self.stash + 1] = {
    job = job, kind = kind, status = status, pre = pre,
    result = result ~= nil and ffi.gc(result, self.lib.jnv_buf_free) or nil,
  }
end

-- How many of the ids in want still wait: an id whose entry is gone
-- (dispatched) or stashed (arrived) leaves want.
local function still_waiting(self, want, n)
  for id in pairs(want) do
    local e = self.pending[id]
    if not e or e.stashed then
      want[id] = nil
      n = n - 1
    end
  end
  return n
end

-- For an await in a callback, before it polls: the batches below it
-- (frames 1 to top: the one dispatching that callback and any under it)
-- may hold completions it wants, already off the library's queue. A
-- wanted inline one is finished now; a wanted plain one counts as arrived
-- (its batch dispatches it next). A plain record that an await's batch has
-- not reached yet would be stashed after what this await stashes, so it
-- moves to the stash now, keeping the poll order, and so does a web engine
-- event, with what the pre-pass read of either. Returns how many of want
-- still wait.
function Ctx:_take_held(want, n, top)
  local pending = self.pending
  for k = 1, top do
    local fb, by_await, pre = self.frame_buf[k], self.frame_await[k], self.frame_pre[k]
    for i = 0, self.frame_n[k] - 1 do
      if self.closed then return n end
      local rec = fb[i]
      local job, kind = rec.job, rec.kind
      -- kind 0: taken already
      if kind ~= 0 and job == 0 then
        -- an event its batch has not reached: an await's batch moves it
        if by_await then
          local status = rec.status
          take(rec)
          stash_record(self, nil, job, kind, status, nil, pre and pre[i])
        end
      elseif kind ~= 0 then
        local id = tonumber(job)
        local e = pending[id]
        -- an entry still there and not stashed: a record its batch has not reached
        if e and not e.stashed then
          local wanted = want[id]
          if wanted then
            want[id] = nil
            n = n - 1
          end
          if e.inline then
            if wanted then
              local snap = { job = job, kind = kind, status = rec.status, result = rec.result }
              take(rec)
              hand(self, snap, pre and pre[i], "await")
            end
          elseif by_await then
            local status, result = rec.status, rec.result
            take(rec)
            stash_record(self, e, job, kind, status, result, pre and pre[i])
          end
        end
      end
    end
  end
  return n
end

-- Wait on the main thread for the completion of the jobs in ids ({ [id] =
-- true }) for at most budget_ms: true when none of them waits any more,
-- false when the budget ran out first. A job waits until its completion is
-- polled: an id that is not pending, a completion already stashed or held
-- by a batch below this await, and a closed context do not wait. The wait
-- polls the library into an array of its own, so it is safe at any pump
-- depth; in a callback it first takes what the batches below it hold
-- (Ctx:_take_held). Inside the wait only callbacks of jobs submitted with
-- opts.inline run (awaited or not): one this await polls runs when its
-- completion is met, a wanted one that a batch below holds runs at once,
-- and the other inline completions that a batch below holds run when that
-- batch reaches them, so after this await's own. Every other completion,
-- an awaited plain job's and a web engine event included, is copied to
-- the stash, which the pump (scheduled by await) dispatches in the order
-- the completions were polled. The pre-pass reads each batch it polls
-- first, as the pump's does: the frame a web record names is held by the
-- library only until the next poll, so it travels in the stash with its
-- record. Between empty polls it sleeps 100 microseconds, so a wait costs
-- the library's threads nothing (stats.polls counts the polls an await
-- makes).
function Ctx:await(ids, budget_ms)
  if self.closed then return true end
  local want, n = {}, 0
  for id in pairs(ids) do
    local e = self.pending[id]
    if e and not e.stashed then
      want[id] = true
      n = n + 1
    end
  end
  if n == 0 then return true end
  if usleep_ready == nil then
    usleep_ready = pcall(M.cdef, "usleep", "int usleep(unsigned int usec);")
  end
  local limit = (tonumber(budget_ms) or 0) * 1e6
  local t0 = vim.uv.hrtime()
  local lib = self.lib
  local buf = self.await_depth == 0 and self.await_buf or ffi.new("jnv_done[?]", BATCH)
  self.await_depth = self.await_depth + 1
  local base = self.nframes
  local ok, err = pcall(function()
    if base > 0 then n = still_waiting(self, want, self:_take_held(want, n, base)) end
    while n > 0 and not self.closed do
      self.stats.polls = self.stats.polls + 1
      local got = tonumber(lib.jnv_poll(self.ptr, buf, BATCH))
      if got > 0 then
        local pre = self:_prefetch(buf, got)
        local k = push_frame(self, buf, got, true, pre)
        for i = 0, got - 1 do
          local rec = buf[i]
          local job, kind = rec.job, rec.kind
          if kind ~= 0 then
            local p = pre and pre[i]
            local e = job ~= 0 and self.pending[tonumber(job)] or nil
            if (job == 0 and not self.closed) or (e and not e.inline) then
              local status, result = rec.status, rec.result
              take(rec)
              stash_record(self, e, job, kind, status, result, p)
            else
              -- an inline job's (or a closed one's): its entry goes in
              -- _finish, so an await nested in its callback skips it
              hand(self, rec, p, "await")
            end
          end
        end
        pop_frames(self, k - 1)
        n = still_waiting(self, want, n)
      end
      if n == 0 or self.closed or vim.uv.hrtime() - t0 >= limit then break end
      if got == 0 then
        if usleep_ready then ffi.C.usleep(100) else vim.uv.sleep(1) end
      end
    end
  end)
  pop_frames(self, base)
  self.await_depth = self.await_depth - 1
  if #self.stash > 0 then self:_schedule() end
  if not ok then log("error", "libjupynvim await: " .. tostring(err)) end
  return n == 0 or self.closed
end

-- The kind of PTR_KINDS that `kind` is, or nil. Judged by the integer the C
-- side would see: a float, a float string or a cdata number that the FFI
-- would turn into such a kind is refused too, and the message names the
-- kind itself.
local function ptr_kind_of(kind)
  local k = tonumber(kind)
  if k == nil or k ~= k then return nil end
  k = (k >= 0 and math.floor(k) or math.ceil(k)) % 4294967296
  if M.PTR_KINDS[k] == true then return k end
  return nil
end

-- The refusal names the entry that takes a request pointer: call_raw_ptr
-- for a call, submit_ptr for a submit.
local function ptr_kind_message(k, entry)
  return ("libjupynvim: kind %d takes a request pointer (%s)"):format(k, entry)
end

-- A request pointer and its length, checked: the caller's mistake (not a
-- cdata pointer, not a number of bytes) raises at the caller's caller.
local function ptr_input(ptr, len, who)
  who = who or "call_raw_ptr"
  if type(ptr) ~= "cdata" then
    error(("libjupynvim %s: ptr must be a cdata pointer, not a %s"):format(who, type(ptr)), 3)
  end
  if type(len) ~= "number" or len ~= len or len < 0 then
    error(("libjupynvim %s: len must be a number of bytes"):format(who), 3)
  end
end

-- What ran synchronously, by kind (stats.calls): counted when the call
-- reaches the library, so a refused one is not.
local function count_call(self, kind)
  local k = tonumber(kind)
  if k then
    local c = self.stats.calls
    c[k] = (c[k] or 0) + 1
  end
end

-- Queue a job. data (a string or nil) is read in place by a worker, so it
-- stays anchored here until the job's completion is dispatched; opts.copy
-- makes the library copy it instead. opts.priority: "visible", "normal"
-- (default) or "background". opts.raw: cb gets the result buffer (cdata)
-- and frees it with M.free. opts.inline: an await that polls this job's
-- completion, or waits for it, finishes it itself (its callback runs
-- inside the wait) instead of leaving it to the pump. cb(true, value) on
-- success, cb(false, message, status) otherwise; it always runs on the
-- main loop, never in a fast event.
-- Returns the job id, or nil, why, status.
function Ctx:submit(kind, data, opts, cb)
  local pk = ptr_kind_of(kind)
  if pk then return nil, ptr_kind_message(pk, "submit_ptr"), M.STATUS.EINVAL end
  if self.closed then return nil, "closed" end
  opts = opts or {}
  data = data or ""
  if type(data) ~= "string" then error("libjupynvim submit: data must be a string or nil", 2) end
  local prio = M.PRIO[opts.priority or "normal"]
  if not prio then error("libjupynvim submit: unknown priority " .. tostring(opts.priority), 2) end
  local flags = prio + (opts.copy and M.FLAG_COPY or 0)
  local st = self.lib.jnv_submit(self.ptr, kind, flags, data, #data, self.id1)
  if st ~= 0 then return nil, status_name(st), st end
  local id = tonumber(self.id1[0])
  self.pending[id] = { cb = cb or noop, data = (not opts.copy) and data or nil, raw = opts.raw, inline = opts.inline }
  return id
end

-- Queue a job whose input is a request in memory the caller owns (kind 1537,
-- a jnv_outtext_req, or kind 1538, a jnv_outtext_store_req): req is a cdata pointer (anything else raises) to len
-- bytes, anchor is whatever the request points at (the Lua string that holds
-- the text). A worker reads the text in place, so the entry keeps the
-- request and the anchor until the completion is dispatched (and, after
-- close, for the rest of the process). The 24-byte request itself is copied
-- by the library unless opts.copy is false, so with the default a request
-- made in a local (ffi.new, then cast to a pointer) needs no anchor of its
-- own, as long as the caller keeps the request itself referenced until this
-- returns: req, a pointer, does not keep that memory alive, and a collection
-- before the library copies it would free it (so never pass it in a tail
-- call that drops the request's last reference). With opts.copy = false the
-- worker reads the request in place too,
-- and the entry keeps only the pointer, which does not keep the memory
-- alive: the caller puts the request memory in anchor with the text (for
-- example { reqbuf, text }). Options as submit. Returns the job id, or nil,
-- why, status.
function Ctx:submit_ptr(kind, req, len, anchor, opts, cb)
  ptr_input(req, len, "submit_ptr")
  if self.closed then return nil, "closed" end
  opts = opts or {}
  local prio = M.PRIO[opts.priority or "normal"]
  if not prio then error("libjupynvim submit_ptr: unknown priority " .. tostring(opts.priority), 2) end
  local copy = opts.copy ~= false
  local flags = prio + (copy and M.FLAG_COPY or 0)
  local st = self.lib.jnv_submit(self.ptr, kind, flags, req, len, self.id1)
  if st ~= 0 then return nil, status_name(st), st end
  local id = tonumber(self.id1[0])
  self.pending[id] = { cb = cb or noop, data = { req, anchor }, raw = opts.raw, inline = opts.inline }
  return id
end

function Ctx:cancel(id)
  if self.closed or type(id) ~= "number" then return false end
  return self.lib.jnv_cancel(self.ptr, id) == 0
end

-- ── the web engine (jupynvim.web is its consumer) ────────────────────────

-- jnv_web_config: the library side's key=value text. Its status (0 ok).
function Ctx:web_config(text)
  if self.closed then return M.STATUS.ESHUTDOWN end
  if type(text) ~= "string" then error("libjupynvim web_config: text must be a string", 2) end
  return tonumber(self.lib.jnv_web_config(self.ptr, text, #text))
end

-- Queue a web request. head (JSON) and body are read in place by the
-- library until its completion is polled (jnv_web_send never copies), so
-- both strings stay anchored in the job's pending entry: _finish drops the
-- entry, and close's graveyard keeps it for the rest of the process.
-- cb(true, json_text, frame_buf) on success, where frame_buf is the frame
-- the reply names, already fetched (a jnv_buf* read in place), or nil;
-- cb(false, json_text, status) otherwise. frame_buf is lent: the pump frees
-- it when cb returns, unless cb takes it with M.keep. Main loop only.
-- Returns the job id, or nil, why, status.
function Ctx:web_send(op, view, flags, head, body, cb)
  if self.closed then return nil, "closed", M.STATUS.ESHUTDOWN end
  head, body = head or "{}", body or ""
  if type(head) ~= "string" or type(body) ~= "string" then
    error("libjupynvim web_send: head and body must be strings", 2)
  end
  local st = self.lib.jnv_web_send(self.ptr, op, view or 0, flags or 0, head, #head, body, #body, self.id1)
  if st ~= 0 then return nil, status_name(st), st end
  local id = tonumber(self.id1[0])
  self.pending[id] = { cb = cb or noop, web = true, head = head, body = body }
  return id
end

-- A frame by id: a jnv_buf* over its pixels, the caller's (free it with
-- M.free once done: the garbage collector cannot weigh the mapping behind
-- it, so it frees a forgotten one only eventually), or nil and the status
-- when it is unknown or was evicted.
function Ctx:web_frame(id)
  if self.closed then return nil, M.STATUS.ESHUTDOWN end
  local out = self.out1
  local st = self.lib.jnv_web_frame(self.ptr, id, out)
  local b = out[0]
  out[0] = nil
  if b == nil then return nil, st end
  b = ffi.gc(b, self.lib.jnv_buf_free)
  if st ~= 0 then return nil, st end
  return hand_out(b)
end

-- The web client's state as JSON text, or nil.
function Ctx:web_state()
  if self.closed then return nil end
  local out = self.out1
  local st = self.lib.jnv_web_state(self.ptr, out)
  local b = out[0]
  out[0] = nil
  if b == nil then return nil end
  local text = ffi.string(b.ptr, tonumber(b.len))
  self.lib.jnv_buf_free(b)
  if st ~= 0 then return nil end
  return text
end

-- Stop the helper now (never waits); its status.
function Ctx:web_stop()
  if self.closed then return M.STATUS.ESHUTDOWN end
  return tonumber(self.lib.jnv_web_stop(self.ptr))
end

-- fn(status, text, frame_buf) for this context's records of `kind` that
-- belong to no job (frame_buf lent as web_send's); nil removes it.
function Ctx:on_event(kind, fn)
  self.event_handlers = self.event_handlers or {}
  self.event_handlers[kind] = fn
end

local function call_input(data)
  data = data or ""
  if type(data) ~= "string" then error("libjupynvim call: data must be a string or nil", 3) end
  return data
end

-- Run a job on this thread (bounded work only): ok, value or message, status.
function Ctx:call(kind, data)
  local pk = ptr_kind_of(kind)
  if pk then return false, ptr_kind_message(pk, "call_raw_ptr"), M.STATUS.EINVAL end
  if self.closed then return false, "closed", M.STATUS.ESHUTDOWN end
  data = call_input(data)
  local out = self.out1
  count_call(self, kind)
  local st = self.lib.jnv_call(self.ptr, kind, data, #data, out)
  local b = out[0]
  local text
  if b ~= nil then
    out[0] = nil
    text = ffi.string(b.ptr, tonumber(b.len))
    self.lib.jnv_buf_free(b)
  end
  if st == 0 then return true, text, st end
  return false, text or status_name(st), st
end

-- As call, but the result buffer itself: status, buf (or nil). The caller
-- frees it with M.free (the garbage collector does otherwise).
function Ctx:call_raw(kind, data)
  if ptr_kind_of(kind) then return M.STATUS.EINVAL, nil end
  if self.closed then return nil, "closed" end
  data = call_input(data)
  local out = self.out1
  count_call(self, kind)
  local st = self.lib.jnv_call(self.ptr, kind, data, #data, out)
  local b = out[0]
  out[0] = nil
  if b == nil then return st, nil end
  return st, hand_out(ffi.gc(b, self.lib.jnv_buf_free))
end

-- As call_raw for a request that lives in memory the caller owns: ptr is a
-- cdata pointer (anything else raises) to len bytes, which stay alive and
-- unchanged until this returns. With submit_ptr, the only way to send a
-- kind of PTR_KINDS (1280, 1281, 1537, 1538): the library reads the memory
-- the request points at.
function Ctx:call_raw_ptr(kind, ptr, len)
  ptr_input(ptr, len)
  if self.closed then return nil, "closed" end
  local out = self.out1
  count_call(self, kind)
  local st = self.lib.jnv_call(self.ptr, kind, ptr, len, out)
  local b = out[0]
  out[0] = nil
  if b == nil then return st, nil end
  return st, hand_out(ffi.gc(b, self.lib.jnv_buf_free))
end

function Ctx:pending_count()
  local n = 0
  for _ in pairs(self.pending) do n = n + 1 end
  return n
end

-- Never waits: the library drops queued jobs and tells running ones to stop.
-- A running job may still read its input, so the pending table (with every
-- anchor) moves to the graveyard for the rest of the process, less the
-- entries of jobs whose completion was already polled (stashed, or in a
-- batch being dispatched): no worker reads their input any more.
function Ctx:close()
  if self.closed then return end
  self.closed = true
  self.lib.jnv_close(self.ptr)
  self.ptr = nil
  local pending = self.pending
  for id, e in pairs(pending) do
    if e.stashed then pending[id] = nil end
  end
  for k = 1, self.nframes do
    local fb = self.frame_buf[k]
    for i = 0, self.frame_n[k] - 1 do pending[tonumber(fb[i].job)] = nil end
  end
  if next(pending) ~= nil then S.graveyard[#S.graveyard + 1] = pending end
  self.pending = {}
  -- the results in the stash are freed by the collector, its frames now
  for _, r in ipairs(self.stash) do drop_stashed(self, r) end
  self.stash = {}
  -- jnv_close closed the write end under its lock: no wake can follow
  local p = self.pipe
  if p and not p:is_closing() then
    p:read_stop()
    p:close()
  end
end

-- ── the module ───────────────────────────────────────────────────────────

-- msg as a line that fits the message line as the screen is now, so it
-- never stops at the hit-enter prompt, which swallows the key the user
-- types next (a leader Space, so the keys after it run as plain commands).
-- With Neovim's defaults (showcmd, ruler, laststatus 2, cmdheight 1) the
-- room is the width less 12 cells, the showcmd column: 68 at 80 columns.
-- The notices are written to fit 80 columns; a narrower screen gets short
-- instead, cut to the room when even that is too long. Widths are the cells
-- a line takes on screen (strdisplaywidth), so an alias or a path in CJK,
-- emoji or with combining marks counts as it shows, and a cut ends between
-- characters, never inside one or between a letter and its combining
-- marks, and not on a blank. A line break would start a second row, so it
-- is a space here.
-- Main loop only.
function M._one_line(msg, short)
  local ok, room = pcall(function() return vim.v.echospace end)
  room = ok and tonumber(room) or nil
  msg = msg:gsub("%s*\n%s*", " ")
  if not room or room < 1 then return msg end
  local cells = vim.fn.strdisplaywidth
  if cells(msg) <= room then return msg end
  short = short and short:gsub("%s*\n%s*", " ") or msg
  if cells(short) <= room then return short end
  -- the most whole characters that fit (skipcc: a letter and its combining
  -- marks are one)
  local lo, hi = 0, vim.fn.strchars(short, 1)
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if cells(vim.fn.strcharpart(short, 0, mid, 1)) <= room then lo = mid else hi = mid - 1 end
  end
  return (vim.fn.strcharpart(short, 0, lo, 1):gsub("%s+$", ""))
end

-- The one notice per process for a library that is there but unusable:
-- one line that names :checkhealth jupynvim (at most 68 characters, see
-- _one_line). The reason and the fix go to the log, and status() and
-- :checkhealth give them in full.
local function notify_once()
  if S.notified then return end
  S.notified = true
  log("warn", ("jupynvim: libjupynvim %s. %s. Everything keeps working without it."):format(
    tostring(S.reason), tostring(S.fix)))
  local what = S.state == "mismatch" and "does not match"
    or tostring(S.reason):find("^could not be loaded") and "could not be loaded"
    or "could not start"
  local msg = ("jupynvim: libjupynvim %s; see :checkhealth jupynvim"):format(what)
  vim.schedule(function()
    vim.notify(M._one_line(msg, "jupynvim: see :checkhealth jupynvim"), vim.log.levels.WARN)
  end)
end

local function hook_leave()
  local function add()
    vim.api.nvim_create_autocmd("VimLeavePre", {
      group = vim.api.nvim_create_augroup("jupynvim_native", { clear = true }),
      callback = function() M.shutdown() end,
    })
  end
  if vim.in_fast_event() then vim.schedule(add) else add() end
end

local function load_now()
  local path, state, reason, source = resolve()
  S.path, S.source = path, source
  if not path then return state, reason end
  -- the probe's Neovim died of it, or its load never returned: mapping it
  -- here would take this one down or never return
  local w = S.warm
  local refused = w and w.path == path and (w.killed or w.late)
  if refused then
    return "error", ("could not be loaded from %s: %s"):format(path, refused)
  end
  local lib, st, why, info = M._open_lib(path, { want = plugin_version(plugin_root()) })
  if info then S.version, S.abi, S.abi_major, S.abi_minor = info.version, info.abi, info.major, info.minor end
  if not lib then return st, why end
  local ctx, err = Ctx.new(lib, workers_of(config().workers))
  if not ctx then return "error", err end
  S.lib, S.ctx, S.workers = lib, ctx, ctx.workers
  return "ok"
end

-- Discover, check and start the library, once per process. Never throws.
function M.load()
  if S.state ~= "unloaded" then return S.state == "ok" end
  local t0 = vim.uv.hrtime()
  S.path, S.source = nil, nil -- this load's, also when it throws
  local ok, state, reason = pcall(load_now)
  if not ok then state, reason = "error", "could not start: " .. tostring(state) end
  S.state, S.reason, S.fix = state, reason, fix_for(state, S.source)
  S.load_ms = (vim.uv.hrtime() - t0) / 1e6
  if state == "ok" then
    local okh, herr = pcall(hook_leave)
    if not okh then log("warn", "libjupynvim: no VimLeavePre hook: " .. tostring(herr)) end
  elseif state == "mismatch" or state == "error" then
    notify_once()
  else
    log("debug", ("libjupynvim %s: %s"):format(state, tostring(reason)))
  end
  return state == "ok"
end

function M.available()
  return M.load() and S.state == "ok"
end

-- For a caller that may wait on the main loop (:checkhealth): available(),
-- with the first open away from this process first, as warm() starts it,
-- waited for up to ms (default: the probe's limit and 2 s). Unlike
-- when_ready it never asks for an install. False, with the state still
-- unloaded, if that first open has not finished by then.
function M._load_waiting(ms)
  if S.state == "unloaded" and M.warm() and S.warm and not S.warm.done then
    vim.wait(ms or (probe_limit() + 2000), function() return S.warm == nil or S.warm.done end, 10)
    if S.warm and not S.warm.done then return false end
  end
  return M.available()
end

-- The advice, at the time it is asked for: while a background install
-- (connect.lua's, which sets _lib_bg_state on the main module) is running
-- or has put a matching library in place, an install is no longer the
-- thing to do.
local function live_fix()
  if S.source ~= "plugin" or not STALE[S.state] then return S.fix end
  local J = package.loaded["jupynvim"]
  local bg = type(J) == "table" and J._lib_bg_state or nil
  if bg == "running" then
    return S.state == "missing" and "A matching libjupynvim is being installed in the background; it loads on its next use"
      or "A matching libjupynvim is being installed in the background; restart Neovim once it is in"
  end
  if bg == "done" and S.state ~= "missing" then return "A matching libjupynvim was installed; restart Neovim to load it" end
  return S.fix
end

-- state: "unloaded", "ok", "disabled", "unsupported", "missing", "mismatch",
-- "error" or "closed"; reason and fix say why and what to do; source is
-- where path came from: "env" (JUPYNVIM_NATIVE), "setup" (native.path) or
-- "plugin" (core/target/release), nil when there is no path.
function M.status()
  return {
    state = S.state, reason = S.reason, fix = live_fix(), path = S.path, source = S.source,
    version = S.version, abi = S.abi, workers = S.workers, load_ms = S.load_ms,
  }
end

local function unavailable()
  return "libjupynvim unavailable: " .. tostring(S.reason or S.state)
end

function M.submit(kind, data, opts, cb)
  local pk = ptr_kind_of(kind)
  if pk then return nil, ptr_kind_message(pk, "submit_ptr"), M.STATUS.EINVAL end
  if not M.load() then return nil, unavailable() end
  return S.ctx:submit(kind, data, opts, cb)
end

-- As submit for a request pointer (see Ctx:submit_ptr). A request that is
-- not a cdata pointer raises, as for call_raw_ptr.
function M.submit_ptr(kind, req, len, anchor, opts, cb)
  ptr_input(req, len, "submit_ptr")
  if not M.load() then return nil, unavailable() end
  return S.ctx:submit_ptr(kind, req, len, anchor, opts, cb)
end

-- Wait up to budget_ms for the jobs in ids ({ [id] = true }) of the default
-- context (see Ctx:await). True when none is pending, and also when there
-- is no library: nothing was ever submitted.
function M.await(ids, budget_ms)
  local ctx = S.ctx
  if S.state ~= "ok" or not ctx then return true end
  return ctx:await(ids, budget_ms)
end

function M.cancel(id)
  if not M.load() then return false, unavailable() end
  return S.ctx:cancel(id)
end

function M.call(kind, data)
  local pk = ptr_kind_of(kind)
  if pk then return false, ptr_kind_message(pk, "call_raw_ptr"), M.STATUS.EINVAL end
  if not M.load() then return false, unavailable() end
  return S.ctx:call(kind, data)
end

function M.call_raw(kind, data)
  if ptr_kind_of(kind) then return M.STATUS.EINVAL, nil end
  if not M.load() then return nil, unavailable() end
  return S.ctx:call_raw(kind, data)
end

-- As call_raw for a request pointer (see Ctx:call_raw_ptr).
function M.call_raw_ptr(kind, ptr, len)
  ptr_input(ptr, len)
  if not M.load() then return nil, unavailable() end
  return S.ctx:call_raw_ptr(kind, ptr, len)
end


-- The web engine on the default context (see the Ctx methods).
function M.web_config(text)
  if not M.load() then return nil, unavailable() end
  return S.ctx:web_config(text)
end

function M.web_send(op, view, flags, head, body, cb)
  if not M.load() then return nil, unavailable() end
  return S.ctx:web_send(op, view, flags, head, body, cb)
end

function M.web_frame(id)
  if not M.load() then return nil end
  return S.ctx:web_frame(id)
end

function M.web_state()
  if not M.load() then return nil end
  return S.ctx:web_state()
end

function M.web_stop()
  if not M.load() then return nil, unavailable() end
  return S.ctx:web_stop()
end

-- fn(status, text, frame_buf), on the main loop under xpcall, for each
-- record of `kind` of the default context that belongs to no job (the
-- web engine's events); frame_buf is lent as web_send's. nil removes it.
-- Registering loads nothing.
function M.on_event(kind, fn)
  S.event_handlers[kind] = fn
end

-- The loader's state (status().state) without loading anything.
function M.load_state() return S.state end

-- The plugin's directory, its version (core/Cargo.toml) and a path made
-- absolute as the loader makes the library's: for jupynvim.web.
function M._root() return plugin_root() end
function M._version() return plugin_version(plugin_root()) end
M._absolute = absolute

-- The lent entry of buf (a frame a running callback got), or nil.
local function lent_entry(buf)
  local lent = S.lent
  for k = #lent, 1, -1 do
    local p = lent[k]
    if p.frame ~= nil and p.frame == buf then return p end
  end
  return nil
end

-- Free a result buffer (raw callbacks, call_raw, web_frame, keep). A frame
-- lent to the running callback may be freed too: the pump then does not
-- free it again.
function M.free(buf)
  if buf == nil then return end
  local p = type(buf) == "cdata" and lent_entry(buf) or nil
  if p then
    buf = p.frame
    p.frame = nil
  end
  if buf == nil or not RAW[buf] then return end
  RAW[buf] = nil
  ffi.gc(buf, nil)
  S.lib.jnv_buf_free(buf)
end

-- Keep a frame lent to the running callback (a web reply's or event's
-- frame_buf) past its return: the buffer, now the caller's, to free with
-- M.free; nil when buf is not lent now (that callback already returned).
function M.keep(buf)
  if type(buf) ~= "cdata" then return nil end
  local p = lent_entry(buf)
  if not p then return nil end
  p.kept = true
  return p.frame
end

-- Read a result in place: its pointer and length. A buffer already freed
-- (or one that is no raw result) raises.
function M.view(buf)
  if buf == nil or not RAW[buf] then error("libjupynvim view: the buffer was freed or is not a raw result", 2) end
  return buf.ptr, tonumber(buf.len)
end

-- Copy a result into a Lua string, then free it.
function M.tostring(buf)
  if buf == nil or not RAW[buf] then return nil end
  local s = ffi.string(buf.ptr, tonumber(buf.len))
  M.free(buf)
  return s
end

-- 4 and 8 byte little-endian encodings (job inputs such as SLEEP and FILL).
function M.u32(n) return ffi.string(ffi.new("uint32_t[1]", n), 4) end
function M.u64(n) return ffi.string(ffi.new("uint64_t[1]", n), 8) end

function M.lib()
  if M.load() then return S.lib end
  return nil
end

-- Is the library loaded and running? Reads the state and nothing else: it
-- never loads, never opens a file, never touches vim.api, so a read
-- callback may ask on every read (rpc.lua does, until it moves the framing
-- of the backend's stream from its Lua reader to the library's).
function M.ready()
  return S.state == "ok"
end

-- A frame reader of the library (ABI 1.3, jnv_frames_*): bytes pushed in
-- reads of any size, whole payloads out in order, in time proportional to
-- the bytes. nil when the library is not loaded (it never loads one) or
-- could not make a reader. fr.push(s) copies the string and returns 0;
-- fr.next() returns the next whole frame's payload as a string, or nil
-- until more is pushed; fr.free() frees the reader (the collector does
-- when the table goes), after which push gives -1 and next nil. One
-- thread, as every call into the library.
--
-- The buffer a frame over 4 MiB grew is kept by the library as its spare for
-- the next big frame, and given back at the next frame that fits, by its own
-- thread a second after it was left, or with the last reader
-- (core/native/src/rpc/mod.rs): nothing here waits for that.
function M.frames()
  if S.state ~= "ok" or not ffi or not S.lib then return nil end
  local lib = S.lib
  local f = lib.jnv_frames_new()
  if f == nil then return nil end
  f = ffi.gc(f, lib.jnv_frames_free)
  local push_c, next_c, to_string = lib.jnv_frames_push, lib.jnv_frames_next, ffi.string
  local pp = ffi.new("const uint8_t *[1]")
  local lp = ffi.new("size_t[1]")
  local fr = {}
  function fr.push(s) return tonumber(push_c(f, s, #s)) end
  function fr.next()
    if next_c(f, pp, lp) ~= 1 then return nil end
    return to_string(pp[0], tonumber(lp[0]))
  end
  function fr.free()
    if f ~= nil then
      local h = f
      f = nil
      ffi.gc(h, nil)
      lib.jnv_frames_free(h)
    end
  end
  return fr
end

-- Does the loaded library offer ABI minor `minor` (of this major)?
function M.has_abi(minor)
  if not M.load() then return false end
  return S.abi_major == M.ABI_MAJOR and S.abi_minor >= minor
end

-- VimLeavePre: close the default context. Worker threads are never joined,
-- so Neovim exits at once whatever still runs.
function M.shutdown()
  if S.ctx then S.ctx:close() end
  if S.state == "ok" then
    S.state = "closed"
    S.reason = "closed when Neovim exited"
  end
end

-- A private context with its own worker pool (tests).
function M._new_context(opts)
  if not M.load() then return nil, unavailable() end
  return Ctx.new(S.lib, workers_of((opts or {}).workers))
end

-- After an install: a missing library is looked for again on next use, and
-- its first open happens away from the UI thread again.
function M._forget_missing()
  if S.state == "missing" then
    S.state, S.reason, S.fix, S.load_ms = "unloaded", nil, nil, nil
    S.warm = nil
  end
end

return M
