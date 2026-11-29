-- The formatter plugins that read a whole buffer format a notebook's code cells on save.
--
-- formatter.nvim, neoformat and ALE read the buffer they run in, and a notebook's buffer is the rendered
-- notebook (separator rows, markdown cells, outputs), not a program: black on it fails
-- (`Failed to run formatter black`, neoformat's `formatters black failed to run`) and ALE's whitespace
-- fixers trim a markdown cell's hard break. lua/jupynvim/lsp/savehooks.lua (HK) puts the plugins' commands
-- on each notebook (`:Format`, `:FormatWrite`, `:FormatLock`, `:FormatWriteLock`, `:Neoformat`, `:ALEFix`)
-- and runs the plugin's own command on a hidden scratch buffer that holds the notebook's code view under a
-- name and filetype of the kernel's language, then writes the result to the code rows only. ALE's fix on
-- save moves from the notebook to that scratch. This spec runs the real plugins (the four pins of
-- tests/lib/lsp/provision.sh, part `plugins`) with black (and R's styler) in a Neovim of its own for each case,
-- set up the way their READMEs say, with a real `:w` (or the command typed by hand), in cell edit mode and in
-- command mode, and checks the notebook's rows, its modified flag, the .ipynb on disk, what was notified
-- and what `:messages` holds, from outside.
--
--   P1  formatter.nvim, `filetype = { python = { black } }` and the README's `BufWritePost * FormatWrite`
--       (the Vimscript augroup and the Lua autocmd): after the one `:w` the code is formatted, no error or
--       warning, the notebook is saved, markdown, separator and output rows and c2's JSON keep their text,
--       black ran once (the plugin's own saving_currently guard on the write it makes)
--   P2  by hand: `:Format`, `:FormatWrite`, `:FormatLock`, `:FormatWriteLock`, `:'<,'>Format` over c3 (only c3),
--       an R notebook with styler (markdown intact, a row count that changes)
--   P3  neoformat, the README's `BufWritePre * undojoin | Neoformat`: the file on disk has the formatted code
--       after the one `:w`, no `failed to run`, no `buffer not modifiable`, no E-number; `:Neoformat! python
--       black` by hand; an edit, `:w` and one typed `u` give the rows as before the edit
--   P4  ALE, the README's g:ale_fixers and `g:ale_fix_on_save = 1`: after `:w` the code is fixed, c2 keeps its
--       hard break, the buffer is saved; `:ALEFix` by hand (modified, not written); `:x` writes once and
--       leaves as it does for a .py file (ALE's fix starts after the write, in the scratch)
--   P5  lazy.nvim loading formatter.nvim on its command stub (`cmd = { "Format", "FormatWrite" }`): the first
--       `:w` loads the plugin and formats the code
--   P6  controls: each setup on a .py file holding the notebook's code view gives the same code rows; a
--       user's own global `Format` command is not shadowed on the notebook while `FormatWrite` is
--   P7  outputs arriving while an asynchronous formatter runs (ALE and formatter.nvim): the result is laid
--       on the rows now and applied, no warning; a code row typed meanwhile gets the one warning and the
--       user's edit stays
--   P8  the shapes notebooks commonly have (markdown first, markdown between code cells, a def after markdown, code
--       first with markdown last, outputs under a cell, a magic row): each plugin and conform, on `:w` and by hand,
--       formats every code cell in its own cell; a result that does not keep the cells apart changes nothing and
--       warns once; a cell ending in a comment row before a def or a decorated class cell, and magic rows after
--       imports and after a def, get what a .py file of the code view gets (black through each plugin and conform,
--       ruff's formatter through conform); a range typed by hand and a parse error name the notebook's rows
--   P9  the pinned conform.nvim with its own black, Neovim started outside the notebook's project: the project's
--       [tool.black] line-length is read (format_on_save and LazyVim's hook, both cell modes)
--   P10 the pinned conform.nvim with a formatter that reads a file (stdin = false), a notebook whose metadata names
--       a file extension holding a path: the temporary file is in the notebook's folder, the cells are formatted, no
--       folder is made or removed and no file is left
--   B16 budget: the synchronous adapter's own work (a command that does nothing, on a notebook of 100
--       cells and 2,000 rows) is at most 5 ms (median)
--   B17 budget: HK.copy_back of a result that changes 50 cells takes at most 15 ms (median)
--
-- Needs JUPYNVIM_TEST_LSP_ENV (the folder tests/lib/lsp/provision.sh made, with plugins/ready): with it unset
-- or the plugins missing one SKIP line is printed and the cases of the real plugins are not run (B16 and B17
-- run on stand-ins of the plugins' commands and need nothing). Beside other sections of a parallel suite
-- (JNV_SECTION_QUIET) a timed check over its limit is deferred, as in tests/spec/lsp/save_spec.lua.
--
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/save_plugins_spec.lua" -c 'cquit 3'
-- from the repository root, inside tests/lib/suite/test_env.sh.
-- (JNV_SP_ONLY=<Lua pattern> runs only the cases whose name matches it; JNV_SP_KEEP=1 keeps the cases' folders, in JNV_SP_TMP when that names a folder)

local SELF = debug.getinfo(1, "S").source:gsub("^@", "")
local CASE = vim.env.JNV_SP_CASE
local ROOT = vim.fn.getcwd()
package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;" .. package.path
vim.opt.runtimepath:prepend(ROOT)

local CORE = vim.env.JUPYNVIM_TEST_CORE or (ROOT .. "/core/target/release/jupynvim-core")
local ENV = vim.env.JUPYNVIM_TEST_LSP_ENV
local PLUG = ENV and (ENV .. "/plugins") or nil
local function have_plugins()
  return ENV ~= nil and ENV ~= "" and vim.uv.fs_stat(ENV .. "/plugins/ready") ~= nil
    and vim.uv.fs_stat(ENV .. "/py/bin/black") ~= nil
end
local REAL = have_plugins()
local function need_real() if not REAL then return "JUPYNVIM_TEST_LSP_ENV has no plugins" end end

-- The R of P2's styler: the R the language servers' env was made with (its r/R) and that env's library r/lib, which
-- holds styler (tests/lib/lsp/provision.sh installs it there from its pinned snapshot), so the case runs the same on
-- a clean R (the CI's) as on one whose own library has styler. Its Rscript reaches the case's Neovim alone, through a
-- folder of its own on PATH (macOS's R folder holds an fc-cache too). Gives the Rscript, or nil and why not.
local function env_rscript()
  if not REAL then return nil, "JUPYNVIM_TEST_LSP_ENV has no plugins" end
  local f = io.open(ENV .. "/r/R", "r")
  local r = f and vim.trim(f:read("*a") or "") or ""
  if f then f:close() end
  if r == "" or vim.fn.executable(r) ~= 1 then
    return nil, "JUPYNVIM_TEST_LSP_ENV records no R that runs (" .. ENV .. "/r/R; bash tests/lib/lsp/provision.sh, part r)"
  end
  local rs = vim.fn.fnamemodify(r, ":h") .. "/Rscript"
  if vim.fn.executable(rs) ~= 1 then return nil, "no Rscript beside the env's R " .. r end
  local out = vim.system({ rs, "--no-save", "-e", "cat(requireNamespace('styler', quietly = TRUE))" },
    { text = true, env = { R_LIBS_USER = ENV .. "/r/lib", R_ENVIRON_USER = "/dev/null", R_PROFILE_USER = "/dev/null" } }):wait()
  if (out.stdout or ""):find("TRUE") == nil then return nil, "the env's R finds no styler with " .. ENV .. "/r/lib" end
  return rs
end

-- T17's notebook: c1 code (a row with trailing spaces, an unformatted row) with an output whose rows end in spaces, c2
-- markdown (a hard break: two spaces), c3 code
local OUT_SEP, CELL_SEP = "# %%[jupynvim:out]", "# %%[jupynvim:cell-sep]"
local SRC = {
  { "code", "x = 1  \ny=2", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "out one  \nout two  \n" } } },
  { "markdown", "line one  \nline two", id = "c2" },
  { "code", "z = 3\nprint(z)  ", id = "c3" },
}
local ROWS = { "x = 1  ", "y=2", OUT_SEP, "  out one  ", "  out two  ", CELL_SEP, "line one  ", "line two", CELL_SEP, "z = 3", "print(z)  " }
local ROWS_FMT = { "x = 1", "y = 2", OUT_SEP, "  out one  ", "  out two  ", CELL_SEP, "line one  ", "line two", CELL_SEP, "z = 3", "print(z)" }
local ROWS_C3 = { "x = 1  ", "y=2", OUT_SEP, "  out one  ", "  out two  ", CELL_SEP, "line one  ", "line two", CELL_SEP, "z = 3", "print(z)" }
local DISK = { c1 = "x = 1  \ny=2", c2 = "line one  \nline two", c3 = "z = 3\nprint(z)  " }
local DISK_FMT = { c1 = "x = 1\ny = 2", c2 = "line one  \nline two", c3 = "z = 3\nprint(z)" }
local CODE_FMT = { "x = 1", "y = 2", "z = 3", "print(z)" }
-- the same notebook with an output under the last code cell: the notebook has rows after the code view's last row
local SRC_LAST = {
  SRC[1], SRC[2],
  { "code", "z = 3\nprint(z)  ", id = "c3", outputs = { { output_type = "stream", name = "stdout", text = "o3  \n" } } },
}
local ROWS_LAST_FMT = { "x = 1", "y = 2", OUT_SEP, "  out one  ", "  out two  ", CELL_SEP, "line one  ", "line two", CELL_SEP, "z = 3", "print(z)", OUT_SEP, "  o3  " }
local MODES = { "edit", "command" }

-- the R notebook of P2
local SRC_R = {
  { "code", "x<-1\ny<-c(1,2)", id = "c1" },
  { "markdown", "line one  \nline two", id = "c2" },
  { "code", "f<-function(a){a+1}", id = "c3" },
}
local ROWS_R = { "x<-1", "y<-c(1,2)", CELL_SEP, "line one  ", "line two", CELL_SEP, "f<-function(a){a+1}" }
local ROWS_R_FMT = { "x <- 1", "y <- c(1, 2)", CELL_SEP, "line one  ", "line two", CELL_SEP, "f <- function(a) {", "  a + 1", "}" }

local CASES, ORDER = {}, {}
local function case(name, c)
  CASES[name] = c
  ORDER[#ORDER + 1] = name
end

local function rows_of(buf) return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end

-- ═══════════════════════════════════════════════════════════════════════════
-- the child: what a case may use
-- ═══════════════════════════════════════════════════════════════════════════
local function make_child(notes)
  local J = require("jupynvim")
  local NB = require("jupynvim.notebook")
  local CM = require("jupynvim.notebook.cellmode")
  local dir = vim.env.JNV_SP_DIR
  local H = { dir = dir, J = J, NB = NB, CM = CM, notes = notes, set_values = {} }

  local function append(file, rec)
    local f = assert(io.open(dir .. "/" .. file, "a"))
    f:write(vim.json.encode(rec) .. "\n")
    f:close()
  end

  function H.set(k, v) H.set_values[k] = v end
  -- Waits for fn(), true when it was met. A run of the black of H.black (H.formatting) is waited for to its end,
  -- however long it takes, up to H.HARD_MS: `ms` counts from that end, or from the call when none runs. Black
  -- takes seconds on a slow machine or beside the suite's other sections (a macOS runner of the CI went past
  -- the 8 s this waited from the call), and what a case waits for comes after it.
  H.HARD_MS = 120000
  function H.wait(fn, ms)
    ms = ms or 8000
    local function now() return vim.uv.hrtime() / 1e6 end
    local from, met = now(), false
    vim.wait(H.HARD_MS, function()
      if fn() then
        met = true
        return true
      end
      if H.formatting and H.formatting() > 0 then
        from = now()
        return false
      end
      return now() - from >= ms
    end, 10)
    return met
  end
  function H.pause(ms) vim.wait(ms, function() return false end, 10) end

  -- the source of each cell of the .ipynb at `path`, by cell id (nil when unreadable)
  function H.disk(path)
    local f = io.open(path)
    if not f then return nil end
    local t = f:read("*a")
    f:close()
    local ok, j = pcall(vim.json.decode, t)
    if not ok or type(j) ~= "table" or not j.cells then return nil end
    local out = {}
    for _, c in ipairs(j.cells) do out[c.id] = type(c.source) == "table" and table.concat(c.source) or c.source end
    return out
  end

  -- (`li`: the notebook's language_info, its language's usual one when nil)
  function H.nb(cells, name, lang, li)
    local p = ("%s/%s.ipynb"):format(dir, name or "nb")
    local cs = {}
    for i, c in ipairs(cells or SRC) do
      local cc = { cell_type = c[1], id = c.id or ("c" .. i), metadata = vim.empty_dict(), source = c[2] }
      if c[1] == "code" then cc.execution_count = vim.NIL; cc.outputs = c.outputs or {} end
      cs[#cs + 1] = cc
    end
    local f = assert(io.open(p, "w"))
    local r = lang == "R"
    f:write(vim.json.encode({
      cells = cs, nbformat = 4, nbformat_minor = 5,
      metadata = {
        kernelspec = r and { display_name = "R", language = "R", name = "ir" }
          or { display_name = "python", language = "python", name = "python3" },
        language_info = li or (r and { name = "R", file_extension = ".r" } or { name = "python" }),
      },
    }))
    f:close()
    return p
  end

  -- open the notebook at `path` (the kernel start is held back), in cell command mode as after an open
  function H.open(path)
    local start_kernel = J.start_kernel
    J.start_kernel = function() end
    local ok, buf = pcall(function()
      vim.cmd("edit " .. vim.fn.fnameescape(path))
      local b = vim.fn.bufnr(path)
      vim.wait(6000, function() return NB.get(b) ~= nil and vim.b[b].jupynvim_filetype ~= nil end, 20)
      vim.wait(300)
      return b
    end)
    J.start_kernel = start_kernel
    if not ok then error(buf, 0) end
    vim.cmd("buffer " .. buf)
    return buf
  end

  -- the notebook of the case, open, in cell mode `mode`
  function H.notebook(mode, cells, lang)
    local path = H.nb(cells or SRC, "nb", lang)
    local buf = H.open(path)
    if mode == "edit" then H.CM.enter_edit(buf) end
    H.set("path", path)
    H.set("buf", buf)
    H.set("mode_before", H.CM.mode(buf))
    H.set("before", rows_of(buf))
    H.set("log", require("jupynvim.log").path())
    H.path, H.buf = path, buf
    return buf, path
  end

  -- the notebook of the cases in the home of the remote of this case (R.ipynb), opened as a user opens it
  function H.remote(mode)
    local rhome = dir .. "/rhome"
    vim.fn.mkdir(rhome, "p")
    local p = H.nb(SRC, "R")
    vim.fn.rename(p, rhome .. "/R.ipynb")
    local start_kernel = J.start_kernel
    J.start_kernel = function() end
    vim.cmd("edit " .. vim.fn.fnameescape("jupynvim://stub/~/R.ipynb"))
    H.wait(function()
      local b = vim.api.nvim_get_current_buf()
      return vim.api.nvim_buf_get_name(b):find("R.ipynb", 1, true) ~= nil and NB.get(b) ~= nil and vim.b[b].jupynvim_filetype ~= nil
    end, 30000)
    local buf = vim.api.nvim_get_current_buf()
    J.start_kernel = start_kernel
    H.pause(400)
    if mode == "edit" then CM.enter_edit(buf) end
    H.path, H.buf = rhome .. "/R.ipynb", buf
    H.set("path", H.path)
    H.set("buf", buf)
    H.set("before", rows_of(buf))
    return buf, H.path
  end

  -- the code view of the notebook of the cases (SRC) as a .py file in the case's folder, open (the control of P6):
  -- every row that is not a source row of a code cell blank
  function H.pyfile()
    local code = { [1] = true, [2] = true, [10] = true, [11] = true }
    local rows = {}
    for i, l in ipairs(ROWS) do rows[i] = code[i] and l or "" end
    local p = dir .. "/code.py"
    local f = assert(io.open(p, "w"))
    f:write(table.concat(rows, "\n") .. "\n")
    f:close()
    vim.cmd("edit " .. vim.fn.fnameescape(p))
    local pb = vim.api.nvim_get_current_buf()
    vim.bo[pb].filetype = "python"
    H.set("path", p)
    H.set("buf", pb)
    H.set("before", rows_of(pb))
    H.path, H.buf = p, pb
    return pb, p
  end

  -- `black` first on PATH: a script that counts its runs (black.runs, one line "run <pid>" each), waits `delay`
  -- seconds when asked and runs the pinned black (exec: the pid is black's until it ends)
  function H.black(delay)
    local bin = dir .. "/bin"
    vim.fn.mkdir(bin, "p")
    local p = bin .. "/black"
    local f = assert(io.open(p, "w"))
    f:write(("#!/bin/sh\necho \"run $$\" >> '%s/black.runs'\n%s\nexec '%s/py/bin/black' \"$@\"\n")
      :format(dir, delay and ("sleep " .. delay) or "", ENV))
    f:close()
    vim.uv.fs_chmod(p, 493)
    vim.env.PATH = bin .. ":" .. vim.env.PATH
  end

  -- how many runs of the black of H.black are running now (a process that ended is reaped by this Neovim's loop,
  -- which every wait runs)
  function H.formatting()
    local f = io.open(dir .. "/black.runs")
    if not f then return 0 end
    local n = 0
    for l in f:lines() do
      local pid = tonumber(l:match("^run (%d+)"))
      if pid and vim.uv.kill(pid, 0) == 0 then n = n + 1 end
    end
    f:close()
    return n
  end

  -- the warnings and errors said so far
  function H.warnings()
    local out = {}
    for _, n in ipairs(notes) do
      if (n[2] or 0) >= vim.log.levels.WARN then out[#out + 1] = n[1] end
    end
    return out
  end

  -- the buffers that are scratches of the notebook (named after it, with the language's extension)
  function H.scratches()
    local n = 0
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if b ~= H.buf and vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b):find("%.ipynb%.%w+$") then n = n + 1 end
    end
    return n
  end

  -- the buffers ALE started a fix in
  function H.fixpre()
    local out = {}
    local f = io.open(dir .. "/fixpre.jsonl")
    if f then
      for l in f:lines() do out[#out + 1] = vim.json.decode(l).buf end
      f:close()
    end
    return out
  end

  function H.runs()
    local f = io.open(dir .. "/black.runs")
    if not f then return 0 end
    local n = 0
    for _ in f:lines() do n = n + 1 end
    f:close()
    return n
  end

  -- the plugins, the way their READMEs set them up
  function H.formatter_nvim(r, tool)
    vim.opt.runtimepath:prepend(PLUG .. "/formatter.nvim")
    vim.cmd("runtime plugin/formatter.vim")
    local util = require("formatter.util") -- (the README's first line)
    local _ = util
    local ft = { python = { require("formatter.filetypes.python")[tool or "black"] } }
    if r then ft.r = { require("formatter.filetypes.r").styler } end
    require("formatter").setup({
      logging = true,
      log_level = vim.log.levels.WARN,
      filetype = ft,
    })
  end
  -- the autocmd of the README, as Vimscript or as Lua
  function H.format_autocmd(lua)
    if lua then
      local augroup = vim.api.nvim_create_augroup
      local autocmd = vim.api.nvim_create_autocmd
      augroup("__formatter__", { clear = true })
      autocmd("BufWritePost", {
        group = "__formatter__",
        command = ":FormatWrite",
      })
    else
      vim.cmd([[
        augroup FormatAutogroup
          autocmd!
          autocmd BufWritePost * FormatWrite
        augroup END
      ]])
    end
  end
  function H.neoformat()
    vim.opt.runtimepath:prepend(PLUG .. "/neoformat")
    vim.cmd("runtime plugin/neoformat.vim")
    vim.g.neoformat_enabled_python = { "black" }
  end
  function H.neoformat_autocmd()
    vim.cmd([[
      augroup fmt
        autocmd!
        autocmd BufWritePre * undojoin | Neoformat
      augroup END
    ]])
  end
  -- (`readme`: the fixers the README of ALE shows as they are, '*' and javascript, which a python file or notebook
  -- meets as the '*' fixers alone)
  function H.ale(readme)
    vim.g.ale_fixers = readme and { ["*"] = { "remove_trailing_lines", "trim_whitespace" }, javascript = { "eslint" } }
      or { ["*"] = { "remove_trailing_lines", "trim_whitespace" }, python = { "black" } }
    vim.g.ale_fix_on_save = 1
    -- (ALE's linters are another matter: none is run)
    vim.g.ale_linters_explicit = 1
    vim.opt.runtimepath:prepend(PLUG .. "/ale")
    vim.cmd("runtime plugin/ale.vim")
    -- ALE says a fix starts, in the buffer it fixes (the scratch of the code view, never the notebook)
    vim.api.nvim_create_autocmd("User", {
      pattern = "ALEFixPre",
      callback = function() append("fixpre.jsonl", { buf = vim.api.nvim_get_current_buf() }) end,
    })
  end

  -- conform (the suite's stand-in, tests/fixtures/lsp/conform) driven LazyVim's way: a command-line formatter that
  -- runs the pinned black (`fmt`: another Lua formatter in its place), and with `on_save` a BufWritePre autocmd that
  -- calls conform.format for the buffer
  function H.conform(on_save, fmt)
    vim.opt.runtimepath:prepend(ROOT .. "/tests/fixtures/lsp/conform")
    local conform = require("conform")
    conform.setup({
      formatters_by_ft = { python = { "blk" } },
      formatters = { blk = fmt or { format = function(_, _, lines, cb)
        append("blk.jsonl", { lines = lines })
        local r = vim.system({ ENV .. "/py/bin/black", "-q", "-" }, { stdin = table.concat(lines, "\n") .. "\n" }):wait()
        if r.code ~= 0 then return cb(r.stderr) end
        local out = vim.split(r.stdout, "\n")
        if out[#out] == "" then out[#out] = nil end
        cb(nil, out)
      end } },
    })
    if on_save then
      vim.api.nvim_create_autocmd("BufWritePre", {
        group = vim.api.nvim_create_augroup("lazyvim_format", { clear = true }), pattern = "*",
        callback = function(a) conform.format({ bufnr = a.buf }) end,
      })
    end
    return conform
  end

  -- record every save event, with the file on disk at that moment
  function H.record(path)
    local g = vim.api.nvim_create_augroup("save_plugins_record", { clear = true })
    for _, ev in ipairs({ "BufWritePre", "BufWritePost" }) do
      vim.api.nvim_create_autocmd(ev, {
        group = g, pattern = "*",
        callback = function(a) append("events.jsonl", { event = ev, abuf = a.buf, disk = H.disk(path) }) end,
      })
    end
  end

  -- what the case left: the rows, the flags, the file, what was said
  function H.snapshot()
    local b = H.buf
    if b and vim.api.nvim_buf_is_valid(b) then
      H.set("after", rows_of(b))
      H.set("modified", vim.bo[b].modified)
      H.set("modifiable_after", vim.bo[b].modifiable)
      if NB.get(b) then H.set("mode_after", CM.mode(b)) end
    end
    H.set("messages", vim.fn.execute("messages"))
    if H.path and H.path:find("%.ipynb$") then H.set("disk", H.disk(H.path)) end
    if H.path and H.path:find("%.py$") then
      local f = io.open(H.path)
      if f then H.set("file", f:read("*a")); f:close() end
    end
    H.set("runs", H.runs())
    H.set("fixpre", H.fixpre())
    H.set("scratches", H.scratches())
  end

  -- run the command line `cmd`, wait for `cond` (and a little after it, so that a late message shows), snapshot
  function H.run(cmd, cond, ms, pause)
    H.set("messages_pre", vim.fn.execute("messages"))
    local ok, err = pcall(vim.cmd, cmd)
    H.set("ok", ok)
    H.set("err", (not ok) and tostring(err) or nil)
    if cond then H.set("met", H.wait(cond, ms or 8000)) end
    -- (a black of H.black that still runs ends first: the pause is the time after it for what it would do)
    H.wait(function() return H.formatting() == 0 end, 0)
    H.pause(pause or 400)
    H.snapshot()
  end

  function H.finish()
    if H.finished then return end
    H.finished = true
    if H.set_values.runs == nil then H.set_values.runs = H.runs() end
    if H.set_values.fixpre == nil then H.set_values.fixpre = H.fixpre() end
    if H.set_values.file == nil and H.path and H.path:find("%.py$") then
      local f = io.open(H.path)
      if f then H.set_values.file = f:read("*a"); f:close() end
    end
    local f = assert(io.open(dir .. "/result.json", "w"))
    f:write(vim.json.encode({ notes = notes, set = H.set_values, error = H.error }))
    f:close()
  end

  return H
end

local function child_main()
  local case_ = CASES[CASE]
  vim.fn.mkdir(vim.env.JNV_SP_DIR, "p")
  local notes = {}
  vim.notify = function(m, l) notes[#notes + 1] = { tostring(m), l } end
  local J = require("jupynvim")
  -- the remote profile of the remote case: a backend started through `env`, with a home of its own
  local rhome = vim.env.JNV_SP_DIR .. "/rhome"
  local userbase = vim.trim(vim.fn.system({ vim.env.JNV_KERNEL_PYTHON or "python3", "-c", "import site; print(site.getuserbase())" }))
  J.setup({
    log_level = "info", core_path = CORE, auto_install = false, auto_venv = false,
    remote = { stub = { host = "stub.invalid",
                        transport_cmd = { "env", "JNV_SIDE=remote", "HOME=" .. rhome, "PYTHONUSERBASE=" .. userbase, CORE } } },
  })
  vim.cmd("filetype plugin on")
  vim.cmd("syntax on")
  local H = make_child(notes)
  vim.api.nvim_create_autocmd("VimLeavePre", { callback = function() H.finish() end })
  if not case_ then
    H.error = "no such case " .. tostring(CASE)
  else
    local ok, err = xpcall(case_.run, debug.traceback, H)
    if not ok then H.error = err end
  end
  H.finish()
  vim.cmd("qa!")
end

-- ═══════════════════════════════════════════════════════════════════════════
-- the checks of a case, in the parent
-- ═══════════════════════════════════════════════════════════════════════════
local V = {}

-- the cells' code rows of a list of rows (everything but separators, markdown and outputs: the rows that are not
-- blank in the code view), as the parent sees them
local function same(a, b)
  return vim.inspect(a) == vim.inspect(b)
end

-- no error, no warning said, nothing wrong in :messages (a failed formatter, an E-number, a read-only buffer)
function V.clean(label, R, chk, dump)
  local bad = {}
  for _, n in ipairs(R.notes or {}) do
    if (n[2] or vim.log.levels.INFO) >= vim.log.levels.WARN then bad[#bad + 1] = n end
  end
  chk(label .. ": no error or warning is notified", #bad == 0, dump(bad))
  local msgs = (R.set.messages or "")
  local found = {}
  for _, pat in ipairs({ "[Ff]ailed to run", "failed to run", "not modifiable", "%f[%w]E%d%d+:", "Error", "error" }) do
    if msgs:find(pat) then found[#found + 1] = pat end
  end
  chk(label .. ": :messages holds no failure of a formatter, no E-number and no error", #found == 0,
      dump({ found, msgs:sub(-600) }))
  chk(label .. ": the command raised nothing", R.set.ok ~= false, tostring(R.set.err))
end

function V.expect(label, R, chk, dump, want)
  chk(label .. ": the case ran to the end in its Neovim and its wait was met", R.error == nil and (R.set.met ~= false), tostring(R.error) .. " " .. tostring(R.set.met))
  if want.rows then
    chk(label .. ": the rows are the formatted code and every other row as it was", same(R.set.after, want.rows), dump({ R.set.after, want.rows }))
  end
  if want.modified ~= nil then
    chk(label .. ": the buffer " .. (want.modified and "is modified" or "is saved"), R.set.modified == want.modified, tostring(R.set.modified))
  end
  if want.disk then
    chk(label .. ": the .ipynb holds " .. (want.disk == DISK_FMT and "the formatted code and c2 as it was" or "the cells given"),
        same(R.set.disk, want.disk), dump({ R.set.disk, want.disk }))
  end
  if want.runs then
    chk(label .. ": the formatter ran " .. want.runs .. " time(s)", R.set.runs == want.runs, tostring(R.set.runs))
  end
  if want.mode then
    chk(label .. ": the notebook is in cell " .. want.mode .. " mode after", R.set.mode_after == want.mode, tostring(R.set.mode_after))
  end
end

-- ═══════════════════════════════════════════════════════════════════════════
-- P1: formatter.nvim, FormatWrite on BufWritePost
-- ═══════════════════════════════════════════════════════════════════════════
for _, lua in ipairs({ false, true }) do
  for _, mode in ipairs(MODES) do
    local name = ("P1 formatter.nvim, the README's %s autocmd, %s mode"):format(lua and "Lua" or "Vimscript", mode)
    case(name, {
      skip = need_real,
      run = function(H)
        H.black()
        H.formatter_nvim()
        H.format_autocmd(lua)
        local buf = H.notebook(mode)
        H.record(H.path)
        H.run("write", function()
          local r = rows_of(buf)
          local d = H.disk(H.path)
          return r[2] == "y = 2" and not vim.bo[buf].modified and d and d.c1 == "x = 1\ny = 2"
        end)
      end,
      verify = function(R, chk, dump)
        V.expect(name, R, chk, dump, { rows = ROWS_FMT, modified = false, disk = DISK_FMT, runs = 1, mode = mode })
        V.clean(name, R, chk, dump)
        local ev = R.events or {}
        chk(name .. ": BufWritePre once and BufWritePost once, the file written between them",
            #ev == 2 and ev[1].event == "BufWritePre" and ev[2].event == "BufWritePost"
            or (#ev == 4 and ev[3].event == "BufWritePre" and ev[4].event == "BufWritePost"), dump(ev))
      end,
    })
  end
end

-- an output under the last code cell: the notebook has rows after the last row of the code view, and the commands' default
-- range (the whole notebook) is longer than the code view
for _, mode in ipairs(MODES) do
  local name = ("P1 formatter.nvim, an output under the last code cell, %s mode"):format(mode)
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.formatter_nvim()
      H.format_autocmd(false)
      local buf = H.notebook(mode, SRC_LAST)
      H.run("write", function()
        local r = rows_of(buf)
        local d = H.disk(H.path)
        return r[2] == "y = 2" and not vim.bo[buf].modified and d and d.c1 == "x = 1\ny = 2" and d.c3 == "z = 3\nprint(z)"
      end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS_LAST_FMT, modified = false, runs = 1, mode = mode })
      V.clean(name, R, chk, dump)
    end,
  })
  local name2 = ("P3 neoformat, an output under the last code cell, %s mode"):format(mode)
  case(name2, {
    skip = need_real,
    run = function(H)
      H.black()
      H.neoformat()
      H.neoformat_autocmd()
      H.notebook(mode, SRC_LAST)
      H.run("write")
    end,
    verify = function(R, chk, dump)
      V.expect(name2, R, chk, dump, { rows = ROWS_LAST_FMT, modified = false, runs = 1, mode = mode })
      V.clean(name2, R, chk, dump)
    end,
  })
end

-- the scratch of formatter.nvim stays for the next run and goes with the notebook; neoformat's is gone when its
-- command returns (P3 checks that)
case("P1 the scratch of formatter.nvim goes with the notebook", {
  skip = need_real,
  run = function(H)
    H.black()
    H.formatter_nvim()
    local buf = H.notebook("edit")
    H.run("Format", function() return rows_of(buf)[2] == "y = 2" end)
    H.set("scratches_while_open", H.scratches())
    local scratch
    H.set("scratch_named", (function()
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        local n = vim.api.nvim_buf_get_name(b)
        if b ~= buf and n:find("%.ipynb%.py$") then
          scratch = b
          return { n = vim.fn.fnamemodify(n, ":t"), ft = vim.bo[b].filetype, listed = vim.bo[b].buflisted, bt = vim.bo[b].buftype }
        end
      end
    end)())
    -- (an autocmd made after the plugin's own BufWipeout one, so it runs when the plugin's has: Neovim has chosen the
    -- buffer it enters next, the only listed buffer being the notebook, among the unlisted ones, the scratch among them,
    -- and Neovim 0.11 enters a buffer that an autocmd of the wipe deleted: a segfault in enter_buffer)
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = buf,
      callback = function() H.set("scratch_valid_at_wipe_end", scratch ~= nil and vim.api.nvim_buf_is_valid(scratch)) end,
    })
    vim.cmd("bwipeout! " .. buf)
    H.pause(300)
    H.buf = nil
    H.set("scratches_after_wipe", H.scratches())
  end,
  verify = function(R, chk, dump)
    local name = "P1 the scratch of formatter.nvim"
    chk(name .. " is one hidden buffer named after the notebook with the language's extension and its filetype, while the notebook is open",
        R.set.scratches_while_open == 1 and R.set.scratch_named and R.set.scratch_named.n == "nb.ipynb.py" and R.set.scratch_named.ft == "python"
        and R.set.scratch_named.listed == false and R.set.scratch_named.bt == "nofile", dump({ R.set.scratches_while_open, R.set.scratch_named }))
    chk(name .. " is gone when the notebook is wiped", R.set.scratches_after_wipe == 0, tostring(R.set.scratches_after_wipe))
    chk(name .. " is deleted after the wipe is over, not by an autocmd of the wipe (Neovim may be about to enter it)",
        R.set.scratch_valid_at_wipe_end == true, tostring(R.set.scratch_valid_at_wipe_end))
  end,
})

-- a formatter that says so when it is run on the rendered notebook (black given a notebook's file name says nothing):
-- ruff, which the plugin's own settings name `ruff format -q -`
for _, mode in ipairs(MODES) do
  local name = ("P1 formatter.nvim with ruff, the README's Vimscript autocmd, %s mode"):format(mode)
  case(name, {
    skip = need_real,
    run = function(H)
      vim.env.PATH = ENV .. "/py/bin:" .. vim.env.PATH
      H.formatter_nvim(false, "ruff")
      H.format_autocmd(false)
      local buf = H.notebook(mode)
      H.run("write", function()
        local r = rows_of(buf)
        local d = H.disk(H.path)
        return r[2] == "y = 2" and not vim.bo[buf].modified and d and d.c1 == "x = 1\ny = 2"
      end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS_FMT, modified = false, disk = DISK_FMT, mode = mode })
      V.clean(name, R, chk, dump)
    end,
  })
end

for _, mode in ipairs(MODES) do
  local name = ("P1 formatter.nvim on a notebook on a remote, the README's Vimscript autocmd, %s mode"):format(mode)
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.formatter_nvim()
      H.format_autocmd(false)
      local buf = H.remote(mode)
      H.run("write", function()
        local r = rows_of(buf)
        local d = H.disk(H.path)
        return r[2] == "y = 2" and not vim.bo[buf].modified and d and d.c1 == "x = 1\ny = 2"
      end, 15000)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS_FMT, modified = false, disk = DISK_FMT, runs = 1 })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════════
-- P2: by hand
-- ═══════════════════════════════════════════════════════════════════════════
for _, cmdname in ipairs({ "Format", "FormatWrite", "FormatLock", "FormatWriteLock" }) do
  local writes = cmdname:find("Write") ~= nil
  for _, mode in ipairs(MODES) do
    local name = ("P2 :%s by hand, %s mode"):format(cmdname, mode)
    case(name, {
      skip = need_real,
      run = function(H)
        H.black()
        H.formatter_nvim()
        local buf = H.notebook(mode)
        H.run(cmdname, function()
          local r = rows_of(buf)
          local d = H.disk(H.path)
          if writes then return r[2] == "y = 2" and not vim.bo[buf].modified and d and d.c1 == "x = 1\ny = 2" end
          return r[2] == "y = 2"
        end)
        -- (FormatLock locks the scratch, never the notebook: it is editable all along)
        H.set("modifiable_end", vim.bo[buf].modifiable)
      end,
      verify = function(R, chk, dump)
        V.expect(name, R, chk, dump, {
          rows = ROWS_FMT, modified = not writes, disk = writes and DISK_FMT or DISK, runs = 1, mode = mode,
        })
        V.clean(name, R, chk, dump)
        if mode == "edit" then
          chk(name .. ": the notebook stays modifiable", R.set.modifiable_end == true, tostring(R.set.modifiable_end))
        end
      end,
    })
  end
end

for _, mode in ipairs(MODES) do
  local name = "P2 :silent Format by hand passes its modifiers on, " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.formatter_nvim()
      local buf = H.notebook(mode)
      H.run("silent Format", function() return rows_of(buf)[2] == "y = 2" end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS_FMT, modified = true, disk = DISK, runs = 1, mode = mode })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- the modifiers of the command reach the plugin's command (<q-mods>): formatter.nvim says nothing of a failed formatter
-- under :silent
case("P2 :silent Format passes its modifiers on: formatter.nvim's error of a failing formatter is not said", {
  skip = need_real,
  run = function(H)
    vim.opt.runtimepath:prepend(PLUG .. "/formatter.nvim")
    vim.cmd("runtime plugin/formatter.vim")
    require("formatter").setup({
      logging = true, log_level = vim.log.levels.WARN,
      filetype = { python = { function() return { exe = "sh", args = { "-c", "'echo oops >&2; exit 3'" }, stdin = true } end } },
    })
    H.notebook("edit")
    H.run("silent Format", nil, nil, 1500)
    H.set("notes_silent", vim.deepcopy(H.notes))
    H.run("Format", nil, nil, 1500)
  end,
  verify = function(R, chk, dump)
    local name = "P2 :silent Format"
    local function errs(notes)
      local n = 0
      for _, x in ipairs(notes or {}) do
        if (x[2] or 0) >= vim.log.levels.ERROR and x[1]:find("Failed to run formatter sh", 1, true) then n = n + 1 end
      end
      return n
    end
    chk(name .. ": the silent command said nothing of the failing formatter", errs(R.set.notes_silent) == 0, dump(R.set.notes_silent))
    chk(name .. ": the plain command said it once", errs(R.notes) == 1, dump(R.notes))
  end,
})

-- the buffer the plugin runs in is named after the notebook with its language's extension, and has its filetype: a
-- formatter that works from the file name (a parser picked by the extension) meets a file of the kernel's language
for _, lang in ipairs({ "python", "R" }) do
  local name = "P2 the plugin runs in a buffer named after the notebook with the " .. lang .. " extension"
  case(name, {
    skip = need_real,
    run = function(H)
      vim.opt.runtimepath:prepend(PLUG .. "/formatter.nvim")
      vim.cmd("runtime plugin/formatter.vim")
      local seen = {}
      local function probe()
        seen[#seen + 1] = {
          name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":t"), ft = vim.bo.filetype, bt = vim.bo.buftype,
          current = vim.api.nvim_get_current_buf(), rows = vim.api.nvim_buf_line_count(0),
          sw = vim.bo.shiftwidth, ts = vim.bo.tabstop, et = vim.bo.expandtab, tw = vim.bo.textwidth,
        }
        return { exe = "cat", stdin = true }
      end
      require("formatter").setup({ logging = true, log_level = vim.log.levels.WARN, filetype = { python = { probe }, r = { probe } } })
      local buf = H.notebook("edit", lang == "R" and SRC_R or SRC, lang == "R" and "R" or nil)
      H.set("nb_buf", buf)
      H.set("nb_rows", #rows_of(buf))
      -- (the options a formatter reads from its buffer are the notebook's)
      vim.bo[buf].shiftwidth, vim.bo[buf].tabstop, vim.bo[buf].expandtab, vim.bo[buf].textwidth = 3, 5, false, 71
      H.run("Format", nil, nil, 800)
      H.set("seen", seen)
    end,
    verify = function(R, chk, dump)
      local seen = R.set.seen or {}
      local want = lang == "R" and "nb.ipynb.r" or "nb.ipynb.py"
      chk(name .. ": the plugin's command ran once, in a buffer that is not the notebook, named " .. want .. ", of the notebook's filetype, as long as the notebook",
          #seen == 1 and seen[1].name == want and seen[1].ft == (lang == "R" and "r" or "python") and seen[1].current ~= R.set.nb_buf
          and seen[1].bt == "nofile" and seen[1].rows == R.set.nb_rows, dump({ seen, R.set.nb_buf, R.set.nb_rows }))
      chk(name .. ": it has the notebook's shiftwidth, tabstop, expandtab and textwidth",
          seen[1] and seen[1].sw == 3 and seen[1].ts == 5 and seen[1].et == false and seen[1].tw == 71, dump(seen))
      chk(name .. ": no row of the notebook changed", same(R.set.after, R.set.before), dump({ R.set.after, R.set.before }))
    end,
  })
end

-- the shadow commands complete as the plugins' own do (formatter.nvim's completion function is local to its script)
case("P2 completion of the commands on the notebook", {
  skip = need_real,
  run = function(H)
    H.black()
    H.formatter_nvim()
    H.neoformat()
    H.ale()
    local buf = H.notebook("edit")
    H.set("cmds", vim.tbl_keys(vim.api.nvim_buf_get_commands(buf, { builtin = false })))
    H.set("c_format", vim.fn.getcompletion("Format ", "cmdline"))
    H.set("c_format_bl", vim.fn.getcompletion("Format bl", "cmdline"))
    H.set("c_format_zz", vim.fn.getcompletion("Format zz", "cmdline"))
    H.set("c_neo", vim.fn.getcompletion("Neoformat b", "cmdline"))
    H.set("c_ale", vim.fn.getcompletion("ALEFix bla", "cmdline"))
  end,
  verify = function(R, chk, dump)
    local name = "P2 completion on the notebook"
    local cmds = R.set.cmds or {}
    table.sort(cmds)
    chk(name .. ": the six commands are the notebook's own", same(cmds, { "ALEFix", "Format", "FormatLock", "FormatWrite", "FormatWriteLock", "Neoformat" }), dump(cmds))
    chk(name .. ": :Format completes the formatters of the filetype", same(R.set.c_format, { "black" }) and same(R.set.c_format_bl, { "black" })
        and same(R.set.c_format_zz, {}), dump({ R.set.c_format, R.set.c_format_bl, R.set.c_format_zz }))
    chk(name .. ": :Neoformat and :ALEFix complete as the plugins do", same(R.set.c_neo, { "black" }) and vim.tbl_contains(R.set.c_ale or {}, "black"),
        dump({ R.set.c_neo, R.set.c_ale }))
  end,
})

-- a setting the plugin reads from the buffer it runs in is the notebook's: formatter.nvim's b:formatter_skip_buf
for _, mode in ipairs(MODES) do
  local name = "P2 b:formatter_skip_buf of the notebook is the scratch's, " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.formatter_nvim()
      local buf = H.notebook(mode)
      vim.b[buf].formatter_skip_buf = true
      H.run("Format", nil, nil, 1500)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS, modified = false, disk = DISK, runs = 0, mode = mode })
      V.clean(name, R, chk, dump)
    end,
  })
end

local ROWS_C1 = { "x = 1", "y = 2", OUT_SEP, "  out one  ", "  out two  ", CELL_SEP, "line one  ", "line two", CELL_SEP, "z = 3", "print(z)  " }
for _, mode in ipairs(MODES) do
  local name = ("P2 :'<,'>Format over c1 only, %s mode"):format(mode)
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.formatter_nvim()
      local buf = H.notebook(mode)
      -- the rows of c1 (1 and 2), as a visual selection leaves its marks
      vim.fn.setpos("'<", { buf, 1, 1, 0 })
      vim.fn.setpos("'>", { buf, 2, 1, 0 })
      H.run("'<,'>Format", function() return rows_of(buf)[2] == "y = 2" end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS_C1, modified = true, disk = DISK, runs = 1, mode = mode })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- formatter.nvim lays the result of a range at the rows of the range's own text (not at the range's place) when it
-- is not the first rows of the buffer: the same as it does in a file, which is the rule this case holds
case("P2 :'<,'>Format over c3 does to the notebook what it does to a .py file of the code view", {
  skip = need_real,
  run = function(H)
    H.black()
    H.formatter_nvim()
    local buf = H.notebook("edit")
    vim.fn.setpos("'<", { buf, 10, 1, 0 })
    vim.fn.setpos("'>", { buf, 11, 1, 0 })
    H.run("'<,'>Format", nil, nil, 1500)
    H.set("nb_after", rows_of(buf))
    H.set("nb_modified", vim.bo[buf].modified)
    vim.cmd("tabnew")
    local pb = H.pyfile()
    vim.fn.setpos("'<", { pb, 10, 1, 0 })
    vim.fn.setpos("'>", { pb, 11, 1, 0 })
    H.run("'<,'>Format", nil, nil, 1500)
    H.set("py_after", rows_of(pb))
  end,
  verify = function(R, chk, dump)
    local name = "P2 :'<,'>Format over c3 (notebook against .py)"
    local nb = R.set.nb_after or {}
    local code = { nb[1], nb[2], nb[10], nb[11] }
    local py = {}
    for _, l in ipairs(R.set.py_after or {}) do
      if l:find("%S") then py[#py + 1] = l end
    end
    chk(name .. ": the code rows are the .py file's", same(code, py), dump({ code, py }))
    chk(name .. ": every row outside the code cells is as it was", nb[3] == OUT_SEP and nb[4] == "  out one  " and nb[5] == "  out two  "
        and nb[6] == CELL_SEP and nb[7] == "line one  " and nb[8] == "line two" and nb[9] == CELL_SEP, dump(nb))
    V.clean(name, R, chk, dump)
  end,
})

for _, mode in ipairs(MODES) do
  local name = ("P2 an R notebook with styler, the README autocmd, %s mode"):format(mode)
  case(name, {
    skip = function()
      local rs, why = env_rscript()
      if not rs then return why end
    end,
    -- the env's Rscript, alone in a folder first on PATH, and its library
    child_env = function(dir)
      local rs = assert(env_rscript())
      vim.fn.mkdir(dir .. "/rbin", "p")
      assert(vim.uv.fs_symlink(rs, dir .. "/rbin/Rscript"))
      return { PATH = dir .. "/rbin:" .. vim.env.PATH, R_LIBS_USER = ENV .. "/r/lib" }
    end,
    run = function(H)
      H.formatter_nvim(true)
      H.format_autocmd(false)
      local buf = H.notebook(mode, SRC_R, "R")
      H.set("filetype", vim.bo[buf].filetype)
      H.run("write", function()
        local r = rows_of(buf)
        return r[1] == "x <- 1" and not vim.bo[buf].modified
      end, 20000)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS_R_FMT, modified = false, mode = mode })
      V.clean(name, R, chk, dump)
      chk(name .. ": the .ipynb holds the formatted code and c2 as it was",
          R.set.disk and R.set.disk.c1 == "x <- 1\ny <- c(1, 2)" and R.set.disk.c2 == "line one  \nline two"
          and R.set.disk.c3 == "f <- function(a) {\n  a + 1\n}", dump(R.set.disk))
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════════
-- P3: neoformat, undojoin | Neoformat on BufWritePre
-- ═══════════════════════════════════════════════════════════════════════════
for _, mode in ipairs(MODES) do
  local name = ("P3 neoformat, the README's BufWritePre undojoin | Neoformat, %s mode"):format(mode)
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.neoformat()
      H.neoformat_autocmd()
      local buf = H.notebook(mode)
      H.record(H.path)
      H.run("write")
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS_FMT, modified = false, disk = DISK_FMT, runs = 1, mode = mode })
      V.clean(name, R, chk, dump)
      chk(name .. ": no scratch buffer is left behind", R.set.scratches == 0, tostring(R.set.scratches))
      local ev = R.events or {}
      chk(name .. ": the file held the formatted code when BufWritePost ran (formatted before the buffer was read)",
          ev[2] and ev[2].event == "BufWritePost" and ev[2].disk and ev[2].disk.c1 == "x = 1\ny = 2", dump(ev))
    end,
  })
end

for _, mode in ipairs(MODES) do
  local name = "P3 :Neoformat! python black by hand, " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.neoformat()
      local buf = H.notebook(mode)
      H.run("Neoformat! python black", function() return rows_of(buf)[2] == "y = 2" end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS_FMT, modified = true, disk = DISK, runs = 1, mode = mode })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- (edit mode: a typed u in command mode is the plugin's own cell undo, not the undo of text)
for _, mode in ipairs({ "edit" }) do
  local name = "P3 an edit, :w and one typed u give the rows as before the edit, " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.neoformat()
      H.neoformat_autocmd()
      local buf = H.notebook(mode)
      -- the user's edit: c3's first row loses its spaces (black puts them back)
      H.CM.with_modifiable(buf, function()
        vim.api.nvim_buf_set_text(buf, 9, 0, 9, 5, { "z=3" })
      end)
      H.set("edited", rows_of(buf))
      H.run("write")
      H.set("saved_rows", rows_of(buf))
      vim.api.nvim_feedkeys("u", "xt", false)
      H.pause(300)
      H.set("undone", rows_of(buf))
      H.set("undone_modified", vim.bo[buf].modified)
    end,
    verify = function(R, chk, dump)
      V.clean(name, R, chk, dump)
      chk(name .. ": the save formatted the code", R.set.saved_rows and R.set.saved_rows[2] == "y = 2" and R.set.saved_rows[10] == "z = 3"
          and R.set.saved_rows[11] == "print(z)",
          dump(R.set.saved_rows))
      -- as the same setup does on a .py file: one u takes back the edit and the format together
      local before = vim.deepcopy(ROWS)
      chk(name .. ": one typed u gives the rows as they were before the edit", same(R.set.undone, before), dump({ R.set.undone, before }))
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════════
-- P4: ALE
-- ═══════════════════════════════════════════════════════════════════════════
for _, mode in ipairs(MODES) do
  local name = "P4 ALE, g:ale_fixers and g:ale_fix_on_save = 1, " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.ale()
      local buf = H.notebook(mode)
      H.record(H.path)
      H.run("write", function()
        local r = rows_of(buf)
        local d = H.disk(H.path)
        return r[2] == "y = 2" and not vim.bo[buf].modified and d and d.c1 == "x = 1\ny = 2"
      end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS_FMT, modified = false, disk = DISK_FMT, runs = 1, mode = mode })
      V.clean(name, R, chk, dump)
      local ev = R.events or {}
      chk(name .. ": the save fired its events once (the fix's own write fires none)", #ev == 2, dump(ev))
      chk(name .. ": ALE fixed the scratch of the code view, once, and never the notebook",
          #(R.set.fixpre or {}) == 1 and R.set.fixpre[1] ~= R.set.buf, dump({ R.set.fixpre, R.set.buf }))
    end,
  })

  local name2 = "P4 :ALEFix by hand, " .. mode .. " mode"
  case(name2, {
    skip = need_real,
    run = function(H)
      H.black()
      H.ale()
      local buf = H.notebook(mode)
      H.run("ALEFix", function() return rows_of(buf)[2] == "y = 2" end)
    end,
    verify = function(R, chk, dump)
      V.expect(name2, R, chk, dump, { rows = ROWS_FMT, modified = true, disk = DISK, runs = 1, mode = mode })
      V.clean(name2, R, chk, dump)
      chk(name2 .. ": ALE fixed the scratch of the code view, once, and never the notebook",
          #(R.set.fixpre or {}) == 1 and R.set.fixpre[1] ~= R.set.buf, dump({ R.set.fixpre, R.set.buf }))
    end,
  })

  local name3 = "P4 :x writes once and quits as it does for a .py file, " .. mode .. " mode"
  case(name3, {
    skip = need_real,
    run = function(H)
      H.black()
      H.ale()
      local buf = H.notebook(mode)
      H.record(H.path)
      -- the user's edit, so that :x writes
      H.CM.with_modifiable(buf, function()
        vim.api.nvim_buf_set_text(buf, 9, 5, 9, 5, { "  # edit" })
      end)
      H.set("messages_pre", vim.fn.execute("messages"))
      pcall(vim.cmd, "xit")
    end,
    verify = function(R, chk, dump)
      local ev = R.events or {}
      chk(name3 .. ": BufWritePre once and BufWritePost once", #ev == 2 and ev[1].event == "BufWritePre" and ev[2].event == "BufWritePost", dump(ev))
      chk(name3 .. ": the file holds the user's edit and no fix (ALE's own quit check)",
          ev[2] and ev[2].disk and ev[2].disk.c3 == "z = 3  # edit\nprint(z)  " and ev[2].disk.c1 == "x = 1  \ny=2", dump(ev[2] and ev[2].disk))
      -- (Neovim fires QuitPre after the write of :x and :wq, so ALE's own quit check does not hold its fix back on a file
      -- either: the fix starts after the write, in the scratch of the code view, and Neovim ends before its result)
      chk(name3 .. ": ALE started its fix once, in the scratch of the code view, as it does on a .py file",
          #(R.set.fixpre or {}) == 1 and R.set.fixpre[1] ~= R.set.buf, dump({ R.set.fixpre, R.set.buf }))
      chk(name3 .. ": no error or warning is notified", (function()
        for _, n in ipairs(R.notes or {}) do if (n[2] or 0) >= vim.log.levels.WARN then return false end end
        return true
      end)(), dump(R.notes))
    end,
  })
end

-- a second save fixes again: the notebook's b:ale_fix_on_save is as it was after the first (ALE's own autocmd of the save is
-- put to sleep for the event only)
for _, mode in ipairs(MODES) do
  local name = "P4 a second :w fixes again and b:ale_fix_on_save is as it was, " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.ale()
      local buf = H.notebook(mode)
      H.run("write", function()
        local d = H.disk(H.path)
        return rows_of(buf)[2] == "y = 2" and not vim.bo[buf].modified and d and d.c1 == "x = 1\ny = 2"
      end)
      H.set("b_after_first", vim.b[buf].ale_fix_on_save == nil and "unset" or vim.b[buf].ale_fix_on_save)
      H.CM.with_modifiable(buf, function() vim.api.nvim_buf_set_text(buf, 9, 0, 9, 5, { "z=3" }) end)
      H.run("write", function()
        local d = H.disk(H.path)
        return rows_of(buf)[10] == "z = 3" and not vim.bo[buf].modified and d and d.c3 == "z = 3\nprint(z)"
      end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS_FMT, modified = false, disk = DISK_FMT, mode = mode })
      chk(name .. ": the notebook has no b:ale_fix_on_save of its own after the save", R.set.b_after_first == "unset", dump(R.set.b_after_first))
      V.clean(name, R, chk, dump)
    end,
  })
end

-- ALE has no fixer for the filetype (javascript's only) and `g:ale_fix_on_save` is on: a save says nothing, as on a file
for _, mode in ipairs(MODES) do
  local name = "P4 ALE with no fixer for the filetype says nothing at :w, " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.ale()
      vim.g.ale_fixers = { javascript = { "eslint" } }
      local buf = H.notebook(mode)
      H.record(H.path)
      H.run("write", nil, nil, 1200)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS, modified = false, disk = DISK, mode = mode })
      V.clean(name, R, chk, dump)
      chk(name .. ": no \"No fixers\" line in :messages", (R.set.messages or ""):find("No fixers", 1, true) == nil, dump(R.set.messages))
    end,
  })
