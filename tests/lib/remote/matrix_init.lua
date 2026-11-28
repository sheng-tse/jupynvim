-- The init file of the editors of tests/container/remote/remote_matrix.sh: the one a real user could have (the plugin,
-- its backend, no other plugin) and the functions the matrix calls through the editor's command line. It runs in the
-- editor on a remote host (ssh and mosh cases) and in the editor on this machine whose backend is on a remote (the
-- remote-mode case). What it reads from the environment:
--
--   JNV_RM_TREE      the plugin's tree (the folder that holds lua/ and core/)
--   JNV_RM_OUT       the folder it writes into: sync, state_NAME.json, rows_NAME.json, events.log
--   JNV_RM_CORE      the backend (default: <tree>/core/target/release/jupynvim-core)
--   JNV_RM_PROFILE   a JSON file: the remote profile `rm` (remote-mode case); the notebook is then opened by its
--                    jupynvim://rm<path> name, given as the editor's first argument
--
-- The functions (all write one file in JNV_RM_OUT by a rename, so a reader never sees half of it):
--   __sync(n)         the editor took a command: sync holds n (and the command line is cleared)
--   __state(name)     state_<name>.json: what the editor decided about graphics, its own account of its pictures, and
--                     whether the notebook's kernel has started
--   __rows(name, ch)  rows_<name>.json: the screen rows that the lines of the notebook give its pictures, in the
--                     window that shows the notebook (placeholder cells, or with ch = "text" the half blocks of text mode)
--   __goto(text)      the cursor on the first line that holds text
--
-- events.log (appended): `question T` when the editor first asked the terminal, `graphics BOOL MEDIUM T` at each User
-- JupynvimGraphics, T in milliseconds of the editor's own clock.
local function env(name, default)
  local v = vim.env[name]
  if v == nil or v == "" then return default end
  return v
end
local tree = assert(env("JNV_RM_TREE"), "JNV_RM_TREE")
local out = assert(env("JNV_RM_OUT"), "JNV_RM_OUT")
vim.fn.mkdir(out, "p")
vim.opt.runtimepath:prepend(tree)
vim.o.swapfile = false
local setup = {
  core_path = env("JNV_RM_CORE", tree .. "/core/target/release/jupynvim-core"),
  auto_venv = false,
  image_scale = 1,
}
if env("JNV_RM_PROFILE") then
  local fh = assert(io.open(env("JNV_RM_PROFILE"), "r"))
  setup.remote = { rm = vim.json.decode(fh:read("*a")) }
  fh:close()
