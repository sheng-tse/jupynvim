-- The script recipe of docs/scripts.md, run as it stands: send a line, a
-- selection or a "# %%" cell of a script buffer to a kernel through
-- require("jupynvim.api") and print the outputs into a scratch buffer.
--
--   bash -c 'source tests/lib/suite/test_env.sh; nvim --headless -u NONE \
--     -c "luafile tests/spec/api/api_recipe_spec.lua" -c "cquit 3"'
--   ... -c "lua API_ONLY='R1,R2'" -c "luafile ..."   only those sections
--
-- It needs the run env (tests/lib/suite/test_env.sh: its own JUPYTER_PATH and
-- kernel python, so no kernel of this user's is started and nothing of theirs
-- is written) and the built backend (cd core && cargo build --release).
--
-- With JNV_RECIPE_JULIA=<a kernelspec directory> (one that holds a
-- kernel.json for a real Julia kernel, IJulia) R6 runs that kernel instead of
-- the fake one and sends println(1 + 1) to it; the start may take 180 s.
--
-- R1 the block of the doc: at most 30 lines, one marker above it, only the
--    public API; the README section and the links; no em or en dash in the docs
-- R2 running the block adds exactly its three keymaps
-- R3 send-line, send-selection (V, v and blockwise) and send-cell (in a first,
--    a middle and a last cell, on a marker, in a file with none) on a real
--    python3 kernel put their output into the scratch buffer, in order; an
--    error and a start that fails show as text; the window comes back when it
--    was closed; the buffer shows what the code printed as a terminal does (a
--    line printed in parts, a blank line, a progress bar across outputs, a
--    result after an open line, a run that leaves a line open), and starts
--    afresh after a :bdelete
-- R4 RP-01: the script buffer keeps its lines and its changedtick and holds no
--    extmark, after every send; the check flags a planted change
-- R5 RP-01: lua/jupynvim/api/*.lua draws nothing; the check flags a planted call
-- R6 a .jl buffer reaches a kernel whose language is julia; R6b an .R buffer
--    one whose language is R (the fake ones, filetype to language)
-- R6c a buffer of a remote (jupynvim://<alias>/...): the kernel runs there, in
--    the file's directory
-- R7 a notebook of the current tab gets the send: the script sees the
--    notebook's variable and no cell changes
-- R8 CM-10: no x, v or s map of a notebook buffer, and no map the plugin adds
--    to the editor, sends code from a selection; the check flags a planted map
-- Z  every kernel and notebook is closed

local fails = 0
local function chk(name, cond, detail)
  if cond then
    io.write("  ok " .. name .. "\n")
  else
    io.write("FAIL " .. name .. (detail ~= nil and ("  -- " .. tostring(detail)) or "") .. "\n")
    fails = fails + 1
  end
end
-- A section that errors fails, and the sections after it still run.
-- API_ONLY (a global, "R1,R2"): run only the sections with those ids, for a
-- change under test; a section may need what the sections before it made.
local ONLY = rawget(_G, "API_ONLY")
local function section(title, fn)
  if ONLY then
    local id = title:match("^(%S+)")
    local picked = false
    for want in ONLY:gmatch("[^,%s]+") do if want == id then picked = true end end
    if not picked then return end
  end
  io.write("\n-- " .. title .. "\n")
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then chk(title .. ": ran to the end", false, err) end
end

local REPO = vim.fn.getcwd()
vim.opt.runtimepath:prepend(REPO)
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path

-- This editor's own graphics writes go to its stderr: not wanted here.
local chan_send = vim.api.nvim_chan_send
---@diagnostic disable-next-line: duplicate-set-field
vim.api.nvim_chan_send = function(chan, data)
  if chan == vim.v.stderr then return end
  return chan_send(chan, data)
end

local env_ok = (vim.env.JNV_RUN_ROOT or "") ~= "" and (vim.env.JUPYTER_PATH or "") ~= ""
  and (vim.env.JNV_KERNEL_PYTHON or "") ~= "" and vim.startswith(vim.env.JUPYTER_PATH, vim.env.JNV_RUN_ROOT)
chk("the spec runs in the test environment (tests/lib/suite/test_env.sh: its own JUPYTER_PATH and kernel python)", env_ok,
  "JNV_RUN_ROOT=" .. tostring(vim.env.JNV_RUN_ROOT) .. " JUPYTER_PATH=" .. tostring(vim.env.JUPYTER_PATH))
if not env_ok then vim.cmd("cquit 1") end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end
local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function wait(pred, ms) return vim.wait(ms or 30000, pred, 2) end

local tmp = vim.fn.tempname()
local PROJ, RHOME = tmp .. "/proj", tmp .. "/rhome"
for _, d in ipairs({ PROJ, tmp .. "/nb", RHOME .. "/proj" }) do vim.fn.mkdir(d, "p") end
vim.env.TERM = "xterm-kitty"
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()
local KPY = vim.env.JNV_KERNEL_PYTHON
local USERBASE = vim.trim(vim.fn.system({ KPY, "-c", "import site; print(site.getuserbase())" }))
local CORE = vim.env.JUPYNVIM_TEST_CORE or (REPO .. "/core/target/release/jupynvim-core")
local JULIA_SPEC = (vim.env.JNV_RECIPE_JULIA or "") ~= "" and vim.env.JNV_RECIPE_JULIA or nil

-- ── every request, to see what a map sends ──────────────────────────────
local RPC = require("jupynvim.rpc")
local calls = {}
local orig_spawn = RPC.spawn
---@diagnostic disable-next-line: duplicate-set-field
RPC.spawn = function(o)
  local c = orig_spawn(o)
  -- every way a request goes out: call, and the held-call paths call_now
  -- and call_checked (rpc.lua), which do not go through call
  local function recorded(call)
    return function(self, method, params, cb, ...)
      calls[#calls + 1] = { method = method, params = params or {} }
      return call(self, method, params, cb, ...)
    end
  end
  c.call, c.call_now, c.call_checked = recorded(c.call), recorded(c.call_now), recorded(c.call_checked)
  return c
end
local function sent_since(from, methods)
  local hits = {}
  for i = (from or 0) + 1, #calls do
    if methods[calls[i].method] then hits[#hits + 1] = calls[i].method end
  end
  return hits
end

local SHOWN = {}
local real_notify = vim.notify
vim.notify = function(msg, level) SHOWN[#SHOWN + 1] = { msg = tostring(msg), level = level } end

-- the keymaps of the editor: every mode, the global ones and those of every
-- buffer, as "<mode> <lhs>" (the raw lhs, so a space is a space)
-- (v is x and s together: its list repeats theirs)
local MODES = { "n", "x", "s", "o", "i", "c", "t", "l" }
local function keymaps(bufs_too, modes)
  local all = {}
  for _, m in ipairs(modes or MODES) do
    for _, km in ipairs(vim.api.nvim_get_keymap(m)) do all[m .. " " .. km.lhsraw] = true end
    if bufs_too then
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        for _, km in ipairs(vim.api.nvim_buf_get_keymap(b, m)) do all[m .. " " .. km.lhsraw .. " buf" .. b] = true end
      end
    end
  end
  return all
end

vim.g.mapleader = " "
vim.o.hidden = true   -- a script buffer that is left stays loaded, as its changedtick is checked
local MAPS_BEFORE_SETUP = keymaps(false, { "n", "v", "x", "s", "o", "i", "c", "t", "l" })
local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local CM = require("jupynvim.notebook.cellmode")
J.setup({
  core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, auto_venv = false, log_level = "warn",
  image_renderer = "placeholder",
  remote = {
    stub = { host = "stub.invalid",
             transport_cmd = { "env", "JNV_SIDE=remote", "HOME=" .. RHOME, "PYTHONUSERBASE=" .. USERBASE, CORE } },
  },
})
vim.cmd("filetype on")

-- ── the recipe, as the doc has it ───────────────────────────────────────
local DOC_PATH = REPO .. "/docs/scripts.md"
local DOC = read(DOC_PATH)
local MARKER = "<!-- recipe: send-to-kernel -->"
local function recipe_of(doc)
  local lines = vim.split(doc or "", "\n", { plain = true })
  local at
  for i, l in ipairs(lines) do
    if l == MARKER then at = i; break end
  end
  if not at then return nil, "no line " .. MARKER end
  if lines[at + 1] ~= "```lua" then return nil, "the line under the marker is " .. vim.inspect(lines[at + 1]) end
  local block = {}
  for i = at + 2, #lines do
    if lines[i] == "```" then return block, nil, at end
    block[#block + 1] = lines[i]
  end
  return nil, "the block is not closed"
end
local BLOCK, BLOCK_ERR = recipe_of(DOC)
local BLOCK_SRC = BLOCK and table.concat(BLOCK, "\n") or ""

-- Every run's end. The recipe's on_done also writes to its scratch buffer
-- (it ends a line left open), so a run must be over before its buffer is
-- deleted or a new instance takes its picture of the buffers: an end that
-- lands after that makes the old instance a buffer of its own again, which the
-- new instance would take for its own.
local KAPI = require("jupynvim.api.kernel")
local dones = 0
local orig_code_event = KAPI._on_code_event
---@diagnostic disable-next-line: duplicate-set-field
KAPI._on_code_event = function(p, from)
  orig_code_event(p, from)
  if type(p) == "table" and type(p.event) == "table" and p.event.kind == "done" then dones = dones + 1 end
end
-- every kernel of the API idle and every execute_code sent has had its end
local function settle_runs()
  local api = require("jupynvim.api")
  wait(function()
    local sent = 0
    for _, c in ipairs(calls) do if c.method == "execute_code" then sent = sent + 1 end end
    if dones < sent then return false end
    for _, h in ipairs(api.kernel.list()) do
      if h:status() ~= "idle" then return false end
    end
    return true
  end, 20000)
end

-- A recipe instance: the block run once more (its own scratch buffer, its
-- own maps over the older ones), keys pressed as a user types them, and the
-- scratch buffer it prints into.
local function reset_windows()
  settle_runs()
  vim.cmd("silent! only!")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].buftype == "nofile" and not vim.bo[b].buflisted and vim.api.nvim_buf_is_loaded(b) then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
end
local function instance(src)
  settle_runs()
  local before = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do before[b] = true end
  local f, err = load(src or BLOCK_SRC, "=scripts.md recipe")
  assert(f, err)
  f()
  local inst = {}
  -- A person sends the next thing after the last run has ended, not in the
  -- millisecond its output arrived: ipykernel 7.1.0 itself (bare, with
  -- jupyter_client and no jupynvim) stops answering now and then when a
  -- request reaches it between a run's output and its idle, or while it
  -- runs (logs/T5/probe/pipelined2.py). So every key waits for every kernel
  -- of the API to be idle again, and a moment more.
  function inst.settle()
    settle_runs()
    vim.wait(60)
  end
  function inst.press(keys)
    inst.settle()
    inst.mark = #calls
    vim.api.nvim_feedkeys(vim.keycode(keys), "x", false)
  end
  -- the code of every execute_code the keys of the last press sent
  function inst.sent()
    local codes = {}
    for i = (inst.mark or 0) + 1, #calls do
      if calls[i].method == "execute_code" then codes[#codes + 1] = calls[i].params.code end
    end
    return codes
  end
  function inst.buf()
    if inst._buf and vim.api.nvim_buf_is_valid(inst._buf) then return inst._buf end
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if not before[b] and vim.bo[b].buftype == "nofile" then inst._buf = b; return b end
    end
  end
  function inst.lines()
    local b = inst.buf()
    return b and vim.api.nvim_buf_get_lines(b, 0, -1, false) or {}
  end
  function inst.wait_lines(want, ms)
    return wait(function() return vim.deep_equal(inst.lines(), want) end, ms)
  end
  function inst.wait_any(pred, ms)
    return wait(function() return pred(inst.lines()) end, ms)
  end
  return inst
end
local function open_script(path, lines)
  write(path, table.concat(lines, "\n") .. "\n")
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  return vim.api.nvim_get_current_buf()
end
local function windows_showing(buf)
  local n = 0
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(w) == buf then n = n + 1 end
  end
  return n
end

local S_LINES = {
  "print(6 * 7)", "a = 10", "b = 32", "a + b",
  "# %%",
  "import sys", 'print("cell", a * 2)',
  "# %%",
  "print(nb_var)",
}
local SPY = PROJ .. "/s.py"
local SBUF   -- the buffer of s.py
local LINES0, TICK0   -- what s.py holds before any send

-- RP-01 as a check of its own: the buffer keeps its lines, its changedtick
-- and has no extmark in any namespace. Returns ok, detail.
local function untouched(buf, lines0, tick0)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if not vim.deep_equal(lines, lines0) then return false, "lines changed: " .. vim.inspect(lines) end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  if tick ~= tick0 then return false, "changedtick " .. tick0 .. " -> " .. tick end
  local marks = vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, {})
  if #marks > 0 then return false, "extmarks: " .. vim.inspect(marks) end
  if vim.bo[buf].modified then return false, "buffer is modified" end
  return true
end

-- ── R1 ──────────────────────────────────────────────────────────────────
section("R1 the doc, the block and the README", function()
  chk("R1 docs/scripts.md exists", DOC ~= nil)
  if not DOC then return end
  chk("R1 the doc has the marker line " .. MARKER .. " once, directly above one lua block", BLOCK ~= nil, BLOCK_ERR)
  local n_markers = select(2, DOC:gsub(vim.pesc(MARKER), ""))
  chk("R1 the marker is in the doc once", n_markers == 1, n_markers)
  local n_fences = select(2, DOC:gsub("\n```lua\n", ""))
  chk("R1 the doc holds one lua block", n_fences == 1, n_fences)
  if not BLOCK then return end
  chk("R1 the block has at most 30 lines (it has " .. #BLOCK .. ")", #BLOCK <= 30 and #BLOCK >= 10, #BLOCK)
  local req = {}
  for name in BLOCK_SRC:gmatch("require%s*%(?%s*[\"']([^\"']+)[\"']") do req[#req + 1] = name end
  chk("R1 it requires only jupynvim.api", #req >= 1 and #vim.tbl_filter(function(r) return r ~= "jupynvim.api" end, req) == 0, vim.inspect(req))
  chk("R1 it reaches nothing private (no ._name)", not BLOCK_SRC:find("%._%a"))
  local public = require("jupynvim.api")
  local used, bad = {}, {}
  for path in BLOCK_SRC:gsub("vim%.api%.", "vim.nvim_"):gmatch("%f[%w_]api%.([%a_][%w_%.]*)") do
    used[#used + 1] = path
    local v = public
    for part in path:gmatch("[^%.]+") do v = type(v) == "table" and v[part] or nil end
    if v == nil then bad[#bad + 1] = path end
  end
  chk("R1 every api.<name> the block uses is exported", #used >= 2 and #bad == 0, vim.inspect({ used = used, missing = bad }))
  local api_doc = read(REPO .. "/docs/api.md") or ""
  -- The handle is what api.kernel.start gives its callback, the second
  -- parameter of function(err, kernel); a method called on anything else (a
  -- string's sub or match) is not the API's.
  local function handle_methods(src)
    local handles, methods, undocumented = {}, {}, {}
    for h in src:gmatch("function%s*%(%s*[%a_][%w_]*%s*,%s*([%a_][%w_]*)%s*%)") do handles[h] = true end
    for recv, m in src:gmatch("([%a_][%w_]*):([%a_][%w_]*)%(") do
      if handles[recv] then
        methods[#methods + 1] = m
        if not api_doc:find("### `kernel:" .. m .. "(", 1, true) then undocumented[#undocumented + 1] = m end
      end
    end
    return methods, undocumented
  end
  local methods, undocumented = handle_methods(BLOCK_SRC)
  chk("R1 every handle method the block calls is documented in docs/api.md", #methods >= 1 and #undocumented == 0,
    vim.inspect({ methods = methods, undocumented = undocumented }))
  local _, planted = handle_methods((BLOCK_SRC:gsub("kernel:execute%(", "kernel:nosuch(")))
  chk("R1 self-test: the check flags a handle method docs/api.md does not have", vim.deep_equal(planted, { "nosuch" }), vim.inspect(planted))
  chk("R1 it compiles", load(BLOCK_SRC, "=recipe") ~= nil)

  local function no_dash(name, text)
    chk("R1 " .. name .. " has no em or en dash", not text:find("\226\128\148") and not text:find("\226\128\147"))
  end
  for _, rel in ipairs({ "docs/scripts.md", "docs/api.md", "docs/PROTOCOL.md", "README.md" }) do
    local text = read(REPO .. "/" .. rel)
    if text then
      no_dash(rel, text)
    else
      chk("R1 " .. rel .. " exists", false)
    end
  end

  -- what the doc says, after the block
  local after = DOC:match("\n```\n(.*)$") or ""
  chk("R1 the doc explains the three keys", after:find("<leader>sl", 1, true) and after:find("<leader>ss", 1, true)
    and after:find("<leader>sc", 1, true) and after:find("# %%", 1, true) ~= nil)
  chk("R1 the doc says how to target one notebook and a kernel of its own",
    after:find("notebook =", 1, true) ~= nil and after:find("new = true", 1, true) ~= nil)
  chk("R1 the doc says Julia works by filetype", after:find("Julia", 1, true) ~= nil and after:find("filetype", 1, true) ~= nil)
  chk("R1 the doc says what a remote buffer does", after:find("jupynvim://", 1, true) ~= nil)
  chk("R1 the doc says why scripts stay out of the core", DOC:find("VS Code", 1, true) ~= nil
    and (DOC:find("never", 1, true) ~= nil) and DOC:find("Interactive Window", 1, true) ~= nil)
  chk("R1 the doc links the API and protocol docs and they exist",
    DOC:find("(api.md)", 1, true) ~= nil and DOC:find("(PROTOCOL.md)", 1, true) ~= nil
      and vim.uv.fs_stat(REPO .. "/docs/api.md") ~= nil and vim.uv.fs_stat(REPO .. "/docs/PROTOCOL.md") ~= nil)

  local readme = read(REPO .. "/README.md") or ""
  local at = readme:find("\n## Scripts and the kernel API\n", 1, true)
  local cfg = readme:find("\n## Configuration\n", 1, true)
  chk("R1 README has '## Scripts and the kernel API' right before '## Configuration'",
    at ~= nil and cfg ~= nil and at < cfg and not readme:sub(at + 4, cfg):find("\n## ", 1, true), vim.inspect({ at, cfg }))
  local section_text = (at and cfg) and readme:sub(at, cfg) or ""
  chk("R1 the README section links docs/api.md, docs/scripts.md and docs/PROTOCOL.md",
    section_text:find("(docs/api.md)", 1, true) ~= nil and section_text:find("(docs/scripts.md)", 1, true) ~= nil
      and section_text:find("(docs/PROTOCOL.md)", 1, true) ~= nil)
  chk("R1 the README section says notebook-first and no REPL or output in scripts",
    section_text:lower():find("notebook", 1, true) ~= nil and section_text:find("REPL", 1, true) ~= nil)
end)

-- ── R2 ──────────────────────────────────────────────────────────────────
local RECIPE_LHS = {}   -- the lhs of the three maps, from R2 (the v listing repeats an x map)
section("R2 running the block adds exactly its three keymaps", function()
  if not BLOCK then chk("R2 the block is there", false, BLOCK_ERR); return end
  vim.cmd("enew")
  local before = keymaps(true)
  local f = assert(load(BLOCK_SRC, "=recipe"))
  f()
  local after = keymaps(true)
  local added = {}
  for k in pairs(after) do if not before[k] then added[#added + 1] = k end end
  table.sort(added)
  local want = { "n  sc", "n  sl", "x  ss" }
  chk("R2 the maps added are n <leader>sl, x <leader>ss and n <leader>sc, and nothing else", vim.deep_equal(added, want),
    vim.inspect(added))
  for _, k in ipairs(added) do RECIPE_LHS[k:match("^%S+ (.*)$")] = true end
  local removed = 0
  for k in pairs(before) do if not after[k] then removed = removed + 1 end end
  chk("R2 and no map was taken away", removed == 0, removed)
  chk("R2 the block opened no window and made no buffer by itself", #vim.api.nvim_list_wins() == 1)
end)

-- ── R3 ──────────────────────────────────────────────────────────────────
local R
section("R3 send-line, send-selection and send-cell on a real python3 kernel", function()
  if not BLOCK then chk("R3 the block is there", false, BLOCK_ERR); return end
  reset_windows()
  SBUF = open_script(SPY, S_LINES)
  chk("R3 s.py has the filetype python", vim.bo[SBUF].filetype == "python", vim.bo[SBUF].filetype)
  LINES0 = vim.api.nvim_buf_get_lines(SBUF, 0, -1, false)
  TICK0 = vim.api.nvim_buf_get_changedtick(SBUF)
  R = instance()
  local nwin0, nbuf0 = #vim.api.nvim_list_wins(), #vim.api.nvim_list_bufs()
  local top = vim.api.nvim_get_current_win()

  vim.cmd("normal! 1G")
  R.press("<Space>sl")
  chk("R3 send-line on line 1 prints 42", R.wait_lines({ "42", "" }, 90000), vim.inspect(R.lines()))
  local function sent_is(label, want)
    chk("R3 " .. label .. ": the code sent is exactly " .. vim.inspect(want), vim.deep_equal(R.sent(), { want }), vim.inspect(R.sent()))
  end
  sent_is("send-line", "print(6 * 7)")
  local sb = R.buf()
  chk("R3 the output is a scratch buffer: nofile, unlisted", sb ~= nil and vim.bo[sb].buftype == "nofile" and not vim.bo[sb].buflisted)
  chk("R3 it opened in one new window, below the script's", #vim.api.nvim_list_wins() == nwin0 + 1 and sb ~= nil and windows_showing(sb) == 1
    and vim.api.nvim_win_get_position(vim.fn.bufwinid(sb))[1] > vim.api.nvim_win_get_position(top)[1]
    and vim.api.nvim_win_get_height(vim.fn.bufwinid(sb)) == 10,
    vim.inspect({ #vim.api.nvim_list_wins(), nwin0 }))
  chk("R3 the script's window is still the current one", vim.api.nvim_get_current_win() == top)
  chk("R3 one buffer was made", #vim.api.nvim_list_bufs() == nbuf0 + 1, #vim.api.nvim_list_bufs())

  R.press("2GV2j<Space>ss")
  chk("R3 send-selection over lines 2 to 4 (V) prints 42", R.wait_lines({ "42", "42", "" }, 30000), vim.inspect(R.lines()))
  sent_is("send-selection (V)", "a = 10\nb = 32\na + b")
  chk("R3 the selection is left: normal mode again", vim.fn.mode() == "n", vim.fn.mode())

  R.press("7G<Space>sc")
  chk("R3 send-cell on line 7 prints cell 20", R.wait_lines({ "42", "42", "cell 20", "" }, 30000), vim.inspect(R.lines()))
  sent_is("send-cell on line 7", 'import sys\nprint("cell", a * 2)')
  chk("R3 still one window of the scratch buffer, one buffer made", windows_showing(sb) == 1 and #vim.api.nvim_list_bufs() == nbuf0 + 1)

  -- a characterwise selection: the middle of a line only
  R.press("1G0f6v4l<Space>ss")
  chk("R3 send-selection (v) of '6 * 7' inside a line prints 42", R.wait_lines({ "42", "42", "cell 20", "42", "" }, 30000),
    vim.inspect(R.lines()))
  sent_is("send-selection (v)", "6 * 7")
  -- a blockwise selection: the first column of lines 2 to 4 is a, b and a
  R.press("2G1|<C-v>2j<Space>ss")
  chk("R3 send-selection (blockwise) of the first column of lines 2 to 4 prints 10",
    R.wait_lines({ "42", "42", "cell 20", "42", "10", "" }, 30000), vim.inspect(R.lines()))
  sent_is("send-selection (blockwise)", "a\nb\na")
  chk("R3 normal mode again after both", vim.fn.mode() == "n", vim.fn.mode())
  local n = #R.lines()

  -- send-cell from the other places of a file with cells
  R.press("1G<Space>sc")
  chk("R3 send-cell in the first cell (no marker above) sends lines 1 to 4: 42 and 42",
    R.wait_any(function(l) return #l == n + 2 end, 30000) and vim.deep_equal(vim.list_slice(R.lines(), n), { "42", "42", "" }),
    vim.inspect(R.lines()))
  sent_is("send-cell in the first cell", "print(6 * 7)\na = 10\nb = 32\na + b")
  n = #R.lines()
  R.press("5G<Space>sc")
  chk("R3 send-cell on a marker line sends the cell below it: cell 20",
    R.wait_any(function(l) return #l == n + 1 end, 30000) and R.lines()[n] == "cell 20", vim.inspect(R.lines()))
  sent_is("send-cell on a marker line", 'import sys\nprint("cell", a * 2)')
  n = #R.lines()
  R.press("6G<Space>sc")
  chk("R3 send-cell on the first line after a marker: cell 20",
    R.wait_any(function(l) return #l == n + 1 end, 30000) and R.lines()[n] == "cell 20", vim.inspect(R.lines()))
  sent_is("send-cell on the first line after a marker", 'import sys\nprint("cell", a * 2)')
  n = #R.lines()
  R.press("8G3|<Space>sc")
  chk("R3 send-cell on the second marker line (cursor not at its start) sends the last cell: an error, nb_var is not defined",
    R.wait_any(function(l) return #l > n end, 30000), vim.inspect(R.lines()))
  local tail = table.concat(vim.list_slice(R.lines(), n), "\n")
  chk("R3 the error shows as text with its name", tail:find("NameError", 1, true) ~= nil, tail)
  sent_is("send-cell on the last marker line", "print(nb_var)")
  n = #R.lines()
  R.press("9G<Space>sc")
  chk("R3 send-cell in the last cell (no marker below) sends from the marker to the end of the buffer",
    R.wait_any(function(l) return #l > n end, 30000) and table.concat(vim.list_slice(R.lines(), n), "\n"):find("NameError", 1, true) ~= nil,
    vim.inspect(R.lines()))
  sent_is("send-cell in the last cell", "print(nb_var)")

  -- a file with no marker: the whole buffer
  local nomark = open_script(PROJ .. "/nomark.py", { 'print("whole")', 'print("buffer")' })
  n = #R.lines()
  R.press("2G<Space>sc")
  chk("R3 send-cell in a file with no marker sends the whole buffer",
    R.wait_any(function(l) return #l == n + 2 end, 30000) and vim.deep_equal(vim.list_slice(R.lines(), n), { "whole", "buffer", "" }),
    vim.inspect(R.lines()))
  sent_is("send-cell with no marker", 'print("whole")\nprint("buffer")')
  SBUF = vim.fn.bufnr(SPY)
  vim.api.nvim_set_current_buf(SBUF)
  vim.api.nvim_buf_delete(nomark, { force = true })

  -- the window of the output was closed: the next send brings it back, same buffer
  vim.api.nvim_win_close(vim.fn.bufwinid(sb), true)
  chk("R3 the output window is closed", windows_showing(sb) == 0)
  n = #R.lines()
  R.press("1G<Space>sl")
  chk("R3 a send after the window was closed prints into the same buffer",
    R.wait_any(function(l) return #l == n + 1 end, 30000) and R.lines()[n] == "42" and R.buf() == sb, vim.inspect(R.lines()))
  chk("R3 and the window is back, once", windows_showing(sb) == 1, windows_showing(sb))
  chk("R3 and the script's window is still the current one", vim.api.nvim_get_current_buf() == SBUF)

  -- a start that fails shows as text starting with 'error:'
  vim.cmd("enew")
  vim.bo.filetype = "nolang"
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "x" })
  n = #R.lines()
  R.press("1G<Space>sl")
  chk("R3 a filetype with no kernel shows 'error: no kernelspec found for ...' in the output",
    R.wait_any(function(l) return #l > n end, 30000) and (R.lines()[n] or ""):find("^error: no kernelspec found for 'nolang'") ~= nil,
    vim.inspect(R.lines()))
  vim.api.nvim_set_current_buf(SBUF)
  vim.cmd("bwipeout! #")

  -- What the code printed, as a terminal shows it, in a recipe of its own (a
  -- fresh scratch buffer): a line printed in two parts with a pause between is
  -- one line; a blank line printed between two steps stays; a progress bar that
  -- rewrites its line across outputs keeps one line, whether each refresh
  -- starts with its carriage return (tqdm) or ends with it (end="\r"); a
  -- result goes on a line of its own; a run that leaves a line open ends it;
  -- stdout and stderr never share a line, as in a notebook (a print that
  -- comes between two refreshes of a bar on stderr is a line of its own).
  reset_windows()
  local pbuf = open_script(PROJ .. "/p.py", {
    "import time, sys",
    'print("Loading...", end="", flush=True); time.sleep(0.5); print(" done")',
    'print("section A"); print(); sys.stdout.flush(); time.sleep(0.5); print("section B")',
    'for i in range(4): sys.stderr.write("\\r%d/4" % (i + 1)); sys.stderr.flush(); time.sleep(0.3)',
    'print("partial", end="", flush=True); 6 * 7',
    'print("open", end="")',
    'print("next")',
    'sys.stderr.write("\\r1/2"); sys.stderr.flush(); time.sleep(0.3); print("note", flush=True); time.sleep(0.3); sys.stderr.write("\\r2/2\\n"); sys.stderr.flush()',
    "# %%",
    "for i in range(3):",
    '    print(i + 1, end="\\r", flush=True)',
    "    time.sleep(0.3)",
    'print("ready")',
  })
  local P = instance()
  P.press("1G<Space>sl")
  chk("R3 a send with no output opens the scratch buffer, empty", P.wait_lines({ "" }, 30000) and windows_showing(P.buf()) == 1,
    vim.inspect(P.lines()))
  for ln = 2, 8 do P.press(ln .. "G<Space>sl") end
  P.press("11G<Space>sc")
  local printed = { "Loading... done", "section A", "", "section B", "4/4", "partial", "42", "open", "next", "1/2", "note", "2/2", "ready", "" }
  chk("R3 the scratch buffer holds what the code printed: parts joined, the blank line kept, each bar on one line in its last state, stdout and stderr apart",
    P.wait_lines(printed, 60000), vim.inspect(P.lines()))
  -- the buffer unloaded with :bdelete (its window goes with it): the next
  -- output starts it afresh, with no empty line above
  local pb = P.buf()
  vim.cmd("bdelete! " .. pb)
  chk("R3 :bdelete unloaded the scratch buffer and closed its window", not vim.api.nvim_buf_is_loaded(pb) and windows_showing(pb) == 0)
  vim.api.nvim_set_current_buf(pbuf)
  P.press("7G<Space>sl")
  chk("R3 after :bdelete the next send prints into the buffer from its first line", P.wait_lines({ "next", "" }, 30000) and P.buf() == pb,
    vim.inspect(P.lines()))
  chk("R3 and its window is back, once", windows_showing(pb) == 1, windows_showing(pb))
  vim.api.nvim_set_current_buf(SBUF)
  vim.api.nvim_buf_delete(pbuf, { force = true })
end)

-- ── R4 ──────────────────────────────────────────────────────────────────
section("R4 RP-01: the script buffer is never touched", function()
  if not SBUF then chk("R4 s.py is there", false); return end
  local ok, detail = untouched(SBUF, LINES0, TICK0)
  chk("R4 s.py keeps its lines and changedtick and has no extmark, after every send of R3", ok, detail)
  -- the check must see a change
  local ns = vim.api.nvim_create_namespace("recipe_spec_planted")
  local id = vim.api.nvim_buf_set_extmark(SBUF, ns, 0, 0, { virt_text = { { "planted", "Comment" } } })
  local ok_mark = untouched(SBUF, LINES0, TICK0)
  chk("R4 self-test: the check flags a planted extmark", ok_mark == false)
  vim.api.nvim_buf_del_extmark(SBUF, ns, id)
  vim.api.nvim_buf_set_lines(SBUF, 0, 1, false, { "print(6 * 7)" })
  local ok_tick = untouched(SBUF, LINES0, TICK0)
  chk("R4 self-test: the check flags a change of the changedtick with the same lines", ok_tick == false)
  vim.bo[SBUF].modified = false
  local ok_lines = untouched(SBUF, { "x" }, vim.api.nvim_buf_get_changedtick(SBUF))
  chk("R4 self-test: the check flags other lines", ok_lines == false)
  -- the planted edit counted as changes: the buffer is read again so R7 sees it as it was
  vim.cmd("edit! " .. vim.fn.fnameescape(SPY))
  LINES0 = vim.api.nvim_buf_get_lines(SBUF, 0, -1, false)
  TICK0 = vim.api.nvim_buf_get_changedtick(SBUF)
end)

-- ── R5 ──────────────────────────────────────────────────────────────────
section("R5 RP-01: the API draws nothing", function()
  local banned = { "nvim_buf_set_extmark", "nvim_buf_set_lines", "nvim_buf_set_text", "nvim_buf_add_highlight",
    "nvim_open_win", "nvim_create_buf", "virt_lines", "virt_text" }
  -- the code lines of a module (a whole-line comment is not code)
  local function hits_in(text)
    local found = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do
      if not line:match("^%s*%-%-") then
        for _, b in ipairs(banned) do
          if line:find(b, 1, true) then found[#found + 1] = b end
        end
      end
    end
    return found
  end
  local files = vim.fn.glob(REPO .. "/lua/jupynvim/api/*.lua", false, true)
  chk("R5 lua/jupynvim/api has its modules (init.lua and kernel.lua)", #files >= 2, vim.inspect(files))
  for _, f in ipairs(files) do
    local found = hits_in(read(f) or "")
    chk("R5 " .. vim.fn.fnamemodify(f, ":t") .. " holds no drawing call", #found == 0, vim.inspect(found))
  end
  for _, b in ipairs(banned) do
    chk("R5 self-test: the check flags a planted " .. b, #hits_in("local x = 1\nvim.api." .. b .. "(0, 0)\n") == 1)
  end
  chk("R5 self-test: a comment that names one is not code", #hits_in("-- no virt_text here\nlocal x = 1\n") == 0)
end)

-- ── R6 ──────────────────────────────────────────────────────────────────
section("R6 a .jl buffer reaches a kernel of language julia", function()
  if not BLOCK then chk("R6 the block is there", false, BLOCK_ERR); return end
  -- The kernelspec is named julia, the name the backend tries first for the
  -- language: a machine that has a julia-<version> kernelspec of its own
  -- (this editor's backend lists the user's on macOS) must not be picked.
  local dir = vim.env.JUPYTER_PATH .. "/kernels/julia"
  vim.fn.mkdir(dir, "p")
  if JULIA_SPEC then
    local kj = read(JULIA_SPEC .. "/kernel.json")
    chk("R6 JNV_RECIPE_JULIA holds a kernel.json", kj ~= nil, JULIA_SPEC)
    if not kj then return end
    write(dir .. "/kernel.json", kj)
  else
    local fake = REPO .. "/tests/fixtures/kernels/fakelang.py"
    write(dir .. "/kernel.json", vim.json.encode({
      argv = { KPY, fake, "-f", "{connection_file}", "--lang", "julia" },
      display_name = "API Julia", language = "julia",
      metadata = { jupynvim = { ports = "reserved" } },
    }))
  end
  reset_windows()
  local line = JULIA_SPEC and "println(1 + 1)" or 'println("from julia")'
  local jbuf = open_script(PROJ .. "/s.jl", { line })
  chk("R6 s.jl has the filetype julia", vim.bo[jbuf].filetype == "julia", vim.bo[jbuf].filetype)
  local lines0 = vim.api.nvim_buf_get_lines(jbuf, 0, -1, false)
  local tick0 = vim.api.nvim_buf_get_changedtick(jbuf)
  local Rj = instance()
  vim.cmd("normal! 1G")
  Rj.press("<Space>sl")
  local want = JULIA_SPEC and "2" or line
  local got = Rj.wait_any(function(l) return vim.tbl_contains(l, want) end, JULIA_SPEC and 180000 or 60000)
  chk("R6 send-line from s.jl prints " .. vim.inspect(want) .. (JULIA_SPEC and " (the real kernel)" or " (the echo of the fake kernel)"),
    got, vim.inspect(Rj.lines()))
  if not JULIA_SPEC then
    chk("R6 the fake kernel printed the line as it was sent, and nothing else", Rj.wait_lines({ line, "" }, 30000), vim.inspect(Rj.lines()))
  end
  local api = require("jupynvim.api")
  local found = { n = 0 }
  api.kernel.find({ language = "julia" }, function(err, k) found.n = found.n + 1; found.err, found.k = err, k end)
  wait(function() return found.n > 0 end, 10000)
  chk("R6 find({language = 'julia'}) gives the kernel the send started, language julia",
    found.k ~= nil and found.k.language == "julia" and found.k.backend == "local", vim.inspect({ found.err, found.k and found.k.language }))
  if not JULIA_SPEC then
    chk("R6 it is the fake one (display name API Julia)", found.k ~= nil and found.k.display_name == "API Julia", found.k and found.k.display_name)
  else
    local given = vim.json.decode(read(JULIA_SPEC .. "/kernel.json") or "{}")
    chk("R6 it is the kernel of JNV_RECIPE_JULIA (its display name, " .. tostring(given.display_name) .. ")",
      found.k ~= nil and given.display_name ~= nil and found.k.display_name == given.display_name, found.k and found.k.display_name)
  end
  -- selection and cell too
  vim.api.nvim_buf_set_lines(jbuf, 0, -1, false, { line, "# %%", line })
  vim.bo[jbuf].modified = false
  lines0 = vim.api.nvim_buf_get_lines(jbuf, 0, -1, false)
  tick0 = vim.api.nvim_buf_get_changedtick(jbuf)
  local n = #Rj.lines()
  vim.cmd("normal! 3G")
  Rj.press("<Space>sc")
  chk("R6 send-cell on a .jl file sends the cell: one more answer",
    Rj.wait_any(function(l) return #l > n and vim.tbl_contains(vim.list_slice(l, n), want) end, 60000), vim.inspect(Rj.lines()))
  n = #Rj.lines()
  Rj.press("1GVj<Space>ss")
  chk("R6 send-selection on a .jl file sends the selection (and its run ends the line)",
    Rj.wait_any(function(l) return #l > n and l[#l] == "" end, 60000), vim.inspect(Rj.lines()))
  local ok, detail = untouched(jbuf, lines0, tick0)
  chk("R6 RP-01 on s.jl: it keeps its lines and changedtick and has no extmark", ok, detail)
  vim.api.nvim_buf_delete(jbuf, { force = true })
  vim.api.nvim_set_current_buf(SBUF)
end)

-- ── R6b ─────────────────────────────────────────────────────────────────
section("R6b an .R buffer reaches a kernel of language R", function()
  if not BLOCK then chk("R6b the block is there", false, BLOCK_ERR); return end
  -- named ir, the name the backend tries first for the language
  local dir = vim.env.JUPYTER_PATH .. "/kernels/ir"
  vim.fn.mkdir(dir, "p")
  write(dir .. "/kernel.json", vim.json.encode({
    argv = { KPY, REPO .. "/tests/fixtures/kernels/fakelang.py", "-f", "{connection_file}", "--lang", "R" },
    display_name = "API R", language = "R",
    metadata = { jupynvim = { ports = "reserved" } },
  }))
  reset_windows()
  local rbuf = open_script(PROJ .. "/s.R", { 'print("from R")' })
  chk("R6b s.R has the filetype r", vim.bo[rbuf].filetype == "r", vim.bo[rbuf].filetype)
  local lines0 = vim.api.nvim_buf_get_lines(rbuf, 0, -1, false)
  local tick0 = vim.api.nvim_buf_get_changedtick(rbuf)
  local Rr = instance()
  vim.cmd("normal! 1G")
  Rr.press("<Space>sl")
  chk("R6b send-line from s.R reaches the R kernel (the fake echoes the line)", Rr.wait_lines({ 'print("from R")', "" }, 60000), vim.inspect(Rr.lines()))
  local k = require("jupynvim.api").kernel.list()
  local got
  for _, h in ipairs(k) do if h.display_name == "API R" then got = h end end
  chk("R6b the kernel is the R one: language R", got ~= nil and got.language:lower() == "r", got and got.language)
  local ok, detail = untouched(rbuf, lines0, tick0)
  chk("R6b RP-01 on s.R: lines, changedtick, no extmark", ok, detail)
  vim.api.nvim_set_current_buf(SBUF)
  vim.api.nvim_buf_delete(rbuf, { force = true })
end)

-- ── R6c ─────────────────────────────────────────────────────────────────
section("R6c a buffer of a remote runs its kernel there", function()
  if not BLOCK then chk("R6c the block is there", false, BLOCK_ERR); return end
  reset_windows()
  local rb = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_buf_set_name(rb, "jupynvim://stub" .. RHOME .. "/proj/r.py")
  vim.bo[rb].filetype = "python"
  vim.api.nvim_buf_set_lines(rb, 0, -1, false, { "import os", "print(os.environ.get('JNV_SIDE'))", "print(os.getcwd())" })
  vim.bo[rb].modified = false
  vim.api.nvim_set_current_buf(rb)
  local Rm = instance()
  vim.cmd("normal! 1G")
  Rm.press("VG<Space>ss")
  chk("R6c send-selection of the whole remote buffer prints the remote side and the directory of the file",
    Rm.wait_any(function(l) return #l >= 3 end, 90000), vim.inspect(Rm.lines()))
  local l = Rm.lines()
  chk("R6c the kernel runs on the remote (JNV_SIDE is remote)", l[1] == "remote", vim.inspect(l))
  chk("R6c in the directory of the file", l[2] ~= nil and (vim.uv.fs_realpath(l[2]) or l[2]) == (vim.uv.fs_realpath(RHOME .. "/proj") or RHOME .. "/proj"),
    vim.inspect(l))
  local api = require("jupynvim.api")
  local on_remote = 0
  for _, h in ipairs(api.kernel.list()) do if h.backend == "stub" then on_remote = on_remote + 1 end end
  chk("R6c the handle's backend is the remote's alias", on_remote == 1, on_remote)
  vim.api.nvim_set_current_buf(SBUF)
  vim.api.nvim_buf_delete(rb, { force = true })
end)

-- ── R7 ──────────────────────────────────────────────────────────────────
local NBBUF
local function wait_run(buf, idx)
  local nb = NB.get(buf)
  local c = nb.cells[idx]
  c.execution_count = nil
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { CM.ranges(buf)[idx].start + 1, 0 })
  J.run_cell(buf, { advance = false })
  return wait(function()
    local st = nb.cell_state[c.id]
    return type(c.execution_count) == "number" and (st == nil or (st.exec_state ~= "busy" and st.exec_state ~= "queued"))
  end, 60000)
end
local function fingerprint(buf)
  local nb = NB.get(buf)
  return vim.json.encode({
    lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false),
    cells = vim.tbl_map(function(c) return { c.id, c.source, c.execution_count, c.outputs } end, nb.cells),
    modified = vim.bo[buf].modified,
  })
end
-- the notebook as it is once its own rendering has stopped changing it (the
-- rows of a cell's output come into the buffer a moment after the run)
local function settled(buf)
  local prev = fingerprint(buf)
  for _ = 1, 40 do
    vim.wait(300)
    local now = fingerprint(buf)
    if now == prev then return now end
    prev = now
  end
  return prev
end
section("R7 a notebook of the current tab gets the send", function()
  if not BLOCK then chk("R7 the block is there", false, BLOCK_ERR); return end
  local function code(id, src)
    return { cell_type = "code", id = id, metadata = vim.empty_dict(), source = src, execution_count = vim.NIL, outputs = {} }
  end
  local path = tmp .. "/nb/nb.ipynb"
  write(path, vim.json.encode({
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { name = "python3", display_name = "Python 3", language = "python" } },
    cells = { code("c1", 'nb_var = "from-notebook"'), code("c2", 'print("cell two")') },
  }))
  reset_windows()
  vim.cmd("tabnew")
  NBBUF = J.open(path)
  chk("R7 the notebook opens in the new tab", NBBUF ~= nil)
  if not NBBUF then return end
  vim.api.nvim_set_current_buf(NBBUF)
  wait(function() local nb = NB.get(NBBUF); return nb ~= nil and nb.kernel_started == true end, 60000)
  chk("R7 its kernel is up", NB.get(NBBUF).kernel_started == true)
  chk("R7 cell 1 runs", wait_run(NBBUF, 1))
  chk("R7 cell 2 runs", wait_run(NBBUF, 2))
  local before = settled(NBBUF)
  chk("R7 cell 2 holds its output", before:find("cell two", 1, true) ~= nil)
  -- the script beside the notebook, in the same tab
  vim.cmd("vsplit " .. vim.fn.fnameescape(SPY))
  local sbuf = vim.api.nvim_get_current_buf()
  chk("R7 the script is the buffer of s.py", sbuf == SBUF, sbuf)
  local lines0 = vim.api.nvim_buf_get_lines(sbuf, 0, -1, false)
  local tick0 = vim.api.nvim_buf_get_changedtick(sbuf)
  local Rn = instance()
  local m = #calls
  vim.cmd("normal! 9G")
  Rn.press("<Space>sl")
  chk("R7 send-line on line 9 (print(nb_var)) prints from-notebook: the notebook's own kernel", Rn.wait_lines({ "from-notebook", "" }, 30000),
    vim.inspect(Rn.lines()))
  chk("R7 the notebook's cells keep their outputs, counts and sources, and it is not modified", fingerprint(NBBUF) == before)
  chk("R7 the send reached the kernel by execute_code only: no cell was run or edited",
    #sent_since(m, { execute = true, execute_silent = true, update_cell_source = true, insert_cell = true, replace_cells = true }) == 0,
    vim.inspect(sent_since(m, { execute = true, execute_silent = true, update_cell_source = true, insert_cell = true, replace_cells = true })))
  chk("R7 and it was one execute_code", #sent_since(m, { execute_code = true }) == 1, #sent_since(m, { execute_code = true }))
  local ok, detail = untouched(sbuf, lines0, tick0)
  chk("R7 RP-01 on s.py again: lines, changedtick, no extmark", ok, detail)
  -- a selection and a cell, too
  vim.cmd("normal! 1G")
  Rn.press("V<Space>ss")
  chk("R7 send-selection of line 1 goes to the notebook's kernel as well (print(6 * 7))",
    Rn.wait_lines({ "from-notebook", "42", "" }, 30000), vim.inspect(Rn.lines()))
  chk("R7 the notebook is still the same afterwards", fingerprint(NBBUF) == before, before .. "\n  AFTER " .. fingerprint(NBBUF))

  -- the doc's way to aim the recipe at one notebook: its options in place of
  -- the filetype's, run from a tab that shows no notebook
  local opts = "{ language = vim.bo.filetype }"
  local _, n_opts = BLOCK_SRC:gsub(vim.pesc(opts), "")
  chk("R7 the block names its options once, as the doc says: " .. opts, n_opts == 1, n_opts)
  vim.cmd("tabnew " .. vim.fn.fnameescape(SPY))
  local shown = 0
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do if NB.get(vim.api.nvim_win_get_buf(w)) then shown = shown + 1 end end
  chk("R7 the new tab shows no notebook", shown == 0, shown)
  local one = BLOCK_SRC:gsub(vim.pesc(opts), function() return "{ notebook = " .. vim.inspect(path) .. " }" end)
  local Ro = instance(one)
  vim.cmd("normal! 9G")
  Ro.press("<Space>sl")
  chk("R7 { notebook = <path> } sends to that notebook's kernel: from-notebook", Ro.wait_lines({ "from-notebook", "" }, 30000), vim.inspect(Ro.lines()))
  local missing = tmp .. "/nb/none.ipynb"
  local none = BLOCK_SRC:gsub(vim.pesc(opts), function() return "{ notebook = " .. vim.inspect(missing) .. " }" end)
  local Rx = instance(none)
  Rx.press("<Space>sl")
  chk("R7 a notebook that is not open shows 'error: no open notebook: <path>'",
    Rx.wait_lines({ "error: no open notebook: " .. missing, "" }, 30000), vim.inspect(Rx.lines()))
  chk("R7 the notebook is still the same after both", fingerprint(NBBUF) == before)
  vim.cmd("tabclose")
end)

-- ── R8 ──────────────────────────────────────────────────────────────────
-- CM-10: a selection inside a notebook cell is never sent. The check runs every
-- x, v and s map of the notebook's buffer, and every such map the plugin added
-- to the editor (the recipe's own are the user's, left out), over a selection
-- of the first line of a code cell, and lists the requests that would run code.
local RUNS = { execute = true, execute_code = true, execute_silent = true }
-- press one map by its lhs over a selection of the first line of cell 1; the
-- requests that would run code since, and how long to give them to arrive
local function try_map(buf, mode, km, settle)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { CM.ranges(buf)[1].start + 1, 0 })
  local m = #calls
  pcall(vim.api.nvim_feedkeys, vim.keycode((mode == "s" and "gH" or "V") .. km.lhs), "x", false)
  if settle then
    wait(function() return #sent_since(m, RUNS) > 0 end, settle)
  else
    vim.wait(250)
  end
  pcall(vim.api.nvim_feedkeys, vim.keycode("<Esc><Esc>"), "nx", false)
  return sent_since(m, RUNS)
end
-- every x, v and s map of the buffer and every one the plugin added globally
-- (the recipe's, which are the user's own, left out): the ones that sent code
local function visual_sends(buf, skip)
  local sent, ran = {}, {}
  local m0 = #calls
  for _, mode in ipairs({ "x", "v", "s" }) do
    local list = {}
    for _, km in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do list[#list + 1] = { "buffer", km } end
    for _, km in ipairs(vim.api.nvim_get_keymap(mode)) do
      if not MAPS_BEFORE_SETUP[mode .. " " .. km.lhsraw] and not skip[km.lhsraw] then list[#list + 1] = { "global", km } end
    end
    for _, e in ipairs(list) do
      local label = e[1] .. " " .. mode .. " " .. e[2].lhs
      ran[#ran + 1] = label
      local hits = try_map(buf, mode, e[2])
      if #hits > 0 then sent[#sent + 1] = label .. " sent " .. table.concat(hits, ",") end
    end
  end
  -- what a slow answer sent late
  vim.wait(1000)
  local late = sent_since(m0, RUNS)
  if #late > 0 and #sent == 0 then sent[#sent + 1] = "some map sent " .. table.concat(late, ",") end
  return sent, ran
end
local function run_defaults_in_visual(defaults)
  local bad = {}
  for name, d in pairs(defaults) do
    if name:find("^run") then
      for _, m in ipairs(type(d.mode) == "table" and d.mode or { d.mode }) do
        if m == "x" or m == "v" or m == "s" then bad[#bad + 1] = name .. " " .. m end
      end
    end
  end
  table.sort(bad)
  return bad
end
section("R8 CM-10: no selection inside a notebook cell is sent", function()
  if not NBBUF or not vim.api.nvim_buf_is_valid(NBBUF) then chk("R8 the notebook of R7 is there", false); return end
  local KM = require("jupynvim.notebook.keymaps")
  local defaults = KM.defaults
  chk("R8 keymaps.defaults has run entries", defaults ~= nil and defaults.run_advance ~= nil and defaults.run_stay ~= nil)
  chk("R8 no run entry of keymaps.defaults has a mode x, v or s", #run_defaults_in_visual(defaults) == 0,
    vim.inspect(run_defaults_in_visual(defaults)))
  chk("R8 self-test: a planted run entry with mode x is flagged",
    #run_defaults_in_visual(vim.tbl_extend("force", defaults, { run_planted = { mode = { "n", "x" }, lhs = "<leader>zz" } })) == 1)
  chk("R8 self-test: a planted run entry with mode s (a string) is flagged",
    #run_defaults_in_visual({ run_planted = { mode = "s", lhs = "q" } }) == 1)

  local sent, ran = visual_sends(NBBUF, RECIPE_LHS)
  chk("R8 the check ran maps (the buffer's x and v maps at least)", #ran >= 4, vim.inspect(ran))
  chk("R8 none of the x, v and s maps of the notebook buffer or of the plugin sends execute, execute_code or execute_silent",
    #sent == 0, vim.inspect(sent))
  local mode_now = vim.fn.mode()
  chk("R8 normal mode again afterwards", mode_now == "n", mode_now)

  -- self-test: a planted map that runs the cell must be flagged
  vim.api.nvim_buf_set_keymap(NBBUF, "x", "<F9>", "", {
    callback = function() J.run_cell(NBBUF, { advance = false }) end, desc = "planted",
  })
  local planted = vim.fn.maparg("<F9>", "x", false, true)
  local hits = try_map(NBBUF, "x", planted, 10000)
  chk("R8 self-test: a planted x map that runs the cell is flagged (it sent " .. table.concat(hits, ",") .. ")", #hits > 0, vim.inspect(hits))
  vim.api.nvim_buf_del_keymap(NBBUF, "x", "<F9>")
  vim.wait(500)
end)

-- ── the end ─────────────────────────────────────────────────────────────
section("Z every kernel and notebook is closed", function()
  local api = require("jupynvim.api")
  vim.cmd("silent! tabonly!")
  reset_windows()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if NB.get(b) then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
  end
  for _, h in ipairs(api.kernel.list()) do
    if not h.notebook then
      local r = { n = 0 }
      h:shutdown(function() r.n = r.n + 1 end)
      wait(function() return r.n > 0 end, 15000)
    end
  end
  vim.wait(200)
  chk("Z nothing is listed after every shutdown and wipe", #api.kernel.list() == 0, #api.kernel.list())
end)

vim.notify = real_notify
if fails == 0 then
  io.write("\nALL API RECIPE CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\n%d API RECIPE CHECKS FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