end

-- ALE's own quit check: a save right after QuitPre (:q on a modified buffer that a hook then writes, a quit mapping) starts no fix
local name_q = "P4 a save right after QuitPre starts no ALE fix"
case(name_q, {
  skip = need_real,
  run = function(H)
    H.black()
    H.ale()
    local buf = H.notebook("edit")
    vim.api.nvim_exec_autocmds("QuitPre", { buffer = buf })
    H.run("write", nil, nil, 1500)
  end,
  verify = function(R, chk, dump)
    V.expect(name_q, R, chk, dump, { rows = ROWS, modified = false, disk = DISK, runs = 0 })
    V.clean(name_q, R, chk, dump)
    chk(name_q .. ": ALE started no fix", #(R.set.fixpre or { 1 }) == 0, dump(R.set.fixpre))
  end,
})
case("P6 control: a save right after QuitPre starts no ALE fix on a .py file", {
  skip = need_real,
  run = function(H)
    H.black()
    H.ale()
    local buf = H.pyfile()
    vim.api.nvim_exec_autocmds("QuitPre", { buffer = buf })
    vim.api.nvim_buf_set_text(buf, 9, 5, 9, 5, { "  # edit" })
    H.run("write", nil, nil, 1500)
  end,
  verify = function(R, chk, dump)
    chk("P6 control QuitPre: ALE started no fix on the .py file", #(R.set.fixpre or { 1 }) == 0, dump(R.set.fixpre))
  end,
})

-- the README's own g:ale_fixers: '*' fixers only for a python notebook, which trim every row the fixers are given
local ROWS_TRIM = { "x = 1", "y=2", OUT_SEP, "  out one  ", "  out two  ", CELL_SEP, "line one  ", "line two", CELL_SEP, "z = 3", "print(z)" }
local DISK_TRIM = { c1 = "x = 1\ny=2", c2 = "line one  \nline two", c3 = "z = 3\nprint(z)" }
for _, mode in ipairs(MODES) do
  local name = "P4 ALE with the README's g:ale_fixers as they are ('*' trims), " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.ale(true)
      local buf = H.notebook(mode)
      H.record(H.path)
      H.run("write", function()
        local r = rows_of(buf)
        local d = H.disk(H.path)
        return r[1] == "x = 1" and not vim.bo[buf].modified and d and d.c1 == "x = 1\ny=2" and d.c3 == "z = 3\nprint(z)"
      end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS_TRIM, modified = false, disk = DISK_TRIM, mode = mode })
      V.clean(name, R, chk, dump)
      chk(name .. ": ALE fixed the scratch of the code view, once, and never the notebook",
          #(R.set.fixpre or {}) == 1 and R.set.fixpre[1] ~= R.set.buf, dump({ R.set.fixpre, R.set.buf }))
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════════
-- P5: lazy.nvim loads formatter.nvim on its command stub
-- ═══════════════════════════════════════════════════════════════════════════
for _, mode in ipairs(MODES) do
  local name = "P5 lazy.nvim loads formatter.nvim on the first :w, " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      vim.opt.runtimepath:prepend(PLUG .. "/lazy.nvim")
      -- (-u NONE leaves 'loadplugins' off, and lazy.nvim then sets nothing up)
      vim.go.loadplugins = true
      require("lazy").setup({
        {
          dir = PLUG .. "/formatter.nvim", name = "formatter.nvim", cmd = { "Format", "FormatWrite" },
          config = function()
            require("formatter").setup({
              logging = true, log_level = vim.log.levels.WARN,
              filetype = { python = { require("formatter.filetypes.python").black } },
            })
          end,
        },
      }, {
        root = H.dir .. "/lazy", lockfile = H.dir .. "/lazy-lock.json", install = { missing = false },
        checker = { enabled = false }, change_detection = { enabled = false, notify = false },
        performance = { rtp = { reset = false } }, rocks = { enabled = false }, ui = { border = "none" },
      })
      H.format_autocmd(false)
      local buf = H.notebook(mode)
      H.set("loaded_before", package.loaded["formatter.format"] ~= nil)
      H.record(H.path)
      H.run("write", function()
        local r = rows_of(buf)
        local d = H.disk(H.path)
        return r[2] == "y = 2" and not vim.bo[buf].modified and d and d.c1 == "x = 1\ny = 2"
      end)
      H.set("loaded_after", package.loaded["formatter.format"] ~= nil)
    end,
    verify = function(R, chk, dump)
      chk(name .. ": the plugin was not loaded before the first :w and was after", R.set.loaded_before == false and R.set.loaded_after == true,
          dump({ R.set.loaded_before, R.set.loaded_after }))
      V.expect(name, R, chk, dump, { rows = ROWS_FMT, modified = false, disk = DISK_FMT, runs = 1, mode = mode })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- lazy.nvim loads the plugin inside the save, from a hook (no command stub): the script is sourced inside an autocmd,
-- where no SourcePost fires; lazy.nvim says LazyLoad afterwards, and the command by hand after the save formats the code view
for _, mode in ipairs(MODES) do
  local name = "P5 lazy.nvim loads formatter.nvim inside the first save, :Format by hand after it, " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      vim.opt.runtimepath:prepend(PLUG .. "/lazy.nvim")
      vim.go.loadplugins = true
      require("lazy").setup({
        {
          dir = PLUG .. "/formatter.nvim", name = "formatter.nvim", lazy = true,
          config = function()
            require("formatter").setup({
              logging = true, log_level = vim.log.levels.WARN,
              filetype = { python = { require("formatter.filetypes.python").black } },
            })
          end,
        },
      }, {
        root = H.dir .. "/lazy", lockfile = H.dir .. "/lazy-lock.json", install = { missing = false },
        checker = { enabled = false }, change_detection = { enabled = false, notify = false },
        performance = { rtp = { reset = false } }, rocks = { enabled = false }, ui = { border = "none" },
      })
      local buf = H.notebook(mode)
      vim.api.nvim_create_autocmd("BufWritePost", {
        callback = function() require("lazy").load({ plugins = { "formatter.nvim" } }) end,
      })
      H.run("write", function() return package.loaded["formatter"] ~= nil end)
      H.set("loaded_in_save", package.loaded["formatter"] ~= nil)
      H.set("rows_after_save", rows_of(buf))
      H.run("Format", function() return rows_of(buf)[2] == "y = 2" end)
    end,
    verify = function(R, chk, dump)
      chk(name .. ": the plugin was loaded by the save", R.set.loaded_in_save == true, tostring(R.set.loaded_in_save))
      chk(name .. ": the save did not change a row", same(R.set.rows_after_save, ROWS), dump(R.set.rows_after_save))
      V.expect(name, R, chk, dump, { rows = ROWS_FMT, modified = true, runs = 1, mode = mode })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- a plugin put on the runtime path and sourced after the notebook opened (:packadd, a loader of another kind than
-- lazy.nvim), then run by hand before any save: its commands are on the notebook as its script is sourced
for _, mode in ipairs(MODES) do
  local name = "P5 formatter.nvim loaded after the notebook opened, :Format by hand, " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      local buf = H.notebook(mode)
      H.formatter_nvim()
      H.run("Format", function() return rows_of(buf)[2] == "y = 2" end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = ROWS_FMT, modified = true, disk = DISK, runs = 1, mode = mode })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════════
-- P6: controls
-- ═══════════════════════════════════════════════════════════════════════════
local function nonblank(text)
  local out = {}
  for l in (text or ""):gmatch("([^\n]*)\n?") do
    if l:find("%S") then out[#out + 1] = l end
  end
  return out
end

case("P6 control: formatter.nvim on a .py file of the code view", {
  skip = need_real,
  run = function(H)
    H.black()
    H.formatter_nvim()
    H.format_autocmd(false)
    local buf = H.pyfile()
    H.run("write", function()
      local f = io.open(H.path)
      local t = f and f:read("*a") or ""
      if f then f:close() end
      return t:find("y = 2", 1, true) ~= nil and not vim.bo[buf].modified
    end)
  end,
  verify = function(R, chk, dump)
    local name = "P6 control: formatter.nvim on a .py file"
    chk(name .. ": the code rows are the notebook's formatted code", same(nonblank(R.set.file), CODE_FMT), dump(nonblank(R.set.file)))
    chk(name .. ": black ran once", R.set.runs == 1, tostring(R.set.runs))
    V.clean(name, R, chk, dump)
  end,
})

case("P6 control: neoformat on a .py file of the code view", {
  skip = need_real,
  run = function(H)
    H.black()
    H.neoformat()
    H.neoformat_autocmd()
    local buf = H.pyfile()
    H.run("write")
    H.set("lines", rows_of(buf))
  end,
  verify = function(R, chk, dump)
    local name = "P6 control: neoformat on a .py file"
    chk(name .. ": the code rows are the notebook's formatted code", same(nonblank(R.set.file), CODE_FMT), dump(nonblank(R.set.file)))
    chk(name .. ": black ran once", R.set.runs == 1, tostring(R.set.runs))
    V.clean(name, R, chk, dump)
  end,
})

case("P6 control: neoformat's undojoin on a .py file of the code view", {
  skip = need_real,
  run = function(H)
    H.black()
    H.neoformat()
    H.neoformat_autocmd()
    local buf = H.pyfile()
    vim.api.nvim_buf_set_text(buf, 9, 0, 9, 5, { "z=3" })
    H.run("write")
    H.set("saved_rows", rows_of(buf))
    vim.api.nvim_feedkeys("u", "xt", false)
    H.pause(300)
    H.set("undone", rows_of(buf))
  end,
  verify = function(R, chk, dump)
    local name = "P6 control: neoformat's undojoin on a .py file"
    chk(name .. ": the save formatted the file", same(nonblank(table.concat(R.set.saved_rows or {}, "\n")), CODE_FMT), dump(R.set.saved_rows))
    chk(name .. ": one typed u gives the rows as they were before the edit", same(R.set.undone, R.set.before), dump({ R.set.undone, R.set.before }))
  end,
})

case("P6 control: ALE on a .py file of the code view", {
  skip = need_real,
  run = function(H)
    H.black()
    H.ale()
    local buf = H.pyfile()
    H.run("write", function()
      local f = io.open(H.path)
      local t = f and f:read("*a") or ""
      if f then f:close() end
      return t:find("y = 2", 1, true) ~= nil and not vim.bo[buf].modified
    end)
  end,
  verify = function(R, chk, dump)
    local name = "P6 control: ALE on a .py file"
    chk(name .. ": the code rows are the notebook's formatted code", same(nonblank(R.set.file), CODE_FMT), dump(nonblank(R.set.file)))
    chk(name .. ": black ran once", R.set.runs == 1, tostring(R.set.runs))
    V.clean(name, R, chk, dump)
  end,
})

case("P6 control: ALE with the README's g:ale_fixers on a .py file of the code view", {
  skip = need_real,
  run = function(H)
    H.ale(true)
    local buf = H.pyfile()
    H.run("write", function()
      local f = io.open(H.path)
      local t = f and f:read("*a") or ""
      if f then f:close() end
      return t:find("x = 1\ny=2", 1, true) ~= nil and not vim.bo[buf].modified
    end)
  end,
  verify = function(R, chk, dump)
    local name = "P6 control: ALE with the README's g:ale_fixers on a .py file"
    chk(name .. ": the code rows are the notebook's trimmed code", same(nonblank(R.set.file), { "x = 1", "y=2", "z = 3", "print(z)" }),
        dump(nonblank(R.set.file)))
    V.clean(name, R, chk, dump)
  end,
})

case("P6 control: ALE :x on a .py file of the code view", {
  skip = need_real,
  run = function(H)
    H.black()
    H.ale()
    local buf = H.pyfile()
    vim.api.nvim_buf_set_text(buf, 9, 5, 9, 5, { "  # edit" })
    pcall(vim.cmd, "xit")
  end,
  verify = function(R, chk, dump)
    local name = "P6 control: ALE :x on a .py file"
    chk(name .. ": ALE started its fix once (the write is over when the quit check could hold it back)", #(R.set.fixpre or {}) == 1,
        dump(R.set.fixpre))
    chk(name .. ": the file holds the user's edit and no fix", R.set.file ~= nil and R.set.file:find("z = 3  # edit", 1, true) ~= nil
        and R.set.file:find("x = 1  \ny=2", 1, true) ~= nil, dump(R.set.file))
  end,
})

for _, mode in ipairs(MODES) do
  local name = "P6 a user's own Format command is not shadowed, FormatWrite is, " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.formatter_nvim()
      -- the user's own command, after the plugin's: it replaces the global Format
      local called = {}
      vim.api.nvim_create_user_command("Format", function() called[#called + 1] = vim.api.nvim_get_current_buf() end, { force = true })
      local buf = H.notebook(mode)
      local cmds = vim.api.nvim_buf_get_commands(buf, { builtin = false })
      H.set("local_cmds", vim.tbl_keys(cmds))
      pcall(vim.cmd, "Format")
      H.set("called", called)
      H.set("rows_after_user_format", rows_of(buf))
      H.run("FormatWrite", function() return rows_of(buf)[2] == "y = 2" and not vim.bo[buf].modified end)
    end,
    verify = function(R, chk, dump)
      local lc = R.set.local_cmds or {}
      table.sort(lc)
      chk(name .. ": FormatWrite is a command of the notebook, Format is not", vim.tbl_contains(lc, "FormatWrite") and not vim.tbl_contains(lc, "Format"), dump(lc))
      chk(name .. ": :Format ran the user's command and changed no row", #(R.set.called or {}) == 1 and same(R.set.rows_after_user_format, ROWS),
          dump({ R.set.called, R.set.rows_after_user_format }))
      V.expect(name, R, chk, dump, { rows = ROWS_FMT, modified = false, disk = DISK_FMT, runs = 1, mode = mode })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════════
-- P7: outputs arriving while an asynchronous formatter runs
-- ═══════════════════════════════════════════════════════════════════════════
local ARRIVED = { "x = 1", "y = 2", OUT_SEP, "  new output", CELL_SEP, "line one  ", "line two", CELL_SEP, "z = 3", "print(z)" }
for _, mode in ipairs(MODES) do
  local name = "P7 ALE's fix on save while outputs arrive, " .. mode .. " mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black(0.6)
      H.ale()
      local buf = H.notebook(mode)
      local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
      H.record(H.path)
      local ok, err = pcall(vim.cmd, "write")
      H.set("ok", ok)
      H.set("err", (not ok) and tostring(err) or nil)
      local tick0 = vim.api.nvim_buf_get_changedtick(buf)
      -- outputs drawn while the fixer runs: the plugin's own drawing changes the rows and the changedtick
      O.arrive(buf, 1, "new output\n")
      H.set("settled", O.settled(buf, 4000))
      H.set("tick_moved", vim.api.nvim_buf_get_changedtick(buf) ~= tick0)
      H.set("rows_mid", rows_of(buf))
      H.set("black_started", H.runs())
      H.set("met", H.wait(function()
        local d = H.disk(H.path)
        return rows_of(buf)[2] == "y = 2" and not vim.bo[buf].modified and d and d.c1 == "x = 1\ny = 2"
      end, 10000))
      H.pause(500)
      H.snapshot()
    end,
    verify = function(R, chk, dump)
      chk(name .. ": the outputs were drawn while the fixer ran (the notebook's changedtick moved, rows changed)",
          R.set.tick_moved == true and R.set.settled == true and R.set.rows_mid and R.set.rows_mid[4] == "  new output", dump({ R.set.tick_moved, R.set.settled, R.set.rows_mid }))
      V.expect(name, R, chk, dump, { rows = ARRIVED, modified = false, runs = 1, mode = mode })
      chk(name .. ": the .ipynb holds the fixed code", R.set.disk and R.set.disk.c1 == "x = 1\ny = 2" and R.set.disk.c3 == "z = 3\nprint(z)"
          and R.set.disk.c2 == "line one  \nline two", dump(R.set.disk))
      V.clean(name, R, chk, dump)
    end,
  })

  local nameb = "P7 control: a code row typed while ALE fixes gets the one warning, " .. mode .. " mode"
  case(nameb, {
    skip = need_real,
    run = function(H)
      H.black(0.6)
      H.ale()
      local buf = H.notebook(mode)
      local ok, err = pcall(vim.cmd, "write")
      H.set("ok", ok)
      H.set("err", (not ok) and tostring(err) or nil)
      H.CM.with_modifiable(buf, function()
        vim.api.nvim_buf_set_text(buf, 9, 5, 9, 5, { "  # typed" })
      end)
      H.set("typed", rows_of(buf))
      -- the warning comes with the formatter's result (H.wait waits for its black to end), and a second one
      -- would come right after it
      H.wait(function() return #H.warnings() > 0 end, 2000)
      H.pause(400)
      H.snapshot()
    end,
    verify = function(R, chk, dump)
      local warns = {}
      for _, n in ipairs(R.notes or {}) do
        if (n[2] or 0) >= vim.log.levels.WARN then warns[#warns + 1] = n[1] end
      end
      chk(nameb .. ": one warning says the notebook changed and the result was not applied",
          #warns == 1 and warns[1] == "jupynvim: the notebook changed while ale formatted it; the result was not applied", dump(warns))
      chk(nameb .. ": the user's edit stays and nothing of the fix is applied", same(R.set.after, R.set.typed), dump({ R.set.after, R.set.typed }))
    end,
  })

  local namec = "P7 formatter.nvim while outputs arrive, " .. mode .. " mode"
  case(namec, {
    skip = need_real,
    run = function(H)
      H.black(0.6)
      H.formatter_nvim()
      H.format_autocmd(false)
      local buf = H.notebook(mode)
      local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
      local ok, err = pcall(vim.cmd, "write")
      H.set("ok", ok)
      H.set("err", (not ok) and tostring(err) or nil)
      local tick0 = vim.api.nvim_buf_get_changedtick(buf)
      O.arrive(buf, 1, "new output\n")
      H.set("settled", O.settled(buf, 4000))
      H.set("tick_moved", vim.api.nvim_buf_get_changedtick(buf) ~= tick0)
      H.set("rows_mid", rows_of(buf))
      H.set("met", H.wait(function()
        local d = H.disk(H.path)
        return rows_of(buf)[2] == "y = 2" and not vim.bo[buf].modified and d and d.c1 == "x = 1\ny = 2"
      end, 10000))
      H.pause(500)
      H.snapshot()
    end,
    verify = function(R, chk, dump)
      chk(namec .. ": the outputs were drawn while the formatter ran", R.set.tick_moved == true and R.set.settled == true
          and R.set.rows_mid and R.set.rows_mid[4] == "  new output", dump({ R.set.tick_moved, R.set.settled, R.set.rows_mid }))
      V.expect(namec, R, chk, dump, { rows = ARRIVED, modified = false, runs = 1, mode = mode })
      chk(namec .. ": the .ipynb holds the formatted code", R.set.disk and R.set.disk.c1 == "x = 1\ny = 2" and R.set.disk.c3 == "z = 3\nprint(z)"
          and R.set.disk.c2 == "line one  \nline two", dump(R.set.disk))
      V.clean(namec, R, chk, dump)
    end,
  })

  local named = "P7 control: a code row typed while formatter.nvim formats gets the one warning, " .. mode .. " mode"
  case(named, {
    skip = need_real,
    run = function(H)
      H.black(0.6)
      H.formatter_nvim()
      H.format_autocmd(false)
      local buf = H.notebook(mode)
      local ok, err = pcall(vim.cmd, "write")
      H.set("ok", ok)
      H.set("err", (not ok) and tostring(err) or nil)
      H.CM.with_modifiable(buf, function()
        vim.api.nvim_buf_set_text(buf, 9, 5, 9, 5, { "  # typed" })
      end)
      H.set("typed", rows_of(buf))
      -- the warning comes with the formatter's result (H.wait waits for its black to end), and a second one
      -- would come right after it
      H.wait(function() return #H.warnings() > 0 end, 2000)
      H.pause(400)
      H.snapshot()
    end,
    verify = function(R, chk, dump)
      local warns = {}
      for _, n in ipairs(R.notes or {}) do
        if (n[2] or 0) >= vim.log.levels.WARN then warns[#warns + 1] = n[1] end
      end
      chk(named .. ": one warning says the notebook changed and the result was not applied",
          #warns == 1 and warns[1] == "jupynvim: the notebook changed while formatter.nvim formatted it; the result was not applied", dump(warns))
      chk(named .. ": the user's edit stays and nothing of the format is applied", same(R.set.after, R.set.typed), dump({ R.set.after, R.set.typed }))
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════════
-- P8: a notebook that starts with a markdown cell and has markdown between its code cells
-- ═══════════════════════════════════════════════════════════════════════════
-- The common shape of a notebook (a title cell, then code and markdown in turn). black takes a file's leading blank
-- rows away, cuts a run of blank rows to two and adds two blank rows before a def, so a formatter given the rows
-- outside the code cells as blank rows answers with rows that no longer line up with the cells: each formatted row
-- has to land in its own cell, and a result is applied whole or not at all.
local S5 = {
  { "markdown", "# Title", id = "c1" }, { "code", "x=1", id = "c2" },
  { "markdown", "## Part two", id = "c3" }, { "code", "y=2", id = "c4" },
}
local S5_ROWS = { "# Title", CELL_SEP, "x=1", CELL_SEP, "## Part two", CELL_SEP, "y=2" }
local S5_FMT = { "# Title", CELL_SEP, "x = 1", CELL_SEP, "## Part two", CELL_SEP, "y = 2" }
local S5_DISK = { c1 = "# Title", c2 = "x=1", c3 = "## Part two", c4 = "y=2" }
local S5_DISK_FMT = { c1 = "# Title", c2 = "x = 1", c3 = "## Part two", c4 = "y = 2" }
local S1 = {
  { "markdown", "# Title", id = "c1" }, { "code", "x = 1  \ny=2", id = "c2" },
  { "markdown", "Some text", id = "c3" }, { "code", "def f( a ):\n  return a", id = "c4" },
}
local S1_FMT = { "# Title", CELL_SEP, "x = 1", "y = 2", CELL_SEP, "Some text", CELL_SEP, "def f(a):", "    return a" }
local S1_DISK = { c1 = "# Title", c2 = "x = 1  \ny=2", c3 = "Some text", c4 = "def f( a ):\n  return a" }
local S1_DISK_FMT = { c1 = "# Title", c2 = "x = 1\ny = 2", c3 = "Some text", c4 = "def f(a):\n    return a" }
-- a magic row inside a code cell, an output under it, a markdown hard break
local S7 = {
  { "markdown", "# Title", id = "c1" },
  { "code", "%matplotlib inline\nimport os\nx=1", id = "c2", outputs = { { output_type = "stream", name = "stdout", text = "o1  \n" } } },
  { "markdown", "## Next  \nmore", id = "c3" }, { "code", "def f( a ):\n  return a", id = "c4" },
}
local S7_FMT = { "# Title", CELL_SEP, "%matplotlib inline", "import os", "", "x = 1", OUT_SEP, "  o1  ", CELL_SEP,
                 "## Next  ", "more", CELL_SEP, "def f(a):", "    return a" }
local S7_DISK_FMT = { c1 = "# Title", c2 = "%matplotlib inline\nimport os\n\nx = 1", c3 = "## Next  \nmore", c4 = "def f(a):\n    return a" }
-- code first: a cell of imports (black puts a blank row after them, inside the cell), a markdown cell of three rows
-- (black cuts the run of rows before the def to two), a def cell, and a markdown cell after the last code cell
local C3 = {
  { "code", "import os\nx=1", id = "c1" }, { "markdown", "## Notes\nline two\nline three", id = "c2" },
  { "code", "def f( a ):\n  return a", id = "c3" }, { "markdown", "End", id = "c4" },
}
local C3_FMT = { "import os", "", "x = 1", CELL_SEP, "## Notes", "line two", "line three", CELL_SEP, "def f(a):", "    return a", CELL_SEP, "End" }
local C3_DISK_FMT = { c1 = "import os\n\nx = 1", c2 = "## Notes\nline two\nline three", c3 = "def f(a):\n    return a", c4 = "End" }
-- S1 with two output rows under c2 (their trailing spaces stay)
local O = {
  S1[1], { "code", "x = 1  \ny=2", id = "c2", outputs = { { output_type = "stream", name = "stdout", text = "o1  \no2  \n" } } },
  S1[3], S1[4],
}
local O_FMT = { "# Title", CELL_SEP, "x = 1", "y = 2", OUT_SEP, "  o1  ", "  o2  ", CELL_SEP, "Some text", CELL_SEP, "def f(a):", "    return a" }

-- each plugin: its setup as its README says (with the save hook when `save`), and the command typed by hand
local P8_PLUGINS = {
  { "formatter.nvim", function(H, save) H.formatter_nvim(); if save then H.format_autocmd(false) end end, "Format" },
  { "neoformat", function(H, save) H.neoformat(); if save then H.neoformat_autocmd() end end, "Neoformat" },
  { "ALE", function(H, save) H.ale(); if not save then vim.g.ale_fix_on_save = 0 end end, "ALEFix" },
  { "conform", function(H, save) H.conform(save) end, "lua require('conform').format()" },
}

for _, pl in ipairs(P8_PLUGINS) do
  local who, setup, by_hand = pl[1], pl[2], pl[3]
  for _, sh in ipairs({
    { "S5 (markdown, code, markdown, code)", S5, S5_FMT, S5_DISK_FMT, "command", function(r) return r[7] == "y = 2" end },
    { "S1 (markdown, code, markdown, code def)", S1, S1_FMT, S1_DISK_FMT, "edit", function(r) return r[9] == "    return a" end },
    { "C3 (code of imports, markdown of three rows, code def, markdown)", C3, C3_FMT, C3_DISK_FMT, "command",
      function(r) return r[10] == "    return a" end },
    { "O (S1 with two output rows under c2)", O, O_FMT, S1_DISK_FMT, "edit", function(r) return r[12] == "    return a" end },
  }) do
    local label, cells, want_rows, want_disk, mode, done = sh[1], sh[2], sh[3], sh[4], sh[5], sh[6]
    local name = ("P8 %s on :w, notebook %s, %s mode"):format(who, label, mode)
    case(name, {
      skip = need_real,
      run = function(H)
        H.black()
        setup(H, true)
        local buf = H.notebook(mode, cells)
        H.run("write", function()
          local d = H.disk(H.path)
          return done(rows_of(buf)) and not vim.bo[buf].modified and d and same(d, want_disk)
        end)
      end,
      verify = function(R, chk, dump)
        V.expect(name, R, chk, dump, { rows = want_rows, modified = false, disk = want_disk, mode = mode })
        V.clean(name, R, chk, dump)
      end,
    })
  end
  local name = ("P8 %s by hand (:%s), notebook S1 (markdown, code, markdown, code def), command mode"):format(who, by_hand)
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      setup(H, false)
      local buf = H.notebook("command", S1)
      H.run(by_hand, function() return rows_of(buf)[9] == "    return a" end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = S1_FMT, modified = true, disk = S1_DISK, mode = "command" })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- a magic row inside a code cell and an output under it: they keep their text and place
for _, pl in ipairs({ P8_PLUGINS[1], P8_PLUGINS[4] }) do
  local who, setup = pl[1], pl[2]
  local name = ("P8 %s on :w, a magic row and an output in a code cell between markdown cells, edit mode"):format(who)
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      setup(H, true)
      local buf = H.notebook("edit", S7)
      H.run("write", function()
        local d = H.disk(H.path)
        return rows_of(buf)[14] == "    return a" and not vim.bo[buf].modified and d and d.c2 == S7_DISK_FMT.c2
      end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = S7_FMT, modified = false, disk = S7_DISK_FMT, mode = "edit" })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- The rows outside the code cells are comments in what a formatter is given, and black and ruff keep a run of comment
-- rows directly above a def, a class or a decorator with it: two blank rows go above the whole run. A cell whose last
-- rows are comments (commented-out code: `# df.head()`) would have them joined to the marks of the rows after it and
-- to the next cell's def, and get two blank rows between its code and its comments, which a .py file of the code view
-- (where those rows are blank) does not get. Each shape gives each code cell what that .py file gives it.
-- (F8: the cells next to each other, a separator row between them; G1: a markdown cell between, several rows of marks;
-- G2: a decorated class; M: magic rows after imports and after a def, where the formatter's blank rows would land
-- next to a row it did not see.)
local F8 = { { "code", "x=1\n# end", id = "c1" }, { "code", "def f( a ):\n  return a", id = "c2" } }
local F8_FMT = { "x = 1", "# end", CELL_SEP, "def f(a):", "    return a" }
local F8_DISK_FMT = { c1 = "x = 1\n# end", c2 = "def f(a):\n    return a" }
local G1 = {
  { "markdown", "# T", id = "c1" }, { "code", "df = 1\n# df.head()", id = "c2" },
  { "markdown", "## Helpers", id = "c3" }, { "code", "def clean( d ):\n  return d", id = "c4" },
}
local G1_FMT = { "# T", CELL_SEP, "df = 1", "# df.head()", CELL_SEP, "## Helpers", CELL_SEP, "def clean(d):", "    return d" }
local G1_DISK_FMT = { c1 = "# T", c2 = "df = 1\n# df.head()", c3 = "## Helpers", c4 = "def clean(d):\n    return d" }
local G2 = {
  { "code", "import dataclasses\nx=1\n# print(x)", id = "c1" },
  { "code", "@dataclasses.dataclass\nclass A:\n    a: int = 1", id = "c2" },
}
local G2_FMT = { "import dataclasses", "", "x = 1", "# print(x)", CELL_SEP, "@dataclasses.dataclass", "class A:", "    a: int = 1" }
local G2_DISK_FMT = { c1 = "import dataclasses\n\nx = 1\n# print(x)", c2 = "@dataclasses.dataclass\nclass A:\n    a: int = 1" }
local M8 = {
  { "code", "import os\nimport sys\n%matplotlib inline", id = "c1" },
  { "code", "def f( a ):\n  return a\n%timeit f(1)", id = "c2" }, { "markdown", "End", id = "c3" },
}
local M8_FMT = { "import os", "import sys", "%matplotlib inline", CELL_SEP, "def f(a):", "    return a", "%timeit f(1)", CELL_SEP, "End" }
local M8_DISK_FMT = { c1 = "import os\nimport sys\n%matplotlib inline", c2 = "def f(a):\n    return a\n%timeit f(1)", c3 = "End" }

for _, pl in ipairs(P8_PLUGINS) do
  local who, setup = pl[1], pl[2]
  for _, sh in ipairs({
    { "F8 (a cell ending in a comment row, a def cell right after it)", F8, F8_FMT, F8_DISK_FMT, "command",
      function(r) return r[5] == "    return a" end },
    { "G1 (a cell ending in a comment row, markdown, a def cell)", G1, G1_FMT, G1_DISK_FMT, "edit",
      function(r) return r[9] == "    return d" end },
    { "G2 (imports, a cell ending in a comment row, a decorated class cell)", G2, G2_FMT, G2_DISK_FMT, "command",
      function(r) return r[3] == "x = 1" end },
    { "M8 (a magic row after imports, a magic row after a def)", M8, M8_FMT, M8_DISK_FMT, "edit",
      function(r) return r[6] == "    return a" end },
  }) do
    local label, cells, want_rows, want_disk, mode, done = sh[1], sh[2], sh[3], sh[4], sh[5], sh[6]
    local name = ("P8 %s on :w, notebook %s, %s mode"):format(who, label, mode)
    case(name, {
      skip = need_real,
      run = function(H)
        H.black()
        setup(H, true)
        local buf = H.notebook(mode, cells)
        H.run("write", function()
          local d = H.disk(H.path)
          return done(rows_of(buf)) and not vim.bo[buf].modified and d and same(d, want_disk)
        end)
      end,
      verify = function(R, chk, dump)
        V.expect(name, R, chk, dump, { rows = want_rows, modified = false, disk = want_disk, mode = mode })
        V.clean(name, R, chk, dump)
      end,
    })
  end
end

-- the same with ruff's formatter (LazyVim's for Python, through conform): ruff keeps a comment row with the statement
-- right below it unless a blank row stands between them, and puts the blank row it wants after imports above such
-- comments, so a cell of imports ending in a commented-out import would get a blank row inside it
local R1 = { { "code", "import os\n# import sys", id = "c1" }, { "code", "x=1", id = "c2" } }
local R1_FMT = { "import os", "# import sys", CELL_SEP, "x = 1" }
local R1_DISK_FMT = { c1 = "import os\n# import sys", c2 = "x = 1" }
local function ruff_format(_, _, lines, cb)
  local r = vim.system({ ENV .. "/py/bin/ruff", "format", "--stdin-filename", "nb.py", "-" },
    { stdin = table.concat(lines, "\n") .. "\n" }):wait()
  if r.code ~= 0 then return cb(r.stderr) end
  local out = vim.split(r.stdout, "\n")
  if out[#out] == "" then out[#out] = nil end
  cb(nil, out)
end
for _, sh in ipairs({
  { "F8 (a cell ending in a comment row, a def cell right after it)", F8, F8_FMT, F8_DISK_FMT, "edit",
    function(r) return r[5] == "    return a" end },
  { "G1 (a cell ending in a comment row, markdown, a def cell)", G1, G1_FMT, G1_DISK_FMT, "command",
    function(r) return r[9] == "    return d" end },
  { "R1 (imports ending in a commented-out import, a cell right after it)", R1, R1_FMT, R1_DISK_FMT, "edit",
    function(r) return r[4] == "x = 1" end },
}) do
  local label, cells, want_rows, want_disk, mode, done = sh[1], sh[2], sh[3], sh[4], sh[5], sh[6]
  local name = ("P8 conform with ruff format on :w, notebook %s, %s mode"):format(label, mode)
  case(name, {
    skip = need_real,
    run = function(H)
      H.conform(true, { format = ruff_format })
      local buf = H.notebook(mode, cells)
      H.run("write", function()
        local d = H.disk(H.path)
        return done(rows_of(buf)) and not vim.bo[buf].modified and d and same(d, want_disk)
      end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = want_rows, modified = false, disk = want_disk, mode = mode })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- what a formatter is given for F8 and G1 (a blank row between a cell's last comment row and the marks after it: a row
-- of its own where one row stands between the cells, the first of the marks' rows where several do), and the edits that
-- write black's result back: each on the rows of one code cell, none on a row a mark or that blank row stands for
case("P8 the view of F8 and G1, and the edits of black's result, lie on the code cells' rows only", {
  skip = need_real,
  run = function(H)
    local HK = require("jupynvim.lsp.savehooks")
    local CV = require("jupynvim.lsp.codeview")
    local out = {}
    for _, sh in ipairs({ { "F8", F8 }, { "G1", G1 } }) do
      local buf = H.open(H.nb(sh[2], "view" .. sh[1]))
      local v = HK.view(buf)
      local r = vim.system({ ENV .. "/py/bin/black", "-q", "-" }, { stdin = table.concat(v.rows, "\n") .. "\n" }):wait()
      local res = vim.split(r.stdout or "", "\n")
      if res[#res] == "" then res[#res] = nil end
      local edits = HK.result_edits(buf, v, res) or {}
      local spans, inside = {}, true
      local lay = CV.layout(buf)
      for _, e in ipairs(edits) do
        local s0, e0 = e.range.start.line, e.range["end"].line
        spans[#spans + 1] = { s0, e0 }
        local c = CV.cell_at(lay, s0)
        if not (c and c.type == "code" and s0 >= c.start and e0 <= c.stop) then inside = false end
      end
      local pads = {}
      for k in pairs(v.pad) do pads[#pads + 1] = k end
      out[sh[1]] = { rows = v.rows, vrow = v.vrow, pads = pads, spans = spans, inside = inside, n = #edits }
    end
    H.set("views", out)
  end,
  verify = function(R, chk, dump)
    local name = "P8 the view of F8 and G1"
    local w = R.set.views or {}
    local f8, g1 = w.F8 or {}, w.G1 or {}
    local f8r, g1r = f8.rows or {}, g1.rows or {}
    chk(name .. ": F8's view has a row of its own between c1's comment row and the mark of the separator",
        #f8r == 6 and f8r[2] == "# end" and f8r[3] == "" and f8r[4]:find("jnv:", 1, true) ~= nil and f8r[5] == "def f( a ):"
        and #(f8.pads or {}) == 0 and same(f8.vrow, { 1, 2, 4, 5, 6 }), dump(f8))
    chk(name .. ": G1's view has the separator after c2 blank, unmarked, and every row in its place",
        #g1r == 9 and g1r[4] == "# df.head()" and g1r[5] == "" and g1r[6]:find("jnv:", 1, true) ~= nil and g1r[8] == "def clean( d ):"
        and same(g1.pads, { 5 }) and same(g1.vrow, { 1, 2, 3, 4, 5, 6, 7, 8, 9 }), dump(g1))
    chk(name .. ": black's result gives edits, each on the rows of one code cell",
        (f8.n or 0) > 0 and (g1.n or 0) > 0 and f8.inside == true and g1.inside == true, dump({ f8.spans, g1.spans }))
    chk(name .. ": the case ran to the end in its Neovim", R.error == nil, tostring(R.error))
  end,
})

-- a row black cannot parse below a cell that ends in a comment row and a markdown cell: formatter.nvim's error names
-- the row of the notebook, as for a .py file of the code view (the blank row before the marks is the first of their rows)
do
  local G1_BAD = { G1[1], G1[2], G1[3], { "code", "def clean( d ):\n  return d d", id = "c4" } }
  local name = "P8 formatter.nvim on :w, a row black cannot parse in G1's def cell: the error names the notebook's row, edit mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.formatter_nvim()
      H.format_autocmd(false)
      local buf = H.notebook("edit", G1_BAD)
      H.run("write", function()
        for _, n in ipairs(H.notes) do
          if tostring(n[1]):find("Failed to run formatter", 1, true) then return true end
        end
        return false
      end)
    end,
    verify = function(R, chk, dump)
      local errs = {}
      for _, n in ipairs(R.notes or {}) do
        if (n[2] or 0) >= vim.log.levels.WARN then errs[#errs + 1] = tostring(n[1]) end
      end
      chk(name .. ": one error, black's, naming row 9 (the bad row's row in the notebook and in the .py file)",
          #errs == 1 and errs[1]:find("Failed to run formatter black", 1, true) ~= nil and errs[1]:find("%.ipynb%.py:9:11") ~= nil,
          dump(errs))
      V.expect(name, R, chk, dump, {
        rows = { "# T", CELL_SEP, "df = 1", "# df.head()", CELL_SEP, "## Helpers", CELL_SEP, "def clean( d ):", "  return d d" },
        modified = false, mode = "edit",
      })
    end,
  })
end

-- formatter.nvim over a range typed by hand on rows below a cell that ends in a comment row (what the plugin is given
-- has a row there that the notebook has not): the plugin is given the rows of the range, as from a .py file of the code
-- view (a formatter that copies its input and keeps it says which rows it was given)
case("P8 :'<,'>Format over the def cell of F8 gives the plugin the rows of that cell, command mode", {
  skip = need_real,
  run = function(H)
    vim.opt.runtimepath:prepend(PLUG .. "/formatter.nvim")
    vim.cmd("runtime plugin/formatter.vim")
    local seen = H.dir .. "/seen.txt"
    require("formatter").setup({
      logging = true,
      log_level = vim.log.levels.WARN,
      filetype = { python = { function() return { exe = "tee", args = { "-a", seen }, stdin = true } end } },
    })
    local buf = H.notebook("command", F8)
    vim.fn.setpos("'<", { buf, 4, 1, 0 })
    vim.fn.setpos("'>", { buf, 5, 1, 0 })
    H.run("'<,'>Format", function() return vim.uv.fs_stat(seen) ~= nil end, nil, 1000)
    local f = io.open(seen)
    H.set("seen", f and f:read("*a") or nil)
    if f then f:close() end
  end,
  verify = function(R, chk, dump)
    local name = "P8 :'<,'>Format over the def cell of F8"
    chk(name .. ": the plugin is given the two rows of the range", (R.set.seen or ""):gsub("\n$", "") == "def f( a ):\n  return a",
        dump(R.set.seen))
    V.expect(name, R, chk, dump, { rows = { "x=1", "# end", CELL_SEP, "def f( a ):", "  return a" }, modified = false, mode = "command" })
    V.clean(name, R, chk, dump)
  end,
})

-- conform over a range typed by hand (a row of c2, a cell whose first and last rows black changes): what changes
-- outside the range, in the same cell or in another, is not applied, as conform does for a file
do
  local name = "P8 conform by hand over c2's first row, notebook of markdown and code in turn, command mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.conform(false)
      local buf = H.notebook("command", {
        { "markdown", "# Title", id = "c1" }, { "code", "a=1\nb = 2\nc=3", id = "c2" },
        { "markdown", "## End", id = "c3" }, { "code", "d=4", id = "c4" },
      })
      H.run([[lua require("conform").format({ range = { start = { 3, 0 }, ["end"] = { 3, 3 } } })]],
        function() return rows_of(buf)[3] == "a = 1" end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, {
        rows = { "# Title", CELL_SEP, "a = 1", "b = 2", "c=3", CELL_SEP, "## End", CELL_SEP, "d=4" }, modified = true, mode = "command",
      })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- a row typed in c2 before the save: formatted in c2, nothing doubled
do
  local name = "P8 formatter.nvim on :w after a row typed in c2, notebook S5, edit mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.black()
      H.formatter_nvim()
      H.format_autocmd(false)
      local buf = H.notebook("edit", S5)
      vim.api.nvim_win_set_cursor(0, { 3, 0 })
      vim.cmd("normal! iw=5\r")
      H.run("write", function()
        local d = H.disk(H.path)
        return rows_of(buf)[3] == "w = 5" and not vim.bo[buf].modified and d and d.c2 == "w = 5\nx = 1"
      end)
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, {
        rows = { "# Title", CELL_SEP, "w = 5", "x = 1", CELL_SEP, "## Part two", CELL_SEP, "y = 2" },
        modified = false, disk = { c1 = "# Title", c2 = "w = 5\nx = 1", c3 = "## Part two", c4 = "y = 2" }, mode = "edit",
      })
      V.clean(name, R, chk, dump)
    end,
  })
end

-- a result that does not keep the cells apart is not applied at all: one WARN, every row as it was
local function warned_apart(R, kind)
  local n = 0
  for _, x in ipairs(R.notes or {}) do
    if x[1] == ("jupynvim: %s moved code across the notebook's cells; its result was not applied"):format(kind)
        and x[2] == vim.log.levels.WARN then
      n = n + 1
    end
  end
  return n
end
do
  -- a formatter that takes every comment row away (the rows outside the code cells are comments in what it is given)
  local name = "P8 a neoformat formatter that drops comment rows changes nothing and warns once, notebook S5, command mode"
  case(name, {
    skip = need_real,
    run = function(H)
      H.neoformat()
      vim.g.neoformat_python_dropc = { exe = "sed", args = { "-e", "'/^[[:space:]]*#/d'", "-e", "'s/=/ = /'" }, stdin = 1 }
      vim.g.neoformat_enabled_python = { "dropc" }
      local buf = H.notebook("command", S5)
      H.run("Neoformat", function() return #(H.notes) > 0 end, 3000)
      H.set("rows_seen", rows_of(buf))
    end,
    verify = function(R, chk, dump)
      V.expect(name, R, chk, dump, { rows = S5_ROWS, modified = false, disk = S5_DISK, mode = "command" })
      chk(name .. ": one WARN says the result was not applied", warned_apart(R, "neoformat") == 1, dump(R.notes))
    end,
  })
  -- a formatter that moves the first row of c4 up into the rows between c3 and c4
  local name2 = "P8 a conform formatter that moves a row out of its cell changes nothing and warns once, notebook S5, edit mode"
  case(name2, {
    skip = need_real,
    run = function(H)
      H.conform(true, { format = function(_, _, lines, cb)
        local out = vim.list_slice(lines, 1, #lines)
        for i = 2, #out do
          if out[i] == "y=2" then out[i], out[i - 1] = out[i - 1], "y = 2" end
        end
        cb(nil, out)
      end })
      local buf = H.notebook("edit", S5)
      H.run("write", function() return not vim.bo[buf].modified end)
    end,
    verify = function(R, chk, dump)
      V.expect(name2, R, chk, dump, { rows = S5_ROWS, modified = false, disk = S5_DISK, mode = "edit" })
      chk(name2 .. ": one WARN says the result was not applied", warned_apart(R, "conform") == 1, dump(R.notes))
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════════
-- P9: the pinned conform.nvim with its own black: the configuration of the notebook's project
-- ═══════════════════════════════════════════════════════════════════════════
-- (code review of 2026-11-27) conform gives a buffer with a 'buftype' (a notebook's is acwrite) the file
-- `unnamed_temp.py` of Neovim's working folder, so black, started in the root conform finds from there, would read the
-- pyproject.toml of that folder. The project of the notebook sets [tool.black] line-length = 30 and Neovim is started
-- in another folder: a row of 36 columns in a code cell is wrapped as black wraps it in a .py file next to the
-- notebook (the control, in the same Neovim), with conform's own format_on_save and with LazyVim's BufWritePre hook.
local function need_conform()
  local r = need_real()
  if r then return r end
  if not vim.uv.fs_stat(PLUG .. "/conform.nvim/lua/conform/init.lua") then
    return "JUPYNVIM_TEST_LSP_ENV has no conform.nvim (bash tests/lib/lsp/provision.sh, part plugins)"
  end
end
local P9_SRC = {
  { "code", "result = compute(alpha, beta, gamma)", id = "c1" },
  { "markdown", "notes", id = "c2" },
  { "code", "x=1", id = "c3" },
}
local P9_WRAPPED = "result = compute(\n    alpha, beta, gamma\n)"
for _, how in ipairs({ "format_on_save", "LazyVim's BufWritePre hook" }) do
  for _, mode in ipairs(MODES) do
    local name = ("P9 conform.nvim with black, the project's line-length, Neovim started outside the project (%s, %s mode)")
      :format(how, mode)
    case(name, {
      skip = need_conform,
      run = function(H)
        H.black()
        local proj, elsewhere = H.dir .. "/proj", H.dir .. "/elsewhere"
        vim.fn.mkdir(proj, "p")
        vim.fn.mkdir(elsewhere, "p")
        local f = assert(io.open(proj .. "/pyproject.toml", "w"))
        f:write("[tool.black]\nline-length = 30\n")
        f:close()
        f = assert(io.open(proj .. "/mod.py", "w"))
        f:write("result = compute(alpha, beta, gamma)\n")
        f:close()
        vim.cmd.cd(vim.fn.fnameescape(elsewhere))
        vim.opt.runtimepath:prepend(PLUG .. "/conform.nvim")
        local conform = require("conform")
        local opts = { formatters_by_ft = { python = { "black" } } }
        if how == "format_on_save" then opts.format_on_save = { timeout_ms = 8000, lsp_format = "fallback" } end
        conform.setup(opts)
        if how ~= "format_on_save" then
          vim.api.nvim_create_autocmd("BufWritePre", {
            group = vim.api.nvim_create_augroup("lazyvim_format", { clear = true }), pattern = "*",
            callback = function(a) conform.format({ bufnr = a.buf, timeout_ms = 8000, lsp_format = "fallback" }) end,
          })
        end
        -- the control: the .py file next to the notebook
        vim.cmd("edit " .. vim.fn.fnameescape(proj .. "/mod.py"))
        vim.cmd("write")
        H.wait(function() return false end, 200)
        local g = io.open(proj .. "/mod.py")
        H.set("pyfile", g and g:read("*a"))
        if g then g:close() end
        local path = H.nb(P9_SRC, "proj/nb")
        local buf = H.open(path)
        if mode == "edit" then H.CM.enter_edit(buf) end
        H.path, H.buf = path, buf
        H.set("path", path)
        H.set("cwd", vim.fn.getcwd())
        H.run("write", function()
          local d = H.disk(path)
          return d and d.c1 ~= "result = compute(alpha, beta, gamma)" and not vim.bo[buf].modified
        end, 15000)
        H.set("mode_after", H.CM.mode(buf))
      end,
      verify = function(R, chk, dump)
        chk(name .. ": Neovim ran outside the project (precondition)", type(R.set.cwd) == "string"
            and not tostring(R.set.cwd):find("/proj$"), tostring(R.set.cwd))
        chk(name .. ": the .py file next to the notebook is wrapped at the project's 30 columns (the control)",
            R.set.pyfile == P9_WRAPPED .. "\n", dump(R.set.pyfile))
        local d = R.set.disk or {}
        chk(name .. ": the notebook's code cell is wrapped as the .py file is", d.c1 == P9_WRAPPED, dump(d))
        chk(name .. ": the other code cell is formatted and the markdown cell is as it was", d.c3 == "x = 1" and d.c2 == "notes",
            dump(d))
        chk(name .. ": saved, nothing said at WARN or ERROR", R.set.modified == false
            and #vim.tbl_filter(function(n) return (n[2] or 0) >= vim.log.levels.WARN end, R.notes or {}) == 0,
            dump({ R.set.modified, R.notes }))
        chk(name .. ": the notebook is in cell " .. mode .. " mode after", R.set.mode_after == mode, tostring(R.set.mode_after))
      end,
    })
  end
end

-- ═══════════════════════════════════════════════════════════════════════════
-- P10: a file extension in the notebook's metadata that holds a path
-- ═══════════════════════════════════════════════════════════════════════════
-- (code review of 2026-11-27, round 2) The extension of P9's file is the one the notebook's
-- language_info.file_extension names. A value holding a path, "./../../outside/x.pth", made the pinned conform, for a
-- formatter that reads a file (stdin = false), make folders on the way (the first save failed with E739 and left a
-- folder nb.ipynb. beside the notebook), write the notebook's code with mode 0700 into the folder `outside` beside the
-- project, and remove that folder when it was empty. With conform's format_on_save, Neovim started elsewhere, an empty
-- folder `outside` beside the project and a command-line formatter that reads a file and records the path it is
-- given: the formatter is given .conform.<n>.nb.ipynb.py in the notebook's folder, the cells are formatted, and the
-- project, `outside` and the case's folder hold what they held before the save (no folder made or removed, no file
-- left).
local P10_FMT = table.concat({
  "import sys",
  "rec, p = sys.argv[1], sys.argv[2]",
  "with open(rec, 'a') as r:",
  "    r.write(p + '\\n')",
  "with open(p) as f:",
  "    t = f.read()",
  "with open(p, 'w') as f:",
  "    f.write(t.replace('x=1', 'x = 1').replace('z=3', 'z = 3'))",
  "",
}, "\n")
-- every path under `root` (folders end in /), sorted; `deep` false: the names at its top only
local function p10_tree(root, deep)
  local out = {}
  local function walk(d, rel)
    for n, t in vim.fs.dir(d) do
      local r = rel .. n .. (t == "directory" and "/" or "")
      out[#out + 1] = r
      if deep and t == "directory" then walk(d .. "/" .. n, r) end
    end
  end
  walk(root, "")
  table.sort(out)
  return out
end
for _, fe in ipairs({ "./../../outside/x.pth", ".py/../../outside/x" }) do
  local name = "P10 conform.nvim with a formatter that reads a file, the notebook's metadata names the extension " .. fe
  case(name, {
    skip = need_conform,
    run = function(H)
      local proj, elsewhere, outside, bin = H.dir .. "/proj", H.dir .. "/elsewhere", H.dir .. "/outside", H.dir .. "/bin"
      for _, d in ipairs({ proj, elsewhere, outside, bin }) do vim.fn.mkdir(d, "p") end
      local script, rec = bin .. "/p10fmt.py", bin .. "/p10fmt.rec"
      local f = assert(io.open(script, "w"))
      f:write(P10_FMT)
      f:close()
      f = assert(io.open(rec, "w"))
      f:close()
      vim.cmd.cd(vim.fn.fnameescape(elsewhere))
      vim.opt.runtimepath:prepend(PLUG .. "/conform.nvim")
      require("conform").setup({
        formatters_by_ft = { python = { "p10fmt" } },
        formatters = { p10fmt = { command = "python3", args = { "-I", script, rec, "$FILENAME" }, stdin = false } },
        format_on_save = { timeout_ms = 8000, lsp_format = "never" },
      })
      local cells = { { "code", "x=1", id = "c1" }, { "markdown", "notes", id = "c2" }, { "code", "z=3", id = "c3" } }
      local path = H.nb(cells, "proj/nb", nil, { name = "python", file_extension = fe })
      local buf = H.open(path)
      H.path, H.buf = path, buf
      H.set("path", path)
      H.set("name", vim.api.nvim_buf_get_name(buf))
      H.set("cwd", vim.fn.getcwd())
      H.set("before", { proj = p10_tree(proj, true), outside = p10_tree(outside, true), top = p10_tree(H.dir, false) })
      H.run("write", function()
        local d = H.disk(path)
        return d and d.c1 ~= "x=1" and not vim.bo[buf].modified
      end, 15000)
      -- a second save (with the value taken, the first failed, E739, and left a folder on the way; the second wrote
      -- the code into `outside` and removed that folder)
      H.set("ok2", (pcall(vim.cmd, "write")))
      H.pause(600)
      H.set("modified2", vim.bo[buf].modified)
      H.set("after_tree", { proj = p10_tree(proj, true), outside = p10_tree(outside, true), top = p10_tree(H.dir, false) })
      local given = {}
      for l in io.lines(rec) do given[#given + 1] = l end
      H.set("given", given)
    end,
    verify = function(R, chk, dump)
      -- (the notebook's folder as its buffer names it, the path with its links resolved)
      local folder = vim.fs.dirname(tostring(R.set.name))
      local given = R.set.given or {}
      chk(name .. ": Neovim ran outside the project and the formatter ran (precondition)", type(R.set.cwd) == "string"
          and R.set.cwd ~= folder and #given >= 1, dump({ R.set.cwd, given }))
      local ok = #given >= 1
      for _, p in ipairs(given) do
        if not (vim.fs.dirname(p) == folder and vim.fs.basename(p):match("^%.conform%.%d+%.nb%.ipynb%.py$")) then ok = false end
      end
      chk(name .. ": the formatter is given .conform.<n>.nb.ipynb.py in the notebook's folder, " .. folder, ok, dump(given))
      local d = R.set.disk or {}
      chk(name .. ": saved twice, the code cells formatted, the markdown cell as it was, nothing said at WARN or ERROR",
          R.set.modified == false and R.set.ok2 == true and R.set.modified2 == false and d.c1 == "x = 1" and d.c3 == "z = 3"
          and d.c2 == "notes" and #vim.tbl_filter(function(n) return (n[2] or 0) >= vim.log.levels.WARN end, R.notes or {}) == 0,
          dump({ R.set.modified, R.set.ok2, R.set.modified2, d, R.notes }))
      local before, after = R.set.before or {}, R.set.after_tree or {}
      chk(name .. ": the project, the empty folder beside it and the case's folder hold what they held before the saves",
          before.proj ~= nil and vim.deep_equal(before, after), dump({ before = before, after = after }))
    end,
  })
end


-- ═══════════════════════════════════════════════════════════════════════════
-- B16, B17: what the adapters cost
-- ═══════════════════════════════════════════════════════════════════════════
-- 100 cells and about 2,000 rows (80 code cells of 18 rows, 20 markdown cells of 20 rows, outputs under every
-- fourth code cell). The plugins' commands are stand-ins with the plugins' own command lines (the definitions
-- name formatter.format, neoformat#Neoformat), so the time is the adapter's: a scratch with the code view, the
-- command run in it, the result written to the code rows.
local function big_cells()
  local cells = {}
  for i = 1, 100 do
    local t = {}
    if i % 5 == 0 then
      for k = 1, 20 do t[k] = ("md %d line %d  "):format(i, k) end
      cells[i] = { "markdown", table.concat(t, "\n"), id = "c" .. i }
    else
      for k = 1, 18 do t[k] = ("v%d_%d = %d"):format(i, k, k) end
      cells[i] = { "code", table.concat(t, "\n"), id = "c" .. i,
                   outputs = (i % 4 == 0) and { { output_type = "stream", name = "stdout", text = "o1  \no2  \n" } } or nil }
    end
  end
  return cells
end

local function median(t)
  table.sort(t)
  return t[math.ceil(#t / 2)]
end

case("B16 the synchronous adapter", {
  run = function(H)
    local buf = H.notebook("edit", big_cells())
    H.set("rows", #rows_of(buf))
    -- neoformat's own command line, over a function that makes one change (the first row of c1, back and forth); an
    -- autoload function has to be in the autoload script of its name
    vim.fn.mkdir(H.dir .. "/stub/autoload", "p")
    local f = assert(io.open(H.dir .. "/stub/autoload/neoformat.vim", "w"))
    f:write([[
function! neoformat#Neoformat(bang, input, l1, l2) abort
  let l = getline(1)
  call setline(1, l =~# ' = ' ? substitute(l, ' = ', '=', '') : substitute(l, '=', ' = ', ''))
endfunction
]])
    f:close()
    vim.opt.runtimepath:prepend(H.dir .. "/stub")
    vim.cmd([[command! -nargs=? -bar -range=% -bang Neoformat call neoformat#Neoformat(<bang>0, <q-args>, <line1>, <line2>)]])
    local HK = require("jupynvim.lsp.savehooks")
    HK.install(buf)
    H.set("shadowed", vim.api.nvim_buf_get_commands(buf, { builtin = false }).Neoformat ~= nil)
    -- once: the stand-in's change reaches c1's first row
    pcall(vim.cmd, "Neoformat")
    H.set("changed", rows_of(buf)[1])
    local function timed(fn, n)
      local t = {}
      for i = 1, n do
        local t0 = vim.uv.hrtime()
        fn()
        t[i] = (vim.uv.hrtime() - t0) / 1e6
      end
      return median(t)
    end
    for _ = 1, 30 do pcall(vim.cmd, "Neoformat") end
    H.set("adapter_ms", timed(function() vim.cmd("Neoformat") end, 200))
    H.set("loadavg", (vim.uv.loadavg()))
    H.set("cpus", vim.uv.available_parallelism())
  end,
  verify = function(R, chk, dump)
    chk("B16 the notebook has 100 cells and about 2,000 rows", (R.set.rows or 0) >= 1900 and R.set.rows <= 2200, tostring(R.set.rows))
    chk("B16 the stand-in command is shadowed on the notebook (the adapter runs)", R.set.shadowed == true, tostring(R.set.shadowed))
    chk("B16 the adapter wrote the stand-in's change to c1", R.set.changed == "v1_1=1", dump(R.set.changed))
  end,
})

case("B17 HK.copy_back of a result that changes 50 cells", {
  run = function(H)
    local buf = H.notebook("edit", big_cells())
    H.set("rows", #rows_of(buf))
    -- formatter.nvim's own command line, over a function that changes the first row of 50 code cells
    package.loaded["formatter.format"] = {
      format = function(_, _, l1, l2)
        local b = vim.api.nvim_get_current_buf()
        local rows = vim.api.nvim_buf_get_lines(b, l1 - 1, l2, false)
        local n = 0
        for i, l in ipairs(rows) do
          if n < 50 and l:find("^v%d+_1 = 1") then
            n = n + 1
            local new = l:find("  # f$") and l:sub(1, #l - 5) or (l .. "  # f")
            vim.api.nvim_buf_set_lines(b, l1 - 1 + i - 1, l1 - 1 + i, false, { new })
          end
        end
        H.set("changed_cells", n)
      end,
    }
    vim.cmd([[
      command! -nargs=? -range=% -bar FormatWrite lua require("formatter.format").format(<q-args>, <q-mods>, <line1>, <line2>, { write = true })
      command! -nargs=? -range=% -bar Format lua require("formatter.format").format(<q-args>, <q-mods>, <line1>, <line2>)
    ]])
    local HK = require("jupynvim.lsp.savehooks")
    HK.install(buf)
    local orig = HK.copy_back
    local times = {}
    HK.copy_back = function(S, ...)
      local t0 = vim.uv.hrtime()
      local r = orig(S, ...)
      times[#times + 1] = (vim.uv.hrtime() - t0) / 1e6
      return r
    end
    local function one()
      local n0 = #times
      vim.cmd("Format")
      vim.wait(2000, function() return #times > n0 end, 1)
    end
    for _ = 1, 10 do one() end
    times = {}
    for _ = 1, 60 do one() end
    H.set("copy_ms", median(times))
    H.set("copies", #times)
    H.set("loadavg", (vim.uv.loadavg()))
    H.set("cpus", vim.uv.available_parallelism())
  end,
  verify = function(R, chk, dump)
    chk("B17 the notebook has 100 cells and about 2,000 rows", (R.set.rows or 0) >= 1900 and R.set.rows <= 2200, tostring(R.set.rows))
    chk("B17 the result changed 50 cells and each run was copied back", R.set.changed_cells == 50 and R.set.copies == 60, dump({ R.set.changed_cells, R.set.copies }))
  end,
})

-- ═══════════════════════════════════════════════════════════════════════════
-- the parent
-- ═══════════════════════════════════════════════════════════════════════════
if CASE then
  child_main()
  return
end

local fails = 0
local QUIET = vim.env.JNV_SECTION_QUIET or ""
local FORCE_OVER = vim.env.JNV_COALESCE_FORCE_OVER == "1"
local DECIDE = vim.env.JNV_COALESCE_DECIDE == "1"
local deferred = {}
local function chk(name, cond, detail)
  if cond then
    io.write("  ok " .. name .. "\n")
  else
    io.write("FAIL " .. name .. (detail ~= nil and ("  -- " .. tostring(detail)) or "") .. "\n")
    fails = fails + 1
  end
end
local function dump(t) return (vim.inspect(t):gsub("%s+", " ")) end

local tmp = vim.env.JNV_SP_TMP or vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

local function read_file(p)
  local f = io.open(p)
  if not f then return nil end
  local t = f:read("*a")
  f:close()
  return t
end

local function records(log)
  local out = {}
  local t = log and read_file(log)
  if not t then return out end
  for line in t:gmatch("[^\n]+") do
    local ok, rec = pcall(vim.json.decode, line)
    if ok and rec then out[#out + 1] = rec end
  end
  return out
end

local ONLY = vim.env.JNV_SP_ONLY
local cpus = vim.uv.available_parallelism()
local function load1() return (vim.uv.loadavg()) end

local function start_case(name)
  local dir = ("%s/%s"):format(tmp, name:gsub("[^%w]+", "_"))
  vim.fn.mkdir(dir, "p")
  local proc = vim.system({ "perl", "-e", "alarm 170; exec @ARGV", vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-l", SELF },
    { text = true, cwd = ROOT, env = vim.tbl_extend("force", {
      JNV_SP_CASE = name, JNV_SP_DIR = dir,
      -- a state and a cache folder of its own: editors that start together make the shared undo folder at the same
      -- moment, which Neovim itself can fail (E5003)
      XDG_STATE_HOME = dir .. "/xdg/state", XDG_CACHE_HOME = dir .. "/xdg/cache",
      -- (R as the suite's other R cases run it: nothing of the user's startup files)
      R_ENVIRON_USER = "/dev/null", R_PROFILE_USER = "/dev/null",
    }, CASES[name].child_env and CASES[name].child_env(dir) or {}) })
  return function()
    local res = proc:wait()
    local out = io.open(dir .. "/child.out", "w")
    if out then out:write((res.stdout or "") .. (res.stderr or "")); out:close() end
    local R = { set = {}, notes = {}, events = {}, child_rc = res.code, child_signal = res.signal }
    local r = read_file(dir .. "/result.json")
    if r then
      local ok, j = pcall(vim.json.decode, r)
      if ok and type(j) == "table" then
        R.notes = j.notes or {}
        R.set = j.set or {}
        R.error = j.error
      end
    end
    for _, rec in ipairs(records(dir .. "/events.jsonl")) do R.events[#R.events + 1] = rec end
    R.dir = dir
    R.out = (res.stdout or "") .. (res.stderr or "")
    return R
  end
end

local JOBS = tonumber(vim.env.JNV_SP_JOBS or "") or 3
local selected = {}
for _, name in ipairs(ORDER) do
  if not (ONLY and ONLY ~= "" and not name:find(ONLY)) and not (CASES[name].skip and CASES[name].skip()) then
    selected[#selected + 1] = name
  end
end
local started = {}
local function start_ahead(i)
  for j = i, math.min(#selected, i + JOBS - 1) do
    local n = selected[j]
    if n:find("^B1[67] ") then break end
    if not started[n] then started[n] = start_case(n) end
  end
end

local TIMED = {
  ["B16 the synchronous adapter"] = {
    { id = "B16", limit = 5, label = "B16 the synchronous adapter's own work on a 100-cell, 2,000-row notebook",
      value = function(R) return R.set.adapter_ms or 1e9 end },
  },
  ["B17 HK.copy_back of a result that changes 50 cells"] = {
    { id = "B17", limit = 15, label = "B17 HK.copy_back of a result that changes 50 cells",
      value = function(R) return R.set.copy_ms or 1e9 end },
  },
}

local function judge(name, R, specs)
  local last = {}
  for _ = 1, 4 do
    local before = load1()
    local vals, over_any = {}, FORCE_OVER
    for i, sp in ipairs(specs) do
      vals[i] = sp.value(R)
      last[i] = vals[i]
      if vals[i] > sp.limit then over_any = true end
    end
    local after_ = load1()
    if not over_any then
      for i, sp in ipairs(specs) do chk(("%s: %.5f ms <= %.3f ms"):format(sp.label, vals[i], sp.limit), true) end
      return R
    end
    if QUIET ~= "" then
      for i, sp in ipairs(specs) do
        if vals[i] > sp.limit or FORCE_OVER then
          io.write(("  DEFERRED beside other sections (run again alone): %s: %.5f ms > %.3f ms%s (load %.1f/%.1f on %d CPUs)\n")
            :format(sp.label, vals[i], sp.limit, FORCE_OVER and " (JNV_COALESCE_FORCE_OVER=1)" or "", before, after_, cpus))
          deferred[#deferred + 1] = sp.id
        end
      end
      return R
    end
    if R.set.loadavg and R.set.loadavg <= (R.set.cpus or cpus) and load1() <= cpus then
      for i, sp in ipairs(specs) do
        chk(("%s: %.5f ms <= %.3f ms"):format(sp.label, vals[i], sp.limit), not (vals[i] > sp.limit or FORCE_OVER),
            ("load %.1f on %d CPUs"):format(load1(), cpus))
      end
      return R
    end
    R = start_case(name)()
  end
  for i, sp in ipairs(specs) do
    if DECIDE then
      chk(sp.label, false, ("UNDECIDED (JNV_COALESCE_DECIDE=1): load %.1f on %d CPUs, last %.5f ms"):format(load1(), cpus, last[i] or -1))
    else
      io.write(("  ok %s UNDECIDED (load %.1f on %d CPUs), last %.5f ms\n"):format(sp.label, load1(), cpus, last[i] or -1))
    end
  end
  return R
end

if not REAL then
  io.write("SKIP save_plugins_spec: the real plugins (formatter.nvim, neoformat, ALE, lazy.nvim) and black need JUPYNVIM_TEST_LSP_ENV, "
    .. "the folder tests/lib/lsp/provision.sh made (plugins/ready); only B16 and B17 run, on stand-ins\n")
end

for _, name in ipairs(ORDER) do
  if not (ONLY and ONLY ~= "" and not name:find(ONLY)) then
    local skip = CASES[name].skip and CASES[name].skip()
    if skip then
      -- (one SKIP line above says it for the cases of the real plugins.) With the env every case runs: what one
      -- still lacks there fails it, so a run with JUPYNVIM_TEST_LSP_ENV (the CI's) never passes over a case.
      if REAL then
        io.write("-- " .. name .. "\n")
        chk(name .. ": runs with JUPYNVIM_TEST_LSP_ENV set", false, skip)
      end
    else
      io.write("-- " .. name .. "\n")
      local idx
      for k, n in ipairs(selected) do if n == name then idx = k end end
      if idx then start_ahead(idx) end
      local R = started[name] or start_case(name)
      if type(R) == "function" then R = R() end
      chk(name .. ": the case ran to the end in its Neovim",
          R.error == nil and (R.child_signal or 0) == 0 and next(R.set) ~= nil,
          tostring(R.error) .. " rc=" .. tostring(R.child_rc) .. " " .. (R.out or ""):sub(1, 400))
      local ok, err = xpcall(CASES[name].verify, debug.traceback, R, chk, dump)
      if not ok then chk(name .. ": its checks ran to the end", false, err) end
      if TIMED[name] then R = judge(name, R, TIMED[name]) end
    end
  end
end

if vim.env.JNV_SP_KEEP then io.write("kept " .. tmp .. "\n") else pcall(function() vim.fn.delete(tmp, "rf") end) end

if fails == 0 and #deferred > 0 then
  local f = assert(io.open(QUIET, "w"))
  f:write(("%d timing check(s) over their limit beside other sections: %s\n"):format(#deferred, table.concat(deferred, "; ")))
  f:close()
  io.write(("\n%d TIMING CHECK(S) DEFERRED: the suite runs this spec again alone\n"):format(#deferred))
  vim.cmd("qa!")
elseif fails == 0 then
  io.write("\nALL SAVE PLUGINS CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nSAVE PLUGINS: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