end
local J = require("jupynvim")
J.setup(setup)
-- A host that has no kernel the plugin can start (a bare login node, the matrix's container) is offered the kernel
-- picker once a default start fails: a prompt that takes every key typed after it. What the matrix proves is the
-- pictures, so the offer is not made here; the one-line notice of the failed start stays.
J._offer_kernel_picker = function() end

local function write_atomic(name, text)
  local tmp, final = out .. "/" .. name .. ".tmp", out .. "/" .. name
  local f = assert(io.open(tmp, "w"))
  f:write(text)
  f:close()
  os.rename(tmp, final)
end

-- (the command line is cleared: what a screen shows must not depend on which barrier came last)
function _G.__sync(n)
  write_atomic("sync", tostring(n))
  vim.cmd("echo ''")
end

local function ms() return math.floor(vim.uv.hrtime() / 1e6) end
local function put(line)
  local f = io.open(out .. "/events.log", "a")
  if f then f:write(line .. "\n"); f:close() end
end
vim.api.nvim_create_autocmd("User", {
  pattern = "JupynvimGraphics",
  callback = function(ev) put(("graphics %s %s %d"):format(tostring(ev.data.graphics), tostring(ev.data.medium), ms())) end,
})
do
  local t, done = vim.uv.new_timer(), false
  t:start(10, 10, vim.schedule_wrap(function()
    if done then return end
    local I = package.loaded["jupynvim.notebook.image"]
    if I and (I._probe_asks or 0) > 0 then
      done = true
      put("question " .. ms())
      t:stop()
      t:close()
    end
  end))
end

function _G.__state(name)
  local I = require("jupynvim.notebook.image")
  local function try(f, ...) local ok, v = pcall(f, ...); if ok then return v end end
  local ids = {}
  for _, img in pairs(I._registry.imgs) do
    if img.state == "up" and img.image_id then ids[#ids + 1] = img.image_id end
  end
  table.sort(ids)
  local st = try(I.stats) or {}
  local okb, nb = pcall(function() return require("jupynvim.notebook").get(vim.api.nvim_get_current_buf()) end)
  local id, id_why = try(I.identity)
  local o = { graphics = try(I.graphics), medium = try(I.medium), why = try(I.why), identity = id, identity_why = id_why,
              modified = vim.bo.modified, version = tostring(vim.version()), ids = ids, tmux = st.tmux,
              xtversion = I._xtversion, probe_asks = I._probe_asks or 0, term = vim.env.TERM or "",
              kernel = (okb and nb and nb.kernel_started) and true or false }
  if o.graphics == nil then o.graphics = vim.NIL end
  write_atomic("state_" .. name .. ".json", vim.json.encode(o))
end

function _G.__goto(text)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if l:find(text, 1, true) then vim.api.nvim_win_set_cursor(0, { i, 0 }); return end
  end
  error("no line holds " .. text)
end

-- The screen rows that the lines of the notebook give its pictures, in the window that shows the notebook: for each
-- extmark under a line whose virtual lines hold cells of a picture (placeholders, or half blocks in text mode), the
-- screen row of that line and so the row of each of those lines. A line above the window (scrolled off with the rows
-- under it still showing, as Neovim scrolls over virtual lines) has its row from the layout: the row of the window's
-- first line less the rows between (nvim_win_text_height counts the virtual lines of a range). A block whose line is
-- below the window has "rows" empty.
function _G.__rows(name, kind)
  local mark = kind == "text" and "\u{2580}" or "\u{10EEEE}"
  local win, buf
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.api.nvim_buf_get_name(b):match("%.ipynb$") then win, buf = w, b; break end
  end
  local wi = vim.fn.getwininfo(win)[1]
  local top = wi.topline
  local top_row = vim.fn.screenpos(win, top, 1).row
  local function height(a, b)
    if b < a then return { all = 0, fill = 0 } end
    return vim.api.nvim_win_text_height(win, { start_row = a, end_row = b })
  end
  local marks = vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })
  local function row_of(lnum)
    local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
    if lnum >= top then
      local sp = vim.fn.screenpos(win, lnum, math.max(1, #line))
      return sp.row > 0 and sp.row or nil
    end
    local first = top_row - height(top - 1, top - 1).fill - height(lnum - 1, top - 2).all + height(lnum - 1, lnum - 1).fill
    local text_rows = 1
    if vim.wo[win].wrap then
      text_rows = math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / (wi.width - wi.textoff)))
    end
    return first + text_rows - 1
  end
  local blocks, used = {}, {}
  for _, m in ipairs(marks) do
    local d = m[4]
    if d.virt_lines and not d.virt_lines_above then
      local idx = {}
      for j, vl in ipairs(d.virt_lines) do
        for _, chunk in ipairs(vl) do
          if chunk[1]:find(mark, 1, true) then idx[#idx + 1] = j; break end
        end
      end
      local before = used[m[2]] or 0
      used[m[2]] = before + #d.virt_lines
      if #idx > 0 then
        local r = row_of(m[2] + 1)
        local rows = {}
        if r then
          for _, j in ipairs(idx) do rows[#rows + 1] = r + before + j end
        end
        blocks[#blocks + 1] = { line = m[2] + 1, n = #idx, rows = rows, above = m[2] + 1 < top }
      end
    end
  end
  write_atomic("rows_" .. name .. ".json", vim.json.encode({
    win_row = wi.winrow, win_height = wi.height, win_col = wi.wincol, win_width = wi.width, topline = top, blocks = blocks,
  }))
end
