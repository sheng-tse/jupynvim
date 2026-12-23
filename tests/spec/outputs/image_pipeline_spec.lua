-- The image pipeline of the editor on the real library: registry, size, medium,
-- lazy loading, the terminal's storage, the cell and display scale, the
-- colour scheme (D2 to D7, D10, D11, D15, D16, D25, D27).
--
--   nvim --headless -u NONE -c "luafile tests/spec/outputs/image_pipeline_spec.lua" -c "cquit 3"
--
-- A simulated terminal stands in for the screen, as in stream_writer_spec:
-- nvim_list_uis and nvim_ui_send are recorders, and a stand-in terminal reads
-- what is written the way Ghostty and kitty do (it opens a shared-memory
-- object by name, keeps its bytes and unlinks it, and answers a=q), so the
-- library's escapes are checked by what the terminal makes of them.
--
-- (the stand-in terminal also reads a temporary file the way Ghostty and kitty do: the path of a
-- t=t command must lie under $TMPDIR and carry the marker, and no S or O key may be set; it reads
-- the whole file and removes it. $TMPDIR is a folder of this run.)
--
-- A  the size of an image (D4)          B  the medium and what is sent (D6)
-- C  equal bytes upload once            D  lazy loading: visible and near (D11)
-- E  the terminal's storage (D11)       F  writes held (G3-109)
-- G  a terminal UI attaching            H  shared-memory names (D7)
-- G6 what is in view goes up before what is near it (families.md F5)
-- I  image ids                          J  no process for an image
-- K  without the library (D15)          L  one notebook's images (release_buffer)
-- M  the library's tmux wrap            N  text mode after :colorscheme
-- O  pointer kinds                      P  Neovim 0.11: no answers (D6)
-- Q  the cell's pixels (D5)             R  the placeholder rows (D10)
-- S  the device scale (D25)             U  the colour scheme of an SVG (D27)
-- V  other plugins' virtual lines (G3-111), a wrapped anchor line (V8)
-- W  the order of the backend's writes  Y  the kitty renderer at each image's box
-- X  stats, commands and health         K8 the library still opening
-- QD the three questions (shared memory, a file, direct), the terminal's identity, and text mode when
--    nothing confirms (the proposal: no answer within the timeout means no graphics)
-- Z  the temporary-file medium and the three-step question (D6, D7): shared memory, a file,
--    direct; each upload takes the first the terminal confirmed and the library can make
-- T  the highlight groups of text mode are a pool, a picture the pool has no
--    room for keeps both pixels of every cell, and taking a prepared picture
--    in never leaves it queued
-- HL Neovim's table of groups is shared with everybody else (D28): text mode's
--    names leave it room, an image has its group to the table's last id, and a
--    cell with no group shows the engine's block character; twenty
--    states of the table, each in an editor of its own

package.path = "./lua/?.lua;./lua/?/init.lua;./tests/lib/outputs/?.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end
local function wait(cond, ms) return vim.wait(ms or 5000, cond, 5) end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.env.TERM = "xterm-kitty"
-- the temporary files of the file medium go to a folder of this run (the library reads $TMPDIR at each
-- use, and so does the stand-in terminal below)
local fx = { dir = tmp .. "/files" }       -- (one local: this chunk is near Lua's limit of 200)
-- a check whose verdict is a duration is judged beside other sections only when it passes: over its limit it
-- is deferred to the suite's run of this spec alone, where the same limit decides (tests/lib/outputs/timed_beside.lua;
-- a table field, not a local of its own)
fx.T = require("timed_beside")
vim.fn.mkdir(fx.dir, "p")
vim.env.TMPDIR = fx.dir
vim.env.TMUX, vim.env.JUPYNVIM_DISABLE_TMUX_PASSTHROUGH = nil, nil
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()

local ffi = require("ffi")
local N = require("jupynvim.native")
chk("the library loads", N.load() == true, vim.inspect(N.status()))
local png = require("png_fixture")
local Image = require("jupynvim.notebook.image")
local Job = require("jupynvim.notebook.image_job")
local R = Image._registry
local J = require("jupynvim")
local FLAG_BLOCKS = 16         -- PREPARE flags bit 4: the block characters of a text answer (wire.rs, written out here)
-- one CSS pixel is one device pixel unless a section says otherwise (the machine
-- the spec runs on may have a 2x display; section S asks for the scale)
J.setup({ log_level = "warn", image_renderer = "placeholder", image_scale = 1 })
vim.notify = function() end

local function slurp(path)
  local f = io.open(path, "rb")
  local s = f and f:read("*a") or ""
  if f then f:close() end
  return s
end
local PLOT = slurp("tests/fixtures/images/plot.png")                      -- 640 x 480
local PHOTO = slurp("tests/fixtures/images/photo.jpg")
local GIF = slurp("tests/fixtures/images/anim.gif")
local SVG = slurp("tests/fixtures/images/shapes.svg")
local WEBP = slurp("tests/fixtures/images/still.webp")
local BMP = slurp("tests/fixtures/images/bmp24.bmp")
chk("the fixtures are there", #PLOT > 1000 and #PHOTO > 1000 and #GIF > 100 and #SVG > 100 and #WEBP > 100 and #BMP > 100)
local seed_n = 100
-- a PNG of its own (raw bytes, as the model holds them)
local function fresh(w, h)
  seed_n = seed_n + 1
  return png(w or 160, h or 120, seed_n)
end

-- ── the simulated terminal ───────────────────────────────────────────────
local ui_out = {}
local tty_ui = true
local term = { files_read = 0, file_refused = {}, shm = true, file = true, answer_q = true, reads = true, images = {}, queries = {}, qmedia = {}, qquiet = {}, direct = 0,
               auto = true, unlink_q_after = nil }
fx.ui_win = {}          -- the window of the uploads (R.up.win) when each write of ui_out was made
local function reset() ui_out = {}; fx.ui_win = {} end

-- read a shared-memory object the way the terminal does: open, copy, unlink
ffi.cdef([[
int shm_open(const char *name, int oflag, ...);
int shm_unlink(const char *name);
void *mmap(void *addr, size_t len, int prot, int flags, int fd, long off);
int munmap(void *addr, size_t len);
int close(int fd);
]])
local base64_decode = vim.base64.decode
local function read_shm(name, len, keep)
  local fd = ffi.C.shm_open(name, 0, ffi.new("int", 0))
  if fd < 0 then return nil end
  local m = ffi.C.mmap(nil, len, 1, 1, fd, 0)   -- PROT_READ, MAP_SHARED
  local bytes
  if m ~= ffi.cast("void*", -1) then
    bytes = ffi.string(m, len)
    ffi.C.munmap(m, len)
  end
  ffi.C.close(fd)
  if not keep then ffi.C.shm_unlink(name) end
  return bytes
end
local function answer(seq) vim.api.nvim_exec_autocmds("TermResponse", { data = { sequence = seq } }) end
-- A terminal that answers every status request it reads, as the uploads go, until `cond()` holds (at most `ms`): true,
-- or false, -1 as vim.wait says. An upload of more than 64 KB is more than one segment, each with its own request, and
-- an answer that comes more than R.up.slow_ms (200 ms) after its request halves the window (R.up.answer): on a loaded
-- host the answers a spec gives after its look at what was written are that late, and the upload that waited then goes
-- in more rounds than one, each waiting for its own answers.
function fx.answer_until(cond, ms)
  local t_end = vim.uv.hrtime() + (ms or 5000) * 1e6
  while true do
    for _ = 1, (Image._acks_info().up or { n = 1 }).n do answer("\27[0n") end
    if cond() then return true end
    if vim.uv.hrtime() > t_end then return false, -1 end
    vim.wait(20)
  end
end
-- The window of the direct uploads (R.up.win) holds one whole upload and a little more, which is what a window of room
-- for one write at a time was before uploads went in segments: `fx.one_window(true)` has every answer of the library set
-- it as the answer is taken in, `fx.one_window(false)` puts the library's call and the window back.
function fx.one_window(on)
  if on then
    fx.prep0 = fx.prep0 or Job.prepare
    local prep = fx.prep0
    Job.prepare = function(src, r, cb, o)
      return prep(src, r, function(res, err)
        if res and res.frames and res.frames[1] and R.up then R.up.win = #res.frames[1].bytes + 500 end
        return cb(res, err)
      end, o)
    end
  else
    if fx.prep0 then Job.prepare = fx.prep0; fx.prep0 = nil end
    if R.up then R.up.win = 64 * 1024 end
  end
end
-- tmux's passthrough, as tmux 3.5 hands it on: ESC P tmux ; <the body, each ESC doubled> ESC \ is the body
function fx.unwrap(s)
  if not s:find("\27Ptmux;", 1, true) then return s end
  local out, i, n = {}, 1, #s
  while i <= n do
    local head = s:find("\27Ptmux;", i, true)
    if not head then out[#out + 1] = s:sub(i); break end
    out[#out + 1] = s:sub(i, head - 1)
    local j, body = head + 7, {}
    while j <= n do
      local c = s:sub(j, j)
      if c == "\27" then
        local d = s:sub(j + 1, j + 1)
        if d == "\27" then body[#body + 1] = "\27"; j = j + 2
        elseif d == "\\" then j = j + 2; break
        else body[#body + 1] = c; j = j + 1 end
      else body[#body + 1] = c; j = j + 1 end
    end
    out[#out + 1] = table.concat(body)
    i = j
  end
  return table.concat(out)
end
-- the files of this library the terminal can read: Ghostty's rules, as the model has them (a path under
-- $TMPDIR, the marker in the name, no S or O key; the whole file is read, then removed)
-- Image.graphics(), told apart from a tree that has none (a check says so instead of the run stopping)
function fx.graphics() if not Image.graphics then return "no Image.graphics" end return Image.graphics() end
function fx.here() return vim.fn.glob(fx.dir .. "/tty-graphics-protocol-jnv*", false, true) end
-- set environment variables for a while (false unsets one): the terminal's identity reads them; returns what puts them back
function fx.env(vars)
  local saved = {}
  for k, v in pairs(vars) do
    saved[#saved + 1] = { k, vim.env[k] }       -- (a list: a variable that was unset is a nil to put back)
    vim.env[k] = v or nil
  end
  return function() for _, kv in ipairs(saved) do vim.env[kv[1]] = kv[2] end end
end
-- every variable the identity reads, unset, and a TERM that names nothing: a terminal that tells nothing of itself
fx.PLAIN = { TERM = "xterm-256color", TERM_PROGRAM = false, KITTY_WINDOW_ID = false, GHOSTTY_RESOURCES_DIR = false, STY = false,
             LC_TERMINAL = false, WEZTERM_PANE = false, KONSOLE_VERSION = false, VTE_VERSION = false, WT_SESSION = false,
             ALACRITTY_WINDOW_ID = false, TERMINAL_EMULATOR = false }
function fx.plain(extra)
  local v = vim.deepcopy(fx.PLAIN)
  for k, x in pairs(extra or {}) do v[k] = x end
  return v
end
function fx.read(path, k, keep)
  local dir = (vim.env.TMPDIR or ""):gsub("/+$", "")
  if k.S or k.O then return nil, "S or O" end
  if path:sub(1, #dir + 1) ~= dir .. "/" then return nil, "outside TMPDIR" end
  if not path:find("tty-graphics-protocol", 1, true) then return nil, "no marker" end
  local f = io.open(path, "rb")
  if not f then return nil, "missing" end
  local bytes = f:read("*a")
  f:close()
  if not keep then os.remove(path) end
  return bytes
end
local function terminal_reads(s)
  s = fx.unwrap(s)
  -- every APC of the write
  for keys, payload in s:gmatch("\27_G([^;\27]*);?([^\27]*)\27\\") do
    local k = {}
    for key, val in keys:gmatch("([%a])=([^,]*)") do k[key] = val end
    if k.a == "q" and k.i then
      term.queries[#term.queries + 1] = tonumber(k.i)
      term.qmedia[#term.qmedia + 1] = k.t
      term.qquiet[#term.qquiet + 1] = k.q == "2"
      if k.t == "d" then
        -- the direct question: one pixel in the escape itself, which every terminal that draws images takes
        -- (term.refuse_d: one that does not; term.answer_q false: no answer reaches the editor)
        term.qdirect = (term.qdirect or 0) + 1
        if term.auto and term.answer_q then
          if term.refuse_d then answer(("\27_Gi=%s;EINVAL:cannot read\27\\"):format(k.i))
          else answer(("\27_Gi=%s;OK\27\\"):format(k.i)) end
        end
      elseif k.t == "t" then
        -- a file: the one question the file step asks
        if term.file and term.reads then
          if fx.read(base64_decode(payload), k, term.keep_q) then
            if term.answer_q and term.auto then answer(("\27_Gi=%s;OK\27\\"):format(k.i)) end
          elseif term.auto then
            answer(("\27_Gi=%s;EINVAL:cannot read\27\\"):format(k.i))
          end
        elseif not term.file then
          if term.auto then answer(("\27_Gi=%s;EINVAL:cannot read\27\\"):format(k.i)) end
        end
      elseif term.shm and k.t == "s" and term.reads then
        local name = base64_decode(payload)
        if read_shm(name, 3, term.keep_q) then
          if term.answer_q and term.auto then answer(("\27_Gi=%s;OK\27\\"):format(k.i)) end
        end
      elseif not term.shm then
        if term.auto then answer(("\27_Gi=%s;EINVAL:cannot read\27\\"):format(k.i)) end
      end
    elseif k.a == "t" and k.t == "s" then
      local name = base64_decode(payload)
      local len = tonumber(k.S)
      local bytes = term.reads and read_shm(name, len)
      term.images[tonumber(k.i)] = bytes and { w = tonumber(k.s), h = tonumber(k.v), bytes = bytes, name = name } or nil
    elseif k.a == "t" and k.t == "t" then
      local path = base64_decode(payload)
      local bytes = term.file and term.reads and fx.read(path, k)
      if bytes then
        term.files_read = term.files_read + 1
        term.images[tonumber(k.i)] = { w = tonumber(k.s), h = tonumber(k.v), bytes = bytes, name = path, medium = "file" }
      else
        term.file_refused[#term.file_refused + 1] = path
      end
    elseif k.a == "t" and k.o == "z" then
      term.direct = term.direct + 1
    end
  end
end
local real_ui_send, real_list_uis = vim.api.nvim_ui_send, vim.api.nvim_list_uis
vim.api.nvim_ui_send = function(s)
  if vim.in_fast_event() then error("E5560: nvim_ui_send must not be called in a fast event context") end
  ui_out[#ui_out + 1] = s
  fx.ui_win[#ui_out] = R.up and R.up.win or 0
  if term.xt_pending then local a = term.xt_pending; term.xt_pending = nil; answer(a) end
  if s == "\27[>q" then
    -- the stand-in names itself as Ghostty (term.xtname: another terminal; term.xt_defer: the answer comes
    -- with the next write, after the questions, as a real terminal's does; term.xtv false: none)
    if term.xtv ~= false then
      local a = "\27P>|" .. (term.xtname or "ghostty 1.3.1") .. "\27\\"
      if term.xt_defer then term.xt_pending = a else answer(a) end
    end
  elseif s == "\27[5n" and term.dsr ~= false then answer("\27[0n") end
  terminal_reads(s)
end
vim.api.nvim_list_uis = function()
  if not tty_ui then return {} end
  return { { chan = 1, stdout_tty = true, width = 80, height = 24 } }
end
local function count_out(pat) local n = 0 for _, s in ipairs(ui_out) do if s:find(pat, 1, true) then n = n + 1 end end return n end
local function ids_of(list)
  local t = {}
  for _, s in ipairs(list) do for id in s:gmatch("a=t,[^;]-i=(%d+)") do t[#t + 1] = tonumber(id) end end
  return t
end

-- a clean slate between sections
local function fresh_state()
  Image.clear_all()
  Image._native_off, Image._no_share = false, false
  Image._cell_override = { w = 13, h = 33 }
  Image.read_cell()
  Image._storage_override = nil
  Image._suspended, Image._leaving = false, false
  term.shm, term.file, term.answer_q, term.reads, term.auto = true, true, true, true, true
  term.images, term.queries, term.qmedia, term.qquiet, term.direct = {}, {}, {}, {}, 0
  term.files_read, term.file_refused = 0, {}
  term.qdirect, term.refuse_d, term.xtname, term.xt_defer, term.xt_pending = 0, nil, nil, nil, nil
  Image._xtversion = nil
  tty_ui = true
  Image.set_medium("shm")
  reset()
end
fresh_state()
-- the module learns of this UI the way a real session does
Image._ui_changed("enter")
wait(function() return Image.medium() ~= nil end, 3000)

local function up(key, ms) return wait(function() return Image.image_state(key) == "up" end, ms or 8000) end
local function opts_for(extra)
  local o = { max_cols = 80 }
  for k, v in pairs(extra or {}) do o[k] = v end
  return o
end

-- What sections T and HL read a picture of text mode with. (Job.prepare is
-- wrapped from here on to keep each text answer; `real_prepare` is the one
-- before.)
local function text_tools()
  local function tx_names() return #vim.fn.getcompletion("JupynvimTx_", "highlight") end
  local function chunks_of(key)
    local list = {}
    for _, row in ipairs(Image.rows(key, "") or {}) do
      for k = 2, #row do list[#list + 1] = row[k] end
    end
    return list
  end
  local function hl_of(name) return vim.api.nvim_get_hl(0, { name = name, link = false }) end
  -- what the library answered for each text picture (by image id): the runs
  -- of its rows, { cells, upper colour, lower colour, their 256-colour indices }
  local answers = {}
  -- and what each text PREPARE asked for: { image id, flags, the canvas colour }, in order
  local reqs = {}
  local real_prepare_t = Job.prepare
  Job.prepare = function(src, r, cb, o)
    if r.mode == "text" then reqs[#reqs + 1] = { id = r.ids and r.ids[1], flags = r.flags, bg = r.bg_rgb, r = r, src = src } end
    return real_prepare_t(src, r, function(res, err)
      if res and res.text and r.ids and r.ids[1] then answers[r.ids[1]] = res end
      cb(res, err)
    end, o)
  end
  -- Every chunk of the picture is one run of its answer, drawn in a group of
  -- the pool that carries that run's two colours (and their indices) now.
  local function exact(key)
    local img = Image._placements[key]
    local res = img and answers[img.image_id]
    local rows = Image.rows(key, "")
    if not (img and res and rows and img.state == "up" and img.tx_hold and not img.tx_split and #rows > 0 and #rows == #res.runs) then return false end
    for r, runs in ipairs(res.runs) do
      local row = rows[r]
      if #row ~= #runs + 1 then return false end
      for k, run in ipairs(runs) do
        local ch = row[k + 1]
        if ch[1] ~= Job.HALF:rep(run[1]) or type(ch[2]) ~= "string" or not ch[2]:match("^JupynvimTx_%d+$") then return false end
        local hl = hl_of(ch[2])
        if hl.fg ~= run[2] or hl.bg ~= run[3] or hl.ctermfg ~= run[4] or hl.ctermbg ~= run[5] then return false end
      end
    end
    return true
  end
  -- a colour at 4 bits a channel, each channel its nearest step (the spec's own sum)
  local function snap(c)
    local function st(v) return math.floor(v / 17 + 0.5) * 17 end
    return st(math.floor(c / 65536) % 256) * 65536 + st(math.floor(c / 256) % 256) * 256 + st(c % 256)
  end
  -- The picture is drawn from the fixed set with both pixels of every cell:
  -- each chunk names a foreground-only and a background-only group, every
  -- cell's upper half is its answer's upper colour at 4 bits a channel and its
  -- lower half the lower colour, and no two chunks side by side are alike.
  -- Returns that, how many cells have two different colours, and the cells.
  local function split(key)
    local img = Image._placements[key]
    local res = img and answers[img.image_id]
    local rows = Image.rows(key, "")
    if not (img and res and rows and img.state == "up" and img.tx_split and not img.tx_hold and #rows > 0 and #rows == #res.runs) then return false, 0, 0 end
    local two, cells = 0, 0
    for r, runs in ipairs(res.runs) do
      local want = {}
      for _, run in ipairs(runs) do
        for _ = 1, run[1] do want[#want + 1] = { snap(run[2]), snap(run[3]) } end
      end
      local col, last = 0, nil
      for k = 2, #rows[r] do
        local ch = rows[r][k]
        local g = ch[2]
        if type(g) ~= "table" or #g ~= 2 or not tostring(g[1]):match("^JupynvimTf_%x%x%x$") or not tostring(g[2]):match("^JupynvimTb_%x%x%x$") then
          return false, two, cells
        end
        local f, b = hl_of(g[1]), hl_of(g[2])
        if not (f.fg and f.ctermfg and b.bg and b.ctermbg) or f.bg or f.ctermbg or b.fg or b.ctermfg then return false, two, cells end
        if last and last[1] == g[1] and last[2] == g[2] then return false, two, cells end
        last = g
        local n = vim.fn.strchars(ch[1])
        if n == 0 or ch[1] ~= Job.HALF:rep(n) then return false, two, cells end
        for i = 1, n do
          local w = want[col + i]
          if not w or w[1] ~= f.fg or w[2] ~= b.bg then return false, two, cells end
          if f.fg ~= b.bg then two = two + 1 end
        end
        col = col + n
      end
      if col ~= #want then return false, two, cells end
      cells = cells + col
    end
    return true, two, cells
  end
  -- how many chunks of the rows shown now have a group without its colour, of how many
  local function bare_chunks(key)
    local bare, n = 0, 0
    for _, ch in ipairs(chunks_of(key)) do
      n = n + 1
      local g = ch[2]
      if type(g) == "table" then
        if not (hl_of(g[1]).fg and hl_of(g[2]).bg) then bare = bare + 1 end
      elseif not (hl_of(g).fg and hl_of(g).bg) then
        bare = bare + 1
      end
    end
    return bare, n
  end
  -- the spec's own sum: the character of a byte of the library's answer (0 a space, k from 1 to 32 U+257F + k)
  local function blockch(k) return k == 0 and " " or vim.fn.nr2char(0x257f + k) end
  local snap12 = snap
  local function canvas_of(key)
    local img = Image._placements[key]
    return img and tonumber(tostring(img.ih):match("|(%x%x%x%x%x%x)$") or "", 16)
  end
  -- A picture drawn without the pool, cell by cell against its answer: a cell
  -- with two groups has its two colours at 16 steps, a cell with no group of
  -- the pipeline is the character of its byte of the answer (the engine's
  -- block characters), in Normal. Returns whether every cell is one or the
  -- other, the cells with colours, the cells drawn as characters, and how many
  -- of those are not a space.
  local function mixed(key)
    local img = Image._placements[key]
    local res = img and answers[img.image_id]
    local rows = Image.rows(key, "")
    if not (img and res and rows and img.state == "up" and not img.tx_hold and #rows == #res.runs) then return false, 0, 0, 0 end
    local coloured, blocks, inked = 0, 0, 0
    for r, runs in ipairs(res.runs) do
      local want = {}
      for _, run in ipairs(runs) do
        for _ = 1, run[1] do want[#want + 1] = { run[2], run[3] } end
      end
      local col = 0
      for k = 2, #rows[r] do
        local ch = rows[r][k]
        local n = vim.fn.strchars(ch[1])
        for i = 1, n do
          local w = want[col + i]
          local shown = vim.fn.strcharpart(ch[1], i - 1, 1)
          if not w then return false, coloured, blocks, inked end
          if type(ch[2]) == "table" then
            if shown ~= Job.HALF or hl_of(ch[2][1]).fg ~= snap12(w[1]) or hl_of(ch[2][2]).bg ~= snap12(w[2]) then return false, coloured, blocks, inked end
            coloured = coloured + 1
          else
            local byte = res.blocks and res.blocks:byte((r - 1) * res.cols + col + i)
            if ch[2] ~= "Normal" or not byte or shown ~= blockch(byte) then return false, coloured, blocks, inked end
            blocks = blocks + 1
            if shown ~= " " then inked = inked + 1 end
          end
        end
        col = col + n
      end
      if col ~= #want then return false, coloured, blocks, inked end
    end
    return true, coloured, blocks, inked
  end

  return { tx_names = tx_names, chunks_of = chunks_of, hl_of = hl_of, answers = answers, real_prepare = real_prepare_t,
           exact = exact, snap = snap, split = split, bare_chunks = bare_chunks, blockch = blockch, canvas_of = canvas_of, mixed = mixed,
           reqs = reqs }
end

-- ══ HL. Neovim's table of groups is shared with every other plugin (D28) ═
-- Neovim gives the group ids 1 to Job.HL_MAX in order and never takes one
-- back, so each state of the table below needs an editor of its own: section
-- HL of the main run starts this file once per case with
-- JNV_IMAGE_GROUPS_CASE set, and the case runs here and ends the editor.
local function groups_case(which)
  local tt = text_tools()
  local exact, split, hl_of, chunks_of = tt.exact, tt.split, tt.hl_of, tt.chunks_of
  fresh_state()
  Job._reset_groups()
  -- a picture of cols x 2*rows pixels is cols x rows cells, each pixel one half of a cell
  Image._cell_override = { w = 1, h = 2 }; Image.read_cell()
  local warned = {}
  local Log = require("jupynvim.log")
  local real_warn = Log.warn
  Log.warn = function(m, ...) warned[#warned + 1] = tostring(m); return real_warn(m, ...) end
  local function names(prefix) return #vim.fn.getcompletion(prefix, "highlight") end
  local function e849() return select(2, vim.fn.execute("messages"):gsub("E849", "")) end
  -- another plugin's groups, defined until Neovim's table holds `upto` names: the last id
  local other_n = 0
  local function others(upto)
    local id = 0
    repeat
      other_n = other_n + 1
      local name = "SpecOther_" .. other_n
      if not pcall(vim.api.nvim_set_hl, 0, name, { fg = other_n }) then return id end
      id = vim.fn.hlID(name)
    until id >= upto
    return id
  end
  -- how many names the table holds: the id of one more (which takes an id itself)
  local function table_size()
    other_n = other_n + 1
    vim.api.nvim_set_hl(0, "SpecSize_" .. other_n, { fg = 1 })
    return vim.fn.hlID("SpecSize_" .. other_n)
  end
  -- a picture of cols x rows cells: cell i (row by row, from 0) has the upper pixel upper(i) and the lower one lower(i)
  local function picture(cols, rows, upper, lower)
    return png(cols, rows * 2, 0, function(x, y)
      local i = math.floor(y / 2) * cols + x
      if y % 2 == 0 then return upper(i) end
      return lower(i)
    end)
  end
  -- picture k of cols x rows cells, every cell a colour pair no other cell and no other picture has
  -- (`from`: its first cell has the pair of cell `from` of picture k, and so on)
  local function distinct(k, cols, rows, from)
    local function upper(i) i = i + (from or 0); return k * 32 * 65536 + (i % 256) * 256 + math.floor(i / 256) end
    return picture(cols, rows, upper, function(i) return 0xffffff - upper(i) end)
  end
  local function c12(n) return (math.floor(n / 256) % 16) * 17 * 65536 + (math.floor(n / 16) % 16) * 17 * 256 + (n % 16) * 17 end
  local far = {}          -- far[key]: the picture is far from the window, else in view
  local function show(key, src, renderer)
    Image.request(key, src, opts_for({ mime = "image/png", renderer = renderer, max_cols = 297, view = function()
      if far[key] then return "far", 50 end
      return "visible", 0
    end }))
    Image.sync_view()
    return wait(function() local st = Image.image_state(key); return st == "up" or st == "failed" end, 30000) and Image.image_state(key)
  end
  local function pairs_of(key) local img = Image._placements[key]; return img and img.tx_pairs end
  local function blank(key)
    local rows = Image.rows(key, "")
    if not rows or #rows == 0 then return false end
    for _, row in ipairs(rows) do if #row ~= 1 then return false end end
    return true
  end
  local function logged(what)
    local n = 0
    for _, m in ipairs(warned) do if m:find(what, 1, true) then n = n + 1 end end
    return n > 0, n
  end
  -- the group of an image's placeholder cells, as its rows name it
  local function group_of(key)
    local rows = Image.rows(key, "") or {}
    return rows[1] and rows[1][2] and rows[1][2][2]
  end
  local NO_GROUP = "no highlight group is left for its placeholder cells (Neovim's table of groups is full)"
  local canvas_of, mixed = tt.canvas_of, tt.mixed
  local reqs, real_prepare = tt.reqs, tt.real_prepare
  local function bit4(rq) return bit.band(rq.flags or 0, FLAG_BLOCKS) ~= 0 end
  local function mine(id, from)
    local list = {}
    for i = (from or 0) + 1, #reqs do if reqs[i].id == id then list[#list + 1] = reqs[i] end end
    return list
  end
  -- the characters of a flagged PREPARE of the same request, asked here
  local function engine_answer(rq, bg)
    local r2 = vim.deepcopy(rq.r)
    r2.flags = bit.bor(r2.flags or 0, FLAG_BLOCKS)
    if bg then r2.bg_rgb = bg end
    local got
    real_prepare(rq.src, r2, function(res, err) got = res or { err = err } end, { priority = "visible" })
    wait(function() return got ~= nil end, 30000)
    return got
  end
  -- every row of the picture is one chunk of Normal holding the characters of the answer's bytes
  local function rows_are(key, res)
    local rows = Image.rows(key, "")
    if not (rows and res and res.blocks and #rows == res.rows) then return false, "no rows or no bytes" end
    for r = 1, res.rows do
      local want = {}
      for c = 1, res.cols do want[c] = tt.blockch(res.blocks:byte((r - 1) * res.cols + c) or 0) end
      local got = {}
      for k = 2, #rows[r] do
        if rows[r][k][2] ~= "Normal" then return false, ("row %d chunk %d is not Normal"):format(r, k) end
        got[#got + 1] = rows[r][k][1]
      end
      if table.concat(got) ~= table.concat(want) then return false, ("row %d differs: %s"):format(r, table.concat(got)) end
    end
    return true
  end

  if which == "a" then
    -- a configuration of 3600 groups, then pictures that fill the pool and the fixed set
    local base = others(3600)
    local s1, s2 = show("a1", distinct(1, 77, 40), "text"), show("a2", distinct(2, 77, 40), "text")
    local g2 = Job.text_groups()
    local s3 = show("a3", distinct(3, 50, 40), "text")
    local s4 = show("a4", picture(128, 64, function(i) return c12(i % 4096) end,
                                  function(i) return c12((5 * i + math.floor(i / 4096)) % 4096) end), "text")
    local g = Job.text_groups()
    chk(("HLa1 with 3600 groups defined before the first picture the pool ends at 6160 slots, not 8192: two pictures of 3080 colour pairs fill it in their exact colours and a third of 2000 pairs takes none (%d made, cap %d, room %d)"):format(g.made, g.cap, Job.text_room()),
        base == 3600 and s1 == "up" and s2 == "up" and pairs_of("a1") == 3080 and pairs_of("a2") == 3080 and exact("a1") and exact("a2")
          and g2.made == 6160 and g.made == 6160 and g.cap == 6160 and g.held == 6160 and Job.text_room() == 0 and names("JupynvimTx_") == 6160,
        vim.inspect({ base, s1, s2, pairs_of("a1"), pairs_of("a2"), exact("a1"), exact("a2"), g2, g, names("JupynvimTx_") }))
    local ok3, two3, cells3 = split("a3")
    local ok4, two4, cells4 = split("a4")
    chk(("HLa2 the pictures the pool has no room for keep both pixels of every cell from the fixed set, which fills to its 4096 + 4096 names: %d and %d cells, %d and %d of them of two colours"):format(cells3, cells4, two3, two4),
        s3 == "up" and s4 == "up" and ok3 and ok4 and cells3 == 2000 and cells4 == 8192 and two3 == 2000 and two4 > 8000
          and g.fixed == Job.SET_MAX and names("JupynvimTf_") == 4096 and names("JupynvimTb_") == 4096,
        vim.inspect({ s3, s4, ok3, ok4, cells3, cells4, two3, two4, g, names("JupynvimTf_"), names("JupynvimTb_") }))
    chk(("HLa3 the pipeline's names end %d ids before the table's last: the highest id one of them got is %d"):format(Job.HEADROOM, g.top),
        g.top == Job.HL_MAX - Job.HEADROOM and table_size() == g.top + 1, vim.inspect(g))
    -- (table_size took one of the 2048)
    local taken, last = 0, 0
    for i = 1, Job.HEADROOM - 1 do
      local name = "SpecLate_" .. i
      if pcall(vim.api.nvim_set_hl, 0, name, { fg = i }) and hl_of(name).fg == i then taken = taken + 1; last = vim.fn.hlID(name) end
    end
    chk(("HLa4 another plugin then defines 2048 groups of its own: every one is taken with its colour, the last gets id %d, and no E849 is in :messages"):format(last),
        taken == Job.HEADROOM - 1 and last == Job.HL_MAX and e849() == 0 and not vim.v.errmsg:find("E849"),
        ("%d taken, last id %d, %d E849, errmsg %s"):format(taken, last, e849(), vim.v.errmsg))
    chk("HLa5 and the pictures still show their colours: the pooled ones exact, the others both pixels of every cell",
        exact("a1") and exact("a2") and (split("a3")) and (split("a4")))
    -- the pool's room is what the table leaves it (none here), not TX_CAP less what is held: with the two pooled
    -- pictures far from the window, the one of 2000 pairs in view is drawn again exact with the slots of one of
    -- them, and a picture that lands takes the other's
    far.a1, far.a2 = true, true
    Image.sync_view()
    local again3 = wait(function() return exact("a3") end, 10000)
    local g3 = Job.text_groups()
    local s5 = show("a5", distinct(5, 30, 50), "text")
    local g5 = Job.text_groups()
    chk("HLa6 with the pool bound by the table (6160 slots, all held by two pictures now far from the window), the picture of 2000 pairs in view is drawn again in its exact colours with the slots of one of them, and a picture of 1500 pairs that lands takes the other's: no new name, no E849",
        again3 and g3.held == 3080 + 2000 and s5 == "up" and exact("a5") and exact("a3") and Image.image_state("a1") == "sized"
          and Image.image_state("a2") == "sized" and g5.made == 6160 and g5.cap == 6160 and g5.held == 2000 + 1500 and e849() == 0,
        vim.inspect({ again3, g3, s5, exact("a5"), exact("a3"), Image.image_state("a1"), Image.image_state("a2"), g5, e849() }))
  elseif which == "b" then
    -- 12,000 groups before the first picture: no id is left for the pool beside the fixed set's share
    local base = others(12000)
    local s1, s2 = show("b1", distinct(1, 77, 40), "text"), show("b2", fresh(60, 60), "text")
    local g = Job.text_groups()
    local ok1, _, cells1 = split("b1")
    local ok2, _, cells2 = split("b2")
    chk(("HLb1 with 12,000 groups defined first the pool takes no slot (cap %d, %d made, %d JupynvimTx_ names in Neovim) and every picture keeps both pixels of every cell from the fixed set: %d and %d cells"):format(
          g.cap, g.made, names("JupynvimTx_"), cells1, cells2),
        base == 12000 and s1 == "up" and s2 == "up" and ok1 and ok2 and cells1 == 3080 and cells2 == 1800 and g.cap == 0 and g.made == 0
          and g.held == 0 and Job.text_room() == 0 and names("JupynvimTx_") == 0 and vim.fn.hlID("JupynvimTx_1") == 0
          and g.fixed > 0 and g.top == 12000 + g.fixed,
        vim.inspect({ base, s1, s2, ok1, ok2, cells1, cells2, g, names("JupynvimTx_") }))
    -- a placeholder image now: no id for a name of its own, and no slot of the pool to carry its id
    local size0 = table_size()
    local s3 = show("b3", fresh(40, 30))
    local size1 = table_size()
    local id3 = Image.image_id_of("b3")
    chk("HLb2 a placeholder image shown then is drawn as the released version draws it: its own JupynvimImg_<id> with the id as the foreground, one id of the table, nothing logged",
        s3 == "up" and group_of("b3") == "JupynvimImg_" .. tostring(id3) and hl_of(group_of("b3")).fg == id3 and vim.fn.hlID(group_of("b3")) == size0 + 1
          and size1 == size0 + 2 and not logged(NO_GROUP) and e849() == 0 and Job.text_groups().lent == 0,
        vim.inspect({ s3, id3, group_of("b3"), warned, size0, size1, e849() }))
  elseif which == "c" then
    -- another plugin defines groups while pictures are shown: the pool stops where the others' ids begin
    local base = others(8999)
    local s0 = show("c0", fresh(39, 30))             -- (a placeholder image first: its name is the pipeline's first, id 9000;
                                                     --  text mode's first name, of the fixed set, comes with the first picture: 9001)
    local id0, grp0 = Image.image_id_of("c0"), group_of("c0")
    local s1 = show("c1", distinct(1, 20, 20), "text")
    local g1, room1 = Job.text_groups(), Job.text_room()
    for i = 1, 300 do vim.api.nvim_set_hl(0, "SpecMeanwhile_" .. i, { fg = i }) end
    local s2 = show("c2", distinct(2, 15, 20), "text")
    local g2, room2 = Job.text_groups(), Job.text_room()
    local ok2, two2, cells2 = split("c2")
    chk(("HLc1 another plugin defines 300 groups while a picture is shown: the next picture (300 pairs, the room counted before was %d) gets 60 names and no more, keeps both pixels of every cell from the fixed set, and the pool ends there: %d made, cap %d, room %d"):format(
          room1, g2.made, g2.cap, room2),
        base == 8999 and s0 == "up" and grp0 == "JupynvimImg_" .. tostring(id0) and vim.fn.hlID(grp0) == 9000 and vim.fn.hlID("JupynvimTf_000") == 9001
          and s1 == "up" and exact("c1") and g1.made == 400 and g1.cap == 760 and room1 == 360
          and s2 == "up" and ok2 and cells2 == 300 and two2 == 300 and g2.made == 460 and g2.cap == 460 and room2 == 60 and exact("c1"),
        vim.inspect({ base, s1, exact("c1"), g1, room1, s2, ok2, cells2, two2, g2, room2 }))
    chk("HLc2 the slots that picture took before the name that was refused are given back (400 held, the first picture's), and the name that would land past the pool's share is not asked for: 460 JupynvimTx_ names in Neovim",
        g2.held == 400 and names("JupynvimTx_") == 460 and vim.fn.hlID("JupynvimTx_461") == 0
          and g2.top == 8999 + 1 + 400 + 300 + 60 + g2.fixed,
        vim.inspect({ g2, names("JupynvimTx_"), vim.fn.hlID("JupynvimTx_461") }))
    local s3 = show("c3", distinct(3, 10, 5), "text")
    local g3 = Job.text_groups()
    chk("HLc3 a picture whose pairs fit the pool's free slots is still drawn in its exact colours, with no new name",
        s3 == "up" and exact("c3") and g3.made == 460 and g3.held == 450 and names("JupynvimTx_") == 460, vim.inspect({ s3, exact("c3"), g3 }))
    -- (HLc4 to HLc9, a group of the pool lent to an image, run in case h: an image's name is refused only with the table full)
    chk("HLc10 no E849 in :messages", e849() == 0 and not vim.v.errmsg:find("E849"), vim.v.errmsg)
  elseif which == "d" then
    -- names until Neovim refuses one
    local last, n = 0, 0
    while n < 30000 do
      n = n + 1
      local id = vim.api.nvim_get_hl_id_by_name("SpecFill_" .. n)
      if id == 0 then break end
      last = id
    end
    local set_after = pcall(vim.api.nvim_set_hl, 0, "SpecAfterTheLast", { fg = 1 })
    chk(("HLd1 Neovim gives group ids up to Job.HL_MAX and no further: the last name it took got id %d, the next id 0 with E849, and nvim_set_hl of a new name raises"):format(last),
        last == Job.HL_MAX and vim.v.errmsg:find("E849") ~= nil and not set_after, vim.inspect({ last, vim.v.errmsg, set_after }))
    local e0 = e849()
    local ok_all, err = pcall(function()
      local s1, s2 = show("d1", fresh(20, 20), "text"), show("d2", distinct(1, 10, 5), "text")
      local s3 = show("d3", fresh(40, 30))
      local ok1, col1, blk1, ink1 = mixed("d1")
      local ok2, col2, blk2, ink2 = mixed("d2")
      local g = Job.text_groups()
      chk("HLd2 with the table full a picture of text mode is drawn without colour (as the released version drew it there), in the engine's block characters (each cell the character of its byte of the answer, none of the pipeline's groups), and a placeholder image with no group of the pool to take fails with the reason in the log; the pipeline asked Neovim for one name in all (one more E849 in :messages) and made none",
          s1 == "up" and s2 == "up" and ok1 and ok2 and col1 == 0 and col2 == 0 and blk1 == 200 and blk2 == 50 and ink1 > 0 and ink2 == 50
            and s3 == "failed" and blank("d3") and logged(NO_GROUP)
            and e849() - e0 == 1 and g.made == 0 and g.fixed == 0 and g.cap == 0 and g.top == Job.HL_MAX
            and names("JupynvimT") == 0 and names("JupynvimImg_") == 0,
          vim.inspect({ s1, s2, ok1, col1, blk1, ink1, ok2, col2, blk2, ink2, s3, blank("d3"), warned, e849() - e0, g }))
      -- the row builders hand out no placeholder cell without a group, and the path without the library fails the same way
      local pr = Image._placeholder_rows(0x654321, { cols = 3, rows = 2 }, "  ")
      local bv = Image.build_virt_lines(0x654322, 2, 3)
      Image._native_off = true
      local s4 = show("d4", fresh(41, 30))
      Image._native_off = false
      local _, n_logged = logged(NO_GROUP)
      chk("HLd2b with no group to be had the row builders give rows without a placeholder cell, and without the library a PNG fails the same way (logged twice by now), still one E849 from the pipeline",
          #pr == 2 and #pr[1] == 1 and pr[1][1][1] == "  " and #bv == 0 and s4 == "failed" and blank("d4") and n_logged == 2 and e849() - e0 == 1,
          vim.inspect({ pr, bv, s4, blank("d4"), n_logged, e849() - e0 }))
    end)
    chk("HLd3 nothing raises with the table full", ok_all, tostring(err))
  elseif which == "e" then
    -- 12,000 groups first and a placeholder image as the pipeline's first name
    local base = others(12000)
    local s1 = show("e1", fresh(40, 30))
    local id1 = R.entries.e1 and R.entries.e1.img and R.entries.e1.img.image_id
    local g = Job.text_groups()
    local size1 = table_size()
    chk("HLe1 with 12,000 groups first and a placeholder image as the first thing shown: it is drawn with its own JupynvimImg_<id> (the id as the foreground), the table grew by that one name, and no name of text mode was made for it",
        base == 12000 and s1 == "up" and id1 ~= nil and vim.fn.hlID("JupynvimImg_" .. tostring(id1)) == 12001 and hl_of("JupynvimImg_" .. tostring(id1)).fg == id1
          and names("JupynvimT") == 0 and g.top == 12001 and g.fixed == 0 and size1 == 12002 and not logged(NO_GROUP) and e849() == 0,
        vim.inspect({ base, s1, id1, names("JupynvimT"), g, size1, warned }))
    local s2 = show("e2", distinct(1, 20, 20), "text")
    local ok2, two2, cells2 = split("e2")
    chk("HLe2 and a picture of text mode after it keeps both pixels of every cell from the fixed set",
        s2 == "up" and ok2 and cells2 == 400 and two2 == 400 and Job.text_groups().made == 0, vim.inspect({ s2, ok2, cells2, two2, Job.text_groups() }))
  elseif which == "n" then
    -- a bare editor: the few hundred groups of Neovim itself
    local size0 = table_size()
    local s1 = show("n1", distinct(1, 77, 40), "text")
    local g = Job.text_groups()
    chk(("HLn1 in a bare editor (%d groups before the first picture) the pool has its whole %d slots: a picture of 3080 pairs is exact, the first name made was the fixed set's and the highest id is %d"):format(size0, g.cap, g.top),
        size0 < 1500 and s1 == "up" and exact("n1") and g.cap == Job.TX_CAP and Job.text_room() == Job.TX_CAP - 3080 and g.made == 3080
          and g.fixed == 1 and vim.fn.hlID("JupynvimTf_000") == size0 + 1 and g.top == size0 + 1 + 3080,
        vim.inspect({ size0, s1, exact("n1"), g, vim.fn.hlID("JupynvimTf_000") }))
    local s2 = show("n2", fresh(40, 30))
    local id2 = Image.image_id_of("n2")
    chk("HLn2 and a placeholder image has a name of its own, JupynvimImg_<id>, with the id as its foreground",
        s2 == "up" and group_of("n2") == "JupynvimImg_" .. tostring(id2) and hl_of(group_of("n2")).fg == id2
          and vim.fn.hlID(group_of("n2")) == g.top + 1 and Job.text_groups().lent == 0,
        vim.inspect({ s2, id2, group_of("n2"), Job.text_groups() }))
    -- other plugins take the ids up to 9800 meanwhile: the next name of the pool lands past the pool's share
    local last = others(9800)
    local s3 = show("n3", distinct(2, 10, 10), "text")
    local g3 = Job.text_groups()
    local ok3, two3, cells3 = split("n3")
    chk("HLn3 other plugins defined groups up to id 9800 since: the first name the next picture asks for lands past the pool's share and is not kept (one id spent, the pool ends at its 3080 slots), the picture keeps both pixels of every cell from the fixed set, and the first picture stays exact",
        last == 9800 and s3 == "up" and ok3 and cells3 == 100 and two3 == 100 and g3.made == 3080 and g3.cap == 3080 and g3.held == 3080
          and vim.fn.hlID("JupynvimTx_3081") == 9801 and vim.fn.hlID("JupynvimTx_3082") == 0 and g3.top == 9801 + g3.fixed - 1 and exact("n1"),
        vim.inspect({ last, s3, ok3, cells3, two3, g3, vim.fn.hlID("JupynvimTx_3081"), vim.fn.hlID("JupynvimTx_3082"), exact("n1") }))
  elseif which == "f" then
    -- other plugins left the fixed set 52 ids before the headroom
    local base = others(Job.HL_MAX - Job.HEADROOM - 52)
    local s1 = show("f1", picture(16, 16, function(i) return c12(i) end, function(i) return c12(4095 - i) end), "text")
    local g = Job.text_groups()
    local okf, coloured, blocks, inked = mixed("f1")
    chk(("HLf1 with 52 ids left before the headroom the fixed set makes 52 names and stops: the first %d cells of the picture have both their colours, the other %d are the engine's block characters (%d of them not a space), the highest id of the pipeline is %d"):format(coloured, blocks, inked, g.top),
        base == 17900 and s1 == "up" and g.fixed == 52 and g.made == 0 and okf and coloured == 26 and blocks == 230 and inked > 100
          and g.top == Job.HL_MAX - Job.HEADROOM and vim.fn.hlID("JupynvimTf_01a") == 0,
        vim.inspect({ base, s1, g, okf, coloured, blocks, inked, vim.fn.hlID("JupynvimTf_01a") }))
    local size = table_size()
    local taken, last = 0, 0
    for i = 1, Job.HEADROOM - 1 do
      local name = "SpecLate_" .. i
      if pcall(vim.api.nvim_set_hl, 0, name, { fg = i }) and hl_of(name).fg == i then taken = taken + 1; last = vim.fn.hlID(name) end
    end
    chk("HLf2 and the last 2048 ids are the other plugins': every one of their groups is taken, the last with id 20000, no E849",
        size == g.top + 1 and taken == Job.HEADROOM - 1 and last == Job.HL_MAX and e849() == 0, vim.inspect({ size, taken, last, e849() }))
  elseif which:match("^g%d+$") then
    -- a session that never draws text mode: an image has its own group whatever the table holds
    local n = tonumber(which:sub(2))
    local base = others(n)
    local s1 = show("g1", fresh(40, 30))
    local id1 = Image.image_id_of("g1")
    local s2 = show("g2", fresh(41, 30))
    local id2 = Image.image_id_of("g2")
    local size = table_size()
    chk(("HLg1 with %d groups first and no text mode, two placeholder images are drawn as the released version draws them: each its own JupynvimImg_<id> with the id as the foreground, two ids of the table, no name of text mode, nothing logged"):format(n),
        base == n and s1 == "up" and s2 == "up" and id1 ~= id2
          and group_of("g1") == "JupynvimImg_" .. tostring(id1) and hl_of(group_of("g1")).fg == id1 and vim.fn.hlID(group_of("g1")) == n + 1
          and group_of("g2") == "JupynvimImg_" .. tostring(id2) and hl_of(group_of("g2")).fg == id2 and vim.fn.hlID(group_of("g2")) == n + 2
          and size == n + 3 and names("JupynvimT") == 0 and Job.text_groups().lent == 0 and not logged(NO_GROUP) and e849() == 0,
        vim.inspect({ base, s1, s2, id1, id2, group_of("g1"), group_of("g2"), size, names("JupynvimT"), warned, e849() }))
  elseif which == "h" then
    -- the table filled by other plugins after text mode made names of the pool: an image takes a free one
    -- (Before that, for the checks moved here from case c: a placeholder image, which has a name of its own, and
    -- a picture with more colour pairs than the pool can ever hold, which makes every name of the fixed sets.
    -- The colour scheme HLc5 switches to has been used once already, so its groups have their ids: with the
    -- table full a scheme that needs a new name stops with E849, whatever this plugin does.)
    vim.cmd.colorscheme("habamax")
    vim.cmd.colorscheme("default")
    local s0 = show("h0", fresh(39, 30))
    local id0, grp0 = Image.image_id_of("h0"), group_of("h0")
    local sb = show("hb", picture(128, 65, function(i) return c12(i % 4096) end,
                                  function(i) return c12((5 * i + math.floor(i / 4096)) % 4096) end), "text")
    local okb, _, cellsb = split("hb")
    local gb = Job.text_groups()
    Image.release("hb")
    local s1 = show("h1", distinct(1, 20, 20), "text")
    local made = Job.text_groups().made
    Image.release("h1")
    local last = others(Job.HL_MAX + 1)
    local e0 = e849()
    local s2 = show("h2", fresh(40, 30))
    local id2 = Image.image_id_of("h2")
    local g = Job.text_groups()
    chk("HLh1 with the table full (Neovim gives no id: the released version raised there) an image is drawn all the same while the pool has a free group: it carries the image id as the foreground, no JupynvimImg_ name is made, one E849 from the pipeline",
        s1 == "up" and made == 400 and last == Job.HL_MAX and s2 == "up" and tostring(group_of("h2")):match("^JupynvimTx_%d+$") ~= nil and hl_of(group_of("h2")).fg == id2
          and vim.fn.hlID("JupynvimImg_" .. tostring(id2)) == 0 and g.lent == 1 and g.held == 1 and e849() - e0 == 1 and not logged(NO_GROUP),
        vim.inspect({ s1, made, last, s2, id2, group_of("h2"), g, e849() - e0, warned }))
    local s3 = show("h3", fresh(41, 30))
    chk("HLh2 and the next one too, with no further question to Neovim", s3 == "up" and Job.text_groups().lent == 2 and e849() - e0 == 1,
        vim.inspect({ s3, Job.text_groups(), e849() - e0 }))
    -- HLc4 to HLc9, moved here from case c with every assertion (there an image's name was refused under the pool's
    -- reserve; now only the full table refuses one). The table is full, so "no id of the table is spent" reads "no
    -- further question to Neovim": no E849 beyond the one of HLh1. Two pictures of text mode take all but ten of
    -- the pool's free slots in their exact colours, and one of 300 pairs, which the pool has no room for, comes
    -- from the fixed sets.
    local s4, s5, s6 = show("h4", distinct(3, 20, 19), "text"), show("h5", distinct(2, 15, 20), "text"), show("h6", distinct(4, 4, 2), "text")
    local g6 = Job.text_groups()
    local ok5, two5, cells5 = split("h5")
    local s7 = show("h7", fresh(42, 30))
    local id7 = Image.image_id_of("h7")
    local grp7 = group_of("h7")
    local g7 = Job.text_groups()
    chk("HLc4 a placeholder image that needs a new name then is drawn all the same: a free group of the pool carries its image id as the foreground, no JupynvimImg_ name is made and Neovim is asked nothing (the table is full: no id could be spent), beside two pictures of text mode exact in the pool and one from the fixed sets",
        s0 == "up" and grp0 == "JupynvimImg_" .. tostring(id0) and sb == "up" and okb and cellsb == 8320 and gb.fixed == Job.SET_MAX and gb.made == 0
          and s4 == "up" and s5 == "up" and s6 == "up" and g6.made == 400 and g6.cap == 400 and g6.held == 2 + 380 + 8 and ok5 and cells5 == 300 and two5 == 300
          and s7 == "up" and id7 and type(grp7) == "string" and grp7:match("^JupynvimTx_%d+$") and hl_of(grp7).fg == id7 and hl_of(grp7).bg == nil
          and names("JupynvimImg_") == 1 and vim.fn.hlID("JupynvimImg_" .. tostring(id7)) == 0 and e849() - e0 == 1
          and g7.held == 391 and g7.lent == 3 and exact("h4") and exact("h6"),
        vim.inspect({ s0, grp0, sb, okb, cellsb, gb, s4, s5, s6, g6, ok5, cells5, two5, s7, id7, grp7, grp7 and hl_of(grp7), names("JupynvimImg_"), e849() - e0, g7,
                      exact("h4"), exact("h6") }))
    vim.cmd.colorscheme("habamax")
    -- (text mode draws over the canvas colour: a scheme that moves it has the pictures prepared again)
    local again5 = wait(function() return exact("h4") and exact("h6") and (split("h5")) end, 15000)
    chk("HLc5 after a real :colorscheme that group still carries the image id, and the pictures of text mode their colours",
        again5 and type(grp7) == "string" and hl_of(grp7).fg == id7 and hl_of(group_of("h2")).fg == id2 and exact("h4") and exact("h6") and (split("h5")),
        vim.inspect({ grp7 and hl_of(grp7), hl_of(group_of("h2")), exact("h4"), exact("h6"), (split("h5")) }))
    -- The pool's last free slots go to a picture of text mode whose nine pairs are the ones those slots, and the
    -- slot lent to the image, were last defined for (cells 390 to 398 of the first picture): the lent slot no
    -- longer answers for its old pair. The next placeholder image has nothing to take.
    local s8 = show("h8", distinct(1, 3, 3, 390), "text")
    local s9 = show("h9", fresh(41, 31))
    local g9 = Job.text_groups()
    chk("HLc6 the group lent to an image no longer answers for the colour pair it had: a picture with that pair is exact in the pool's last free slots; with every slot held, a placeholder image that needs a new name fails with the reason in the log (blank rows, nothing raised, Neovim asked nothing)",
        s8 == "up" and exact("h8") and hl_of(grp7).fg == id7 and g9.held == 400 and g9.lent == 3 and s9 == "failed" and blank("h9") and logged(NO_GROUP)
          and e849() - e0 == 1,
        vim.inspect({ s8, exact("h8"), g9, s9, blank("h9"), warned, e849() - e0 }))
    Image.release("h7")
    local g10 = Job.text_groups()
    local s10 = show("h10", fresh(42, 31))
    local grp10 = group_of("h10")
    chk("HLc7 an image that goes gives its group back to the pool (399 held, two lent), and the next image takes it",
        g10.held == 399 and g10.lent == 2 and s10 == "up" and grp10 == grp7 and hl_of(grp10).fg == Image.image_id_of("h10"),
        vim.inspect({ g10, s10, grp10, grp7 }))
    -- a picture of text mode drawn from the fixed set is prepared again only when its pairs fit beside what the
    -- pictures in view hold AND what is lent to images: one pair, cap 400, 397 held by pictures in view, 3 lent
    local s11 = show("h11", picture(2, 1, function() return 0x102030 end, function() return 0x405060 end), "text")
    local ok11 = split("h11")
    local preps0 = R.stat.prepares
    for _ = 1, 3 do
      vim.wait(1100, function() return false end, 50)
      Image.sync_view()
    end
    vim.wait(300, function() return false end, 50)
    chk("HLc8 a picture drawn from the fixed set whose single pair fits only a slot lent to an image is not prepared again: 0 PREPAREs in three looks over three seconds",
        s11 == "up" and ok11 and pairs_of("h11") == 1 and R.stat.prepares == preps0 and Job.text_groups().lent == 3 and Job.text_groups().held == 400,
        vim.inspect({ s11, ok11, pairs_of("h11"), R.stat.prepares - preps0, Job.text_groups() }))
    -- an image id that has a name of its own keeps it when the id is taken again, with the table full too: a name
    -- that exists costs no id to ask for
    Image.release("h0")
    local s12 = show("h12", fresh(43, 30))
    local grp12 = group_of("h12")
    local s13 = show("h13", fresh(44, 30))
    chk("HLc9 an image that takes the id of the first one (which had a name of its own) is drawn with that name, and the next image, which needs a new one and finds no free group of the pool, fails with Neovim asked nothing",
        s12 == "up" and Image.image_id_of("h12") == id0 and grp12 == grp0 and hl_of(grp12).fg == id0 and s13 == "failed" and e849() - e0 == 1,
        vim.inspect({ s12, Image.image_id_of("h12"), id0, grp12, grp0, s13, e849() - e0 }))
  elseif which == "k" then
    -- other plugins take the table past the fixed set's end while a pooled picture shows; then a light canvas
    local s1 = show("k1", distinct(1, 20, 20), "text")
    local last = others(Job.HL_MAX - Job.HEADROOM + 8)
    local size0 = table_size()
    local s2 = show("k2", distinct(2, 10, 10), "text")
    local g = Job.text_groups()
    local size1 = table_size()
    local ok2, col2, blk2, ink2 = mixed("k2")
    chk("HLk1 a name refused because other plugins made groups since costs one id in all, not one a kind of name: the pool's name is asked for and not kept, the fixed set's is not asked for; the picture is drawn in the engine's block characters without colour (its second PREPARE asked for them) and the pooled one stays exact",
        s1 == "up" and last == Job.HL_MAX - Job.HEADROOM + 8 and s2 == "up" and size1 == size0 + 2 and g.top == size0 + 1 and g.cap == 400 and g.made == 400
          and vim.fn.hlID("JupynvimTx_401") == size0 + 1 and ok2 and col2 == 0 and blk2 == 100 and ink2 == 100 and exact("k1") and e849() == 0,
        vim.inspect({ s1, last, s2, size0, size1, g, vim.fn.hlID("JupynvimTx_401"), ok2, col2, blk2, ink2, canvas_of("k2"), exact("k1"), e849() }))
    -- the same picture over a light canvas: the request carries it, and the ink is the dark side
    local req_k2
    for _, rq in ipairs(reqs) do if rq.id == Image.image_id_of("k2") and bit4(rq) then req_k2 = rq end end
    vim.api.nvim_set_hl(0, "Normal", { fg = 0x000000, bg = 0xffffff })
    local s3 = show("k3", picture(4, 1, function(i) return ({ 0x000000, 0xffffff, 0x000000, 0xffffff })[i + 1] end,
                                        function(i) return ({ 0x000000, 0x000000, 0xffffff, 0xffffff })[i + 1] end), "text")
    local ok3, col3, blk3 = mixed("k3")
    local req_k3
    for _, rq in ipairs(reqs) do if rq.id == Image.image_id_of("k3") and bit4(rq) then req_k3 = rq end end
    -- the engine asked again by the check itself: over the canvas the request carried, and over the other side
    local own3 = req_k3 and engine_answer(req_k3)
    local dark3 = req_k3 and engine_answer(req_k3, 0x000000)
    local ok3b = rows_are("k3", own3)
    chk("HLk2 the request carries the canvas the entry is drawn over (the canvas of k2 for k2, white for k3), each asked for the characters (bit 4); the rows of k3 are the characters the engine gives over white, which are not the ones it gives over black (the ink is the side away from the canvas)",
        s3 == "up" and canvas_of("k3") == 0xffffff and req_k2 and req_k2.bg == canvas_of("k2") and req_k3 and req_k3.bg == 0xffffff
          and ok3 and col3 == 0 and blk3 == 4 and ok3b and own3 and own3.blocks and dark3 and dark3.blocks and own3.blocks ~= dark3.blocks
          and #own3.blocks == 4,
        vim.inspect({ s3, canvas_of("k3"), req_k2 and req_k2.bg, req_k3 and req_k3.bg, ok3, col3, blk3, ok3b, own3 and own3.blocks, dark3 and dark3.blocks }))
  elseif which == "m" then
    -- the first picture of a session in a configuration of 3600 groups, with more pairs than the pool's share there
    local base = others(3600)
    local s1 = show("m1", distinct(1, 100, 70), "text")
    local g = Job.text_groups()
    local ok1, two1, cells1 = split("m1")
    chk("HLm1 the room is counted against the table as it is: a first picture of 7000 pairs with 3600 groups defined before it (the pool's share there is 6160) comes from the fixed set at once and no name of the pool is made for it",
        base == 3600 and s1 == "up" and pairs_of("m1") == 7000 and ok1 and cells1 == 7000 and g.made == 0 and names("JupynvimTx_") == 0 and g.cap == 6160,
        vim.inspect({ base, s1, pairs_of("m1"), ok1, two1, cells1, g, names("JupynvimTx_") }))
    -- The sections of this spec start the pool and the fixed set afresh (Job._reset_groups) in an editor whose
    -- table keeps every name made: the names of the fixed set the table holds are still counted, by the room
    -- and by the reserve of each new name of the pool.
    Job._reset_groups()
    local g2 = Job.text_groups()
    local s2 = show("m2", distinct(2, 77, 80), "text")
    local g3 = Job.text_groups()
    chk(("HLm2 with the pool and the fixed set started afresh in the same editor (%d names of the fixed set stay in Neovim's table) the pool's share is still 6160 slots, and a picture of 6160 pairs is taken in exact, its last name %d ids before the table's end"):format(g.fixed, Job.HL_MAX - g3.top),
        g.fixed > 50 and g2.fixed == 0 and g2.cap == 6160 and s2 == "up" and pairs_of("m2") == 6160 and exact("m2") and g3.made == 6160 and g3.cap == 6160
          and g3.top == 3600 + g.fixed + 6160 and Job.HL_MAX - g3.top == Job.HEADROOM + Job.SET_MAX - g.fixed and e849() == 0,
        vim.inspect({ g, g2, s2, pairs_of("m2"), exact("m2"), g3, e849() }))
  elseif which == "q" then
    -- an image is the first thing shown, other plugins then define 3600 groups, and text mode's first picture
    -- has more pairs than the pool's share of the table as it is by then
    local s0 = show("q0", fresh(40, 30))
    local base = others(3600)
    local s1 = show("q1", distinct(1, 100, 70), "text")
    local g = Job.text_groups()
    local ok1, _, cells1 = split("q1")
    chk("HLq1 the first picture of text mode counts its room against the table as it is then, also when an image's group was the pipeline's first name and other plugins made groups since: with 3600 groups by then a picture of 7000 pairs (the pool's share is 6160) comes from the fixed set at once and no name of the pool is made for it",
        s0 == "up" and base == 3600 and s1 == "up" and pairs_of("q1") == 7000 and ok1 and cells1 == 7000 and g.made == 0 and names("JupynvimTx_") == 0
          and g.cap == 6160 and vim.fn.hlID("JupynvimTf_000") == 3601,
        vim.inspect({ s0, base, s1, pairs_of("q1"), ok1, cells1, g, names("JupynvimTx_"), vim.fn.hlID("JupynvimTf_000") }))
  elseif which == "p" then
    -- the two sums of the table, against the spec's own
    local function cap(top, fixed, pool) return math.min(8192, pool + math.max(0, 20000 - 2048 - (8192 - fixed) - top)) end
    local bad = {}
    for _, top in ipairs({ 0, 1, 449, 1567, 1568, 1569, 3601, 9759, 9760, 9761, 9762, 12000, 13856, 17951, 17952, 17953, 19999, 20000 }) do
      for _, fixed in ipairs({ 0, 1, 2, 4096, 8191, 8192 }) do
        for _, pool in ipairs({ 0, 1, 3080, 6160, 8191, 8192 }) do
          if Job._pool_cap(top, fixed, pool) ~= cap(top, fixed, pool) then bad[#bad + 1] = ("%d,%d,%d"):format(top, fixed, pool) end
        end
      end
    end
    chk("HLp1 the pool's cap for what is known of the table (the highest id seen, the names of the fixed set and of the pool made) is the names it has plus the ids left above the headroom and the fixed set's share, never less than it has and never more than 8192, at 648 points",
        #bad == 0 and Job._pool_cap(3601, 1, 0) == 6160 and Job._pool_cap(10293, 401, 6160) == 6160 and Job._pool_cap(0, 0, 0) == 8192
          and Job._pool_cap(9761, 1, 0) == 0 and Job._pool_cap(9760, 1, 0) == 1 and Job._pool_cap(20000, 8192, 5) == 5,
        table.concat(bad, " "):sub(1, 400))
    chk("HLp2 what a new name must leave after it: nothing for a group graphics mode needs (an image's, an animation's), the headroom for a name of the fixed set, the headroom and what the fixed set may still need for a name of the pool",
        Job._reserve("img", 0) == 0 and Job._reserve("img", 8192) == 0 and Job._reserve("anim", 17) == 0 and Job._reserve("fixed", 0) == 2048
          and Job._reserve("fixed", 8192) == 2048 and Job._reserve("pool", 0) == 10240 and Job._reserve("pool", 1) == 10239 and Job._reserve("pool", 8192) == 2048
          and Job._reserve("another", 1) == 10239,
        vim.inspect({ Job._reserve("img", 0), Job._reserve("anim", 17), Job._reserve("fixed", 0), Job._reserve("pool", 1) }))
    -- (what a cell with no group shows is the engine's block character: its gate and its tones are held by
    -- blocks_gate and blocks_tone of image_pipeline.rs)
  elseif which == "z" then
    -- 3600 groups, the pool filled to its share, 500 groups of another plugin, a picture from the fixed set, then a lander
    local base = others(3600)
    local s1, s2 = show("z1", distinct(1, 77, 40), "text"), show("z2", distinct(2, 77, 40), "text")
    for i = 1, 500 do vim.api.nvim_set_hl(0, "SpecMeanwhile_" .. i, { fg = i }) end
    local s3 = show("z3", distinct(3, 20, 20), "text")
    local g3 = Job.text_groups()
    far.z1, far.z3 = true, true
    Image.sync_view()
    local s4 = show("z4", distinct(4, 60, 50), "text")
    local g4 = Job.text_groups()
    chk("HLz1 the pool keeps the names it has when other plugins make groups after it reached its share: with 3600 groups first, two pictures filling its 6160 slots and 500 groups made meanwhile, a picture of 3000 pairs takes the 3080 slots a far picture gives up and is drawn in its exact colours",
        base == 3600 and s1 == "up" and s2 == "up" and s3 == "up" and (split("z3")) and g3.cap == 6160 and s4 == "up" and exact("z4") and g4.cap == 6160
          and g4.made == 6160 and Job.text_room() == 80 and e849() == 0,
        vim.inspect({ base, s1, s2, s3, g3, s4, exact("z4"), g4, Job.text_room(), e849() }))
  elseif which == "x" then
    -- made answers with the table full: what text_rows makes of a cell no group is left for. The first
    -- picture made its groups before the table filled; the pool has no room, so the fixed set draws.
    local ch = tt.blockch
    local c1, c2, c3, c4 = 0xff0000, 0x0000ff, 0x00ff00, 0xffff00
    Job.TX_CAP = 0
    Job.text_rows({ text = true, cols = 1, rows = 1, runs = { { { 1, c1, c2, 196, 21 } } } })
    local n_fill = 0
    while n_fill < 30000 do
      n_fill = n_fill + 1
      if vim.api.nvim_get_hl_id_by_name("SpecFill_" .. n_fill) == 0 then break end
    end
    local held0 = Job.text_groups().held
    -- HLx1: a cell with no group and no characters in the answer
    local rows1, hold1, why1 = Job.text_rows({ text = true, cols = 4, rows = 1, runs = { { { 4, c3, c4, 46, 226 } } } })
    chk("HLx1 a cell no group is left for in an answer that holds no block characters: text_rows returns nil, nil and \"blocks\" and holds nothing",
        rows1 == nil and hold1 == nil and why1 == "blocks" and Job.text_groups().held == held0, vim.inspect({ rows1, hold1, why1, Job.text_groups() }))
    -- HLx2: every byte from 0 to 32 in a picture of 33 x 2 cells, in a run of its own on each row
    local b2 = {}
    for k = 0, 32 do b2[#b2 + 1] = string.char(k) end
    for k = 0, 32 do b2[#b2 + 1] = string.char((k * 7) % 33) end
    local res2 = { text = true, cols = 33, rows = 2, blocks = table.concat(b2), runs = { { { 33, c3, c4, 46, 226 } }, { { 33, c3, c4, 46, 226 } } } }
    local rows2, hold2 = Job.text_rows(res2)
    local want2 = { {}, {} }
    for k = 0, 32 do
      want2[1][#want2[1] + 1] = ch(k)
      want2[2][#want2[2] + 1] = ch((k * 7) % 33)
    end
    chk("HLx2 with the characters made (every byte from 0 to 32 in a picture of 33 x 2 cells) each cell with no group is the character of its byte of its own row, cells side by side are one chunk, and its group is Normal",
        rows2 and hold2 == nil and #rows2 == 2 and #rows2[1] == 1 and #rows2[2] == 1 and rows2[1][1][1] == table.concat(want2[1]) and rows2[2][1][1] == table.concat(want2[2])
          and rows2[1][1][2] == "Normal" and rows2[2][1][2] == "Normal" and want2[1][1] == " " and want2[1][33] == "\u{259f}" and want2[1][19] == "\u{2591}" and want2[1][20] == "\u{2592}",
        vim.inspect({ rows2, hold2 }))
    -- HLx3: a coloured run of 3, a refused run of 4, a coloured run of 2 on two rows: the refused cells are
    -- cells 4 to 7 of their row, so bytes 4 to 7 of it, and bytes cols + 4 to cols + 7 on row 2
    local b3 = {}
    for i = 0, 17 do b3[#b3 + 1] = string.char(1 + (i * 5) % 32) end
    local run3 = { { 3, c1, c2, 196, 21 }, { 4, c3, c4, 46, 226 }, { 2, c1, c2, 196, 21 } }
    local rows3 = Job.text_rows({ text = true, cols = 9, rows = 2, blocks = table.concat(b3), runs = { run3, run3 } })
    local ok3 = rows3 ~= nil and #rows3 == 2
    local detail3 = vim.inspect(rows3)
    for r = 1, 2 do
      local row = ok3 and rows3[r]
      local want = {}
      for c = 4, 7 do want[#want + 1] = ch(b3[(r - 1) * 9 + c]:byte()) end
      ok3 = ok3 and #row == 3
        and row[1][1] == Job.HALF:rep(3) and type(row[1][2]) == "table" and row[1][2][1] == "JupynvimTf_f00" and row[1][2][2] == "JupynvimTb_00f"
        and row[2][1] == table.concat(want) and row[2][2] == "Normal"
        and row[3][1] == Job.HALF:rep(2) and type(row[3][2]) == "table" and row[3][2][1] == "JupynvimTf_f00" and row[3][2][2] == "JupynvimTb_00f"
    end
    chk("HLx3 a row of a coloured run of 3 cells, a refused run of 4 and a coloured run of 2 (the names of the coloured ones made before the table filled): the refused cells are cells 4 to 7 of the row, so its bytes 4 to 7, on row 2 bytes cols + 4 to cols + 7, and the coloured runs keep their groups",
        ok3, detail3)
    -- HLx4: JIT2 read whole and cut short
    local function le16(n) return string.char(n % 256, math.floor(n / 256)) end
    local function jit2(cols, rows, blocks)
      local t = { "JIT2", le16(cols), le16(rows) }
      for _ = 1, rows do t[#t + 1] = le16(1) .. le16(cols) .. "\255\0\0" .. "\0\0\255" .. "\196\21" end
      return table.concat(t) .. blocks
    end
    local bytes4 = {}
    for i = 1, 12 do bytes4[i] = string.char((i * 3) % 33) end
    local whole = jit2(4, 3, table.concat(bytes4))
    local res4, err4 = Job._parse_prepare(whole)
    local cut, err_cut = Job._parse_prepare(whole:sub(1, -2))
    local res1 = Job._parse_prepare(("JIT1" .. le16(4) .. le16(1) .. le16(1) .. le16(4) .. "\255\0\0\0\0\255\196\21"))
    chk("HLx4 a JIT2 answer of 4 x 3 cells read whole gives its runs and a string of 12 characters bytes, cut one byte short it fails with the truncated message, and a JIT1 answer has none",
        res4 and err4 == nil and res4.cols == 4 and res4.rows == 3 and #res4.runs == 3 and res4.blocks == table.concat(bytes4) and #res4.blocks == res4.cols * res4.rows
          and cut == nil and err_cut == "image_job: a truncated text answer" and res1 and res1.blocks == nil and res1.cols == 4,
        vim.inspect({ res4 and res4.blocks, err4, cut, err_cut, res1 }))
    -- HLx5: a byte the engine never answers, and an answer shorter than its cells, are spaces and not an error
    local res5 = { text = true, cols = 5, rows = 1, blocks = string.char(1, 99, 255), runs = { { { 5, c3, c4, 46, 226 } } } }
    local rows5 = Job.text_rows(res5)
    chk("HLx5 a byte past 32 and the cells past a short answer are spaces: text_rows does not raise and keeps one chunk of Normal",
        rows5 and #rows5[1] == 1 and rows5[1][1][1] == ch(1) .. "   " .. " " and rows5[1][1][2] == "Normal", vim.inspect(rows5))
    Job.TX_CAP = 8192
  elseif which == "y17960" then
    -- 17,960 groups before the first picture: text mode may take no further id, and the characters of the engine
    -- draw every cell. A picture of plot.png's size in cells (64 x 24 at a 10 x 20 cell).
    Image._cell_override = { w = 10, h = 20 }; Image.read_cell()
    -- HLy3 first: the entry released while the second PREPARE runs (the table's state is not known before the
    -- first picture, so its first PREPARE carries no flag). The flagged answer is held back until the release.
    local outer, real_cancel = Job.prepare, Job.cancel
    local release_key, cancelled, delivered = "y3", {}, false
    Job.cancel = function(id) cancelled[#cancelled + 1] = id; return real_cancel(id) end
    Job.prepare = function(src, r, cb, o)
      if release_key and r.mode == "text" and bit.band(r.flags or 0, FLAG_BLOCKS) ~= 0 then
        local key = release_key
        release_key = nil
        local held_cb
        local id, why = outer(src, r, function(res, err) held_cb = function() cb(res, err) end end, o)
        vim.schedule(function()
          Image.release(key)
          -- (a job cancelled while it runs never answers; one that was done answers, and is dropped)
          wait(function() return held_cb ~= nil end, 1500)
          if held_cb then held_cb() end
          delivered = true
        end)
        return id, why
      end
      return outer(src, r, cb, o)
    end
    local n3, warn3 = #reqs, #warned
    local base = others(17960)
    Image.request("y3", PHOTO, opts_for({ mime = "image/png", renderer = "text", max_cols = 297, view = function() return "visible", 0 end }))
    Image.sync_view()
    local released = wait(function() return delivered end, 30000)
    vim.wait(200, function() return false end, 10)
    local id3 = reqs[n3 + 1] and reqs[n3 + 1].id
    local list3 = mine(id3, n3)
    chk("HLy3 an entry released while its second PREPARE runs (the one asked with bit 4) leaves no rows and no error: two PREPAREs, the second cancelled, the answer dropped when it arrives, nothing logged",
        base == 17960 and released and #list3 == 2 and not bit4(list3[1]) and bit4(list3[2]) and #cancelled >= 1 and Image.image_state("y3") == nil
          and Image.rows("y3", "") == nil and #warned == warn3 and e849() == 0,
        vim.inspect({ base, released, #list3, cancelled, Image.image_state("y3"), warned, e849() }))
    Job.prepare, Job.cancel = outer, real_cancel
    -- HLy1: the first picture: two PREPAREs, then the rows are the engine's characters
    Job._reset_groups()
    local n1 = #reqs
    local s1 = show("y1", PLOT, "text")
    local id1 = Image.image_id_of("y1")
    local list1 = mine(id1, n1)
    local res1 = tt.answers[id1]
    local own1 = list1[2] and engine_answer(list1[2])
    local ok1, why1 = rows_are("y1", res1)
    local ok1b, why1b = rows_are("y1", own1)
    local _, col1, blk1 = mixed("y1")
    chk(("HLy1 plot.png in text mode with 17,960 groups first: two PREPAREs, the first without bit 4 and the second with it, then up; every chunk is Normal and the rows equal, cell for cell, the characters of a flagged PREPARE of the same request made by the check itself (%d cells, none in colour)"):format(blk1),
        s1 == "up" and #list1 == 2 and not bit4(list1[1]) and bit4(list1[2]) and ok1 and ok1b and own1 and own1.blocks == res1.blocks and col1 == 0 and blk1 == 64 * 24
          and Image.rows("y1", "") and #Image.rows("y1", "") == 24,
        vim.inspect({ s1, #list1, ok1, why1, ok1b, why1b, col1, blk1 }))
    -- HLy2: the next picture takes one PREPARE, with bit 4 at once
    local n2 = #reqs
    local s2 = show("y2", PHOTO, "text")
    local id2 = Image.image_id_of("y2")
    local list2 = mine(id2, n2)
    local ok2, why2 = rows_are("y2", tt.answers[id2])
    local _, col2, blk2 = mixed("y2")
    chk("HLy2 a second picture (photo.jpg) is asked for once, with bit 4: the table's state is known by then, and its rows are the characters of its answer",
        s2 == "up" and #list2 == 1 and bit4(list2[1]) and ok2 and col2 == 0 and blk2 == 32 * 12 and select(2, pcall(Job.blocks_wanted)) == true, vim.inspect({ s2, #list2, ok2, why2, col2, blk2 }))
    -- HLy4: a stand-in that answers a flagged ask with no characters: the image fails with the reason, no loop
    local n4, warn0, strip = #reqs, #warned, true
    Job.prepare = function(src, r, cb, o)
      local flagged = r.mode == "text" and bit.band(r.flags or 0, FLAG_BLOCKS) ~= 0
      return outer(src, r, function(res, err)
        if flagged and strip and res and res.blocks then res.blocks = nil end
        cb(res, err)
      end, o)
    end
    Image.request("y4", fresh(50, 40), opts_for({ mime = "image/png", renderer = "text", max_cols = 297 }))
    Image.sync_view()
    local s4 = wait(function() local st = Image.image_state("y4"); return st == "up" or st == "failed" end, 20000) and Image.image_state("y4")
    vim.wait(500, function() return false end, 10)
    local list4 = {}
    for i = n4 + 1, #reqs do list4[#list4 + 1] = reqs[i] end
    local said = false
    for i = warn0 + 1, #warned do if warned[i]:find("the text answer holds no block characters", 1, true) then said = true end end
    chk("HLy4 a flagged answer that holds no characters fails the image with the reason in the log, after two PREPAREs in all (no loop)",
        s4 == "failed" and #list4 == 2 and said and bit4(list4[2]), vim.inspect({ s4, #list4, said, warned }))
    strip = false
    Job.prepare = outer
    -- HLy5: a real :colorscheme that keeps the canvas, then one that changes it
    local rtp = tmp .. "/rtp"
    vim.fn.mkdir(rtp .. "/colors", "p")
    local function scheme(name, bg, fg, background)
      local f = io.open(rtp .. "/colors/" .. name .. ".lua", "w")
      f:write(("vim.cmd('hi clear')\nvim.g.colors_name = '%s'\nvim.o.background = '%s'\nvim.api.nvim_set_hl(0, 'Normal', { fg = 0x%06x, bg = 0x%06x })\n"):format(name, background, fg, bg))
      f:close()
    end
    -- (the canvas the picture was drawn over, whatever Neovim's own colour scheme gave it)
    scheme("specsame", canvas_of("y1"), 0xe0e0e0, "dark")
    scheme("speclight", 0xfdf6e3, 0x202020, "light")
    vim.opt.runtimepath:append(rtp)
    local function sig(rows)
      local t = {}
      for r, row in ipairs(rows or {}) do
        local p = {}
        for k = 2, #row do p[#p + 1] = row[k][1] end
        t[r] = table.concat(p)
      end
      return t
    end
    local before = sig(Image.rows("y1", ""))
    local p0, nreq0 = R.stat.prepares, #reqs
    vim.cmd("colorscheme specsame")
    Image.sync_view()
    vim.wait(800, function() return false end, 10)
    local after = sig(Image.rows("y1", ""))
    local same = #after == 24 and #before == 24
    for r = 1, 24 do same = same and after[r] == before[r] end
    local p1 = R.stat.prepares
    local kept_reqs = {}
    for i = nreq0 + 1, #reqs do kept_reqs[#kept_reqs + 1] = ("id %s flags %s bg %06x"):format(tostring(reqs[i].id), tostring(reqs[i].flags), reqs[i].bg or 0) end
    local n5 = #reqs
    vim.cmd("colorscheme speclight")
    Image.sync_view()
    local lit = wait(function() local st = Image.image_state("y1"); return st == "up" and canvas_of("y1") == 0xfdf6e3 end, 20000)
    vim.wait(300, function() return false end, 10)
    local id5 = Image.image_id_of("y1")
    local list5 = mine(id5, n5)
    local last5 = list5[#list5]
    local res5 = tt.answers[id5]
    local own5 = last5 and engine_answer(last5, 0xfdf6e3)
    local ok5, why5 = rows_are("y1", res5)
    local ok5b = rows_are("y1", own5)
    chk("HLy5 a real :colorscheme that keeps the canvas adds no PREPARE and leaves the rows as they were; one that changes it to a light canvas takes one PREPARE with bit 4 whose rows are the engine's characters over the new canvas (not the old ones)",
        p1 == p0 and same and lit and #list5 >= 1 and bit4(last5) and last5.bg == 0xfdf6e3 and ok5 and ok5b and own5 and own5.blocks == res5.blocks
          and res5.blocks ~= res1.blocks,
        vim.inspect({ p0, p1, same, lit, #list5, last5 and last5.bg, ok5, why5, ok5b, kept_reqs }))
    -- HLy6: text_rows of 160 x 60 cells, every cell from the characters, under one 60 Hz frame
    local cols6, rows6 = 160, 60
    local runs6, bytes6 = {}, {}
    for r = 1, rows6 do
      local row = {}
      for c = 1, cols6 do
        local k = (r - 1) * cols6 + c
        row[c] = { 1, (k * 2654435761) % 0x1000000, (k * 40503) % 0x1000000, 16 + k % 200, 16 + (k * 7) % 200 }
        bytes6[k] = string.char((k * 7) % 33)
      end
      runs6[r] = row
    end
    local res6 = { text = true, cols = cols6, rows = rows6, runs = runs6, blocks = table.concat(bytes6) }
    local times = {}
    local rows_made
    for i = 1, 15 do
      local t0 = vim.uv.hrtime()
      rows_made = Job.text_rows(res6)
      times[i] = (vim.uv.hrtime() - t0) / 1e6
    end
    table.sort(times)
    local load1, load5 = vim.uv.loadavg()
    io.write(("perf HLy6: text_rows of %d x %d cells, every cell from the characters: median %.2f ms, slowest %.2f ms of 15; load average %.1f (1 min) %.1f (5 min), nvim %s\n"):format(
      cols6, rows6, times[8], times[15], load1, load5, tostring(vim.version())))
    local expect6 = {}
    for k = 1, cols6 do expect6[k] = tt.blockch(((k) * 7) % 33) end
    chk("HLy6b text_rows of an answer of 160 x 60 cells, every cell from its characters, makes the rows of those characters",
        rows_made and #rows_made == rows6 and #rows_made[1] == 1 and rows_made[1][1][1] == table.concat(expect6))
    fx.T.check(chk, "HLy6 text_rows of an answer of 160 x 60 cells, every cell from its characters, takes under 16 ms (one 60 Hz frame; median of 15)",
        times[8] < 16, ("median %.2f ms"):format(times[8]))
  elseif which == "y17900" then
    -- 17,900 groups before the first picture: the fixed set makes 52 names, the cells whose colours have names show them (at 16
    -- steps a channel), every other cell the character of its byte
    Image._cell_override = { w = 10, h = 20 }; Image.read_cell()
    local base = others(17900)
    local s7 = show("y7", PHOTO, "text")
    local id7 = Image.image_id_of("y7")
    local list7 = {}
    for _, rq in ipairs(reqs) do if rq.id == id7 then list7[#list7 + 1] = rq end end
    local ok7, col7, blk7, ink7 = mixed("y7")
    local res7 = tt.answers[id7]
    local g = Job.text_groups()
    chk(("HLy7 photo.jpg with 17,900 groups first (the fixed set makes 52 names): the %d cells that got groups show their colours at 16 steps (read with nvim_get_hl), the other %d the character of their byte (%d of them not a space), no cell a space where its byte is not 0; two PREPAREs"):format(col7, blk7, ink7),
        base == 17900 and s7 == "up" and ok7 and col7 > 0 and blk7 > 0 and col7 + blk7 == 32 * 12 and ink7 > 0 and g.fixed == 52 and #list7 == 2
          and bit.band(list7[1].flags or 0, FLAG_BLOCKS) == 0 and bit.band(list7[2].flags or 0, FLAG_BLOCKS) ~= 0 and res7 and res7.blocks and #res7.blocks == 32 * 12,
        vim.inspect({ base, s7, ok7, col7, blk7, ink7, g, #list7 }))
  else
    chk("a known case", false, tostring(which))
  end
  Log.warn = real_warn
end

if vim.env.JNV_IMAGE_GROUPS_CASE then
  local which = vim.env.JNV_IMAGE_GROUPS_CASE
  local ok, err = xpcall(groups_case, debug.traceback, which)
  if not ok then chk("the case runs to its end", false, tostring(err)) end
  io.write(("GROUPS CASE %s DONE fails=%d\n"):format(which, fails))
  vim.cmd(fails == 0 and "qa!" or "cquit 1")
end

-- ══ A. the size of an image (D4) ═════════════════════════════════════════
do
  fresh_state()
  Image._cell_override = { w = 13, h = 33 }; Image.read_cell()
  local box = Image.request("a1", PLOT, opts_for({ mime = "image/png" }))
  chk("A1 a 640 x 480 PNG at a 13 x 33 cell is 50 x 15 cells, 640 x 480 px (its own size, nothing cut)",
      box and box.cols == 50 and box.rows == 15 and box.disp_w == 640 and box.disp_h == 480, vim.inspect(box))
  J.config.image_rows = 5
  box = Image.request("a1", PLOT, opts_for({ mime = "image/png" }))
  chk("A2 image_rows = 5 caps it to 5 rows: 220 x 165 px, 17 x 5 cells, aspect kept",
      box and box.rows == 5 and box.cols == 17 and box.disp_h == 165 and box.disp_w == 220, vim.inspect(box))
  J.config.image_rows = nil
  J.config.image_cols = 10
  box = Image.request("a1", PLOT, opts_for({ mime = "image/png" }))
  chk("A3 image_cols = 10 caps it to 10 columns: 130 px wide", box and box.cols == 10 and box.disp_w == 130, vim.inspect(box))
  J.config.image_cols = nil
  box = Image.request("a1", PLOT, opts_for({ mime = "image/png", max_cols = 20 }))
  chk("A4 the window's room (max_cols 20) scales it down to 260 px, 20 columns",
      box and box.cols == 20 and box.disp_w == 260, vim.inspect(box))
  box = Image.request("a1", PLOT, opts_for({ mime = "image/png", meta = { width = 320, height = 240 } }))
  chk("A5 an output that says 320 x 240 is shown at 320 x 240 px: 25 x 8 cells",
      box and box.disp_w == 320 and box.disp_h == 240 and box.cols == 25 and box.rows == 8, vim.inspect(box))
  box = Image.request("a1", PLOT, opts_for({ mime = "image/png", meta = { width = 320 } }))
  chk("A6 one given: the other follows the aspect: 320 x 240", box and box.disp_w == 320 and box.disp_h == 240, vim.inspect(box))
  local f = Image.fit({ w = 100, h = 50 }, nil, { w = 10, h = 20 }, 80, 1, {})
  chk("A7 Image.fit: 100 x 50 px at a 10 x 20 cell is 10 x 3 cells, never scaled up beyond its size",
      f.disp_w == 100 and f.disp_h == 50 and f.cols == 10 and f.rows == 3, vim.inspect(f))
  f = Image.fit({ w = 10000, h = 100 }, nil, { w = 10, h = 20 }, 400, 1, {})
  chk("A8 never wider than 297 cells", f.cols == 297 and f.disp_w == 2970, vim.inspect(f))
  Image.release("a1")
  -- the same bytes asked for again with other metadata and nothing else
  -- changed (display(Image(data, width=200)) run again with width=400)
  local b200 = Image.request("a9", PLOT, opts_for({ mime = "image/png", meta = { width = 200 } }))
  local w200 = b200 and b200.disp_w
  local b400 = Image.request("a9", PLOT, opts_for({ mime = "image/png", meta = { width = 400 } }))
  chk("A9 the same bytes asked for again with another width in the metadata are sized again: 200 px, then 400 px",
      w200 == 200 and b400 and b400.disp_w == 400 and Image.box("a9").disp_w == 400, tostring(w200) .. " " .. vim.inspect(b400))
  Image.release("a9")
  -- a header that cannot be given a box fails that entry and nothing else
  local real_fit = Image.fit
  Image.fit = function() error("spec: no box") end
  local okr, boxr = pcall(Image.request, "a10", fresh(), opts_for({ mime = "image/png" }))
  Image.fit = real_fit
  local b10 = Image.request("a10", fresh(), opts_for({ mime = "image/png" }))
  chk("A10 an error while an image's header is taken in fails that entry: request does not raise, there is no box, and the next image of the key is sized",
      okr and boxr == nil and b10 ~= nil and b10.cols == 13, tostring(okr) .. " " .. vim.inspect(boxr) .. " " .. vim.inspect(b10))
  Image.release("a10")
end

-- ══ B. the medium and what goes out (D6) ═════════════════════════════════
do
  fresh_state()
  Image.set_medium(nil)
  -- the name of each question's object, as the library made it
  -- (the question of shared memory, the first step, and the question of a file, the second: B follows the first,
  -- section Z both)
  local real_q = Job.query
  local qnames = {}
  Job.query = function(qid, wrap, medium, quiet)
    local name, esc = real_q(qid, wrap, medium, quiet)
    if medium == nil or medium == "shm" then qnames[#qnames + 1] = name end
    return name, esc
  end
  local decodes, real_decode = 0, vim.base64.decode
  vim.base64.decode = function(...) decodes = decodes + 1; return real_decode(...) end
  local clock = 1000
  local real_now = Image._now_ms
  Image._now_ms = function() return clock end
  Image._stat_ms = 10
  reset()
  Image.request("b1", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  -- the terminal reads shared memory and answers OK: shm (the stand-in
  -- terminal decodes the names with the base64_decode it took before this
  -- count began, so every decode counted is the editor's, up to `up`)
  chk("B1 the first upload waits for the terminal's answer to the medium question",
      wait(function() return Image.medium() == "shm" end, 4000), tostring(Image.medium()))
  -- (adapted for the three-step question, Z1 and Z3: both a=q go out in one write, shared memory first)
  -- (adapted for the direct question, QD1: the third step, a=q with t=d, goes out in the same write)
  chk("B2 it asked once: XTVERSION, then the three questions in one write (a=q of 3 bytes of shared memory, a=q of a 3-byte file, a=q of a pixel sent direct)",
      #term.queries == 3 and count_out("a=q") == 1 and term.qmedia[1] == "s" and term.qmedia[2] == "t" and term.qmedia[3] == "d", vim.inspect(term.qmedia))
  -- an editor that is not handed the terminal's APC answers (Neovim 0.11) asks quietly: an answer it cannot read
  -- would be typed into the buffer as keys; one that is handed them (0.12) asks for them
  local quiet_want = not Image._apc_answers
  chk("B2b the questions ask for no answer exactly where the editor is handed none (q=2: " .. tostring(quiet_want) .. ")",
      #term.qquiet == 3 and term.qquiet[1] == quiet_want and term.qquiet[2] == quiet_want and term.qquiet[3] == quiet_want, vim.inspect(term.qquiet))
  chk("B3 after OK the image is up", up("b1"))
  vim.base64.decode = real_decode
  local up_writes = {}
  for _, s in ipairs(ui_out) do if s:find("a=t,", 1, true) then up_writes[#up_writes + 1] = s end end
  chk("B4 one nvim_ui_send of under 200 bytes carries it, with t=s", #up_writes == 1 and #up_writes[1] < 200 and up_writes[1]:find("t=s", 1, true) ~= nil,
      vim.inspect(#up_writes) .. " " .. (up_writes[1] and #up_writes[1] or 0))
  chk("B5 no base64 decode on the way from request to up, the stat of the dead object, no process",
      decodes == 0, decodes .. " decodes")
  local img = Image._placements["b1"]
  local seen = term.images[img and img.image_id or 0]
  chk("B6 the terminal read 640 x 495 pixels (50 x 15 cells of 13 x 33) from the object",
      seen and seen.w == 650 and seen.h == 495 and #seen.bytes == 650 * 495 * 4, seen and (seen.w .. "x" .. seen.h .. " " .. #seen.bytes) or "none")
  Image.release("b1")

  -- an error answer: direct
  fresh_state(); Image.set_medium(nil)
  term.shm, term.file = false, false      -- (reads neither: section Z has the terminal that reads files)
  Image._now_ms = function() return clock end
  reset()
  Image.request("b2", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  -- (the scripted terminal answers the direct question, QD1: it reads neither shared memory nor files, and takes direct)
  chk("B7 an EINVAL answer means direct", wait(function() return Image.medium() == "direct" end, 4000), tostring(Image.medium()))
  chk("B8 the image goes up in zlib chunks (o=z), 4096 bytes at most per APC",
      up("b2") and term.direct >= 1 and count_out("o=z") >= 1, tostring(term.direct))
  local biggest = 0
  for _, s in ipairs(ui_out) do for body in s:gmatch(";([^\27]*)\27\\") do biggest = math.max(biggest, #body) end end
  chk("B9 no payload is over 4096 bytes", biggest > 0 and biggest <= 4096, tostring(biggest))
  Image.release("b2")

  -- no answer at all: the object still exists at 1500 ms: direct, and the object is unlinked
  fresh_state(); Image.set_medium(nil)
  term.reads, term.answer_q = false, false
  Image._now_ms = function() return clock end
  reset()
  qnames = {}
  Image.request("b3", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return #qnames >= 1 end, 2000)
  local q3 = qnames[1]
  local there3 = q3 ~= nil and Job.shm_stat({ q3 }) == 1
  clock = clock + 1000
  vim.wait(60)
  chk("B10 at 1000 ms with the object there it is still asked", Image.medium() == nil, tostring(Image.medium()))
  clock = clock + 600
  -- (proposal: "No answer within the timeout means no graphics: text mode"; QD4)
  chk("B11 at 1500 ms with the object present and no answer to any question: no graphics, text mode, no medium",
      wait(function() return fx.graphics() == false end, 4000) and Image.medium() == nil, tostring(fx.graphics()) .. " " .. tostring(Image.medium()))
  Image.request("b3", PLOT, opts_for({ mime = "image/png" }))      -- (the notebook asks again, as text now)
  Image.sync_view()
  chk("B12 and the question's object, there until then, is unlinked, the picture comes up as text", up("b3") and there3 and Job.shm_stat({ q3 }) == 0
      and count_out("a=t") == 0, tostring(q3) .. " there before: " .. tostring(there3))
  if q3 then pcall(Job.unlink, { q3 }) end
  Image.release("b3")
  Image._now_ms = real_now
  Image._stat_ms = 50
  term.reads, term.answer_q = true, true

  -- D13: XTVERSION goes right before the query; our query's answer with no XTVERSION answer
  -- before it says this terminal answers no markers (answers come in order): none is waited for
  fresh_state(); Image.set_medium(nil)
  term.xtv = false
  Image._mark_off, Image._mark_seen = false, false
  reset()
  Image.request("b4", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("B13 the marker (XTVERSION) is written before the query", wait(function() return count_out("a=q") >= 1 end, 4000)
      and (function()
        for i, w in ipairs(ui_out) do
          if w:find("a=q", 1, true) then return i > 1 and ui_out[i - 1] == "\27[>q" end
        end
      end)(), vim.inspect(ui_out):sub(1, 200))
  chk("B14 an OK to the query with no XTVERSION answer before it turns the markers off", wait(function() return Image.medium() == "shm" end, 4000)
      and Image._mark_off == true, tostring(Image._mark_off))
  term.xtv = nil
  Image._mark_off, Image._mark_seen = false, true
  up("b4")
  Image.release("b4")

  -- a question cancelled before its answer (Image.set_medium, or a terminal
  -- attaching during it) leaves no object behind, here or on a server
  for _, how in ipairs({ "set_medium", "UIEnter" }) do
    fresh_state(); Image.set_medium(nil)
    term.reads, term.answer_q = false, false
    qnames = {}
    Image.request("b5", PLOT, opts_for({ mime = "image/png" }))
    Image.sync_view()
    wait(function() return #qnames >= 1 end, 2000)
    local q1 = qnames[1]
    local there = q1 ~= nil and Job.shm_stat({ q1 }) == 1
    if how == "set_medium" then Image.set_medium(nil) else vim.api.nvim_exec_autocmds("UIEnter", {}) end
    chk(("B15 a medium question cancelled by %s leaves no object behind"):format(how), there and Job.shm_stat({ q1 }) == 0,
        tostring(q1) .. " " .. tostring(there))
    Image.release("b5")
    Image.set_medium("shm")
    for _, n in ipairs(qnames) do pcall(Job.unlink, { n }) end
  end
  term.reads, term.answer_q = true, true
  -- a terminal that reads the question's object and answers OK but leaves the
  -- object where it is: the question is over, so the editor removes it
  fresh_state(); Image.set_medium(nil)
  term.keep_q = true
  qnames = {}
  Image.request("b6", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  local shm6 = wait(function() return Image.medium() == "shm" end, 4000)
  chk("B16 a question answered OK by a terminal that left its object: the editor unlinks it",
      shm6 and #qnames == 1 and Job.shm_stat({ qnames[1] }) == 0, tostring(Image.medium()) .. " " .. tostring(qnames[1]))
  for _, n in ipairs(qnames) do pcall(Job.unlink, { n }) end
  term.keep_q = nil
  up("b6")
  Image.release("b6")
  Job.query = real_q
end

-- ══ C. equal bytes upload once ═══════════════════════════════════════════
do
  fresh_state()
  local p0 = R.stat.prepares
  local src = fresh()
  Image.request("c1", src, opts_for({ mime = "image/png" }))
  Image.request("c2", src, opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("C1 two keys with the same bytes at the same size are one image", up("c1") and up("c2")
      and Image._placements.c1 == Image._placements.c2, "")
  chk("C2 one PREPARE, one transmit", R.stat.prepares - p0 == 1 and count_out("a=t,") == 1, (R.stat.prepares - p0) .. " " .. count_out("a=t,"))
  local id = Image._placements.c1.image_id
  Image.release("c1")
  local d0 = count_out("a=d,d=I,i=" .. id)
  chk("C3 releasing one key keeps the image for the other", Image.image_state("c2") == "up" and d0 == 0)
  Image.release("c2")
  chk("C4 releasing the last frees it in the terminal: a=d,d=I,i=<id>", wait(function() return count_out("a=d,d=I,i=" .. id) == 1 end, 1000))
  -- a different size is another image
  Image.request("c3", src, opts_for({ mime = "image/png" }))
  Image.request("c4", src, opts_for({ mime = "image/png", max_cols = 5 }))
  chk("C5 the same bytes at another size are another image", Image._placements.c3 ~= Image._placements.c4)
  Image.release("c3"); Image.release("c4")
end

-- ══ D. lazy loading: visible and near (D11) ══════════════════════════════
do
  fresh_state()
  local views = {}
  local srcs = {}
  for i = 1, 40 do srcs[i] = fresh(160, 120) end
  local first_view = 3
  local function view_for(i)
    return function()
      local d = i - first_view
      if d >= 0 and d < 3 then return "visible" end
      if (d >= 3 and d < 5) or (d < 0 and d >= -2) then return "near" end
      return "far"
    end
  end
  local p0 = R.stat.prepares
  for i = 1, 40 do Image.request("d" .. i, srcs[i], opts_for({ mime = "image/png", view = view_for(i) })) end
  local order = {}
  Image.sync_view()
  -- (what is in view first, the near ones once those have landed: G6)
  chk("D1a 40 entries: the 3 in view are prepared at once, the near ones are not yet", R.stat.prepares - p0 == 3, tostring(R.stat.prepares - p0))
  wait(function() return R.stat.prepares - p0 >= 7 end, 5000)
  vim.wait(100)
  chk("D1 40 entries: 3 visible and 4 near are prepared, 7 PREPAREs", R.stat.prepares - p0 == 7, tostring(R.stat.prepares - p0))
  for i = 1, 3 do if not up("d" .. i) then break end end
  chk("D2 the visible ones come up", Image.image_state("d1") == "up" and Image.image_state("d3") == "up")
  chk("D3 the rest wait as sized, with their rows blank", Image.image_state("d20") == "sized"
      and #Image.rows("d20", "  ") == Image.box("d20").rows)
  local p1 = R.stat.prepares
  Image.sync_view()
  chk("D4 asking again prepares nothing new", R.stat.prepares == p1)
  first_view = 10
  Image.sync_view()
  chk("D5 scrolling prepares the 7 that moved into view or near it", wait(function() return Image.image_state("d10") == "up" end, 5000)
      and wait(function() return R.stat.prepares - p1 >= 7 end, 5000) and (vim.wait(100) or true) and R.stat.prepares - p1 == 7,
      tostring(R.stat.prepares - p1))
  for i = 1, 40 do Image.release("d" .. i) end
end

-- ══ E. the terminal's storage (D11) ══════════════════════════════════════
do
  fresh_state()
  -- every image is 160 x 120 px at 13 x 33: 13 x 4 cells, a canvas of 169 x 132 px
  local canvas = 13 * 13 * 4 * 33 * 4
  Image._storage_override = math.floor(canvas * 3 / 0.8) + 10     -- a budget for 3 canvases
  local srcs = {}
  for i = 1, 6 do srcs[i] = fresh(160, 120) end
  local first = 1
  local function view_for(i)
    return function()
      local d = i - first
      if d >= 0 and d < 2 then return "visible" end
      if d >= 2 and d < 4 then return "near" end
      return "far"
    end
  end
  -- e1's worker is the slow one: e1 lands after e2 and e3. Which image goes
  -- when room is needed must not depend on that.
  local real_prep = Job.prepare
  Job.prepare = function(src, r, cb, o)
    if src ~= srcs[1] then return real_prep(src, r, cb, o) end
    return real_prep(src, r, function(res, err) vim.defer_fn(function() cb(res, err) end, 150) end, o)
  end
  for i = 1, 6 do Image.request("e" .. i, srcs[i], opts_for({ mime = "image/png", view = view_for(i) })) end
  Image.sync_view()
  wait(function() return Image.image_state("e1") == "up" and Image.image_state("e2") == "up" and Image.image_state("e3") == "up" end, 8000)
  vim.wait(100)
  local ups = 0
  for i = 1, 6 do if Image.image_state("e" .. i) == "up" then ups = ups + 1 end end
  chk("E1 with a budget for 3 images no more than 3 are in the terminal", ups <= 3, tostring(ups))
  local old_id = Image._placements.e1.image_id
  reset()
  first = 4                                    -- e4, e5 visible; e6 near; e1 to e3 far
  Image.sync_view()
  wait(function() return Image.image_state("e4") == "up" and Image.image_state("e5") == "up" end, 8000)
  chk("E2 scrolling away frees far images, of those unseen equally long the first by key, whichever landed first: e1 (a=d,d=I,i=<its id>)",
      wait(function() return count_out(("a=d,d=I,i=%d"):format(old_id)) >= 1 end, 3000)
        and Image.image_state("e1") == "sized" and Image.image_state("e2") == "sized" and Image.image_state("e3") == "up",
      ("e1 %s e2 %s e3 %s"):format(tostring(Image.image_state("e1")), tostring(Image.image_state("e2")), tostring(Image.image_state("e3"))))
  chk("E3 its rows go blank", Image.rows("e1", "")[1][2] == nil)
  local n_ev = R.stat.evictions
  chk("E4 the eviction is counted", n_ev >= 1, tostring(n_ev))
  chk("E5 never an image in view: the visible ones stay up", Image.image_state("e4") == "up" and Image.image_state("e5") == "up")
  first = 1
  Image.sync_view()
  chk("E6 scrolling back prepares it again", wait(function() return Image.image_state("e1") == "up" end, 8000))
  chk("E7 the terminal holds at most 3 canvases after all that", R.used <= canvas * 3 + 10, tostring(R.used))
  for i = 1, 6 do Image.release("e" .. i) end
  Job.prepare = real_prep
  -- what one look at the window starts fits the budget too: the visible
  -- images it starts count before any near one is let in (room for 3: of 2
  -- visible and 2 near, 3 PREPAREs, and nothing to free when they are up)
  fresh_state()
  Image._storage_override = math.floor(canvas * 3 / 0.8) + 10
  local e8 = {}
  for i = 1, 4 do e8[i] = fresh(160, 120) end
  local p8, ev8 = R.stat.prepares, R.stat.evictions
  for i = 1, 4 do
    Image.request("e8_" .. i, e8[i], opts_for({ mime = "image/png", view = function() return i <= 2 and "visible" or "near" end }))
  end
  Image.sync_view()
  -- (the 2 in view first: the near ones start when those have landed, and the budget holds for one of them)
  local started_first = R.stat.prepares - p8
  wait(function() return Image.image_state("e8_1") == "up" and Image.image_state("e8_2") == "up" and Image.image_state("e8_3") == "up" end, 8000)
  vim.wait(300)
  local started = R.stat.prepares - p8
  Image.sync_view()
  vim.wait(100)
  chk("E8 one sync_view starts no more than the budget holds: with room for 3, of 2 visible and 2 near, 3 PREPAREs and no eviction after",
      started_first == 2 and started == 3 and R.stat.prepares - p8 == 3 and R.stat.evictions == ev8 and Image.image_state("e8_4") == "sized",
      ("%d PREPAREs, %d evictions, e8_4 %s"):format(started, R.stat.evictions - ev8, tostring(Image.image_state("e8_4"))))
  for i = 1, 4 do Image.release("e8_" .. i) end
  -- with room for one of the images near the window only, the nearest one is
  -- prepared, whatever order they were asked for in (three rounds)
  local nearest_ok, got9 = true, {}
  for round = 1, 3 do
    fresh_state()
    Image._storage_override = math.floor(canvas * 2 / 0.8) + 10      -- the one in view and one more
    local want = ({ 6, 2, 8 })[round]
    for i = 0, 9 do
      local dist = (i == want) and 1 or (2 + (i * 7 + round) % 9)
      Image.request("e9_" .. i, fresh(160, 120), opts_for({ mime = "image/png", view = function()
        if i == 1 then return "visible", 0 end
        if i == 0 then return "near" end        -- (one that does not say how far: after those that do)
        return "near", dist
      end }))
    end
    Image.sync_view()
    wait(function() return Image.image_state("e9_1") == "up" and Image.image_state("e9_" .. want) == "up" end, 8000)
    vim.wait(100)
    local came = {}
    for i = 0, 9 do if i ~= 1 and Image.image_state("e9_" .. i) ~= "sized" then came[#came + 1] = i end end
    got9[round] = table.concat(came, ",")
    if not (#came == 1 and came[1] == want) then nearest_ok = false end
    for i = 0, 9 do Image.release("e9_" .. i) end
  end
  chk("E9 with room for one of nine images near the window, the nearest is the one prepared (e9_6, then e9_2, then e9_8), never the one that says no distance",
      nearest_ok, table.concat(got9, " | "))
  -- of far images unseen equally long, the farthest from the window goes first
  fresh_state()
  Image._storage_override = math.floor(canvas * 4 / 0.8) + 10
  local away10, dist10 = false, { 5, 9, 2 }                 -- (key order is not distance order)
  -- (the two that are to go land last, so the order of landing would keep them)
  local src10 = { fresh(160, 120), fresh(160, 120), fresh(160, 120), fresh(160, 120) }
  local real_prep10 = Job.prepare
  Job.prepare = function(src, r, cb, o)
    if src ~= src10[2] and src ~= src10[4] then return real_prep10(src, r, cb, o) end
    return real_prep10(src, r, function(res, err) vim.defer_fn(function() cb(res, err) end, src == src10[4] and 150 or 250) end, o)
  end
  for i = 1, 4 do
    Image.request("e10_" .. i, src10[i], opts_for({ mime = "image/png", view = function()
      if away10 then return "far", dist10[i] end            -- (e10_4 says no distance: a notebook no window shows)
      return "visible", 0
    end }))
  end
  Image.sync_view()
  wait(function()
    for i = 1, 4 do if Image.image_state("e10_" .. i) ~= "up" then return false end end
    return true
  end, 8000)
  vim.wait(100)
  Job.prepare = real_prep10
  away10 = true
  local function states10()
    local t = {}
    for i = 1, 4 do t[i] = tostring(Image.image_state("e10_" .. i)) end
    return table.concat(t, " ")
  end
  Image.request("e10_5", fresh(160, 120), opts_for({ mime = "image/png", view = function() return "visible", 0 end }))
  Image.sync_view()
  wait(function() return Image.image_state("e10_5") == "up" end, 8000)
  local first10 = states10()
  Image.request("e10_6", fresh(160, 120), opts_for({ mime = "image/png", view = function() return "visible", 0 end }))
  Image.sync_view()
  wait(function() return Image.image_state("e10_6") == "up" end, 8000)
  chk("E10 of four far images unseen equally long, the farthest from the window makes room first: the one that says no distance (e10_4), then e10_2 (9 lines away); e10_1 and e10_3 stay",
      first10 == "up up up sized" and states10() == "up sized up sized", first10 .. " | " .. states10())
  for i = 1, 6 do Image.release("e10_" .. i) end
  -- An image that lands holding more than its box's canvas (without the
  -- library a PNG goes up as it is: 320 x 240 px shown in a box of 13 x 4
  -- cells) takes the terminal over its budget: the images out of view go at
  -- once, not at the next look at the window.
  fresh_state()
  Image._native_off = true
  local small, big = { fresh(160, 120), fresh(160, 120) }, fresh(320, 240)
  local b64_small, b64_big = #vim.base64.encode(small[1]), #vim.base64.encode(big)
  Image._storage_override = math.floor((2 * b64_small + canvas) / 0.8) + 10
  local away11 = false
  for i = 1, 2 do
    Image.request("e11_" .. i, small[i], opts_for({ mime = "image/png", view = function() return away11 and "far" or "visible" end }))
  end
  Image.sync_view()
  local up11 = Image.image_state("e11_1") == "up" and Image.image_state("e11_2") == "up"
  away11 = true
  local ev11 = R.stat.evictions
  Image.request("e11_3", big, opts_for({ mime = "image/png", max_cols = 13, view = function() return "visible" end }))
  Image.sync_view()
  chk("E11 an image that lands holding more than its box's canvas takes the terminal over its budget: the two out of view go at once",
      up11 and b64_big > canvas and Image.image_state("e11_3") == "up" and R.stat.evictions == ev11 + 2
        and Image.image_state("e11_1") == "sized" and Image.image_state("e11_2") == "sized",
      ("up before %s, %d > %d, e11_3 %s, %d evictions"):format(tostring(up11), b64_big, canvas, tostring(Image.image_state("e11_3")), R.stat.evictions - ev11))
  for i = 1, 3 do Image.release("e11_" .. i) end
  Image._native_off = false
  -- an image two outputs show is as near the window as the nearer of the two
  fresh_state()
  Image._storage_override = math.floor(canvas * 2 / 0.8) + 10      -- the one in view and one more
  local d12, same12 = {}, fresh(160, 120)
  Image.request("e12_v", fresh(160, 120), opts_for({ mime = "image/png", view = function() return "visible", 0 end }))
  Image.request("e12_a", same12, opts_for({ mime = "image/png", view = function() return "near", d12.a end }))
  Image.request("e12_b", same12, opts_for({ mime = "image/png", view = function() return "near", d12.b end }))
  Image.request("e12_y", fresh(160, 120), opts_for({ mime = "image/png", view = function() return "near", 4 end }))
  -- (the key the registry is walked to first says 9 lines, the other 1: the first answer alone would put the image last)
  local first12
  for key in pairs(R.entries) do
    if key == "e12_a" or key == "e12_b" then first12 = key; break end
  end
  d12.a, d12.b = (first12 == "e12_a") and 9 or 1, (first12 == "e12_b") and 9 or 1
  Image.sync_view()
  wait(function() return Image.image_state("e12_v") == "up" and (Image.image_state("e12_a") == "up" or Image.image_state("e12_y") == "up") end, 8000)
  vim.wait(100)
  chk("E12 an image two outputs show is as near as the nearer of them: 1 line away through one key and 9 through the other, it is prepared before an image 4 lines away when there is room for one",
      first12 ~= nil and Image._placements.e12_a ~= nil and Image._placements.e12_a == Image._placements.e12_b
        and Image.image_state("e12_a") == "up" and Image.image_state("e12_y") == "sized",
      ("first key %s, e12_a %s, e12_y %s"):format(tostring(first12), tostring(Image.image_state("e12_a")), tostring(Image.image_state("e12_y"))))
  for _, k in ipairs({ "e12_v", "e12_a", "e12_b", "e12_y" }) do Image.release(k) end
  -- of two images far from the window the one unseen for longer goes first, whichever was made first
  fresh_state()
  Image._storage_override = math.floor(canvas * 3 / 0.8) + 10      -- room for 3
  local clock13, real_now13 = 100000, Image._now_ms
  Image._now_ms = function() return clock13 end
  local where13 = { a = "visible", b = "visible" }
  local function v13(k) return function() return where13[k], where13[k] == "far" and 50 or 0 end end
  Image.request("e13_a", fresh(160, 120), opts_for({ mime = "image/png", view = v13("a") }))
  Image.sync_view(); up("e13_a")
  clock13 = clock13 + 1000
  Image.request("e13_b", fresh(160, 120), opts_for({ mime = "image/png", view = v13("b") }))
  Image.sync_view(); up("e13_b")
  clock13 = clock13 + 1000
  where13.a, where13.b = "far", "far"              -- both scrolled away
  Image.sync_view()
  clock13 = clock13 + 1000
  where13.a = "visible"                            -- back at a for a moment
  Image.sync_view()
  clock13 = clock13 + 1000
  where13.a = "far"
  Image.sync_view()
  Image.request("e13_c", fresh(160, 120), opts_for({ mime = "image/png", view = function() return "visible", 0 end }))
  Image.sync_view(); up("e13_c")
  local ev13 = R.stat.evictions
  Image.request("e13_d", fresh(160, 120), opts_for({ mime = "image/png", view = function() return "visible", 0 end }))
  Image.sync_view(); up("e13_d")
  vim.wait(100)
  Image._now_ms = real_now13
  chk("E13 of two images far from the window the one unseen for longer makes room first, not the one made first: a (made first, seen again after b was last seen) stays, b goes",
      Image.image_state("e13_a") == "up" and Image.image_state("e13_b") == "sized" and R.stat.evictions - ev13 == 1,
      ("e13_a %s, e13_b %s, %d evictions"):format(tostring(Image.image_state("e13_a")), tostring(Image.image_state("e13_b")), R.stat.evictions - ev13))
  for _, k in ipairs({ "e13_a", "e13_b", "e13_c", "e13_d" }) do Image.release(k) end
  Image._storage_override = nil
end

-- ══ HO. a hidden output's picture stays in the terminal, as a far one (RM-07) ═
-- render.lua names the keys of an output the user hid (<leader>nO) to Image.hide: the image stays in the terminal under
-- its id and its view is far, so the output shown again (its key asked for again) draws it with nothing sent; the memory
-- budget evicts it among the far ones, before anything in view; an animation of it stops while it is hidden, in swap mode
-- and in replace mode, and goes on when it shows. (The tree before has no Image.hide: a stand-in that does nothing, so the
-- checks fail one by one.)
do
  fresh_state()
  local hide = Image.hide or function() end
  local canvas = 13 * 13 * 4 * 33 * 4    -- a 160 x 120 picture at 13 x 33: 13 x 4 cells
  Image._storage_override = math.floor(canvas * 2 / 0.8) + 10     -- a budget for 2 canvases
  local s1, s2, s3 = fresh(160, 120), fresh(160, 120), fresh(160, 120)
  local function vis() return "visible", 0 end
  Image.request("ho1", s1, opts_for({ mime = "image/png", view = vis }))
  Image.request("ho2", s2, opts_for({ mime = "image/png", view = vis }))
  Image.sync_view()
  local up2 = wait(function() return Image.image_state("ho1") == "up" and Image.image_state("ho2") == "up" end, 8000)
  local id1, n_up = Image.image_id_of("ho1"), Image.stats().uploads
  reset()
  hide({ "ho1" })
  Image.sync_view()
  vim.wait(100)
  chk("HO1 a hidden output's picture stays in the terminal: up under its id, no delete written, its view far",
      up2 and id1 ~= nil and Image.image_state("ho1") == "up" and Image.image_id_of("ho1") == id1 and count_out("a=d") == 0
        and Image._entry_view("ho1") == "far",
      ("up %s, %s, id %s (was %s), %d deletes, view %s"):format(tostring(up2), tostring(Image.image_state("ho1")),
        tostring(Image.image_id_of("ho1")), tostring(id1), count_out("a=d"), tostring(Image._entry_view("ho1"))))
  Image.request("ho1", s1, opts_for({ mime = "image/png", view = vis }))
  Image.sync_view()
  vim.wait(100)
  chk("HO2 shown again (its key asked for again): the same id, nothing transmitted, the view asked again",
      Image.image_id_of("ho1") == id1 and Image.stats().uploads == n_up and count_out("a=t") == 0 and Image._entry_view("ho1") == "visible",
      ("id %s, %d uploads (were %d), %d transmissions, view %s"):format(tostring(Image.image_id_of("ho1")), Image.stats().uploads, n_up,
        count_out("a=t"), tostring(Image._entry_view("ho1"))))
  -- hidden again, and a third picture in view needs the room of one: the hidden one goes, never one in view
  hide({ "ho1" })
  Image.request("ho3", s3, opts_for({ mime = "image/png", view = vis }))
  Image.sync_view()
  wait(function() return Image.image_state("ho3") == "up" end, 8000)
  chk("HO3 a picture in view that needs room evicts the hidden one (a far image), not the one in view",
      Image.image_state("ho3") == "up" and Image.image_state("ho2") == "up" and Image.image_state("ho1") == "sized",
      ("ho1 %s, ho2 %s, ho3 %s"):format(tostring(Image.image_state("ho1")), tostring(Image.image_state("ho2")), tostring(Image.image_state("ho3"))))
  Image.request("ho1", s1, opts_for({ mime = "image/png", view = vis }))
  Image.sync_view()
  chk("HO3a shown again after it was evicted, it is prepared again", wait(function() return Image.image_state("ho1") == "up" end, 8000))
  for _, k in ipairs({ "ho1", "ho2", "ho3" }) do Image.release(k) end
  -- an animation, in swap mode (it fits) and in replace mode
  for _, mode in ipairs({ "swap", "replace" }) do
    fresh_state()
    Image._anim_mode = mode == "replace" and "replace" or nil
    local key = "hog" .. mode
    Image.request(key, GIF, opts_for({ mime = "image/gif", view = vis }))
    Image.sync_view()
    local function img_of() local e = R.entries[key]; return e and e.img end
    local playing = wait(function() local g = img_of(); return g ~= nil and g.state == "up" and g.timer ~= nil end, 8000)
    local gid, gup = Image.image_id_of(key), Image.stats().uploads
    hide({ key })
    Image.sync_view()
    -- (the timer of replace mode stops at its next tick)
    local stopped = wait(function() local g = img_of(); return g ~= nil and g.timer == nil end, 2000)
    vim.wait(300)
    local g = img_of()
    chk(("HO4 %s mode: a gif that plays stops while its output is hidden, and stays in the terminal"):format(mode),
        playing and stopped and g and g.timer == nil and g.state == "up" and Image.image_id_of(key) == gid,
        ("playing %s, stopped %s, timer %s, %s"):format(tostring(playing), tostring(stopped), tostring(g and g.timer), tostring(g and g.state)))
    Image.request(key, GIF, opts_for({ mime = "image/gif", view = vis }))
    Image.sync_view()
    local again = wait(function() local h = img_of(); return h ~= nil and h.timer ~= nil end, 2000)
    chk(("HO4a %s mode: shown again it plays again, the same id, nothing uploaded again"):format(mode),
        again and Image.image_id_of(key) == gid and Image.stats().uploads == gup,
        ("playing %s, id %s (was %s), %d uploads (were %d)"):format(tostring(again), tostring(Image.image_id_of(key)), tostring(gid), Image.stats().uploads, gup))
    Image.release(key)
    Image._anim_mode = nil
  end
  fresh_state()
end

-- ══ HO5. inside an old tmux the first replace-mode picture does not wait for a marker nobody answers ═
-- tmux before 3.2 answers status requests but not XTVERSION. With only remote notebooks (no local backend attached, so
-- M.attach never asks the running tmux its version) and a medium set by hand (no medium question), the picture of a
-- replace-mode GIF is the first write that wants a marker (R.send_picture). It asks the running tmux its version, as a
-- frame and an upload do: 3.1c gives the marker up, and the picture goes at once, not after the lost limit (30 s).
do
  fresh_state()
  local save = { Image._in_tmux, Image._tmux_server_version_cmd, Image._tmux_version_cmd, Image._mark_seen, Image._mark_off }
  Image._mark_seen, Image._mark_off = false, false
  term.xtv = false                               -- no XTVERSION answer, as from tmux 3.0 and 3.1
  Image._anim_mode = "replace"
  -- a marker is wanted before the first frame (the UI's enter), and the medium is set by hand: the question the enter
  -- asks is not answered and is cancelled by the medium set, so it never turns markers off
  term.auto = false
  Image._ui_changed("enter")
  Image.set_medium("direct")
  term.auto = true
  reset()
  -- (inside tmux from here: the picture is the first write that may ask the running tmux, a stand-in that is 3.1c)
  Image._in_tmux = true
  Image._tmux_server_version_cmd = { "sh", "-c", "echo 3.1c" }
  Image._tmux_version_cmd = { "sh", "-c", "echo tmux 3.1c" }
  local info0 = Image._acks_info()
  local wanted0 = info0.wanted == true or (info0.mark or 0) > 0   -- a marker wanted, or on its way unanswered
  local t0 = vim.uv.hrtime()
  Image.request("ho5", GIF, opts_for({ mime = "image/gif" }))
  Image.sync_view()
  -- (at once: the stand-in tmux answers its version within tens of ms, and the picture goes when it does, not at
  -- up.arm's next look 3 s later)
  local up5 = wait(function() return Image.image_state("ho5") == "up" end, 5000)
  local ms5 = (vim.uv.hrtime() - t0) / 1e6
  chk("HO5 inside tmux 3.1c, with no backend attached and the medium set by hand, a replace-mode GIF's picture goes at once, not after the lost limit",
      wanted0 == true and up5 == true and ms5 < 1500 and count_out("a=t,") >= 1,
      ("a marker wanted or on its way at the start %s (precondition); up %s after %.0f ms (state %s), markers off %s, %d transmissions"):format(
        tostring(wanted0), tostring(up5), ms5, tostring(Image.image_state("ho5")), tostring(Image._mark_off), count_out("a=t,")))
  Image.release("ho5")
  Image._anim_mode = nil
  term.xtv = nil
  Image._in_tmux, Image._tmux_server_version_cmd, Image._tmux_version_cmd = save[1], save[2], save[3]
  Image._mark_seen, Image._mark_off = save[4], save[5]
  fresh_state()
end

-- ══ HO6. a UI that enters gets a playing replace-mode GIF's picture first, then its frames ═
-- The enter forgets what the terminal held (M._forget_uploads): the GIF's picture goes up again, behind a marker and with
-- its own status request (R.send_picture), and its clock runs on. A frame of it written before the picture (the
-- catch-up at the marker's answer, a tick) carries the whole picture, only for the picture, its first frame, to follow:
-- on a slow link the picture then waited for that frame's answer and the next frame for the picture's, a round trip more
-- before the GIF played again (stream_stop_screen.sh phase C: after fg no new frame for 12 s behind 25 KB/s on a busy
-- host). Here the terminal answers no status request by itself (a slow link) and the frames' window holds one request
-- (a frame as large as the window, as a 640 x 480 one is): the GIF waits for an answer when the UI enters, the picture
-- is the first image write after the enter, no frame goes while its answer is out, and once it is answered the frames
-- go on.
do
  fresh_state()
  Image._anim_mode = "replace"
  Image.request("ho6", GIF, opts_for({ mime = "image/gif" }))
  Image.sync_view()
  local up6 = up("ho6")
  local f0 = Image._frames_sent or 0
  local played = wait(function() return (Image._frames_sent or 0) >= f0 + 2 end, 5000)
  -- a slow link from here: the status requests are answered by hand, one in flight at a time
  Image._frame_window = 1
  term.dsr = false
  local h0 = Image._frames_held or 0
  local waits = wait(function() return (Image._frames_held or 0) > h0 end, 3000)
  Image._ui_changed("enter")
  reset()
  local frames0, pics0 = Image._frames_sent or 0, Image._pictures_sent or 0
  local first   -- what the stream wrote first after the enter: "picture" or "frame"
  wait(function()
    if (Image._pictures_sent or 0) > pics0 then first = first or "picture" end
    if (Image._frames_sent or 0) > frames0 then first = first or "frame" end
    return first ~= nil
  end, 3000)
  -- (ticks of 80 ms go on meanwhile: a frame would go if one were let)
  vim.wait(600, function() return false end, 10)
  local frames_out = (Image._frames_sent or 0) - frames0
  chk("HO6 after a UI enters, a playing replace-mode GIF's picture is its first write, and no frame goes while its answer is out",
      up6 and played and waits and first == "picture" and frames_out == 0 and Image.image_state("ho6") == "up",
      ("up %s, played %s, waiting at the enter %s; first %s, frames after the enter %d, pictures %d, state %s"):format(
        tostring(up6), tostring(played), tostring(waits), tostring(first), frames_out, (Image._pictures_sent or 0) - pics0,
        tostring(Image.image_state("ho6"))))
  local on = wait(function()
    if Image._acks_info().n > 0 then answer("\27[0n") end
    return (Image._frames_sent or 0) > frames0 + frames_out
  end, 3000)
  chk("HO6 once the picture is answered the GIF plays on", on, ("frames after the enter %d"):format((Image._frames_sent or 0) - frames0))
  term.dsr = nil
  Image._frame_window = 64 * 1024
  Image.release("ho6")
  Image._anim_mode = nil
  fresh_state()
end

-- ══ F. writes held: nothing, then only what is in view or near it (G3-109) ═
do
  fresh_state()
  vim.api.nvim_exec_autocmds("VimSuspend", {})
  local p0 = R.stat.prepares
  local srcs = {}
  for i = 1, 6 do srcs[i] = fresh(160, 120) end
  local views = { "visible", "visible", "near", "far", "far", "far" }
  for i = 1, 6 do Image.request("f" .. i, srcs[i], opts_for({ mime = "image/png", view = function() return views[i] end })) end
  Image.sync_view()
  vim.wait(100)
  -- (the drain before a suspend asks the terminal with a marker: no image byte)
  chk("F1 while no terminal shows the editor no job runs and no image byte is written", R.stat.prepares == p0 and count_out("_G") == 0,
      (R.stat.prepares - p0) .. " " .. count_out("_G"))
  vim.api.nvim_exec_autocmds("VimResume", {})
  wait(function() return Image.image_state("f3") == "up" end, 8000)
  vim.wait(100)
  chk("F2 after the resume only the visible and the near images upload (3), none of the far ones",
      R.stat.prepares - p0 == 3 and Image.image_state("f4") == "sized" and Image.image_state("f1") == "up", tostring(R.stat.prepares - p0))
  -- direct uploads go through the stream window
  for i = 1, 6 do Image.release("f" .. i) end
  fresh_state()
  Image.set_medium("direct")
  term.dsr = false                             -- the status answers come when the spec says
  Image._frame_window = 1
  fx.one_window(true)                          -- room for one write at a time (the window of the uploads, R.up.win)
  Image._mark_seen = true
  local a, b = fresh(160, 120), fresh(160, 120)
  reset()
  Image.request("f7", a, opts_for({ mime = "image/png" }))
  Image.request("f8", b, opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return count_out("o=z") >= 1 end, 5000)
  vim.wait(150)
  local first_writes = count_out("a=t,")
  local ups = (Image.image_state("f7") == "up" and 1 or 0) + (Image.image_state("f8") == "up" and 1 or 0)
  chk("F3 a direct upload waits for room in the terminal's window: of two, one is written and the other waits for its answer",
      first_writes == 1 and ups == 1, ("writes %d, up %d (f7 %s, f8 %s)"):format(first_writes, ups, tostring(Image.image_state("f7")),
        tostring(Image.image_state("f8"))))
  -- (an upload of more than 64 KB is more than one segment, each with its own request: the terminal answers all of them,
  -- and those of the other as it goes: fx.answer_until)
  chk("F4 once the terminal answers, the other goes", fx.answer_until(function() return Image.image_state("f7") == "up" and Image.image_state("f8") == "up" end, 5000))
  -- an error while an upload that waited for room is taken in fails that
  -- image: it does not stay queued (here the counters are gone when it lands)
  Image.release("f7"); Image.release("f8")
  answer("\27[0n")                              -- (the window has room again)
  vim.wait(100)
  local c9, d9 = fresh(160, 120), fresh(160, 120)
  reset()
  Image.request("f9", c9, opts_for({ mime = "image/png" }))
  Image.request("f10", d9, opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return count_out("o=z") >= 1 end, 5000)
  vim.wait(150)
  local waiting = (Image.image_state("f9") == "queued" and "f9") or (Image.image_state("f10") == "queued" and "f10") or nil
  local id9 = waiting and Image._placements[waiting] and Image._placements[waiting].image_id
  local stat9 = R.stat
  R.stat = nil
  -- room: the one that waited is written (an upload of more than 64 KB is more than one segment, each answered), and taking it in raises
  for _ = 1, 20 do
    if waiting == nil or Image.image_state(waiting) ~= "queued" then break end
    answer("\27[0n")
  end
  R.stat = stat9
  chk("F5 an error while an upload that waited for room is taken in fails that image: it is not left queued, and what was written of it is deleted in the terminal",
      waiting ~= nil and Image.image_state(waiting) == "failed" and id9 ~= nil
        and wait(function() return count_out(("a=d,d=I,i=%d"):format(id9)) == 1 end, 2000),
      ("waiting %s, state %s, id %s, %d deletes"):format(tostring(waiting), tostring(waiting and Image.image_state(waiting)), tostring(id9),
        id9 and count_out(("a=d,d=I,i=%d"):format(id9)) or -1))
  answer("\27[0n")
  term.dsr = true
  Image._frame_window = 64 * 1024
  fx.one_window(false)
  Image.release("f9"); Image.release("f10")
end

-- ══ G. a terminal UI attaching sends the visible images again ════════════
do
  fresh_state()
  local k1, k2 = fresh(), fresh()
  local far = true
  Image.request("g1", k1, opts_for({ mime = "image/png", view = function() return "visible" end }))
  Image.request("g2", k2, opts_for({ mime = "image/png", view = function() return far and "far" or "visible" end }))
  Image.sync_view()
  up("g1")
  local first_id = Image._placements.g1.image_id
  reset()
  vim.api.nvim_exec_autocmds("UIEnter", {})
  wait(function() return Image.image_state("g1") == "up" and count_out("a=t,") >= 1 end, 8000)
  chk("G1 UIEnter uploads the visible image again, the far one stays", count_out("a=t,") == 1 and Image.image_state("g2") == "sized",
      count_out("a=t,") .. " " .. tostring(Image.image_state("g2")))
  chk("G2 with its own id", Image._placements.g1.image_id == first_id)
  Image.release("g1"); Image.release("g2")

  -- the terminal that attaches next may not read this machine's shared memory
  -- (another machine through --remote-ui after a :detach): the medium is asked again
  fresh_state()
  chk("G3a the medium is shared memory before", Image.medium() == "shm")
  local k3 = fresh()
  Image.request("g3", k3, opts_for({ mime = "image/png", view = function() return "visible" end }))
  Image.sync_view()
  up("g3")
  term.shm, term.file = false, false   -- the new terminal answers EINVAL to both questions
  reset()
  vim.api.nvim_exec_autocmds("UIEnter", {})
  wait(function() return Image.medium() == "direct" and Image.image_state("g3") == "up" and count_out("o=z") >= 1 end, 8000)
  local shm_up = 0
  for _, s in ipairs(ui_out) do if s:find("a=t,", 1, true) and s:find("t=s", 1, true) then shm_up = shm_up + 1 end end
  chk("G3 after UIEnter the terminal is asked again: EINVAL, so the next upload goes direct (o=z)",
      Image.medium() == "direct" and count_out("a=q") == 1 and count_out("o=z") >= 1 and shm_up == 0,
      ("medium %s, %d a=q, %d o=z, %d shm uploads"):format(tostring(Image.medium()), count_out("a=q"), count_out("o=z"), shm_up))
  Image.release("g3")
  term.shm, term.file = true, true

  -- the answer of the terminal that attached comes later than the look at
  -- the window: nothing is sent to it before the answer, and nothing by the
  -- medium the terminal before it read
  fresh_state()
  local k4 = fresh()
  Image.request("g4", k4, opts_for({ mime = "image/png", view = function() return "visible" end }))
  Image.sync_view()
  up("g4")
  term.shm, term.file, term.auto = false, false, false     -- the new terminal reads neither, and answers when the spec says
  reset()
  vim.api.nvim_exec_autocmds("UIEnter", {})
  Image.sync_view()
  vim.wait(300)
  Image.sync_view()
  chk("G4 until the terminal that attached answers the medium question no image is sent to it",
      count_out("a=t,") == 0 and count_out("a=q") == 1 and Image.medium() == nil and Image.image_state("g4") ~= "up",
      ("%d uploads, %d a=q, medium %s, g4 %s"):format(count_out("a=t,"), count_out("a=q"), tostring(Image.medium()), tostring(Image.image_state("g4"))))
  -- (each question is answered, in the order they were asked: this terminal reads neither shared memory nor files and
  -- takes direct)
  for k = #term.queries - 2, #term.queries do
    if term.qmedia[k] == "d" then answer(("\27_Gi=%d;OK\27\\"):format(term.queries[k] or 0))
    else answer(("\27_Gi=%d;EINVAL:cannot read\27\\"):format(term.queries[k] or 0)) end
  end
  wait(function() return Image.image_state("g4") == "up" end, 8000)
  local shm4 = 0
  for _, w in ipairs(ui_out) do if w:find("a=t,", 1, true) and w:find("t=s", 1, true) then shm4 = shm4 + 1 end end
  chk("G5 its EINVAL then sends the image direct (o=z), never by shared memory",
      Image.medium() == "direct" and Image.image_state("g4") == "up" and count_out("o=z") >= 1 and shm4 == 0,
      ("medium %s, g4 %s, %d o=z, %d shm uploads"):format(tostring(Image.medium()), tostring(Image.image_state("g4")), count_out("o=z"), shm4))
  Image.release("g4")
  term.shm, term.file, term.auto = true, true, true
end

-- ══ G6. what is in view goes up before what is near it (families.md F5) ══
-- The library prepares in parallel, so a near picture started beside the pictures in view can land, and be written,
-- before them (a small one beside large ones: always). It starts once no picture in view is being prepared, and the
-- last of those to land asks for the sync that starts it. The library's answers are held here until the spec hands
-- them over, so that the order they land in is the spec's.
do
  fresh_state()
  local kv, kn = fresh(), fresh()
  local started, held = {}, {}
  local real_prepare_g6 = Job.prepare
  Job.prepare = function(src, r, cb, o)
    started[#started + 1] = r.ids and r.ids[1]
    return real_prepare_g6(src, r, function(res, err) held[#held + 1] = function() cb(res, err) end end, o)
  end
  local ok, err = pcall(function()
    Image.request("g6v", kv, opts_for({ mime = "image/png", view = function() return "visible" end }))
    Image.request("g6n", kn, opts_for({ mime = "image/png", view = function() return "near" end }))
    reset()
    Image.sync_view()
    wait(function() return #held >= 1 end, 5000)
    vim.wait(150)
    chk("G6a while the picture in view is prepared only it is: the near one has not started", #started == 1 and #held == 1,
        ("%d started, %d answered"):format(#started, #held))
    Image.sync_view()
    chk("G6b another sync_view while it runs starts no near picture either", #started == 1, tostring(#started))
    held[1]()
    wait(function() return #started == 2 end, 5000)
    chk("G6c once the one in view has landed the near one starts, with no other sync asked for", #started == 2 and #held == 1,
        ("%d started, %d answered"):format(#started, #held))
    wait(function() return #held >= 2 end, 5000)
    held[2]()
    wait(function() return Image.image_state("g6v") == "up" and Image.image_state("g6n") == "up" end, 8000)
    local ids = ids_of(ui_out)
    local vid, nid = Image._placements.g6v and Image._placements.g6v.image_id, Image._placements.g6n and Image._placements.g6n.image_id
    chk("G6d the picture in view is written to the terminal first, the near one after it",
        #ids == 2 and ids[1] == vid and ids[2] == nid, vim.inspect({ ids, vid, nid }))
    -- nothing in view is being prepared: a near picture starts at once
    Image.release("g6v"); Image.release("g6n")
    started, held = {}, {}
    Image.request("g6m", fresh(), opts_for({ mime = "image/png", view = function() return "near" end }))
    Image.sync_view()
    chk("G6e with no picture in view being prepared a near one starts at once", #started == 1, tostring(#started))
    wait(function() return #held >= 1 end, 5000)
    held[1]()
    up("g6m")
    Image.release("g6m")
  end)
  Job.prepare = real_prepare_g6
  for _, h in ipairs(held) do pcall(h) end
  chk("G6 the group ran", ok, tostring(err))
  Image.release("g6v"); Image.release("g6n"); Image.release("g6m")
end

-- ══ H. shared-memory names (D7) ══════════════════════════════════════════
do
  fresh_state()
  term.reads = false                            -- the terminal never reads: the names stay
  local clock = 5000
  local real_now = Image._now_ms
  Image._now_ms = function() return clock end
  local k = fresh()
  Image.request("h1", k, opts_for({ mime = "image/png" }))
  Image.sync_view()
  up("h1")
  local names = vim.deepcopy(Image._placements.h1.names or {})
  chk("H1 the object the terminal did not read is still named here", #names == 1 and Job.shm_stat(names) == 1, vim.inspect(names))
  clock = clock + 9000
  Image._sweep(false)
  chk("H2 under 10 s it stays", Job.shm_stat(names) == 1)
  clock = clock + 2000
  Image._sweep(false)
  chk("H3 after 10 s unread the sweeper unlinks it and forgets the name", Job.shm_stat(names) == 0 and R.names[names[1]] == nil,
      tostring(Job.shm_stat(names)))
  -- a released entry's completion unlinks at once
  term.reads = false
  local k2 = fresh()
  local before = {}
  for n in pairs(R.names) do before[n] = true end
  Image.request("h2", k2, opts_for({ mime = "image/png" }))
  Image.sync_view()
  Image.release("h2")                           -- while the PREPARE runs or just after
  vim.wait(800)
  local held_now = {}
  for n in pairs(R.names) do if not before[n] then held_now[#held_now + 1] = n end end
  chk("H4 an image released while it is prepared leaves no object, and none is held for it",
      Job.shm_stat(held_now) == 0 and #held_now == 0, #held_now .. " names held, " .. tostring(Job.shm_stat(held_now)) .. " exist")
  -- Released after the worker was done and before its answer was handed
  -- over: the cancel finds no job any more, the answer still comes, and the
  -- object it names goes with it.
  local my_pid = vim.fn.getpid()
  local function my_objects()
    local list = {}
    for n = 0, 8191 do list[#list + 1] = ("/jnv%x_%x"):format(my_pid, n) end
    return Job.shm_stat(list)
  end
  local n_before = my_objects()
  Image.request("h4b", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  -- (the main loop does not run while this waits, so the answer is not handed over)
  local made = false
  for _ = 1, 300 do
    if my_objects() > n_before then made = true; break end
    vim.uv.sleep(10)
  end
  vim.uv.sleep(100)
  local queued = Image.image_state("h4b") == "queued"
  Image.release("h4b")
  vim.wait(500)
  local n_after = my_objects()
  chk("H4b an image released after its job was done and before the answer was handed over leaves no object",
      made and queued and n_after == n_before, ("made %s, still queued at the release %s, %s objects before, %s after"):format(
        tostring(made), tostring(queued), tostring(n_before), tostring(n_after)))
  -- VimLeavePre unlinks every name
  local k3 = fresh()
  Image.request("h3", k3, opts_for({ mime = "image/png" }))
  Image.sync_view()
  up("h3")
  local n3 = vim.deepcopy(Image._placements.h3.names or {})
  -- (only the image module's handler: the library's own closes the context)
  vim.api.nvim_exec_autocmds("VimLeavePre", { group = "jupynvim_image_ui" })
  chk("H5 VimLeavePre unlinks all of them", #n3 == 1 and Job.shm_stat(n3) == 0 and R.names_n == 0)
  Image._leaving = false
  Image._now_ms = real_now
  term.reads = true
  Image.release("h3")
  -- A second Neovim quits with PREPAREs in flight: no object is left. (Objects
  -- are named by process id, and one left by a process that was killed stays
  -- until the machine restarts: when the second Neovim gets the id of such a
  -- process, the objects that were there before it made any are not its own.
  -- It lists them first, and they are not counted.)
  local child_lua = tmp .. "/child.lua"
  local fh = io.open(child_lua, "w")
  fh:write([[
vim.opt.rtp:prepend(".")
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/lib/outputs/?.lua;" .. package.path
local N = require("jupynvim.native"); N.load()
local Job = require("jupynvim.notebook.image_job")
if vim.env.JNV_SPEC_STALE then Job.query(77, false) end      -- (an object that is there before: stands for a dead process's)
local stale = {}
for n = 1, 400 do
  if (Job.shm_stat({ ("/jnv%x_%x"):format(vim.fn.getpid(), n) }) or 0) > 0 then stale[#stale + 1] = n end
end
io.write("STALE=" .. table.concat(stale, ",") .. ";\n")
local Image = require("jupynvim.notebook.image")
Image._cell_override = { w = 13, h = 33 }
Image.set_medium("shm")
local src = io.open("tests/fixtures/images/plot.png", "rb"):read("*a")
for i = 1, 40 do Image.request("c" .. i, src .. string.rep("\0", i), { mime = "image/png", max_cols = 80 }) end
Image.sync_view()
io.write("PID=" .. vim.fn.getpid() .. "\n")
vim.cmd("qa!")
]])
  fh:close()
  -- returns the child's pid, how many objects it left, how many were there before it, and all that exist now
  local function quitting_child(env)
    local r = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-c", "luafile " .. child_lua },
      { cwd = vim.fn.getcwd(), text = true, timeout = 60000, env = env }):wait()
    local said = (r.stdout or "") .. (r.stderr or "")
    local pid = tonumber(said:match("PID=(%d+)"))
    local before = {}
    for n in (said:match("STALE=([%d,]*);") or ""):gmatch("%d+") do before[tonumber(n)] = true end
    local left, n_before, now = 0, 0, {}
    if pid then
      local list = {}
      for n = 1, 400 do
        local name = ("/jnv%x_%x"):format(pid, n)
        if before[n] then
          n_before = n_before + 1
          if (Job.shm_stat({ name }) or 0) > 0 then now[#now + 1] = name end
        else
          list[#list + 1] = name
        end
      end
      left = Job.shm_stat(list) or -1
    end
    return pid, left, n_before, now, r
  end
  local pid, left, n_before, _, r = quitting_child(nil)
  chk("H6 a second Neovim that quits with PREPAREs in flight leaves no shared-memory object", pid ~= nil and left == 0,
      ("pid %s, left %s, %d there before it, rc %s %s"):format(tostring(pid), tostring(left), n_before, tostring(r.code), (r.stderr or ""):sub(1, 200)))
  local pid_s, left_s, n_before_s, now_s = quitting_child({ JNV_SPEC_STALE = "1" })
  chk("H6b an object that was there under its process id before it made any is not counted as left by it: 1 there before, still there after, none left",
      pid_s ~= nil and left_s == 0 and n_before_s == 1 and #now_s == 1,
      ("pid %s, left %s, %s before, %s of them now"):format(tostring(pid_s), tostring(left_s), tostring(n_before_s), tostring(#now_s)))
  if #now_s > 0 then Job.unlink(now_s) end
end


-- ══ I. image ids ═════════════════════════════════════════════════════════
do
  local live, n_live, bad = {}, 0, nil
  local order = {}
  math.randomseed(7)
  for cycle = 1, 20000 do
    local id = Image._alloc_id()
    if id == 0 or live[id] then bad = bad or ("cycle %d: id %d %s"):format(cycle, id, id == 0 and "is 0" or "is live") end
    R.by_id[id] = true                          -- (the caller makes it live, as start_prepare does)
    live[id] = true; n_live = n_live + 1; order[#order + 1] = id
    if n_live > 40 or (n_live > 0 and math.random() < 0.4) then
      local k = math.random(#order)
      local gone = table.remove(order, k)
      live[gone] = nil; n_live = n_live - 1
      Image._free_id(gone)
    end
  end
  for _, id in ipairs(order) do Image._free_id(id) end
  chk("I1 no live id repeats in 20000 allocate and free cycles, and none is 0", bad == nil, bad or "")

  -- every id the background gives (24 x 24 x 24 of them) held: the next ones
  -- still come at once, none live, none 0
  R.free, R.free_at, R.free_n = {}, 1, 0     -- (none of them is live: they come from the background again)
  local held, seen = {}, {}
  local okh, why = pcall(function()
    for _ = 1, 24 * 24 * 24 do
      local id = Image._alloc_id()
      R.by_id[id] = R.by_id[id] or true
      held[#held + 1] = id
      seen[id] = true
    end
  end)
  -- The work of one id is counted in steps (the ids the allocator looks at),
  -- which no load on the machine changes: the 256 tries near the background,
  -- all taken, and a few more. The time is printed, and only held to a limit
  -- no machine misses (it was 8.6 s for one id before; a process whose loop
  -- runs uncompiled takes 0.3 ms for one, 50 times the usual).
  local s0 = Image._id_steps
  local t0, c0 = vim.uv.hrtime(), os.clock()
  local ok1, id1 = pcall(Image._alloc_id)
  local first_ms = (vim.uv.hrtime() - t0) / 1e6
  local first_steps = Image._id_steps - s0
  local worst_steps, dup = first_steps, nil
  if ok1 then
    R.by_id[id1] = R.by_id[id1] or true
    held[#held + 1] = id1
    if seen[id1] or id1 == 0 then dup = id1 end
    seen[id1] = true
    for _ = 1, 1000 do
      local s1 = Image._id_steps
      local okn, idn = pcall(Image._alloc_id)
      worst_steps = math.max(worst_steps, Image._id_steps - s1)
      if not okn then dup = dup or tostring(idn); break end
      if seen[idn] or idn == 0 then dup = dup or idn end
      seen[idn] = true
      R.by_id[idn] = R.by_id[idn] or true
      held[#held + 1] = idn
    end
  end
  local cpu_ms = (os.clock() - c0) * 1000
  chk(("I2 with all 13,824 ids the background gives held, the next id takes %d steps and each of 1000 more at most %d (512 allowed), none live, none 0 (%.3f ms for the first, %.1f ms of processor time for all)"):format(
        first_steps, worst_steps, first_ms, cpu_ms),
      okh and ok1 and first_steps >= 257 and first_steps <= 512 and worst_steps <= 512 and dup == nil,
      tostring(why) .. " " .. tostring(id1) .. " " .. tostring(dup))
  fx.T.check(chk, ("I2b the 1001 ids of I2 take under 5000 ms of processor time (%.1f ms)"):format(cpu_ms), cpu_ms < 5000,
      ("%.1f ms of processor time"):format(cpu_ms))
  for _, id in ipairs(held) do Image._free_id(id) end
  R.free, R.free_at, R.free_n = {}, 1, 0

  -- both places that take an id make it live at once (start_prepare with the
  -- library, _upload_off without it): an image that stays up keeps its id
  -- while 13,824 more are handed out, a whole round of the near ids
  for _, off in ipairs({ false, true }) do
    fresh_state()
    Image._native_off = off
    R.free, R.free_at, R.free_n = {}, 1, 0
    local key = off and "i3off" or "i3lib"
    Image.request(key, fresh(), opts_for({ mime = "image/png" }))
    Image.sync_view()
    local is_up = up(key)
    local id = Image.image_id_of(key)
    local live_now = id ~= nil and R.by_id[id] ~= nil
    local again, n, taken = nil, 0, {}
    for _ = 1, 24 * 24 * 24 do
      local okn, idn = pcall(Image._alloc_id)
      if not okn then again = again or tostring(idn); break end
      if idn == id or idn == 0 then again = again or idn end
      R.by_id[idn] = R.by_id[idn] or true        -- (held, as the callers do)
      taken[#taken + 1] = idn
      n = n + 1
    end
    for _, t in ipairs(taken) do if t ~= id then Image._free_id(t) end end
    R.free, R.free_at, R.free_n = {}, 1, 0
    chk(("I3 %s: the image's id is live at once and not handed out again while it is up (13,824 more ids)"):format(
          off and "without the library (_upload_off)" or "with the library (start_prepare)"),
        is_up and live_now and again == nil and n == 24 * 24 * 24 and Image.image_state(key) == "up",
        ("up %s id %s live %s again %s n %d"):format(tostring(is_up), tostring(id), tostring(live_now), tostring(again), n))
    Image.release(key)
    Image._native_off = false
  end
end

-- ══ J. no process for any image ══════════════════════════════════════════
do
  fresh_state()
  local spawned = {}
  local function note(what) return function(...)
    local a = ...
    spawned[#spawned + 1] = what .. " " .. (type(a) == "table" and table.concat(a, " ") or tostring(a))
  end end
  local r_system, r_vsystem, r_jobstart, r_popen, r_exec = vim.fn.system, vim.system, vim.fn.jobstart, io.popen, os.execute
  vim.fn.system = function(...) note("fn.system")(...); return r_system(...) end
  vim.system = function(...) note("vim.system")(...); return r_vsystem(...) end
  vim.fn.jobstart = function(...) note("jobstart")(...); return r_jobstart(...) end
  io.popen = function(...) note("popen")(...); return r_popen(...) end
  os.execute = function(...) note("os.execute")(...); return r_exec(...) end
  local srcs = { PLOT, PHOTO, GIF, SVG, WEBP, BMP }
  local mimes = { "image/png", "image/jpeg", "image/gif", "image/svg+xml", "image/webp", "image/bmp" }
  for i, src in ipairs(srcs) do Image.request("j" .. i, src, opts_for({ mime = mimes[i] })) end
  Image.sync_view()
  local all_up = wait(function()
    for i = 1, #srcs do if Image.image_state("j" .. i) ~= "up" then return false end end
    return true
  end, 20000)
  chk("J1 a PNG, JPEG, GIF, SVG, WebP and BMP all come up", all_up,
      (function() local t = {} for i = 1, #srcs do t[i] = tostring(Image.image_state("j" .. i)) end return table.concat(t, " ") end)())
  J.config.image_renderer = "text"
  Image.request("j7", PLOT, opts_for({ mime = "image/png", renderer = "text" }))
  Image.sync_view()
  wait(function() return Image.image_state("j7") == "up" end, 10000)
  J.config.image_renderer = "placeholder"
  local tty_path = Image._resolve_tty()
  vim.fn.system, vim.system, vim.fn.jobstart, io.popen, os.execute = r_system, r_vsystem, r_jobstart, r_popen, r_exec
  chk("J2 no process is started for any of them, text mode included (no converter or character-art program), nor to name the tty",
      #spawned == 0 and (tty_path == false or type(tty_path) == "string"), table.concat(spawned, "; ") .. " tty " .. tostring(tty_path))
  for i = 1, 7 do Image.release("j" .. i) end
end

-- ══ K. without the library (D15) ═════════════════════════════════════════
do
  fresh_state()
  Image._native_off = true
  Image._cell_override = { w = 13, h = 33 }; Image.read_cell()
  reset()
  local b64 = vim.base64.encode(PLOT)
  local box = Image.request("k1", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("K1 the box of a PNG is read from its header: 50 x 15 cells", box and box.cols == 50 and box.rows == 15, vim.inspect(box))
  chk("K2 it goes up as a PNG, f=100, base64 of the bytes", wait(function() return Image.image_state("k1") == "up" end, 3000)
      and count_out("a=t,f=100,i=") >= 1, vim.inspect(ui_out):sub(1, 120))
  local jpg = Image.request("k2", PHOTO, opts_for({ mime = "image/jpeg" }))
  Image.sync_view()
  local rows = Image.rows("k2", "")
  chk("K3 a JPEG is one row that says what is needed: [image/jpeg image: needs libjupynvim, see :checkhealth jupynvim]",
      rows and #rows == 1 and rows[1][2] and rows[1][2][1] == "[jpeg image: needs libjupynvim, see :checkhealth jupynvim]"
        or (rows and rows[1] and rows[1][2] and rows[1][2][1] == "[image/jpeg image: needs libjupynvim, see :checkhealth jupynvim]"),
      vim.inspect(rows))
  Image.release("k1"); Image.release("k2")

  -- text mode without the library: one row for every type, a PNG included,
  -- and nothing goes to the terminal as graphics
  J.config.image_renderer = "text"
  reset()
  local all = { { "png", PLOT, "image/png" }, { "jpeg", PHOTO, "image/jpeg" }, { "gif", GIF, "image/gif" },
                { "svg+xml", SVG, "image/svg+xml" }, { "webp", WEBP, "image/webp" }, { "bmp", BMP, "image/bmp" } }
  local wrong = {}
  for i, t in ipairs(all) do
    Image.request("kt" .. i, t[2], opts_for({ mime = t[3] }))
    Image.sync_view()
    local r = Image.rows("kt" .. i, "")
    local want = ("[%s image: needs libjupynvim, see :checkhealth jupynvim]"):format(t[1])
    if not (r and #r == 1 and r[1][2] and r[1][2][1] == want) then wrong[#wrong + 1] = t[1] .. ": " .. vim.inspect(r and #r) end
  end
  vim.wait(200)
  local graphics = 0
  for _, s in ipairs(ui_out) do if s:find("\27_G", 1, true) then graphics = graphics + 1 end end
  chk("K4 text mode without the library: every type, a PNG too, is the one row that says what is needed",
      #wrong == 0, table.concat(wrong, "; "))
  chk("K5 and no Kitty graphics escape is written for any of them", graphics == 0, graphics .. " graphics writes")
  for i = 1, #all do Image.release("kt" .. i) end
  -- the kitty renderer without the library still shows a PNG (as the PNG it is)
  J.config.image_renderer = "kitty"
  reset()
  Image.request("kk", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("K6 the kitty renderer without the library sends a PNG as f=100", wait(function() return Image.image_state("kk") == "up" end, 3000)
      and count_out("f=100") >= 1, vim.inspect(ui_out):sub(1, 120))
  Image.release("kk")
  -- the placeholder and kitty renderers without the library: each of the five
  -- types it cannot read is the one row and sends nothing; a PNG goes up
  for _, rd in ipairs({ "placeholder", "kitty" }) do
    J.config.image_renderer = rd
    vim.wait(100)
    reset()
    local wrong7 = {}
    for i = 2, #all do
      local t = all[i]
      local k = "k7" .. rd .. i
      Image.request(k, t[2], opts_for({ mime = t[3] }))
      Image.sync_view()
      local r = Image.rows(k, "")
      local want = ("[%s image: needs libjupynvim, see :checkhealth jupynvim]"):format(t[1])
      if not (r and #r == 1 and r[1][2] and r[1][2][1] == want and r[1][2][2] == "Comment") then
        wrong7[#wrong7 + 1] = t[1] .. ": " .. vim.inspect(r)
      end
    end
    vim.wait(200)
    local sent = {}
    for _, s in ipairs(ui_out) do
      for keys in s:gmatch("\27_G([^;\27]*)") do
        if not keys:find("a=d", 1, true) then sent[#sent + 1] = keys end
      end
    end
    Image.request("k7" .. rd .. "1", PLOT, opts_for({ mime = "image/png" }))
    Image.sync_view()
    local png_up = up("k7" .. rd .. "1", 3000)
    chk(("K7 the %s renderer without the library: a JPEG, GIF, SVG, WebP and BMP are each the one row and send nothing; a PNG goes up"):format(rd),
        #wrong7 == 0 and #sent == 0 and png_up, table.concat(wrong7, "; ") .. " sent " .. table.concat(sent, " | ") .. " png " .. tostring(png_up))
    for i = 1, #all do Image.release("k7" .. rd .. i) end
  end
  J.config.image_renderer = "placeholder"
  Image._native_off = false
end

-- ══ K8. the library still opening: each renderer waits, then draws ════════
-- (the first open of a session: the notebook asks for its images before the
-- library is open) No row and nothing sent while it opens, not the stand-in
-- row of a missing library nor blank rows; the picture once it is open.
do
  local real_status, real_when = N.status, N.when_ready
  for _, rd in ipairs({ "placeholder", "kitty", "text" }) do
    fresh_state()
    J.config.image_renderer = rd
    local ready_cb
    N.status = function() local s = vim.deepcopy(real_status()); s.state = "unloaded"; return s end
    N.when_ready = function(cb) ready_cb = cb end
    vim.wait(50)
    reset()
    local key, src = "k8" .. rd, fresh(320, 240)
    local o
    o = opts_for({ mime = "image/png", refresh = function() Image.request(key, src, o); Image.sync_view() end })
    local box0 = Image.request(key, src, o)
    Image.sync_view()
    vim.wait(150)
    local rows0 = Image.rows(key, "")
    local sent0 = 0
    for _, s in ipairs(ui_out) do if s:find("\27_G", 1, true) then sent0 = sent0 + 1 end end
    N.status, N.when_ready = real_status, real_when
    if ready_cb then ready_cb() end
    local came = up(key, 10000)
    local rows1 = Image.rows(key, "") or {}
    local b1 = Image.box(key)
    local drawn
    if rd == "text" then
      drawn = #rows1 == (b1 and b1.rows or -1) and rows1[1][2] ~= nil and tostring(rows1[1][2][2]):match("^JupynvimTx_") ~= nil
    elseif rd == "placeholder" then
      drawn = #rows1 == (b1 and b1.rows or -1) and rows1[1][2] ~= nil and tostring(rows1[1][2][2]):match("^JupynvimImg_") ~= nil
    else
      local id = Image.image_id_of(key)
      drawn = id ~= nil and #rows1 == (b1 and b1.rows or -1) and count_out("i=" .. id) >= 1
    end
    chk(("K8 %s: while the library opens no row and nothing sent; once it is open the picture"):format(rd),
        ready_cb ~= nil and box0 == nil and rows0 == nil and sent0 == 0 and came and drawn,
        vim.inspect({ ready = ready_cb ~= nil, box0 = box0, rows0 = rows0 and #rows0, sent0 = sent0, came = came, drawn = drawn,
                      rows1 = #rows1, b1 = b1 }))
    Image.release(key)
  end
  N.status, N.when_ready = real_status, real_when
  J.config.image_renderer = "placeholder"
end

-- ══ L. release_buffer keeps the other notebook's images ══════════════════
do
  fresh_state()
  local a, b = fresh(), fresh()
  local ka = Image.output_key(Image.output_owner(901, "c1"), 1)
  local kb = Image.output_key(Image.output_owner(902, "c1"), 1)
  Image.request(ka, a, opts_for({ mime = "image/png" }))
  Image.request(kb, b, opts_for({ mime = "image/png" }))
  Image.sync_view()
  up(ka); up(kb)
  local idb = Image._placements[kb].image_id
  local n = Image.release_buffer(901)
  chk("L1 release_buffer frees the buffer's images only", n == 1 and Image.image_state(ka) == nil and Image.image_state(kb) == "up"
      and Image._placements[kb].image_id == idb, tostring(n))
  Image.release_buffer(902)

  -- The markdown images of a notebook go when its buffer is wiped (their
  -- keys hold only the cell id), unless another open copy of the notebook
  -- (the same cell ids) still shows them.
  fresh_state()
  local NB = require("jupynvim.notebook")
  local Render = require("jupynvim.notebook.render")
  local md_b64 = vim.base64.encode(png(120, 90, 71))
  local function md_notebook(name)
    local path = tmp .. "/" .. name
    local fh = io.open(path, "w")
    fh:write(vim.json.encode({ cells = {
      { cell_type = "markdown", id = "lm", metadata = vim.empty_dict(),
        source = "# pic\n\n![p](data:image/png;base64," .. md_b64 .. ")\n" },
    }, nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
    fh:close()
    local buf = J.open(path)
    wait(function() return NB.get(buf) ~= nil end, 5000)
    vim.api.nvim_set_current_buf(buf)
    Render.refresh_sync(NB.get(buf), vim.fn.bufwinid(buf))
    return buf
  end
  local b1 = md_notebook("l1.ipynb")
  local had1 = Image.box("lm_md_1") ~= nil
  vim.cmd("bwipeout! " .. b1)
  chk("L2 wiping a notebook releases its markdown images", had1 and Image.box("lm_md_1") == nil and R.entries["lm_md_1"] == nil,
      tostring(had1) .. " " .. vim.inspect(Image.box("lm_md_1")))
  local b2 = md_notebook("l2.ipynb")
  local b3 = md_notebook("l3.ipynb")              -- a copy: the same cell id
  local had2 = Image.box("lm_md_1") ~= nil
  vim.cmd("bwipeout! " .. b2)
  chk("L3 wiping one of two copies of a notebook keeps the markdown images the other still shows",
      had2 and vim.api.nvim_buf_is_valid(b3) and Image.box("lm_md_1") ~= nil and R.entries["lm_md_1"] ~= nil,
      tostring(had2) .. " " .. vim.inspect(Image.box("lm_md_1")))
  vim.cmd("bwipeout! " .. b3)
  chk("L4 and wiping the last copy releases them", Image.box("lm_md_1") == nil and R.entries["lm_md_1"] == nil)
end

-- ══ M. the library's tmux wrap equals the old gsub ═══════════════════════
do
  math.randomseed(11)
  local bad
  for i = 1, 1000 do
    local len = math.random(0, 300)
    local t = {}
    for k = 1, len do
      local r = math.random()
      t[k] = r < 0.15 and "\27" or string.char(math.random(0, 255))
    end
    local s = table.concat(t)
    local want = "\27Ptmux;" .. s:gsub("\27", "\27\27") .. "\27\\"
    if Job.tmux_wrap(s) ~= want then bad = bad or i end
  end
  chk("M1 the library's wrap equals the old gsub on 1000 random strings (ESC bytes included)", bad == nil, tostring(bad))
  chk("M2 the editor's wrap is the library's", Image._tmux_wrap("a\27b") == "\27Ptmux;a\27\27b\27\\")
end

-- ══ N. text mode re-renders after a colour scheme change ═════════════════
do
  fresh_state()
  vim.api.nvim_set_hl(0, "Normal", { bg = "#102030", fg = "#e0e0e0" })
  local alpha = slurp("tests/fixtures/images/alpha.png")
  Image.request("n1", alpha, opts_for({ mime = "image/png", renderer = "text" }))
  Image.sync_view()
  chk("N1 a PNG in text mode comes up as half blocks", wait(function() return Image.image_state("n1") == "up" end, 10000))
  local function first_bg()
    local rows = Image.rows("n1", "")
    for _, row in ipairs(rows or {}) do
      for k = 2, #row do
        local hl = vim.api.nvim_get_hl(0, { name = row[k][2], link = false })
        if hl and hl.bg then return hl.bg end
      end
    end
  end
  local before = first_bg()
  chk("N2 the canvas shows through its transparent part: #102030", before == 0x102030, tostring(before and ("%06x"):format(before)))
  vim.api.nvim_set_hl(0, "Normal", { bg = "#f0e0d0", fg = "#101010" })
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  chk("N3 after :colorscheme the image is made again over the new canvas",
      wait(function() return Image.image_state("n1") == "up" and first_bg() == 0xf0e0d0 end, 10000),
      tostring(first_bg() and ("%06x"):format(first_bg())))

  -- a real :colorscheme runs :hi clear, which empties every group, the image
  -- ones too: every text-mode chunk keeps its colours (twice: the second time
  -- the canvas stays the same)
  local function bare_chunks(key)
    local bare, n = 0, 0
    for _, row in ipairs(Image.rows(key, "") or {}) do
      for k = 2, #row do
        n = n + 1
        local hl = vim.api.nvim_get_hl(0, { name = row[k][2], link = false })
        if not (hl.fg and hl.bg) then bare = bare + 1 end
      end
    end
    return bare, n
  end
  for pass = 1, 2 do
    vim.cmd.colorscheme("default")
    Image.sync_view()
    wait(function() return Image.image_state("n1") == "up" end, 10000)
    vim.wait(100)
    Image.sync_view()
    wait(function() return Image.image_state("n1") == "up" end, 10000)
    local bare, n = bare_chunks("n1")
    chk(("N4.%d after :colorscheme default (pass %d) every text-mode chunk still has its colours"):format(pass, pass),
        n > 0 and bare == 0, ("%d of %d chunks bare"):format(bare, n))
  end
  Image.release("n1")

  -- the placeholder renderer: the image id is the cell's foreground colour
  local function id_fg_ok(key)
    local img = Image._placements[key]
    local rows = Image.rows(key, "")
    if not (img and img.image_id and rows and rows[1] and rows[1][2]) then return false, "no rows" end
    local hl = vim.api.nvim_get_hl(0, { name = rows[1][2][2], link = false })
    return hl.fg == img.image_id % 0x1000000 or (img.image_id % 0x1000000 == 0 and hl.fg == 1),
      ("group %s fg %s id %d"):format(rows[1][2][2], tostring(hl.fg), img.image_id)
  end
  for _, off in ipairs({ false, true }) do
    fresh_state()
    Image._native_off = off
    local key = off and "n3" or "n2"
    Image.request(key, fresh(), opts_for({ mime = "image/png", view = function() return "visible" end }))
    Image.sync_view()
    up(key)
    -- one more that is up but scrolled away when the scheme changes
    local far_key, gone = key .. "far", false
    Image.request(far_key, fresh(), opts_for({ mime = "image/png", view = function() return gone and "far" or "visible" end }))
    Image.sync_view()
    up(far_key)
    gone = true
    local okb = id_fg_ok(key)
    vim.cmd.colorscheme("default")
    Image.sync_view()
    local ok1, d1 = id_fg_ok(key)
    local ok2, d2 = id_fg_ok(far_key)
    chk(("N5%s after :colorscheme every placeholder image's group still carries its id%s"):format(off and "b" or "a",
        off and " (without the library)" or ""), okb and ok1 and ok2, tostring(d1) .. "; " .. tostring(d2))
    Image.release(key); Image.release(far_key)
    Image._native_off = false
  end

  -- the kitty renderer draws by placement over plain rows: it defines no group
  -- of its own, so a :colorscheme leaves its rows as they were and sends nothing
  fresh_state()
  J.config.image_renderer = "kitty"
  Image.request("n6", fresh(), opts_for({ mime = "image/png", view = function() return "visible" end }))
  Image.sync_view()
  local up6 = up("n6")
  local id6 = Image.image_id_of("n6")
  local rows6 = vim.inspect(Image.rows("n6", "  "))
  vim.wait(100)
  reset()
  vim.cmd.colorscheme("default")
  Image.sync_view()
  vim.wait(200)
  local after6 = Image.rows("n6", "  ") or {}
  local own6 = {}
  for _, row in ipairs(after6) do
    for _, ch in ipairs(row) do if tostring(ch[2]):match("^Jupynvim") then own6[#own6 + 1] = ch[2] end end
  end
  local named6 = id6 ~= nil and next(vim.api.nvim_get_hl(0, { name = "JupynvimImg_" .. id6 })) ~= nil
  chk("N6 the kitty renderer defines no group: after :colorscheme its rows are the same plain rows and nothing is sent again",
      up6 and id6 ~= nil and #after6 > 0 and #own6 == 0 and not named6 and vim.inspect(after6) == rows6
        and count_out("a=t,") == 0 and Image.image_state("n6") == "up",
      vim.inspect({ up6, id6, #after6, own6, named6, same = vim.inspect(after6) == rows6, sent = count_out("a=t,") }))
  Image.release("n6")
  J.config.image_renderer = "placeholder"
end

-- ══ T. the highlight groups of text mode are a pool ══════════════════════
-- Neovim holds about 20,000 highlight groups in all and never gives a name
-- back. Text mode names a group for each pair of colours it draws, a noisy
-- picture has a pair per cell, so those names come from a pool that stays
-- under Job.TX_CAP however many pictures a session shows.
do
  fresh_state()
  Job._reset_groups()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()      -- 160 x 120 px of noise: 40 x 15 cells
  local tt = text_tools()
  local tx_names, chunks_of, hl_of, answers, real_prepare_t = tt.tx_names, tt.chunks_of, tt.hl_of, tt.answers, tt.real_prepare
  local exact, snap, split, bare_chunks = tt.exact, tt.snap, tt.split, tt.bare_chunks
  local srcs, first = {}, 1
  for i = 1, 40 do srcs[i] = fresh(160, 120) end
  local function view_for(i)
    return function()
      local d = i - first
      if d >= 0 and d < 3 then return "visible", 0 end
      if d >= 3 and d < 5 then return "near", d - 2 end
      if d < 0 and d >= -2 then return "near", -d end
      return "far", math.abs(d)
    end
  end
  for i = 1, 40 do
    Image.request("t" .. i, srcs[i], opts_for({ mime = "image/png", renderer = "text", view = view_for(i) }))
  end
  local bad, pairs_all, counted = {}, 0, {}
  local ev0 = R.stat.evictions
  for step = 1, 38 do
    first = step
    Image.sync_view()
    wait(function()
      for i = step, step + 2 do if Image.image_state("t" .. i) ~= "up" then return false end end
      return true
    end, 10000)
    for i = step, step + 2 do
      if not exact("t" .. i) then bad[#bad + 1] = ("step %d t%d %s"):format(step, i, tostring(Image.image_state("t" .. i))) end
      local img = Image._placements["t" .. i]
      if img and img.tx_pairs and not counted[i] then counted[i] = true; pairs_all = pairs_all + img.tx_pairs end
    end
  end
  local g = Job.text_groups()
  chk(("T1 40 noisy pictures scrolled through in text mode (%d colour pairs in all, more than Neovim has groups): every picture in view comes up in its exact colours"):format(pairs_all),
      #bad == 0 and pairs_all > 20000, table.concat(bad, "; "):sub(1, 300))
  chk(("T2 the names made for them stay in the pool: %d made, %d JupynvimTx_ groups in Neovim, at most %d"):format(g.made, tx_names(), Job.TX_CAP),
      g.made <= Job.TX_CAP and tx_names() <= Job.TX_CAP and g.held <= g.made, vim.inspect(g))
  chk("T3 another plugin can still define a group of its own", pcall(vim.api.nvim_set_hl, 0, "SpecOtherPluginGroup", { fg = 0x123456 })
      and vim.api.nvim_get_hl(0, { name = "SpecOtherPluginGroup" }).fg == 0x123456)
  local r1 = Image.rows("t1", "")
  chk("T4 pictures far from the window gave their groups up for it: they show blank rows until they are near again",
      R.stat.evictions > ev0 and Image.image_state("t1") == "sized" and r1 and #r1 == Image.box("t1").rows and r1[1][2] == nil,
      (R.stat.evictions - ev0) .. " evictions, t1 " .. tostring(Image.image_state("t1")))
  first = 1
  Image.sync_view()
  wait(function() return Image.image_state("t1") == "up" end, 10000)
  chk("T5 and come back in their exact colours when scrolled to", exact("t1"), tostring(Image.image_state("t1")))
  -- a real :colorscheme defines again the groups in use only, not every one ever made
  local real_set = vim.api.nvim_set_hl
  local again = 0
  vim.api.nvim_set_hl = function(ns, name, attrs)
    if tostring(name):match("^JupynvimTx_") then again = again + 1 end
    return real_set(ns, name, attrs)
  end
  for i = 1, 40, 2 do Image.release("t" .. i) end        -- (some of the pool is free now)
  local held = Job.text_groups().held
  Image._groups_again()
  vim.api.nvim_set_hl = real_set
  chk(("T6 after :hi clear the groups in use are defined again and no others: %d of %d made"):format(again, Job.text_groups().made),
      again == held and held > 0 and held < Job.text_groups().made, again .. " " .. held)
  for i = 1, 40 do Image.release("t" .. i) end
  chk("T7 released pictures hold nothing of the pool", Job.text_groups().held == 0, vim.inspect(Job.text_groups()))

  -- a picture that is free again after :hi clear emptied its groups gets them defined when it comes back
  fresh_state()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
  local again_src = fresh(160, 120)
  Image.request("t8", again_src, opts_for({ mime = "image/png", renderer = "text" }))
  Image.sync_view()
  up("t8")
  Image.release("t8")
  vim.cmd.colorscheme("default")
  Image.request("t8", again_src, opts_for({ mime = "image/png", renderer = "text" }))
  Image.sync_view()
  up("t8")
  chk("T8 a picture released before a :colorscheme and shown again after it has its colours (its free groups are defined again when taken)",
      exact("t8"), tostring(Image.image_state("t8")))
  Image.release("t8")

  -- the pictures in view fill the pool: the next one is drawn from the fixed set, and exact once they leave room
  fresh_state()
  Job._reset_groups()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
  local real_cap = Job.TX_CAP
  Job.TX_CAP = 900                               -- one picture's pairs (about 600), not two
  local away = false
  Image.request("tc1", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return away and "far" or "visible" end }))
  Image.sync_view()
  up("tc1")
  local tx_defs = 0
  vim.api.nvim_set_hl = function(ns, name, attrs)
    if tostring(name):match("^JupynvimTx_") then tx_defs = tx_defs + 1 end
    return real_set(ns, name, attrs)
  end
  Image.request("tc2", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return "visible" end }))
  Image.sync_view()
  up("tc2")
  vim.wait(100)
  vim.api.nvim_set_hl = real_set
  local ok9, two9, cells9 = split("tc2")
  chk(("T9 a picture whose pairs do not fit the pool beside those in view keeps both pixels of every cell: each of its %d cells takes its upper colour from a foreground group and its lower from a background group of the fixed set (%d cells of two colours), and no group of the pool is defined for it on the way"):format(cells9, two9),
      Image.image_state("tc2") == "up" and ok9 and cells9 == 600 and two9 > 500 and Image.image_state("tc1") == "up" and exact("tc1") and tx_defs == 0,
      ("tc2 %s split %s, tc1 %s, %d pool groups defined, %s"):format(tostring(Image.image_state("tc2")), tostring(ok9),
        tostring(Image.image_state("tc1")), tx_defs, vim.inspect(Job.text_groups())))
  -- while the pictures in view leave no room for its pairs it is not asked for again, however long it stays
  local clock9, real_now9 = Image._now_ms(), Image._now_ms
  Image._now_ms = function() return clock9 end
  local p29 = R.stat.prepares
  for _ = 1, 4 do
    clock9 = clock9 + 1500
    Image.sync_view()
    vim.wait(80)
    wait(function() return Image.image_state("tc2") == "up" end, 5000)
  end
  Image._now_ms = real_now9
  chk("T29 a picture drawn from the fixed set that cannot fit the pool beside the pictures in view is not prepared again: 0 PREPAREs in four looks over six seconds",
      R.stat.prepares - p29 == 0 and split("tc2"), (R.stat.prepares - p29) .. " PREPAREs")
  away = true
  local p9 = R.stat.prepares
  Image.sync_view()
  local mid = chunks_of("tc2")
  local mid_ok = Image.image_state("tc2") ~= "up" and #mid > 0 and type(mid[1][2]) == "table" and tostring(mid[1][2][1]):match("^JupynvimTf_") ~= nil
  wait(function() return Image.image_state("tc2") == "up" and not Image._placements.tc2.tx_coarse end, 10000)
  vim.wait(100)
  Image.sync_view()
  vim.wait(100)
  chk("T10 once the pictures in view leave room it is drawn again in its exact colours: one PREPARE, its rows from the fixed set shown until then",
      mid_ok and R.stat.prepares - p9 == 1 and exact("tc2") and Image.image_state("tc1") == "sized",
      ("fixed-set rows meanwhile %s, %d PREPAREs, tc2 exact %s, tc1 %s"):format(tostring(mid_ok), R.stat.prepares - p9, tostring(exact("tc2")),
        tostring(Image.image_state("tc1"))))
  Image.release("tc1"); Image.release("tc2")

  -- a picture near the window is prepared only while the pool has room for it
  fresh_state()
  Job._reset_groups()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
  Job.TX_CAP = 900
  Image.request("tn1", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return "visible", 0 end }))
  Image.sync_view()
  up("tn1")
  local pn = R.stat.prepares
  Image.request("tn2", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return "near", 4 end }))
  Image.request("tn3", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return "near", 2 end }))
  Image.sync_view()
  vim.wait(200)
  local none = R.stat.prepares - pn
  Job.TX_CAP = 1300                              -- now one more picture's cells fit (600), not two
  Image.sync_view()
  wait(function() return Image.image_state("tn3") == "up" end, 10000)
  vim.wait(200)
  Image.sync_view()
  vim.wait(100)
  chk("T11 a picture near the window is prepared only while the pool has room for its cells: none of two with room for 300, the nearer one with room for 700",
      none == 0 and R.stat.prepares - pn == 1 and exact("tn3") and Image.image_state("tn2") == "sized" and exact("tn1"),
      ("%d before, %d after, tn3 %s, tn2 %s"):format(none, R.stat.prepares - pn, tostring(Image.image_state("tn3")), tostring(Image.image_state("tn2"))))
  Image.release("tn1"); Image.release("tn2"); Image.release("tn3")
  -- and what is on its way to the pool counts: a picture in view just started leaves no room for the one near it
  fresh_state()
  Job._reset_groups()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
  Job.TX_CAP = 900
  local pw = R.stat.prepares
  Image.request("tw1", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return "visible", 0 end }))
  Image.request("tw2", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return "near", 1 end }))
  Image.sync_view()
  local started_w = R.stat.prepares - pw
  up("tw1")
  vim.wait(200)
  chk("T11b the cells of a picture on its way count against the pool: of one in view and one near it with room for 900, one PREPARE",
      started_w == 1 and R.stat.prepares - pw == 1 and exact("tw1") and Image.image_state("tw2") == "sized",
      ("%d started, %d in all, tw2 %s"):format(started_w, R.stat.prepares - pw, tostring(Image.image_state("tw2"))))
  Image.release("tw1"); Image.release("tw2")
  -- the slots of pictures far from the window count as room for one near it, which takes theirs when it lands
  fresh_state()
  Job._reset_groups()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
  Job.TX_CAP = 1300
  local y_far = false
  Image.request("ty1", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function()
    if y_far then return "far", 9 end
    return "visible", 0
  end }))
  Image.request("ty2", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return "visible", 0 end }))
  Image.sync_view()
  up("ty1"); up("ty2")                            -- 1200 slots held, 100 free
  y_far = true
  local py = R.stat.prepares
  Image.request("ty3", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return "near", 1 end }))
  Image.sync_view()
  wait(function() return Image.image_state("ty3") == "up" end, 10000)
  chk("T11c the slots of a picture far from the window count as room for one near it: it is prepared, in its exact colours, and the far one gave its slots up",
      R.stat.prepares - py == 1 and exact("ty3") and Image.image_state("ty1") == "sized" and exact("ty2"),
      ("%d PREPAREs, ty3 %s, ty1 %s"):format(R.stat.prepares - py, tostring(Image.image_state("ty3")), tostring(Image.image_state("ty1"))))
  Image.release("ty1"); Image.release("ty2"); Image.release("ty3")
  -- a picture that was drawn before is let in by the colour pairs it had, not by one slot a cell
  fresh_state()
  Job._reset_groups()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
  Job.TX_CAP = real_cap
  local z_where = "visible"
  Image.request("tz1", PLOT, opts_for({ mime = "image/png", renderer = "text", view = function() return z_where, 1 end }))
  Image.sync_view()
  up("tz1")
  local z_img = Image._placements.tz1
  local z_pairs, z_cells = z_img and z_img.tx_pairs or 0, Image.box("tz1").cols * Image.box("tz1").rows
  z_where = "far"
  Job.TX_CAP = z_pairs + 300                      -- the next picture's 600 pairs need the plot's slots
  Image.request("tz2", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return "visible", 0 end }))
  Image.sync_view()
  up("tz2")
  local z_gone = Image.image_state("tz1") == "sized"
  Job.TX_CAP = 600 + z_pairs + 10                 -- room for the plot's pairs again, far from one slot a cell
  z_where = "near"
  local pz = R.stat.prepares
  Image.sync_view()
  wait(function() return Image.image_state("tz1") == "up" end, 10000)
  chk(("T11d a picture drawn before is let in near the window by the pairs it had (%d), not by its cells (%d): one PREPARE with room for %d"):format(
        z_pairs, z_cells, z_pairs + 10),
      z_pairs > 0 and z_pairs + 10 < z_cells and z_gone and R.stat.prepares - pz == 1 and exact("tz1") and exact("tz2"),
      ("gone before %s, %d PREPAREs, tz1 %s"):format(tostring(z_gone), R.stat.prepares - pz, tostring(Image.image_state("tz1"))))
  Image.release("tz1"); Image.release("tz2")

  -- a picture that lands near the window takes no groups from another near it (each would take the other's in turn)
  fresh_state()
  Job._reset_groups()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
  Job.TX_CAP = 900
  local a_near, b_near = false, false
  Image.request("tp1", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return a_near and "near" or "visible", 1 end }))
  Image.sync_view()
  up("tp1")
  a_near = true
  Image.request("tp2", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return b_near and "near" or "visible", 2 end }))
  Image.sync_view()                              -- tp2 is in view: its PREPARE starts
  b_near = true
  Image.sync_view()                              -- scrolled on before it lands: both are near now
  wait(function() return Image.image_state("tp2") == "up" end, 10000)
  chk("T12 a picture that lands near the window takes no groups from another near it: the first keeps its colours, the one landing is drawn from the fixed set",
      exact("tp1") and split("tp2"), ("tp1 %s exact %s, tp2 %s split %s"):format(tostring(Image.image_state("tp1")), tostring(exact("tp1")),
        tostring(Image.image_state("tp2")), tostring((split("tp2")))))
  -- (only a picture in view is drawn again in its exact colours: one near the window would land near and take no room)
  local clock_p, real_now_p = Image._now_ms(), Image._now_ms
  Image._now_ms = function() return clock_p end
  local pp12 = R.stat.prepares
  for _ = 1, 3 do
    clock_p = clock_p + 1500
    Image.sync_view()
    vim.wait(80)
    wait(function() return Image.image_state("tp2") == "up" end, 5000)
  end
  Image._now_ms = real_now_p
  chk("T12b a picture near the window drawn from the fixed set is not prepared again while it is out of view: 0 PREPAREs in three looks over four seconds",
      R.stat.prepares - pp12 == 0 and split("tp2"), (R.stat.prepares - pp12) .. " PREPAREs")
  Image.release("tp1"); Image.release("tp2")

  -- a picture drawn from the fixed set that comes out so again is not asked for again and again: once a second at most
  fresh_state()
  Job._reset_groups()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
  Job.TX_CAP = 900
  local clock_r, real_now_r = 50000, Image._now_ms
  Image._now_ms = function() return clock_r end
  local real_rows_r = Job.text_rows
  Job.text_rows = function(res)                 -- (the pool takes nothing: every picture comes from the fixed set)
    local cap = Job.TX_CAP
    Job.TX_CAP = 0
    local rows = real_rows_r(res)
    Job.TX_CAP = cap
    return rows, nil
  end
  Image.request("tr1", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return "visible", 0 end }))
  Image.sync_view()
  up("tr1")
  local pr = R.stat.prepares
  for _ = 1, 5 do
    Image.sync_view()
    wait(function() return Image.image_state("tr1") == "up" end, 5000)
    vim.wait(30)
  end
  local in_a_second = R.stat.prepares - pr
  clock_r = clock_r + 1000
  Image.sync_view()
  wait(function() return Image.image_state("tr1") == "up" end, 5000)
  vim.wait(30)
  Image.sync_view()
  wait(function() return Image.image_state("tr1") == "up" end, 5000)
  chk("T18 a picture drawn from the fixed set that comes out so again is asked for once a second at most: 1 PREPARE in five looks, 1 more a second later",
      in_a_second == 1 and R.stat.prepares - pr == 2 and split("tr1"), ("%d, then %d in all"):format(in_a_second, R.stat.prepares - pr))
  Job.text_rows = real_rows_r
  Image._now_ms = real_now_r
  Image.release("tr1")

  -- the pool as the library's rows use it: a hold is given back once; one from before a reset changes nothing
  Job._reset_groups()
  Job.TX_CAP = 900
  local res_a = { runs = { { { 3, 0x112233, 0x445566, 1, 2 }, { 2, 0x010203, 0x040506, 3, 4 } } } }
  local rows_a, hold_a = Job.text_rows(res_a)
  local held_a = Job.text_groups().held
  local _, hold_b = Job.text_rows({ runs = { { { 1, 0x112233, 0x445566, 1, 2 } } } })      -- shares the first pair
  Job.text_release(hold_a)
  Job.text_release(hold_a)                        -- (a second time: nothing more is given back)
  local held_b = Job.text_groups().held
  Job._reset_groups()
  Job.text_release(hold_b)                        -- (a hold of the pool before the reset)
  local _, hold_c = Job.text_rows(res_a)
  chk("T19 a hold gives its slots back once, a pair two pictures share stays held, and a hold from before a reset touches nothing",
      rows_a and #rows_a[1] == 2 and rows_a[1][1][1] == Job.HALF:rep(3) and held_a == 2 and held_b == 1
        and Job.text_groups().held == 2 and Job.text_room() == 898 and hold_c ~= nil,
      vim.inspect({ held_a, held_b, Job.text_groups(), Job.text_room() }))
  Job.text_release(hold_c)
  -- a slot defined again for another pair no longer answers for the pair it had
  Job._reset_groups()
  Job.TX_CAP = 1
  local _, hold_d = Job.text_rows({ runs = { { { 1, 0x111111, 0x222222, 233, 235 } } } })
  Job.text_release(hold_d)
  local _, hold_e = Job.text_rows({ runs = { { { 1, 0x333333, 0x444444, 236, 238 } } } })      -- (the one slot, for another pair)
  Job.text_release(hold_e)
  local rows_f, hold_f = Job.text_rows({ runs = { { { 1, 0x111111, 0x222222, 233, 235 } } } })
  local hl_f = hold_f and hl_of(rows_f[1][1][2]) or {}
  chk("T19b a slot defined again for another pair no longer answers for the pair it had: the first pair, asked for again, is drawn in its own colours",
      hold_d ~= nil and hold_e ~= nil and hold_f ~= nil and hl_f.fg == 0x111111 and hl_f.bg == 0x222222 and Job.text_groups().made == 1,
      vim.inspect(hl_f) .. vim.inspect(Job.text_groups()))
  Job.text_release(hold_f)
  -- of the free slots the one free for longest is defined again, so a pair released last is still there when it comes back
  Job._reset_groups()
  Job.TX_CAP = 2
  local _, hold_g = Job.text_rows({ runs = { { { 1, 0x010101, 0x020202, 232, 232 } } } })
  local _, hold_h = Job.text_rows({ runs = { { { 1, 0x030303, 0x040404, 232, 232 } } } })
  Job.text_release(hold_g)                         -- (free for longest)
  Job.text_release(hold_h)
  local defs_o, real_set_o = 0, vim.api.nvim_set_hl
  vim.api.nvim_set_hl = function(ns, name, attrs)
    if tostring(name):match("^JupynvimTx_") then defs_o = defs_o + 1 end
    return real_set_o(ns, name, attrs)
  end
  local _, hold_i = Job.text_rows({ runs = { { { 1, 0x050505, 0x060606, 232, 232 } } } })      -- a new pair: one definition
  local rows_j, hold_j = Job.text_rows({ runs = { { { 1, 0x030303, 0x040404, 232, 232 } } } }) -- the pair released last: none
  vim.api.nvim_set_hl = real_set_o
  local hl_j = hold_j and hl_of(rows_j[1][1][2]) or {}
  local g_j, room_j = Job.text_groups(), Job.text_room()
  chk("T19c of two free slots the one free for longest is defined for a new pair: the pair released last is still defined when it comes back (1 definition for the two), and both slots count as held again",
      hold_i ~= nil and hold_j ~= nil and defs_o == 1 and hl_j.fg == 0x030303 and hl_j.bg == 0x040404 and g_j.held == 2 and room_j == 0,
      defs_o .. " definitions " .. vim.inspect(hl_j) .. vim.inspect(g_j) .. " room " .. tostring(room_j))
  Job.text_release(hold_i); Job.text_release(hold_j)
  -- a pair that several runs of one picture use is one slot of its hold (the hold's length is what the picture counts for in the pool)
  Job._reset_groups()
  Job.TX_CAP = 900
  local rows_k, hold_k = Job.text_rows({ runs = {
    { { 1, 0x101010, 0x202020, 233, 234 }, { 1, 0x303030, 0x404040, 236, 238 }, { 2, 0x101010, 0x202020, 233, 234 } },
    { { 4, 0x101010, 0x202020, 233, 234 } },
  } })
  local held_k = Job.text_groups().held
  Job.text_release(hold_k)
  chk("T19d a colour pair that several runs of one picture use is held once by it: 2 slots in the hold for 4 runs of 2 pairs, the same group for the runs that share one, none held after its release",
      hold_k ~= nil and #hold_k == 2 and held_k == 2 and rows_k[1][1][2] == rows_k[1][3][2] and rows_k[1][1][2] == rows_k[2][1][2]
        and rows_k[1][1][2] ~= rows_k[1][2][2] and Job.text_groups().held == 0,
      vim.inspect({ hold_k and #hold_k, held_k, Job.text_groups() }))
  do  -- (a block of its own: a function holds 200 local variables at most)
  -- a pair whose slot was defined again for another pair counts as not held, whoever holds that slot now
  Job._reset_groups()
  Job.TX_CAP = 2
  local _, hold_l = Job.text_rows({ runs = { { { 1, 0x0a0a0a, 0x0b0b0b, 232, 232 }, { 1, 0x0c0c0c, 0x0d0d0d, 232, 232 } } } })
  Job.text_release(hold_l)
  local _, hold_m = Job.text_rows({ runs = { { { 1, 0x0e0e0e, 0x0f0f0f, 232, 232 } } } })      -- (takes the slot of the first pair, and holds it)
  local need_l = Job.text_need({ runs = { { { 1, 0x0a0a0a, 0x0b0b0b, 232, 232 } } } })
  local need_m = Job.text_need({ runs = { { { 1, 0x0e0e0e, 0x0f0f0f, 232, 232 } } } })
  chk("T19e a pair whose slot was defined again for another pair, which a picture holds, counts as a pair no picture holds (1 slot needed); the pair that slot carries now needs none",
      hold_l ~= nil and hold_m ~= nil and need_l == 1 and need_m == 0, vim.inspect({ need_l, need_m, Job.text_groups() }))
  Job.text_release(hold_m)
  -- the keys that slots leave behind when they are defined again are dropped together, and the keys in use stay
  Job._reset_groups()
  Job.TX_CAP = 100
  local function pairs_pic(k)
    local runs = {}
    for i = 1, 100 do runs[i] = { 1, 0x200000 + k * 256 + i, 0x700000 + k * 256 + i, 16, 231 } end
    return { runs = { runs } }
  end
  local stale_max, stale_seen, all_pool = 0, 0, true
  for k = 1, 300 do
    local _, h = Job.text_rows(pairs_pic(k))
    if not h then all_pool = false end
    local st = Job.text_groups().stale or math.huge
    if st > stale_max then stale_max = st end
    if st > 0 then stale_seen = stale_seen + 1 end
    Job.text_release(h)
  end
  local defs_s, real_set_s = 0, vim.api.nvim_set_hl
  vim.api.nvim_set_hl = function(ns, name, attrs)
    if tostring(name):match("^JupynvimTx_") then defs_s = defs_s + 1 end
    return real_set_s(ns, name, attrs)
  end
  local rows_s, hold_s = Job.text_rows(pairs_pic(300))                  -- the picture taken in last, again
  vim.api.nvim_set_hl = real_set_s
  local right_s = hold_s ~= nil
  for i = 1, 100 do
    local hl = hold_s and hl_of(rows_s[1][i][2]) or {}
    if hl.fg ~= 0x200000 + 300 * 256 + i or hl.bg ~= 0x700000 + 300 * 256 + i then right_s = false end
  end
  chk(("T19f 30,000 colour pairs through a pool of 100 slots: the keys the slots left behind are dropped together (never more than %s of them kept, the pool's slots), and the pairs of the picture taken in last still answer (0 definitions when it comes back, its colours right)"):format(tostring(stale_max)),
      all_pool and stale_max <= 100 and stale_seen > 250 and defs_s == 0 and right_s and Job.text_groups().made == 100,
      vim.inspect({ all_pool, stale_max, stale_seen, defs_s, right_s, Job.text_groups() }))
  Job.text_release(hold_s)
  -- Taking a picture into a full pool: the keys its slots answered for stay in the pool's table of pairs and are
  -- dropped together once they are as many as the slots (taken out one by one, the table stayed at one size and
  -- was rebuilt for almost every new pair: with 4096 slots, a power of two, 4096 rebuilds a picture, 300 ms).
  -- Decided by the counts of that work; the two times are printed, not judged.
  Job._reset_groups()
  Job.TX_CAP = 4096
  local function big_pic(k)
    local rows = {}
    for r = 1, 64 do
      local runs = {}
      for i = 1, 64 do
        local n = (r - 1) * 64 + i
        runs[i] = { 1, (k * 0x010101 + n * 7) % 0x1000000, (k * 0x020305 + n * 13) % 0x1000000, 16, 231 }
      end
      rows[r] = runs
    end
    return { runs = rows }
  end
  local _, hold_p = Job.text_rows(big_pic(1))
  local made_p, keys_p = Job.text_groups().made, Job._keys()
  Job.text_release(hold_p)
  local t_new, t_base = math.huge, math.huge
  local seen_p = {}
  for k = 2, 5 do
    local pic = big_pic(k)
    Job.text_need(pic)
    local t0 = vim.uv.hrtime()
    local _, h = Job.text_rows(pic)
    local d = (vim.uv.hrtime() - t0) / 1e6
    if d < t_new then t_new = d end
    local g = Job.text_groups()
    seen_p[#seen_p + 1] = ("%s %d made, %d old keys, %d keys"):format(h and "pooled" or "not pooled", g.made, g.stale, Job._keys())
    Job.text_release(h)
    -- (for comparison: 4096 groups of the pool defined for other colours, nothing else)
    t0 = vim.uv.hrtime()
    for n = 1, 4096 do vim.api.nvim_set_hl(0, "JupynvimTx_" .. n, { fg = (k * 3 + n) % 0x1000000, bg = n, ctermfg = 16, ctermbg = 231 }) end
    d = (vim.uv.hrtime() - t0) / 1e6
    if d < t_base then t_base = d end
  end
  chk(("T30 a picture of 4096 new colour pairs taken into a pool whose 4096 slots are all defined for other pairs leaves the 4096 old keys in the table (8192 keys), and each picture after it drops the old keys together once they outnumber the slots (4095, 4094 and 4093 old keys left; 8191, 8190 and 8189 keys), all four pooled with no new name; printed only: %.1f ms a picture against %.1f ms for defining 4096 groups (fastest of 4)"):format(t_new, t_base),
      made_p == 4096 and keys_p == 4096 and seen_p[1] == "pooled 4096 made, 4096 old keys, 8192 keys" and seen_p[2] == "pooled 4096 made, 4095 old keys, 8191 keys"
        and seen_p[3] == "pooled 4096 made, 4094 old keys, 8190 keys" and seen_p[4] == "pooled 4096 made, 4093 old keys, 8189 keys",
      ("%d made, %d keys; %s"):format(made_p, keys_p, table.concat(seen_p, "; ")))
  end
  do
    -- A picture of text mode is rows of text: the terminal holds nothing of it, so nothing is written to the
    -- terminal when it goes (released, or replaced by the one drawn for another canvas colour after a
    -- :colorscheme). On Neovim 0.11 a write of the plugin lands in the middle of the editor's own, and a delete
    -- for an image the terminal never had cut the colours of the cells being drawn (stray characters in the
    -- pictures on a real screen).
    fresh_state()
    Job._reset_groups()
    Job.TX_CAP = real_cap
    Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
    local src_w = fresh(160, 120)
    Image.request("tw1", src_w, opts_for({ mime = "image/png", renderer = "text" }))
    Image.request("tw2", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text" }))
    Image.sync_view()
    local up_w = up("tw1") and up("tw2")
    local id_w = Image._placements.tw1 and Image._placements.tw1.image_id
    reset()
    local bg_w = vim.api.nvim_get_hl(0, { name = "Normal", link = false }).bg
    -- (the canvas moves: both are drawn again over it; as a :colorscheme does it, so a palette that has
    -- derived its tokens takes the new canvas and says so)
    vim.api.nvim_set_hl(0, "Normal", { bg = 0x203040 })
    vim.api.nvim_exec_autocmds("ColorScheme", { modeline = false })
    Image.sync_view()
    local again_w = wait(function()
      local a, b = Image._placements.tw1, Image._placements.tw2
      return a and b and a.state == "up" and b.state == "up" and a.image_id ~= id_w and exact("tw1") and exact("tw2")
    end, 10000)
    Image.release("tw1")
    vim.wait(300, function() return false end, 20)
    local wrote = table.concat(ui_out)
    chk("T31 a picture of text mode that is replaced (drawn again over another canvas colour) or released writes nothing to the terminal: no delete of an image the terminal never had",
        up_w and again_w and count_out("a=d") == 0 and count_out("_G") == 0,
        ("up %s, drawn again %s, %d deletes, written: %s; palette %s"):format(tostring(up_w), tostring(again_w), count_out("a=d"), vim.inspect(wrote:sub(1, 200)),
          package.loaded["jupynvim.palette"] and tostring(package.loaded["jupynvim.palette"].info().generation) or "not loaded"))
    Image.release("tw2")
    -- the canvas back, and the palette's tokens with it (its derivation answers later: waited for, so
    -- that its news does not reach the pictures of the next check)
    local P = package.loaded["jupynvim.palette"]
    local gen0 = P and P.info().generation
    vim.api.nvim_set_hl(0, "Normal", bg_w and { bg = bg_w } or {})
    vim.api.nvim_exec_autocmds("ColorScheme", { modeline = false })
    if P then wait(function() return P.info().generation ~= gen0 end, 5000) end
    vim.wait(100)
    Job._reset_groups()
  end
  do
    -- an ordinary session asks for no characters: plot.png and photo.jpg in text mode, with the table of groups
    -- as Neovim has it, are one PREPARE each, none with bit 4, and no answer holds characters
    fresh_state()
    Job._reset_groups()
    Job.TX_CAP = real_cap
    Image._cell_override = { w = 10, h = 20 }; Image.read_cell()
    local n0 = #tt.reqs
    Image.request("tb1", PLOT, opts_for({ mime = "image/png", renderer = "text" }))
    Image.request("tb2", PHOTO, opts_for({ mime = "image/png", renderer = "text" }))
    Image.sync_view()
    local up_b = up("tb1") and up("tb2")
    local flagged_b, held_b = 0, 0
    for i = n0 + 1, #tt.reqs do
      if bit.band(tt.reqs[i].flags or 0, FLAG_BLOCKS) ~= 0 then flagged_b = flagged_b + 1 end
    end
    for _, key in ipairs({ "tb1", "tb2" }) do
      local res = tt.answers[Image.image_id_of(key)]
      if not res or res.blocks then held_b = held_b + 1 end
    end
    local ok_w, wanted_b = pcall(function() return Job.blocks_wanted() end)
    chk("T31b an ordinary session sends no flag: plot.png and photo.jpg in text mode are one PREPARE each, none with bit 4, and no answer holds block characters, the pictures drawn in the pool's exact colours, and the next PREPARE would not ask for them",
        up_b and #tt.reqs - n0 == 2 and flagged_b == 0 and held_b == 0 and exact("tb1") and exact("tb2") and ok_w and wanted_b == false,
        ("up %s, %d PREPAREs, %d flagged, %d answers with characters or missing"):format(tostring(up_b), #tt.reqs - n0, flagged_b, held_b))
    Image.release("tb1"); Image.release("tb2")
    Job._reset_groups()
  end
  -- the fixed set: each half of a cell at 4 bits a channel (the nearest step), its 256-colour index, cells alike joined
  Job._reset_groups()
  Job.TX_CAP = 0
  local rows_c, hold_n = Job.text_rows({ runs = { {
    { 2, 0xff0000, 0x0000ff, 196, 21 }, { 1, 0xff0707, 0x0808f8, 196, 21 }, { 1, 0x808080, 0x808080, 244, 244 },
    { 4, 0x0000ff, 0xff0000, 21, 196 }, { 1, 0x0d0d0d, 0x040404, 233, 232 },
  } } })
  local c1, c2, c3, c4 = rows_c[1][1] or {}, rows_c[1][2] or {}, rows_c[1][3] or {}, rows_c[1][4] or {}
  local function pair_of(ch) return type(ch[2]) == "table" and (tostring(ch[2][1]) .. " " .. tostring(ch[2][2])) or tostring(ch[2]) end
  local f_red, b_blue, f_grey, b_grey = hl_of("JupynvimTf_f00"), hl_of("JupynvimTb_00f"), hl_of("JupynvimTf_888"), hl_of("JupynvimTb_888")
  chk("T20 the fixed set: red over blue is JupynvimTf_f00 (fg #ff0000, index 196, no bg) over JupynvimTb_00f (bg #0000ff, index 21, no fg) and joins the like cell after it, grey #808080 is _888 (index 245), blue over red keeps its halves, #0d0d0d over #040404 is _111 over _000 (the nearest step)",
      hold_n == nil and #rows_c[1] == 4 and c1[1] == Job.HALF:rep(3) and pair_of(c1) == "JupynvimTf_f00 JupynvimTb_00f"
        and f_red.fg == 0xff0000 and f_red.ctermfg == 196 and f_red.bg == nil and f_red.ctermbg == nil
        and b_blue.bg == 0x0000ff and b_blue.ctermbg == 21 and b_blue.fg == nil and b_blue.ctermfg == nil
        and c2[1] == Job.HALF and pair_of(c2) == "JupynvimTf_888 JupynvimTb_888" and f_grey.fg == 0x888888 and f_grey.ctermfg == 245
        and b_grey.bg == 0x888888 and b_grey.ctermbg == 245
        and c3[1] == Job.HALF:rep(4) and pair_of(c3) == "JupynvimTf_00f JupynvimTb_f00"
        and c4[1] == Job.HALF and pair_of(c4) == "JupynvimTf_111 JupynvimTb_000" and hl_of("JupynvimTf_111").fg == 0x111111
        and Job.text_groups().fixed == 8,
      vim.inspect(rows_c[1]) .. " " .. vim.inspect(f_red) .. vim.inspect(b_blue) .. vim.inspect(Job.text_groups()))
  Job._reset_groups()
  Job.TX_CAP = 0
  Job.text_rows({ runs = { { { 1, 0x000000, 0xffffff, 16, 231 }, { 1, 0x3399cc, 0x111111, 68, 233 }, { 1, 0xeeeeee, 0x000000, 255, 16 } } } })
  chk("T20c the 256-colour index of a colour of the fixed set: black 16, white 231, #3399cc 68 (steps 1, 2, 4 of the colour cube), grey #111111 233, grey #eeeeee 255",
      hl_of("JupynvimTf_000").ctermfg == 16 and hl_of("JupynvimTb_fff").ctermbg == 231 and hl_of("JupynvimTf_39c").ctermfg == 68
        and hl_of("JupynvimTb_111").ctermbg == 233 and hl_of("JupynvimTf_eee").ctermfg == 255,
      vim.inspect({ hl_of("JupynvimTf_000"), hl_of("JupynvimTb_fff"), hl_of("JupynvimTf_39c"), hl_of("JupynvimTb_111"), hl_of("JupynvimTf_eee") }))
  -- a cell Neovim has no name left for is the character of its byte of the answer, without colour; such cells side
  -- by side are one chunk, and the names made before still draw
  Job._reset_groups()
  Job.TX_CAP = 0
  vim.api.nvim_set_hl = function(ns, name, attrs)
    if name == "JupynvimTb_00f" then error("Invalid highlight name: '" .. name .. "'") end
    return real_set(ns, name, attrs)
  end
  -- (the engine's bytes, made here: cell 3 is U+2580, cell 4 a space, cell 5 U+259F, cells 1, 2 and 6 are not read)
  local made_b = string.char(9, 9, 1, 0, 32, 9)
  local rows_p = Job.text_rows({ text = true, cols = 6, rows = 1, blocks = made_b, runs = { {
    { 1, 0xff0000, 0x00ff00, 196, 46 }, { 1, 0x00ff00, 0xff0000, 46, 196 },      -- (names made while Neovim takes them)
    { 1, 0xff0000, 0x0000ff, 196, 21 }, { 2, 0x00ff00, 0x0000ff, 46, 21 },        -- no name for the lower blue
    { 1, 0xff0000, 0x00ff00, 196, 46 },
  } } })
  local rows_nb = Job.text_rows({ text = true, cols = 6, rows = 1, runs = { {
    { 1, 0xff0000, 0x00ff00, 196, 46 }, { 1, 0x00ff00, 0xff0000, 46, 196 },
    { 1, 0xff0000, 0x0000ff, 196, 21 }, { 2, 0x00ff00, 0x0000ff, 46, 21 },
    { 1, 0xff0000, 0x00ff00, 196, 46 },
  } } })
  vim.api.nvim_set_hl = real_set
  local rp = rows_p[1]
  do
    local want_p = tt.blockch(1) .. tt.blockch(0) .. tt.blockch(32)
    chk("T20b a cell Neovim has no name left for is the character of its byte of the answer, without colour: red over blue and green over blue (two cells) with the blue refused are one chunk in Normal, U+2580, a space and U+259F (bytes 3 to 5 of the row), the cells whose names were made before keep their colours, and an answer with no characters gives nothing (nil, nil, \"blocks\")",
        #rp == 4 and pair_of(rp[1]) == "JupynvimTf_f00 JupynvimTb_0f0" and pair_of(rp[2]) == "JupynvimTf_0f0 JupynvimTb_f00"
          and rp[3][1] == want_p and want_p == "\u{2580} \u{259f}" and rp[3][2] == "Normal" and rp[4][1] == Job.HALF and pair_of(rp[4]) == "JupynvimTf_f00 JupynvimTb_0f0"
          and Job.text_groups().fixed == 4 and rows_nb == nil,
        vim.inspect(rp) .. vim.inspect(Job.text_groups()))
  end
  Job.TX_CAP = real_cap
  Job._reset_groups()

  -- the terminal's storage is never made by taking a text picture away (it holds nothing there)
  fresh_state()
  Image._cell_override = { w = 13, h = 33 }; Image.read_cell()
  local canvas_m = 13 * 13 * 4 * 33 * 4
  Image._storage_override = math.floor(canvas_m / 0.8) + 10      -- one canvas
  local away_m = false
  Image.request("tm1", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return away_m and "far" or "visible" end }))
  Image.sync_view()
  up("tm1")
  Image.request("tm2", fresh(160, 120), opts_for({ mime = "image/png", view = function() return away_m and "far" or "visible" end }))
  Image.sync_view()
  up("tm2")
  away_m = true
  Image.request("tm3", fresh(160, 120), opts_for({ mime = "image/png", view = function() return "visible" end }))
  Image.sync_view()
  up("tm3")
  chk("T21 room in the terminal is made by the image out of view, not by the text picture (which holds nothing there)",
      Image.image_state("tm1") == "up" and Image.image_state("tm2") == "sized" and Image.image_state("tm3") == "up",
      ("tm1 %s tm2 %s tm3 %s"):format(tostring(Image.image_state("tm1")), tostring(Image.image_state("tm2")), tostring(Image.image_state("tm3"))))
  Image.release("tm1"); Image.release("tm2"); Image.release("tm3")
  Image._storage_override = nil

  -- the placeholder renderer's groups, one per image id, stay as many as the
  -- images held: an id that is freed is the next one taken
  fresh_state()
  R.free, R.free_at, R.free_n = {}, 1, 0         -- (no id freed earlier waits to be taken first)
  local function img_names() return #vim.fn.getcompletion("JupynvimImg_", "highlight") end
  local names0, all_up, ids_seen = img_names(), true, {}
  for _ = 1, 60 do
    Image.request("tg", fresh(40, 30), opts_for({ mime = "image/png" }))
    Image.sync_view()
    if not (up("tg") and Image.rows("tg", "")) then all_up = false end
    ids_seen[Image.image_id_of("tg") or 0] = true
    Image.release("tg")
  end
  local n_ids = 0
  for _ in pairs(ids_seen) do n_ids = n_ids + 1 end
  local again_img = 0
  vim.api.nvim_set_hl = function(ns, name, attrs)
    if tostring(name):match("^JupynvimImg_") then again_img = again_img + 1 end
    return real_set(ns, name, attrs)
  end
  Image._groups_again()
  vim.api.nvim_set_hl = real_set
  chk("T22 60 images shown one after another use one image id and at most one new placeholder group, and once they are gone :hi clear defines none again",
      all_up and n_ids == 1 and img_names() - names0 <= 1 and again_img == 0,
      ("all up %s, %d ids, %d new names, %d defined again"):format(tostring(all_up), n_ids, img_names() - names0, again_img))

  -- Neovim takes no more group names (another plugin filled its table): the picture still comes up
  fresh_state()
  Job._reset_groups()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
  local refused = 0
  vim.api.nvim_set_hl = function(ns, name, attrs)
    local n = tonumber(tostring(name):match("^JupynvimTx_(%d+)$"))
    if (n and n > 100) or tostring(name):match("^JupynvimT[fb]_") then
      refused = refused + 1
      error("Invalid highlight name: '" .. tostring(name) .. "'")
    end
    return real_set(ns, name, attrs)
  end
  Image.request("tf1", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text" }))
  Image.sync_view()
  local up_f = up("tf1", 5000)
  local refused_1, g_f, room_f = refused, Job.text_groups(), Job.text_room()
  -- (a second picture, with the names still refused)
  Image.request("tf2", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text" }))
  Image.sync_view()
  local up_f2 = up("tf2", 5000)
  vim.api.nvim_set_hl = real_set
  do  -- (a block of its own: a function holds 200 local variables at most)
    -- (each cell against its answer: with no group it is the character of its byte of the answer, in Normal)
    local ok_f, col_f, blk_f, ink_f = tt.mixed("tf1")
    chk("T13 when Neovim takes no more group names the picture still comes up, every cell the engine's block character without colour (its second PREPARE asked for them), and each kind of name is asked for once, not once a cell",
        up_f and Image.image_state("tf1") == "up" and ok_f and col_f == 0 and blk_f == 600 and ink_f > 0 and refused_1 == 2 and g_f.cap == 100,
        ("up %s, state %s, cells right %s, %d in colour, %d blocks (%d not a space), %d refused, cap %d"):format(tostring(up_f), tostring(Image.image_state("tf1")),
          tostring(ok_f), col_f, blk_f, ink_f, refused_1, g_f.cap))
    chk("T13b the slots it took before Neovim refused the next name are given back: none held", g_f.held == 0 and g_f.made == 100, vim.inspect(g_f))
    local ok_f2, col_f2, blk_f2, ink_f2 = tt.mixed("tf2")
    chk("T13c the pool's room is what Neovim left (100 slots), so a second picture of 600 pairs asks for no name again and comes up in the engine's block characters without colour too",
        room_f == 100 and up_f2 and refused == 2 and ok_f2 and col_f2 == 0 and blk_f2 == 600 and ink_f2 > 0,
        ("room %s, up %s, %d refused, cells right %s, %d in colour, %d blocks (%d not a space)"):format(tostring(room_f), tostring(up_f2), refused,
          tostring(ok_f2), col_f2, blk_f2, ink_f2))
  end
  Image.release("tf1"); Image.release("tf2")
  Job._reset_groups()

  -- an error while a prepared picture is taken in fails that picture: it never stays queued
  fresh_state()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
  local real_rows = Job.text_rows
  Job.text_rows = function() error("spec: the rows cannot be made") end
  Image.request("tq1", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text" }))
  Image.sync_view()
  wait(function() return Image.image_state("tq1") == "failed" end, 5000)
  Job.text_rows = real_rows
  local q1 = Image._placements.tq1
  chk("T14 an error while a text picture's rows are made fails that picture: it is not left queued with no job",
      Image.image_state("tq1") == "failed" and q1 and q1.job == nil, tostring(Image.image_state("tq1")))
  Image.request("tq2", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text" }))
  Image.sync_view()
  chk("T15 and the next picture comes up", up("tq2") and exact("tq2"))
  Image.release("tq1"); Image.release("tq2")
  -- the same for an upload: it fails, and the object the library made for it goes
  fresh_state()
  term.reads = false
  local real_prep, made_names = Job.prepare, nil
  Job.prepare = function(src, r, cb, o)
    return real_prep(src, r, function(res, err)
      if res and res.names then made_names = res.names end
      cb(res, err)
    end, o)
  end
  local real_on = Image._on_prepared
  Image._on_prepared = function() Image._on_prepared = real_on; error("spec: the upload cannot be written") end
  Image.request("tq3", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return Image.image_state("tq3") == "failed" end, 5000)
  Image._on_prepared = real_on
  Job.prepare = real_prep
  chk("T16 an error while an upload is taken in fails that image and leaves no shared-memory object of it",
      Image.image_state("tq3") == "failed" and made_names ~= nil and #made_names == 1 and Job.shm_stat(made_names) == 0,
      tostring(Image.image_state("tq3")) .. " " .. vim.inspect(made_names))
  if made_names then pcall(Job.unlink, made_names) end
  term.reads = true
  Image.release("tq3")
  -- an error after the image is in the terminal (here the budget cannot be read when it lands) leaves it up
  fresh_state()
  local real_budget = Image.budget
  Image.request("tq4", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  Image.budget = function() error("spec: no budget") end
  wait(function() return Image.image_state("tq4") ~= "queued" end, 5000)
  Image.budget = real_budget
  chk("T16b an error after an image is in the terminal leaves it up: it is not failed", Image.image_state("tq4") == "up"
      and Image.rows("tq4", "")[1][2] ~= nil, tostring(Image.image_state("tq4")))
  Image.release("tq4")

  -- a terminal attaching sends images again; a text picture is rows of text and stays as it is
  fresh_state()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
  Image.request("tu1", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text", view = function() return "visible" end }))
  Image.sync_view()
  up("tu1")
  local rows_u, pu = vim.inspect(Image.rows("tu1", "")), R.stat.prepares
  vim.api.nvim_exec_autocmds("UIEnter", {})
  local at_once = Image.image_state("tu1")
  Image.sync_view()
  vim.wait(300)
  chk("T17 a terminal attaching leaves a text picture as it is: still up, the same rows, no PREPARE",
      at_once == "up" and Image.image_state("tu1") == "up" and R.stat.prepares == pu and vim.inspect(Image.rows("tu1", "")) == rows_u,
      ("%s then %s, %d PREPAREs"):format(tostring(at_once), tostring(Image.image_state("tu1")), R.stat.prepares - pu))
  Image.release("tu1")

  -- one picture with more colour pairs than the whole pool holds: both pixels of every cell all the same
  fresh_state()
  Job._reset_groups()
  Job.TX_CAP = real_cap
  Image._cell_override = { w = 1, h = 2 }; Image.read_cell()        -- 120 x 160 px, a pixel a half cell: 120 x 80 cells, a colour pair each
  Image.request("tb1", fresh(120, 160), opts_for({ mime = "image/png", renderer = "text", max_cols = 150, view = function() return "visible", 0 end }))
  Image.sync_view()
  up("tb1", 20000)
  local b1 = Image._placements.tb1
  local ok_b1, two_b1, cells_b1 = split("tb1")
  local g_b1 = Job.text_groups()
  chk(("T23 a picture with more colour pairs (%d) than the pool holds (%d), alone in view, keeps both pixels of every cell: %d cells, %d of them of two colours, none of the pool's slots taken"):format(
        b1 and b1.tx_pairs or 0, Job.TX_CAP, cells_b1, two_b1),
      b1 and (b1.tx_pairs or 0) > Job.TX_CAP and ok_b1 and cells_b1 == 120 * 80 and two_b1 > 1000 and g_b1.held == 0 and g_b1.made == 0
        and g_b1.fixed <= 8192,
      ("state %s, split %s, %s"):format(tostring(Image.image_state("tb1")), tostring(ok_b1), vim.inspect(g_b1)))
  Image.release("tb1")
  -- a photograph shown wide at the cell mosh and a terminal that reports no pixels give (10 x 20)
  fresh_state()
  Job._reset_groups()
  Image._cell_override = { w = 10, h = 20 }; Image.read_cell()
  Image.request("tb2", PHOTO, { max_cols = 150, mime = "image/jpeg", meta = { width = 1200 }, renderer = "text", view = function() return "visible", 0 end })
  Image.sync_view()
  up("tb2", 20000)
  local b2 = Image._placements.tb2
  local ok_b2, two_b2, cells_b2 = split("tb2")
  chk(("T23b a photograph shown 1200 px wide at a 10 x 20 cell (%d cells, %d colour pairs) keeps both pixels of every cell: %d cells of two colours, %s names of the fixed set"):format(
        cells_b2, b2 and b2.tx_pairs or 0, two_b2, tostring(Job.text_groups().fixed)),
      b2 and (b2.tx_pairs or 0) > Job.TX_CAP and ok_b2 and cells_b2 == 120 * 80 and two_b2 > 1000,
      ("state %s, split %s, %s"):format(tostring(Image.image_state("tb2")), tostring(ok_b2), vim.inspect(Job.text_groups())))
  -- a real :colorscheme empties every group: the fixed set is defined again, for the rows shown at once and for the picture drawn after it
  vim.cmd.colorscheme("habamax")
  local bare_h, n_h = bare_chunks("tb2")
  up("tb2", 20000)
  vim.wait(100)
  local ok_h = split("tb2")
  vim.cmd.colorscheme("default")
  local bare_d, n_d = bare_chunks("tb2")
  up("tb2", 20000)
  vim.wait(100)
  local ok_d = split("tb2")
  chk(("T24 after a real :colorscheme (habamax, then default) every chunk of a picture drawn from the fixed set keeps both its colours: %d and %d chunks, %d and %d without"):format(
        n_h, n_d, bare_h, bare_d),
      n_h > 1000 and bare_h == 0 and ok_h and n_d > 1000 and bare_d == 0 and ok_d,
      ("split after habamax %s, after default %s"):format(tostring(ok_h), tostring(ok_d)))
  Image.release("tb2")

  -- a picture in view that lands takes the slots of pictures far from the window before those of pictures near it
  fresh_state()
  Job._reset_groups()
  Image._cell_override = { w = 4, h = 8 }; Image.read_cell()
  Job.TX_CAP = 1300
  local cls_o, refreshed = { o1 = "visible", o2 = "visible", o3 = "far" }, {}
  local function opts_o(k)
    return opts_for({ mime = "image/png", renderer = "text",
      view = function() return cls_o[k], cls_o[k] == "visible" and 0 or 5 end,
      refresh = function(key) refreshed[key] = (refreshed[key] or 0) + 1 end })
  end
  Image.request("o1", fresh(160, 120), opts_o("o1"))
  Image.request("o2", fresh(160, 120), opts_o("o2"))
  Image.sync_view()
  up("o1"); up("o2")                              -- 1200 slots held, 100 free
  Image.request("o3", fresh(160, 120), opts_o("o3"))
  wait(function() return Image.image_state("o3") == "sized" end, 5000)
  vim.wait(60)
  -- (the picture the registry is walked to first is the one near the window:
  -- taking the slots of the pictures as they are found would take its)
  local first_o
  for _, img in pairs(R.imgs) do
    if img == Image._placements.o1 then first_o = "o1"; break end
    if img == Image._placements.o2 then first_o = "o2"; break end
  end
  local near_o, far_o = first_o, (first_o == "o1") and "o2" or "o1"
  cls_o[near_o], cls_o[far_o], cls_o.o3 = "near", "far", "visible"
  refreshed = {}
  local ev_o = R.stat.evictions
  Image.sync_view()
  up("o3")
  vim.wait(100)
  chk("T26 a picture in view that lands with too little of the pool free takes the slots of the picture far from the window, not of the one near it: the near one keeps its exact colours",
      first_o ~= nil and exact(near_o) and exact("o3") and Image.image_state(far_o) == "sized" and R.stat.evictions - ev_o == 1,
      ("near %s %s, far %s %s, o3 %s, %d evictions"):format(tostring(near_o), tostring(Image.image_state(near_o)), tostring(far_o),
        tostring(Image.image_state(far_o)), tostring(Image.image_state("o3")), R.stat.evictions - ev_o))
  local r_far = Image.rows(far_o, "")
  chk("T27 the picture that gave its slots up is drawn again: its refresh is called, its rows are blank, and it keeps no rows that name the slots",
      (refreshed[far_o] or 0) >= 1 and r_far ~= nil and #r_far == Image.box(far_o).rows and r_far[1][2] == nil
        and Image._placements[far_o].text_rows == nil and Image._placements[far_o].rowcache == nil,
      ("%d refreshes, text_rows %s"):format(refreshed[far_o] or 0, tostring(Image._placements[far_o].text_rows)))
  Image.release("o1"); Image.release("o2"); Image.release("o3")

  -- two pictures that share colour pairs need the pool to hold each pair once
  fresh_state()
  Job._reset_groups()
  Job.TX_CAP = real_cap
  Image._cell_override = { w = 13, h = 33 }; Image.read_cell()
  local function pair_set(key)
    local img = Image._placements[key]
    local res = img and answers[img.image_id]
    local set, n = {}, 0
    for _, runs in ipairs(res and res.runs or {}) do
      for _, run in ipairs(runs) do
        local k = run[2] * 0x1000000 + run[3]
        if not set[k] then set[k] = true; n = n + 1 end
      end
    end
    return set, n
  end
  local function show_plots()
    local vis = function() return "visible", 0 end
    Image.request("ts1", PLOT, opts_for({ mime = "image/png", renderer = "text", view = vis }))
    Image.request("ts2", PLOT, opts_for({ mime = "image/png", renderer = "text", meta = { width = 320 }, view = vis }))
    Image.sync_view()
    return up("ts1") and up("ts2")
  end
  show_plots()
  local set1, n1 = pair_set("ts1")
  local set2, n2 = pair_set("ts2")
  local union = n1
  for k in pairs(set2) do if not set1[k] then union = union + 1 end end
  Image.release("ts1"); Image.release("ts2")
  Job._reset_groups()
  Job.TX_CAP = union
  local up_s = show_plots()
  vim.wait(100)
  chk(("T28 two plots that share colour pairs (%d and %d pairs, %d different ones in all) both come up in their exact colours in a pool of %d slots: a pair another picture holds takes no slot again"):format(
        n1, n2, union, union),
      up_s and n1 > 0 and n2 > 0 and n1 + n2 > union and Image._placements.ts1 ~= Image._placements.ts2 and exact("ts1") and exact("ts2")
        and Job.text_groups().held == union,
      ("ts1 exact %s, ts2 exact %s, %s"):format(tostring(exact("ts1")), tostring(exact("ts2")), vim.inspect(Job.text_groups())))
  Image.release("ts1"); Image.release("ts2")
  Job.TX_CAP = real_cap
  Job._reset_groups()
  Job.prepare = real_prepare_t
  Image._cell_override = { w = 13, h = 33 }; Image.read_cell()
end

-- ══ HL. Neovim's table of groups is shared (D28): the cases of groups_case ═
do
  local cases = { "a", "b", "c", "d", "e", "f", "n", "g9800", "g15000", "g17953", "g19990", "h", "k", "m", "p", "q", "z", "x", "y17960", "y17900" }
  -- (eight editors at a time)
  for first = 1, #cases, 8 do
    local runs = {}
    for i = first, math.min(first + 7, #cases) do
      local c = cases[i]
      runs[c] = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-c", "luafile tests/spec/outputs/image_pipeline_spec.lua", "-c", "cquit 3" },
        { env = { JNV_IMAGE_GROUPS_CASE = c }, text = true })
    end
    for i = first, math.min(first + 7, #cases) do
      local c = cases[i]
      local r = runs[c]:wait(600000)
      -- (a line may start with what the editor wrote to the terminal before it)
      -- (a timing line, perf HL..., is passed on too, so the suite's log holds the number and its load)
      -- (a timed check the editor deferred beside other sections, "  deferred HLy6 ...  -- ...", is passed on and
      -- counted as deferred here: this run's own end writes it to JNV_SECTION_QUIET)
      local said, seen, oks, perfs = nil, 0, 0, 0
      for line in (r.stdout or ""):gmatch("[^\n]+") do
        local ok_at, fail_at, perf_at = line:find("  ok HL", 1, true), line:find("FAIL ", 1, true), line:find("perf HL", 1, true)
        local def_at = line:find("  deferred HL", 1, true)
        if def_at then
          io.write(line:sub(def_at) .. "\n")
          fx.T.note((line:sub(def_at + #"  deferred "):gsub("  %-%- .*$", "")))
        elseif ok_at then io.write(line:sub(ok_at) .. "\n"); oks = oks + 1
        elseif fail_at then io.write(line:sub(fail_at) .. "\n"); fails = fails + 1; seen = seen + 1
        elseif perf_at then io.write(line:sub(perf_at) .. "\n"); perfs = perfs + 1 end
        said = tonumber(line:match("GROUPS CASE " .. c .. " DONE fails=(%d+)")) or said
      end
      chk(("HL%s the case ran to its end in an editor of its own and every check of it is listed above"):format(c),
          said == seen and oks > 0 and r.code == (seen == 0 and 0 or 1) and perfs == (c == "y17960" and 1 or 0),
          ("exit %s, %s failed by its count, %d listed, %d ok, %d timing lines: %s"):format(tostring(r.code), tostring(said), seen, oks, perfs, (r.stderr or ""):sub(-600)))
    end
  end
end

-- ══ O. pointer kinds are refused by the entries that take a string ═══════
do
  local want_call = "libjupynvim: kind %d takes a request pointer (call_raw_ptr)"
  local want_submit = "libjupynvim: kind %d takes a request pointer (submit_ptr)"
  local ok = true
  local why = {}
  for _, kind in ipairs({ 1280, 1281 }) do
    local c1, m1, s1 = N.call(kind, "x")
    local s2, b2 = N.call_raw(kind, "x")
    local j3, m3, s3 = N.submit(kind, "x", nil, function() end)
    if not (c1 == false and m1 == want_call:format(kind) and s1 == 4 and s2 == 4 and b2 == nil and j3 == nil
            and m3 == want_submit:format(kind) and s3 == 4) then
      ok = false
      why[#why + 1] = vim.inspect({ kind, c1, m1, s1, s2, b2, j3, m3, s3 })
    end
  end
  chk("O1 call, call_raw and submit refuse 1280 and 1281 without calling the library", ok, table.concat(why, " "))
  chk("O2 and PTR_KINDS names them (with 1537)", N.PTR_KINDS[1280] and N.PTR_KINDS[1281] and N.PTR_KINDS[1537])
end

-- ══ P. Neovim 0.11: the terminal's answers are not delivered (D6) ════════
do
  fresh_state()
  Image.set_medium(nil)
  Image._apc_answers = false
  term.answer_q = false                         -- no APC answer reaches the editor
  Image._stat_ms = 10
  local clock = 100000
  local real_now = Image._now_ms
  Image._now_ms = function() return clock end
  reset()
  Image.request("p1", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  -- the terminal unlinks the probe at 200 ms: the object is gone: shm
  chk("P1 with no answer delivered, the object being unlinked says shm", wait(function() return Image.medium() == "shm" end, 4000), tostring(Image.medium()))
  chk("P2 and the image goes up with t=s", up("p1") and count_out("t=s") >= 2)
  Image.release("p1")
  -- a terminal that never reads: d at 1500 ms, the object unlinked
  fresh_state(); Image.set_medium(nil)
  Image._apc_answers = false
  term.reads, term.answer_q = false, false
  Image._now_ms = function() return clock end
  reset()
  local asks0 = Image._probe_asks or 0
  local real_qp, pnames = Job.query, {}
  Job.query = function(...) local name, esc = real_qp(...); pnames[#pnames + 1] = name; return name, esc end
  Image.request("p2", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return (Image._probe_asks or 0) > asks0 end, 3000)
  Job.query = real_qp
  local qp = pnames[1]
  local there_p = qp ~= nil and Job.shm_stat({ qp }) == 1
  vim.wait(60)
  chk("P3 not read: still asked at 1000 ms", Image.medium() == nil)
  clock = clock + 1600
  -- (no answer is delivered here, so the direct question is taken at the limit when the identity is kitty (TERM
  -- is xterm-kitty): the proposal's "No answer within the timeout means no graphics: text mode" holds for P4b)
  chk("P4 not read at 1500 ms with the identity kitty: direct", wait(function() return Image.medium() == "direct" end, 4000), tostring(Image.medium()))
  chk("P5 and the image goes up direct, the question's object (there until then) unlinked",
      up("p2") and count_out("o=z") >= 1 and there_p and Job.shm_stat({ qp }) == 0, tostring(qp) .. " there before: " .. tostring(there_p))
  if qp then pcall(Job.unlink, { qp }) end
  Image.release("p2")
  -- P4b: the same silence from a terminal that names nothing (the variables of a plain xterm, no XTVERSION answer):
  -- no graphics, text mode, and nothing but the question was written ("No answer within the timeout means no
  -- graphics: text mode")
  fresh_state(); Image.set_medium(nil)
  Image._apc_answers = false
  term.reads, term.answer_q, term.xtv = false, false, false
  local back_p = fx.env(fx.plain())
  clock = clock + 100000
  Image._now_ms = function() return clock end
  reset()
  Image.request("p3", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return #term.queries >= 3 end, 3000)
  clock = clock + 1000
  vim.wait(60)
  chk("P4b with the identity unknown, still asked at 1000 ms", Image.medium() == nil and fx.graphics() == nil, tostring(fx.graphics()))
  clock = clock + 600
  chk("P4b not read at 1500 ms with the identity unknown: no graphics, text mode", wait(function() return fx.graphics() == false end, 4000)
      and Image.medium() == nil, tostring(fx.graphics()) .. " " .. tostring(Image.medium()))
  chk("P5b and no picture went to the terminal: no transmit, no o=z", count_out("a=t") == 0 and count_out("o=z") == 0)
  back_p()
  term.xtv = nil
  Image.release("p3")
  Image._now_ms = real_now
  Image._apc_answers = vim.api.nvim_ui_send ~= nil
  Image._stat_ms = 50
  term.reads, term.answer_q = true, true
end

-- ══ Q. the cell's pixels (D5) ════════════════════════════════════════════
do
  fresh_state()
  Image._cell_override = nil
  local saved_tty = Image._tty_size
  local cells_path = vim.fn.stdpath("state") .. "/jupynvim/cells.json"
  pcall(os.remove, cells_path)
  Image._term_key = "spec-term"
  Image._forget_cells_session()
  -- 100 columns x 40 rows, 1300 x 1320 px: a whole number of cells, 13 x 33, exact
  Image._tty_size = function() return 40, 100, 1300, 1320 end
  Image.read_cell()
  local c = Image.cell_px()
  chk("Q1 a window that is a whole number of cells: exact 13 x 33", c.w == 13 and c.h == 33 and c.exact, vim.inspect(c))
  -- 10 rows over 335 px leave 31 to 33 px a row (Ghostty adds its padding): the cell learned stays
  Image._tty_size = function() return 10, 100, 1300, 335 end
  Image.read_cell()
  c = Image.cell_px()
  chk("Q2 with leftover pixels two or more cells fit: the one learned before (this session) is taken, exact",
      c.w == 13 and c.h == 33 and c.exact, vim.inspect(c))
  local stored = vim.fn.filereadable(cells_path) == 1 and vim.json.decode(table.concat(vim.fn.readfile(cells_path), "\n")) or {}
  chk("Q3 the exact cell is kept in cells.json under the terminal's name", stored["spec-term"] and stored["spec-term"].w == 13
      and stored["spec-term"].h == 33, vim.inspect(stored))
  Image._forget_cells_session()
  Image.read_cell()
  c = Image.cell_px()
  chk("Q4 a new session takes it from cells.json", c.w == 13 and c.h == 33 and c.exact, vim.inspect(c))
  -- a remembered height that the window rules out (10 rows over 300 px: 28 to 30) is dropped: floor
  Image._tty_size = function() return 10, 100, 1300, 300 end
  Image.read_cell()
  c = Image.cell_px()
  chk("Q5 a remembered height the window rules out is dropped: floor(300 / 10) = 30, cell_exact false",
      c.w == 13 and c.h == 30 and not c.exact, vim.inspect(c))
  Image._forget_cells_session()
  Image._tty_size = function() return 10, 100, 1300, 335 end
  Image.read_cell()
  c = Image.cell_px()
  chk("Q6 and it is gone from the file too: ambiguous again falls to floor(335 / 10) = 33, not exact",
      c.w == 13 and c.h == 33 and not c.exact, vim.inspect(c))
  Image._tty_size = function() return nil, "no such terminal" end
  Image._term_key = "spec-term-2"
  Image._forget_cells_session()
  Image.read_cell()
  c = Image.cell_px()
  chk("Q7 a terminal that cannot be read and was never seen: 10 x 20, not exact", c.w == 10 and c.h == 20 and not c.exact, vim.inspect(c))

  -- a font zoom: what was learned for one cell width is not taken for another
  Image._term_key = "spec-term-3"
  Image._forget_cells_session()
  pcall(os.remove, cells_path)
  Image._tty_size = function() return 40, 100, 1300, 1320 end      -- 13 x 33, exact
  Image.read_cell()
  -- one zoom step (14 x 34) in a short split: 92 columns over 1292 px give 14 exactly,
  -- 12 rows over 418 px leave 33 or 34
  Image._tty_size = function() return 12, 92, 1292, 418 end
  Image.read_cell()
  c = Image.cell_px()
  chk("Q8 after a zoom the height learned at another cell width is not taken: 14 x 34 by floor, not exact",
      c.w == 14 and c.h == 34 and not c.exact, vim.inspect(c))
  Image._tty_size = function() return 40, 92, 1288, 1360 end       -- 14 x 34, exact
  Image.read_cell()
  Image._tty_size = function() return 12, 92, 1292, 418 end
  Image.read_cell()
  c = Image.cell_px()
  chk("Q9 once 14 x 34 is learned, the short split takes it, exact", c.w == 14 and c.h == 34 and c.exact, vim.inspect(c))
  Image._tty_size = function() return 10, 100, 1300, 335 end      -- back at 13 wide: 31 to 33 tall
  Image.read_cell()
  c = Image.cell_px()
  chk("Q10 back at the first width its own height comes back, exact", c.w == 13 and c.h == 33 and c.exact, vim.inspect(c))
  -- a window so narrow the width is unsure but the height whole: keyed by the height
  Image._tty_size = function() return 40, 3, 41, 1320 end        -- 11 to 13 wide, 33 tall exact
  Image.read_cell()
  c = Image.cell_px()
  chk("Q11 an unsure width with an exact height takes the width learned at that height", c.w == 13 and c.h == 33 and c.exact, vim.inspect(c))
  Image._forget_cells_session()
  Image._tty_size = function() return 12, 92, 1292, 418 end
  Image.read_cell()
  c = Image.cell_px()
  chk("Q12 a new session reads the width-keyed cell from cells.json", c.w == 14 and c.h == 34 and c.exact, vim.inspect(c))
  Image._tty_size = function() return nil, "gone" end
  Image.read_cell()
  c = Image.cell_px()
  chk("Q13 an unreadable terminal takes the last cell learned (14 x 34)", c.w == 14 and c.h == 34, vim.inspect(c))
  -- neither axis whole (3 columns over 43 px: 11 to 14; 3 rows over 103 px: 26 to 34): the
  -- last cell learned when the window allows it, never called exact; else floor
  Image._tty_size = function() return 3, 3, 43, 103 end
  Image.read_cell()
  c = Image.cell_px()
  chk("Q14 neither axis whole: the last cell learned (14 x 34) when it fits, not exact", c.w == 14 and c.h == 34 and not c.exact,
      vim.inspect(c))
  Image._tty_size = function() return 3, 3, 40, 103 end      -- 11 to 13 wide: 14 does not fit
  Image.read_cell()
  c = Image.cell_px()
  chk("Q15 and floor when it does not: 13 x 34, not exact", c.w == 13 and c.h == 34 and not c.exact, vim.inspect(c))
  -- the terminal's name comes with its XTVERSION answer, after the first read: the cell that read learned is
  -- learned under the name too, so that a short window (12 rows over 426 px: 33 to 35 a row) finds it (G4-004)
  Image._term_key = nil
  Image._xtversion = nil
  Image._forget_cells_session()
  pcall(os.remove, cells_path)
  Image._tty_size = function() return 40, 100, 1309, 1350 end     -- 1309 / 100 and 1350 / 40: exact 13 x 33
  Image.read_cell()
  vim.api.nvim_exec_autocmds("TermResponse", { data = { sequence = "\27P>|spec-xt 1.0\27\\" } })
  chk("Q16a the answer names the terminal", Image._xtversion == "spec-xt 1.0", tostring(Image._xtversion))
  Image._tty_size = function() return 12, 100, 1309, 426 end
  Image.read_cell()
  c = Image.cell_px()
  chk("Q16 a short window after the terminal's name came finds the cell learned before it: 13 x 33, exact",
      c.w == 13 and c.h == 33 and c.exact, vim.inspect(c))
  Image._xtversion = nil
  Image._tty_size = saved_tty
  Image._term_key = nil
  Image._forget_cells_session()
  pcall(os.remove, cells_path)
  Image._cell_override = { w = 13, h = 33 }; Image.read_cell()
end

-- ══ R. the placeholder rows (D10) ════════════════════════════════════════
do
  fresh_state()
  Image.request("r1", fresh(160, 120), opts_for({ mime = "image/png" }))
  Image.sync_view()
  up("r1")
  local rows = Image.rows("r1", "  ")
  local box = Image.box("r1")
  local ph = "\u{10EEEE}"
  local ok = rows and #rows == box.rows
  local first_cells = {}
  if ok then
    for r, row in ipairs(rows) do
      local text = row[2][1]
      -- one chunk per row, a lead before it
      ok = ok and #row == 2 and row[1][1] == "  "
      -- the first cell: the placeholder and two combining marks; the rest the placeholder alone
      local cps = vim.fn.str2list(text)
      ok = ok and cps[1] == 0x10EEEE and cps[2] and cps[2] >= 0x300 and cps[3] and cps[3] >= 0x300
      local rest = #cps - 3
      ok = ok and rest == (box.cols - 1)
      for k = 4, #cps do ok = ok and cps[k] == 0x10EEEE end
    end
  end
  chk("R1 each row is one chunk: the first cell with a row and a column mark, the rest bare U+10EEEE", ok, vim.inspect(rows and rows[1]))
  chk("R2 the rows are cached: the same table twice", Image.rows("r1", "  ") == rows)
  local t0 = vim.uv.hrtime()
  for _ = 1, 20000 do Image.rows("r1", "  ") end
  local us = (vim.uv.hrtime() - t0) / 20000 / 1000
  fx.T.check(chk, ("R3 cached rows cost under 20 us (%.2f us)"):format(us), us < 20, ("%.2f us"):format(us))
  Image.release("r1")
end

-- ══ S. the device scale (D25) ════════════════════════════════════════════
do
  fresh_state()
  J.config.image_scale = 2
  local b1 = Image.request("s1", png(320, 240, 91), opts_for({ mime = "image/png" }))
  chk("S1 image_scale = 2: a 320 x 240 PNG with no metadata is 50 x 15 cells (a 640 x 480 region)",
      b1 and b1.cols == 50 and b1.rows == 15 and b1.disp_w == 640 and b1.disp_h == 480, vim.inspect(b1))
  local b2 = Image.request("s2", png(640, 480, 92), opts_for({ mime = "image/png", meta = { width = 320, height = 240 } }))
  chk("S2 a 640 x 480 PNG whose output says 320 x 240 is the same 640 x 480 region, unresampled",
      b2 and b2.cols == 50 and b2.rows == 15 and b2.disp_w == 640 and b2.disp_h == 480, vim.inspect(b2))
  Image.sync_view()
  up("s1"); up("s2")
  local img1 = Image._placements.s1
  local seen = term.images[img1 and img1.image_id or 0]
  chk("S3 the terminal read a 650 x 495 canvas for it", seen and seen.w == 650 and seen.h == 495, seen and (seen.w .. "x" .. seen.h) or "none")
  Image.release("s1"); Image.release("s2")
  -- "auto" asks the display once per UIEnter or FocusGained (on macOS only)
  J.config.image_scale = "auto"
  local was_macos = Image._is_macos
  Image._is_macos = true
  local a0 = Image._scale_asks
  vim.api.nvim_exec_autocmds("UIEnter", {})
  vim.api.nvim_exec_autocmds("FocusGained", {})
  chk("S4 auto asks DISPLAY_SCALE once per UIEnter and once per FocusGained", Image._scale_asks - a0 == 2, tostring(Image._scale_asks - a0))
  vim.api.nvim_exec_autocmds("VimResized", {})
  chk("S5 and not at a resize", Image._scale_asks - a0 == 2)
  Image._is_macos = false
  vim.api.nvim_exec_autocmds("FocusGained", {})
  chk("S6 off macOS it is never asked (the scale is 1)", Image._scale_asks - a0 == 2 and Image.device_scale() >= 1)
  Image._is_macos = was_macos
  J.config.image_scale = 1
  vim.wait(300)

  -- "auto" with a display the system has not named yet: an image waits for the
  -- answer as it waits for the library, so it is prepared once, at the scale it
  -- is shown at. The session's order: the library is still opening when the
  -- notebook asks for its plot (UIEnter came before it), then it opens, then the
  -- display answers.
  local real_ds, real_prep, real_status, real_when = Job.display_scale, Job.prepare, N.status, N.when_ready
  local preps = {}
  Job.prepare = function(src, req, cb, o) preps[#preps + 1] = req.disp_w .. "x" .. req.disp_h; return real_prep(src, req, cb, o) end
  local answers = {}      -- what the stand-in display answers, in order (nil: never)
  local pending_cbs = {}
  Job.display_scale = function(_, cb)
    local a = table.remove(answers, 1)
    pending_cbs[#pending_cbs + 1] = cb
    if a ~= "never" then vim.defer_fn(function() cb(a ~= "fail" and a or nil, a == "fail" and "no display" or nil) end, 60) end
    return 1
  end
  local function reset_scale() if Image._reset_scale then Image._reset_scale() end end
  local function session_open(key, src, scale_answer, before_ready)
    fresh_state()
    reset_scale()
    J.config.image_scale = "auto"
    Image._is_macos = true
    preps, answers, pending_cbs = {}, { scale_answer }, {}
    local ready_cb
    N.status = function() local s = vim.deepcopy(real_status()); s.state = "unloaded"; return s end
    N.when_ready = function(cb) ready_cb = cb end
    local o
    o = opts_for({ mime = "image/png", max_cols = 120, refresh = function() Image.request(key, src, o); Image.sync_view() end })
    local box0 = Image.request(key, src, o)
    Image.sync_view()
    if before_ready then before_ready() end
    N.status, N.when_ready = real_status, real_when
    if ready_cb then ready_cb() end
    return box0
  end
  local box0 = session_open("s7", PLOT, 2)
  vim.wait(25)                       -- the library is open, the display has not answered
  local box_mid = Image.box("s7")
  wait(function() return Image.image_state("s7") == "up" end, 8000)
  vim.wait(300)
  local b7 = Image.box("s7")
  chk("S7 on a 2x display the plot waits for the answer and is prepared once, at 2x: 1280 x 960 px, 99 x 30 cells",
      box0 == nil and box_mid == nil and #preps == 1 and preps[1] == "1280x960" and b7 and b7.cols == 99 and b7.rows == 30,
      vim.inspect({ preps, b7, box_mid }))
  Image.release("s7")
  -- an ensure_transmitted made while the library opens gets its id once both are known
  local got_id = false
  session_open("s7b", fresh(), 2, function()
    Image.ensure_transmitted("s7c", fresh(), function(id) got_id = id end, { mime = "image/png" })
  end)
  chk("S7b an old entry point's callback made while waiting fires with the id", wait(function() return got_id ~= false end, 8000)
      and type(got_id) == "number", tostring(got_id))
  Image.release("s7b"); Image.release("s7c")
  -- and one made when nothing is to come gets it too
  J.config.image_scale = 1
  got_id = false
  Image.ensure_transmitted("s7d", fresh(), function(id) got_id = id end, { mime = "image/png" })
  chk("S7c an old entry point's callback for an image that can go at once fires with the id", wait(function() return got_id ~= false end, 8000)
      and type(got_id) == "number", tostring(got_id))
  Image.release("s7d")
  J.config.image_scale = "auto"
  -- the system cannot tell: 1 at once (not after the wait), one PREPARE
  Image._scale_wait_ms = 5000
  session_open("s8", PLOT, "fail")
  local up8 = wait(function() return Image.image_state("s8") == "up" end, 1500)
  vim.wait(200)
  chk("S8 a scale the system cannot tell is 1 at once: one PREPARE at 640 x 480", up8 and #preps == 1 and preps[1] == "640x480", vim.inspect(preps))
  Image._scale_wait_ms = nil
  Image.release("s8")
  -- no answer at all: 1 after the wait, and a late answer that differs draws it again once
  Image._scale_wait_ms = 200
  session_open("s9", PLOT, "never")
  wait(function() return Image.image_state("s9") == "up" end, 8000)
  local p9 = #preps
  local late = pending_cbs[1]
  if late then late(2) end
  wait(function() return Image.image_state("s9") == "up" and Image.box("s9").disp_w == 1280 end, 8000)
  chk("S9 no answer: shown at 1 after the wait; a late answer of 2 draws it once more at 2x",
      p9 == 1 and preps[1] == "640x480" and #preps == 2 and preps[2] == "1280x960", vim.inspect(preps))
  Image._scale_wait_ms = nil
  Image.release("s9")
  -- a new terminal (UIEnter) on a display of another scale: what was up is prepared once, at the new scale
  session_open("s10", PLOT, 2)
  wait(function() return Image.image_state("s10") == "up" end, 8000)
  vim.wait(150)
  preps, answers = {}, { 1 }
  vim.api.nvim_exec_autocmds("UIEnter", {})
  wait(function() return Image.image_state("s10") == "up" and Image.box("s10").disp_w == 640 end, 8000)
  vim.wait(200)
  chk("S10 UIEnter from a 1x display: the visible plot is prepared once, at 1x (not at 2x first)",
      #preps == 1 and preps[1] == "640x480", vim.inspect(preps))
  -- the window narrows while the new terminal's display is still to answer:
  -- what shows stays as it is until the answer, then one PREPARE at both
  preps, answers = {}, { 2 }
  local box_before = Image.box("s10")
  vim.api.nvim_exec_autocmds("UIEnter", {})
  local o30
  o30 = opts_for({ mime = "image/png", max_cols = 30, refresh = function() Image.request("s10", PLOT, o30); Image.sync_view() end })
  local box_mid = Image.request("s10", PLOT, o30)
  local same_mid = box_mid == box_before
  wait(function() return Image.image_state("s10") == "up" and Image.box("s10").cols == 30 end, 8000)
  vim.wait(200)
  local b10 = Image.box("s10")
  chk("S10b a narrower window while the display is to answer keeps the box shown, then one PREPARE at 2x and 30 columns",
      same_mid and #preps == 1 and b10.cols == 30 and b10.disp_w == 390 and preps[1] == "390x293",
      vim.inspect({ same_mid, preps, b10 }))

  -- back from another window on the same display: the answer is the same, nothing is prepared
  preps, answers = {}, { 2 }
  vim.api.nvim_exec_autocmds("FocusGained", {})
  vim.wait(300)
  chk("S11 FocusGained with the same answer prepares nothing and keeps the image shown", #preps == 0
      and Image.image_state("s10") == "up", vim.inspect(preps))
  Image.release("s10")
  -- a number or another system: never waits
  fresh_state()
  J.config.image_scale = 1
  chk("S12 image_scale = 1 gives the box at once", Image.request("s12", fresh(), opts_for({ mime = "image/png" })) ~= nil)
  J.config.image_scale = "auto"
  reset_scale()
  Image._is_macos = false
  chk("S13 \"auto\" off macOS gives the box at once (1)", Image.request("s13", fresh(), opts_for({ mime = "image/png" })) ~= nil
      and Image.device_scale() == 1)
  Image.release("s12"); Image.release("s13")
  -- an answer images wait for goes ahead of the library's other work (it is
  -- asked "visible"): 120 PREPAREs queued first, most of them still end after it
  fresh_state(); reset_scale()
  J.config.image_scale = "auto"
  Image._is_macos = true
  local order, done_n = {}, 0
  local function ask_after_queue(new_terminal)
    order, done_n = {}, 0
    local stub = Job.display_scale
    Job.display_scale = function(pid, cb, prio)       -- (the library's own DISPLAY_SCALE)
      return real_ds(pid, function(...) order[#order + 1] = "scale"; return cb(...) end, prio)
    end
    local req = { enc = "auto", mime = 1, mode = "static", medium = "direct", flags = 0, cols = 99, rows = 30, cell_w = 13, cell_h = 33,
                  disp_w = 1280, disp_h = 960, bg_rgb = 0, swap_cap_mb = 0, ids = { 7000001 } }
    for k = 1, 120 do
      real_prep(PLOT, req, function() done_n = done_n + 1; order[#order + 1] = "prep" .. k end, { priority = "normal" })
    end
    Image.ask_scale(new_terminal)
    wait(function() return done_n == 120 and vim.tbl_contains(order, "scale") end, 60000)
    Job.display_scale = stub
    for k, what in ipairs(order) do if what == "scale" then return k end end
  end
  local at = ask_after_queue(true)
  chk("S16 the first question of a terminal goes ahead of the PREPAREs queued before it: 40 or more of 120 end after its answer",
      at ~= nil and #order - at >= 40, ("answered at %s of %d"):format(tostring(at), #order))
  -- an older question answered after a newer one does not undo it
  reset_scale()
  local cbs = {}
  Job.display_scale = function(_, cb) cbs[#cbs + 1] = cb; return 1 end
  vim.api.nvim_exec_autocmds("FocusGained", {})
  vim.api.nvim_exec_autocmds("FocusGained", {})
  wait(function() return #cbs == 2 end, 2000)
  if cbs[2] then cbs[2](1) end
  if cbs[1] then cbs[1](2) end
  vim.wait(50)
  chk("S17 the answer to the newer question stands when the older one comes later", #cbs == 2 and Image.device_scale() == 1,
      tostring(Image.device_scale()))
  -- under tmux the UI descends from the tmux server, which owns no window:
  -- the display asked is the one of the terminal the tmux client runs in
  fresh_state(); reset_scale()
  J.config.image_scale = "auto"
  Image._is_macos = true
  local was_tmux = Image._in_tmux
  Image._in_tmux = true
  local asked = {}
  Job.display_scale = function(pid, cb) asked[#asked + 1] = pid; vim.defer_fn(function() cb(1) end, 10); return 1 end
  Image._tmux_client_cmd = { "sh", "-c", "echo 4242" }
  vim.api.nvim_exec_autocmds("FocusGained", {})
  wait(function() return #asked >= 1 end, 3000)
  chk("S14 under tmux the display asked is the one of the tmux client's terminal (its pid, from tmux)", asked[1] == 4242,
      vim.inspect(asked))
  Image._tmux_client_cmd = { "sh", "-c", "exit 1" }
  asked = {}
  vim.api.nvim_exec_autocmds("FocusGained", {})
  wait(function() return #asked >= 1 end, 3000)
  chk("S15 and when tmux cannot tell, the UI's own pid", asked[1] == Image._ui_pid(), vim.inspect(asked))
  Image._in_tmux, Image._tmux_client_cmd = was_tmux, nil
  Job.display_scale, Job.prepare = real_ds, real_prep
  Image._is_macos = was_macos
  J.config.image_scale = 1
  reset_scale()
end

-- ══ U. the colour scheme of an SVG (D27) ═════════════════════════════════
do
  fresh_state()
  local SVG_MEDIA = [[<svg xmlns="http://www.w3.org/2000/svg" width="80" height="60"><style>.t{fill:#24292f}@media (prefers-color-scheme: dark){.t{fill:#e6edf3}}</style><rect class="t" width="80" height="60"/></svg>]]
  local SVG_LD = [[<svg xmlns="http://www.w3.org/2000/svg" width="80" height="60"><rect width="80" height="60" style="color-scheme:light dark;fill:light-dark(#24292f,#e6edf3)"/></svg>]]
  local flags_seen = {}
  local real_prepare = Job.prepare
  Job.prepare = function(src, r, cb, o)
    flags_seen[#flags_seen + 1] = { flags = r.flags, svg = (r.mime == 6 or r.mime == "image/svg+xml"), src = src, bytes = (function()
      local req, len = Job._prepare_request(src, r)
      return ffi.string(req, len)
    end)() }
    return real_prepare(src, r, cb, o)
  end
  local fake_palette = { canvas = "#222436" }
  local real_pal = package.loaded["jupynvim.palette"]
  package.loaded["jupynvim.palette"] = { get = function() return fake_palette end,
                                          info = function() return { state = "ok" } end }
  vim.api.nvim_exec_autocmds("User", { pattern = "JupynvimPalette" })
  local function flags_of_svg() for _, f in ipairs(flags_seen) do if f.svg then return f.flags end end end
  local function run_for(key, src, mime)
    flags_seen = {}
    Image.request(key, src, opts_for({ mime = mime }))
    Image.sync_view()
    up(key)
  end
  term.shm = true; Image.set_medium("shm")
  run_for("u1", SVG_MEDIA, "image/svg+xml")
  chk("U1 an SVG with a prefers-color-scheme style under a dark palette canvas (#222436): PREPARE flags hold bit 2",
      flags_of_svg() and bit.band(flags_of_svg(), 4) == 4, tostring(flags_of_svg()))
  chk("U1b and its image key ends |dark", Image._placements.u1 and Image._placements.u1.ih:find("|dark$") ~= nil,
      Image._placements.u1 and Image._placements.u1.ih or "none")
  -- the drawn pixels: the dark side's colour (#e6edf3)
  local function has_colour(id, r, g, b)
    local seen = term.images[id]
    if not seen then return nil end
    local want = string.char(r, g, b, 255)
    return seen.bytes:find(want, 1, true) ~= nil
  end
  local id1 = Image._placements.u1.image_id
  chk("U2 the pixels it drew are the dark side's colour #e6edf3, not #24292f",
      has_colour(id1, 0xe6, 0xed, 0xf3) == true and has_colour(id1, 0x24, 0x29, 0x2f) == false)
  run_for("u2", SVG_LD, "image/svg+xml")
  chk("U3 an SVG with light-dark() takes bit 2 as well, and draws the dark side",
      flags_of_svg() and bit.band(flags_of_svg(), 4) == 4 and has_colour(Image._placements.u2.image_id, 0xe6, 0xed, 0xf3) == true,
      tostring(flags_of_svg()))
  -- a light canvas
  flags_seen = {}
  local old1 = Image._placements.u1.image_id
  reset()
  fake_palette = { canvas = "#ffffff" }
  vim.api.nvim_exec_autocmds("User", { pattern = "JupynvimPalette" })
  -- (the new picture cannot be up yet: the main loop has not run since)
  local mid_rows = Image.rows("u1", "")
  local mid_group = mid_rows and mid_rows[1] and mid_rows[1][2] and mid_rows[1][2][2]
  chk("U4a while the picture for the new side is prepared, the entry still shows the old one (its placeholder rows, not blank ones)",
      Image.image_state("u1") ~= "up" and mid_group == "JupynvimImg_" .. old1, tostring(Image.image_state("u1")) .. " " .. tostring(mid_group))
  wait(function() return Image._placements.u1 and Image._placements.u1.ih:find("|light$") and Image.image_state("u1") == "up" end, 10000)
  up("u2")
  vim.wait(200)
  local n_svg = 0
  for _, f in ipairs(flags_seen) do if f.svg then n_svg = n_svg + 1 end end
  chk("U4 switching to a light canvas (#ffffff) prepares each visible SVG exactly once more: two", n_svg == 2, tostring(n_svg))
  chk("U5 and bit 2 is off under it", flags_seen[1] and bit.band(flags_seen[1].flags, 4) == 0 and flags_seen[2] and bit.band(flags_seen[2].flags, 4) == 0)
  chk("U6 the old picture is freed: a=d,d=I for its id, and its id is free again",
      count_out(("a=d,d=I,i=%d"):format(old1)) == 1 and R.by_id[old1] == nil, tostring(count_out(("a=d,d=I,i=%d"):format(old1))))
  chk("U7 it now draws the light side's colour #24292f", has_colour(Image._placements.u1.image_id, 0x24, 0x29, 0x2f) == true)
  -- with no palette 'background' decides
  package.loaded["jupynvim.palette"] = { get = function() return nil end, info = function() return { state = "waiting" } end }
  vim.o.background = "dark"
  vim.api.nvim_exec_autocmds("OptionSet", { pattern = "background" })
  chk("U8 with no palette, 'background' = dark decides: dark", Image.dark() == true)
  vim.o.background = "light"
  vim.api.nvim_exec_autocmds("OptionSet", { pattern = "background" })
  chk("U9 and light", Image.dark() == false)
  -- a PNG's request is the same under both
  local P = fresh(80, 60)
  fake_palette = { canvas = "#222436" }
  package.loaded["jupynvim.palette"] = { get = function() return fake_palette end, info = function() return { state = "ok" } end }
  vim.api.nvim_exec_autocmds("User", { pattern = "JupynvimPalette" })
  flags_seen = {}
  Image.request("u3", P, opts_for({ mime = "image/png" })); Image.sync_view(); up("u3")
  local function png_req() for _, f in ipairs(flags_seen) do if not f.svg then return f.bytes end end end
  local dark_req = png_req()
  Image.release("u3")
  fake_palette = { canvas = "#ffffff" }
  vim.api.nvim_exec_autocmds("User", { pattern = "JupynvimPalette" })
  flags_seen = {}
  Image.request("u3", P, opts_for({ mime = "image/png" })); Image.sync_view(); up("u3")
  local light_req = png_req()
  -- (the image id, the last four bytes after the 60 of the head, differs between two uploads)
  chk("U10 a PNG's PREPARE request is byte-identical under both schemes (the image id aside)",
      dark_req and light_req and #dark_req == #light_req and dark_req:sub(1, 60) == light_req:sub(1, 60), "")
  Image.release("u1"); Image.release("u2"); Image.release("u3")
  Job.prepare = real_prepare
  package.loaded["jupynvim.palette"] = real_pal
  vim.api.nvim_exec_autocmds("User", { pattern = "JupynvimPalette" })
end

-- ══ V. other plugins' virtual lines on the anchor line (G3-111) ══════════
do
  -- the order the screen draws two marks of two namespaces on one line is the
  -- order a listing of the line's marks gives (the probe relies on it)
  vim.cmd("enew!")
  local sb = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(sb, 0, -1, false, { "L1", "L2", "L3" })
  local ns_late = vim.api.nvim_create_namespace("v_late_ns_a")
  local ns_early = vim.api.nvim_create_namespace("v_early_ns_b")
  vim.api.nvim_buf_set_extmark(sb, ns_early, 0, 0, { virt_lines = { { { "B1", "Normal" } }, { { "B2", "Normal" } } } })
  vim.api.nvim_buf_set_extmark(sb, ns_late, 0, 0, { virt_lines = { { { "A1", "Normal" } } } })
  vim.api.nvim_buf_set_extmark(sb, ns_early, 0, 0, { virt_lines = { { { "C1", "Normal" } } } })
  vim.cmd("redraw")
  local screen = {}
  for r = 1, 8 do
    local row = ""
    for c = 1, 3 do row = row .. vim.fn.screenstring(r, c) end
    row = row:gsub("%s+$", "")
    if row ~= "" and row ~= "~" and row ~= "L1" and row ~= "L2" and row ~= "L3" then screen[#screen + 1] = row end
  end
  local listed = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(sb, -1, { 0, 0 }, { 0, -1 }, { details = true, type = "virt_lines" })) do
    for _, vl in ipairs(m[4].virt_lines) do listed[#listed + 1] = vl[1][1] end
  end
  chk("V1 two namespaces' virtual lines on one line are listed in the order the screen draws them",
      table.concat(screen, " ") == table.concat(listed, " ") and #listed == 4, table.concat(screen, " ") .. " | " .. table.concat(listed, " "))
  vim.cmd("bwipeout!")

  -- a notebook whose first cell shows a plot, and a diagnostic of 4 lines on that cell's last line
  fresh_state()
  Image._cell_override = { w = 13, h = 33 }; Image.read_cell()
  local NB = require("jupynvim.notebook")
  local Render = require("jupynvim.notebook.render")
  local CellMode = require("jupynvim.notebook.cellmode")
  local path = tmp .. "/v.ipynb"
  local f = io.open(path, "w")
  f:write(vim.json.encode({ cells = {
    { cell_type = "code", id = "v1", metadata = vim.empty_dict(), source = "plot()", execution_count = 1,
      outputs = { { output_type = "display_data", metadata = vim.empty_dict(),
                    data = { ["image/png"] = vim.base64.encode(png(480, 320, 5)), ["text/plain"] = "<Figure>" } } } },
    { cell_type = "code", id = "v2", metadata = vim.empty_dict(), source = "x = 1\n" .. string.rep("y = 2\n", 40), execution_count = vim.NIL, outputs = {} },
  }, nbformat = 4, nbformat_minor = 5,
  metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f:close()
  local buf = J.open(path)
  wait(function() return NB.get(buf) ~= nil end, 5000)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  local win = vim.fn.bufwinid(buf)
  local key = Image.output_key(Image.output_owner(buf, "v1"), 1)
  Render.refresh_sync(nb, win)
  wait(function() return Image.image_state(key) == "up" end, 10000)
  Render.refresh_sync(nb, win)
  chk("V2 the notebook's plot is up", Image.image_state(key) == "up", tostring(Image.image_state(key)))
  local r1 = CellMode.ranges(buf)[1]
  local anchor = math.max(r1.stop, r1.start + 1)
  local function on_screen_truth()
    vim.cmd("redraw")
    local h = vim.api.nvim_win_get_height(win)
    local wi = vim.fn.getwininfo(win)[1]
    for r = wi.winrow, wi.winrow + h - 1 do
      for c = wi.wincol, wi.wincol + 20 do
        if vim.fn.screenchar(r, c) == 0x10EEEE then return true end
      end
    end
    return false
  end
  local function probe() return Render.output_view(nb, "v1", nil, key) end
  local disagree, shown_without, hidden_with = {}, {}, {}
  for h = 3, 9 do
    vim.api.nvim_win_set_height(win, h)
    vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = anchor, topline = anchor, topfill = 0 }) end)
    Render.refresh_sync(nb, win)
    local truth, view = on_screen_truth(), probe()
    if (view == "visible") ~= truth then disagree[#disagree + 1] = ("no diag h=%d probe %s screen %s"):format(h, view, tostring(truth)) end
    shown_without[h] = truth
  end
  -- diagnostics: a warning of 4 lines on the cell's last line (the way a language server's shows)
  local dns = vim.api.nvim_create_namespace("v_diag")
  vim.diagnostic.config({ virtual_lines = true, virtual_text = false, signs = false, underline = false }, dns)
  vim.diagnostic.set(dns, buf, { { lnum = anchor - 1, col = 0, end_lnum = anchor - 1, end_col = 1, severity = vim.diagnostic.severity.WARN,
    message = "w1\nw2\nw3\nw4" } })
  for h = 3, 9 do
    vim.api.nvim_win_set_height(win, h)
    vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = anchor, topline = anchor, topfill = 0 }) end)
    Render.refresh_sync(nb, win)
    local truth, view = on_screen_truth(), probe()
    if (view == "visible") ~= truth then disagree[#disagree + 1] = ("diag h=%d probe %s screen %s"):format(h, view, tostring(truth)) end
    if shown_without[h] and not truth then hidden_with[#hidden_with + 1] = h end
  end
  chk("V3 a warning of 4 lines on the cell's last line pushes its image below the window: for some window height it is shown without it and not with it",
      #hidden_with >= 1, vim.inspect({ shown_without, hidden_with }))
  chk("V4 at every window height with and without the warning the probe says what the screen shows: visible exactly when a placeholder row is on it",
      #disagree == 0, table.concat(disagree, "; "))
  -- one CTRL-E onto the next line shows the end of the anchor's virtual
  -- lines at once (Neovim holds the filler at the top to the window height),
  -- so an image the warning pushes out is near: prepared and ready
  local step_shows = false
  for _, h in ipairs(hidden_with) do
    vim.api.nvim_win_set_height(win, h)
    vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = anchor, topline = anchor, topfill = 0 }); vim.cmd("normal! \5") end)
    step_shows = on_screen_truth()
    break
  end
  chk("V5 an image the warning pushes out is near, not far (one CTRL-E shows it, so it is prepared and ready)",
      step_shows and (function()
        for _, h in ipairs(hidden_with) do
          vim.api.nvim_win_set_height(win, h)
          vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = anchor, topline = anchor, topfill = 0 }) end)
          Render.refresh_sync(nb, win)
          return probe() == "near"
        end
        return false
      end)(), tostring(step_shows))
  -- the anchor line just above the window: the filler at the top holds the
  -- end of the lines under it. Another plugin's block of 4 lines drawn after
  -- ours (a mark further along the line comes later in a listing, and so on
  -- the screen) takes the filler's bottom rows, so the image is shown only
  -- when the filler reaches above them. Every window height, every filler row
  -- count, the probe against the screen.
  vim.diagnostic.reset(dns, buf)
  local bns = vim.api.nvim_create_namespace("v_blame_after")
  vim.api.nvim_buf_set_extmark(buf, bns, anchor - 1, 1, { virt_lines = { { { "b1", "Comment" } }, { { "b2", "Comment" } },
    { { "b3", "Comment" } }, { { "b4", "Comment" } } } })
  local function diag_after_ours()
    local marks = vim.api.nvim_buf_get_extmarks(buf, -1, { anchor - 1, 0 }, { anchor - 1, -1 }, { details = true, type = "virt_lines" })
    local ours_at, diag_at = nil, nil
    for i, m in ipairs(marks) do
      if m[4].ns_id == nb.border_ns and #(m[4].virt_lines or {}) > 1 then ours_at = i end
      if m[4].ns_id == bns then diag_at = i end
    end
    return ours_at ~= nil and diag_at ~= nil and diag_at > ours_at
  end
  vim.api.nvim_win_set_height(win, 9)
  Render.refresh_sync(nb, win)
  chk("V6a the other plugin's lines are drawn after ours on the anchor line", diag_after_ours())
  local tf_bad, tf_seen, tf_shown = {}, 0, 0
  for h = 3, 9 do
    vim.api.nvim_win_set_height(win, h)
    local fill = vim.api.nvim_win_text_height(win, { start_row = anchor, end_row = anchor }).fill or 0
    for t = 1, fill do
      vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = anchor + 1, topline = anchor + 1, topfill = t }) end)
      local got_tf = vim.api.nvim_win_call(win, function() return vim.fn.winsaveview().topfill end)
      if got_tf == t and vim.fn.line("w0", win) == anchor + 1 and diag_after_ours() then
        tf_seen = tf_seen + 1
        local truth, view = on_screen_truth(), probe()
        if truth then tf_shown = tf_shown + 1 end
        if (view == "visible") ~= truth then tf_bad[#tf_bad + 1] = ("h=%d topfill=%d probe %s screen %s"):format(h, t, view, tostring(truth)) end
      end
    end
  end
  chk("V6 with the anchor line above the window and another plugin's lines after ours, the probe says what the screen shows at every filler count",
      tf_seen > 0 and tf_shown > 0 and tf_shown < tf_seen and #tf_bad == 0,
      ("%d views, %d shown; %s"):format(tf_seen, tf_shown, table.concat(tf_bad, "; ")))
  -- the anchor line in view with those lines after ours: they hang below the
  -- image and never hide it
  local tv_bad, tv_seen, tv_shown = {}, 0, 0
  for h = 1, 14 do
    vim.api.nvim_win_set_height(win, h)
    vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = anchor, topline = anchor, topfill = 0 }) end)
    Render.refresh_sync(nb, win)
    if vim.fn.line("w0", win) == anchor and diag_after_ours() then
      tv_seen = tv_seen + 1
      local truth, view = on_screen_truth(), probe()
      if truth then tv_shown = tv_shown + 1 end
      if (view == "visible") ~= truth then tv_bad[#tv_bad + 1] = ("h=%d probe %s screen %s"):format(h, view, tostring(truth)) end
    end
  end
  chk("V6c with the anchor line in view and another plugin's lines after ours, the probe says what the screen shows at every window height",
      tv_seen > 0 and tv_shown > 0 and tv_shown < tv_seen and #tv_bad == 0,
      ("%d views, %d shown; %s"):format(tv_seen, tv_shown, table.concat(tv_bad, "; ")))
  vim.api.nvim_buf_clear_namespace(buf, bns, 0, -1)
  -- and lines drawn before ours, which push the image down (a mark of left
  -- gravity; the messages of diagnostics are the notebook's own rows, V3 to
  -- V5 and V8): with the anchor line above the window, at every filler count
  vim.api.nvim_buf_set_extmark(buf, bns, anchor - 1, 0, { right_gravity = false, virt_lines = { { { "b1", "Comment" } },
    { { "b2", "Comment" } }, { { "b3", "Comment" } }, { { "b4", "Comment" } } } })
  local function others_before_ours()
    local marks = vim.api.nvim_buf_get_extmarks(buf, -1, { anchor - 1, 0 }, { anchor - 1, -1 }, { details = true, type = "virt_lines" })
    local ours_at, other_at, other_after = nil, nil, false
    for i, m in ipairs(marks) do
      -- (lines above the anchor line, the cell's top border here, are not under it)
      if not m[4].virt_lines_above then
        if m[4].ns_id == nb.border_ns and #(m[4].virt_lines or {}) > 1 then ours_at = i
        elseif m[4].ns_id ~= nb.border_ns and #(m[4].virt_lines or {}) > 0 then
          if ours_at then other_after = true else other_at = i end
        end
      end
    end
    return ours_at ~= nil and other_at ~= nil and not other_after
  end
  vim.api.nvim_win_set_height(win, 9)
  Render.refresh_sync(nb, win)
  local tb_bad, tb_seen, tb_shown = {}, 0, 0
  for h = 3, 9 do
    vim.api.nvim_win_set_height(win, h)
    local fill = vim.api.nvim_win_text_height(win, { start_row = anchor, end_row = anchor }).fill or 0
    for t = 1, fill do
      vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = anchor + 1, topline = anchor + 1, topfill = t }) end)
      local got_tf = vim.api.nvim_win_call(win, function() return vim.fn.winsaveview().topfill end)
      if got_tf == t and vim.fn.line("w0", win) == anchor + 1 and others_before_ours() then
        tb_seen = tb_seen + 1
        local truth, view = on_screen_truth(), probe()
        if truth then tb_shown = tb_shown + 1 end
        if (view == "visible") ~= truth then tb_bad[#tb_bad + 1] = ("h=%d topfill=%d probe %s screen %s"):format(h, t, view, tostring(truth)) end
      end
    end
  end
  local listing = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, { anchor - 1, 0 }, { anchor - 1, -1 }, { details = true, type = "virt_lines" })) do
    listing[#listing + 1] = ("%d:%d:%d:%d"):format(m[1], m[3], m[4].ns_id, #(m[4].virt_lines or {}))
  end
  -- (the filler holds the end of the lines, ours here: shown at every count)
  chk("V6b with the anchor line above the window and another plugin's lines before ours, the probe says what the screen shows at every filler count",
      tb_seen > 0 and tb_shown > 0 and #tb_bad == 0,
      ("%d views, %d shown; %s; marks %s, ours ns %d"):format(tb_seen, tb_shown, table.concat(tb_bad, "; "), table.concat(listing, " "), nb.border_ns))
  vim.api.nvim_buf_clear_namespace(buf, bns, 0, -1)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ══ VQ. the view question copies none of the image's rows ═══════════════
-- Every sync_view asks each image in view where it is, and the question looks
-- for other plugins' lines on the anchor line. Listing the line's marks with
-- their details copies our own mark's rows too (the image's rows, 40 here)
-- into new Lua tables at every question: after a large output (a 5 MB PNG
-- leaves about 20 MB of the reader's garbage) the collector's steps are paid
-- in those allocations, inside the UI thread's time of the output (LB-13 as
-- the editor is). With our marks alone on the line (a cell of three lines: our
-- mark; a cell of one line: its header above the line too) the question lists
-- no details and never asks for our mark; the answer is the same, and with
-- another plugin's lines on the line (V3 to V6) the full listing still counts
-- them.
do
  fresh_state()
  Image._cell_override = { w = 13, h = 33 }; Image.read_cell()
  local NB = require("jupynvim.notebook")
  local Render = require("jupynvim.notebook.render")
  local CellMode = require("jupynvim.notebook.cellmode")
  local path = tmp .. "/vq.ipynb"
  local function plot_out(seed)
    return { { output_type = "display_data", metadata = vim.empty_dict(),
               data = { ["image/png"] = vim.base64.encode(png(480, 1320, seed)), ["text/plain"] = "<Figure>" } } }
  end
  local f = io.open(path, "w")
  f:write(vim.json.encode({ cells = {
    { cell_type = "code", id = "q1", metadata = vim.empty_dict(), source = "plot(1)", execution_count = 1, outputs = plot_out(11) },
    { cell_type = "code", id = "q3", metadata = vim.empty_dict(), source = "x = 1\ny = 2\nplot(3)", execution_count = 2, outputs = plot_out(12) },
  }, nbformat = 4, nbformat_minor = 5,
  metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f:close()
  local buf = J.open(path)
  wait(function() return NB.get(buf) ~= nil end, 5000)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  local win = vim.fn.bufwinid(buf)
  vim.api.nvim_win_set_height(win, 20)
  local api = vim.api
  for i, id in ipairs({ "q1", "q3" }) do
    local key = Image.output_key(Image.output_owner(buf, id), 1)
    local r = CellMode.ranges(buf)[i]
    local anchor = math.max(r.stop, r.start + 1)
    -- the anchor line in view: the question lists the line's marks
    vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = anchor, topline = anchor, topfill = 0 }) end)
    Render.refresh_sync(nb, win)
    pcall(Image.sync_view)
    wait(function() return Image.image_state(key) == "up" end, 10000)
    Render.refresh_sync(nb, win)
    local spans = nb.image_spans and nb.image_spans[id]
    local mark = spans and spans.mark
    local rows = 0
    local own = mark and api.nvim_buf_get_extmark_by_id(buf, nb.border_ns, mark, { details = true })
    if own and own[3] and own[3].virt_lines then rows = #own[3].virt_lines end
    local listed = api.nvim_buf_get_extmarks(buf, -1, { anchor - 1, 0 }, { anchor - 1, -1 }, { type = "virt_lines" })
    -- what the question asks the editor: listings with details, our mark by its id
    local details, by_mark = 0, 0
    local real_list, real_by_id = api.nvim_buf_get_extmarks, api.nvim_buf_get_extmark_by_id
    api.nvim_buf_get_extmarks = function(b, ns, s, e, o)
      if type(o) == "table" and o.details then details = details + 1 end
      return real_list(b, ns, s, e, o)
    end
    api.nvim_buf_get_extmark_by_id = function(b, ns, mid, o)
      if ns == nb.border_ns and mid == mark then by_mark = by_mark + 1 end
      return real_by_id(b, ns, mid, o)
    end
    local view = Render.output_view(nb, id, nil, key)
    api.nvim_buf_get_extmarks, api.nvim_buf_get_extmark_by_id = real_list, real_by_id
    -- what one question allocates against one listing of the line with its details (no collection in between)
    local function alloc_kb(fn)
      collectgarbage("collect")
      collectgarbage("stop")
      local k0 = collectgarbage("count")
      for _ = 1, 20 do fn() end
      local kb = (collectgarbage("count") - k0) / 20
      collectgarbage("restart")
      return kb
    end
    local q_kb = alloc_kb(function() Render.output_view(nb, id, nil, key) end)
    local l_kb = alloc_kb(function() real_list(buf, -1, { anchor - 1, 0 }, { anchor - 1, -1 }, { details = true, type = "virt_lines" }) end)
    -- (a code cell's blank row inside its frame is a mark of its own on the anchor line, before ours)
    local shape = i == 1 and "a cell of one line (its header, its blank row and our mark on the line)"
      or "a cell of three lines (its blank row and our mark on the line)"
    chk(("VQ%d the view question of an image in %s lists no details and never asks for our mark: the image's %d rows are not copied (%.2f KB a question, a listing with details %.2f KB)")
          :format(i, shape, rows, q_kb, l_kb),
        view == "visible" and mark ~= nil and rows >= 30 and #listed == i % 2 + 2 and details == 0 and by_mark == 0 and q_kb < l_kb / 2,
        ("view %s, mark %s, rows %d, marks on the line %d, listings with details %d, asked for our mark %d, %.2f KB against %.2f KB")
          :format(tostring(view), tostring(mark), rows, #listed, details, by_mark, q_kb, l_kb))
  end
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ══ V8. a wrapped anchor line ════════════════════════════════════════════
-- The cell's last line wraps to several screen rows: the image rows start
-- under its last row. At every window height, with the anchor line at the top
-- or one line below it, and above the window at every filler count, with and
-- without another plugin's lines on it, the probe says what the screen shows.
do
  fresh_state()
  Image._cell_override = { w = 13, h = 33 }; Image.read_cell()
  local NB = require("jupynvim.notebook")
  local Render = require("jupynvim.notebook.render")
  local CellMode = require("jupynvim.notebook.cellmode")
  local path = tmp .. "/vw.ipynb"
  local f = io.open(path, "w")
  f:write(vim.json.encode({ cells = {
    { cell_type = "code", id = "w1", metadata = vim.empty_dict(), source = "x = 0\nplot(" .. string.rep("a", 200) .. ")", execution_count = 1,
      outputs = { { output_type = "display_data", metadata = vim.empty_dict(),
                    data = { ["image/png"] = vim.base64.encode(png(480, 99, 7)), ["text/plain"] = "<Figure>" } } } },
    { cell_type = "code", id = "w2", metadata = vim.empty_dict(), source = "x = 1\n" .. string.rep("y = 2\n", 40), execution_count = vim.NIL, outputs = {} },
  }, nbformat = 4, nbformat_minor = 5,
  metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f:close()
  local buf = J.open(path)
  wait(function() return NB.get(buf) ~= nil end, 5000)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  local win = vim.fn.bufwinid(buf)
  vim.wo[win].wrap = true
  local key = Image.output_key(Image.output_owner(buf, "w1"), 1)
  Render.refresh_sync(nb, win)
  wait(function() return Image.image_state(key) == "up" end, 10000)
  Render.refresh_sync(nb, win)
  local r1 = CellMode.ranges(buf)[1]
  local anchor = math.max(r1.stop, r1.start + 1)
  local function on_screen_truth()
    vim.cmd("redraw")
    local h = vim.api.nvim_win_get_height(win)
    local wi = vim.fn.getwininfo(win)[1]
    for r = wi.winrow, wi.winrow + h - 1 do
      for c = wi.wincol, wi.wincol + 20 do
        if vim.fn.screenchar(r, c) == 0x10EEEE then return true end
      end
    end
    return false
  end
  local function probe() return Render.output_view(nb, "w1", nil, key) end
  local th = vim.api.nvim_win_text_height(win, { start_row = anchor - 1, end_row = anchor - 1 })
  local wrapped = (th.all - (th.fill or 0))
  local bad, seen, shown = {}, {}, {}
  -- one view: the probe against the screen, counted by the kind of view
  local function look(kind, what)
    seen[kind] = (seen[kind] or 0) + 1
    local truth, view = on_screen_truth(), probe()
    if truth then shown[kind] = (shown[kind] or 0) + 1 end
    if (view == "visible") ~= truth then bad[#bad + 1] = ("%s: probe %s screen %s"):format(what, view, tostring(truth)) end
  end
  local dns = vim.api.nvim_create_namespace("vw_diag")
  vim.diagnostic.config({ virtual_lines = true, virtual_text = false, signs = false, underline = false }, dns)
  for _, with_diag in ipairs({ false, true }) do
    if with_diag then
      vim.diagnostic.set(dns, buf, { { lnum = anchor - 1, col = 0, end_lnum = anchor - 1, end_col = 1, severity = vim.diagnostic.severity.WARN,
        message = "w1\nw2\nw3" } })
    end
    for h = 2, 12 do
      vim.api.nvim_win_set_height(win, h)
      for _, top in ipairs({ anchor - 1, anchor }) do
        vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = top, topline = top, topfill = 0, skipcol = 0 }) end)
        Render.refresh_sync(nb, win)
        if vim.fn.line("w0", win) == top then
          look(top == anchor and "top" or "below", ("diag %s h=%d top=%d"):format(tostring(with_diag), h, top - anchor))
        end
      end
      local fill = vim.api.nvim_win_text_height(win, { start_row = anchor, end_row = anchor }).fill or 0
      for t = 1, fill do
        vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = anchor + 1, topline = anchor + 1, topfill = t }) end)
        local got_tf = vim.api.nvim_win_call(win, function() return vim.fn.winsaveview().topfill end)
        if got_tf == t and vim.fn.line("w0", win) == anchor + 1 then
          look("filler", ("diag %s h=%d topfill=%d"):format(tostring(with_diag), h, t))
        end
      end
      -- 'smoothscroll': the window starts inside the anchor line, its first rows scrolled off
      vim.wo[win].smoothscroll = true
      local textw = vim.fn.getwininfo(win)[1].width - vim.fn.getwininfo(win)[1].textoff
      for skip = 1, wrapped - 1 do
        vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = anchor, topline = anchor, topfill = 0, skipcol = skip * textw }) end)
        local got_sk = vim.api.nvim_win_call(win, function() return vim.fn.winsaveview().skipcol end)
        if got_sk == skip * textw and vim.fn.line("w0", win) == anchor then
          look("smooth", ("diag %s h=%d skipped %d rows"):format(tostring(with_diag), h, skip))
        end
      end
      vim.wo[win].smoothscroll = false
    end
  end
  local every = true
  for _, kind in ipairs({ "top", "below", "filler", "smooth" }) do
    -- each kind of view seen, the image both shown and not among them (in the
    -- filler always shown: it holds the end of the lines, the image's rows here;
    -- V6 has the filler without it)
    if not (seen[kind] and (shown[kind] or 0) > 0 and (kind == "filler" or shown[kind] < seen[kind])) then every = false end
  end
  chk(("V8 a wrapped anchor line (%d rows): at every window height, with it at the top, one line below the top, above the window (each filler count) and partly scrolled off ('smoothscroll'), the probe says what the screen shows (%s)"):format(
        wrapped, vim.inspect({ seen = seen, shown = shown }, { newline = "", indent = "" })),
      wrapped >= 3 and every and #bad == 0, table.concat(bad, "; "))
  vim.diagnostic.reset(dns, buf)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ══ V7. near is a window height of lines from what a window shows (D11) ═══
-- Neovim scrolls by lines (V5: one CTRL-E can bring a whole cell's rows in),
-- so an image whose anchor line is within a window height of lines above w0
-- or below w$ is near, one line more is far.
do
  fresh_state()
  Image._cell_override = { w = 13, h = 33 }; Image.read_cell()
  local NB = require("jupynvim.notebook")
  local Render = require("jupynvim.notebook.render")
  local CellMode = require("jupynvim.notebook.cellmode")
  local cells = {}
  for i = 1, 40 do
    cells[i] = { cell_type = "code", id = "vn" .. i, metadata = vim.empty_dict(), source = "plot(" .. i .. ")", execution_count = i,
      outputs = { { output_type = "display_data", metadata = vim.empty_dict(),
                    data = { ["image/png"] = vim.base64.encode(png(160, 99, 300 + i)), ["text/plain"] = "<Figure>" } } } }
  end
  local path = tmp .. "/vn.ipynb"
  local f = io.open(path, "w")
  f:write(vim.json.encode({ cells = cells, nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f:close()
  local buf = J.open(path)
  wait(function() return NB.get(buf) ~= nil end, 5000)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  local win = vim.fn.bufwinid(buf)
  Render.refresh_sync(nb, win)
  local keys = {}
  for i = 1, 40 do keys[i] = Image.output_key(Image.output_owner(buf, "vn" .. i), 1) end
  wait(function() for i = 1, 40 do if not Image.box(keys[i]) then return false end end return true end, 8000)
  -- (the open sends each plot as a stand-in, its bytes fetched when it nears a window, D32: every plot's bytes are
  -- fetched here first, so that each image below waits with its bytes, as the rule of V10 is about)
  local Fetch = require("jupynvim.notebook.image_fetch")
  for i = 1, 40 do
    local e = R.entries[keys[i]]
    if e and e.lazy ~= nil then Fetch.get(buf, e.lazy, function() end) end
  end
  wait(function()
    for i = 1, 40 do
      local e = R.entries[keys[i]]
      if not e or e.lazy ~= nil or e.probing or e.waiting then return false end
    end
    return true
  end, 8000)
  Render.refresh_sync(nb, win)
  local h = 8
  vim.api.nvim_win_set_height(win, h)
  local ranges = CellMode.ranges(buf)
  vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = ranges[20].start + 1, topline = ranges[20].start + 1, topfill = 0 }) end)
  vim.cmd("redraw")
  local w0, wl = vim.fn.line("w0", win), vim.fn.line("w$", win)
  local wrong, at_edge = {}, { above_in = false, above_out = false, below_in = false, below_out = false }
  for i = 1, 40 do
    local r = ranges[i]
    local anchor = math.max(r.stop, r.start + 1)
    local said = Render.output_view(nb, "vn" .. i, nil, keys[i])
    if said ~= "visible" then
      local want = (anchor >= w0 - h and anchor <= wl + h) and "near" or "far"
      if said ~= want then wrong[#wrong + 1] = ("cell %d anchor %d (w0 %d, w$ %d): %s, want %s"):format(i, anchor, w0, wl, said, want) end
      -- (both kinds on both sides: the cells' lines are not one per cell, so
      -- the edge lines themselves need not be anchors)
      local side = anchor < w0 and "above" or "below"
      at_edge[side .. (want == "near" and "_in" or "_out")] = true
    end
  end
  chk("V7 near exactly when the anchor line is within a window height of lines of w0 or w$: near and far ones on both sides",
      #wrong == 0 and at_edge.above_in and at_edge.above_out and at_edge.below_in and at_edge.below_out,
      table.concat(wrong, "; ") .. " " .. vim.inspect(at_edge))
  -- the view also says how far: the lines between the image's anchor and the window's lines
  local views, off = {}, {}
  for i = 1, 40 do
    local r = ranges[i]
    local anchor = math.max(r.stop, r.start + 1)
    local said, dist = Render.output_view(nb, "vn" .. i, nil, keys[i])
    views[i] = { said = said, dist = dist }
    local want = (said == "visible") and 0 or ((anchor < w0 and w0 - anchor) or (anchor > wl and anchor - wl) or 0)
    if dist ~= want then off[#off + 1] = ("cell %d: %s lines, want %d"):format(i, tostring(dist), want) end
  end
  chk("V9 the view says how many lines the image's anchor is from the window's lines (0 in view)", #off == 0, table.concat(off, "; "))
  -- with room for the images in view and one more, that one is the nearest to the window
  local canvas7 = 13 * 13 * 3 * 33 * 4               -- 160 x 99 px at 13 x 33: 13 x 3 cells
  local n_vis, best = 0, nil
  for i = 1, 40 do
    local v = views[i]
    if v.said == "visible" then n_vis = n_vis + 1
    elseif v.said == "near" then
      local d, db = v.dist or math.huge, best and (views[best].dist or math.huge)
      if not best or d < db or (d == db and tostring(keys[i]) < tostring(keys[best])) then best = i end
    end
  end
  Image._forget_uploads()                         -- (every image waits again)
  Image._storage_override = math.floor(canvas7 * (n_vis + 1) / 0.8) + 10
  local p7 = R.stat.prepares
  Image.sync_view()
  -- (the images in view are prepared at once; the nearest near one starts when those have landed)
  wait(function() return R.stat.prepares - p7 >= n_vis + 1 end, 8000)
  vim.wait(300)
  local started7 = R.stat.prepares - p7
  local came7 = {}
  for i = 1, 40 do
    if views[i].said == "near" and Image.image_state(keys[i]) ~= "sized" then came7[#came7 + 1] = i end
  end
  chk(("V10 with room for the %d images in view and one more, the one prepared is the nearest to the window (cell %s, %s lines away)"):format(
        n_vis, tostring(best), tostring(best and views[best].dist)),
      n_vis > 0 and best ~= nil and started7 == n_vis + 1 and #came7 == 1 and came7[1] == best,
      ("%d PREPAREs, near ones that came: %s"):format(started7, table.concat(came7, ",")))
  Image._storage_override = nil
  -- one look at the window finds each cell's place in the notebook from a
  -- map: the cells are walked once, not once for every image (reads of a
  -- cell's id are counted)
  local reads = 0
  local saved = {}
  for n, c in ipairs(nb.cells) do
    local id, mt = rawget(c, "id"), getmetatable(c)
    saved[n] = { id = id, mt = mt }
    rawset(c, "id", nil)
    setmetatable(c, { __index = function(t, k)
      if k == "id" then reads = reads + 1; return id end
      local idx = mt and mt.__index
      if type(idx) == "function" then return idx(t, k) end
      if type(idx) == "table" then return idx[k] end
    end })
  end
  nb._cell_index = nil
  -- (and what a look asks Neovim: the window's lines once for the notebook,
  -- the marks of a line only for a cell at the window)
  local real_line, real_marks = vim.fn.line, vim.api.nvim_buf_get_extmarks
  local line_asks, mark_asks = 0, 0
  vim.fn.line = function(...) line_asks = line_asks + 1; return real_line(...) end
  vim.api.nvim_buf_get_extmarks = function(...) mark_asks = mark_asks + 1; return real_marks(...) end
  Image.sync_view()
  vim.fn.line, vim.api.nvim_buf_get_extmarks = real_line, real_marks
  local first_look = reads
  reads = 0
  Image.sync_view()
  local next_look = reads
  -- a cell moved: its new place is found, not the old one
  local found_before = Render._cell_index(nb, "vn7")
  nb.cells[7], nb.cells[9] = nb.cells[9], nb.cells[7]
  local found_after = Render._cell_index(nb, "vn7")
  nb.cells[7], nb.cells[9] = nb.cells[9], nb.cells[7]
  local gone = Render._cell_index(nb, "no such cell")
  -- during one look, 50 images of cells that are not in this notebook (a
  -- markdown image asks every open notebook) walk it once
  reads = 0
  nb._cell_index = nil
  Image._view_pass = -7
  for _ = 1, 50 do Render._cell_index(nb, "no such cell") end
  Image._view_pass = nil
  local miss_reads = reads
  for n, c in ipairs(nb.cells) do
    setmetatable(c, saved[n].mt)
    rawset(c, "id", saved[n].id)
  end
  chk(("V11 one look at the window with 40 image cells reads cell ids %d times, the next %d: a walk of the notebook at most, not one for every image"):format(first_look, next_look),
      first_look > 0 and first_look <= 200 and next_look <= 120, first_look .. " " .. next_look)
  chk("V12 a cell that moved is found at its new place, one that is not there is not found", found_before == 7 and found_after == 9 and gone == nil,
      vim.inspect({ found_before, found_after, gone }))
  chk(("V13 during one look, 50 images of cells that are not in the notebook walk its 40 cells once: %d reads of a cell id"):format(miss_reads),
      miss_reads == 40, tostring(miss_reads))
  chk(("V14 one look at the window with 40 image cells asks the window's first and last line once (%d calls) and lists the marks of a line only for the cells at the window (%d listings)"):format(
        line_asks, mark_asks),
      line_asks == 2 and mark_asks <= 6, line_asks .. " " .. mark_asks)
  -- a markdown image two open notebooks show: the best class of the two, and the least distance among those of that class
  local real_all, real_ov = NB.all, Render.output_view
  local nb_a, nb_b = { "a" }, { "b" }
  local says = { [nb_a] = { "near", 7 }, [nb_b] = { "near", 2 } }
  Render.output_view = function(onb) return says[onb][1], says[onb][2] end
  local function md_view(order)
    NB.all = function() return order end
    local c, d = Render.md_image_view("cell", "key")
    return tostring(c) .. " " .. tostring(d)
  end
  local got15 = { md_view({ nb_a, nb_b }), md_view({ nb_b, nb_a }) }
  says[nb_a] = { "far", 30 }
  got15[3], got15[4] = md_view({ nb_a, nb_b }), md_view({ nb_b, nb_a })
  says[nb_b] = { "far", 90 }
  got15[5], got15[6] = md_view({ nb_a, nb_b }), md_view({ nb_b, nb_a })
  says[nb_b] = { "visible", 0 }
  got15[7], got15[8] = md_view({ nb_a, nb_b }), md_view({ nb_b, nb_a })
  NB.all, Render.output_view = real_all, real_ov
  chk("V15 a markdown image two open notebooks show is as near as the nearer says, whichever is asked first: near 7 and near 2 give near 2, far 30 and near 2 near 2, far 30 and far 90 far 30, far and visible visible 0",
      table.concat(got15, "; ") == "near 2; near 2; near 2; near 2; far 30; far 30; visible 0; visible 0", table.concat(got15, "; "))
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ══ W. a backend that writes the terminal keeps the order of its writes (D16) ═
do
  fresh_state()
  tty_ui = false
  Image._ui_changed("leave")                    -- (the module forgets the UI it had)
  local calls, pending = {}, {}
  local client = { job = 1 }
  function client:call_sync() return nil end
  function client:call(method, params, cb)
    calls[#calls + 1] = { method = method, data = params and params.data }
    pending[#pending + 1] = cb
  end
  -- an editor that never had a terminal UI (the tests, a headless server): its backend writes the terminal
  Image._had_ui, Image._remote_mode = false, false
  -- (the ids freed so far are used oldest first: take them, so the next free is the next use)
  while R.free_n > 0 do Image._alloc_id() end
  Image.attach(client, vim.env.JUPYNVIM_TTY)
  Image.set_medium(nil)
  local function writes() local n = 0 for _, c in ipairs(calls) do if c.method == "kitty_write" then n = n + 1 end end return n end
  local function answer_next() local cb = table.remove(pending, 1); if cb then cb(nil, {}) end end
  Image.request("w1", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return writes() >= 1 end, 8000)
  chk("W1 the first upload is one kitty_write to the backend", writes() == 1 and calls[#calls].data:find("\27_Ga=t", 1, true) == 1,
      tostring(writes()))
  local id = Image._placements.w1.image_id
  -- the image goes and another comes that takes its id again, while the first write is not answered yet
  Image.release("w1")
  Image.request("w2", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return Image._placements.w2 and Image._placements.w2.state == "queued" or Image.image_state("w2") == "up" end, 3000)
  vim.wait(400)
  chk("W2 nothing more is sent while the first write is unanswered: the delete and the next upload wait", writes() == 1,
      tostring(writes()))
  answer_next()
  wait(function() return writes() >= 2 end, 3000)
  chk("W3 then the delete of the freed id goes", writes() == 2 and calls[#calls].data == ("\27_Ga=d,d=I,i=%d,q=2\27\\"):format(id),
      calls[#calls] and (calls[#calls].data or ""):sub(1, 60):gsub("\27", "<E>") or "none")
  answer_next()
  wait(function() return writes() >= 3 end, 8000)
  local last = calls[#calls]
  chk("W4 and only then the upload that reuses it: a=t with the same id, after the delete", writes() == 3 and last.data:find("\27_Ga=t", 1, true) == 1
      and last.data:find("i=" .. id, 1, true) ~= nil, ("%d writes, id %d, upload %s"):format(writes(), id, (last.data or ""):sub(1, 70):gsub("\27", "<E>")))
  while #pending > 0 do answer_next() end
  Image.release("w2")
  while #pending > 0 do answer_next() end
  Image.set_client(nil)
  tty_ui = true
  Image._remote_mode, Image._had_ui = false, true
  Image._ui_changed("enter")
end

-- ══ Y. the kitty renderer places each image at its own box ═══════════════
do
  fresh_state()
  Image._cell_override = { w = 13, h = 33 }; Image.read_cell()
  J.config.image_renderer = "kitty"
  local NB = require("jupynvim.notebook")
  local Render = require("jupynvim.notebook.render")
  local path = tmp .. "/y.ipynb"
  local function out(w, h, seed)
    return { output_type = "display_data", metadata = vim.empty_dict(),
             data = { ["image/png"] = vim.base64.encode(png(w, h, seed)), ["text/plain"] = "<Figure>" } }
  end
  local f = io.open(path, "w")
  f:write(vim.json.encode({ cells = {
    { cell_type = "code", id = "y1", metadata = vim.empty_dict(), source = "plots()", execution_count = 1,
      outputs = { out(480, 160, 61), out(320, 99, 62) } },
    { cell_type = "code", id = "y2", metadata = vim.empty_dict(), source = "x = 1\n" .. string.rep("y = 2\n", 40), execution_count = vim.NIL, outputs = {} },
  }, nbformat = 4, nbformat_minor = 5,
  metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f:close()
  reset()
  local buf = J.open(path)
  wait(function() return NB.get(buf) ~= nil end, 5000)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  local win = vim.fn.bufwinid(buf)
  vim.api.nvim_win_set_height(win, 40)
  local owner = Image.output_owner(buf, "y1")
  local k1, k2 = Image.output_key(owner, 1), Image.output_key(owner, 2)
  Render.refresh_sync(nb, win)
  wait(function() return Image.image_state(k1) == "up" and Image.image_state(k2) == "up" end, 10000)
  Render.refresh_sync(nb, win)
  local places = {}
  wait(function()
    places = {}
    for _, s in ipairs(ui_out) do
      for row, col, id, c, r in s:gmatch("\27%[(%d+);(%d+)H\27_Ga=p,i=(%d+),p=%d+,c=(%d+),r=(%d+)") do
        places[tonumber(id)] = { row = tonumber(row), col = tonumber(col), c = tonumber(c), r = tonumber(r) }
      end
    end
    return places[Image.image_id_of(k1) or -1] and places[Image.image_id_of(k2) or -1]
  end, 5000)
  local b1, b2 = Image.box(k1), Image.box(k2)
  local p1, p2 = places[Image.image_id_of(k1) or -1], places[Image.image_id_of(k2) or -1]
  chk("Y1 a 480 x 160 plot is placed at its own box (37 x 5 at 13 x 33), not a fixed size",
      b1 and p1 and b1.cols == 37 and b1.rows == 5 and p1.c == b1.cols and p1.r == b1.rows, vim.inspect({ b1, p1 }))
  chk("Y2 the second image of the cell at its box (25 x 3), one gap row below the first",
      b2 and p2 and p2.c == b2.cols and p2.r == b2.rows and p2.row - p1.row == b1.rows + 1, vim.inspect({ b2, p2, p1 }))
  local r1 = require("jupynvim.notebook.cellmode").ranges(buf)[1]
  local sp = vim.fn.screenpos(win, math.max(r1.stop, r1.start + 1), 1)
  -- (under the last line: the cell's blank row, its bottom border and the gap row before the images)
  chk("Y3 the first one starts under the cell's last line, its blank row, its border row and the gap row",
      p1 and p1.row == sp.row + 4, vim.inspect({ p1, sp }))
  -- a re-run with one plot fewer: the second key and its hooks go
  chk("Y4 a key's view and refresh hooks are kept while it shows", nb.image_hooks and nb.image_hooks[k2] ~= nil)
  nb.cells[1].outputs = { nb.cells[1].outputs[1] }
  Render.refresh_sync(nb, win)
  chk("Y5 an output that is gone takes its key's hooks with it", Image.image_state(k2) == nil and nb.image_hooks[k2] == nil
      and nb.image_hooks[k1] ~= nil, tostring(Image.image_state(k2)))
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  -- another plugin's lines on the anchor line (a diagnostic of 4 lines) and an
  -- anchor line that wraps: the image is placed on the row after the cell's
  -- bottom border, wherever the screen draws it
  reset()
  local f2 = io.open(tmp .. "/y2.ipynb", "w")
  f2:write(vim.json.encode({ cells = {
    { cell_type = "code", id = "y3", metadata = vim.empty_dict(), source = "plot(" .. string.rep("a", 110) .. ")", execution_count = 1,
      outputs = { out(480, 160, 63) } },
    { cell_type = "code", id = "y4", metadata = vim.empty_dict(), source = "x = 1\n" .. string.rep("y = 2\n", 40), execution_count = vim.NIL, outputs = {} },
  }, nbformat = 4, nbformat_minor = 5,
  metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f2:close()
  buf = J.open(tmp .. "/y2.ipynb")
  wait(function() return NB.get(buf) ~= nil end, 5000)
  vim.api.nvim_set_current_buf(buf)
  nb = NB.get(buf)
  win = vim.fn.bufwinid(buf)
  vim.api.nvim_win_set_height(win, 40)
  vim.wo[win].wrap = true
  local ranges2 = require("jupynvim.notebook.cellmode").ranges(buf)
  local anchor2 = math.max(ranges2[1].stop, ranges2[1].start + 1)
  local dns = vim.api.nvim_create_namespace("y_diag")
  vim.diagnostic.config({ virtual_lines = true, virtual_text = false, signs = false, underline = false }, dns)
  vim.diagnostic.set(dns, buf, { { lnum = anchor2 - 1, col = 0, end_lnum = anchor2 - 1, end_col = 1, severity = vim.diagnostic.severity.WARN,
    message = "w1\nw2\nw3\nw4" } })
  local k3 = Image.output_key(Image.output_owner(buf, "y3"), 1)
  Render.refresh_sync(nb, win)
  wait(function() return Image.image_state(k3) == "up" end, 10000)
  -- (the renders its arrival asks for first; then it is placed from the screen as it stands)
  vim.wait(300)
  Image.force_replace(k3)
  reset()
  Render.refresh_sync(nb, win)
  local p3
  wait(function()
    for _, s in ipairs(ui_out) do
      for row, col, id, c, r in s:gmatch("\27%[(%d+);(%d+)H\27_Ga=p,i=(%d+),p=%d+,c=(%d+),r=(%d+)") do
        if tonumber(id) == Image.image_id_of(k3) then p3 = { row = tonumber(row), c = tonumber(c), r = tonumber(r) } end
      end
    end
    return p3 ~= nil
  end, 5000)
  vim.cmd("redraw")
  local sp3 = vim.fn.screenpos(win, anchor2, 1)
  local border_row
  for r = sp3.row + 1, sp3.row + 20 do
    local line = ""
    for c = 1, 12 do line = line .. vim.fn.screenstring(r, c) end
    if line:find("\u{2570}", 1, true) then border_row = r; break end
  end
  local th = vim.api.nvim_win_text_height(win, { start_row = anchor2 - 1, end_row = anchor2 - 1 })
  chk("Y7 with a wrapped anchor line and a warning on it the image is placed under the cell's bottom border and the gap row",
      p3 and border_row and p3.row == border_row + 2 and (th.all - (th.fill or 0)) > 1,
      vim.inspect({ p3, border_row, sp3.row, th, (function()
        local t = {}
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, { anchor2 - 1, 0 }, { anchor2 - 1, -1 }, { details = true, type = "virt_lines" })) do
          t[#t + 1] = ("%d:%d:%d"):format(m[1], m[4].ns_id, #(m[4].virt_lines or {}))
        end
        return table.concat(t, " ") .. " mark " .. tostring(nb.image_spans and nb.image_spans.y3 and nb.image_spans.y3.mark) .. " ns " .. nb.border_ns
      end)() }))
  vim.diagnostic.reset(dns, buf)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  J.config.image_renderer = "placeholder"
  -- a markdown image taken out of its cell's source takes its key's hooks with it
  local f3 = io.open(tmp .. "/y3.ipynb", "w")
  f3:write(vim.json.encode({ cells = {
    { cell_type = "markdown", id = "ym", metadata = vim.empty_dict(),
      source = "# pic\n\n![p](data:image/png;base64," .. vim.base64.encode(png(120, 90, 64)) .. ")\n" },
  }, nbformat = 4, nbformat_minor = 5,
  metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f3:close()
  buf = J.open(tmp .. "/y3.ipynb")
  wait(function() return NB.get(buf) ~= nil end, 5000)
  vim.api.nvim_set_current_buf(buf)
  nb = NB.get(buf)
  win = vim.fn.bufwinid(buf)
  Render.refresh_sync(nb, win)
  local had = nb.image_hooks and nb.image_hooks["ym_md_1"] ~= nil
  nb.cells[1].source = "# pic\n"
  Render.refresh_sync(nb, win)
  chk("Y8 a markdown image taken out of its source frees its key and its hooks", had and nb.image_hooks["ym_md_1"] == nil
      and Image.box("ym_md_1") == nil, tostring(had))
  J.config.image_renderer = "kitty"
  buf = J.open(tmp .. "/y.ipynb")
  wait(function() return NB.get(buf) ~= nil end, 5000)
  vim.api.nvim_set_current_buf(buf)
  nb = NB.get(buf)
  win = vim.fn.bufwinid(buf)
  wait(function() return Image.image_state(Image.output_key(Image.output_owner(buf, "y1"), 1)) == "up" end, 10000)
  -- the notebook closed while a placement is on its way: nothing to place, no error
  Render.refresh_sync(nb, win)
  vim.v.errmsg = ""
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  vim.wait(200)
  chk("Y6 a notebook wiped with a placement on its way gives no error", vim.v.errmsg == "", vim.v.errmsg)
  J.config.image_renderer = "placeholder"
end

-- ══ X. what the user sees of it: stats, commands, health ═════════════════
do
  fresh_state()
  Image.request("x1", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  up("x1")
  local st = Image.stats()
  chk("X1 stats name the uploads, terminal bytes, storage, budget, evictions, medium, cell, scale and scheme",
      st.uploads >= 1 and st.terminal_bytes > 0 and st.storage > 0 and st.budget > st.storage and st.evictions ~= nil
        and st.medium == "shm" and st.cell_w == 13 and st.cell_h == 33 and st.cell_exact == true and st.scale == 1
        and (st.scheme == "dark" or st.scheme == "light"), vim.inspect(st))
  local seen = {}
  local real_notify = vim.notify
  vim.notify = function(m) seen[#seen + 1] = tostring(m) end
  vim.cmd("JupynvimRenderStats")
  local text = table.concat(seen, "\n")
  chk("X2 :JupynvimRenderStats prints the image lines: uploads, storage, budget, evictions, medium, cell, exact, scale, scheme",
      text:find("images:", 1, true) and text:find("uploaded", 1, true) and text:find("budget", 1, true)
        and text:find("evicted", 1, true) and text:find("medium: shm", 1, true) and text:find("cell: 13x33 px (exact)", 1, true)
        and text:find("scale: 1", 1, true) and text:find("scheme:", 1, true), text)
  seen = {}
  vim.cmd("JupynvimImageMode chafa")
  chk("X3 :JupynvimImageMode chafa is the text mode under its old name", J.config.image_renderer == "text" and Image.renderer() == "text"
      and table.concat(seen, " "):find("image_renderer = text", 1, true) ~= nil, J.config.image_renderer)
  seen = {}
  vim.cmd("JupynvimImageMode bogus")
  chk("X4 an unknown mode is refused with the usage naming placeholder, kitty and text",
      J.config.image_renderer == "text" and table.concat(seen, " "):find("placeholder|kitty|text", 1, true) ~= nil, table.concat(seen, " "))
  vim.cmd("JupynvimImageMode placeholder")
  chk("X5 and placeholder brings the default back", J.config.image_renderer == "placeholder")
  vim.notify = real_notify
  -- :checkhealth
  local lines = {}
  local h = { start = function(t) lines[#lines + 1] = "start " .. t end, ok = function(m) lines[#lines + 1] = "ok " .. m end,
              info = function(m) lines[#lines + 1] = "info " .. m end, warn = function(m) lines[#lines + 1] = "warn " .. m end,
              error = function(m) lines[#lines + 1] = "error " .. m end }
  require("jupynvim.health")._images(h)
  local all = table.concat(lines, "\n")
  chk("X6 :checkhealth names the ten image kinds that run, the cell, the scale, the scheme, the medium and the storage",
      all:find("all 10 run", 1, true) and all:find("IMAGE_SHM_STAT", 1, true) and all:find("DISPLAY_SCALE", 1, true)
        and all:find("cell: 13x33 px", 1, true) and all:find("scale: 1", 1, true) and all:find("medium: shm", 1, true)
        and all:find("terminal storage:", 1, true) and all:find("budget", 1, true), all)
  -- the library still opening is not a missing one
  local real_status = N.status
  N.status = function() local s = vim.deepcopy(real_status()); s.state = "unloaded"; return s end
  lines = {}
  require("jupynvim.health")._images(h)
  N.status = real_status
  all = table.concat(lines, "\n")
  chk("X7 while the library opens :checkhealth says so, not that images are PNG only",
      all:find("still being opened", 1, true) ~= nil and not all:find("PNG only", 1, true), all)
  -- a library that is not there: the one line says what images lose, and does not also say that everything works
  N.status = function() local s = vim.deepcopy(real_status()); s.state = "missing"; return s end
  lines = {}
  require("jupynvim.health")._images(h)
  N.status = real_status
  all = table.concat(lines, "\n")
  chk("X7b without the library :checkhealth says images are PNG only, and not that everything works",
      all:find("PNG only without libjupynvim", 1, true) ~= nil and not all:find("everything works", 1, true), all)
  -- before any notebook loaded the image module, it is not loaded for :checkhealth
  local mod = package.loaded["jupynvim.notebook.image"]
  package.loaded["jupynvim.notebook.image"] = nil
  lines = {}
  require("jupynvim.health")._images(h)
  local loaded_now = package.loaded["jupynvim.notebook.image"] ~= nil
  package.loaded["jupynvim.notebook.image"] = mod
  all = table.concat(lines, "\n")
  chk("X8 with no notebook open :checkhealth loads no image module and says what it cannot know yet",
      not loaded_now and all:find("no notebook has drawn an image", 1, true) ~= nil, all)
  Image.release("x1")
end

-- ══ Z. the temporary-file medium and the three-step question (D6, D7) ════
-- Each upload takes the first of shared memory, a temporary file and direct that the terminal confirmed and
-- the library can make for that canvas. The questions of the first two go out in one write, shared memory
-- first; every object the library makes for the terminal (a question's 3 bytes, a canvas) is gone once it
-- was read, refused, cancelled, held, released or the editor quits.
do
  local FILES, files_here = fx.dir, fx.here
  local function bit3(flags) return flags % 16 >= 8 end                -- PREPARE flags bit 3, FLAG_FILE_OK
  local function writes_with(pat)
    local l = {}
    for _, w in ipairs(ui_out) do if w:find(pat, 1, true) then l[#l + 1] = w end end
    return l
  end
  local function count_of(w, pat) return select(2, w:gsub(pat:gsub("%p", "%%%0"), "")) end
  local function exists(path) return path ~= nil and vim.uv.fs_stat(path) ~= nil end
  local function rm(path) if path then os.remove(path) end end
  local function to_file() return pcall(Image.set_medium, "file") end   -- (a failed call is shown by the checks that follow)
  -- the names the library made for each question, and every PREPARE request, as the library saw them
  local real_q, real_prep = Job.query, Job.prepare
  local qn, fn, preps = {}, {}, {}
  local function watch()
    qn, fn, preps = {}, {}, {}
    Job.query, Job.prepare = real_q, real_prep
    Job.query = function(qid, wrap, medium)
      local name, esc = real_q(qid, wrap, medium)
      -- (the direct question makes no object: its name is empty)
      if name and name ~= "" then
        if medium == "file" then fn[#fn + 1] = name else qn[#qn + 1] = name end
      end
      return name, esc
    end
    Job.prepare = function(src, r, cb, o)
      preps[#preps + 1] = { medium = r.medium, flags = r.flags, mode = r.mode }
      return real_prep(src, r, cb, o)
    end
  end
  local clock = 7000
  local real_now = Image._now_ms
  local function fake_clock() Image._now_ms = function() return clock end; Image._stat_ms = 10 end
  local function real_clock() Image._now_ms = real_now; Image._stat_ms = 50 end
  local function sized_up(key, src)
    Image.request(key, src or PLOT, opts_for({ mime = "image/png" }))
    Image.sync_view()
    return up(key)
  end
  local function seen_of(key)
    local img = Image._placements[key]
    return img and term.images[img.image_id]
  end

  -- Z1: shared memory refused, the file read: the medium is file, the upload one write of a path
  fresh_state(); Image.set_medium(nil); watch()
  -- (a short folder with a trailing slash, a link to this run's files placed in the run's own root: the path is
  -- made without the slash, and the file's path stays at 100 bytes or less, which the escape of a local upload
  -- under 200 bytes needs and the long folder of the editor's $TMPDIR here would not give)
  local short = (vim.env.JNV_RUN_ROOT or vim.fs.dirname(tmp)) .. "/z"
  os.remove(short)
  vim.uv.fs_symlink(FILES, short)
  vim.env.TMPDIR = short .. "/"
  term.shm = false
  reset()
  Image.request("z1", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("Z1 the terminal refuses shared memory and reads files: the medium is file", wait(function() return Image.medium() == "file" end, 4000),
      tostring(Image.medium()))
  chk("Z1a the three questions went out in one write, shared memory first, then the file, then direct, and the file step settled the question",
      #term.queries == 3 and count_out("a=q") == 1 and term.qmedia[1] == "s" and term.qmedia[2] == "t" and term.qmedia[3] == "d" and Image._file_ok == true,
      vim.inspect(term.qmedia) .. " " .. tostring(Image._file_ok))
  chk("Z1b the image is up", up("z1"))
  local ups = writes_with("a=t,")
  local z1 = seen_of("z1")
  local w1 = ups[1] or ""
  -- the transmit is the one escape with a=t; its size is the keys, the path's base64 and the two ends, and
  -- under 200 bytes for a path of 100 bytes or less (the placement escape follows it in the same write)
  local tx = w1:match("\27_Ga=t,[^\27]*\27\\") or ""
  local b64 = z1 and vim.base64.encode(z1.name) or ""
  chk("Z1c the upload is one write holding t=t and the path's base64, no chunk, no S, no O, no t=s, no o=z",
      #ups == 1 and w1:find("t=t", 1, true) ~= nil and z1 ~= nil and z1.medium == "file"
        and w1:find(b64, 1, true) ~= nil and not w1:find("m=1", 1, true) and not w1:find(",S=", 1, true)
        and not w1:find(",O=", 1, true) and not w1:find("t=s", 1, true) and not w1:find("o=z", 1, true) and not z1.name:find("//", 1, true),
      #ups .. " writes, " .. #w1 .. " bytes, " .. tostring(z1 and z1.name))
  chk("Z1h the transmit is the keys, the base64 of the path and the two ends, nothing else, and under 200 bytes for a path of 100 bytes or less",
      z1 ~= nil and #tx > 0 and tx == ("\27_Ga=t,f=32,s=650,v=495,t=t,i=%d,q=2;%s\27\\"):format(Image.image_id_of("z1") or 0, b64)
        and (#z1.name > 100 or #tx < 200),
      (z1 and #z1.name or "no file") .. " byte path, " .. #tx .. " byte escape, " .. #w1 .. " byte write: " .. tx:gsub("%c", "?"))
  -- the whole write, placement included, is what the library adds besides the path's base64, plus that: with the
  -- temp folder macOS gives (48 bytes; the longest file name: a 5 digit pid, a 2 digit counter) it stays under 200
  local fixed = #w1 - #b64
  local mac = fixed + 4 * math.ceil((48 + 1 + #"tty-graphics-protocol-jnv" + 5 + 1 + 2) / 3)
  chk("Z1i the whole upload write is under 200 bytes with the temp folder macOS gives (48 bytes)",
      #ups == 1 and mac < 200, fixed .. " bytes besides the path's base64, " .. mac .. " with a Mac's folder, " .. #w1 .. " here")
  chk("Z1d the terminal read 650 x 495 pixels (50 x 15 cells of 13 x 33) from the file, as B6 from the object",
      z1 and z1.w == 650 and z1.h == 495 and #z1.bytes == 650 * 495 * 4 and term.files_read == 1 and #term.file_refused == 0,
      z1 and (z1.w .. "x" .. z1.h .. " " .. #z1.bytes) or "none")
  chk("Z1e stats and the command say file", Image.stats().medium == "file")
  chk("Z1f the terminal removed the file it read: none is left in $TMPDIR", #files_here() == 0, vim.inspect(files_here()))
  local file_bytes = z1 and z1.bytes
  Image.release("z1")
  vim.env.TMPDIR = FILES
  os.remove(short)
  -- the same picture by shared memory: the same canvas, byte for byte
  fresh_state()
  chk("Z1g the same picture through shared memory is the same canvas", sized_up("z1s") and seen_of("z1s") and file_bytes ~= nil
      and seen_of("z1s").bytes == file_bytes)
  Image.release("z1s")

  -- Z2: neither read: direct, nothing left
  fresh_state(); Image.set_medium(nil); watch()
  term.shm, term.file = false, false
  reset()
  Image.request("z2", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("Z2 a terminal that reads neither: direct", wait(function() return Image.medium() == "direct" end, 4000), tostring(Image.medium()))
  chk("Z2a the upload is zlib in chunks (o=z) with no t=s and no t=t", up("z2") and term.direct >= 1 and #writes_with("o=z") >= 1
      and (function() for _, w in ipairs(writes_with("a=t,")) do if w:find("t=s", 1, true) or w:find("t=t", 1, true) then return false end end return true end)())
  chk("Z2b neither question's object is left (the editor removed what the terminal refused) and no file", #qn == 1 and #fn == 1
      and Job.shm_stat({ qn[1], fn[1] }) == 0 and not exists(fn[1]) and #files_here() == 0 and Image._file_ok == false,
      vim.inspect({ qn, fn, files_here() }))
  Image.release("z2")

  -- Z2b: nothing answers and nothing is removed: text mode at 1500 ms, both unlinked
  fresh_state(); Image.set_medium(nil); watch()
  term.reads, term.answer_q = false, false
  fake_clock(); reset()
  Image.request("z2b", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return #qn >= 1 and #fn >= 1 end, 3000)
  local both_there = #qn == 1 and #fn == 1 and Job.shm_stat({ qn[1], fn[1] }) == 2 and exists(fn[1])
  clock = clock + 1000
  vim.wait(60)
  chk("Z2c at 1000 ms with both objects there, both are still asked", both_there and Image.medium() == nil, tostring(Image.medium()))
  clock = clock + 600
  -- (proposal: "No answer within the timeout means no graphics: text mode"; QD4)
  chk("Z2d at 1500 ms with no answer to any question: no graphics, text mode, and both objects are unlinked", wait(function() return fx.graphics() == false end, 4000)
      and Image.medium() == nil and Job.shm_stat({ qn[1], fn[1] }) == 0 and not exists(fn[1]) and Image._file_ok == false,
      tostring(fx.graphics()) .. " " .. tostring(Image.medium()))
  Image.release("z2b")
  real_clock()
  term.reads, term.answer_q = true, true

  -- Z3: both read: shared memory wins, the file's answer is kept, and PREPARE carries bit 3
  fresh_state(); Image.set_medium(nil); watch()
  reset()
  Image.request("z3", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("Z3 both confirmed: shared memory, the first step", wait(function() return Image.medium() == "shm" end, 4000), tostring(Image.medium()))
  chk("Z3a the file's answer is kept as _file_ok", wait(function() return Image._file_ok == true end, 4000), tostring(Image._file_ok))
  chk("Z3b the image goes by shared memory (t=s, never t=t)", up("z3") and #writes_with("t=s") >= 2 and #writes_with("a=t,") == 1
      and not writes_with("a=t,")[1]:find("t=t", 1, true))
  chk("Z3c its PREPARE asks medium shm with flag bit 3 (the terminal reads files too)", preps[1] and preps[1].medium == "shm" and bit3(preps[1].flags),
      vim.inspect(preps[1]))
  chk("Z3d no object of either question is left, whoever read it", Job.shm_stat({ qn[1], fn[1] }) == 0 and #files_here() == 0)
  -- a terminal that attaches next reads shared memory and no file: asked again, the bit is gone
  Image.release("z3")
  term.file = false
  reset()
  vim.api.nvim_exec_autocmds("UIEnter", {})
  Image.request("z3e", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("Z3e after UIEnter the terminal reads shared memory only: shm, and no bit 3", wait(function() return Image.medium() == "shm" and Image._file_ok == false end, 4000)
      and up("z3e") and preps[#preps] and not bit3(preps[#preps].flags), tostring(Image.medium()) .. " " .. tostring(Image._file_ok) .. " " .. vim.inspect(preps[#preps]))
  Image.release("z3e")
  -- a terminal that answers OK and leaves both objects where they are: the editor removes both
  fresh_state(); Image.set_medium(nil); watch()
  term.keep_q = true
  Image.request("z3f", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  local k3 = wait(function() return Image.medium() == "shm" and Image._file_ok == true end, 4000)
  chk("Z3f a question answered OK by a terminal that left its objects (3 bytes of shared memory, a 3-byte file): the editor removes both",
      k3 and #qn == 1 and #fn == 1 and Job.shm_stat({ qn[1], fn[1] }) == 0 and not exists(fn[1]), vim.inspect({ qn, fn }))
  term.keep_q = nil
  up("z3f"); Image.release("z3f")

  -- Z4: Neovim 0.11 delivers no answer: the object that is gone confirms its step
  fresh_state(); Image.set_medium(nil); watch()
  Image._apc_answers = false
  term.reads, term.answer_q = false, false
  fake_clock(); reset()
  Image.request("z4", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return #qn >= 1 and #fn >= 1 end, 3000)
  clock = clock + 200
  rm(fn[1])                                        -- the terminal read the file at 200 ms; shared memory it did not read
  chk("Z4 the file removed with the shared-memory object still there: file at that tick", wait(function() return Image.medium() == "file" end, 3000)
      and Image._file_ok == true, tostring(Image.medium()))
  chk("Z4a the shared-memory object, still there, is then unlinked", Job.shm_stat({ qn[1] }) == 0, tostring(Job.shm_stat({ qn[1] })))
  up("z4"); Image.release("z4")
  -- the shared-memory object removed and the file not: shared memory at that tick, the file step ends at 1500 ms
  fresh_state(); Image.set_medium(nil); watch()
  Image._apc_answers = false
  term.reads, term.answer_q = false, false
  fake_clock(); reset()
  Image.request("z4b", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return #qn >= 1 and #fn >= 1 end, 3000)
  clock = clock + 200
  if qn[1] then Job.unlink({ qn[1] }) end          -- (the terminal read it)
  chk("Z4b the shared-memory object gone with the file still there: shared memory at that tick", wait(function() return Image.medium() == "shm" end, 3000),
      tostring(Image.medium()))
  clock = clock + 1400
  vim.wait(60)
  chk("Z4c the file never read is refused at 1500 ms and unlinked: no bit 3", wait(function() return not exists(fn[1]) end, 3000) and Image._file_ok == false)
  up("z4b"); Image.release("z4b")
  -- nothing removed: direct at 1500 ms, both unlinked
  fresh_state(); Image.set_medium(nil); watch()
  Image._apc_answers = false
  term.reads, term.answer_q = false, false
  fake_clock(); reset()
  Image.request("z4c", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return #qn >= 1 and #fn >= 1 end, 3000)
  clock = clock + 1000
  vim.wait(60)
  local still = Image.medium() == nil
  clock = clock + 600
  chk("Z4d nothing removed: still asked at 1000 ms, direct at 1500 ms, both objects unlinked", still and wait(function() return Image.medium() == "direct" end, 3000)
      and Job.shm_stat({ qn[1], fn[1] }) == 0 and not exists(fn[1]))
  up("z4c"); Image.release("z4c")
  Image._apc_answers = vim.api.nvim_ui_send ~= nil
  real_clock()
  term.reads, term.answer_q = true, true

  -- Z5: the library cannot make a shared-memory object (Linux without /dev/shm): only the file is asked
  fresh_state(); Image.set_medium(nil); watch()
  local watched = Job.query
  Job.query = function(qid, wrap, medium)
    if medium == nil or medium == "shm" then return nil, "QUERY: cannot make a shared-memory object" end
    return watched(qid, wrap, medium)
  end
  reset()
  Image.request("z5", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("Z5 with no shared-memory object to ask about the file and direct are asked (t=t, t=d, one write) and the OK of the file makes the medium file",
      wait(function() return Image.medium() == "file" end, 4000) and #term.queries == 2 and term.qmedia[1] == "t" and term.qmedia[2] == "d" and count_out("a=q") == 1,
      vim.inspect(term.qmedia) .. " " .. tostring(Image.medium()))
  chk("Z5a and the picture goes by that file", up("z5") and #writes_with("t=t") >= 2)
  Image.release("z5")
  -- neither can be made: direct at once, nothing written
  fresh_state(); Image.set_medium(nil); watch()
  -- (neither an object nor a file can be made: the direct question needs none)
  Job.query = function(qid, wrap, medium, quiet)
    if medium == "direct" then return real_q(qid, wrap, medium, quiet) end
    return nil, "QUERY: nothing can be made"
  end
  reset()
  Image.request("z5b", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("Z5b when neither object can be made only the direct question is asked (no object is needed for it) and its OK makes the medium direct",
      wait(function() return Image.medium() == "direct" end, 4000) and count_out("a=q") == 1 and #term.queries == 1 and term.qmedia[1] == "d"
        and Image._file_ok == false, tostring(Image.medium()) .. " " .. vim.inspect(term.qmedia))
  chk("Z5c and the image goes up direct", up("z5b") and term.direct >= 1)
  Image.release("z5b")
  -- a temp folder the library cannot use (a path over 200 bytes): only shared memory is asked
  fresh_state(); Image.set_medium(nil); watch()
  vim.env.TMPDIR = FILES .. "/" .. string.rep("x", 220)
  reset()
  Image.request("z5d", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("Z5d a folder of over 200 bytes gives no file step: two questions, shared memory and direct, and the OK of shared memory makes the medium shm",
      wait(function() return Image.medium() == "shm" end, 4000) and #term.queries == 2 and term.qmedia[1] == "s" and term.qmedia[2] == "d" and Image._file_ok == false,
      vim.inspect(term.qmedia) .. " " .. tostring(Image._file_ok))
  vim.env.TMPDIR = FILES
  up("z5d"); Image.release("z5d")

  -- Z6: set_medium takes the four values; a cancelled question leaves nothing; text mode has no object
  fresh_state(); watch()
  to_file()
  chk("Z6 set_medium('file') is taken: the medium and the stats say file, and the file is known to be read",
      Image.medium() == "file" and Image.stats().medium == "file" and Image._file_ok == true)
  chk("Z6a an upload then asks medium file (no bit 3) and goes by t=t", sized_up("z6") and preps[1] and preps[1].medium == "file" and not bit3(preps[1].flags)
      and #writes_with("t=t") >= 1, vim.inspect(preps[1]))
  chk("Z6b an unknown word is an error and changes nothing", select(1, pcall(Image.set_medium, "bogus")) == false and Image.medium() == "file")
  Image.set_medium("shm")
  chk("Z6c shm, direct and nil are taken, and _file_ok is true only for file", Image.medium() == "shm" and Image._file_ok == false)
  Image.set_medium("direct")
  chk("Z6d", Image.medium() == "direct" and Image._file_ok == false)
  Image.set_medium(nil)
  chk("Z6e", Image.medium() == nil and Image._file_ok == false)
  Image.release("z6")
  -- text mode asks no medium of the terminal and makes no object
  fresh_state(); watch(); to_file()
  local nf = #files_here()
  Image.request("z6t", fresh(160, 120), opts_for({ mime = "image/png", renderer = "text" }))
  Image.sync_view()
  chk("Z6f a picture in text mode makes no file and no object, in the file medium", up("z6t") and #files_here() == nf
      and next(term.images) == nil, vim.inspect(files_here()))
  Image.release("z6t")
  for _, how in ipairs({ "set_medium", "UIEnter" }) do
    fresh_state(); Image.set_medium(nil); watch()
    term.reads, term.answer_q = false, false
    Image.request("z6q", PLOT, opts_for({ mime = "image/png" }))
    Image.sync_view()
    wait(function() return #qn >= 1 and #fn >= 1 end, 3000)
    local there = Job.shm_stat({ qn[1], fn[1] }) == 2
    if how == "set_medium" then Image.set_medium(nil) else vim.api.nvim_exec_autocmds("UIEnter", {}) end
    chk(("Z6g a question cancelled by %s leaves neither its shared-memory object nor its file"):format(how),
        there and Job.shm_stat({ qn[1], fn[1] }) == 0 and not exists(fn[1]), tostring(qn[1]) .. " " .. tostring(fn[1]))
    Image.release("z6q")
    Image.set_medium("shm")                         -- (cancels the new question UIEnter asked)
    for _, n in ipairs(qn) do pcall(Job.unlink, { n }) end
    for _, n in ipairs(fn) do pcall(Job.unlink, { n }) end
  end
  chk("Z6h and no file of the library is left", #files_here() == 0, vim.inspect(files_here()))
  term.reads, term.answer_q = true, true

  -- Z7: lifetimes of the files: held, released while PREPARE runs, VimLeavePre, a second editor quitting
  fresh_state(); watch(); to_file()
  term.reads = false                               -- the terminal never reads: the files stay
  local z7 = sized_up("z7a", fresh())
  local n7 = vim.deepcopy(Image._placements.z7a and Image._placements.z7a.names or {})
  chk("Z7 the file the terminal did not read is named here and exists", z7 and #n7 == 1 and Job.shm_stat(n7) == 1 and exists(n7[1]), vim.inspect(n7))
  vim.api.nvim_exec_autocmds("VimLeavePre", { group = "jupynvim_image_ui" })
  chk("Z7a VimLeavePre unlinks it", Job.shm_stat(n7) == 0 and not exists(n7[1]) and R.names_n == 0 and #files_here() == 0)
  Image._leaving = false
  Image.release("z7a")
  -- the question still in flight when the editor quits (a clock that stands still: the question does not end by itself)
  fresh_state(); Image.set_medium(nil); watch()
  term.reads, term.answer_q = false, false
  fake_clock(); reset()
  Image.request("z7q", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return #qn >= 1 and #fn >= 1 end, 3000)
  local asked7 = Job.shm_stat({ qn[1], fn[1] }) == 2
  vim.api.nvim_exec_autocmds("VimLeavePre", { group = "jupynvim_image_ui" })
  chk("Z7b VimLeavePre with both questions in flight removes both objects", asked7 and Job.shm_stat({ qn[1], fn[1] }) == 0 and not exists(fn[1]) and #files_here() == 0,
      vim.inspect({ qn, fn, files_here() }))
  Image._leaving = false
  Image.set_medium("shm")
  Image.release("z7q")
  real_clock()
  -- released while its PREPARE runs, or after the job is done and before its answer is handed over
  fresh_state(); watch(); to_file()
  term.reads = false
  local before7 = {}
  for n in pairs(R.names) do before7[n] = true end
  Image.request("z7c", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  Image.release("z7c")
  vim.wait(800)
  local held7 = {}
  for n in pairs(R.names) do if not before7[n] then held7[#held7 + 1] = n end end
  chk("Z7c an image released while it is prepared leaves no file and none is held for it", #held7 == 0 and #files_here() == 0,
      #held7 .. " held, files " .. vim.inspect(files_here()))
  local n0 = #files_here()
  Image.request("z7d", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  local made7 = false
  for _ = 1, 300 do                                -- (the main loop does not run here, so the answer is not handed over)
    if #files_here() > n0 then made7 = true; break end
    vim.uv.sleep(10)
  end
  vim.uv.sleep(100)
  local queued7 = Image.image_state("z7d") == "queued"
  Image.release("z7d")
  vim.wait(500)
  chk("Z7d released after the job was done and before the answer was handed over: no file is left", made7 and queued7 and #files_here() == n0,
      ("made %s, queued %s, %d files before, %d after"):format(tostring(made7), tostring(queued7), n0, #files_here()))
  term.reads = true
  -- a second Neovim that quits with PREPAREs in flight leaves no file
  local child_lua = tmp .. "/child_file.lua"
  local fh = io.open(child_lua, "w")
  fh:write([[
vim.opt.rtp:prepend(".")
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/lib/outputs/?.lua;" .. package.path
local N = require("jupynvim.native"); N.load()
local Image = require("jupynvim.notebook.image")
Image._cell_override = { w = 13, h = 33 }
Image.set_medium("file")
local src = io.open("tests/fixtures/images/plot.png", "rb"):read("*a")
for i = 1, 40 do Image.request("c" .. i, src .. string.rep("\0", i), { mime = "image/png", max_cols = 80 }) end
Image.sync_view()
io.write("PID=" .. vim.fn.getpid() .. "\n")
vim.cmd("qa!")
]])
  fh:close()
  local r7 = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-c", "luafile " .. child_lua },
    { cwd = vim.fn.getcwd(), text = true, timeout = 60000 }):wait()
  local said7 = (r7.stdout or "") .. (r7.stderr or "")
  local pid7 = tonumber(said7:match("PID=(%d+)"))
  local left7 = pid7 and vim.fn.glob(("%s/tty-graphics-protocol-jnv%x_*"):format(FILES, pid7), false, true) or { "no pid" }
  chk("Z7e a second Neovim that quits with PREPAREs in flight leaves no tty-graphics-protocol-jnv file in $TMPDIR", pid7 ~= nil and #left7 == 0,
      ("pid %s, left %s, rc %s %s"):format(tostring(pid7), vim.inspect(left7), tostring(r7.code), (r7.stderr or ""):sub(1, 200)))
  for _, f in ipairs(files_here()) do os.remove(f) end

  -- Z8: shared memory confirmed but this canvas does not fit: the answer names no object, and is paced as direct
  fresh_state(); Image.set_medium("shm"); watch()
  term.dsr = false
  Image._frame_window = 1
  Image._mark_seen = true
  fx.one_window(true)
  local rp8 = Job.prepare
  Job.prepare = function(src, r, cb, o) r.medium = "direct"; return rp8(src, r, cb, o) end   -- (what the library answers for a canvas that does not fit)
  reset()
  Image.request("z8a", fresh(160, 120), opts_for({ mime = "image/png" }))
  Image.request("z8b", fresh(160, 120), opts_for({ mime = "image/png" }))
  Image.sync_view()
  wait(function() return count_out("o=z") >= 1 end, 5000)
  vim.wait(150)
  local w8 = count_out("a=t,")
  local up8 = (Image.image_state("z8a") == "up" and 1 or 0) + (Image.image_state("z8b") == "up" and 1 or 0)
  chk("Z8 an answer that names no object, asked in shared memory, waits for room in the terminal's window: one is written, the other waits",
      w8 == 1 and up8 == 1, ("writes %d, up %d"):format(w8, up8))
  chk("Z8a once the terminal answers, the other goes", fx.answer_until(function() return Image.image_state("z8a") == "up" and Image.image_state("z8b") == "up" end, 5000))
  answer("\27[0n")
  term.dsr = true
  Image._frame_window = 64 * 1024
  Job.prepare = rp8
  fx.one_window(false)
  Image.release("z8a"); Image.release("z8b")

  -- Z9: writes held when the answer is taken in: the upload goes back to sized and its file is unlinked
  fresh_state(); watch(); to_file()
  term.reads = false
  local nz9 = #files_here()
  Image.request("z9", fresh(), opts_for({ mime = "image/png" }))
  Image.sync_view()
  local made9 = false
  for _ = 1, 300 do
    if #files_here() > nz9 then made9 = true; break end
    vim.uv.sleep(10)
  end
  vim.uv.sleep(100)
  Image._suspended = true                          -- no terminal shows the editor when the answer is taken in
  vim.wait(300)
  chk("Z9 a file-medium upload held when its answer is taken in goes back to sized and its file is unlinked",
      made9 and Image.image_state("z9") == "sized" and #files_here() == nz9 and R.names_n == 0,
      ("made %s, state %s, files %d of %d, names %d"):format(tostring(made9), tostring(Image.image_state("z9")), #files_here(), nz9, R.names_n))
  Image._suspended = false
  term.reads = true
  Image.sync_view()
  chk("Z9a once a terminal shows the editor it is uploaded again, by a file", up("z9") and term.files_read == 1 and #files_here() == 0)
  Image.release("z9")

  -- Z10: under tmux both questions and every escape of an upload are wrapped, each APC alone
  fresh_state(); Image.set_medium(nil); watch()
  Image._in_tmux = true
  term.shm = false
  reset()
  Image.request("z10", PLOT, opts_for({ mime = "image/png" }))
  Image.sync_view()
  local qw = writes_with("a=q")[1] or ""
  chk("Z10 the three questions are one write of three DCS tmux, each holding one APC (every ESC doubled)",
      count_of(qw, "\27Ptmux;") == 3 and count_of(qw, "\27\27_Ga=q") == 3 and count_of(qw, "\27\27\\\27\\") == 3,
      vim.inspect(qw:sub(1, 120)))
  chk("Z10a the terminal behind tmux read the file and the direct pixel and the medium is file", wait(function() return Image.medium() == "file" end, 4000) and #term.queries == 3)
  up("z10")
  local uw = writes_with("a=t,")[1] or ""
  chk("Z10b the transmit and the placement of the upload are wrapped each on its own", count_of(uw, "\27Ptmux;") == 2 and count_of(uw, "\27\27_Ga=t") == 1
      and count_of(uw, "\27\27_Ga=p") == 1 and uw:find("t=t", 1, true) ~= nil and next(term.images) ~= nil, vim.inspect(uw:sub(1, 120)))
  Image._in_tmux = false
  Image.release("z10")

  -- Z11: what the user sees: the stats line, the command, checkhealth
  fresh_state(); to_file()
  local said11 = {}
  local real_notify = vim.notify
  vim.notify = function(m) said11[#said11 + 1] = tostring(m) end
  vim.cmd("JupynvimRenderStats")
  vim.notify = real_notify
  local text11 = table.concat(said11, "\n")
  chk("Z11 :JupynvimRenderStats says medium: file", text11:find("medium: file", 1, true) ~= nil, text11)
  local lines11 = {}
  local h11 = { start = function(t) lines11[#lines11 + 1] = "start " .. t end, ok = function(m) lines11[#lines11 + 1] = "ok " .. m end,
                info = function(m) lines11[#lines11 + 1] = "info " .. m end, warn = function(m) lines11[#lines11 + 1] = "warn " .. m end,
                error = function(m) lines11[#lines11 + 1] = "error " .. m end }
  require("jupynvim.health")._images(h11)
  local all11 = table.concat(lines11, "\n")
  chk("Z11a :checkhealth says medium: file", all11:find("medium: file", 1, true) ~= nil, all11)

  Job.query, Job.prepare = real_q, real_prep
  fresh_state()
  vim.env.TMPDIR = FILES
  chk("Z12 the section leaves no file in $TMPDIR", #files_here() == 0, vim.inspect(files_here()))
end


-- ══ QD. the three questions, the terminal's identity, and text mode when nothing confirms (families.md F2) ══
-- Graphics are drawn only for a terminal that names itself Ghostty or kitty and confirms a medium. The question
-- is three a=q in one write (shared memory, a file, direct), the terminal's name comes from the environment or
-- from its XTVERSION answer, and no answer within 1500 ms, three refusals, or another terminal's name mean
-- text mode (the proposal: "No answer within the timeout means no graphics: text mode"). Group Q of the
-- plan; the name QD is because Q above is the cell's pixels.
do
  local clock = 800000
  local real_now = Image._now_ms
  local function fake_clock() clock = clock + 100000; Image._now_ms = function() return clock end; Image._stat_ms = 10 end
  local function real_clock() Image._now_ms = real_now; Image._stat_ms = 50 end
  -- (the API of the identity and the decision; the tree before it has none, and each check says so instead of the run stopping)
  local function G() if not Image.graphics then return "no Image.graphics" end return Image.graphics() end
  local function IDENT() if not Image.identity then return "no Image.identity" end return Image.identity() end
  local function WHY() if not Image.why then return "no Image.why" end return Image.why() end
  local function SETNAMES(l) if Image._set_client_names then return Image._set_client_names(l) end end
  local events = {}
  vim.api.nvim_create_autocmd("User", { pattern = "JupynvimGraphics", callback = function(ev) events[#events + 1] = vim.deepcopy(ev.data) end })
  local function ask(key)
    Image.request(key, fresh(), opts_for({ mime = "image/png" }))
    Image.sync_view()
  end
  local function writes_with(pat)
    local l = {}
    for _, w in ipairs(ui_out) do if w:find(pat, 1, true) then l[#l + 1] = w end end
    return l
  end
  local function nothing_graphic()
    for _, w in ipairs(ui_out) do if w:find("\27_G", 1, true) or w:find("\27[>q", 1, true) then return false end end
    return true
  end
  local KITTY = fx.plain({ TERM = "xterm-kitty" })
  local function state() return tostring(G()) .. " " .. tostring(Image.medium()) end
  local function ev_text() return vim.inspect(events):gsub("%s+", " ") end
  local real_refresh = Image._refresh_all
  local refreshes = 0
  Image._refresh_all = function(...) refreshes = refreshes + 1; return real_refresh(...) end

  -- QD1: the terminal answers everything: three questions, one write, in order; shared memory wins
  fresh_state(); Image.set_medium(nil)
  local back = fx.env(KITTY)
  fake_clock(); events = {}; refreshes = 0; reset()
  ask("qd1")
  -- (the stand-in answers at once: the medium is known in the tick of the answer, with no timer to wait for)
  chk("QD1 shared memory confirmed by a Ghostty-named terminal is the medium in the tick its answer comes", Image.medium() == "shm" and G() == true, state())
  chk("QD1a three questions in one write: a=q of shared memory, of a file and of a pixel sent direct, in that order",
      #term.queries == 3 and count_out("a=q") == 1 and term.qmedia[1] == "s" and term.qmedia[2] == "t" and term.qmedia[3] == "d", vim.inspect(term.qmedia))
  chk("QD1b their ids are the base and 0x100 and 0x200 above it", #term.queries == 3 and term.queries[2] - term.queries[1] == 0x100 and term.queries[3] - term.queries[2] == 0x100,
      vim.inspect(term.queries))
  local qi
  for i, w in ipairs(ui_out) do if w:find("a=q", 1, true) then qi = i; break end end
  chk("QD1c the XTVERSION request is written just before them", qi and qi > 1 and ui_out[qi - 1] == "\27[>q", tostring(qi))
  chk("QD1d the direct question is the escape the library makes: t=d and a pixel of three zero bytes, no object",
      (function()
        local w = ui_out[qi] or ""
        return w:find("a=q,i=%d+,s=1,v=1,f=24,t=d;AAAA\27\\") ~= nil and not w:find("t=d,q=2", 1, true)
      end)(), (ui_out[qi] or ""):gsub("\27", "<ESC>"))
  chk("QD1e one User JupynvimGraphics, with graphics true and the medium shm", #events == 1 and events[1].graphics == true and events[1].medium == "shm", ev_text())
  chk("QD1f WHY() says why in one line, and identity names the terminal", type(WHY()) == "string" and #WHY() > 0 and not WHY():find("\n", 1, true)
      and select(1, IDENT()) == "kitty", tostring(WHY()) .. " / " .. tostring(select(1, IDENT())))
  chk("QD1g the picture goes up by shared memory", up("qd1") and count_out("t=s") >= 2)
  chk("QD1h a terminal that is Ghostty and answers draws no refresh of every notebook (the renderer did not change)", refreshes == 0, tostring(refreshes))
  Image.release("qd1")

  -- QD2: shared memory and the file refused, the direct question answered OK: direct
  fresh_state(); Image.set_medium(nil)
  term.shm, term.file = false, false
  events = {}; reset()
  ask("qd2")
  chk("QD2 direct answered OK after shared memory and the file were refused: the medium is direct", wait(function() return Image.medium() == "direct" end, 4000)
      and G() == true and #term.queries == 3 and term.qdirect == 1, state() .. " " .. vim.inspect(term.qmedia))
  chk("QD2a and the picture goes up in zlib chunks", up("qd2") and term.direct >= 1)
  chk("QD2b the event says direct", #events == 1 and events[1].graphics == true and events[1].medium == "direct", ev_text())
  Image.release("qd2")

  -- QD3: all three refused: text mode, nothing of the picture is sent
  fresh_state(); Image.set_medium(nil)
  term.shm, term.file, term.refuse_d = false, false, true
  events = {}; refreshes = 0; reset()
  ask("qd3")
  chk("QD3 all three questions refused: no graphics, no medium", wait(function() return G() == false end, 4000) and Image.medium() == nil, state())
  chk("QD3a and the renderer is text, and a picture asked for again comes up as half blocks with no transmit",
      Image.renderer() == "text" and (function() ask("qd3b"); return up("qd3b") end)() and count_out("a=t") == 0 and term.direct == 0)
  chk("QD3b the event says no graphics, once, and the notebooks are drawn again as text", #events == 1 and events[1].graphics == false and refreshes >= 1, ev_text() .. " " .. refreshes)
  chk("QD3c the reason names the refusal", WHY():find("refused", 1, true) ~= nil, WHY())
  chk("QD3d nothing is asked again by the next request", (function() local n = #term.queries; ask("qd3c"); return #term.queries == n end)())
  Image.release("qd3"); Image.release("qd3b"); Image.release("qd3c")

  -- QD4: no answer at all: still asked at 1000 ms (boxes, nothing drawn), text at 1500 ms
  fresh_state(); Image.set_medium(nil)
  term.reads, term.answer_q = false, false
  events = {}; refreshes = 0; reset()
  local t0 = clock
  ask("qd4")
  wait(function() return #term.queries >= 3 end, 3000)
  clock = t0 + 1000
  vim.wait(60)
  chk("QD4 at 1000 ms nothing is decided: G() is nil and the boxes are reserved (supported)", G() == nil and Image.supported() == true
      and Image.medium() == nil and #events == 0, state())
  clock = t0 + 1450
  vim.wait(60)
  chk("QD4a at 1450 ms still nothing", G() == nil)
  clock = t0 + 1500
  chk("QD4b at 1500 ms with no answer to any question: no graphics, text mode (no medium)", wait(function() return G() == false end, 4000)
      and Image.medium() == nil and Image.supported() == false and Image.renderer() == "text", state())
  chk("QD4c the event says so once, and the notebooks are drawn again as text", #events == 1 and events[1].graphics == false and refreshes >= 1, ev_text() .. " " .. refreshes)
  chk("QD4d the reason names the missing answer", WHY():find("no answer", 1, true) ~= nil, WHY())
  chk("QD4e nothing but the question was written: no transmit, no placement, no delete", count_out("a=t") == 0 and count_out("a=p") == 0 and count_out("a=d") == 0)
  do
    local n = #term.queries
    ask("qd4b")
    vim.wait(60)
    chk("QD4f the next request does not ask again (asked once until a terminal attaches)", #term.queries == n and count_out("a=q") == 1, tostring(#term.queries))
  end
  -- QD4g: the question's objects went at 1500 ms
  chk("QD4g the shared-memory object and the file of the question are gone", #fx.here() == 0)

  -- QD6: the terminal answers after the limit: text, then graphics when the OK comes
  term.reads, term.auto = true, false           -- (it reads now; its answers are sent by hand below)
  events = {}; refreshes = 0
  local late_q = term.queries[1] or 0
  clock = t0 + 2000
  answer(("\27_Gi=%d;OK\27\\"):format(late_q))
  chk("QD6 an OK at 2000 ms after text mode decides again: graphics, medium shared memory", G() == true and Image.medium() == "shm", state())
  chk("QD6a the event says graphics true, medium shm, and the notebooks are drawn again", #events == 1 and events[1].graphics == true and events[1].medium == "shm"
      and refreshes >= 1, ev_text() .. " " .. refreshes)
  chk("QD6b and the picture goes up by shared memory", Image.renderer() == "placeholder" and (function() ask("qd6"); return up("qd6") end)() and count_out("t=s") >= 2)
  do
    -- a later answer changes nothing once graphics are decided
    answer(("\27_Gi=%d;OK\27\\"):format(term.queries[3] or 0))
    chk("QD6c an answer after graphics were decided leaves the medium as it is", Image.medium() == "shm" and #events == 1, state())
  end
  Image.release("qd4"); Image.release("qd4b"); Image.release("qd6")
  term.auto = true
  real_clock()

  -- QD6d: a confirmed step with the identity still unknown at 1500 ms is text; the XTVERSION answer that names
  -- Ghostty after it decides graphics
  fresh_state(); Image.set_medium(nil)
  back()
  back = fx.env(fx.plain())
  term.xtv = false
  fake_clock(); events = {}; reset()
  local t1 = clock
  ask("qd6d")
  chk("QD6d a step confirmed by a terminal that has not named itself waits for its name", wait(function() return term.qdirect == 1 end, 3000)
      and G() == nil and Image.medium() == nil, state())
  clock = t1 + 1600
  chk("QD6e at 1500 ms still unnamed: text mode", wait(function() return G() == false end, 4000) and Image.medium() == nil, state())
  chk("QD6f the reason names the missing name", WHY():find("name", 1, true) ~= nil, WHY())
  answer("\27P>|ghostty 1.3.1\27\\")
  chk("QD6g its XTVERSION answer, late, names Ghostty: graphics, shared memory (the first step confirmed)", G() == true and Image.medium() == "shm",
      state() .. " " .. ev_text())
  chk("QD6h two events: false, then true", #events == 2 and events[1].graphics == false and events[2].graphics == true and events[2].medium == "shm", ev_text())
  Image.release("qd6d")
  term.xtv = nil
  Image._mark_off, Image._mark_seen = false, true      -- (an answer to our question with no XTVERSION answer before it turned the markers off)
  real_clock()

  -- QD5: another terminal's name by XTVERSION, with every a=q answered OK (WezTerm and Konsole answer OK and draw
  -- no placeholders): text
  fresh_state(); Image.set_medium(nil)
  term.xtname, term.xt_defer = "WezTerm 20240203-110809-5046fc22", true
  events = {}; reset()
  ask("qd5")
  chk("QD5 named WezTerm by XTVERSION, a=q answered OK: no graphics, text mode, no medium", wait(function() return G() == false end, 4000)
      and Image.medium() == nil, state())
  chk("QD5a the three questions were written (the environment names nothing), and the answer's name decided", #term.queries == 3 and select(1, IDENT()) == "other"
      and WHY():find("WezTerm", 1, true) ~= nil, tostring(#term.queries) .. " " .. WHY())
  chk("QD5b the event says no graphics once", #events == 1 and events[1].graphics == false, ev_text())
  chk("QD5c nothing but the question was written", count_out("a=t") == 0)
  Image.release("qd5")
  term.xtname, term.xt_defer = nil, nil
  -- a plain xterm that names itself: text at its answer, long before 1500 ms
  fresh_state(); Image.set_medium(nil)
  term.xtname, term.xt_defer, term.reads, term.answer_q = "XTerm(390)", true, false, false
  fake_clock(); events = {}; reset()
  local t2 = clock
  ask("qd5d")
  chk("QD5d XTVERSION XTerm(390) and no answer to a=q: text at the XTVERSION answer, with no wait for the limit",
      wait(function() return G() == false end, 3000) and clock == t2, state())
  Image.release("qd5d")
  term.xtname, term.xt_defer, term.reads, term.answer_q = nil, nil, true, true
  real_clock()

  -- QD7: the environment names another terminal: text at once, nothing is written (M7, M17)
  local others = {
    { "iTerm2 by TERM_PROGRAM", { TERM_PROGRAM = "iTerm.app" } },
    { "Apple Terminal by TERM_PROGRAM", { TERM_PROGRAM = "Apple_Terminal" } },
    { "VS Code by TERM_PROGRAM", { TERM_PROGRAM = "vscode" } },
    { "WezTerm by WEZTERM_PANE", { WEZTERM_PANE = "1" } },
    { "GNU screen by STY", { STY = "123.pts-0.host", TERM = "screen" } },
    { "GNU screen by TERM", { TERM = "screen-256color" } },
    { "a Linux console", { TERM = "linux" } },
  }
  for _, row in ipairs(others) do
    fresh_state(); Image.set_medium(nil)
    back()
    back = fx.env(fx.plain(row[2]))
    events = {}; refreshes = 0; reset()
    ask("qd7")
    vim.wait(80)
    chk("QD7 " .. row[1] .. ": text at once, nothing written, no wait", G() == false and Image.medium() == nil and Image.supported() == false
        and Image.renderer() == "text" and #ui_out == 0 and nothing_graphic(), state() .. " " .. #ui_out)
    chk("QD7a " .. row[1] .. ": the picture is half blocks", up("qd7") and count_out("a=t") == 0)
    Image.release("qd7")
  end
  -- a terminal that attaches (UIEnter) while the environment names another terminal: nothing is asked, the value is set
  fresh_state(); Image.set_medium(nil)
  back()
  back = fx.env(fx.plain({ TERM_PROGRAM = "iTerm.app" }))
  events = {}; reset()
  vim.api.nvim_exec_autocmds("UIEnter", {})
  vim.wait(60)
  chk("QD7b a UIEnter on a terminal the environment names as another: nothing written, one event with graphics false",
      nothing_graphic() and #term.queries == 0 and G() == false and #events == 1 and events[1].graphics == false and WHY():find("iTerm", 1, true) ~= nil,
      #ui_out .. " " .. ev_text() .. " " .. WHY())

  -- QD8: image_renderer = "text": no question, with a request or a terminal attaching
  fresh_state(); Image.set_medium(nil)
  back()
  back = fx.env(KITTY)
  J.config.image_renderer = "text"
  events = {}; reset()
  vim.api.nvim_exec_autocmds("UIEnter", {})
  ask("qd8")
  vim.wait(80)
  chk("QD8 with image_renderer = text nothing is asked: no XTVERSION request, no a=q", nothing_graphic() and #term.queries == 0, #ui_out .. " " .. #term.queries)
  chk("QD8a G() says false (text mode) and the picture is half blocks", G() == false and up("qd8"), tostring(G()))
  Image.release("qd8")
  J.config.image_renderer = "placeholder"

  -- QD9: no terminal UI (headless, nothing could read an object): no question, the environment decides
  fresh_state(); Image.set_medium(nil)
  back()
  back = fx.env(KITTY)
  tty_ui = false
  Image._ui_changed("leave")                    -- (the module forgets the UI it had)
  events = {}; reset()
  ask("qd9")
  vim.wait(80)
  chk("QD9 with no terminal UI nothing is asked", #ui_out == 0 and #term.queries == 0 and Image.medium() == nil, #ui_out .. " " .. #term.queries)
  chk("QD9a and G() is what the environment says (kitty: true)", G() == true, tostring(G()))
  back()
  back = fx.env(fx.plain())
  chk("QD9b with a plain environment it says false (nothing can be asked, so nothing is drawn)", G() == false and Image.supported() == false, tostring(G()))
  tty_ui = true
  Image._ui_changed("enter")
  Image.release("qd9")

  -- QD10: a terminal that attaches asks again: the decided value, XTVERSION and the medium are cleared first
  fresh_state(); Image.set_medium(nil)
  back()
  back = fx.env(KITTY)
  term.reads, term.answer_q, term.xtv = false, false, false
  fake_clock(); events = {}; reset()
  local t3 = clock
  ask("qd10")
  wait(function() return #term.queries >= 3 end, 3000)
  clock = t3 + 1600
  wait(function() return G() == false end, 3000)
  Image._xtversion = "WezTerm 20240203"
  local n = #term.queries
  vim.api.nvim_exec_autocmds("UIEnter", {})
  chk("QD10 after UIEnter the old XTVERSION answer, the decided value and the medium are cleared", Image._xtversion == nil and G() == nil and Image.medium() == nil
      and Image.supported() == true, tostring(Image._xtversion) .. " " .. state())
  wait(function() return #term.queries >= n + 3 end, 3000)
  chk("QD10a and the three questions are asked again", #term.queries == n + 3 and term.qmedia[n + 1] == "s" and term.qmedia[n + 2] == "t" and term.qmedia[n + 3] == "d",
      #term.queries .. " " .. vim.inspect(term.qmedia))
  clock = t3 + 3300
  chk("QD10b and silence again is text after another 1500 ms", wait(function() return G() == false end, 3000))
  term.reads, term.answer_q, term.xtv = true, true, nil
  answer("\27P>|ghostty 1.3.1\27\\")             -- (the answer our marker waited for: the next question asks for a new one)
  Image._mark_off, Image._mark_seen = false, true
  Image.release("qd10")
  real_clock()

  -- QD11: inside tmux the terminal is named by the clients' terminal names, not by tmux's own XTVERSION answer
  fresh_state(); Image.set_medium(nil)
  Image._in_tmux = true
  back()
  back = fx.env(fx.plain())
  Image._xtversion = "tmux 3.5a"
  chk("QD11 inside tmux nothing names the terminal (tmux's own XTVERSION answer is not it): unknown", select(1, IDENT()) == "unknown", tostring(select(1, IDENT())))
  SETNAMES({ "ghostty 1.3.1" })
  chk("QD11a a client named ghostty: kitty", select(1, IDENT()) == "kitty", tostring(select(1, IDENT())))
  SETNAMES({ "iTerm2 3.5.0" })
  chk("QD11b a client named iTerm2: other", select(1, IDENT()) == "other", tostring(select(1, IDENT())))
  SETNAMES({ "ghostty 1.3.1", "WezTerm 20240203" })
  chk("QD11c two clients, one of them another terminal: other", select(1, IDENT()) == "other")
  SETNAMES({ "kitty(0.35.2)", "ghostty 1.3.1" })
  chk("QD11d every client Ghostty or kitty: kitty", select(1, IDENT()) == "kitty")
  SETNAMES({ "tmux 3.5a" })
  chk("QD11e a client that is tmux itself says nothing: the environment (unknown here)", select(1, IDENT()) == "unknown")
  SETNAMES({})
  chk("QD11f no client names a terminal: unknown", select(1, IDENT()) == "unknown")
  back()
  back = fx.env(KITTY)
  chk("QD11g no client names a terminal and the environment has a kitty variable: kitty", select(1, IDENT()) == "kitty")
  back()
  back = fx.env(fx.plain({ TERM_PROGRAM = "iTerm.app" }))
  chk("QD11h inside tmux the environment's other terminal is not trusted (a leak from where the server started): unknown", select(1, IDENT()) == "unknown")
  -- the questions are wrapped for tmux and decided from the clients' names
  SETNAMES({ "ghostty 1.3.1" })
  Image._xtversion = nil
  term.xtv = false
  events = {}; reset()
  ask("qd11")
  chk("QD11i inside tmux with a Ghostty client the questions go out wrapped (ESC P tmux ;) and shared memory is the medium",
      wait(function() return Image.medium() == "shm" end, 4000) and #writes_with("\27Ptmux;") >= 1 and #term.queries == 3 and #events == 1 and events[1].graphics == true,
      state() .. " " .. #writes_with("\27Ptmux;") .. " " .. ev_text())
  Image.release("qd11")
  term.xtv = nil
  answer("\27P>|ghostty 1.3.1\27\\")
  Image._mark_off, Image._mark_seen = false, true
  SETNAMES(nil)
  Image._in_tmux = false

  -- QD12: outside tmux the XTVERSION answer is the name once it came, the environment before
  Image._xtversion = "WezTerm 20240203-110809-5046fc22"
  back()
  back = fx.env(KITTY)
  chk("QD12 the XTVERSION answer comes before the environment: WezTerm in a window of kitty variables is other", select(1, IDENT()) == "other")
  Image._xtversion = "ghostty 1.3.1"
  back()
  back = fx.env(fx.plain({ TERM_PROGRAM = "iTerm.app" }))
  chk("QD12a and Ghostty by XTVERSION in a window the environment names iTerm2 is kitty", select(1, IDENT()) == "kitty")
  Image._xtversion = nil
  chk("QD12b without an answer the environment names iTerm2: other", select(1, IDENT()) == "other")
  -- a second XTVERSION answer, another layer's own (tmux answers it too, when the editor is not told it is in tmux),
  -- does not take the terminal's name away
  back()
  back = fx.env(KITTY)
  answer("\27P>|XTerm(390)\27\\")
  answer("\27P>|tmux 3.5a\27\\")
  chk("QD12c an XTVERSION answer of tmux after the terminal's own: the terminal's name stands (XTerm: other, in a window of kitty variables)",
      select(1, IDENT()) == "other" and Image._xtversion == "tmux 3.5a", tostring(select(1, IDENT())) .. " " .. tostring(Image._xtversion))
  Image._xtversion = nil

  -- QD13: Neovim 0.11 over ssh: no answer is delivered, the terminal names itself by XTVERSION as Ghostty: direct at 1500 ms
  fresh_state(); Image.set_medium(nil)
  back()
  back = fx.env(fx.plain())
  Image._apc_answers = false
  term.reads, term.answer_q = false, false
  fake_clock(); events = {}; reset()
  local t4 = clock
  ask("qd13")
  wait(function() return #term.queries >= 3 end, 3000)
  chk("QD13 on 0.11 the three questions are asked quietly (q=2) so no answer is typed into a buffer", term.qquiet[1] and term.qquiet[2] and term.qquiet[3] and #term.queries == 3, vim.inspect(term.qquiet))
  clock = t4 + 1000
  vim.wait(60)
  chk("QD13a on 0.11 at 1000 ms nothing is decided", G() == nil)
  clock = t4 + 1600
  chk("QD13b on 0.11 at the limit with neither read and a Ghostty XTVERSION answer: direct", wait(function() return Image.medium() == "direct" end, 4000)
      and G() == true, state())
  chk("QD13c and the picture goes up direct", up("qd13") and count_out("o=z") >= 1)
  Image.release("qd13")
  Image._apc_answers = vim.api.nvim_ui_send ~= nil
  term.reads, term.answer_q = true, true
  real_clock()

  -- QD14: what the user sees: :JupynvimRenderStats and :checkhealth say whether pictures are drawn, the medium, the
  -- terminal's name and why, for each state of the decision
  local function shown()
    local said, lines = {}, {}
    local real_notify = vim.notify
    vim.notify = function(m) said[#said + 1] = tostring(m) end
    vim.cmd("JupynvimRenderStats")
    vim.notify = real_notify
    local h = { start = function() end, ok = function(m) lines[#lines + 1] = m end, info = function(m) lines[#lines + 1] = m end,
                warn = function(m) lines[#lines + 1] = m end, error = function(m) lines[#lines + 1] = m end }
    require("jupynvim.health")._images(h)
    return table.concat(said, "\n"), table.concat(lines, "\n")
  end
  fresh_state(); Image.set_medium(nil)
  back()
  back = fx.env(KITTY)
  reset()
  ask("qd14")
  local stats_text, health_text = shown()
  chk("QD14 :JupynvimRenderStats says graphics yes, the medium, the terminal and the reason",
      stats_text:find("graphics: yes, terminal: kitty, why: the terminal confirmed shared memory", 1, true) ~= nil and stats_text:find("medium: shm", 1, true) ~= nil, stats_text)
  chk("QD14a :checkhealth says it too", health_text:find("graphics: yes; terminal: kitty; the terminal confirmed shared memory", 1, true) ~= nil
      and health_text:find("medium: shm", 1, true) ~= nil, health_text)
  Image.release("qd14")
  fresh_state(); Image.set_medium(nil)
  term.shm, term.file, term.refuse_d = false, false, true
  reset()
  ask("qd14b")
  wait(function() return G() == false end, 3000)
  stats_text, health_text = shown()
  chk("QD14b with every medium refused :JupynvimRenderStats says graphics no (text mode) and why",
      stats_text:find("graphics: no (text mode), terminal: kitty, why: the terminal refused", 1, true) ~= nil, stats_text)
  chk("QD14c and :checkhealth says text mode and why", health_text:find("graphics: no, text mode; terminal: kitty; the terminal refused", 1, true) ~= nil, health_text)
  Image.release("qd14b")

  Image._refresh_all = real_refresh
  back()
  Image._xtversion = nil
  fresh_state()
end

-- ══ TX. Text mode (D14): half blocks in the picture's colours over the canvas, and nothing of the graphics path ═
-- Every colour is read from the groups a chunk resolves to (nvim_get_hl), never from a group's name. The rule of
-- the colours is the spec's own: a picture of four flat quadrants has the colour of its quadrant in every cell that
-- lies away from the edges, the cterm index is the xterm 256-colour cube or gray nearest to it.
do
  fresh_state()
  Job._reset_groups()
  vim.api.nvim_set_hl(0, "Normal", { bg = "#102030", fg = "#e0e0e0" })
  local QUAD = { 0xc03020, 0x30a040, 0x3050d0, 0xe0c020 }   -- top left, top right, bottom left, bottom right
  local function quads(w, h)
    return png(w, h, 0, function(x, y) return QUAD[(y < h / 2 and 0 or 2) + (x < w / 2 and 1 or 2)] end)
  end
  -- the xterm 256-colour index nearest to a colour among the cube and the gray ramp (written apart from the engine's)
  local function cterm_of(c)
    local r, g, b = math.floor(c / 65536) % 256, math.floor(c / 256) % 256, c % 256
    local L = { 0, 95, 135, 175, 215, 255 }
    local function near(v) local bi, bd = 1, 1e9; for i, l in ipairs(L) do if math.abs(v - l) < bd then bi, bd = i, math.abs(v - l) end end return bi end
    local ri, gi, bi = near(r), near(g), near(b)
    local cr, cg, cb = L[ri], L[gi], L[bi]
    local gk = math.max(0, math.min(23, math.floor((math.floor((r + g + b) / 3) - 8) / 10 + 0.5)))
    local gv = 8 + 10 * gk
    local dc = (r - cr) ^ 2 + (g - cg) ^ 2 + (b - cb) ^ 2
    local dg = (r - gv) ^ 2 + (g - gv) ^ 2 + (b - gv) ^ 2
    if dg < dc then return 232 + gk end
    return 16 + 36 * (ri - 1) + 6 * (gi - 1) + (bi - 1)
  end
  local function snap(c)
    local function st(v) return math.floor(v / 17 + 0.5) * 17 end
    return st(math.floor(c / 65536) % 256) * 65536 + st(math.floor(c / 256) % 256) * 256 + st(c % 256)
  end
  local function hl_of(name) return vim.api.nvim_get_hl(0, { name = name, link = false }) end
  -- the cells of a picture's rows: { fg, bg, ctermfg, ctermbg, text } each, the groups a chunk resolves to read
  local function cells(key)
    local out = {}
    for r, row in ipairs(Image.rows(key, "") or {}) do
      out[r] = {}
      for k = 2, #row do
        local ch, g = row[k][1], row[k][2]
        local fg, bg
        if type(g) == "table" then fg, bg = hl_of(g[1]), hl_of(g[2]) else fg, bg = hl_of(g), hl_of(g) end
        for i = 1, vim.fn.strchars(ch) do
          out[r][#out[r] + 1] = { fg = fg.fg, bg = bg.bg, cfg = fg.ctermfg, cbg = bg.ctermbg, text = vim.fn.strcharpart(ch, i - 1, 1) }
        end
      end
    end
    return out
  end
  -- what the graphics path would have made: any APC or query to the terminal, a medium question, an upload, an
  -- id, a shared-memory object, a file, a process of any kind
  local spawned = {}
  local real_system, real_spawn, real_jobstart = vim.system, vim.uv.spawn, vim.fn.jobstart
  local function note_spawn(cmd) spawned[#spawned + 1] = type(cmd) == "table" and table.concat(cmd, " ") or tostring(cmd) end
  vim.system = function(cmd, ...) note_spawn(cmd); return real_system(cmd, ...) end
  vim.uv.spawn = function(cmd, ...) note_spawn(cmd); return real_spawn(cmd, ...) end
  vim.fn.jobstart = function(cmd, ...) note_spawn(cmd); return real_jobstart(cmd, ...) end
  local graphics_prepares = 0
  -- what the checks of a step below look at starts afresh with it
  local function reset_tx() reset(); graphics_prepares = 0; spawned = {}; term.images = {} end
  local function apcs(pat) local n = 0; for _, w in ipairs(ui_out) do for _ in w:gmatch(pat) do n = n + 1 end end return n end
  local real_prep = Job.prepare
  Job.prepare = function(src, r, cb, o)
    if r.mode ~= "text" then graphics_prepares = graphics_prepares + 1 end
    return real_prep(src, r, cb, o)
  end
  local function no_graphics(what)
    local bad = {}
    if count_out("\27_G") > 0 then bad[#bad + 1] = "an APC" end
    if count_out("\27[5n") > 0 then bad[#bad + 1] = "a DSR" end
    if count_out("\27[>q") > 0 then bad[#bad + 1] = "a marker" end
    if next(term.images) ~= nil then bad[#bad + 1] = "an upload" end
    if R.names_n ~= 0 or #fx.here() ~= 0 then bad[#bad + 1] = "a shared-memory object or a file" end
    if graphics_prepares ~= 0 then bad[#bad + 1] = "a graphics PREPARE" end
    for _, c in ipairs(spawned) do bad[#bad + 1] = "a process of " .. c end
    chk(what, #bad == 0, table.concat(bad, ", "))
  end
  local function text_up(key, src, extra)
    Image.request(key, src, opts_for(vim.tbl_extend("force", { mime = "image/png", renderer = "text" }, extra or {})))
    Image.sync_view()
    return up(key, 10000)
  end
  local function sample4(key)
    local c = cells(key)
    local cols = #c[1]
    -- a picture of 200 x 100 at a cell of 13 x 33 is 6 rows of pixels in 3 rows of cells, in 4 rows of the box: the
    -- first and the third row of cells lie wholly in the top and in the bottom half, the cells in them two from
    -- the left and the right edge wholly in their quadrant
    return { { c[1][2], QUAD[1] }, { c[1][cols - 1], QUAD[2] }, { c[3][2], QUAD[3] }, { c[3][cols - 1], QUAD[4] } }
  end

  -- TX1: PNG in text mode, from the pool and from the fixed sets
  Image._cell_override = { w = 13, h = 33 }; Image.read_cell()
  local q = quads(200, 100)
  reset_tx()
  chk("TX1 text mode: a PNG comes up", text_up("tx1", q))
  local ok1, why1 = true, {}
  for i, s4 in ipairs(sample4("tx1")) do
    local cell, want = s4[1], s4[2]
    if cell.text ~= Job.HALF or cell.fg ~= want or cell.bg ~= want or cell.cfg ~= cterm_of(want) or cell.cbg ~= cterm_of(want) then
      ok1 = false
      why1[#why1 + 1] = ("%d: %s %s/%s %s/%s want %06x"):format(i, cell.text, tostring(cell.fg), tostring(cell.bg), tostring(cell.cfg), tostring(cell.cbg), want)
    end
  end
  chk("TX1a four cells in four quadrants carry their colour (gui and cterm) from groups of the pool", ok1, table.concat(why1, "; "))
  chk("TX1b they come from the pool of exact pairs", (function() local img = Image._placements["tx1"]; return img.tx_hold ~= nil and not img.tx_split end)())
  no_graphics("TX1c text mode wrote nothing to the terminal and made no upload, object, file, graphics PREPARE or image tool process (an image id is bookkeeping: none is sent)")
  Image.release("tx1")
  -- with the pool full the cells come from the fixed sets: both pixels of every cell, at 16 steps
  local real_cap = Job.TX_CAP
  Job._reset_groups(); Job.TX_CAP = 0
  chk("TX1d the same picture with no room in the pool comes up", text_up("tx1f", q))
  local okf, whyf = true, {}
  for i, s4 in ipairs(sample4("tx1f")) do
    local cell, want = s4[1], snap(s4[2])
    if cell.fg ~= want or cell.bg ~= want or cell.cfg ~= cterm_of(want) or cell.cbg ~= cterm_of(want) then
      okf = false
      whyf[#whyf + 1] = ("%d: %s/%s %s/%s want %06x"):format(i, tostring(cell.fg), tostring(cell.bg), tostring(cell.cfg), tostring(cell.cbg), want)
    end
  end
  chk("TX1e from the fixed sets each cell has its two colours at 16 steps (gui and cterm)", okf and Image._placements["tx1f"].tx_split == true, table.concat(whyf, "; "))
  Image.release("tx1f")
  Job.TX_CAP = real_cap; Job._reset_groups()

  -- TX2: a GIF shows its first frame, with no timer, no tick, no marker, no DSR
  reset_tx()
  local frame1 = slurp("tests/fixtures/images/anim_frame1.png")
  chk("TX2 a GIF in text mode comes up", text_up("tx2g", GIF, { mime = "image/gif" }) and text_up("tx2f", frame1))
  local cg, cf = cells("tx2g"), cells("tx2f")
  local same = #cg == #cf
  for r = 1, same and #cg or 0 do
    for c = 1, #cg[r] do
      if not cf[r] or not cf[r][c] or cg[r][c].fg ~= cf[r][c].fg or cg[r][c].bg ~= cf[r][c].bg then same = false end
    end
  end
  chk("TX2a it shows the first frame: the cells equal the cells of the first frame as a still picture", same and #cg > 0)
  local rows_before = vim.inspect(Image.rows("tx2g", ""))
  vim.wait(400)
  local gimg = Image._placements["tx2g"]
  chk("TX2b nothing plays: no timer, no animation, the same rows after 400 ms", gimg.timer == nil and gimg.anim == nil and vim.inspect(Image.rows("tx2g", "")) == rows_before)
  local n = 0
  Image._drain_on_leave(1); n = n + 1
  no_graphics("TX2c no graphics bytes, marker or DSR; drain_on_leave returns at once")
  Image.release("tx2g"); Image.release("tx2f")

  -- TX3: every other type gives rows, and the canvas shows through a transparent picture
  for _, case in ipairs({
    { "tx3j", PHOTO, "image/jpeg" }, { "tx3w", WEBP, "image/webp" }, { "tx3b", BMP, "image/bmp" }, { "tx3s", SVG, "image/svg+xml" },
    { "tx3a", slurp("tests/fixtures/images/apng.png"), "image/png" },
  }) do
    reset_tx()
    local ok = text_up(case[1], case[2], { mime = case[3] })
    local c = cells(case[1])
    local coloured = 0
    for _, row in ipairs(c) do for _, cell in ipairs(row) do if cell.fg and cell.bg and cell.text == Job.HALF then coloured = coloured + 1 end end end
    chk(("TX3 %s in text mode: half blocks with colours (%d cells)"):format(case[3], coloured), ok and #c > 0 and coloured == #c * #c[1], tostring(coloured))
    Image.release(case[1])
  end
  local alpha = slurp("tests/fixtures/images/alpha.png")
  for _, canvas in ipairs({ 0x102030, 0x304050 }) do
    vim.api.nvim_set_hl(0, "Normal", { bg = ("#%06x"):format(canvas), fg = "#e0e0e0" })
    vim.api.nvim_exec_autocmds("ColorScheme", {})
    local ok = text_up("tx3t", alpha)
    local c = cells("tx3t")
    chk(("TX3a a transparent PNG shows the canvas colour %06x where it is clear"):format(canvas), ok and c[1][1].fg == canvas and c[1][1].bg == canvas,
        tostring(c[1] and c[1][1] and c[1][1].fg))
    Image.release("tx3t")
  end
  vim.api.nvim_set_hl(0, "Normal", { bg = "#102030", fg = "#e0e0e0" })
  vim.api.nvim_exec_autocmds("ColorScheme", {})

  -- TX4: termguicolors off: the cterm values
  local tgc = vim.o.termguicolors
  vim.o.termguicolors = false
  reset_tx()
  text_up("tx4", q)
  local ok4 = true
  for _, s4 in ipairs(sample4("tx4")) do
    if s4[1].cfg ~= cterm_of(s4[2]) or s4[1].cbg ~= cterm_of(s4[2]) then ok4 = false end
  end
  chk("TX4 with termguicolors off every cell carries its cterm colours", ok4 and vim.o.termguicolors == false)
  Image.release("tx4")
  vim.o.termguicolors = tgc

  -- TX5: :JupynvimImageMode text with two images up (placeholder renderer), and back
  fresh_state()
  Image.request("tx5a", PLOT, opts_for({ mime = "image/png" })); Image.request("tx5b", fresh(160, 120), opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("TX5 two images are up in the placeholder renderer", up("tx5a") and up("tx5b"))
  local ids5 = {}
  for id in pairs(R.by_id) do ids5[#ids5 + 1] = id end
  reset_tx()
  vim.cmd("JupynvimImageMode text")
  chk("TX5a the mode text deletes each image once and frees its id: 2 deletes, no id left, nothing else written",
      apcs("a=d,") == 2 and next(R.by_id) == nil and Image.renderer() == "text", ("deletes %d, ids %s, renderer %s"):format(apcs("a=d,"), vim.inspect(R.by_id), Image.renderer()))
  reset_tx()
  chk("TX5b asked again they come up as text rows", text_up("tx5a", PLOT) and text_up("tx5b", fresh(160, 120)) and Image._placements["tx5a"].mode == "t" and #cells("tx5a") > 0)
  no_graphics("TX5c in text mode again nothing of the graphics path ran")
  reset_tx()
  vim.cmd("JupynvimImageMode placeholder")
  chk("TX5d back to placeholder: no delete is written for pictures of text", apcs("a=d,") == 0 and Image.renderer() == "placeholder")
  Image.request("tx5a", PLOT, opts_for({ mime = "image/png" })); Image.request("tx5b", fresh(160, 120), opts_for({ mime = "image/png" }))
  Image.sync_view()
  chk("TX5e each image is uploaded once", up("tx5a") and up("tx5b") and #ids_of(ui_out) == 2, tostring(#ids_of(ui_out)))
  Image.release("tx5a"); Image.release("tx5b")
  J.config.image_renderer = "placeholder"

  -- TX6: the options that choose text: "chafa" and a terminal that does not speak the protocol
  fresh_state()
  J.config.image_renderer = "chafa"
  chk("TX6 \"chafa\" is the text mode", Image.renderer() == "text")
  reset_tx()
  chk("TX6a an image under \"chafa\" is half blocks", text_up("tx6c", q) and Image._placements["tx6c"].mode == "t")
  Image.release("tx6c")
  J.config.image_renderer = "placeholder"
  local real_sup = Image.supported
  Image.supported = function() return false end
  chk("TX6b a terminal without graphics (supported() false) gets text mode whatever the option says", Image.renderer() == "text")
  reset_tx()
  chk("TX6c an image there is half blocks, and nothing is written", text_up("tx6s", q, { renderer = nil }) and Image._placements["tx6s"].mode == "t")
  no_graphics("TX6d no graphics path ran on a terminal without graphics")
  Image.release("tx6s")
  Image.supported = real_sup
  -- the real test of it: a plain xterm (mosh, ssh without the terminal's variables)
  local saved = { TERM = vim.env.TERM, TERM_PROGRAM = vim.env.TERM_PROGRAM, KITTY_WINDOW_ID = vim.env.KITTY_WINDOW_ID, GHOSTTY_RESOURCES_DIR = vim.env.GHOSTTY_RESOURCES_DIR }
  vim.env.TERM, vim.env.TERM_PROGRAM, vim.env.KITTY_WINDOW_ID, vim.env.GHOSTTY_RESOURCES_DIR = "xterm-256color", nil, nil, nil
  chk("TX6e supported() is false for TERM=xterm-256color with no Ghostty or kitty variable, and the renderer is text", Image.supported() == false and Image.renderer() == "text")
  for k, v in pairs(saved) do vim.env[k] = v end
  chk("TX6f and true again with the variables back", Image.supported() == true and Image.renderer() == "placeholder")

  -- TX7: a narrow window, image_rows, a picture of one pixel
  fresh_state()
  J.config.image_rows = 5
  reset_tx()
  chk("TX7 a 400 x 400 picture in a window of 20 columns with image_rows = 5 comes up", text_up("tx7", quads(400, 400), { max_cols = 20 }))
  local c7 = cells("tx7")
  chk("TX7a it has 5 rows at most and 20 columns at most", #c7 > 0 and #c7 <= 5 and #c7[1] <= 20, ("%d rows of %d"):format(#c7, #c7[1] or 0))
  Image.release("tx7")
  J.config.image_rows = nil
  local px1 = png(1, 1, 0, function() return 0x40c0a0 end)
  chk("TX7b a picture of one pixel is one cell in its colour", text_up("tx7p", px1, { max_cols = 20 }))
  local c7p = cells("tx7p")
  -- (one pixel is half a cell high: the upper half is the pixel, the lower half the canvas)
  chk("TX7c its cell has the pixel's colour above and the canvas below", #c7p == 1 and c7p[1][1].fg == 0x40c0a0 and c7p[1][1].bg == 0x102030, vim.inspect(c7p[1] and c7p[1][1]))
  Image.release("tx7p")

  -- TX8: an SVG that has a dark side and a light one shows the one the canvas asks for
  local adaptive = [[<svg xmlns="http://www.w3.org/2000/svg" width="120" height="60"><style>rect{fill:#2050e0}@media (prefers-color-scheme: dark){rect{fill:#e05020}}</style><rect width="120" height="60"/></svg>]]
  fresh_state()
  vim.o.background = "dark"
  vim.api.nvim_set_hl(0, "Normal", { bg = "#101820", fg = "#e0e0e0" })
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  chk("TX8 an adaptive SVG on a dark canvas comes up", text_up("tx8", adaptive, { mime = "image/svg+xml" }))
  local d8 = cells("tx8")[1][3]
  chk("TX8a it shows its dark side (e05020)", d8.fg == 0xe05020 and d8.bg == 0xe05020, ("%06x"):format(d8.fg or 0))
  vim.o.background = "light"
  vim.api.nvim_set_hl(0, "Normal", { bg = "#f4f0e8", fg = "#202020" })
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  Image.sync_view()
  chk("TX8b after the canvas turns light it is drawn again", wait(function()
    local c = cells("tx8")
    return Image.image_state("tx8") == "up" and c[1] and c[1][3] and c[1][3].fg == 0x2050e0
  end, 10000))
  Image.release("tx8")
  vim.o.background = "dark"
  vim.api.nvim_set_hl(0, "Normal", { bg = "#102030", fg = "#e0e0e0" })
  vim.api.nvim_exec_autocmds("ColorScheme", {})

  -- TX9: the sources of an image: raw bytes (a code output), base64 text (a markdown image) and a list of strings
  -- (an output widget's data): the same picture
  fresh_state()
  reset_tx()
  text_up("tx9r", q)
  text_up("tx9m", vim.base64.encode(q), { enc = "base64" })
  local lines = {}
  local b64 = vim.base64.encode(q)
  for i = 1, #b64, 76 do lines[#lines + 1] = b64:sub(i, i + 75) .. "\n" end
  text_up("tx9w", lines, { enc = "base64" })
  local r9, m9, w9 = vim.inspect(cells("tx9r")), vim.inspect(cells("tx9m")), vim.inspect(cells("tx9w"))
  chk("TX9 raw bytes, base64 text and a list of base64 lines show the same cells", #r9 > 100 and r9 == m9 and r9 == w9)
  no_graphics("TX9a no graphics path for any of the three")
  Image.release("tx9r"); Image.release("tx9m"); Image.release("tx9w")

  vim.system, vim.uv.spawn, vim.fn.jobstart = real_system, real_spawn, real_jobstart
  Job.prepare = real_prep
  fresh_state()
  Job._reset_groups()
end


-- ══ FF. the font packs of SVG text (D24): the fetch, with a curl of the spec's own ═
-- A drawing whose characters no face has comes back with the packs it needs; the plugin fetches each once into
-- stdpath("data"), checks it against the pinned SHA-256, hands the folder to the library (FONT_DIR) and draws the
-- picture again. The spec puts a `curl` that copies a face of the fixtures on PATH, so no download is made.
-- Until the pack is there (while it downloads, when the fetch fails, when fetch_fonts = false) the picture shows
-- with boxes for those characters: the rows of its box, never the one row of a missing library (FF1d to FF9).
do
  fresh_state()
  local F = require("jupynvim.notebook.image_fonts")
  local tmpd = vim.fn.tempname()
  vim.fn.mkdir(tmpd .. "/bin", "p")
  local LOG = tmpd .. "/curl.log"
  -- (while the file `hold` is there the download is still running: at most 5 s)
  local HOLD = tmpd .. "/hold"
  local FONT = vim.fn.getcwd() .. "/tests/fixtures/fonts/NotoSansCJKsc-Subset.otf"
  local fh = io.open(tmpd .. "/bin/curl", "w")
  fh:write(('#!/bin/sh\necho "$@" >> %s\nout=""; prev=""\nfor a in "$@"; do if [ "$prev" = "-o" ]; then out="$a"; fi; prev="$a"; done\ni=0; while [ -e %s ] && [ $i -lt 500 ]; do sleep 0.01; i=$((i+1)); done\ncp %s "$out"\n'):format(LOG, HOLD, FONT))
  fh:close()
  vim.uv.fs_chmod(tmpd .. "/bin/curl", tonumber("755", 8))
  local old_path = vim.env.PATH
  vim.env.PATH = tmpd .. "/bin:" .. old_path
  -- (the SHA-256 of a face, from the tool the plugin uses: vim.fn.sha256 of a string with zero bytes is an error on 0.11)
  local sums = vim.system({ "shasum", "-a", "256", FONT }, { text = true }):wait()
  local good = (sums.stdout or ""):match("^(%x+)")
  local pack0 = F.FETCH[0]
  local function set_pack(sha) F.FETCH[0] = { name = "Test CJK", script = "test", size = 9172, files = { { url = "https://example.invalid/a.otf", sha256 = sha, file = "NotoSansCJKsc-Subset.otf" } } } end
  local function curl_calls() local t = slurp(LOG); return select(2, t:gsub("\n", "")) end
  local function reset_session()
    for _, k in ipairs({ "failed", "fetching", "landed", "told" }) do F._state[k] = {} end
    F._state.inited, F._state.given = false, nil
  end
  vim.fn.delete(F.dir(), "rf")
  -- the library's answer for an SVG, with the mask of the pack, a picture of graphics or of text mode alike (a
  -- machine with no CJK face makes it; this one has some)
  local real_prep = Job.prepare
  local fd_calls = 0
  local real_fd = Job.font_dir
  Job.font_dir = function(path) fd_calls = fd_calls + 1; return real_fd(path) end
  Job.prepare = function(src, r, cb, o)
    return real_prep(src, r, function(res, err)
      if res and (r.mime == 6 or tostring(src):find("<svg", 1, true)) then res.missing = 1 end
      cb(res, err)
    end, o)
  end
  local said = {}
  local real_notify = vim.notify
  vim.notify = function(m) said[#said + 1] = tostring(m) end
  local svg = [[<svg xmlns="http://www.w3.org/2000/svg" width="160" height="60"><text x="5" y="40" font-size="30">a</text></svg>]]
  local refreshes = 0
  -- What the cell shows of an SVG whose answer asked for a pack: the picture, one row for each row of its box, each
  -- as wide as the box (placeholder cells; half blocks in text mode), and the cell's virtual lines take them (a
  -- chunk with no text makes Neovim refuse the cell's whole extmark).
  local function shows(key, text)
    local e, rows = R.entries[key], Image.rows(key, "")
    local why = ("state %s, box %s, %s rows, first %s"):format(tostring(Image.image_state(key)), vim.inspect(e and e.box),
      tostring(rows and #rows), vim.inspect(rows and rows[1]))
    if not (e and e.box and e.box.rows >= 2 and rows and #rows == e.box.rows) then return false, why end
    for _, row in ipairs(rows) do
      local s = ""
      for _, ch in ipairs(row) do
        if type(ch[1]) ~= "string" then return false, why end
        s = s .. ch[1]
      end
      if vim.fn.strdisplaywidth(s) ~= e.box.cols or not s:find(text and "\226\150[\128-\159]" or "\244\142\187\174") then return false, why end
    end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "svg_plot()" })
    local ok, err = pcall(vim.api.nvim_buf_set_extmark, buf, vim.api.nvim_create_namespace("ff_rows"), 0, 0, { virt_lines = rows })
    vim.api.nvim_buf_delete(buf, { force = true })
    return ok, ok and why or (tostring(err) .. "; " .. why)
  end

  -- FF1: a download that is not the pinned file caches nothing, and checkhealth names the pack
  J.config.fetch_fonts = true
  set_pack(("0"):rep(64))
  io.open(HOLD, "w"):close()
  Image.request("ff1", svg, opts_for({ mime = "image/svg+xml", refresh = function() refreshes = refreshes + 1 end }))
  Image.sync_view()
  local up1 = up("ff1")
  local ok1, why1 = shows("ff1")
  chk("FF1d while the pack downloads the picture shows, with boxes for what it lacks: the placeholder rows of its box, and the cell takes them",
      up1 and F._state.fetching[0] == true and ok1, ("fetching %s; %s"):format(tostring(F._state.fetching[0]), why1))
  os.remove(HOLD)
  chk("FF1 an SVG whose answer asks for a pack comes up and the pack is fetched once (one curl)", up("ff1") and wait(function() return F.status().failed[1] ~= nil end, 10000) and curl_calls() == 1, tostring(curl_calls()))
  ok1, why1 = shows("ff1")
  chk("FF1e once the fetch has failed the picture still shows, with its boxes", ok1, why1)
  -- the same in text mode, the fetch having failed in this session
  Image.request("ff1t", svg, opts_for({ mime = "image/svg+xml", renderer = "text" }))
  Image.sync_view()
  up("ff1t")
  ok1, why1 = shows("ff1t", true)
  chk("FF1f text mode: an SVG whose pack failed to download shows its half-block rows, as many as its box has, and the cell takes them", ok1, why1)
  Image.release("ff1t")
  chk("FF1a a wrong SHA-256 caches nothing: no file, no partial file, FONT_DIR not called, no refresh of the image",
      vim.uv.fs_stat(F.dir() .. "/NotoSansCJKsc-Subset.otf") == nil and #vim.fn.glob(F.dir() .. "/*", false, true) == 0 and fd_calls == 0 and (R.stat.font_refreshes or 0) == 0,
      vim.inspect(vim.fn.glob(F.dir() .. "/*", false, true)))
  -- (what else the editor says meanwhile, a kernel that started, is not the fetch's)
  local told = vim.tbl_filter(function(m) return m:find("downloading", 1, true) ~= nil end, said)
  chk("FF1b one message names the pack and its size", #told == 1 and told[1]:find("downloading Test CJK", 1, true) and told[1]:find("fetch_fonts = false", 1, true), vim.inspect(said))
  local lines = {}
  local hh = { start = function() end, ok = function(m) lines[#lines + 1] = m end, info = function(m) lines[#lines + 1] = m end,
               warn = function(m) lines[#lines + 1] = m end, error = function(m) lines[#lines + 1] = m end }
  require("jupynvim.health")._fonts(hh)
  chk("FF1c checkhealth names the pack and why it failed", table.concat(lines, "\n"):find("Test CJK", 1, true) and table.concat(lines, "\n"):find("pinned file", 1, true), table.concat(lines, "\n"))
  Image.release("ff1")

  -- FF2: the right file is cached, FONT_DIR is called once, the image is drawn again once
  reset_session(); said = {}
  set_pack(good)
  local calls0 = curl_calls()
  Image.request("ff2", svg, opts_for({ mime = "image/svg+xml", refresh = function() refreshes = refreshes + 1 end }))
  Image.sync_view()
  chk("FF2 the pinned file is cached", up("ff2") and wait(function() return F.status().fetched[1] == "Test CJK" end, 10000) and vim.uv.fs_stat(F.dir() .. "/NotoSansCJKsc-Subset.otf") ~= nil
      and curl_calls() == calls0 + 1, tostring(curl_calls()))
  chk("FF2a FONT_DIR is called once with the folder", fd_calls == 1 and #vim.fn.glob(F.dir() .. "/*.part*", false, true) == 0, tostring(fd_calls))
  chk("FF2b the image is drawn again once: its image has the new generation and is up", wait(function()
    local e = R.entries["ff2"]
    return R.stat.font_refreshes == 1 and e and e.fgen == 1 and e.ih:find("|f1", 1, true) and Image.image_state("ff2") == "up"
  end, 10000), tostring(R.stat.font_refreshes))
  local ok2, why2 = shows("ff2")
  chk("FF2c the new generation is what the cell shows: the placeholder rows of its box, and the cell takes them",
      ok2 and R.entries["ff2"].img.ih:find("|f1", 1, true) ~= nil and R.entries["ff2"].img.state == "up", why2)
  Image.release("ff2")

  -- FF3: a second session finds the pack in the folder and spawns nothing
  reset_session(); fd_calls = 0; R.stat.font_refreshes = 0
  calls0 = curl_calls()
  Image.request("ff3", svg, opts_for({ mime = "image/svg+xml", refresh = function() refreshes = refreshes + 1 end }))
  Image.sync_view()
  chk("FF3 a second session: no curl, the folder goes to the library once, the image is drawn again once",
      up("ff3") and wait(function() return R.stat.font_refreshes == 1 end, 10000) and curl_calls() == calls0 and fd_calls == 1, ("curl %d, FONT_DIR %d"):format(curl_calls() - calls0, fd_calls))
  Image.release("ff3")

  -- FF4: fetch_fonts = false spawns nothing and fetches nothing
  vim.fn.delete(F.dir(), "rf"); reset_session(); said = {}; fd_calls = 0
  J.config.fetch_fonts = false
  calls0 = curl_calls()
  Image.request("ff4", svg, opts_for({ mime = "image/svg+xml" }))
  Image.sync_view()
  vim.wait(500)
  chk("FF4 fetch_fonts = false: no curl, no message, no file, and checkhealth says so",
      up("ff4") and curl_calls() == calls0 and #vim.tbl_filter(function(m) return m:find("downloading", 1, true) ~= nil end, said) == 0 and vim.uv.fs_stat(F.dir()) == nil, vim.inspect(said))
  lines = {}
  require("jupynvim.health")._fonts(hh)
  chk("FF4a checkhealth says that nothing is downloaded", table.concat(lines, "\n"):find("fetch_fonts = false", 1, true) ~= nil, table.concat(lines, "\n"))
  local ok4, why4 = shows("ff4")
  chk("FF4b fetch_fonts = false: the picture shows for good, with its boxes, and the cell takes its rows", ok4, why4)
  Image.release("ff4")
  Image.request("ff4t", svg, opts_for({ mime = "image/svg+xml", renderer = "text" }))
  Image.sync_view()
  up("ff4t")
  ok4, why4 = shows("ff4t", true)
  chk("FF4c fetch_fonts = false in text mode: the half-block rows of its box, and the cell takes them", ok4, why4)
  Image.release("ff4t")
  -- the other sources of an image: base64 text (a markdown image) and a list of base64 lines (an output widget's data)
  do
    local b64 = vim.base64.encode(svg)
    local lines4 = {}
    for i = 1, #b64, 76 do lines4[#lines4 + 1] = b64:sub(i, i + 75) .. "\n" end
    Image.request("ff4m", b64, opts_for({ mime = "image/svg+xml", enc = "base64" }))
    Image.request("ff4w", lines4, opts_for({ mime = "image/svg+xml", enc = "base64" }))
    Image.sync_view()
    up("ff4m"); up("ff4w")
    local okm, whym = shows("ff4m")
    local okw, whyw = shows("ff4w")
    chk("FF4d a markdown image and a widget's image of the same SVG show its picture too, and their cells take the rows", okm and okw,
        whym .. " | " .. whyw)
    Image.release("ff4m"); Image.release("ff4w")
  end

  -- FF5: text mode, the pack lands: the picture is drawn again, and the new generation is what the cell shows
  vim.fn.delete(F.dir(), "rf"); reset_session(); fd_calls = 0; R.stat.font_refreshes = 0
  J.config.fetch_fonts = true
  Image.request("ff5", svg, opts_for({ mime = "image/svg+xml", renderer = "text" }))
  Image.sync_view()
  up("ff5")
  local ok5, why5 = shows("ff5", true)
  chk("FF5 text mode: before the pack lands the half-block rows of its box show", ok5, why5)
  chk("FF5a text mode: the pack lands and the picture is drawn again once: the new generation is up", wait(function()
    local e = R.entries["ff5"]
    return F.status().fetched[1] == "Test CJK" and R.stat.font_refreshes == 1 and e and e.fgen == 1 and e.img and e.img.ih:find("|f1", 1, true)
      and e.img.state == "up"
  end, 10000), tostring(R.stat.font_refreshes))
  ok5, why5 = shows("ff5", true)
  chk("FF5b text mode: the new generation is what the cell shows", ok5 and R.entries["ff5"].img.ih:find("|f1", 1, true) ~= nil, why5)
  Image.release("ff5")

  -- The SVG that lacked a face is an image like any other wherever the pipeline looks at it (fetch_fonts = false):
  J.config.fetch_fonts = false
  -- FF6: a terminal UI attaches (a tmux reattach): every graphics image waits again, and this one is prepared again
  Image.request("ff6", svg, opts_for({ mime = "image/svg+xml" }))
  Image.sync_view()
  up("ff6")
  local p6 = R.stat.prepares
  Image._ui_changed("enter")
  wait(function() return Image.medium() ~= nil end, 3000)
  local back6 = wait(function() return R.stat.prepares > p6 and Image.image_state("ff6") == "up" end, 8000)
  local ok6, why6 = shows("ff6")
  chk("FF6 after a terminal UI attaches it is prepared again and shows its picture", back6 and ok6,
      ("%d PREPAREs, %s"):format(R.stat.prepares - p6, why6))
  Image.release("ff6")

  -- FF7: scrolled far and evicted for room, then scrolled back: prepared again
  do
    local canvas = 13 * 13 * 2 * 33 * 4             -- 160 x 60 px at 13 x 33: 13 x 2 cells
    Image._storage_override = math.floor(canvas / 0.8) + 10
    local at = 1
    local s7 = { svg, (svg:gsub(">a<", ">b<")) }
    for i = 1, 2 do
      Image.request("ff7_" .. i, s7[i], opts_for({ mime = "image/svg+xml", view = function() return at == i and "visible" or "far" end }))
    end
    Image.sync_view()
    up("ff7_1")
    at = 2
    Image.sync_view()
    local gone = up("ff7_2") and wait(function() return Image.image_state("ff7_1") == "sized" end, 3000)
    at = 1
    Image.sync_view()
    local back7 = up("ff7_1")
    local ok7, why7 = shows("ff7_1")
    chk("FF7 evicted while far and scrolled back to, it is prepared again and shows its picture", gone and back7 and ok7,
        ("evicted %s, %s"):format(tostring(gone), why7))
    for i = 1, 2 do Image.release("ff7_" .. i) end
    Image._storage_override = nil
  end

  -- FF8: text mode, its pool slots taken by a picture in view while it was far, then scrolled back: prepared again
  do
    Job._reset_groups()
    local real_cap = Job.TX_CAP
    local grad = [[<svg xmlns="http://www.w3.org/2000/svg" width="160" height="60"><defs><linearGradient id="g"><stop offset="0" stop-color="#%s"/><stop offset="1" stop-color="#%s"/></linearGradient></defs><rect width="160" height="60" fill="url(#g)"/><text x="5" y="40" font-size="30">a</text></svg>]]
    local s8 = { grad:format("ff0000", "0000ff"), grad:format("00ff00", "ff00ff") }
    local at = 1
    for i = 1, 2 do
      Image.request("ff8_" .. i, s8[i], opts_for({ mime = "image/svg+xml", renderer = "text", view = function() return at == i and "visible" or "far" end }))
    end
    Image.sync_view()
    up("ff8_1")
    -- room for one picture's colour pairs, not two
    local need = select(2, pcall(function() return R.entries["ff8_1"].img.tx_pairs end))
    Job.TX_CAP = math.floor((tonumber(need) or 20) * 1.5)
    at = 2
    Image.sync_view()
    local gone = up("ff8_2") and wait(function() return Image.image_state("ff8_1") == "sized" end, 3000)
    at = 1
    Image.sync_view()
    local back8 = up("ff8_1")
    local ok8, why8 = shows("ff8_1", true)
    chk(("FF8 text mode: its pool slots taken while far (pairs %s, room %d), scrolled back to, it is prepared again and shows its rows"):format(tostring(need), Job.TX_CAP),
        gone and back8 and ok8, ("gave its slots up %s, %s"):format(tostring(gone), why8))
    for i = 1, 2 do Image.release("ff8_" .. i) end
    Job.TX_CAP = real_cap
    Job._reset_groups()
  end

  -- FF9: an old entry point's callback gets the image id, the second time too
  do
    local got, got2 = "none", "none"
    Image.ensure_transmitted("ff9", svg, function(id) got = id end, { mime = "image/svg+xml", max_cols = 80 })
    wait(function() return got ~= "none" end, 8000)
    Image.ensure_transmitted("ff9", svg, function(id) got2 = id end, { mime = "image/svg+xml", max_cols = 80 })
    wait(function() return got2 ~= "none" end, 3000)
    chk("FF9 ensure_transmitted calls back with the image id, the first time and the second", type(got) == "number" and got2 == got
        and got == Image.image_id_of("ff9"), ("%s, %s"):format(tostring(got), tostring(got2)))
    Image.release("ff9")
  end
  J.config.fetch_fonts = true

  vim.env.PATH = old_path
  vim.notify = real_notify
  Job.prepare, Job.font_dir = real_prep, real_fd
  F.FETCH[0] = pack0
  vim.fn.delete(F.dir(), "rf")
  fresh_state()
end

-- ══ SR. an engine for the SVG the library does not draw as a browser does (D17) ═
do
  fresh_state()
  local calls = {}
  local engine_rgb = 0x20c040
  local engine_png = png(160, 80, 0, function() return engine_rgb end)
  local mode = "png"
  Image.set_svg_renderer(function(svg, w, h, cb)
    calls[#calls + 1] = { svg = svg, w = w, h = h }
    if mode == "raise" then error("the engine is down") end
    vim.defer_fn(function() cb(mode == "png" and engine_png or nil) end, 20)
  end)
  local table_svg = [[<svg xmlns="http://www.w3.org/2000/svg" width="160" height="80"><rect width="160" height="80" fill="#c02020"/><foreignObject width="160" height="80"><table xmlns="http://www.w3.org/1999/xhtml"><tr><td>a</td><td>b</td></tr></table></foreignObject></svg>]]
  local plain_svg = [[<svg xmlns="http://www.w3.org/2000/svg" width="160" height="80"><rect width="160" height="80" fill="#c02020"/><foreignObject width="160" height="80"><div xmlns="http://www.w3.org/1999/xhtml">a label</div></foreignObject></svg>]]
  -- the middle pixel of the canvas the terminal holds for a key
  local function middle(key)
    local img = Image._placements[key]
    local t = img and term.images[img.image_id]
    if not t then return nil end
    local at = (math.floor(t.h / 2) * t.w + math.floor(t.w / 2)) * 4
    local b = t.bytes
    return b:byte(at + 1) * 65536 + b:byte(at + 2) * 256 + b:byte(at + 3)
  end
  -- the objects of every answer the library gave, in order
  local answers_names = {}
  local real_prep_sr = Job.prepare
  Job.prepare = function(src, r, cb, o)
    return real_prep_sr(src, r, function(res, err)
      if res and res.names and #res.names > 0 then answers_names[#answers_names + 1] = vim.deepcopy(res.names) end
      cb(res, err)
    end, o)
  end
  local names0 = R.names_n
  Image.request("sr1", table_svg, opts_for({ mime = "image/svg+xml" }))
  Image.sync_view()
  chk("SR1 an SVG with a table in a foreignObject goes to the engine, once, with its source and the size it is shown at",
      up("sr1") and #calls == 1 and calls[1].svg == table_svg and calls[1].w > 0 and calls[1].h > 0, vim.inspect(calls[1] and { calls[1].w, calls[1].h }))
  chk("SR1a the engine's PNG is what is placed (its colour at the middle of the canvas the terminal holds)", middle("sr1") == engine_rgb, ("%06x"):format(middle("sr1") or 0))
  chk("SR1b the library's own answer is not left behind: its object is gone and only the engine's picture has one",
      #answers_names == 2 and Job.shm_stat(answers_names[1]) == 0 and R.names_n - names0 == 1, ("%d answers, %s, %d names"):format(#answers_names, tostring(answers_names[1] and Job.shm_stat(answers_names[1])), R.names_n - names0))
  Image.release("sr1")
  Image.request("sr2", plain_svg, opts_for({ mime = "image/svg+xml" }))
  Image.sync_view()
  chk("SR2 an SVG with a plain label goes to no engine and is the library's drawing", up("sr2") and #calls == 1 and middle("sr2") ~= engine_rgb, tostring(#calls))
  Image.release("sr2")
  mode = "none"
  Image.request("sr3", table_svg, opts_for({ mime = "image/svg+xml" }))
  Image.sync_view()
  chk("SR3 an engine with nothing to give leaves the library's drawing", up("sr3") and #calls == 2 and middle("sr3") == 0xc02020, ("%06x"):format(middle("sr3") or 0))
  Image.release("sr3")
  mode = "raise"
  Image.request("sr4", table_svg, opts_for({ mime = "image/svg+xml" }))
  Image.sync_view()
  chk("SR4 an engine that raises leaves the library's drawing and raises nothing", up("sr4") and #calls == 3 and middle("sr4") == 0xc02020)
  Image.release("sr4")
  mode = "png"
  Image.request("sr5", table_svg, opts_for({ mime = "image/svg+xml", renderer = "text" }))
  Image.sync_view()
  chk("SR5 in text mode the engine's PNG is what the rows show", up("sr5") and #calls == 4 and (function()
    for _, row in ipairs(Image.rows("sr5", "") or {}) do
      for k = 2, #row do
        local g = row[k][2]
        local hl = vim.api.nvim_get_hl(0, { name = type(g) == "table" and g[1] or g, link = false })
        return hl.fg == engine_rgb
      end
    end
  end)())
  Image.release("sr5")
  Job.prepare = real_prep_sr
  Image.set_svg_renderer(nil)
  Image.request("sr6", table_svg, opts_for({ mime = "image/svg+xml" }))
  Image.sync_view()
  chk("SR6 with no engine registered the library's drawing is placed and nothing is asked", up("sr6") and #calls == 4 and middle("sr6") == 0xc02020)
  Image.release("sr6")
  -- SR7: the engine drew an SVG whose drawing by the library also lacked a face: the engine has faces of its own, so
  -- a pack that lands later does not draw it again (the mask an image keeps is the one of its latest answer)
  do
    local calls7 = 0
    Image.set_svg_renderer(function(svg, w, h, cb)
      calls7 = calls7 + 1
      vim.defer_fn(function() cb(engine_png) end, 20)
    end)
    local prep7 = Job.prepare
    Job.prepare = function(src, r, cb, o)
      return prep7(src, r, function(res, err)
        if res and src == table_svg then res.missing = 1 end
        cb(res, err)
      end, o)
    end
    J.config.fetch_fonts = false
    local f7 = R.stat.font_refreshes or 0
    Image.request("sr7", table_svg, opts_for({ mime = "image/svg+xml" }))
    Image.sync_view()
    local drawn = up("sr7") and calls7 == 1 and wait(function() return middle("sr7") == engine_rgb end, 3000)
    Image._fonts_landed(0)
    vim.wait(300)
    chk("SR7 an SVG the engine drew is not drawn again when a pack its library drawing lacked lands: no refresh, no second engine call, the engine's picture stays",
        drawn and calls7 == 1 and (R.stat.font_refreshes or 0) == f7 and Image.image_state("sr7") == "up" and middle("sr7") == engine_rgb,
        ("drawn %s, engine calls %d, refreshes %d"):format(tostring(drawn), calls7, (R.stat.font_refreshes or 0) - f7))
    Image.release("sr7")
    J.config.fetch_fonts = true
    Job.prepare = prep7
    Image.set_svg_renderer(nil)
  end
  fresh_state()
end

-- ══ SG. direct uploads go in paced segments (D5; families.md F4) ══════════
-- A direct upload is cut after the ESC \ that ends a chunk (wrapped: before the next ESC P), each segment within the
-- window R.up.win and followed by a status request (wrapped under tmux 3.3 or later); the terminal's answer to it makes
-- room for the next. No other graphics command goes between the first chunk and the last, and one that is cut off
-- (the UI leaves, the editor is suspended or quits, the pane is hidden, the image is freed, a terminal attaches) is
-- closed first and goes up whole later. The terminal is the scripted one: it answers a request when the spec says.
do
  -- (the tree before this feature has no R.up: a table with no fields stands in, so the checks fail one by one and the
  -- spec still ends with its completion line)
  local up = R.up or { win = 0, book = {}, bytes = 0, after = {}, dangling = {}, gone = {}, note_sent = function() end, answer = function() end }
  local function ainfo()
    local i = Image._acks_info()
    i.up = i.up or { n = 0, win = 0, bytes = 0 }
    return i
  end
  local PACE_RAW, PACE_WRAP = "\27[5n", "\27Ptmux;\27\27[5n\27\\"
  local last_stream
  local streams = {}      -- the stream the library made for a source (the bytes of the picture)
  local prep_sg = Job.prepare
  Job.prepare = function(src, r, cb, o)
    return prep_sg(src, r, function(res, err)
      if res and res.frames and res.frames[1] then last_stream = res.frames[1].bytes; streams[src] = last_stream end
      return cb(res, err)
    end, o)
  end
  -- a picture of random pixels: its upload is as large as its canvas
  local function rnd_png(w, h, seed)
    math.randomseed(seed)
    return png(w, h, seed, function() return math.random(0, 0xFFFFFF) end)
  end
  -- a clean slate with the terminal that answers when told: the window at its start, the books empty
  local function base()
    fresh_state()
    Image.set_medium("direct")
    fx.one_window(false)
    term.dsr = false
    Image._mark_seen = true
    Image._ack_timeout_ms, Image._ack_lost_ms = 200, 30000
    Image._ui_changed("resume")
    up.win, up.epoch, up.after, up.dangling, up.gone, up.cur = 64 * 1024, 0, {}, {}, {}, nil
    if up.timer then pcall(up.timer.close, up.timer); up.timer = nil end
    last_stream = nil
    reset()
  end
  local function is_pace(w) return w == PACE_RAW or w == PACE_WRAP end
  local function is_data(w) return (w:sub(1, 3) == "\27_G" or w:sub(1, 7) == "\27Ptmux;") and not is_pace(w) end
  local function whole_chunks(s, wrapped)
    local pos, n = 1, #s
    while pos <= n do
      local a, b
      if wrapped then a, b = s:find("^\27Ptmux;\27\27_G[^\27]*\27\27\\\27\\", pos)
      else a, b = s:find("^\27_G[^\27]*\27\\", pos) end
      if not a then return false end
      pos = b + 1
    end
    return true
  end
  local function segments() local t = {} for _, w in ipairs(ui_out) do if is_data(w) and w:sub(1, 16) ~= "\27_Gm=0,q=2;\27\\" then t[#t + 1] = w end end return t end
  local function answers(k) for _ = 1, k do answer("\27[0n") end end
  -- the terminal answers every request as it comes, until the image is up (or `limit` answers)
  local function drive(key, limit)
    local n = 0
    while Image.image_state(key) ~= "up" and n < (limit or 600) do
      if #up.book > 0 then answer("\27[0n"); n = n + 1 else vim.wait(15) end
    end
    return n
  end
  local src_of = {}
  local function start(key, w, h, seed)
    src_of[key] = rnd_png(w, h, seed)
    Image.request(key, src_of[key], opts_for({ mime = "image/png", max_cols = 80 }))
    Image.sync_view()
    return wait(function() return up.cur ~= nil or #up.book > 0 end, 20000)
  end
  local function index_of(pred, from)
    for i = from or 1, #ui_out do if pred(ui_out[i]) then return i end end
  end

  -- SG1: raw, about a megabyte
  base()
  chk("SG1 a direct upload of about a megabyte starts", start("sg1", 580, 430, 7))
  local first = segments()[1]
  local win0 = up.win
  drive("sg1")
  local segs = segments()
  local bad, big, unpaced, between = 0, 0, 0, 0
  for k, w in ipairs(ui_out) do
    if is_data(w) then
      if not whole_chunks(w, false) then bad = bad + 1 end
      if #w > math.min(fx.ui_win[k], 65536) then big = big + 1 end
      if not (ui_out[k + 1] and ui_out[k + 1] == PACE_RAW) then unpaced = unpaced + 1 end
    elseif not (is_pace(w) or w == "\27[>q") then between = between + 1 end
  end
  chk("SG1a the stream is about a megabyte and goes in at least ten segments",
      last_stream ~= nil and #last_stream > 700000 and #segs >= 10, ("%s bytes, %d segments"):format(tostring(last_stream and #last_stream), #segs))
  chk("SG1b every segment is a whole number of chunks, each ESC _ G ... ESC \\", bad == 0 and #segs > 0, bad .. " not")
  chk("SG1c no segment is larger than 64 KB or than the window as it was when the segment was written (64 KB at the start)", big == 0 and #first <= win0 and win0 == 65536,
      ("%d larger, first %d, window %d"):format(big, #first, win0))
  chk("SG1d every segment is followed at once by a status request, and nothing else is written between them", unpaced == 0 and between == 0,
      ("%d unpaced, %d other writes"):format(unpaced, between))
  chk("SG1e the segments are the library's stream, in order, and the image is up", table.concat(segs) == last_stream and Image.image_state("sg1") == "up",
      tostring(Image.image_state("sg1")))
  answers(#up.book)
  chk("SG1f nothing is left open or waiting, and the terminal's answers to every request are taken", up.cur == nil and #up.after == 0 and #up.book == 0 and up.bytes == 0,
      tostring(up.cur) .. " " .. #up.after .. " " .. #up.book .. " " .. up.bytes)
  Image.release("sg1")

  -- SG2: inside tmux 3.5, 3.3 and 3.2 (wrapped chunks, each wrapped on its own, cut before the next ESC P; the request
  -- wrapped too, so that the terminal answers it and not tmux: measured on 3.2a, 3.3a and 3.5a in containers,
  -- tests/container/remote/tmux_versions.sh), and inside tmux 3.1 (the request raw: tmux answers it). A raw request
  -- follows each segment; a wrapped one follows the last segment of a round (what the room takes at once) and pays for
  -- the whole round, so the book never holds two wrapped requests: a focus that moves to another pane hands that pane
  -- at most one status answer (families.md F10).
  for _, ver in ipairs({ "3.5a", "3.3a", "3.2a", "3.1c" }) do
    base()
    local was_st = R.tmux.state
    R.tmux.state = vim.tbl_extend("force", was_st, { known = true, version = ver, pane_active = true, answers = true })
    Image._in_tmux = true
    local k2 = "sg2" .. ver
    local note_real, most_w = up.note_sent, 0
    up.note_sent = function(...)
      note_real(...)
      local w = 0
      for _, a in ipairs(up.book) do if a[4] then w = w + 1 end end
      most_w = math.max(most_w, w)
    end
    start(k2, 300, 220, 11)
    drive(k2)
    up.note_sent = note_real
    local wrapped_pace = ver ~= "3.1c"
    local bad2, unpaced2, n2, rounds2 = 0, 0, 0, 0
    for k, w in ipairs(ui_out) do
      if is_data(w) then
        n2 = n2 + 1
        if not whole_chunks(w, true) then bad2 = bad2 + 1 end
        local nxt = ui_out[k + 1]
        if nxt == (wrapped_pace and PACE_WRAP or PACE_RAW) then rounds2 = rounds2 + 1
        elseif not (wrapped_pace and nxt and is_data(nxt)) then unpaced2 = unpaced2 + 1 end
      end
    end
    if wrapped_pace then
      chk(("SG2 tmux %s: %d segments, each whole wrapped chunks cut before the next ESC P, in %d rounds, each round's last segment followed by one wrapped status request and none between"):format(
          ver, n2, rounds2), n2 >= 3 and bad2 == 0 and unpaced2 == 0 and rounds2 >= 2 and rounds2 < n2 and most_w == 1 and Image.image_state(k2) == "up",
          ("%d bad, %d unpaced, %d rounds of %d segments, at most %d wrapped in flight, %s"):format(bad2, unpaced2, rounds2, n2, most_w, tostring(Image.image_state(k2))))
    else
      chk(("SG2 tmux %s: %d segments, each whole wrapped chunks cut before the next ESC P, each followed by a raw status request"):format(ver, n2),
          n2 >= 3 and bad2 == 0 and unpaced2 == 0 and rounds2 == n2 and most_w == 0 and Image.image_state(k2) == "up",
          ("%d bad, %d unpaced, %d requests, %s"):format(bad2, unpaced2, rounds2, tostring(Image.image_state(k2))))
    end
    Image._in_tmux = false
    R.tmux.state = was_st
    Image.release(k2)
    answers(#up.book)
  end

  -- SG2c: with another pane of the window focused tmux gives the terminal's answer to that pane, so the request is raw
  base()
  do
    local was_st = R.tmux.state
    R.tmux.state = vim.tbl_extend("force", was_st, { known = true, version = "3.5a", pane_active = false, answers = false,
                                                      clients = { { key = "c1", termtype = "ghostty 1.3.1" } } })
    Image._in_tmux = true
    start("sg2c", 300, 220, 12)
    drive("sg2c")
    local wrapped_n, raw_n = 0, 0
    for _, w in ipairs(ui_out) do
      if w == PACE_WRAP then wrapped_n = wrapped_n + 1 elseif w == PACE_RAW then raw_n = raw_n + 1 end
    end
    chk("SG2c inside tmux 3.5 with another pane focused every request is the raw one (the terminal's answer would go to the focused pane)",
        wrapped_n == 0 and raw_n >= 3 and Image.image_state("sg2c") == "up", ("%d wrapped, %d raw, %s"):format(wrapped_n, raw_n, tostring(Image.image_state("sg2c"))))
    Image._in_tmux = false
    R.tmux.state = was_st
    Image.release("sg2c")
    answers(#up.book)
  end

  -- SG3: the window doubles when an answer comes within 100 ms and halves when it takes over 200 ms (never below 64 KB,
  -- never above 2 MB); a round of segments moves it once
  base()
  start("sg3", 300, 220, 13)
  chk("SG3 the window starts at 64 KB, and one segment is out", up.win == 65536 and #up.book == 1, ("%d, %d"):format(up.win, #up.book))
  answers(1)
  chk("SG3a an answer within 100 ms doubles it", up.win == 131072, tostring(up.win))
  local n_in = #up.book
  vim.wait(260)
  answers(1)
  chk("SG3b an answer that took over 200 ms halves it", n_in >= 1 and up.win == 65536, ("%d in flight, window %d"):format(n_in, up.win))
  Image.release("sg3")
  answers(#up.book)
  up.book, up.bytes, up.cur = {}, 0, nil
  up.sent, up.got, up.paid, up.epoch, up.uis = 0, 0, 0, 0, 1
  up.win = 2 * 1024 * 1024
  up.note_sent(1000); up.answer()
  chk("SG3c it stays at 2 MB when the answers are fast", up.win == 2 * 1024 * 1024, tostring(up.win))
  up.win = 65536
  up.note_sent(1000); vim.wait(260); up.answer()
  chk("SG3d it stays at 64 KB when the answers are slow", up.win == 65536, tostring(up.win))
  up.win = 65536
  up.note_sent(1000); up.note_sent(1000); up.note_sent(1000)
  up.answer(); up.answer(); up.answer()
  chk("SG3e three fast answers of one round move it once, to 128 KB", up.win == 131072, tostring(up.win))
  base()

  -- SG4: every other writer waits behind the open upload and goes after its last chunk, in the order it was asked
  do
    -- images that are up already, whose deletes and placements are asked while the upload is open
    for _, k in ipairs({ "sg4c", "sg4d" }) do Image.request(k, fresh(60, 40), opts_for({ mime = "image/png" })) end
    Image.sync_view()
    wait(function() return Image.image_state("sg4c") == "up" and Image.image_state("sg4d") == "up" end, 8000)
    J.config.image_renderer = "kitty"
    Image.request("sg4e", fresh(60, 40), opts_for({ mime = "image/png" }))
    Image.sync_view()
    wait(function() return Image.image_state("sg4e") == "up" end, 8000)
    J.config.image_renderer = "placeholder"
    -- (the images asked again for the renderer now chosen go up, and are read, before the writes are counted)
    Image.sync_view()
    vim.wait(400)
    drive("sg4c"); drive("sg4d"); drive("sg4e")
    for _ = 1, 40 do if #up.book > 0 then answer("\27[0n") else vim.wait(10) end end
    local id_c, id_d, id_e = Image._placements.sg4c.image_id, Image._placements.sg4d.image_id, Image._placements.sg4e.image_id
    reset()
    local n0 = #ui_out
    start("sg4", 300, 220, 17)
    local stream4 = streams[src_of.sg4]
    Image.request("sg4b", fresh(60, 40), opts_for({ mime = "image/png" }))     -- 1 another upload (upload_q)
    Image.sync_view()
    vim.wait(300)
    Image.release("sg4c")                                                       -- 2 kitty_clear_image
    Image.clear_visible_placements()                                            -- 3 kitty_clear_visible
    Image.set_medium(nil)                                                       -- 4 the medium question (probe_medium)
    Image._probe_ms = 400
    pcall(Image.probe_medium)
    pcall(function() Image._A.fence({ image_id = 4242, cols = 4, rows = 3, anim = {} }) end)   -- 5 the animation fence (A.fence)
    Image.invalidate_placements()                                               -- 6 kitty_place_virtual (reassert_virtual_placements)
    Image.reassert_virtual_placements()
    Image.force_replace("sg4e")                                                 -- 7 kitty_place (a direct placement)
    Image.place_at_screen_row("sg4e", 5, 7, 3, 10)
    local held_n, open_now = #up.after, up.cur ~= nil
    -- the question's time limit counts from when it is written, not from when it was asked: 500 ms later (the limit is
    -- 400 ms) it has not been written and the editor has not decided on silence
    vim.wait(500)
    local still_asking = fx.graphics() == nil
    -- what was written while it is open: only its own segments and requests
    local acc, between, last4 = 0, 0, nil
    local function scan(from)
      for k = from, #ui_out do
        local w = ui_out[k]
        if acc < #stream4 and stream4:sub(acc + 1, acc + #w) == w then acc = acc + #w; if acc == #stream4 then last4 = k end
        elseif not is_pace(w) and w ~= "\27[>q" and last4 == nil then between = between + 1 end
      end
    end
    scan(n0 + 1)
    chk("SG4 while the upload is open every other writer waits: nothing but its chunks and requests is written, and the seven writers are held",
        open_now and between == 0 and held_n >= 6, ("open %s, %d other writes, %d held"):format(tostring(open_now), between, held_n))
    -- the terminal reads on, and the upload ends
    local seen = #ui_out
    local guard = 0
    while (up.cur ~= nil or #up.book > 0 or #up.after > 0) and guard < 800 do
      -- (the scripted terminal answered the medium question's marker inside the write that asked it, so no answer follows
      -- to wake the upload; a real terminal's comes later and does)
      if #up.book > 0 then answer("\27[0n") else vim.wait(15); pcall(Image._catch_up) end
      guard = guard + 1
      scan(seen + 1); seen = #ui_out
    end
    local function after_last(pat) return index_of(function(w) return w:find(pat, 1, true) ~= nil end, (last4 or math.huge) + 1) end
    local order = {
      { "kitty_clear_image", ("a=d,d=I,i=%d"):format(id_c) },
      { "kitty_clear_visible", "a=d,d=a" },
      { "the medium question", "a=q" },
      { "the fence", "i=4242,p=1" },
      { "kitty_place_virtual", ("a=d,d=i,i=%d"):format(id_d) },
      { "kitty_place", ("a=p,i=%d,p=%d,c=10,r=3"):format(id_e, id_e) },
    }
    local prev, wrong = 0, {}
    for _, o in ipairs(order) do
      local i = after_last(o[2])
      if not i then wrong[#wrong + 1] = o[1] .. " never written"
      elseif i <= prev then wrong[#wrong + 1] = o[1] .. " out of order"
      else prev = i end
    end
    chk("SG4c a medium question that waited behind the upload is not given up for silence meanwhile (its limit counts from its write)",
        still_asking and fx.graphics() == true, ("asking after 500 ms %s, decided %s"):format(tostring(still_asking), tostring(fx.graphics())))
    Image._probe_ms = 1500
    chk("SG4a each is written after the last chunk of the upload, in the order it was asked (clear image, clear visible, medium question, fence, virtual placement, direct placement)",
        last4 ~= nil and #wrong == 0, table.concat(wrong, "; ") .. " (last chunk at " .. tostring(last4) .. ")")
    chk("SG4b the other upload (an upload_q entry) starts after the last chunk too, and the image is up",
        (after_last("a=t,f=32") ~= nil or after_last("a=t,") ~= nil) and wait(function()
          if Image.image_state("sg4b") ~= "up" and #up.book > 0 then answer("\27[0n") end
          return Image.image_state("sg4b") == "up"
        end, 10000))
    Image.set_medium("direct")
    for _, k in ipairs({ "sg4", "sg4b", "sg4d", "sg4e" }) do Image.release(k) end
    answers(#up.book)
  end

  -- SG5: a status answer pays the frames' book first (their requests were sent before the upload's, and answers come
  -- in order), then the upload's
  base()
  do
    Image.ensure_transmitted("sg5g", vim.base64.encode(fresh(40, 30)), function() end, { renderer = "placeholder" })
    wait(function() return Image.image_state("sg5g") == "up" end, 8000)
    drive("sg5g"); answers(#up.book)
    local p = Image._placements.sg5g
    pcall(Image.set_visible_probe, "sg5g", function() return true end)
    p.frames, p.delays = { string.rep("K", 1000), string.rep("K", 1000) }, { 60000, 60000 }
    Image.resume_animations()
    p.frame_idx, p.stale = 2, true
    Image._catch_up()
    local frames_book = ainfo().n
    up.win = 64 * 1024
    start("sg5", 300, 220, 19)
    local i0 = ainfo()
    answers(1)
    local i1 = ainfo()
    answers(1)
    local i2 = ainfo()
    chk("SG5 an answer pays the frames before the upload: with one frame request and one segment in flight the first answer takes the frame's (the window does not move), the second the segment's (it does)",
        frames_book == 1 and i0.n == 1 and i0.up.n == 1 and i1.n == 0 and i1.up.n == 1 and i1.up.win == i0.up.win and i2.up.win == 2 * i1.up.win,
        ("frame requests %d; before %d and %d segment(s); after one answer %d and %d; after two window %d -> %d -> %d"):format(
          frames_book, i0.n, i0.up.n, i1.n, i1.up.n, i0.up.win, i1.up.win, i2.up.win))
    chk("SG5a and no frame goes while the upload is open or its requests are unread", (function()
      local n = Image._frames_sent or 0
      p.frame_idx, p.stale = 1, true
      Image._catch_up()
      return (Image._frames_sent or 0) == n
    end)())
    drive("sg5")
    answers(#up.book)
    local n_after = Image._frames_sent or 0
    p.frame_idx, p.stale = 2, true
    Image._catch_up()
    chk("SG5b once the upload is over and read, the frame goes", (Image._frames_sent or 0) == n_after + 1, tostring((Image._frames_sent or 0) - n_after))
    Image.release("sg5"); Image.release("sg5g")
    answers(#up.book + 2)
  end

  -- SG6: each place where the transmission is cut off. What reaches the terminal first is the empty last chunk and the
  -- delete of the image's id, in one write, and the image goes up whole again later (the same stream, from its first
  -- chunk), where the terminal still takes writes.
  do
    local seed6 = 100
    local function open_big(key)
      base()
      seed6 = seed6 + 1
      start(key, 300, 220, seed6)
      local id = up.cur and up.cur.id
      return id, #ui_out, streams[src_of[key]]
    end
    local function close_for(id) if not id then return "(no upload is open)" end return ("\27_Gm=0,q=2;\27\\\27_Ga=d,d=I,i=%d,q=2\27\\"):format(id) end
    -- the first graphics write after index `i` (a status request is none)
    local function next_gfx(i)
      for k = (i or math.huge) + 1, #ui_out do
        local w = ui_out[k]
        if not is_pace(w) and (w:find("\27_G", 1, true) or w:find("\27Ptmux;", 1, true)) then return k, w end
      end
    end
    -- the upload that follows the cut: its segments from the first chunk on make the whole stream
    local function whole_again(from, stream)
      if not from or not stream then return false end
      local acc, started = "", false
      for k = from + 1, #ui_out do
        local w = ui_out[k]
        if not started and w:find("^\27_Ga=t,f=") then started = true end
        if started and not is_pace(w) and stream:sub(#acc + 1, #acc + #w) == w then acc = acc .. w end
      end
      return acc == stream
    end
    local function finish(key) drive(key, 800); answers(#up.book); end

    -- a. :detach while another terminal UI stays (UILeave)
    local id, i0, stream = open_big("sg6a")
    vim.api.nvim_exec_autocmds("UILeave", { group = "jupynvim_image_ui" })
    local k, w = next_gfx(i0)
    chk("SG6a UILeave: the close and the delete of the open image are the first graphics write", w == close_for(id) and up.cur == nil, tostring(w and w:sub(1, 60)))
    finish("sg6a")
    chk("SG6a2 and the image goes up whole again", Image.image_state("sg6a") == "up" and whole_again(k, stream))
    Image.release("sg6a"); answers(#up.book)

    -- b. :detach of the only UI (the writes are held), a terminal attaches (UIEnter): the close goes before anything
    id, i0, stream = open_big("sg6b")
    tty_ui = false
    vim.api.nvim_exec_autocmds("UILeave", { group = "jupynvim_image_ui" })
    tty_ui = true
    reset()
    term.shm, term.file = false, false              -- (the terminal that attaches reads neither: it is asked again, and the answer is direct)
    vim.api.nvim_exec_autocmds("UIEnter", { group = "jupynvim_image_ui" })
    k, w = next_gfx(0)
    chk("SG6b a UI that attaches after the only one left gets the close and the delete before any other graphics command", w == close_for(id), tostring(w and w:sub(1, 80)))
    wait(function() return Image.medium() ~= nil end, 5000)
    finish("sg6b")
    chk("SG6b2 and the image goes up whole again", Image.image_state("sg6b") == "up" and whole_again(k, stream))
    Image.release("sg6b"); answers(#up.book)

    -- c. CTRL-Z (VimSuspend): written before the writes are held, the shell gets a terminal with nothing open
    id, i0, stream = open_big("sg6c")
    vim.api.nvim_exec_autocmds("VimSuspend", { group = "jupynvim_image_ui" })
    k, w = next_gfx(i0)
    local held_after = Image._writes_held()
    chk("SG6c VimSuspend: the close and the delete are the first graphics write, before the writes are held", w == close_for(id) and held_after, tostring(w and w:sub(1, 60)))
    local n_susp = #ui_out
    vim.wait(100)
    chk("SG6c2 nothing more is written while suspended", next_gfx(n_susp) == nil)
    vim.api.nvim_exec_autocmds("VimResume", { group = "jupynvim_image_ui" })
    wait(function() return Image.image_state("sg6c") == "up" or #up.book > 0 end, 8000)
    finish("sg6c")
    chk("SG6c3 and after the resume the image goes up whole", Image.image_state("sg6c") == "up" and whole_again(k, stream))
    Image.release("sg6c"); answers(#up.book)

    -- d. the tmux pane hidden (the hold), a delete asked meanwhile, the pane shown again
    id, i0, stream = open_big("sg6d")
    Image.request("sg6d2", fresh(60, 40), opts_for({ mime = "image/png" }))
    Image.sync_view()
    wait(function() return Image.image_state("sg6d2") == "queued" or Image.image_state("sg6d2") == "up" end, 3000)
    Image._tmux_state({ hidden = true })
    local n_hid = #ui_out
    Image.release("sg6d2")                                -- held: a delete asked while hidden
    vim.wait(100)
    chk("SG6d the hold stops the upload: nothing more is written while the pane is hidden, and the open one is dropped", next_gfx(n_hid) == nil and up.cur == nil)
    Image._tmux_state({ hidden = false })
    k, w = next_gfx(n_hid)
    chk("SG6d2 when the pane is shown the close and the delete of the open image go first", w == close_for(id), tostring(w and w:sub(1, 80)))
    finish("sg6d")
    chk("SG6d3 and the image goes up whole again", Image.image_state("sg6d") == "up" and whole_again(k, stream))
    Image.release("sg6d"); answers(#up.book)

    -- e. :qa (VimLeavePre)
    id, i0, stream = open_big("sg6e")
    vim.api.nvim_exec_autocmds("VimLeavePre", { group = "jupynvim_image_ui" })
    k, w = next_gfx(i0)
    chk("SG6e VimLeavePre: the close and the delete are the first graphics write, and nothing else follows", w == close_for(id) and next_gfx(k) == nil and Image._leaving, tostring(w and w:sub(1, 60)))
    Image._leaving = false
    Image.release("sg6e")

    -- f. the image freed while its upload is open
    id, i0, stream = open_big("sg6f")
    Image.release("sg6f")
    k, w = next_gfx(i0)
    chk("SG6f the image freed: the close and the delete of its id are the first graphics write, and no chunk follows", w == close_for(id) and up.cur == nil
        and (function() for j = k + 1, #ui_out do if is_data(ui_out[j]) and ui_out[j]:find("m=1", 1, true) then return false end end return true end)(),
        tostring(w and w:sub(1, 60)))

    -- g. a terminal attaches (UIEnter) while the upload is open
    id, i0, stream = open_big("sg6g")
    term.shm, term.file = false, false
    vim.api.nvim_exec_autocmds("UIEnter", { group = "jupynvim_image_ui" })
    k, w = next_gfx(i0)
    chk("SG6g UIEnter: the close and the delete go first (the other terminals hold half of it)", w == close_for(id), tostring(w and w:sub(1, 80)))
    wait(function() return Image.medium() ~= nil end, 5000)
    finish("sg6g")
    chk("SG6g2 and the image goes up whole again", Image.image_state("sg6g") == "up" and whole_again(k, stream))
    Image.release("sg6g"); answers(#up.book)

    -- h. the images are cleared (clear_all)
    id, i0, stream = open_big("sg6h")
    Image.clear_all()
    k, w = next_gfx(i0)
    local k2, w2 = next_gfx(k)
    chk("SG6h clear_all: the close and the delete of the open image, then the clear of everything, and no chunk follows",
        w == close_for(id) and w2 and w2:find("a=d,d=A", 1, true) ~= nil, tostring(w and w:sub(1, 60)) .. " / " .. tostring(w2 and w2:sub(1, 40)))
    base()
  end

  -- SG7: the first segment waits for the marker when one is due, as the whole upload did
  base()
  Image._mark_seen = false
  Image._ui_changed("resume")
  term.xtv = false
  start("sg7", 300, 220, 29)
  local before = 0
  for _, w in ipairs(ui_out) do if is_data(w) then before = before + 1 end end
  local marks = count_out("\27[>q")
  vim.api.nvim_exec_autocmds("TermResponse", { data = { sequence = "\27P>|ghostty 1.3.1\27\\" } })
  chk("SG7 the first segment is written only after the marker is answered", before == 0 and marks >= 1 and wait(function() return count_out("\27_Ga=t,") >= 1 end, 5000),
      ("%d segments before, %d markers"):format(before, marks))
  term.xtv = nil
  Image.release("sg7")
  base()

  -- SG8: no answer for M._ack_lost_ms: the book is emptied and the upload goes on
  base()
  Image._ack_lost_ms = 300
  start("sg8", 300, 220, 31)
  local sent_before = #segments()
  local timeouts0 = Image._ack_timeouts or 0
  -- (no answer, no key, no event at all: the upload looks again by itself when the limit has passed)
  chk("SG8 with no answer for the lost limit the segments in flight are given up and the next goes, with nothing else to wake the upload",
      wait(function() return #segments() > sent_before end, 3000) and (Image._ack_timeouts or 0) > timeouts0,
      ("%d segments before, %d now, %d timeouts"):format(sent_before, #segments(), (Image._ack_timeouts or 0) - timeouts0))
  Image._ack_lost_ms = 30000
  drive("sg8")
  Image.release("sg8")
  base()

  -- SG10: a terminal that answers no status request (nothing behind a tmux pane, or one that ignores them): the request
  -- the terminal would answer is given up after M._ack_timeout_ms, the raw one (tmux answers that itself) goes next, and
  -- when that is not answered either the rest of the upload is written without requests, so a picture is not left at
  -- 64 KB for the lost limit
  do
    base()
    local was_st = R.tmux.state
    R.tmux.state = vim.tbl_extend("force", was_st, { known = true, version = "3.5a", pane_active = true, answers = true })
    Image._in_tmux = true
    Image._ack_timeout_ms = 300
    start("sg10", 300, 220, 41)
    local t0 = vim.uv.now()
    local ok10 = wait(function() return Image.image_state("sg10") == "up" end, 8000)
    local took = vim.uv.now() - t0
    local wrapped_n, raw_n = 0, 0
    for _, w in ipairs(ui_out) do
      if w == PACE_WRAP then wrapped_n = wrapped_n + 1 elseif w == PACE_RAW then raw_n = raw_n + 1 end
    end
    chk("SG10 with no answer to the wrapped request the upload goes on after M._ack_timeout_ms with the raw request, and with no request when that is not answered: it completes, in a few timeouts and not in the lost limit",
        ok10 and wrapped_n >= 1 and raw_n >= 1 and took < 3000 and up.cur == nil, ("up %s, %d wrapped, %d raw requests, %d ms"):format(tostring(ok10), wrapped_n, raw_n, took))
    Image.release("sg10")
    Image._in_tmux = false
    R.tmux.state = was_st
    -- inside tmux the answers of the terminal can stop coming (a popup or another pane has them): after one of them
    -- the next that is not answered in time is given up for the raw request too
    base()
    R.tmux.state = vim.tbl_extend("force", was_st, { known = true, version = "3.5a", pane_active = true, answers = true })
    Image._in_tmux = true
    Image._ack_timeout_ms = 300
    start("sg10c", 300, 220, 45)
    answers(1)
    local t2 = vim.uv.now()
    local ok10c = wait(function() return Image.image_state("sg10c") == "up" end, 8000)
    local wr, rw = 0, 0
    for _, w in ipairs(ui_out) do
      if w == PACE_WRAP then wr = wr + 1 elseif w == PACE_RAW then rw = rw + 1 end
    end
    chk("SG10c inside tmux, one wrapped request answered and the next not: after M._ack_timeout_ms the raw request goes and the upload completes, not at the lost limit",
        ok10c and wr >= 2 and rw >= 1 and vim.uv.now() - t2 < 3000, ("up %s, %d wrapped, %d raw, %d ms"):format(tostring(ok10c), wr, rw, vim.uv.now() - t2))
    Image.release("sg10c")
    Image._in_tmux = false
    R.tmux.state = was_st
    -- and outside tmux (the raw request is the first): unpaced after one timeout
    base()
    Image._ack_timeout_ms = 300
    start("sg10b", 300, 220, 43)
    local t1 = vim.uv.now()
    local ok10b = wait(function() return Image.image_state("sg10b") == "up" end, 8000)
    chk("SG10b outside tmux, no answer to the raw request: after one M._ack_timeout_ms the rest goes whole", ok10b and vim.uv.now() - t1 < 2500 and #segments() >= 2,
        ("up %s, %d ms, %d segments"):format(tostring(ok10b), vim.uv.now() - t1, #segments()))
    Image.release("sg10b")
    Image._ack_timeout_ms = 3000
    base()
  end

  -- SG11: inside tmux the focus moves to another pane of the window while an upload's wrapped request is in flight
  -- (families.md F10): tmux hands the terminal's answer to that pane, and image_tmux tells the editor (M._tmux_answers).
  -- The wrapped request is paid as lost at once (R.up.lose_wrapped) and the upload goes on with raw requests, which tmux
  -- answers itself: within M._ack_timeout_ms, not after the lost limit, and without the raw request for the rest of the
  -- session (up.raw stays off). When the focus comes back the next request is wrapped again, and the upload does not wait.
  do
    base()
    local was_st = R.tmux.state
    R.tmux.state = vim.tbl_extend("force", was_st, { known = true, version = "3.5a", pane_active = true, answers = true,
                                                      clients = { { key = "c1", termtype = "ghostty 1.3.1" } } })
    Image._in_tmux = true
    Image._ack_timeout_ms, Image._ack_lost_ms = 3000, 30000
    local function count(want, from)
      local n = 0
      for k = from or 1, #ui_out do if ui_out[k] == want then n = n + 1 end end
      return n
    end
    chk("SG11 a direct upload of about a megabyte starts inside tmux 3.5a", start("sg11", 580, 430, 47))
    answers(1)
    -- the second round: two segments or more (a window of 128 KB) and one wrapped request after them
    local in_flight = wait(function() return #up.book == 1 and up.book[1][4] == true end, 3000)
    local segs_before = #segments()
    local wrapped_before = count(PACE_WRAP)
    chk("SG11a the second round is out: one wrapped request in flight for its two segments or more (what a focus change can hand another pane)",
        in_flight and segs_before >= 3 and wrapped_before == 2 and count(PACE_RAW) == 0,
        ("in flight %s, %d segments, %d wrapped, %d raw"):format(tostring(in_flight), segs_before, wrapped_before, count(PACE_RAW)))
    -- the focus moves to another pane
    local mark = #ui_out
    local t0 = vim.uv.now()
    R.tmux.state = vim.tbl_extend("force", R.tmux.state, { answers = false, pane_active = false })
    Image._tmux_answers(false)
    local raw_at
    local ok11 = wait(function()
      if not raw_at and count(PACE_RAW, mark + 1) > 0 then raw_at = vim.uv.now() - t0 end
      -- (tmux answers the raw requests itself; the terminal's answer to the wrapped one went to the other pane)
      if #up.book > 0 and not up.book[1][4] then answer("\27[0n") end
      return Image.image_state("sg11") == "up"
    end, 6000)
    chk("SG11b the focus moves: the next segments go with raw requests within M._ack_timeout_ms (not after the lost limit), and the upload completes",
        ok11 and raw_at ~= nil and raw_at < Image._ack_timeout_ms and count(PACE_WRAP, mark + 1) == 0,
        ("up %s, first raw request %s ms after the focus moved, %d wrapped after it"):format(tostring(ok11), tostring(raw_at), count(PACE_WRAP, mark + 1)))
    -- (tmux answers the raw requests still in flight)
    local left = #up.book
    for _ = 1, left do answer("\27[0n") end
    chk("SG11c the raw request is for the time the answers go elsewhere: up.raw stays off, and tmux's answers to the raw requests pay the book",
        up.raw == false and #up.book == 0 and up.bytes == 0, ("raw %s, %d in the book (%d before tmux answered), %d bytes"):format(tostring(up.raw), #up.book, left, up.bytes))
    -- the focus comes back: the next upload's requests are wrapped and it goes up without a wait
    R.tmux.state = vim.tbl_extend("force", R.tmux.state, { answers = true, pane_active = true })
    Image._tmux_answers(true)
    local mark2 = #ui_out
    local t2 = vim.uv.now()
    start("sg11b", 300, 220, 48)
    drive("sg11b")
    chk("SG11d the focus is back: the next upload's requests are wrapped again and it is up at once (no wait for the lost limit)",
        Image.image_state("sg11b") == "up" and count(PACE_WRAP, mark2 + 1) >= 1 and count(PACE_RAW, mark2 + 1) == 0 and vim.uv.now() - t2 < 5000,
        ("%s, %d wrapped, %d raw, %d ms"):format(tostring(Image.image_state("sg11b")), count(PACE_WRAP, mark2 + 1), count(PACE_RAW, mark2 + 1), vim.uv.now() - t2))
    Image.release("sg11")
    Image.release("sg11b")
    answers(#up.book)
    Image._in_tmux = false
    R.tmux.state = was_st
    base()
  end

  -- SG9: Neovim 0.11 has no nvim_ui_send: segments of 16 KB, one for each turn of the main loop, no status request
  do
    base()
    local ui_send_real = vim.api.nvim_ui_send
    local sent = {}
    local chan_real = vim.api.nvim_chan_send
    local job = { img = { image_id = 77, names = nil }, direct = true }
    local stream = rnd_png(100, 100, 3)  -- (any bytes: the stream is made of chunks of a known shape)
    local chunks = {}
    for i = 1, 20 do chunks[i] = (i == 1 and "\27_Ga=t,f=32,s=1,v=1,o=z,i=77,q=2,m=1;" or "\27_Gm=1,q=2;") .. string.rep("A", 4096) .. "\27\\" end
    chunks[20] = "\27_Gm=0,q=2;" .. string.rep("A", 100) .. "\27\\"
    local bytes = table.concat(chunks)
    vim.api.nvim_ui_send = nil
    vim.api.nvim_chan_send = function(_, s) sent[#sent + 1] = s; return #s end
    local ok, res = pcall(function()
      local turns, r = 0, nil
      r = up.send_slow(job.img, bytes, job)
      local first_turn = #sent
      local r2 = up.send_slow(job.img, bytes, job)      -- the same turn: nothing
      local same_turn = #sent
      for _ = 1, 40 do
        if r == true then break end
        vim.wait(20)
        turns = turns + 1
        r = up.send_slow(job.img, bytes, job)
      end
      return { first = first_turn, same = same_turn, r2 = r2, r = r, turns = turns }
    end)
    vim.api.nvim_ui_send = ui_send_real
    vim.api.nvim_chan_send = chan_real
    local small, whole_ok = true, true
    for _, w in ipairs(sent) do
      if #w > 16 * 1024 + 4200 then small = false end
      if not whole_chunks(w, false) then whole_ok = false end
    end
    chk("SG9 without nvim_ui_send an upload goes in segments of at most 16 KB (whole chunks), one a turn, and no status request",
        ok and res.first == 1 and res.same == 1 and res.r2 == nil and res.r == true and #sent >= 5 and small and whole_ok and table.concat(sent) == bytes
          and not table.concat(sent):find("\27[5n", 1, true) and up.cur == nil,
        ok and ("first turn %d writes, same turn %d, %d segments, small %s, whole %s, result %s"):format(res.first, res.same, #sent, tostring(small), tostring(whole_ok), tostring(res.r)) or tostring(res))
    base()
  end

  -- ══ TF. inside tmux the terminal is asked only while its answers come to this pane (D8; families.md F10) ═
  -- tmux hands the outer terminal's answer to a wrapped a=q or a wrapped DSR to the active pane of the window, and never to
  -- the pane that asked while another pane is active (that pane reads it as typed text). The scripted tmux state says whether
  -- they come here (R.tmux.state.answers, what image_tmux.answers_of makes of tmux's state): with a sibling in focus nothing
  -- is asked and a stand-in decision is taken (direct transmission when tmux names a Ghostty or kitty client, text
  -- otherwise); the question follows when the pane gets the focus, and its verdict replaces the stand-in, changing only the
  -- medium of later uploads when graphics stays (nothing drawn or sent again: B6).
  do
    local TFK = fx.plain({ TERM = "xterm-kitty", KITTY_WINDOW_ID = "1" })
    local events, refreshes = {}, 0
    local ev_group = vim.api.nvim_create_augroup("tf_events", { clear = true })
    vim.api.nvim_create_autocmd("User", { group = ev_group, pattern = "JupynvimGraphics", callback = function(ev) events[#events + 1] = vim.deepcopy(ev.data) end })
    local real_refresh = Image._refresh_all
    Image._refresh_all = function(...) refreshes = refreshes + 1; return real_refresh(...) end
    local was_st = R.tmux.state
    local back = function() end
    local function G() return fx.graphics() end
    local function why() return Image.why and Image.why() or "no Image.why" end
    local function asks() return Image._probe_asks or 0 end
    local function tf_up(key) return wait(function() return Image.image_state(key) == "up" end, 10000) end
    local function tf_ask(key, seed)
      Image.request(key, rnd_png(300, 220, seed), opts_for({ mime = "image/png", max_cols = 80 }))
      Image.sync_view()
    end
    -- the state tmux told the editor: one client for each name (one that names nothing for none), and whether the answers
    -- come to this pane; the names are the identity
    local function tf_tmux(names, answers)
      local clients = {}
      for i, n in ipairs(names) do clients[i] = { key = "c" .. i, termtype = n } end
      if #clients == 0 then clients[1] = { key = "c1", termtype = "" } end
      R.tmux.state = { known = true, version = "3.5a", passthrough = "on", clients = clients, names = names, unnamed = #names == 0 and 1 or 0,
                       wac = 1, zoomed = false, pane_active = answers, in_mode = false, window_active = true, hidden = false,
                       visible = true, answers = answers }
      Image._set_client_names(names)
    end
    -- image_tmux's _apply at a change of who is answered (the tree before this feature has no such call: the checks fail
    -- one by one and the spec still ends with its completion line)
    local function tf_answers(on)
      R.tmux.state = vim.tbl_extend("force", R.tmux.state, { answers = on, pane_active = on })
      if Image._tmux_answers then Image._tmux_answers(on) end
    end
    local function tf_base(names, answers, env)
      base()
      Image.set_medium(nil)
      term.dsr = nil
      back()
      back = fx.env(env or fx.plain())
      Image._in_tmux = true
      tf_tmux(names, answers)
      events, refreshes = {}, 0
      Image._probe_asks = 0
      reset()
    end
    local function tf_end()
      back(); back = function() end
      Image._in_tmux = false
      Image._set_client_names(nil)
      R.tmux.state = was_st
      Image._apc_answers = vim.api.nvim_ui_send ~= nil
      term.dsr, term.shm, term.file, term.refuse_d = false, true, true, nil
      Image._probe_ms = 1500
    end

    -- TF1: Neovim 0.12, the clients are Ghostty, a sibling pane has the focus: the first image request asks nothing
    tf_base({ "ghostty 1.3.1" }, false)
    tf_ask("tf1", 61)
    local up1 = tf_up("tf1")
    chk("TF1 a sibling pane has the focus: the first image request writes no question (its answer would go to the sibling)",
        count_out("a=q") == 0 and asks() == 0 and #term.queries == 0, ("%d a=q, %d questions"):format(count_out("a=q"), asks()))
    chk("TF1a and the images are pixels by direct transmission at once: graphics true, the medium direct, the reason names the focus",
        G() == true and Image.medium() == "direct" and why():find("another pane has the focus", 1, true) ~= nil,
        tostring(G()) .. " " .. tostring(Image.medium()) .. " " .. why())
    chk("TF1b the picture goes up direct (zlib chunks), and nothing of the three questions is written",
        up1 and count_out("o=z") >= 1 and count_out("t=s") == 0 and count_out("t=t") == 0, tostring(up1) .. " " .. count_out("o=z"))
    chk("TF1c the stand-in is told once: User JupynvimGraphics with graphics true and medium direct",
        #events == 1 and events[1].graphics == true and events[1].medium == "direct", vim.inspect(events))

    -- TF3: the focus comes to the editor's pane: the question is written, once; the verdict changes only the medium
    reset()
    local ev0, rf0 = #events, refreshes
    tf_answers(true)
    chk("TF3 the focus comes: the question is written once, three a=q in one write (shared memory, a file, direct)",
        count_out("a=q") == 1 and #term.queries == 3 and term.qmedia[1] == "s" and term.qmedia[2] == "t" and term.qmedia[3] == "d" and asks() == 1,
        ("%d writes, %d queries, %d asks"):format(count_out("a=q"), #term.queries, asks()))
    chk("TF3a a Ghostty that reads shared memory: the medium is shm, graphics stays true, nothing stands in any more",
        wait(function() return Image.medium() == "shm" end, 3000) and G() == true and R.provisional == nil and R.ask_owed == nil,
        tostring(Image.medium()) .. " " .. tostring(R.provisional) .. " " .. tostring(R.ask_owed))
    vim.wait(150)
    chk("TF3b it changed only the medium: no User JupynvimGraphics, no notebook drawn again, the picture is not uploaded again",
        #events == ev0 and refreshes == rf0 and count_out("a=t") == 0 and Image.image_state("tf1") == "up",
        ("%d events, %d refreshes, %d a=t, %s"):format(#events - ev0, refreshes - rf0, count_out("a=t"), tostring(Image.image_state("tf1"))))
    reset()
    tf_ask("tf3c", 62)
    chk("TF3c the next picture goes up by shared memory", tf_up("tf3c") and count_out("t=s") >= 1 and count_out("o=z") == 0, tostring(count_out("t=s")))
    chk("TF3d and the question is not asked again", #term.queries == 3 and asks() == 1)
    Image.release("tf1"); Image.release("tf3c")
    tf_end()

    -- TF2: no client names its terminal and the environment has no marker: nothing is asked, text mode
    tf_base({}, false)
    Image._probe_ms = 150
    tf_ask("tf2", 63)
    -- (a client that has attached and not told its terminal's name yet: the name is on its way, so the decision waits for it,
    -- at most the limit of a question, with the boxes reserved and nothing drawn)
    chk("TF2w the client has no name yet: nothing is decided at once (the boxes are reserved), nothing is written, the question is owed",
        G() == nil and count_out("a=q") == 0 and R.ask_owed == true and R.provisional == nil and #events == 0,
        ("%s, %d a=q, %s, %d events"):format(tostring(G()), count_out("a=q"), tostring(R.ask_owed), #events))
    chk("TF2x and when the limit passes with no name: text", wait(function() return G() == false end, 3000), tostring(G()))
    local up2 = tf_up("tf2")
    chk("TF2 no name and no marker with a sibling focused: no question, text mode, no medium",
        count_out("a=q") == 0 and asks() == 0 and G() == false and Image.medium() == nil and why():find("text mode until the terminal can be asked", 1, true) ~= nil,
        ("%d a=q, %s, %s, %s"):format(count_out("a=q"), tostring(G()), tostring(Image.medium()), why()))
    -- (the picture asked for before the decision is drawn again by the notebook that asked: _refresh_all; one asked after it is text at once)
    tf_ask("tf2b", 64)
    chk("TF2a a picture asked for now is half blocks: no transmission at all", tf_up("tf2b") and count_out("a=t") == 0 and Image.renderer() == "text", tostring(up2))
    Image.release("tf2b")
    chk("TF2b the stand-in is told once: graphics false", #events == 1 and events[1].graphics == false, vim.inspect(events))
    Image.release("tf2")
    tf_end()

    -- TF4: after TF2 the pane gets the focus, the terminal turns out to be a kitty by the environment and confirms direct
    -- transmission: pixels, and every notebook is drawn again
    tf_base({}, false)
    Image._probe_ms = 150
    tf_ask("tf4", 64)
    tf_up("tf4")
    back(); back = fx.env(TFK)
    term.shm, term.file = false, false
    rf0 = refreshes
    tf_answers(true)
    chk("TF4 the focus comes: the question is written once", count_out("a=q") == 1 and #term.queries == 3, ("%d a=q, %d queries"):format(count_out("a=q"), #term.queries))
    chk("TF4a direct confirmed: graphics true, the medium direct, nothing stands in any more",
        wait(function() return G() == true end, 3000) and Image.medium() == "direct" and R.provisional == nil and R.ask_owed == nil,
        tostring(G()) .. " " .. tostring(Image.medium()))
    chk("TF4b text mode turned to pixels: every notebook is drawn again, and the event says graphics true, direct",
        refreshes > rf0 and events[#events] and events[#events].graphics == true and events[#events].medium == "direct", ("%d refreshes, %s"):format(refreshes - rf0, vim.inspect(events)))
    Image.release("tf4")
    tf_end()

    -- TF4c: a confirmed step while no client has named its terminal decides nothing until the name comes
    tf_base({}, false)
    Image._probe_ms = 150
    tf_ask("tf4c", 65)
    tf_up("tf4c")
    tf_answers(true)
    chk("TF4c the question is asked, a confirmed step and no name: still the stand-in (text)", count_out("a=q") == 1 and G() == false and R.provisional == true,
        tostring(G()) .. " " .. tostring(R.provisional))
    Image._set_client_names({ "ghostty 1.3.1" })
    chk("TF4d the client's name comes: Ghostty, graphics true, the medium shared memory, nothing stands in",
        wait(function() return G() == true and Image.medium() == "shm" end, 3000) and R.provisional == nil and R.ask_owed == nil,
        tostring(G()) .. " " .. tostring(Image.medium()))
    Image.release("tf4c")
    tf_end()

    -- TF5: an upload is open when the focus comes: the question is not queued behind it, it follows the close, once
    tf_base({ "ghostty 1.3.1" }, false)
    term.dsr = false
    local started5 = start("tf5", 580, 430, 66)
    chk("TF5 an upload of the stand-in is open and nothing was asked", started5 and up.cur ~= nil and Image.medium() == "direct" and count_out("a=q") == 0 and R.ask_owed == true,
        ("%s, open %s, %s"):format(tostring(started5), tostring(up.cur ~= nil), tostring(R.ask_owed)))
    tf_answers(true)
    chk("TF5a the answers come here with the upload open: no question is written or queued behind it (the focus can move before the queue goes)",
        count_out("a=q") == 0 and #up.after == 0 and up.cur ~= nil and R.ask_owed == true and asks() == 0, ("%d a=q, %d after, %d asks"):format(count_out("a=q"), #up.after, asks()))
    drive("tf5")
    chk("TF5b the upload closes: the owed question is written once", wait(function() return count_out("a=q") == 1 end, 3000) and #term.queries == 3 and asks() == 1 and R.ask_owed == nil,
        ("%d a=q, %d queries, %d asks, %s"):format(count_out("a=q"), #term.queries, asks(), tostring(R.ask_owed)))
    chk("TF5c and its verdict is the medium of later uploads: shared memory, graphics true", wait(function() return Image.medium() == "shm" end, 3000) and G() == true)
    Image.release("tf5")
    tf_end()

    -- TF5d: the answers go away again before the upload closes: no question then, still owed; one when they come back
    tf_base({ "ghostty 1.3.1" }, false)
    term.dsr = false
    start("tf5d", 580, 430, 67)
    tf_answers(true)
    tf_answers(false)
    drive("tf5d")
    chk("TF5d the answers went away while the upload was open: when it closes no question is written, and it is still owed",
        Image.image_state("tf5d") == "up" and count_out("a=q") == 0 and R.ask_owed == true and R.provisional == true and Image.medium() == "direct",
        ("%s, %d a=q, %s"):format(tostring(Image.image_state("tf5d")), count_out("a=q"), tostring(R.ask_owed)))
    tf_answers(true)
    chk("TF5e they come back: the question is written once", count_out("a=q") == 1 and #term.queries == 3 and asks() == 1, ("%d a=q, %d queries"):format(count_out("a=q"), #term.queries))
    Image.release("tf5d")
    tf_end()

    -- TF6: the animation fence is a request for an answer: written only while the answers come here
    tf_base({ "ghostty 1.3.1" }, false)
    reset()
    local f0 = Image._fences or 0
    Image._A.fence({ image_id = 4242, cols = 4, rows = 3, anim = {} })
    chk("TF6 a sibling pane has the focus: the animation fence writes nothing", #ui_out == 0 and (Image._fences or 0) == f0 and Image._A.fq.cur == nil,
        ("%d writes"):format(#ui_out))
    tf_answers(true)
    reset()
    Image._A.fence({ image_id = 4242, cols = 4, rows = 3, anim = {} })
    chk("TF6a the answers come here: the fence's two escapes (the placement with q=1 and the query), each wrapped for tmux",
        #ui_out == 2 and ui_out[1]:find("i=4242,p=1", 1, true) and ui_out[2]:find("a=q", 1, true) and ui_out[1]:sub(1, 7) == "\27Ptmux;" and ui_out[2]:sub(1, 7) == "\27Ptmux;"
          and (Image._fences or 0) == f0 + 1, ("%d writes"):format(#ui_out))
    tf_end()

    -- TF7: the wrapped pace request goes only where the answers come: not with the pane the active one of a window nobody shows
    do
      local st = { known = true, version = "3.5a", clients = { { key = "c1", termtype = "ghostty 1.3.1" } }, names = { "ghostty 1.3.1" }, unnamed = 0,
                   wac = 0, window_active = false, zoomed = false, pane_active = true, in_mode = false }
      st.answers = R.tmux.answers_of and R.tmux.answers_of(st)
      Image._in_tmux = true
      R.tmux.state = st
      local w0 = up.wrap_pace()
      st.wac, st.window_active = 1, true
      st.answers = R.tmux.answers_of and R.tmux.answers_of(st)
      local w1 = up.wrap_pace()
      st.in_mode = true
      st.answers = R.tmux.answers_of and R.tmux.answers_of(st)
      local w2 = up.wrap_pace()
      st.in_mode, st.pane_active = false, false
      st.answers = R.tmux.answers_of and R.tmux.answers_of(st)
      local w3 = up.wrap_pace()
      chk("TF7 the request is wrapped only while the answers come here: not with the window not shown (pane_active, wac 0), not in copy mode, not with a sibling active; wrapped when they do",
          w0 == false and w1 == true and w2 == false and w3 == false, ("%s %s %s %s"):format(tostring(w0), tostring(w1), tostring(w2), tostring(w3)))
      tf_end()
    end

    -- TF8: Neovim 0.11 asks with q=2, so nothing is answered, to the sibling or anyone: asked as before
    tf_base({ "ghostty 1.3.1" }, false)
    Image._apc_answers = false
    tf_ask("tf8", 68)
    chk("TF8 Neovim 0.11 with a sibling focused asks as it did: the three questions, quiet (q=2), no stand-in",
        count_out("a=q") == 1 and #term.queries == 3 and term.qquiet[1] and term.qquiet[2] and term.qquiet[3] and asks() == 1 and R.provisional == nil and R.ask_owed == nil,
        ("%d a=q, %d queries, %d asks, %s"):format(count_out("a=q"), #term.queries, asks(), tostring(R.provisional)))
    chk("TF8a and its verdict comes as on any terminal", wait(function() return Image.medium() == "shm" end, 3000) and G() == true, tostring(Image.medium()))
    Image.release("tf8")
    tf_end()

    -- TF9: a terminal attaches (a reattach) while a sibling has the focus: decided again without a question
    tf_base({ "ghostty 1.3.1" }, false)
    tf_ask("tf9", 69)
    tf_up("tf9")
    reset()
    Image._probe_asks = 0
    Image._ui_enter()
    chk("TF9 a terminal attaches with a sibling focused: the decision is taken again (direct, a stand-in) and no question is written",
        count_out("a=q") == 0 and asks() == 0 and G() == true and Image.medium() == "direct" and R.provisional == true and R.ask_owed == true,
        ("%d a=q, %d asks, %s, %s, %s"):format(count_out("a=q"), asks(), tostring(G()), tostring(Image.medium()), tostring(R.provisional)))
    tf_answers(true)
    chk("TF9a the focus comes to the editor's pane: the question is written once", count_out("a=q") == 1 and asks() == 1 and #term.queries == 3,
        ("%d a=q, %d asks"):format(count_out("a=q"), asks()))
    Image.release("tf9")
    tf_end()

    -- TF9b: the stand-in is text (no name yet, the limit passed) when a terminal attaches: nothing of the old stand-in is left, the
    -- decision waits for the new terminal's name again and is text at its limit
    tf_base({}, false)
    Image._probe_ms = 150
    tf_ask("tf9b", 78)
    tf_up("tf9b")
    chk("TF9b setup: the stand-in is text", G() == false and R.provisional == true)
    reset()
    Image._ui_enter()
    chk("TF9b a terminal attaches while the stand-in is text: it is not kept (nothing decided, nothing asked), and the new terminal's name is waited for",
        G() == nil and R.provisional == nil and count_out("a=q") == 0, ("%s %s %d a=q"):format(tostring(G()), tostring(R.provisional), count_out("a=q")))
    chk("TF9c and when its limit passes with no name: text again", wait(function() return G() == false end, 3000) and R.provisional == true and count_out("a=q") == 0, tostring(G()))
    Image.release("tf9b")
    tf_end()

    -- TF10: the stand-in was direct and every step is refused: text, and no medium is left over from the stand-in
    tf_base({ "ghostty 1.3.1" }, false)
    tf_ask("tf10", 70)
    tf_up("tf10")
    term.shm, term.file, term.refuse_d = false, false, true
    rf0 = refreshes
    tf_answers(true)
    chk("TF10 the terminal refuses all three: text mode, no medium (the stand-in's direct is not left), notebooks drawn again, the event says graphics false",
        wait(function() return G() == false end, 3000) and Image.medium() == nil and refreshes > rf0 and events[#events] and events[#events].graphics == false and R.provisional == nil,
        ("%s %s %d refreshes %s"):format(tostring(G()), tostring(Image.medium()), refreshes - rf0, vim.inspect(events[#events])))
    Image.release("tf10")
    tf_end()

    -- TF11: tmux cannot be asked (no answer, no pane to name): nothing says another pane has the focus, so it is asked as before
    tf_base({ "ghostty 1.3.1" }, true)
    R.tmux.state = { known = false, passthrough = "", clients = {}, names = {}, visible = true, hidden = false }
    tf_ask("tf11", 71)
    chk("TF11 the state of tmux unknown (it cannot be asked): the question is written as before, and answered",
        count_out("a=q") == 1 and wait(function() return Image.medium() == "shm" end, 3000) and G() == true and R.provisional == nil,
        ("%d a=q, %s"):format(count_out("a=q"), tostring(Image.medium())))
    Image.release("tf11")
    tf_end()

    -- TF12: no client is attached: no terminal answers and none can be handed to another pane, so what asks is written as it
    -- always was (an editor under a relay inside a tmux pane, with no client, is asked and answered on its own terminal)
    tf_base({ "ghostty 1.3.1" }, false)
    R.tmux.state = vim.tbl_extend("force", R.tmux.state, { clients = {}, names = {}, answers = false, pane_active = true })
    tf_ask("tf12", 72)
    chk("TF12 no client attached: the question is written, three a=q, and its answer is the verdict (no stand-in)",
        count_out("a=q") == 1 and wait(function() return Image.medium() == "shm" end, 3000) and G() == true and R.provisional == nil and R.ask_owed == nil,
        ("%d a=q, %s, %s"):format(count_out("a=q"), tostring(Image.medium()), tostring(R.provisional)))
    chk("TF12a and the pace request is wrapped as before (tmux 3.5)", (function() Image._in_tmux = true; return up.wrap_pace() end)() == true)
    Image.release("tf12")
    tf_end()

    -- TF13: the stand-in is text (no client has named its terminal yet), then a name arrives while the sibling still has the
    -- focus: decided again from the name, direct, and still no question
    tf_base({}, false)
    Image._probe_ms = 150
    tf_ask("tf13", 73)
    tf_up("tf13")
    local ev13 = #events
    tf_tmux({ "ghostty 1.3.1" }, false)
    chk("TF13 a Ghostty client is named while a sibling has the focus: the stand-in is taken again from the name (direct), no question is written",
        wait(function() return G() == true end, 3000) and Image.medium() == "direct" and R.provisional == true and R.ask_owed == true and count_out("a=q") == 0 and asks() == 0,
        ("%s, %s, %s, %s, %d a=q"):format(tostring(G()), tostring(Image.medium()), tostring(R.provisional), tostring(R.ask_owed), count_out("a=q")))
    chk("TF13a and its event says graphics true", #events > ev13 and events[#events].graphics == true and events[#events].medium == "direct", vim.inspect(events[#events]))
    tf_answers(true)
    chk("TF13b the focus comes: the question is written once", count_out("a=q") == 1 and #term.queries == 3, ("%d a=q"):format(count_out("a=q")))
    Image.release("tf13")
    tf_end()

    -- TF13c: the name that arrives is another terminal's: text, and nothing is owed (there is no one to ask)
    tf_base({}, false)
    Image._probe_ms = 150
    tf_ask("tf13c", 74)
    tf_up("tf13c")
    tf_tmux({ "iTerm2 3.5.0" }, false)
    chk("TF13c an iTerm2 client is named while a sibling has the focus: text mode, nothing stands in or is owed",
        G() == false and R.provisional == nil and R.ask_owed == nil and count_out("a=q") == 0, ("%s %s %s"):format(tostring(G()), tostring(R.provisional), tostring(R.ask_owed)))
    tf_answers(true)
    chk("TF13d and the focus coming asks nothing", count_out("a=q") == 0 and asks() == 0)
    Image.release("tf13c")
    tf_end()

    -- TF16: the name comes while the decision waits for it (a client that has just attached): direct at once, text never
    tf_base({}, false)
    tf_ask("tf16", 77)
    chk("TF16 the client has no name yet: nothing is decided", G() == nil and R.ask_owed == true and #events == 0, tostring(G()))
    local syncs16, real_sync = 0, Image._sync_soon
    Image._sync_soon = function(...) syncs16 = syncs16 + 1; return real_sync(...) end
    tf_tmux({ "ghostty 1.3.1" }, false)
    Image._sync_soon = real_sync
    chk("TF16s the name asks for a sync at once (the decision that waited for it is taken by it, not by a timer or another event)", syncs16 >= 1, tostring(syncs16))
    chk("TF16a its name arrives: direct transmission at once (well before the limit of 1500 ms), a stand-in, no question, and text mode was never decided",
        wait(function() return G() == true end, 600) and Image.medium() == "direct" and R.provisional == true and count_out("a=q") == 0 and asks() == 0
          and #events == 1 and events[1].graphics == true, ("%s %s %d a=q %s"):format(tostring(G()), tostring(Image.medium()), count_out("a=q"), vim.inspect(events)))
    chk("TF16b the picture goes up direct", tf_up("tf16") and count_out("o=z") >= 1)
    Image.release("tf16")
    tf_end()

    -- TF14: a medium taken by hand while the question is owed: nothing is owed any more
    tf_base({ "ghostty 1.3.1" }, false)
    tf_ask("tf14", 75)
    tf_up("tf14")
    Image.set_medium("direct")
    tf_answers(true)
    chk("TF14 a medium set by hand ends what stood in and what was owed: the focus coming asks nothing", count_out("a=q") == 0 and asks() == 0 and R.provisional == nil and R.ask_owed == nil,
        ("%d a=q, %s, %s"):format(count_out("a=q"), tostring(R.provisional), tostring(R.ask_owed)))
    Image.release("tf14")
    tf_end()

    -- TF15: the editor is suspended when the focus comes: the question stays owed (the writes are held) and is written when it
    -- is resumed (the UI change closes nothing and flushes what waits: R.up.cut, which asks it)
    tf_base({ "ghostty 1.3.1" }, false)
    tf_ask("tf15", 76)
    tf_up("tf15")
    Image._suspended = true
    Image._ui_changed("suspend")
    tf_answers(true)
    chk("TF15 the focus comes while the editor is suspended: nothing is written, the question is still owed", count_out("a=q") == 0 and R.ask_owed == true and asks() == 0,
        ("%d a=q, %s"):format(count_out("a=q"), tostring(R.ask_owed)))
    Image._suspended = false
    Image._ui_changed("resume")
    chk("TF15a it is resumed: the question is written once", wait(function() return count_out("a=q") == 1 end, 3000) and #term.queries == 3 and R.ask_owed == nil,
        ("%d a=q, %s"):format(count_out("a=q"), tostring(R.ask_owed)))
    Image.release("tf15")
    tf_end()

    -- TF16: inside tmux, a question lost on its way (tmux drops what the pane wrote for a client that reads its output
    -- slowly, and redraws that client from the screen, which holds no question): nothing at all comes back within the
    -- limit. tmux names the client Ghostty, so this is no terminal without graphics: direct transmission stands in (D8)
    -- and the question stays owed, asked again after M._reask_ms; a change of the clients' names decides nothing on the
    -- lost question; the answer to the next one picks the medium (nothing drawn or uploaded again). The tree before
    -- decides text mode at the limit.
    tf_base({ "ghostty 1.3.1" }, true)
    Image._probe_ms, Image._reask_ms = 300, 1200
    term.auto, term.reads = false, false
    tf_ask("tf16", 81)
    chk("TF16 the question is written once", wait(function() return count_out("a=q") == 1 end, 2000), tostring(count_out("a=q")))
    local decided16 = wait(function() return G() ~= nil end, 2000)
    chk("TF16a nothing comes back within the limit: pixels by direct transmission, not text mode; the question is owed and the reason says it was lost",
        decided16 and G() == true and Image.medium() == "direct" and R.provisional == true and R.ask_owed == true and why():find("lost", 1, true) ~= nil,
        ("graphics %s, medium %s, provisional %s, owed %s, why %s"):format(tostring(G()), tostring(Image.medium()), tostring(R.provisional), tostring(R.ask_owed), why()))
    local up16 = wait(function()
      if #up.book > 0 then answer("\27[0n") end
      return Image.image_state("tf16") == "up"
    end, 8000)
    chk("TF16b the picture goes up by direct transmission (zlib chunks)", up16 and count_out("o=z") >= 1, ("up %s, %d o=z"):format(tostring(up16), count_out("o=z")))
    Image._set_client_names({ "ghostty 1.3.1", "kitty(0.35.2)" })
    chk("TF16c a change of the clients' names decides nothing on the lost question: still pixels by direct transmission",
        G() == true and Image.medium() == "direct" and R.provisional == true, ("graphics %s, medium %s"):format(tostring(G()), tostring(Image.medium())))
    Image._set_client_names({ "ghostty 1.3.1" })
    term.auto, term.reads = true, true
    local n16, q16 = Image.stats().uploads, count_out("a=q")
    chk("TF16d the question is asked again after M._reask_ms", wait(function() return count_out("a=q") > q16 end, 4000), ("%d questions, %d before"):format(count_out("a=q"), q16))
    chk("TF16e its answer picks the medium: shared memory, graphics stays, nothing stands in or is owed, nothing uploaded again",
        wait(function() return Image.medium() == "shm" end, 3000) and G() == true and R.provisional == nil and R.ask_owed == nil and Image.stats().uploads == n16,
        ("medium %s, graphics %s, provisional %s, owed %s, %d uploads (were %d)"):format(tostring(Image.medium()), tostring(G()), tostring(R.provisional),
          tostring(R.ask_owed), Image.stats().uploads, n16))
    Image.release("tf16")
    tf_end()

    -- TF16f: a question that is never answered is asked again M._reask_max times, then only at a change (the answers coming
    -- to this pane, a UI change); the stand-in stays
    tf_base({ "ghostty 1.3.1" }, true)
    Image._probe_ms, Image._reask_ms = 200, 100
    term.auto, term.reads = false, false
    tf_ask("tf16f", 82)
    local max16 = (Image._reask_max or 0) + 1
    wait(function() return count_out("a=q") >= max16 end, 6000)
    vim.wait(2500)
    chk("TF16f never answered: asked once and again M._reask_max times, no more; pixels by direct transmission all along",
        count_out("a=q") == max16 and G() == true and Image.medium() == "direct" and R.ask_owed == true,
        ("%d questions (%d expected), graphics %s, medium %s"):format(count_out("a=q"), max16, tostring(G()), tostring(Image.medium())))
    tf_answers(false)
    term.auto, term.reads = true, true
    tf_answers(true)
    chk("TF16g the answers come to this pane again: it is asked at once, and answered", wait(function() return Image.medium() == "shm" end, 3000)
        and count_out("a=q") == max16 + 1, ("%d questions, medium %s"):format(count_out("a=q"), tostring(Image.medium())))
    Image.release("tf16f")
    tf_end()

    -- TF16h: a client tmux does not name keeps text mode on silence, as before
    tf_base({}, true)
    Image._probe_ms = 300
    term.auto, term.reads = false, false
    tf_ask("tf16h", 83)
    chk("TF16h silence with a client tmux names nothing for: text mode", wait(function() return G() == false end, 3000),
        ("graphics %s, why %s"):format(tostring(G()), why()))
    -- TF16i: then tmux names the client Ghostty (its answer to tmux's own request came late too): the silence was a lost
    -- question, and the stand-in is taken
    Image._set_client_names({ "ghostty 1.3.1" })
    chk("TF16i the client is named Ghostty after the silence: pixels by direct transmission, the question owed",
        G() == true and Image.medium() == "direct" and R.provisional == true and R.ask_owed == true,
        ("graphics %s, medium %s, provisional %s, owed %s, why %s"):format(tostring(G()), tostring(Image.medium()), tostring(R.provisional), tostring(R.ask_owed), why()))
    Image.release("tf16h")
    tf_end()
    Image._reask_ms = 2000

    Image._refresh_all = real_refresh
    vim.api.nvim_del_augroup_by_name("tf_events")
  end

  -- ══ TS. tmux's redraw after the editor sets a hook (image.lua, M._tmux_settle and M._tmux_fence) ═
  -- tmux redraws every client after each set-hook, and while a client's redraw waits for the terminal to read what tmux
  -- holds for it, tmux drops the pane's passthrough to that client. image_tmux holds every graphics write from the start
  -- of its install and lets the first picture go once a fence written after its last set-hook is seen at the terminal.
  -- The scripted terminal stands in for tmux too: term.auto and term.reads false is a redraw that still waits (nothing
  -- of the round reaches the terminal), true is the redraw over. The tree before this has no hold and no fence: the
  -- checks fail one by one and the spec still ends with its completion line.
  do
    local was_st = R.tmux.state
    local back = fx.env(fx.plain())
    local defaults = { Image._tfence_round_ms, Image._tfence_ms, Image._tfence_quiet_ms, Image._tfence_late_ms, Image._tfence_cap_ms }
    local has = type(Image._tmux_fence) == "function" and type(Image._tmux_settle) == "function"
    local function ts_state(answers, over)
      R.tmux.state = vim.tbl_extend("force", { known = true, version = "3.5a", passthrough = "on", names = { "ghostty 1.3.1" },
        clients = { { key = "c1", termtype = "ghostty 1.3.1" } }, unnamed = 0, wac = 1, zoomed = false, pane_active = answers,
        in_mode = false, window_active = true, hidden = false, visible = true, answers = answers }, over or {})
      Image._set_client_names(R.tmux.state.names)
    end
    local function ts_base(answers, over)
      base()
      Image._in_tmux = true
      if Image._tmux_pass then Image._tmux_pass("on", nil) end
      ts_state(answers, over)
      term.auto, term.reads, term.answer_q = true, true, true
      reset()
    end
    -- the fence's requests in ui_out from index `from`: { id, t, quiet, wrapped, at (index) }
    local function fence_writes(from)
      local out = {}
      for k = from or 1, #ui_out do
        local w = ui_out[k]
        local plain = fx.unwrap(w)
        for keys in plain:gmatch("\27_G([^;\27]*)") do
          local id = tonumber(keys:match("i=(%d+)"))
          if keys:find("a=q", 1, true) and id and id >= 0x4d4e00 and id <= 0x4d4fff then
            out[#out + 1] = { id = id, t = keys:match("t=(%a)"), quiet = keys:find("q=2", 1, true) ~= nil,
                              wrapped = w:find("\27Ptmux;", 1, true) ~= nil, at = k }
          end
        end
      end
      return out
    end
    local function transmissions(from)
      local n = 0
      for k = from or 1, #ui_out do
        local plain = fx.unwrap(ui_out[k])
        for keys in plain:gmatch("\27_G([^;\27]*)") do
          if keys:find("a=T", 1, true) or keys:find("a=t", 1, true) then n = n + 1 end
        end
      end
      return n
    end
    local function ts_request(key, seed)
      Image.request(key, rnd_png(300, 220, seed), opts_for({ mime = "image/png", max_cols = 80 }))
      Image.sync_view()
    end
    local function ts_end()
      if has then Image._tmux_fence(nil); Image._tmux_settle(false) end
      Image._tfence_round_ms, Image._tfence_ms, Image._tfence_quiet_ms, Image._tfence_late_ms, Image._tfence_cap_ms = unpack(defaults)
      term.auto, term.reads, term.answer_q = true, true, true
      Image._in_tmux = false
      Image._set_client_names(nil)
      R.tmux.state = was_st
    end
    chk("TS0 the image module has the hold and the fence of a hooks' redraw", has)

    -- TS1: Neovim 0.12, the pane has the focus: an answered request and a quiet one each round; the rounds written while
    -- the redraw waits are dropped, and an upload asked meanwhile writes nothing; the first answered round ends the fence
    if has then
      ts_base(true)
      Image._tfence_round_ms = 60
      term.auto, term.reads = false, false
      Image._tmux_settle(true, 1000)
      local done1 = {}
      Image._tmux_fence(function(v, how) done1 = { v = v, how = how } end)
      local w1 = fence_writes()
      chk("TS1 the first round: one wrapped a=q of the answered kind (t=d, answered) and one of the quiet kind (t=s, q=2), in the fence's ids, and nothing else",
        #w1 == 2 and w1[1].t == "d" and not w1[1].quiet and w1[1].id < 0x4d4f00 and w1[2].t == "s" and w1[2].quiet and w1[2].id >= 0x4d4f00
          and w1[1].wrapped and w1[2].wrapped and #ui_out == 1, vim.inspect({ w1, #ui_out }))
      ts_request("ts1", 91)
      vim.wait(400)
      local w1b = fence_writes()
      local ids = {}
      for _, x in ipairs(w1b) do ids[x.id] = true end
      chk("TS1a while nothing comes through it is written again every round, with new ids, and the picture asked meanwhile writes nothing (held)",
        #w1b >= 6 and vim.tbl_count(ids) == #w1b and transmissions() == 0 and done1.v == nil,
        ("%d fence requests, %d ids, %d transmissions, done %s"):format(#w1b, vim.tbl_count(ids), transmissions(), tostring(done1.v)))
      local rounds_before = #w1b / 2
      term.auto, term.reads = true, true
      chk("TS1b the redraw is over: the next round is answered and the fence ends, proven, at the first round that passed (the earlier ones were dropped)",
        wait(function() return done1.v ~= nil end, 2000) and done1.v == true and Image.stats().tmux_fence.kind == "answered"
          and Image.stats().tmux_fence.round > rounds_before,
        vim.inspect({ done1, Image.stats().tmux_fence, rounds_before }))
      local mark = #ui_out
      vim.wait(300)
      chk("TS1c an ended fence writes no more rounds", #fence_writes(mark + 1) == 0, tostring(#fence_writes(mark + 1)))
      Image._tmux_settle(false)
      local up1 = wait(function()
        if #up.book > 0 then answer("\27[0n") end
        return Image.image_state("ts1") == "up"
      end, 10000)
      chk("TS1d the hold let go: the picture goes up, after the fence", up1 and transmissions(mark + 1) >= 1 and transmissions(1) == transmissions(mark + 1),
        ("up %s, %d transmissions after the fence, %d in all"):format(tostring(up1), transmissions(mark + 1), transmissions(1)))
      Image.release("ts1")
      ts_end()
    end

    -- TS2: another pane has the focus (its answers would go there): no answered request at all, the quiet one only, and
    -- the object read by the terminal proves the round
    if has then
      ts_base(false)
      -- (a limit well past the wait below: the object read ends it, not the limit)
      Image._tfence_round_ms, Image._tfence_quiet_ms = 60, 3000
      term.auto, term.reads = false, false
      Image._tmux_settle(true, 1000)
      local done2 = {}
      Image._tmux_fence(function(v, how) done2 = { v = v, how = how } end)
      vim.wait(250)
      term.reads = true
      local ok2 = wait(function() return done2.v ~= nil end, 2000)
      local w2 = fence_writes()
      local answered = 0
      for _, x in ipairs(w2) do if not x.quiet then answered = answered + 1 end end
      chk("TS2 another pane has the focus: only quiet requests (q=2, nothing a sibling could read), and the object the terminal read ends the fence, proven",
        ok2 and done2.v == true and answered == 0 and #w2 >= 3 and Image.stats().tmux_fence.kind == "quiet",
        vim.inspect({ done2, answered, #w2, Image.stats().tmux_fence }))
      ts_end()
    end

    -- TS3: nothing comes through within the limit (a terminal on another machine cannot read the object, another pane has
    -- the answers): the first picture goes; a round seen later, while an earlier quiet one was not, says the redraw still
    -- waited after the picture went: it counts as not sent and goes again
    if has then
      ts_base(false)
      Image._tfence_round_ms, Image._tfence_quiet_ms, Image._tfence_late_ms = 60, 200, 80
      term.auto, term.reads = false, false
      Image._tmux_settle(true, 1000)
      local done3 = {}
      local t3 = vim.uv.now()
      Image._tmux_fence(function(v, how) done3 = { v = v, how = how, ms = vim.uv.now() - t3 } end)
      chk("TS3 no round seen: the first picture may go at the limit of the quiet kind (not seen, false)",
        wait(function() return done3.v ~= nil end, 2000) and done3.v == false and done3.ms >= 180 and done3.ms < 1500,
        vim.inspect(done3))
      Image._tmux_settle(false)
      ts_request("ts3", 93)
      local up3 = wait(function()
        if #up.book > 0 then answer("\27[0n") end
        return Image.image_state("ts3") == "up"
      end, 10000)
      local tx3 = transmissions()
      local resent0 = Image.stats().tmux_fence_resent or 0
      chk("TS3a the picture goes up meanwhile", up3 and tx3 >= 1, ("up %s, %d transmissions"):format(tostring(up3), tx3))
      term.reads = true
      local seen3 = wait(function() return (Image.stats().tmux_fence_resent or 0) > resent0 end, 3000)
      local again3 = wait(function()
        if #up.book > 0 then answer("\27[0n") end
        return transmissions() > tx3 and Image.image_state("ts3") == "up"
      end, 10000)
      chk("TS3b a round seen late after quiet rounds that were not: what was sent since the picture went counts as not sent, and the picture goes up again",
        seen3 and again3 and Image.stats().tmux_fence.late == true and Image.stats().tmux_fence.dropped == true,
        vim.inspect({ seen3, again3, Image.stats().tmux_fence, transmissions(), tx3 }))
      Image.release("ts3")
      ts_end()
    end

    -- TS3c: the same limit, then the focus comes to the pane: an answered round, the first of its kind, is seen. Nothing says
    -- an earlier round of its kind was dropped (there was none), so nothing is sent again
    if has then
      ts_base(false)
      Image._tfence_round_ms, Image._tfence_quiet_ms, Image._tfence_late_ms = 60, 200, 80
      term.auto, term.reads = false, false
      Image._tmux_settle(true, 1000)
      local done4 = {}
      Image._tmux_fence(function(v) done4.v = v end)
      wait(function() return done4.v ~= nil end, 2000)
      Image._tmux_settle(false)
      ts_request("ts3c", 94)
      local up4 = wait(function()
        if #up.book > 0 then answer("\27[0n") end
        return Image.image_state("ts3c") == "up"
      end, 10000)
      local tx4, resent4 = transmissions(), Image.stats().tmux_fence_resent or 0
      ts_state(true)
      term.auto = true
      local seen4 = wait(function() local t = Image.stats().tmux_fence or {}; return t.kind == "answered" end, 3000)
      vim.wait(300)
      chk("TS3c the focus comes after the limit: the first answered round is seen, and nothing is sent again (no earlier round of its kind)",
        up4 and seen4 and Image.stats().tmux_fence.late == true and Image.stats().tmux_fence.dropped == nil
          and (Image.stats().tmux_fence_resent or 0) == resent4 and transmissions() == tx4,
        vim.inspect({ up4, seen4, Image.stats().tmux_fence, transmissions(), tx4 }))
      Image.release("ts3c")
      ts_end()
    end

    -- TS3d: a terminal that reads slowly: the redraw ended while the editor waited (a round passed tmux before the
    -- limit) but the terminal answers that round only after the limit, when the first picture has gone. The round was
    -- written before the picture went, so the redraw was over by then and what went after it passed: nothing is sent
    -- again. The tree before sent every picture again (an earlier round of its kind was not seen), as on the GitHub
    -- runner's slow link of the remote matrix (round 75 of 77 answered at 8501 ms, the limit 8000 ms)
    if has then
      ts_base(true)
      Image._tfence_round_ms, Image._tfence_ms, Image._tfence_late_ms = 60, 600, 100
      term.auto, term.reads = false, false
      Image._tmux_settle(true, 1000)
      local done5 = {}
      Image._tmux_fence(function(v, how) done5 = { v = v, how = how } end)
      -- (rounds are written while nothing comes back: the first ones dropped by the redraw, the last before the limit
      -- passed it and waits in what the terminal has not read)
      vim.wait(300)
      local pre = fence_writes()
      local qid
      for _, x in ipairs(pre) do if not x.quiet then qid = x.id end end
      local opened = wait(function() return done5.v ~= nil end, 3000) and done5.v == false
      Image._tmux_settle(false)
      ts_request("ts3d", 95)
      local up5 = wait(function()
        if #up.book > 0 then answer("\27[0n") end
        return Image.image_state("ts3d") == "up"
      end, 10000)
      local tx5, resent5 = transmissions(), Image.stats().tmux_fence_resent or 0
      -- the terminal has read on: its answer to that round comes now
      if qid then answer(("\27_Gi=%d;OK\27\\"):format(qid)) end
      local seen5 = wait(function() local t = Image.stats().tmux_fence or {}; return t.kind == "answered" end, 2000)
      vim.wait(400)
      local tf5 = Image.stats().tmux_fence or {}
      chk("TS3d a round written before the limit and answered after the first picture went: seen late, nothing dropped, nothing sent again",
        opened and up5 and tx5 >= 1 and seen5 and tf5.late == true and tf5.dropped == nil and tf5.round ~= nil and tf5.round < tf5.rounds
          and (Image.stats().tmux_fence_resent or 0) == resent5 and transmissions() == tx5 and Image.image_state("ts3d") == "up",
        vim.inspect({ opened = opened, up = up5, qid = qid, fence = tf5, resent = { resent5, Image.stats().tmux_fence_resent },
                      tx = { tx5, transmissions() } }))
      Image.release("ts3d")
      ts_end()
    end

    -- TS4: no fence where a redraw drops nothing or nothing is drawn: no client attached, allow-passthrough all, the pane
    -- hidden; and a late fence stops at its cap
    if has then
      local function skipped(label, setup)
        ts_base(true)
        setup()
        local d
        Image._tmux_fence(function(v, how) d = { v = v, how = how } end)
        chk("TS4 " .. label .. ": no fence (ended at once, nothing written)", d ~= nil and d.v == nil and #fence_writes() == 0,
          vim.inspect({ d, #fence_writes() }))
        ts_end()
      end
      skipped("no client attached", function() ts_state(true, { clients = {}, names = {} }) end)
      skipped("allow-passthrough all", function() Image._tmux_pass("all", "on") end)
      skipped("the pane hidden", function() Image._tmux_state({ hidden = true }) end)
      Image._tmux_state({ hidden = false })
      ts_base(false)
      Image._tfence_round_ms, Image._tfence_quiet_ms, Image._tfence_late_ms, Image._tfence_cap_ms = 50, 100, 50, 400
      term.auto, term.reads = false, false
      Image._tmux_fence(function() end)
      vim.wait(800)
      local mark = #ui_out
      vim.wait(300)
      chk("TS4d a fence never seen stops writing at its cap", #fence_writes() >= 4 and #fence_writes(mark + 1) == 0,
        ("%d in all, %d after the cap"):format(#fence_writes(), #fence_writes(mark + 1)))
      ts_end()
    end

    -- TS5: the hold of the install (and the pane hidden and shown) changes only whether the writes go: the requests in
    -- flight are given up with the books, but the terminal is the one it was, so what it showed of itself while an
    -- upload was paced stays: it left the wrapped request unanswered (up.raw: the raw one goes, which tmux answers
    -- itself) or the raw one too (up.unpaced). Forgotten, the next upload waits M._ack_timeout_ms for a wrapped answer
    -- that does not come (image screen case 12, a pane with no client: the plot came up seconds late). A terminal that
    -- is new to the pane (a client attaches, M._ui_enter) is not the one that showed it: both go.
    if has then
      ts_base(true)
      local function learned()
        up.raw, up.unpaced = true, true
        up.note_sent(4096, true)
      end
      local function seen() return ("raw %s, unpaced %s, %d in the book"):format(tostring(up.raw), tostring(up.unpaced), #up.book) end
      learned()
      Image._tmux_settle(true, 1000)
      local on = up.raw == true and up.unpaced == true and #up.book == 0 and Image._writes_held()
      local on_seen = seen()
      Image._tmux_settle(false)
      chk("TS5 the install's hold on and off keeps up.raw and up.unpaced (the requests in flight are given up)",
        on and up.raw == true and up.unpaced == true and not Image._writes_held(), on_seen .. "; after: " .. seen())
      learned()
      Image._tmux_state({ hidden = true })
      local hid = up.raw == true and up.unpaced == true and #up.book == 0
      Image._tmux_state({ hidden = false })
      chk("TS5a the pane hidden and shown again keeps them too", hid and up.raw == true and up.unpaced == true, seen())
      learned()
      Image._tmux_state({ hidden = false, enter = true })
      chk("TS5b a terminal that attaches to the pane forgets them", up.raw == false and up.unpaced == false, seen())
      ts_end()
    end
    back()
    base()
  end
  fresh_state()
  Job.prepare = prep_sg
end

fx.T.finish(fails, "ALL IMAGE-PIPELINE CHECKS PASSED (part 2)", "IMAGE-PIPELINE")
